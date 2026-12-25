/// Shared CLI stdout/env helpers.
const std = @import("std");

/// Environment value as a borrowed slice, or null when unset/empty.
/// The returned slice points into the process environment and lives as long as
/// the process, so there is nothing to free.
pub fn envValue(name: [*:0]const u8) ?[]const u8 {
    const raw = std.c.getenv(name) orelse return null;
    const text = std.mem.span(raw);
    return if (text.len == 0) null else text;
}

/// Format seconds into a short human-readable string (e.g. "5s", "3m", "2h", "1d").
/// Writes into the caller-provided buffer and returns the used slice.
pub fn formatDuration(seconds: u64, buf: *[32]u8) []const u8 {
    if (seconds < 60) {
        return std.fmt.bufPrint(buf, "{d}s", .{seconds}) catch buf[0..0];
    } else if (seconds < 3600) {
        return std.fmt.bufPrint(buf, "{d}m", .{seconds / 60}) catch buf[0..0];
    } else if (seconds < 86400) {
        return std.fmt.bufPrint(buf, "{d}h", .{seconds / 3600}) catch buf[0..0];
    } else {
        return std.fmt.bufPrint(buf, "{d}d", .{seconds / 86400}) catch buf[0..0];
    }
}

/// Write normal command output (help, version, listings) to stdout, so it can
/// be redirected or piped. Diagnostics and errors stay on stderr.
pub fn stdoutPrint(comptime fmt: []const u8, args: anytype) void {
    const Cw = struct {
        extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
    };
    var buf: [16 * 1024]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
    var written: usize = 0;
    while (written < s.len) {
        const n = Cw.write(1, s.ptr + written, s.len - written);
        if (n <= 0) return;
        written += @as(usize, @intCast(n));
    }
}

/// Write bytes to stdout, preserving the original help text exactly when
/// color is disabled.
pub fn stdoutWriteAll(bytes: []const u8) void {
    const Cw = struct {
        extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
    };
    var written: usize = 0;
    while (written < bytes.len) {
        const n = Cw.write(1, bytes.ptr + written, bytes.len - written);
        if (n <= 0) return;
        written += @as(usize, @intCast(n));
    }
}
