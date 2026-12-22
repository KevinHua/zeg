/// HTTP downloader — downloads files with resume support, using only the Zig
/// standard library.
///
/// `std.http.Client` handles HTTP/1.1, TLS (system CA bundle), redirects and
/// chunked transfer; the blocking `std.Io` implementation below it is
/// `std.Io.Threaded`. The previous stub used `zio` for a single
/// `TcpStream.connect` and never parsed the response, so this rewrite also
/// drops the `zio` dependency from `zeg`.
///
/// Behaviour follows upstream  `downloader.rs`:
///   * the target file is the cache: when it already exists the request is
///     skipped entirely;
///   * an interrupted download leaves `<name>.part` behind, and the next
///     attempt resumes it with `Range: bytes=<size>-`;
///   * the body is streamed to disk instead of being buffered in memory.
///
/// Deviation from the Rust original: a `200 OK` answer to a ranged request
/// (server ignores `Range`) truncates the `.part` file and restarts the
/// download, and responses other than `200`/`206` are reported as
/// `error.UnexpectedHttpStatus` instead of being written to disk (the Rust
/// version streams whatever body it gets, including error pages).
///
/// `std.http.Client` has no per-request timeout (only
/// `ConnectTcpOptions.timeout`), so `download` and `downloadWithoutCache` take a
/// `timeout_ms` and race the request against a deadline task, canceling and
/// reaping the loser. See `timedRun` for the mechanics and trade-offs.
const std = @import("std");
const Io = std.Io;
const http = std.http;
const net = std.Io.net;
const logging = @import("logging.zig");

/// Buffer used to copy the response body to disk (zeg uses 64 KiB too).
const stream_buffer_size = 64 * 1024;
/// Buffer for the response head (status line + headers) including redirects.
const head_buffer_size = 16 * 1024;
/// Buffer for the body reader.
const transfer_buffer_size = 16 * 1024;

/// Populate `client.http_proxy` / `client.https_proxy` from the standard proxy
/// environment variables, so downloads work behind a corporate proxy.
///
/// `HTTPS_PROXY` (and `ALL_PROXY`) applies to `https://` requests, `HTTP_PROXY`
/// (and `ALL_PROXY`) to plain `http://` ones; `user:password@host:port` is
/// forwarded as `Proxy-Authorization: Basic …`. A private `Environ.Map` holding
/// just those variables is handed to `std.http.Client.initDefaultProxies`, which
/// owns the parsing and the precedence order; the map itself can be freed right
/// afterwards because the helper copies what it keeps into `arena`.
fn initProxyEnv(allocator: std.mem.Allocator, client: *http.Client, arena: *std.heap.ArenaAllocator) !void {
    const vars = [_][]const u8{ "http_proxy", "HTTP_PROXY", "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY" };
    var map = std.process.Environ.Map.init(allocator);
    defer map.deinit();

    var any = false;
    for (vars) |name| {
        const value = envValue(name) orelse continue;
        if (value.len == 0) continue;
        try map.put(name, value);
        any = true;
    }
    if (!any) return;
    try client.initDefaultProxies(arena.allocator(), &map);
}

/// Value of one of the proxy-related environment variables, looked up by the
/// exact names `std.http.Client.initDefaultProxies` reads.
fn envValue(name: []const u8) ?[]const u8 {
    const literal: [:0]const u8 = blk: {
        inline for ([_][:0]const u8{ "http_proxy", "HTTP_PROXY", "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY" }) |candidate| {
            if (std.mem.eql(u8, candidate, name)) break :blk candidate;
        }
        return null;
    };
    const raw = std.c.getenv(literal) orelse return null;
    return std.mem.span(raw);
}

/// One lock per target file name. `users` counts current holders plus waiters,
/// so the map entry can be removed when the last caller leaves.
const FileLock = struct {
    /// Owned copy of the normalized map key (ASCII-lowercased; also used to
    /// remove the entry again).
    name: []u8,
    mutex: Io.Mutex = .init,
    users: usize = 0,
};

/// Result of a cache-aware download: a fresh file was written, or the target
/// already existed and the request was skipped.
pub const DownloadOutcome = enum { downloaded, already_exists };

pub const DownloaderError = error{
    /// The server answered with a status other than `200`/`206`.
    UnexpectedHttpStatus,
    /// The URL has no usable file name (e.g. `https://example.com/`).
    NotFoundFileName,
    /// `downloadWithoutCache` received a body that is not valid UTF-8.
    InvalidUrlBody,
    /// The request did not finish within the caller's `timeout_ms`.
    DownloadTimeout,
};

/// Downloads files into a directory. Calls for the same target file name are
/// serialized (they share one `.part` file); different files may proceed
/// concurrently.
///
/// The downloader owns its blocking `Io` implementation (`std.Io.Threaded`), so
/// callers only need an allocator and a target directory. `deinit` tears the
/// executor down again, hence a `Downloader` should be a long-lived value (e.g.
/// one per server) rather than created per download.
pub const Downloader = struct {
    allocator: std.mem.Allocator,
    /// Target directory (owned; created by `init` when missing).
    location: []const u8,
    /// Blocking `Io` implementation for `std.http.Client`. Heap-allocated so
    /// its address (which `Io` references through `userdata`) stays stable when
    /// the `Downloader` value is moved.
    threaded: *Io.Threaded,
    io: Io,
    /// Per-file locks, keyed by the ASCII-lowercased final target file name.
    /// Two attempts at the same name must be serialized (they share one `.part`
    /// file); different names have no shared state and can download
    /// concurrently.
    download_locks: std.StringHashMap(*FileLock),
    /// Short critical section for `download_locks` (lookup/refcount only).
    /// Always taken with `lockUncancelable`, so the map cannot be left in an
    /// inconsistent state by a cancelation point.
    locks_mutex: Io.Mutex = .init,

    /// Open `location` (created, including parents, when missing) and set up
    /// the HTTP executor.
    pub fn init(allocator: std.mem.Allocator, location: []const u8) !Downloader {
        const owned_location = try allocator.dupe(u8, location);
        errdefer allocator.free(owned_location);

        const threaded = try allocator.create(Io.Threaded);
        errdefer allocator.destroy(threaded);
        threaded.* = Io.Threaded.init(allocator, .{});
        errdefer threaded.deinit();
        const io = threaded.io();

        // Relative paths are resolved against the process cwd; absolute paths
        // are passed through (POSIX resolves them regardless of the dir fd).
        try Io.Dir.cwd().createDirPath(io, owned_location);

        return .{
            .allocator = allocator,
            .location = owned_location,
            .threaded = threaded,
            .io = io,
            .download_locks = std.StringHashMap(*FileLock).init(allocator),
        };
    }

    pub fn deinit(self: *Downloader) void {
        // The lock table uses `self.io` for its (normally uncontended) mutex, so
        // release it before the executor is torn down. No concurrent downloads
        // may be active here.
        self.locks_mutex.lockUncancelable(self.io);
        var locks = self.download_locks.iterator();
        while (locks.next()) |entry| {
            self.allocator.free(@constCast(entry.key_ptr.*));
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.download_locks.deinit();
        self.locks_mutex.unlock(self.io);

        self.threaded.deinit();
        self.allocator.destroy(self.threaded);
        self.allocator.free(self.location);
        self.* = undefined;
    }

    /// Take a reference to the lock for `name`, creating it when needed. Every
    /// successful call must be paired with `releaseFileLock`.
    ///
    /// The lock key is ASCII-lowercased: default macOS (APFS), Windows (NTFS)
    /// and WSL's `/mnt/<drive>` (DrvFs) are case-insensitive, so `Plugin.wasm`
    /// and `plugin.wasm` may be the same file and must not get different locks.
    /// Only the key is folded; the actual file name keeps its original case.
    /// On a case-sensitive filesystem this merely serializes those two names.
    fn acquireFileLock(self: *Downloader, name: []const u8) !*FileLock {
        var stack_key: [256]u8 = undefined;
        const folded = if (name.len <= stack_key.len) blk: {
            for (name, 0..) |c, i| stack_key[i] = std.ascii.toLower(c);
            break :blk stack_key[0..name.len];
        } else blk: {
            const buf = try self.allocator.alloc(u8, name.len);
            for (name, 0..) |c, i| buf[i] = std.ascii.toLower(c);
            break :blk buf;
        };
        defer {
            if (name.len > stack_key.len) self.allocator.free(folded);
        }

        self.locks_mutex.lockUncancelable(self.io);
        defer self.locks_mutex.unlock(self.io);

        if (self.download_locks.get(folded)) |lock| {
            lock.users += 1;
            return lock;
        }

        const owned_name = try self.allocator.dupe(u8, folded);
        errdefer self.allocator.free(owned_name);
        const lock = try self.allocator.create(FileLock);
        errdefer self.allocator.destroy(lock);
        lock.* = .{ .name = owned_name, .users = 1 };
        try self.download_locks.put(owned_name, lock);
        return lock;
    }

    /// Drop a reference from `acquireFileLock`. The last user removes the map
    /// entry, so the lock table does not grow with every downloaded file name.
    fn releaseFileLock(self: *Downloader, lock: *FileLock) void {
        self.locks_mutex.lockUncancelable(self.io);
        defer self.locks_mutex.unlock(self.io);

        std.debug.assert(lock.users > 0);
        lock.users -= 1;
        if (lock.users != 0) return;

        const removed = self.download_locks.fetchRemove(lock.name) orelse unreachable;
        std.debug.assert(removed.value == lock);
        self.allocator.free(lock.name);
        self.allocator.destroy(lock);
    }

    /// Download `url` into `location`, skipping the request when the target
    /// file already exists and resuming an existing `<name>.part` file.
    ///
    /// `file_name` defaults to the last path segment of `url` (percent-encoded,
    /// exactly as it appears in the URL). On any failure the `.part` file is
    /// kept so a later call can resume.
    ///
    /// `timeout_ms` is a *request* timeout: it starts when the HTTP request
    /// starts, after the cache check and after this call acquired the per-file
    /// lock. Time spent queued behind another download of the *same* file is
    /// therefore not counted as network unresponsiveness. The losing request is
    /// canceled and reaped before this returns (see `timedRun`).
    pub fn download(
        self: *Downloader,
        url: []const u8,
        file_name: ?[]const u8,
        timeout_ms: u64,
    ) !void {
        _ = try self.downloadAuthorized(url, file_name, timeout_ms, null);
    }

    /// Like `download`, but reports whether the file was fetched or already
    /// existed in the target directory.
    pub fn downloadOutcome(
        self: *Downloader,
        url: []const u8,
        file_name: ?[]const u8,
        timeout_ms: u64,
    ) !DownloadOutcome {
        return self.downloadAuthorized(url, file_name, timeout_ms, null);
    }

    /// Like `download`, but sends `X-Zeg-Token: <token>` (used by the
    /// remote-attach shim to fetch a file selected in the server-side file tree
    /// from the gateway's `files/...?path=` endpoint). A dedicated header keeps
    /// the portal's ForwardAuth from reading the zeg session token as its own
    /// `Authorization` bearer and rejecting the request with 401.
    pub fn downloadWithToken(
        self: *Downloader,
        url: []const u8,
        file_name: ?[]const u8,
        timeout_ms: u64,
        token: []const u8,
    ) !void {
        _ = try self.downloadAuthorized(url, file_name, timeout_ms, token);
    }

    pub fn downloadWithTokenOutcome(
        self: *Downloader,
        url: []const u8,
        file_name: ?[]const u8,
        timeout_ms: u64,
        token: []const u8,
    ) !DownloadOutcome {
        return self.downloadAuthorized(url, file_name, timeout_ms, token);
    }

    fn downloadAuthorized(
        self: *Downloader,
        url: []const u8,
        file_name: ?[]const u8,
        timeout_ms: u64,
        bearer: ?[]const u8,
    ) !DownloadOutcome {
        const io = self.io;
        const a = self.allocator;

        // The name is needed before the per-file lock can be selected. It lives
        // in an arena for the whole call (the HTTP task may run on another
        // thread, so the slices it uses must outlive `timedRun`).
        var arena_state = std.heap.ArenaAllocator.init(a);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const name = if (file_name) |given|
            try arena.dupe(u8, given)
        else
            try parseName(arena, url);
        try validateName(name);

        // Only same-name downloads share the `.part` file; different files can
        // proceed at the same time.
        const file_lock = try self.acquireFileLock(name);
        defer self.releaseFileLock(file_lock);
        try file_lock.mutex.lock(io);
        defer file_lock.mutex.unlock(io);

        var dir = try openLocation(io, self.location);
        defer dir.close(io);

        if (dir.access(io, name, .{})) |_| {
            logging.log(.debug, "downloader", "already downloaded: {s}", .{name});
            return .already_exists;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }

        const part_name = try std.fmt.allocPrint(arena, "{s}.part", .{name});
        var file = try dir.createFile(io, part_name, .{ .truncate = false, .read = true });
        defer file.close(io);
        const downloaded = try file.length(io);

        // Only the request/response phase is subject to the timeout. The cache
        // check, directory setup and the final local rename are not counted.
        const Request = struct {
            allocator: std.mem.Allocator,
            io: Io,
            url: []const u8,
            name: []const u8,
            file: *Io.File,
            downloaded: u64,
            bearer: ?[]const u8,

            fn run(req: *@This()) anyerror!void {
                const io_ = req.io;
                var client: http.Client = .{ .allocator = req.allocator, .io = io_ };
                defer client.deinit();
                // Honour `HTTPS_PROXY` / `HTTP_PROXY` / `ALL_PROXY` (with
                // optional `user:password@`) so downloads work behind a
                // corporate proxy. The arena must outlive the client, hence
                // it is declared after `client`'s `defer`.
                var proxy_arena = std.heap.ArenaAllocator.init(req.allocator);
                defer proxy_arena.deinit();
                try initProxyEnv(req.allocator, &client, &proxy_arena);

                const uri = try std.Uri.parse(req.url);
                var range_buf: [64]u8 = undefined;
                var extra_headers: [2]http.Header = undefined;
                var header_count: usize = 0;
                if (req.downloaded > 0) {
                    // Resume: ask for the remainder of the file.
                    extra_headers[header_count] = .{
                        .name = "range",
                        .value = std.fmt.bufPrint(&range_buf, "bytes={d}-", .{req.downloaded}) catch unreachable,
                    };
                    header_count += 1;
                    logging.log(.debug, "downloader", "resuming {s} at {d} bytes", .{ req.name, req.downloaded });
                }
                if (req.bearer) |tok| {
                    extra_headers[header_count] = .{
                        .name = "x-zeg-token",
                        .value = tok,
                    };
                    header_count += 1;
                }
                var r = try client.request(.GET, uri, .{
                    .extra_headers = extra_headers[0..header_count],
                    // No compression: the body is stored verbatim. (zeg sends
                    // Content-Type instead of Accept; kept for servers that look at it.)
                    .headers = .{
                        .accept_encoding = .omit,
                        .content_type = .{ .override = "application/octet-stream" },
                    },
                });
                defer r.deinit();
                try r.sendBodiless();

                var head_buffer: [head_buffer_size]u8 = undefined;
                var resp = try r.receiveHead(&head_buffer);

                var append = false;
                switch (resp.head.status) {
                    .ok => {},
                    .partial_content => append = req.downloaded > 0,
                    else => {
                        logging.log(.warn, "downloader", "unexpected HTTP {d} for {s}", .{
                            @backingInt(resp.head.status), req.url,
                        });
                        return error.UnexpectedHttpStatus;
                    },
                }
                if (!append) {
                    // Fresh download, or the server ignored the Range header (`200 OK`):
                    // start the file over instead of appending to stale bytes.
                    try req.file.setLength(io_, 0);
                }

                var write_buffer: [stream_buffer_size]u8 = undefined;
                var file_writer = req.file.writer(io_, &write_buffer);
                if (append) file_writer.pos = req.downloaded;

                var transfer_buffer: [transfer_buffer_size]u8 = undefined;
                var body = resp.reader(&transfer_buffer);
                _ = try body.streamRemaining(&file_writer.interface);
                try file_writer.interface.flush();
            }
        };

        var request: Request = .{
            .allocator = a,
            .io = io,
            .url = url,
            .name = name,
            .file = &file,
            .downloaded = downloaded,
            .bearer = bearer,
        };
        try timedRun(a, io, timeout_ms, url, void, Request.run, .{&request});

        // Only publish the file once it is complete: an interrupted download
        // must not look like a cached file.
        try dir.rename(part_name, dir, name, io);
        logging.log(.debug, "downloader", "downloaded {s} -> {s}", .{ url, name });
        return .downloaded;
    }

    /// Fetch `url` and return the body as an owned UTF-8 string, without
    /// touching the download directory (used for e.g. layout files fetched by
    /// URL). Caller owns the returned slice.
    ///
    /// `timeout_ms` is a *request* timeout: it starts when the HTTP request
    /// starts. On timeout any body produced by the canceled task is freed.
    ///
    /// This path has no on-disk state, so it takes no file lock and can run
    /// concurrently with cached downloads.
    pub fn downloadWithoutCache(self: *Downloader, url: []const u8, timeout_ms: u64) ![]u8 {
        return self.fetchWithoutCache(url, timeout_ms, true);
    }

    /// Like [`downloadWithoutCache`], but for binary payloads (release archives):
    /// the body is returned verbatim instead of being validated as UTF-8.
    pub fn downloadBinaryWithoutCache(self: *Downloader, url: []const u8, timeout_ms: u64) ![]u8 {
        return self.fetchWithoutCache(url, timeout_ms, false);
    }

    fn fetchWithoutCache(self: *Downloader, url: []const u8, timeout_ms: u64, require_utf8: bool) ![]u8 {
        const Fetch = struct {
            allocator: std.mem.Allocator,
            io: Io,
            url: []const u8,
            require_utf8: bool,

            fn run(fetch: *@This()) anyerror![]u8 {
                const a = fetch.allocator;
                var client: http.Client = .{ .allocator = a, .io = fetch.io };
                defer client.deinit();
                var proxy_arena = std.heap.ArenaAllocator.init(a);
                defer proxy_arena.deinit();
                try initProxyEnv(a, &client, &proxy_arena);

                const uri = try std.Uri.parse(fetch.url);
                var req = try client.request(.GET, uri, .{
                    .headers = .{
                        .accept_encoding = .omit,
                        .content_type = .{ .override = "application/octet-stream" },
                    },
                });
                defer req.deinit();
                try req.sendBodiless();

                var head_buffer: [head_buffer_size]u8 = undefined;
                var resp = try req.receiveHead(&head_buffer);
                if (resp.head.status != .ok) {
                    logging.log(.warn, "downloader", "unexpected HTTP {d} for {s}", .{
                        @backingInt(resp.head.status), fetch.url,
                    });
                    return error.UnexpectedHttpStatus;
                }

                var transfer_buffer: [transfer_buffer_size]u8 = undefined;
                var body = resp.reader(&transfer_buffer);

                var out = std.Io.Writer.Allocating.init(a);
                errdefer out.deinit();
                _ = try body.streamRemaining(&out.writer);

                const bytes = try out.toOwnedSlice();
                errdefer a.free(bytes);
                if (fetch.require_utf8 and !std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUrlBody;
                return bytes;
            }
        };

        var fetch: Fetch = .{ .allocator = self.allocator, .io = self.io, .url = url, .require_utf8 = require_utf8 };
        return timedRun(self.allocator, self.io, timeout_ms, url, []u8, Fetch.run, .{&fetch});
    }
};

/// Run `work` concurrently with a deadline task and return its result.
///
/// The deadline covers only `work`: callers acquire the per-file download lock
/// and do the local cache check *before* calling this, so queueing behind
/// another download of the same file is not mistaken for network
/// unresponsiveness.
///
/// `std.http.Client` has no per-request timeout (only
/// `ConnectTcpOptions.timeout`), so the only generic way to bound a request is
/// to race it against `Io.sleep`. `concurrent` (rather than `async`) is used so
/// a saturated executor can never run the work inline and block the caller
/// before the deadline task starts.
///
/// The losing task is always canceled and *reaped before this function
/// returns*: `Io.Threaded` interrupts its blocking socket read with a signal,
/// so no worker is left behind holding the file lock and `deinit` is safe
/// right after a timeout. A plain `std.Thread` cannot do this, because
/// `Io.Threaded` only knows about (and can only signal) threads it spawned.
///
/// Remaining trade-offs:
///   * the work body runs on another thread, so `allocator` must be
///     thread-safe;
///   * canceling mid-body leaves the usual `<name>.part` file behind, so a
///     later call still resumes it;
///   * `Io.concurrent` requires the executor to allow concurrency (it does by
///     default); on `error.ConcurrencyUnavailable` no download is attempted at
///     all;
///   * cancelation is cooperative: a task stuck in a non-cancelable syscall
///     (e.g. some DNS/TLS paths) can delay the deadline.
fn timedRun(
    allocator: std.mem.Allocator,
    io: Io,
    timeout_ms: u64,
    url: []const u8,
    comptime T: type,
    work: anytype,
    work_args: std.meta.ArgsTuple(@TypeOf(work)),
) !T {
    const Outcome = union(enum) {
        work: anyerror!T,
        deadline: anyerror!void,
    };

    // Two result slots: both tasks can finish before the loser is canceled.
    var results: [2]Outcome = undefined;
    var select = Io.Select(Outcome).init(io, &results);
    // Reap both tasks on every exit path. `cancel` (not `cancelDiscard`) is
    // required because a completed work task may already hold an allocated
    // result: free it instead of dropping it. This defer runs before the return
    // value is delivered, so a timeout has already canceled and reaped the
    // request by the time the caller sees `error.DownloadTimeout`.
    defer {
        while (select.cancel()) |outcome| {
            switch (outcome) {
                .work => |result| {
                    if (result) |value| releaseResult(allocator, T, value) else |_| {}
                },
                .deadline => {},
            }
        }
    }

    try select.concurrent(.work, work, work_args);
    try select.concurrent(.deadline, deadlineTask, .{ io, timeout_ms });

    switch (try select.await()) {
        .work => |result| return result,
        .deadline => |result| {
            try result;
            logging.log(.warn, "downloader", "download timed out after {d} ms: {s}", .{ timeout_ms, url });
            return error.DownloadTimeout;
        },
    }
}

/// Release an allocation carried by a losing task result. Non-owning results
/// (`void`) need no cleanup.
fn releaseResult(allocator: std.mem.Allocator, comptime T: type, value: T) void {
    if (T == []u8) {
        allocator.free(value);
    } else if (T != void) {
        @compileError("timedRun has no release strategy for " ++ @typeName(T));
    }
}

/// Sleep for `timeout_ms`, clamped to the range `Io.Duration` can represent.
fn deadlineTask(io: Io, timeout_ms: u64) anyerror!void {
    const clamped: i64 = @intCast(@min(timeout_ms, std.math.maxInt(i64)));
    return Io.sleep(io, Io.Duration.fromMilliseconds(clamped), .awake);
}

/// Last path segment of `url`, used when the caller does not name the file.
///
/// The segment is kept percent-encoded: decoding it could turn `%2F` into a
/// path separator and escape the download directory.
fn parseName(allocator: std.mem.Allocator, url: []const u8) ![]u8 {
    var rest = url;
    if (std.mem.indexOfScalar(u8, rest, '#')) |i| rest = rest[0..i];
    if (std.mem.indexOfScalar(u8, rest, '?')) |i| rest = rest[0..i];
    // Drop "scheme://authority".
    if (std.mem.indexOf(u8, rest, "://")) |i| rest = rest[i + 3 ..];
    const path_start = std.mem.indexOfScalar(u8, rest, '/') orelse return error.NotFoundFileName;
    const path = std.mem.trimEnd(u8, rest[path_start..], "/");
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return error.NotFoundFileName;
    const name = path[slash + 1 ..];
    if (name.len == 0) return error.NotFoundFileName;
    return allocator.dupe(u8, name);
}

/// Reject file names that would escape the download directory.
fn validateName(name: []const u8) !void {
    if (name.len == 0) return error.NotFoundFileName;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.NotFoundFileName;
    if (std.mem.indexOfAny(u8, name, "/\\\x00") != null) return error.NotFoundFileName;
}

/// Open the download directory as an `Io.Dir`.
fn openLocation(io: Io, location: []const u8) !Io.Dir {
    if (std.fs.path.isAbsolute(location)) {
        return Io.Dir.openDirAbsolute(io, location, .{});
    }
    return Io.Dir.cwd().openDir(io, location, .{});
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

/// Generous deadline for tests that are expected to finish immediately.
const default_test_timeout_ms: u64 = 5_000;

test "zeg utils downloader parseName 取 URL 最后一段" {
    const a = testing.allocator;
    const cases = [_]struct { url: []const u8, want: []const u8 }{
        .{ .url = "https://example.com/plugins/monocle.wasm", .want = "monocle.wasm" },
        .{ .url = "http://127.0.0.1:8080/x/y/z.wasm?token=abc", .want = "z.wasm" },
        .{ .url = "https://example.com/a/b/layout.kdl#section", .want = "layout.kdl" },
        .{ .url = "https://example.com/file.wasm/", .want = "file.wasm" },
        // Percent-encoded names stay encoded (decoding could yield "/").
        .{ .url = "https://example.com/a%2Fb.wasm", .want = "a%2Fb.wasm" },
    };
    for (cases) |case| {
        const name = try parseName(a, case.url);
        defer a.free(name);
        try testing.expectEqualStrings(case.want, name);
    }
}

test "zeg utils downloader parseName 无文件名时报错" {
    const a = testing.allocator;
    try testing.expectError(error.NotFoundFileName, parseName(a, "https://example.com"));
    try testing.expectError(error.NotFoundFileName, parseName(a, "https://example.com/"));
    // A trailing slash is ignored, like a browser saving a file.
    const name = try parseName(a, "https://example.com/a/b/");
    defer a.free(name);
    try testing.expectEqualStrings("b", name);
}

test "zeg utils downloader validateName 拒绝逃逸目录的名字" {
    try validateName("monocle.wasm");
    try testing.expectError(error.NotFoundFileName, validateName(""));
    try testing.expectError(error.NotFoundFileName, validateName("."));
    try testing.expectError(error.NotFoundFileName, validateName(".."));
    try testing.expectError(error.NotFoundFileName, validateName("a/b.wasm"));
    try testing.expectError(error.NotFoundFileName, validateName("a\\b.wasm"));
}

/// Minimal one-shot HTTP server for the downloader tests.
///
/// Runs as a `std.Io` task on the downloader's own executor (no extra OS
/// thread), accepts exactly one connection per queued response, records the
/// request head so tests can assert on it, and closes each connection after
/// writing its response.
const TestServer = struct {
    io: Io,
    server: net.Server = undefined,
    responses: []const []const u8 = &.{},
    captured: [4096]u8 = undefined,
    captured_len: usize = 0,
    future: Io.Future(void) = undefined,
    /// Set by `join` so a "silent" response (empty slice: accept the connection
    /// and never answer, used by the timeout test) can end.
    stop: std.atomic.Value(bool) = .init(false),

    fn start(self: *TestServer, io: Io, responses: []const []const u8) !void {
        self.io = io;
        self.responses = responses;
        const address: net.IpAddress = .{ .ip4 = .loopback(0) };
        self.server = try address.listen(io, .{ .reuse_address = true });
        self.future = io.async(serve, .{self});
    }

    fn port(self: *const TestServer) u16 {
        return self.server.socket.address.getPort();
    }

    /// Wait for the queued responses to be served and release the listener.
    fn join(self: *TestServer) void {
        self.stop.store(true, .release);
        self.future.await(self.io);
        self.server.deinit(self.io);
    }

    fn serve(self: *TestServer) void {
        for (self.responses) |resp_bytes| {
            var stream = self.server.accept(self.io) catch return;
            defer stream.close(self.io);

            var read_buffer: [4096]u8 = undefined;
            var reader = stream.reader(self.io, &read_buffer);
            var total: usize = 0;
            // Consume the request head line by line, stopping at the empty line
            // that terminates it. Reading a fixed-size slice here would block
            // until the buffer is full or the peer closes, which deadlocks
            // against the client waiting for the response
            // (`Io.Reader.readSliceShort` loops until `buffer.len`).
            var lines: usize = 0;
            while (lines < 64) : (lines += 1) {
                const line = reader.interface.takeDelimiterInclusive('\n') catch break;
                if (total + line.len > self.captured.len) break;
                @memcpy(self.captured[total..][0..line.len], line);
                total += line.len;
                if (std.mem.eql(u8, line, "\r\n")) break;
            }
            self.captured_len = total;

            if (resp_bytes.len == 0) {
                // "Silent" server: hold the connection open and never answer, so
                // the client blocks in `receiveHead` until `join` is called.
                while (!self.stop.load(.acquire)) {
                    Io.sleep(self.io, .fromMilliseconds(10), .awake) catch break;
                }
                continue;
            }

            var write_buffer: [4096]u8 = undefined;
            var writer = stream.writer(self.io, &write_buffer);
            writer.interface.writeAll(resp_bytes) catch return;
            writer.interface.flush() catch return;
        }
    }

    fn requestHead(self: *const TestServer) []const u8 {
        return self.captured[0..self.captured_len];
    }
};

fn httpResponse(status: []const u8, extra_headers: []const u8, body: []const u8) ![]u8 {
    return std.fmt.allocPrint(testing.allocator, "HTTP/1.1 {s}\r\ncontent-length: {d}\r\nconnection: close\r\n{s}\r\n{s}", .{
        status, body.len, extra_headers, body,
    });
}

/// Test fixture: temp dir + downloader + helper to build a URL for `port`.
const Fixture = struct {
    tmp: testing.TmpDir,
    downloader: Downloader,
    /// `realPathFileAlloc` returns a sentinel-terminated slice; keeping the
    /// `[:0]` type is what makes `free` account for the extra sentinel byte.
    location: [:0]u8,

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const location = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(location);
        const downloader = try Downloader.init(testing.allocator, location);
        return .{ .tmp = tmp, .downloader = downloader, .location = location };
    }

    fn deinit(self: *Fixture) void {
        self.downloader.deinit();
        testing.allocator.free(self.location);
        self.tmp.cleanup();
    }

    fn url(self: *Fixture, port: u16, path: []const u8) ![]u8 {
        _ = self;
        return std.fmt.allocPrint(testing.allocator, "http://127.0.0.1:{d}{s}", .{ port, path });
    }

    fn readFile(self: *Fixture, name: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(testing.io, name, testing.allocator, .limited(1024 * 1024));
    }
};

test "zeg utils downloader download 首次下载写入文件" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const io = fixture.downloader.io;

    const body = "wasm-bytes";
    const resp = try httpResponse("200 OK", "content-type: application/octet-stream\r\n", body);
    defer testing.allocator.free(resp);

    var server: TestServer = .{ .io = io };
    try server.start(io, &.{resp});

    const url = try fixture.url(server.port(), "/plugins/sample.wasm");
    defer testing.allocator.free(url);

    try fixture.downloader.download(url, null, default_test_timeout_ms);
    server.join();

    const written = try fixture.readFile("sample.wasm");
    defer testing.allocator.free(written);
    try testing.expectEqualStrings(body, written);
    // A fresh download must not send a Range header.
    try testing.expect(std.mem.indexOf(u8, server.requestHead(), "range:") == null);
    // The .part file must be gone after the rename.
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(io, "sample.wasm.part", .{}));
}

test "zeg utils downloader downloadWithToken 发送 X-Zeg-Token 头" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const io = fixture.downloader.io;

    const body = "file-body";
    const resp = try httpResponse("200 OK", "content-type: application/octet-stream\r\n", body);
    defer testing.allocator.free(resp);

    var server: TestServer = .{ .io = io };
    try server.start(io, &.{resp});

    const url = try fixture.url(server.port(), "/files/sess/?path=%2Ftmp%2Freport.log");
    defer testing.allocator.free(url);

    try fixture.downloader.downloadWithToken(url, "report.log", default_test_timeout_ms, "secret-token");
    server.join();

    const written = try fixture.readFile("report.log");
    defer testing.allocator.free(written);
    try testing.expectEqualStrings(body, written);
    try testing.expect(std.mem.indexOf(u8, server.requestHead(), "x-zeg-token: secret-token") != null);
}

test "zeg utils downloader download 已存在时跳过请求" {
    var fixture = try Fixture.init();
    defer fixture.deinit();

    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "cached.wasm", .data = "cached" });

    // No server is running: reaching the network would fail with a connect error.
    try fixture.downloader.download("http://127.0.0.1:1/cached.wasm", null, default_test_timeout_ms);

    const written = try fixture.readFile("cached.wasm");
    defer testing.allocator.free(written);
    try testing.expectEqualStrings("cached", written);
}

test "zeg utils downloader download 断点续传" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const io = fixture.downloader.io;

    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "resume.wasm.part", .data = "hello " });

    const resp = try httpResponse("206 Partial Content", "content-range: bytes 6-10/11\r\n", "world");
    defer testing.allocator.free(resp);

    var server: TestServer = .{ .io = io };
    try server.start(io, &.{resp});

    const url = try fixture.url(server.port(), "/resume.wasm");
    defer testing.allocator.free(url);

    try fixture.downloader.download(url, null, default_test_timeout_ms);
    server.join();

    const written = try fixture.readFile("resume.wasm");
    defer testing.allocator.free(written);
    try testing.expectEqualStrings("hello world", written);
    try testing.expect(std.mem.indexOf(u8, server.requestHead(), "range: bytes=6-") != null);
}

test "zeg utils downloader download 服务器忽略 Range 时重新下载" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const io = fixture.downloader.io;

    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "restart.wasm.part", .data = "stale" });

    const resp = try httpResponse("200 OK", "", "fresh");
    defer testing.allocator.free(resp);

    var server: TestServer = .{ .io = io };
    try server.start(io, &.{resp});

    const url = try fixture.url(server.port(), "/restart.wasm");
    defer testing.allocator.free(url);

    try fixture.downloader.download(url, null, default_test_timeout_ms);
    server.join();

    const written = try fixture.readFile("restart.wasm");
    defer testing.allocator.free(written);
    try testing.expectEqualStrings("fresh", written);
}

test "zeg utils downloader download 非 200/206 报错且不产生缓存文件" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const io = fixture.downloader.io;

    const resp = try httpResponse("404 Not Found", "", "not here");
    defer testing.allocator.free(resp);

    var server: TestServer = .{ .io = io };
    try server.start(io, &.{resp});

    const url = try fixture.url(server.port(), "/missing.wasm");
    defer testing.allocator.free(url);

    try testing.expectError(error.UnexpectedHttpStatus, fixture.downloader.download(url, null, default_test_timeout_ms));
    server.join();

    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(io, "missing.wasm", .{}));
}

test "zeg utils downloader downloadWithoutCache 返回响应体" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const io = fixture.downloader.io;

    const resp = try httpResponse("200 OK", "content-type: text/plain\r\n", "layout \"kdl\"");
    defer testing.allocator.free(resp);

    var server: TestServer = .{ .io = io };
    try server.start(io, &.{resp});

    const url = try fixture.url(server.port(), "/layout.kdl");
    defer testing.allocator.free(url);

    const body = try fixture.downloader.downloadWithoutCache(url, default_test_timeout_ms);
    defer testing.allocator.free(body);
    server.join();

    try testing.expectEqualStrings("layout \"kdl\"", body);
    // Nothing is written for cache-less downloads.
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(io, "layout.kdl", .{}));
}

test "zeg utils downloader downloadWithoutCache 服务器不响应时报超时" {
    var fixture = try Fixture.init();
    const io = fixture.downloader.io;

    // Accept the connection and never answer.
    var server: TestServer = .{ .io = io };
    try server.start(io, &.{""});

    const url = try fixture.url(server.port(), "/silent.kdl");
    defer testing.allocator.free(url);

    const started = Io.Clock.Timestamp.now(io, .awake);
    try testing.expectError(error.DownloadTimeout, fixture.downloader.downloadWithoutCache(url, 200));
    const waited = started.durationTo(Io.Clock.Timestamp.now(io, .awake));
    try testing.expect(waited.raw.nanoseconds < 5 * std.time.ns_per_s);

    // A timed-out fetch returns no body; the testing allocator also catches a
    // leaked allocation if the body lost the race after completing.
    server.join();
    fixture.deinit();
}

test "zeg utils downloader download 自定义文件名" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const io = fixture.downloader.io;

    const resp = try httpResponse("200 OK", "", "named");
    defer testing.allocator.free(resp);

    var server: TestServer = .{ .io = io };
    try server.start(io, &.{resp});

    const url = try fixture.url(server.port(), "/download");
    defer testing.allocator.free(url);

    try fixture.downloader.download(url, "plugin.wasm", default_test_timeout_ms);
    server.join();

    const written = try fixture.readFile("plugin.wasm");
    defer testing.allocator.free(written);
    try testing.expectEqualStrings("named", written);
}

test "zeg utils downloader download 同文件并发只下载一次" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const io = fixture.downloader.io;

    const body = "only-once";
    const resp = try httpResponse("200 OK", "", body);
    defer testing.allocator.free(resp);

    // The server can answer exactly one request. If the two concurrent calls
    // both reached the network, the second would fail against the closed
    // listener (or corrupt the `.part` file).
    var server: TestServer = .{ .io = io };
    try server.start(io, &.{resp});

    const url = try fixture.url(server.port(), "/same.wasm");
    defer testing.allocator.free(url);

    const Task = struct {
        fn run(dl: *Downloader, u: []const u8) anyerror!void {
            return dl.download(u, null, default_test_timeout_ms);
        }
    };
    var first = try io.concurrent(Task.run, .{ &fixture.downloader, url });
    var second = try io.concurrent(Task.run, .{ &fixture.downloader, url });
    try first.await(io);
    try second.await(io);
    server.join();

    const written = try fixture.readFile("same.wasm");
    defer testing.allocator.free(written);
    try testing.expectEqualStrings(body, written);
    // Both callers released their reference to the per-file lock.
    try testing.expectEqual(@as(usize, 0), fixture.downloader.download_locks.count());
}

test "zeg utils downloader 不同文件名使用独立锁" {
    var fixture = try Fixture.init();
    defer fixture.deinit();

    const a = try fixture.downloader.acquireFileLock("a.wasm");
    defer fixture.downloader.releaseFileLock(a);
    const b = try fixture.downloader.acquireFileLock("b.wasm");
    defer fixture.downloader.releaseFileLock(b);

    // Different target files must not share a mutex.
    try testing.expect(a != b);
    try testing.expectEqual(@as(usize, 2), fixture.downloader.download_locks.count());
}

test "zeg utils downloader 文件名大小写使用同一把锁" {
    var fixture = try Fixture.init();
    defer fixture.deinit();

    const upper = try fixture.downloader.acquireFileLock("Plugin.WASM");
    defer fixture.downloader.releaseFileLock(upper);
    const lower = try fixture.downloader.acquireFileLock("plugin.wasm");
    defer fixture.downloader.releaseFileLock(lower);

    // Case-insensitive filesystems treat these as one target.
    try testing.expect(upper == lower);
    try testing.expectEqual(@as(usize, 1), fixture.downloader.download_locks.count());
}

test "zeg utils downloader download 服务器不响应时报超时" {
    var fixture = try Fixture.init();
    const io = fixture.downloader.io;

    // Empty response slice: accept the connection, never answer.
    var server: TestServer = .{ .io = io };
    try server.start(io, &.{""});

    const url = try fixture.url(server.port(), "/silent.wasm");
    defer testing.allocator.free(url);

    const started = Io.Clock.Timestamp.now(io, .awake);
    try testing.expectError(error.DownloadTimeout, fixture.downloader.download(url, null, 250));
    const waited = started.durationTo(Io.Clock.Timestamp.now(io, .awake));
    // The caller must come back at the deadline, not when the server gives up.
    try testing.expect(waited.raw.nanoseconds >= 200 * std.time.ns_per_ms);
    try testing.expect(waited.raw.nanoseconds < 5 * std.time.ns_per_s);

    // A request that never completed publishes no cache file.
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(io, "silent.wasm", .{}));

    // The timed-out download was canceled and reaped before `download`
    // returned, so nothing has to be unwound here; only the test server is left.
    server.join();
    fixture.deinit();
}

test "zeg utils downloader download 超时从请求开始而不是等待下载锁" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const io = fixture.downloader.io;

    const LockHolder = struct {
        fn run(lock: *FileLock, io_: Io, held: *std.atomic.Value(bool), ms: i64) void {
            lock.mutex.lock(io_) catch return;
            defer lock.mutex.unlock(io_);
            held.store(true, .release);
            Io.sleep(io_, Io.Duration.fromMilliseconds(ms), .awake) catch {};
        }
    };

    // Hold the per-file lock well past the request timeout. If the timeout
    // covered queueing, the call below would return DownloadTimeout without
    // ever touching the network.
    const file_lock = try fixture.downloader.acquireFileLock("refused.wasm");
    defer fixture.downloader.releaseFileLock(file_lock);
    var held = std.atomic.Value(bool).init(false);
    var holder = try io.concurrent(LockHolder.run, .{ file_lock, io, &held, 300 });
    defer _ = holder.await(io);
    while (!held.load(.acquire)) {
        try Io.sleep(io, Io.Duration.fromMilliseconds(1), .awake);
    }

    const started = Io.Clock.Timestamp.now(io, .awake);
    var network_error = false;
    // Port 1 is closed on loopback, so after the lock is released the request
    // fails immediately with a connect error rather than a download timeout.
    fixture.downloader.download("http://127.0.0.1:1/refused.wasm", null, 50) catch |err| {
        try testing.expect(err != error.DownloadTimeout);
        network_error = true;
    };
    try testing.expect(network_error);

    const waited = started.durationTo(Io.Clock.Timestamp.now(io, .awake));
    // The ~300 ms lock wait must not consume the 50 ms request deadline.
    try testing.expect(waited.raw.nanoseconds >= 250 * std.time.ns_per_ms);
}

/// Silent TCP server that owns its own `Io` executor and runs on a raw OS
/// thread, so it is invisible to the downloader's executor. `Downloader.deinit`
/// therefore cannot wait for it, which is what makes the test below meaningful.
const RawSilentServer = struct {
    threaded: *Io.Threaded,
    io: Io,
    server: net.Server,
    accepted: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(bool) = .init(false),

    fn start(allocator: std.mem.Allocator) !RawSilentServer {
        const threaded = try allocator.create(Io.Threaded);
        errdefer allocator.destroy(threaded);
        threaded.* = Io.Threaded.init(allocator, .{});
        errdefer threaded.deinit();

        const io = threaded.io();
        const address: net.IpAddress = .{ .ip4 = .loopback(0) };
        const server = try address.listen(io, .{ .reuse_address = true });
        return .{ .threaded = threaded, .io = io, .server = server };
    }

    fn port(self: *const RawSilentServer) u16 {
        return self.server.socket.address.getPort();
    }

    /// Accept one connection and hold it open (never answering) until `stop`.
    /// Waiting uses this server's own executor, never the downloader's.
    fn run(self: *RawSilentServer) void {
        var stream = self.server.accept(self.io) catch return;
        defer stream.close(self.io);
        self.accepted.store(true, .release);
        while (!self.stop.load(.acquire)) {
            Io.sleep(self.io, Io.Duration.fromMilliseconds(10), .awake) catch {};
        }
    }

    fn join(self: *RawSilentServer, thread: std.Thread) void {
        self.stop.store(true, .release);
        thread.join();
        self.server.deinit(self.io);
        self.threaded.deinit();
        testing.allocator.destroy(self.threaded);
    }
};

test "zeg utils downloader download 超时后先取消下载再返回" {
    var fixture = try Fixture.init();
    const io = fixture.downloader.io;

    var server = try RawSilentServer.start(testing.allocator);
    const thread = try std.Thread.spawn(.{}, RawSilentServer.run, .{&server});

    const url = try fixture.url(server.port(), "/hanging.wasm");
    defer testing.allocator.free(url);

    const started = Io.Clock.Timestamp.now(io, .awake);
    try testing.expectError(error.DownloadTimeout, fixture.downloader.download(url, null, 200));
    const waited = started.durationTo(Io.Clock.Timestamp.now(io, .awake));
    // Timed out, and the cancellation did not stall on the blocked read.
    try testing.expect(waited.raw.nanoseconds < 3 * std.time.ns_per_s);
    try testing.expect(server.accepted.load(.acquire));

    // The connection is still held open by the raw thread, so the download task
    // can only be gone if it was canceled. Tearing the executor down here used
    // to hang/crash when the worker was left blocked in its socket read.
    const deinit_started = Io.Clock.Timestamp.now(io, .awake);
    fixture.deinit();
    const deinit_waited = deinit_started.durationTo(Io.Clock.Timestamp.now(io, .awake));
    try testing.expect(deinit_waited.raw.nanoseconds < 3 * std.time.ns_per_s);

    // Safe to release the raw thread now: the downloader's executor is gone.
    server.join(thread);
}
