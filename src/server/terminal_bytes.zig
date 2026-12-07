/// Terminal byte processing.

const std = @import("std");

/// VTE (Virtual Terminal Emulator) byte types — raw terminal output bytes.
pub const VteBytes = union(enum) {
    raw: []const u8,
    sixel: []const u8,
};

/// Plugin render asset — data sent from plugins for rendering.
pub const PluginRenderAsset = struct {
    plugin_id: u32,
    bytes: []const u8,
};

/// Terminal bytes parser.
pub const TerminalBytesParser = struct {
    allocator: std.mem.Allocator,
    buffer: std.ArrayList(u8),

    pub fn init(allocator: std.mem.Allocator) TerminalBytesParser {
        return .{ .allocator = allocator, .buffer = .empty };
    }

    pub fn deinit(self: *TerminalBytesParser) void {
        self.buffer.deinit(self.allocator);
    }

    pub fn feed(self: *TerminalBytesParser, bytes: []const u8) !void {
        try self.buffer.appendSlice(self.allocator, bytes);
    }

    pub fn drainAndClear(self: *TerminalBytesParser, writer: anytype) !void {
        if (self.buffer.items.len > 0) {
            try writer.writeAll(self.buffer.items);
            self.buffer.clearRetainingCapacity();
        }
    }
};

test "zeg server terminal_bytes VteBytes 构造" {
    const vb: VteBytes = .{ .raw = "hello" };
    try std.testing.expect(vb == .raw);
}

test "zeg server terminal_bytes TerminalBytesParser" {
    var parser = TerminalBytesParser.init(std.testing.allocator);
    defer parser.deinit();
    try parser.feed("test");
    try std.testing.expectEqualStrings("test", parser.buffer.items);
}
