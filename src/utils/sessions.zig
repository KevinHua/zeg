/// Session management — listing and inspecting active/resurrectable sessions.
///
/// Uses a build-time `translate-c` module (see `sessions_c.c`) for dirent/stat
/// so struct layouts match the platform exactly. Hand-declared extern structs
/// for these are prone to out-of-bounds writes (e.g. macOS `struct stat` is
/// 144 bytes and includes st_birthtimespec).
///
/// Zig 0.17.0 removed the `@cImport` builtin in favor of translate-c modules.
const std = @import("std");
const builtin = @import("builtin");

const c = @import("sessions_c");
const home = @import("home.zig");
const wsl = @import("wsl.zig");

/// Extract the modification time in seconds from a struct stat.
/// macOS uses st_mtimespec; Linux uses st_mtim.
fn statMtimeSec(st: c.struct_stat) i64 {
    if (builtin.os.tag == .macos) {
        return st.st_mtimespec.tv_sec;
    }
    return st.st_mtim.tv_sec;
}

/// Modification time in nanoseconds (sub-second precision, used to order
/// sessions that exit within the same second).
fn statMtimeNanos(st: c.struct_stat) i128 {
    if (builtin.os.tag == .macos) {
        return @as(i128, st.st_mtimespec.tv_sec) * std.time.ns_per_s + st.st_mtimespec.tv_nsec;
    }
    return @as(i128, st.st_mtim.tv_sec) * std.time.ns_per_s + st.st_mtim.tv_nsec;
}

/// `stat` wrapper.
///
/// On macOS x86_64 the C header aliases `stat` to `stat$INODE64` with an
/// `__asm` label. translate-c drops that alias, so `c.stat` would link to the
/// legacy 32-bit-inode variant and fill a different struct layout. Zig's
/// `std.c.stat` knows the platform suffix; other targets keep using the
/// translated declaration.
fn statPath(path: [:0]const u8, st: *c.struct_stat) c_int {
    if (builtin.os.tag == .macos and builtin.cpu.arch == .x86_64) {
        return std.c.stat(path.ptr, @ptrCast(st));
    }
    return c.stat(path.ptr, st);
}

/// `readdir_r` wrapper with the same macOS x86_64 `$INODE64` compatibility.
/// `std.c.readdir` returns a pointer into the DIR buffer; copy it into `entry`
/// so the callers keep the existing `struct dirent` handling.
fn readDirEntry(dir: *c.DIR, entry: *c.struct_dirent, result: *?*c.struct_dirent) c_int {
    if (builtin.os.tag == .macos and builtin.cpu.arch == .x86_64) {
        const e = std.c.readdir(@ptrCast(dir)) orelse {
            result.* = null;
            return 0;
        };
        entry.* = @as(*const c.struct_dirent, @ptrCast(e)).*;
        result.* = entry;
        return 0;
    }
    return c.readdir_r(dir, entry, result);
}

/// Current Unix time in seconds.
pub fn nowSeconds() i64 {
    return c.time(null);
}

/// Modification time of `path` in seconds since the Unix epoch, or null when
/// the file cannot be stat'ed. Used to order sessions by their last activity.
pub fn fileMtimeSeconds(path: []const u8) ?i64 {
    const a = std.heap.page_allocator;
    const z_path = a.dupeSentinel(u8, path, 0) catch return null;
    defer a.free(z_path);
    var st: c.struct_stat = undefined;
    if (statPath(z_path, &st) != 0) return null;
    return statMtimeSec(st);
}

/// Connect to a Unix socket and return the fd (caller closes it), or null
/// when the socket does not exist / refuses the connection.
///
/// Used by the session liveness probe and by `zeg web --serve` (the web
/// gateway forwards WebSocket messages to `<socket_dir>/<session>.sock`).
pub fn connectSocket(path: []const u8) ?i32 {
    const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM, 0);
    if (fd < 0) return null;

    var addr: c.struct_sockaddr_un = std.mem.zeroes(c.struct_sockaddr_un);
    addr.sun_family = c.AF_UNIX;
    const path_off = @offsetOf(c.struct_sockaddr_un, "sun_path");
    if (path.len >= addr.sun_path.len) {
        _ = c.close(fd);
        return null;
    }
    @memcpy(addr.sun_path[0..path.len], path);
    addr.sun_path[path.len] = 0;

    const addr_len: c.socklen_t = @intCast(path_off + path.len + 1);
    if (c.connect(fd, @ptrCast(&addr), addr_len) != 0) {
        _ = c.close(fd);
        return null;
    }
    return fd;
}

/// Check whether a Unix socket path is currently accepting connections.
/// A stale .sock file left behind by a dead server fails the connect probe,
/// so sessions with lingering socket files are not reported as running.
fn socketIsLive(path: []const u8) bool {
    const fd = connectSocket(path) orelse return false;
    _ = c.close(fd);
    return true;
}

/// Information about a session in merged listing.
pub const SessionEntry = struct {
    name: []const u8,
    age_seconds: u64,
    is_dead: bool,
};

/// Information about an active session.
pub const SessionInfo = struct {
    name: []const u8,
    age_seconds: u64,
};

/// Information about a resurrectable (saved) session.
pub const ResurrectableSessionInfo = struct {
    name: []const u8,
    age_seconds: u64,
};

/// Data root for saved EXITED sessions.
///
/// Session snapshots are recreatable runtime cache, so they live under
/// `$XDG_CACHE_HOME/zeg` (or `~/.cache/zeg`) instead of `~/.local/share/zeg`.
/// A legacy `~/.local/share/zeg/sessions` directory is moved there on first
/// use; if moving fails (e.g. a different filesystem), the legacy root is used
/// so no saved sessions are lost.
pub fn getSessionRootDir(allocator: std.mem.Allocator) ![]const u8 {
    const cache_root = home.findDefaultCacheDir(allocator) orelse return error.NoCacheDir;
    // Never move a developer's real session directory from a test process.
    if (builtin.is_test or migrateLegacySessions(allocator, cache_root)) return cache_root;
    allocator.free(cache_root);
    return legacyDataRoot(allocator);
}

/// Path of the saved-session directory (`<session-root>/sessions`).
pub fn getSessionDir(allocator: std.mem.Allocator) ![]const u8 {
    const root = try getSessionRootDir(allocator);
    defer allocator.free(root);
    return std.fmt.allocPrint(allocator, "{s}/sessions", .{root});
}

fn legacyDataRoot(allocator: std.mem.Allocator) ![]const u8 {
    const h: []const u8 = if (std.c.getenv("HOME")) |p| std.mem.span(p) else "/tmp";
    return std.fmt.allocPrint(allocator, "{s}/.local/share/zeg", .{h});
}

fn pathExists(allocator: std.mem.Allocator, path: []const u8) bool {
    const z = allocator.dupeSentinel(u8, path, 0) catch return false;
    defer allocator.free(z);
    var st: c.struct_stat = undefined;
    return statPath(z, &st) == 0;
}

/// Move a legacy `~/.local/share/zeg/sessions` into the cache root.
/// Returns true when the cache root is usable (already populated, nothing to
/// migrate, or migration succeeded).
fn migrateLegacySessions(allocator: std.mem.Allocator, cache_root: []const u8) bool {
    const old_root = legacyDataRoot(allocator) catch return true;
    defer allocator.free(old_root);
    const old_sessions = std.fmt.allocPrint(allocator, "{s}/sessions", .{old_root}) catch return true;
    defer allocator.free(old_sessions);
    if (!pathExists(allocator, old_sessions)) return true;

    const new_sessions = std.fmt.allocPrint(allocator, "{s}/sessions", .{cache_root}) catch return true;
    defer allocator.free(new_sessions);
    if (pathExists(allocator, new_sessions)) return true;

    home.ensureDirAll(allocator, cache_root);
    const z_old = allocator.dupeSentinel(u8, old_sessions, 0) catch return false;
    defer allocator.free(z_old);
    const z_new = allocator.dupeSentinel(u8, new_sessions, 0) catch return false;
    defer allocator.free(z_new);
    return std.c.rename(z_old.ptr, z_new.ptr) == 0;
}

/// Get the session socket directory. It is per-user (`$ZEG_SOCKET_DIR` when
/// set, else `$XDG_RUNTIME_DIR/zeg` when set, else `/tmp/zeg-<uid>`) so that
/// sessions are isolated between system users: another account cannot list or
/// connect to this user's sessions. Always ends with '/'.
///
/// WSL: DrvFs (`/mnt/<drive>/...`, the 9p mount of a Windows drive) has no
/// Unix sockets, so a directory pointing there is replaced by the per-user
/// native `/tmp/zeg-<uid>/` (with a one-time warning) instead of failing
/// outright.
pub fn getSocketDir(allocator: std.mem.Allocator) ![]const u8 {
    return sanitizeSocketDir(allocator, try resolveSocketDir(allocator));
}

/// Replace a socket directory that would not work with the per-user native
/// default. Today that is DrvFs (`/mnt/<drive>/...`) inside WSL, where binding
/// an AF_UNIX socket fails; the caller's `dir` is always freed.
fn sanitizeSocketDir(allocator: std.mem.Allocator, dir: []const u8) ![]const u8 {
    if (wsl.isDrvfsPath(dir)) {
        wsl.warnIfDrvfs(.socket_dir, dir);
        allocator.free(dir);
        return std.fmt.allocPrint(allocator, "/tmp/zeg-{d}/", .{c.getuid()});
    }
    return dir;
}

/// The socket directory the environment asks for, before WSL/DrvFs checks.
fn resolveSocketDir(allocator: std.mem.Allocator) ![]const u8 {
    if (std.c.getenv("ZEG_SOCKET_DIR")) |d| {
        const s = std.mem.span(d);
        if (s.len == 0) return allocator.dupe(u8, "/tmp/zeg/");
        if (s[s.len - 1] == '/') return allocator.dupe(u8, s);
        return std.fmt.allocPrint(allocator, "{s}/", .{s});
    }
    if (std.c.getenv("XDG_RUNTIME_DIR")) |d| {
        const s = std.mem.span(d);
        if (s.len > 0) return std.fmt.allocPrint(allocator, "{s}/zeg/", .{s});
    }
    return std.fmt.allocPrint(allocator, "/tmp/zeg-{d}/", .{c.getuid()});
}

/// Get a list of active sessions by scanning the socket directory for .sock files.
pub fn getSessions(allocator: std.mem.Allocator) !std.ArrayList(SessionInfo) {
    var result: std.ArrayList(SessionInfo) = .empty;
    errdefer result.deinit(allocator);

    const dir_path = try getSocketDir(allocator);
    defer allocator.free(dir_path);

    const z_dir = try allocator.dupeSentinel(u8, dir_path, 0);
    defer allocator.free(z_dir);

    const dir = c.opendir(z_dir) orelse return result;
    defer _ = c.closedir(dir);

    const now = c.time(null);

    var entry: c.struct_dirent = undefined;
    var entry_ptr: ?*c.struct_dirent = undefined;
    while (true) {
        const rc = readDirEntry(dir, &entry, &entry_ptr);
        if (rc != 0 or entry_ptr == null) break;

        const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&entry.d_name)), 0);
        if (name.len == 0) continue;

        // Match *.sock files
        if (!std.mem.endsWith(u8, name, ".sock")) continue;

        const session_name = name[0 .. name.len - ".sock".len];
        if (session_name.len == 0) continue;
        // Only names we could have created ourselves: anything else cannot be
        // reached through the session path builders and is ignored.
        if (!isValidSessionName(session_name)) continue;

        // Build full path for stat
        const full_path = try std.fmt.allocPrint(allocator, "{s}{s}", .{ dir_path, name });
        defer allocator.free(full_path);

        const z_path = try allocator.dupeSentinel(u8, full_path, 0);
        defer allocator.free(z_path);

        var st: c.struct_stat = undefined;
        if (statPath(z_path, &st) != 0) continue;
        // Only report the current user's sessions, even if the socket dir is
        // shared via `ZEG_SOCKET_DIR`.
        if (st.st_uid != c.getuid()) continue;

        // Skip stale sockets — a dead server can leave its .sock file behind,
        // which would otherwise be reported as a running session.
        if (!socketIsLive(full_path)) continue;

        const age: u64 = @max(0, @as(u64, @intCast(now - statMtimeSec(st))));

        try result.append(allocator, .{
            .name = try allocator.dupe(u8, session_name),
            .age_seconds = age,
        });
    }

    return result;
}

/// Get a list of resurrectable sessions from the session serialization directory.
pub fn getResurrectableSessions(allocator: std.mem.Allocator) !std.ArrayList(ResurrectableSessionInfo) {
    // Scan the sessions directory for subdirectories containing session.json
    var result: std.ArrayList(ResurrectableSessionInfo) = .empty;
    errdefer result.deinit(allocator);

    const dir_path = try getSessionDir(allocator);
    defer allocator.free(dir_path);

    const z_dir = try allocator.dupeSentinel(u8, dir_path, 0);
    defer allocator.free(z_dir);

    const dir = c.opendir(z_dir) orelse return result;
    defer _ = c.closedir(dir);

    const now = c.time(null);

    var entry: c.struct_dirent = undefined;
    var entry_ptr: ?*c.struct_dirent = undefined;
    while (true) {
        const rc = readDirEntry(dir, &entry, &entry_ptr);
        if (rc != 0 or entry_ptr == null) break;

        const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&entry.d_name)), 0);
        if (name.len == 0) continue;

        // Skip . and .. and .sock files and hidden dirs
        if (name[0] == '.') continue;

        // Check if it's a directory with a session.json inside
        const session_json_path = try std.fmt.allocPrint(allocator, "{s}/{s}/session.json", .{ dir_path, name });
        defer allocator.free(session_json_path);

        const z_json = try allocator.dupeSentinel(u8, session_json_path, 0);
        defer allocator.free(z_json);

        var st: c.struct_stat = undefined;
        if (statPath(z_json, &st) != 0) continue;

        const age: u64 = @max(0, @as(u64, @intCast(now - statMtimeSec(st))));

        try result.append(allocator, .{
            .name = try allocator.dupe(u8, name),
            .age_seconds = age,
        });
    }

    return result;
}

/// Default number of EXITED (resurrectable) sessions to keep on disk.
pub const DEFAULT_EXITED_SESSIONS_LIMIT: usize = 10;
/// Upper bound accepted for the `exited_sessions_limit` config option.
pub const MAX_EXITED_SESSIONS_LIMIT: usize = 99;

const ExitedSession = struct {
    name: []u8,
    mtime: i128,
};

/// Prune saved EXITED sessions beyond `keep`, using the default data/socket
/// directories. Newest sessions (by `session.json` mtime) are kept; live
/// sessions (still accepting connections) are never touched.
pub fn pruneExitedSessions(keep: usize) void {
    const a = std.heap.page_allocator;
    const sessions_dir = getSessionDir(a) catch return;
    defer a.free(sessions_dir);
    const socket_dir = getSocketDir(a) catch return;
    defer a.free(socket_dir);
    pruneExitedSessionsIn(a, sessions_dir, socket_dir, keep);
}

/// Prune implementation with explicit directories (testable).
/// `sessions_dir` contains one sub-directory per saved session; `socket_dir`
/// is the live-session socket directory (ending with '/').
pub fn pruneExitedSessionsIn(
    allocator: std.mem.Allocator,
    sessions_dir: []const u8,
    socket_dir: []const u8,
    keep: usize,
) void {
    const max_keep = @min(keep, MAX_EXITED_SESSIONS_LIMIT);

    var list: std.ArrayList(ExitedSession) = .empty;
    defer {
        for (list.items) |e| allocator.free(e.name);
        list.deinit(allocator);
    }

    const z_dir = allocator.dupeSentinel(u8, sessions_dir, 0) catch return;
    defer allocator.free(z_dir);
    const dir = c.opendir(z_dir.ptr) orelse return;
    defer _ = c.closedir(dir);

    var entry: c.struct_dirent = undefined;
    var entry_ptr: ?*c.struct_dirent = undefined;
    while (true) {
        const rc = readDirEntry(dir, &entry, &entry_ptr);
        if (rc != 0 or entry_ptr == null) break;

        const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&entry.d_name)), 0);
        if (name.len == 0 or name[0] == '.') continue;
        if (!isValidSessionName(name)) continue;

        // Only directories holding a saved session.json are candidates.
        const json_path = std.fmt.allocPrint(allocator, "{s}/{s}/session.json", .{ sessions_dir, name }) catch continue;
        defer allocator.free(json_path);
        const z_json = allocator.dupeSentinel(u8, json_path, 0) catch continue;
        defer allocator.free(z_json);
        var st: c.struct_stat = undefined;
        if (statPath(z_json, &st) != 0) continue;

        // A live session is not EXITED yet: its saved data may be needed if it
        // detaches/exits later, so never prune it.
        const sock_path = std.fmt.allocPrint(allocator, "{s}{s}.sock", .{ socket_dir, name }) catch continue;
        defer allocator.free(sock_path);
        if (socketIsLive(sock_path)) continue;

        const owned_name = allocator.dupe(u8, name) catch continue;
        list.append(allocator, .{
            .name = owned_name,
            .mtime = statMtimeNanos(st),
        }) catch {
            allocator.free(owned_name);
            continue;
        };
    }

    if (list.items.len <= max_keep) return;

    // Newest first; ties are broken by name for determinism.
    std.mem.sort(ExitedSession, list.items, {}, struct {
        fn lessThan(_: void, a: ExitedSession, b: ExitedSession) bool {
            if (a.mtime != b.mtime) return a.mtime > b.mtime;
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);

    for (list.items[max_keep..]) |e| removeSessionDirAt(sessions_dir, e.name);
}

/// Remove `<sessions_dir>/<name>` (the saved data directory of one session).
fn removeSessionDirAt(sessions_dir: []const u8, name: []const u8) void {
    if (!isValidSessionName(name)) return;
    const a = std.heap.page_allocator;
    const dir = std.fmt.allocPrint(a, "{s}/{s}", .{ sessions_dir, name }) catch return;
    defer a.free(dir);
    removeDirectoryTree(dir);
}

/// Merge active and resurrectable sessions into a single listing.
/// Active sessions appear with `is_dead = false`; resurrectable sessions
/// without a corresponding active socket appear with `is_dead = true`.
pub fn listSessions(allocator: std.mem.Allocator) !std.ArrayList(SessionEntry) {
    var result: std.ArrayList(SessionEntry) = .empty;
    errdefer result.deinit(allocator);

    var active = try getSessions(allocator);
    defer {
        for (active.items) |s| allocator.free(s.name);
        active.deinit(allocator);
    }

    var resurrectable = try getResurrectableSessions(allocator);
    defer {
        for (resurrectable.items) |s| allocator.free(s.name);
        resurrectable.deinit(allocator);
    }

    for (active.items) |s| {
        try result.append(allocator, .{
            .name = try allocator.dupe(u8, s.name),
            .age_seconds = s.age_seconds,
            .is_dead = false,
        });
    }

    for (resurrectable.items) |rs| {
        const has_active = for (active.items) |as| {
            if (std.mem.eql(u8, rs.name, as.name)) break true;
        } else false;

        if (!has_active) {
            try result.append(allocator, .{
                .name = try allocator.dupe(u8, rs.name),
                .age_seconds = rs.age_seconds,
                .is_dead = true,
            });
        }
    }

    return result;
}

/// Recursively remove a directory tree, using dirent d_type to avoid stat().
fn removeDirectoryTree(path: []const u8) void {
    const a = std.heap.page_allocator;
    const z_path = a.dupeSentinel(u8, path, 0) catch return;
    defer a.free(z_path);

    const dir = c.opendir(z_path) orelse return;
    defer _ = c.closedir(dir);

    var entry: c.struct_dirent = undefined;
    var entry_ptr: ?*c.struct_dirent = undefined;
    while (true) {
        const rc = readDirEntry(dir, &entry, &entry_ptr);
        if (rc != 0 or entry_ptr == null) break;

        const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&entry.d_name)), 0);
        if (name.len == 0) continue;
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;

        const full_path = std.fmt.allocPrint(a, "{s}/{s}", .{ path, name }) catch continue;
        defer a.free(full_path);

        const z_full = a.dupeSentinel(u8, full_path, 0) catch continue;
        defer a.free(z_full);

        if (entry.d_type == 4) { // DT_DIR
            removeDirectoryTree(full_path);
        } else {
            _ = c.unlink(z_full);
        }
    }

    _ = c.rmdir(z_path);
}

/// Remove saved session data from disk (session.json and metadata).
/// This is a no-op if the data directory doesn't exist, or if `name` is not a
/// valid session name (it becomes a path component and is fed to a recursive
/// delete, so it must never escape the sessions directory).
pub fn removeSessionData(name: []const u8) void {
    if (!isValidSessionName(name)) return;
    const a = std.heap.page_allocator;
    const sessions_dir = getSessionDir(a) catch return;
    defer a.free(sessions_dir);
    const session_dir = std.fmt.allocPrint(a, "{s}/{s}", .{ sessions_dir, name }) catch return;
    defer a.free(session_dir);
    removeDirectoryTree(session_dir);
}

/// Whether `name` is safe to use as a session name.
///
/// A session name is used verbatim in three path positions:
///
/// * `<socket_dir>/<name>.sock`
/// * `<sessions_dir>/<name>/session.json`
/// * `removeDirectoryTree(<sessions_dir>/<name>)`
///
/// so a name containing a path separator or a `..` component would read,
/// write or **recursively delete** outside the per-user directories. Names
/// arrive from the CLI, from web clients (`rename_session` / `switch_session`)
/// and from plugins, so validate them at every one of those boundaries.
pub fn isValidSessionName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |ch| {
        if (std.ascii.isAlphanumeric(ch)) continue;
        switch (ch) {
            '-', '_', '.', '@', '+' => {},
            else => return false,
        }
    }
    // A leading '-' would be parsed as an option by `zeg`/`pgrep`, and a
    // leading '.' would hide the session from the listings.
    return name[0] != '-' and name[0] != '.';
}

test "zeg utils sessions SessionInfo 构造" {
    const si = SessionInfo{ .name = "main", .age_seconds = 60 };
    try std.testing.expectEqual(@as(u64, 60), si.age_seconds);
    try std.testing.expectEqualStrings("main", si.name);
}

test "zeg utils sessions getSessions 扫描目录" {
    var sessions = try getSessions(std.testing.allocator);
    defer {
        for (sessions.items) |s| std.testing.allocator.free(s.name);
        sessions.deinit(std.testing.allocator);
    }
    // Expected: might have 0 sessions (no real sessions dir in test env)
    // This test just verifies no crash and correct type
    try std.testing.expect(sessions.items.len >= 0);
}

test "zeg utils sessions getSessionDir 返回路径" {
    const dir = try getSessionDir(std.testing.allocator);
    defer std.testing.allocator.free(dir);
    try std.testing.expect(dir.len > 0);
}

test "zeg utils sessions DrvFs 上的 socket 目录回退到原生 /tmp" {
    const a = std.testing.allocator;
    // Windows drive mount (WSL): no Unix sockets there, so the per-user
    // native default is used instead.
    const fallback = try sanitizeSocketDir(a, try a.dupe(u8, "/mnt/c/Users/alice/AppData/zeg/"));
    defer a.free(fallback);
    try std.testing.expect(std.mem.startsWith(u8, fallback, "/tmp/zeg-"));
    try std.testing.expect(fallback[fallback.len - 1] == '/');

    // Native paths are returned untouched (same pointer, no extra allocation).
    const native = try a.dupe(u8, "/run/user/1000/zeg/");
    const kept = try sanitizeSocketDir(a, native);
    defer a.free(kept);
    try std.testing.expectEqualStrings("/run/user/1000/zeg/", kept);
}

test "zeg utils sessions removeSessionData 删除不存在的会话" {
    // Should be a no-op without crashing
    removeSessionData("nonexistent-session-zz-test");
}

test "zeg utils sessions pruneExitedSessionsIn 保留最新 N 个已退出会话" {
    const a = std.testing.allocator;
    // Unique per test process: several test binaries run in parallel.
    var root_buf: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, "/tmp/zeg-prune-test-{d}", .{c.getpid()});
    const sessions_dir = try std.fmt.allocPrint(a, "{s}/sessions", .{root});
    defer a.free(sessions_dir);
    const socket_dir = try std.fmt.allocPrint(a, "{s}/sockets/", .{root});
    defer a.free(socket_dir);
    defer removeDirectoryTree(root);
    const root_z = try a.dupeSentinel(u8, root, 0);
    defer a.free(root_z);
    const sessions_z = try a.dupeSentinel(u8, sessions_dir, 0);
    defer a.free(sessions_z);
    const sockets_z = try a.dupeSentinel(u8, socket_dir, 0);
    defer a.free(sockets_z);
    _ = c.mkdir(root_z.ptr, 0o755);
    _ = c.mkdir(sessions_z.ptr, 0o755);
    _ = c.mkdir(sockets_z.ptr, 0o755);

    const names = [_][]const u8{ "old", "mid", "new" };
    for (names, 0..) |name, i| {
        const dir_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ sessions_dir, name });
        defer a.free(dir_path);
        const z_dir_path = try a.dupeSentinel(u8, dir_path, 0);
        defer a.free(z_dir_path);
        _ = c.mkdir(z_dir_path.ptr, 0o755);

        const json_path = try std.fmt.allocPrint(a, "{s}/session.json", .{dir_path});
        defer a.free(json_path);
        const z_json = try a.dupeSentinel(u8, json_path, 0);
        defer a.free(z_json);
        const fd = c.open(z_json.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC, @as(c.mode_t, 0o600));
        if (fd >= 0) {
            _ = c.write(fd, "{}", 2);
            _ = c.close(fd);
        }
        // Explicit, distinct mtimes so the order is deterministic.
        var times = [2]c.struct_timespec{
            .{ .tv_sec = 1000 + @as(i64, @intCast(i)), .tv_nsec = 0 },
            .{ .tv_sec = 1000 + @as(i64, @intCast(i)), .tv_nsec = 0 },
        };
        _ = c.utimensat(c.AT_FDCWD, z_json.ptr, &times, 0);
    }

    // "old" has a live socket: it is not EXITED and must never be pruned.
    const live_sock_path = try std.fmt.allocPrint(a, "{s}old.sock", .{socket_dir});
    defer a.free(live_sock_path);
    const live_sock_z = try a.dupeSentinel(u8, live_sock_path, 0);
    defer a.free(live_sock_z);
    const lfd = c.socket(c.AF_UNIX, c.SOCK_STREAM, 0);
    try std.testing.expect(lfd >= 0);
    defer _ = c.close(lfd);
    var addr: c.struct_sockaddr_un = std.mem.zeroes(c.struct_sockaddr_un);
    addr.sun_family = c.AF_UNIX;
    @memcpy(addr.sun_path[0..live_sock_path.len], live_sock_path);
    addr.sun_path[live_sock_path.len] = 0;
    const addr_len: c.socklen_t = @intCast(@offsetOf(c.struct_sockaddr_un, "sun_path") + live_sock_path.len + 1);
    try std.testing.expect(c.bind(lfd, @ptrCast(&addr), addr_len) == 0);
    try std.testing.expect(c.listen(lfd, 1) == 0);

    pruneExitedSessionsIn(a, sessions_dir, socket_dir, 1);

    // Newest exited session is kept, "mid" is pruned, and the live one stays.
    const old_json = try std.fmt.allocPrint(a, "{s}/old/session.json", .{sessions_dir});
    defer a.free(old_json);
    const mid_json = try std.fmt.allocPrint(a, "{s}/mid/session.json", .{sessions_dir});
    defer a.free(mid_json);
    const new_json = try std.fmt.allocPrint(a, "{s}/new/session.json", .{sessions_dir});
    defer a.free(new_json);

    try std.testing.expect(fileMtimeSeconds(old_json) != null);
    try std.testing.expect(fileMtimeSeconds(mid_json) == null);
    try std.testing.expect(fileMtimeSeconds(new_json) != null);
}

test "zeg utils sessions isValidSessionName 拒绝路径穿越" {
    for ([_][]const u8{ "default", "main", "ztest-session-01", "a.b", "a@b", "a+b", "a_b", "a-b", "1" }) |ok| {
        try std.testing.expect(isValidSessionName(ok));
    }
    for ([_][]const u8{
        "",
        "..",
        ".",
        "../..",
        "a/b",
        "a\\b",
        "/etc/passwd",
        "../../etc/x",
        "a\x00b",
        "a\nb",
        "-s",
        ".hidden",
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    }) |bad| {
        try std.testing.expect(!isValidSessionName(bad));
    }
}
