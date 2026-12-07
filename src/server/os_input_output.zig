/// OS I/O abstraction — platform-specific terminal operations.

const std = @import("std");
const builtin = @import("builtin");

const TIOCSWINSZ: u64 = switch (builtin.os.tag) {
    .linux => 0x5414,
    else => 0x80087467, // macOS _IOW('t', 103, struct winsize)
};

/// C system call declarations.
pub const C = struct {
    // Zig 0.17's `@hasDecl` only reports public declarations; keep these pub so
    // the compile-time presence check in the tests below keeps working.
    pub extern "c" fn ioctl(fd: i32, request: u64, ...) i32;
    pub extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
};

/// Server OS API — platform-specific terminal operations.
pub const ServerOsApi = struct {
    /// No-op init for compatibility with server.zig's initialization pattern.
    pub fn init(_: std.mem.Allocator) ServerOsApi {
        return .{};
    }

    /// Set terminal window size via TIOCSWINSZ ioctl.
    ///
    /// Applies the given dimensions to the PTY associated with `fd`. The
    /// ioctl number is platform-specific: Linux uses `0x5414`, macOS (Darwin)
    /// uses `0x80087467`.
    pub fn setTerminalSize(fd: i32, cols: u16, rows: u16, width_px: u16, height_px: u16) void {
        const Winsize = extern struct {
            ws_row: u16,
            ws_col: u16,
            ws_xpixel: u16,
            ws_ypixel: u16,
        };
        var ws = Winsize{
            .ws_row = rows,
            .ws_col = cols,
            .ws_xpixel = width_px,
            .ws_ypixel = height_px,
        };
        _ = C.ioctl(fd, TIOCSWINSZ, &ws);
    }

    /// Write bytes to a file descriptor (non-blocking).
    ///
    /// Returns the number of bytes written, or 0 on error.
    pub fn writeToFd(fd: i32, buf: []const u8) usize {
        const n = C.write(fd, buf.ptr, buf.len);
        return if (n < 0) 0 else @as(usize, @intCast(n));
    }
};

/// Resize cache for debouncing terminal resize events.
///
/// When `cache_enabled` is true, `setAndFlush` stores the new dimensions
/// without immediately calling the ioctl. Call `flush` to apply them later.
/// When `cache_enabled` is false (default), every `setAndFlush` invocation
/// immediately performs the ioctl.
pub const ResizeCache = struct {
    cols: usize = 0,
    rows: usize = 0,
    width_px: usize = 0,
    height_px: usize = 0,
    cache_enabled: bool = false,

    /// Enable resize caching (debouncing).
    pub fn enable(self: *ResizeCache) void {
        self.cache_enabled = true;
    }

    /// Set new dimensions and optionally flush them immediately.
    ///
    /// If caching is disabled the dimensions are applied right away;
    /// otherwise they are stored for a later `flush` call.
    pub fn setAndFlush(self: *ResizeCache, fd: i32, cols: usize, rows: usize, width_px: usize, height_px: usize) void {
        self.cols = cols;
        self.rows = rows;
        self.width_px = width_px;
        self.height_px = height_px;
        if (!self.cache_enabled) {
            ServerOsApi.setTerminalSize(
                @intCast(fd),
                @intCast(cols),
                @intCast(rows),
                @intCast(width_px),
                @intCast(height_px),
            );
        }
    }

    /// Flush the cached dimensions via ioctl (no-op if caching is disabled).
    pub fn flush(self: *ResizeCache, fd: i32) void {
        if (self.cache_enabled) {
            ServerOsApi.setTerminalSize(
                @intCast(fd),
                @intCast(self.cols),
                @intCast(self.rows),
                @intCast(self.width_px),
                @intCast(self.height_px),
            );
        }
    }
};

test "zeg server os_input_output ResizeCache 默认值" {
    const rc = ResizeCache{};
    try std.testing.expectEqual(@as(usize, 0), rc.cols);
    try std.testing.expectEqual(@as(usize, 0), rc.rows);
    try std.testing.expectEqual(@as(usize, 0), rc.width_px);
    try std.testing.expectEqual(@as(usize, 0), rc.height_px);
    try std.testing.expectEqual(@as(bool, false), rc.cache_enabled);
}

test "zeg server os_input_output ResizeCache enable" {
    var rc = ResizeCache{};
    rc.enable();
    try std.testing.expectEqual(@as(bool, true), rc.cache_enabled);
}

test "zeg server os_input_output ResizeCache setAndFlush 缓存开启时不立即调用ioctl" {
    // With cache enabled, setAndFlush stores values but does NOT call ioctl.
    var rc = ResizeCache{};
    rc.enable();
    rc.setAndFlush(-1, 80, 24, 640, 480);
    try std.testing.expectEqual(@as(usize, 80), rc.cols);
    try std.testing.expectEqual(@as(usize, 24), rc.rows);
    try std.testing.expectEqual(@as(usize, 640), rc.width_px);
    try std.testing.expectEqual(@as(usize, 480), rc.height_px);
}

test "zeg server os_input_output ServerOsApi 函数签名可编译" {
    // Compile-time check: verify that ServerOsApi exists and exports
    // the expected functions with the correct signatures.
    try std.testing.expect(@hasDecl(ServerOsApi, "setTerminalSize"));
    try std.testing.expect(@hasDecl(ServerOsApi, "writeToFd"));
}

test "zeg server os_input_output C extern 声明可编译" {
    try std.testing.expect(@hasDecl(C, "ioctl"));
    try std.testing.expect(@hasDecl(C, "write"));
}
