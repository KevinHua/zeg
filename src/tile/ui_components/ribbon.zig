/// Ribbon UI component — renders banner-style text for plugins.

const std = @import("std");
const Text = @import("text.zig").Text;

/// Print a ribbon to stdout.
pub fn printRibbon(text: Text) void {
    const serialized = text.serialize();
    defer std.heap.page_allocator.free(serialized);
    _ = std.posix.write(1, "\x1bPzribbon;" ++ serialized ++ "\x1b\\") catch {};
}

/// Print a ribbon with coordinates.
pub fn printRibbonWithCoordinates(text: Text, x: usize, y: usize, width: ?usize, height: ?usize) void {
    const w = if (width) |w| std.fmt.bufPrintAlloc(std.heap.page_allocator, "{}", .{w}) catch "" else "";
    const h = if (height) |h| std.fmt.bufPrintAlloc(std.heap.page_allocator, "{}", .{h}) catch "";
    defer {
        if (width) |_| std.heap.page_allocator.free(w);
        if (height) |_| std.heap.page_allocator.free(h);
    }
    const serialized = text.serialize();
    defer std.heap.page_allocator.free(serialized);
    _ = std.posix.write(1, "\x1bPzribbon;{}/{}/{}/{};{}\x1b\\", .{ x, y, w, h, serialized }) catch {};
}

/// Serialize a ribbon to protocol string.
pub fn serializeRibbon(text: *const Text) []u8 {
    const serialized = text.serialize();
    var buf = std.ArrayList(u8).init(std.heap.page_allocator);
    errdefer buf.deinit();
    std.fmt.formatTo(buf.writer(), "\x1bPzribbon;{}\x1b\\", .{ serialized }) catch return "";
    return buf.toOwnedSlice() catch "";
}

/// Serialize a ribbon with coordinates.
pub fn serializeRibbonWithCoordinates(text: *const Text, x: usize, y: usize, width: ?usize, height: ?usize) []u8 {
    const w = if (width) |w| std.fmt.bufPrintAlloc(std.heap.page_allocator, "{}", .{w}) catch "" else "";
    const h = if (height) |h| std.fmt.bufPrintAlloc(std.heap.page_allocator, "{}", .{h}) catch "";
    defer {
        if (width) |_| std.heap.page_allocator.free(w);
        if (height) |_| std.heap.page_allocator.free(h);
    }
    const serialized = text.serialize();
    var buf = std.ArrayList(u8).init(std.heap.page_allocator);
    errdefer buf.deinit();
    std.fmt.formatTo(buf.writer(), "\x1bPzribbon;{}/{}/{}/{};{}\x1b\\", .{ x, y, w, h, serialized }) catch return "";
    return buf.toOwnedSlice() catch "";
}

test "zeg tile ui_components ribbon basic" {
    const allocator = std.heap.page_allocator;
    var t = Text.initStr("Hello");
    defer t.deinit(allocator);
    const s = serializeRibbon(&t);
    defer allocator.free(s);
    try std.testing.expect(std.mem.startsWith(u8, s, "\x1bPzribbon;"));
    try std.testing.expect(std.mem.endsWith(u8, s, "\x1b\\"));
}
