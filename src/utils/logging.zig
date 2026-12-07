/// Logging utilities — file-based logging and atomic file operations.

const std = @import("std");

const log_max_bytes: u64 = 1024 * 1024 * 16; // 16 MiB per log

/// POSIX C declarations for file operations.
const C = struct {
    extern "c" fn open(path: [*:0]const u8, flags: i32, ...) i32;
    extern "c" fn close(fd: i32) i32;
    extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
    extern "c" fn mkdir(path: [*:0]const u8, mode: u16) i32;
    extern "c" fn chmod(path: [*:0]const u8, mode: u32) i32;
    extern "c" fn unlink(path: [*:0]const u8) i32;
    extern "c" fn getuid() u32;
    extern "c" fn getenv(name: [*:0]const u8) ?[*:0]u8;
    extern "c" fn time(t: ?*i64) i64;
};

/// Compute tmp dir: $TMPDIR/zeg-<uid>
fn getZegTmpDir(allocator: std.mem.Allocator) ![]u8 {
    const uid = C.getuid();
    const tmp = if (C.getenv("TMPDIR")) |p| std.mem.span(p) else "/tmp";
    return std.fmt.allocPrint(allocator, "{s}/zeg-{d}", .{ tmp, uid });
}

fn getZegLogDir(allocator: std.mem.Allocator) ![]u8 {
    const tmp_dir = try getZegTmpDir(allocator);
    defer allocator.free(tmp_dir);
    return std.fmt.allocPrint(allocator, "{s}/zeg-log", .{tmp_dir});
}

/// Per-process session name. When set, diagnostics go to `zeg-<session>.log`
/// instead of the shared `zeg.log`, so concurrent servers don't interleave.
var session_buf: [128]u8 = undefined;
var session_len: usize = 0;

/// Route this process's diagnostics to a session-specific log file.
pub fn setSession(name: []const u8) void {
    const n = @min(name.len, session_buf.len);
    @memcpy(session_buf[0..n], name[0..n]);
    session_len = n;
}

fn getZegLogFile(allocator: std.mem.Allocator) ![]u8 {
    const log_dir = try getZegLogDir(allocator);
    defer allocator.free(log_dir);
    if (session_len > 0) {
        return std.fmt.allocPrint(allocator, "{s}/zeg-{s}.log", .{ log_dir, session_buf[0..session_len] });
    }
    return std.fmt.allocPrint(allocator, "{s}/zeg.log", .{log_dir});
}

/// Open (append) this process's stderr log file so panics and uncaught errors
/// from a daemonized server are not lost to /dev/null. Returns -1 on failure.
pub fn openStderrLog() i32 {
    const a = std.heap.page_allocator;
    const log_dir = getZegLogDir(a) catch return -1;
    defer a.free(log_dir);
    const path = if (session_len > 0)
        std.fmt.allocPrint(a, "{s}/zeg-{s}.stderr.log", .{ log_dir, session_buf[0..session_len] }) catch return -1
    else
        std.fmt.allocPrint(a, "{s}/zeg.stderr.log", .{log_dir}) catch return -1;
    defer a.free(path);
    const z = a.dupeSentinel(u8, path, 0) catch return -1;
    defer a.free(z);
    return C.open(z, @bitCast(std.posix.O{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }), @as(c_int, 0o600));
}

/// Configure the logger — creates log directory and file.
pub fn configureLogger() void {
    const a = std.heap.page_allocator;

    if (getZegTmpDir(a)) |dir| {
        defer a.free(dir);
        const z = a.dupeSentinel(u8, dir, 0) catch return;
        defer a.free(z);
        _ = C.mkdir(z, 0o700);
        _ = C.chmod(z, 0o700);
    } else |_| {}

    if (getZegLogDir(a)) |dir| {
        defer a.free(dir);
        const z = a.dupeSentinel(u8, dir, 0) catch return;
        defer a.free(z);
        _ = C.mkdir(z, 0o700);
        _ = C.chmod(z, 0o700);
    } else |_| {}

    if (getZegLogFile(a)) |f| {
        defer a.free(f);
        atomicCreateFile(f) catch {};
    } else |_| {}
}

/// Atomically create (or open for append) a file with restricted permissions.
pub fn atomicCreateFile(file_path: []const u8) !void {
    const a = std.heap.page_allocator;
    const z = try a.dupeSentinel(u8, file_path, 0);
    defer a.free(z);
    const fd = C.open(z, @bitCast(std.posix.O{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }), @as(c_int, 0o600));
    if (fd < 0) return error.FileCreateFailed;
    _ = C.close(fd);
}

/// Atomically create a directory with restricted permissions.
pub fn atomicCreateDir(dir_path: []const u8) !void {
    const a = std.heap.page_allocator;
    const z = try a.dupeSentinel(u8, dir_path, 0);
    defer a.free(z);
    _ = C.mkdir(z, 0o700);
    _ = C.chmod(z, 0o700);
}

/// Set POSIX file permissions.
pub fn setPermissions(path: []const u8, mode: u32) !void {
    const a = std.heap.page_allocator;
    const z = try a.dupeSentinel(u8, path, 0);
    defer a.free(z);
    if (C.chmod(z, mode) < 0) return error.PermissionDenied;
}

/// Write debug data to a per-terminal log file.
pub fn debugToFile(message: []const u8, terminal_id: i32) !void {
    const a = std.heap.page_allocator;
    const log_dir = try getZegLogDir(a);
    defer a.free(log_dir);

    const path = try std.fmt.allocPrint(a, "{s}/zeg-{d}.log", .{ log_dir, terminal_id });
    defer a.free(path);

    const z = try a.dupeSentinel(u8, path, 0);
    defer a.free(z);
    const fd = C.open(z, @bitCast(std.posix.O{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }), @as(c_int, 0o600));
    if (fd < 0) return error.FileCreateFailed;
    defer _ = C.close(fd);
    _ = C.write(fd, message.ptr, message.len);
}

/// Write a log message to the main zeg.log file.
pub fn logToFile(level: []const u8, module: []const u8, message: []const u8) void {
    const a = std.heap.page_allocator;

    const log_file = getZegLogFile(a) catch return;
    defer a.free(log_file);

    const ts: i64 = C.time(null);
    const line = std.fmt.allocPrint(a, "{s:<6} |{s:<25}| {d} {s} {s}\n", .{
        level, module, ts, "main", message,
    }) catch return;
    defer a.free(line);

    const z = a.dupeSentinel(u8, log_file, 0) catch return;
    defer a.free(z);
    const fd = C.open(z, @bitCast(std.posix.O{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }), @as(c_int, 0o600));
    if (fd < 0) return;
    defer _ = C.close(fd);
    _ = C.write(fd, line.ptr, line.len);
}

// ---------------------------------------------------------------------------
// Leveled logger
// ---------------------------------------------------------------------------

/// Message severity, most severe first. A message is emitted when its level is
/// at or below the configured minimum (`ZEG_LOG_LEVEL`, default `.info`).
pub const Level = enum(u8) {
    err = 0,
    warn = 1,
    info = 2,
    debug = 3,
    trace = 4,

    /// Parse a level name (`error`/`warn`/`info`/`debug`/`trace`).
    /// Returns null for unrecognised names.
    pub fn fromName(name: []const u8) ?Level {
        if (std.ascii.eqlIgnoreCase(name, "error") or std.ascii.eqlIgnoreCase(name, "err")) return .err;
        if (std.ascii.eqlIgnoreCase(name, "warn") or std.ascii.eqlIgnoreCase(name, "warning")) return .warn;
        if (std.ascii.eqlIgnoreCase(name, "info")) return .info;
        if (std.ascii.eqlIgnoreCase(name, "debug")) return .debug;
        if (std.ascii.eqlIgnoreCase(name, "trace")) return .trace;
        return null;
    }
};

/// Minimum level that gets written. `null` disables logging entirely.
var min_level: ?Level = .info;
/// Also mirror log lines to stderr (handy with `--no-daemon`).
var mirror_stderr: bool = false;
var initialized: bool = false;

/// Create the per-user log directory/file and read the level configuration
/// from the environment. Safe to call more than once; only the first call has
/// an effect. Reads `ZEG_LOG_LEVEL` (trace|debug|info|warn|error|off, default
/// info) and `ZEG_LOG_STDERR` (1/true to also print to stderr).
pub fn init() void {
    if (initialized) return;
    initialized = true;
    configureLogger();

    if (C.getenv("ZEG_LOG_LEVEL")) |v| {
        const s = std.mem.span(v);
        if (std.ascii.eqlIgnoreCase(s, "off") or std.ascii.eqlIgnoreCase(s, "none")) {
            min_level = null;
        } else if (Level.fromName(s)) |lvl| {
            min_level = lvl;
        }
    }
    if (C.getenv("ZEG_LOG_STDERR")) |v| {
        const s = std.mem.span(v);
        mirror_stderr = s.len > 0 and !std.mem.eql(u8, s, "0") and !std.ascii.eqlIgnoreCase(s, "false");
    }
}

/// Override the minimum level at runtime (e.g. from the `--debug` flag).
pub fn setLevel(level: Level) void {
    min_level = level;
}

/// Enable/disable mirroring log lines to stderr.
pub fn setMirrorStderr(on: bool) void {
    mirror_stderr = on;
}

fn enabled(comptime level: Level) bool {
    const m = min_level orelse return false;
    return @intFromEnum(level) <= @intFromEnum(m);
}

/// Emit a diagnostic message. The format arguments are only evaluated when the
/// level is enabled; the line is written to the per-user log file and, when
/// `ZEG_LOG_STDERR` is set, mirrored to stderr as well.
///
/// This is the replacement for bare `std.debug.print` in server code so that
/// diagnostics honour a log level and land in `zeg.log` instead of the
/// terminal (which would corrupt the TUI when running `--no-daemon`).
pub fn log(comptime level: Level, comptime module: []const u8, comptime fmt: []const u8, args: anytype) void {
    if (!enabled(level)) return;
    const a = std.heap.page_allocator;
    const msg = std.fmt.allocPrint(a, fmt, args) catch return;
    defer a.free(msg);
    logToFile(@tagName(level), module, msg);
    if (mirror_stderr) {
        std.debug.print("[{s}] {s}: {s}\n", .{ @tagName(level), module, msg });
    }
}

test "zeg utils logging configureLogger 调用" {
    configureLogger();
}

test "zeg utils logging Level.fromName" {
    try std.testing.expectEqual(Level.err, Level.fromName("error").?);
    try std.testing.expectEqual(Level.warn, Level.fromName("WARN").?);
    try std.testing.expectEqual(Level.info, Level.fromName("info").?);
    try std.testing.expectEqual(Level.debug, Level.fromName("debug").?);
    try std.testing.expectEqual(Level.trace, Level.fromName("trace").?);
    try std.testing.expectEqual(@as(?Level, null), Level.fromName("bogus"));
}

test "zeg utils logging log 不崩溃且尊重级别" {
    // `log` must never panic regardless of the configured level; at the default
    // level the trace call is a no-op.
    log(.warn, "test", "value={d}", .{42});
    log(.trace, "test", "hot path n={d}", .{1});
}

test "zeg utils logging atomicCreateFile 创建临时文件" {
    try atomicCreateFile("/tmp/zeg-log-test.tmp");
    const a = std.heap.page_allocator;
    const z = a.dupeSentinel(u8, "/tmp/zeg-log-test.tmp", 0) catch return;
    defer a.free(z);
    _ = C.unlink(z);
}
