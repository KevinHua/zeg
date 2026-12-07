const std = @import("std");

/// Clipboard management supporting OSC 52.
pub const Clipboard = struct {
    buffer: std.ArrayList(u8),

    pub fn init(allocator: std.mem.Allocator) Clipboard {
        _ = allocator;
        return .{ .buffer = .empty };
    }

    pub fn deinit(self: *Clipboard, allocator: std.mem.Allocator) void {
        self.buffer.deinit(allocator);
    }

    pub fn setFromOsc52(self: *Clipboard, allocator: std.mem.Allocator, bytes: []const u8) !void {
        self.buffer.clearRetainingCapacity();
        try self.buffer.appendSlice(allocator, bytes);
    }

    pub fn getContents(self: *Clipboard) []const u8 {
        return self.buffer.items;
    }

    pub fn clear(self: *Clipboard) void {
        self.buffer.clearRetainingCapacity();
    }
};

test "zeg server tab clipboard Clipboard 操作" {
    var cb = Clipboard.init(std.testing.allocator);
    defer cb.deinit(std.testing.allocator);
    try cb.setFromOsc52(std.testing.allocator, "hello");
    try std.testing.expectEqualStrings("hello", cb.getContents());
    cb.clear();
    try std.testing.expectEqual(@as(usize, 0), cb.getContents().len);
}
