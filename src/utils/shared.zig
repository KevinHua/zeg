/// Shared utility functions.

const std = @import("std");

/// POSIX permission helper.
const C = struct {
    extern "c" fn chmod(path: [*:0]const u8, mode: u32) i32;
};

/// Set POSIX file permissions on a path.
pub fn setPermissions(path: []const u8, mode: u32) !void {
    const z = try std.calloc.dupeSentinel(u8, path, 0);
    defer std.calloc.free(z);
    if (C.chmod(z, mode) < 0) return error.PermissionDenied;
}

/// Set a value once, returning the old value.
pub fn setOnce(comptime T: type, dest: *T, value: T) T {
    const old = dest.*;
    dest.* = value;
    return old;
}

/// Check if running in test mode.
pub fn isTest() bool {
    return @import("builtin").is_test;
}

/// Get a monotonically increasing counter value.
///
/// `u64` rather than `i128`: Zig only offers `@atomicRmw` up to 64 bits on
/// x86_64, and the baseline CPU used for cross builds has no 128-bit atomics.
/// The function is only used by tests, but an `i128` counter breaks
/// `zig build test -Dtarget=x86_64-linux-*` at compile time.
pub fn nowMs() u64 {
    const S = struct {
        var counter: u64 = 0;
    };
    return @atomicRmw(u64, &S.counter, .Add, 1, .monotonic);
}

/// Clean a string by removing control characters and line breaks.
/// Caller owns the returned memory.
pub fn cleanString(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    // First pass: count bytes to keep
    var count: usize = 0;
    for (input) |byte| {
        const keep = (byte >= 0x20 and byte <= 0x7e) or byte >= 0xa0;
        if (keep and byte != '\n' and byte != '\r') {
            count += 1;
        }
    }

    // Second pass: copy kept bytes
    var result = try allocator.alloc(u8, count);
    var out: usize = 0;
    for (input) |byte| {
        const keep = (byte >= 0x20 and byte <= 0x7e) or byte >= 0xa0;
        if (keep and byte != '\n' and byte != '\r') {
            result[out] = byte;
            out += 1;
        }
    }
    return result;
}

/// Compute version number from a semver string (e.g., "0.40.0" -> 400000).
/// Pads each segment to 2 digits: major*10000 + minor*100 + patch.
pub fn versionNumber(version: []const u8) usize {
    // Strip pre-release suffix
    const dash = std.mem.lastIndexOfScalar(u8, version, '-');
    const ver = if (dash) |d| version[0..d] else version;

    // Collect up to 3 semver parts, then reverse-index: patch*100^0 + minor*100^1 + major*100^2
    var parts: [3][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, ver, '.');
    while (it.next()) |part| : (n += 1) {
        if (n >= 3) break;
        parts[n] = part;
    }

    var result: usize = 0;
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const idx = n - 1 - i;
        const num = std.fmt.parseUnsigned(usize, parts[idx], 10) catch 0;
        result += std.math.pow(usize, 100, i) * num;
    }
    return result;
}

/// Default ANSI 8-bit color constants (matches zeg's palette).
pub const colors = struct {
    pub const WHITE: u8 = 255;
    pub const GREEN: u8 = 154;
    pub const GRAY: u8 = 238;
    pub const BRIGHT_GRAY: u8 = 245;
    pub const RED: u8 = 124;
    pub const ORANGE: u8 = 166;
    pub const BLACK: u8 = 16;
    pub const MAGENTA: u8 = 201;
    pub const CYAN: u8 = 51;
    pub const YELLOW: u8 = 226;
    pub const BLUE: u8 = 45;
    pub const PURPLE: u8 = 99;
    pub const GOLD: u8 = 136;
    pub const SILVER: u8 = 245;
    pub const PINK: u8 = 207;
    pub const BROWN: u8 = 215;
};

test "zeg utils shared setOnce 基本功能" {
    var x: i32 = 5;
    const old = setOnce(i32, &x, 10);
    try std.testing.expectEqual(@as(i32, 5), old);
    try std.testing.expectEqual(@as(i32, 10), x);
}

test "zeg utils shared nowMs 单调递增" {
    const t1 = nowMs();
    const t2 = nowMs();
    try std.testing.expect(t2 >= t1);
}

test "zeg utils shared versionNumber 基本功能" {
    try std.testing.expectEqual(@as(usize, 0), versionNumber("0.0.0"));
    try std.testing.expectEqual(@as(usize, 10000), versionNumber("1.0.0"));
    try std.testing.expectEqual(@as(usize, 100), versionNumber("0.1.0"));
    try std.testing.expectEqual(@as(usize, 1), versionNumber("0.0.1"));
    try std.testing.expectEqual(@as(usize, 4000), versionNumber("0.40.0"));
}

test "zeg utils shared versionNumber pre-release 后缀" {
    try std.testing.expectEqual(versionNumber("0.40.0"), versionNumber("0.40.0-dev"));
}

test "zeg utils shared cleanString 移除控制字符" {
    const alloc = std.testing.allocator;
    const result = try cleanString(alloc, "hello\x00world\nnext");
    defer alloc.free(result);
    try std.testing.expectEqualStrings("helloworldnext", result);
}
