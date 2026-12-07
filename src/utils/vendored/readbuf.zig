/// Termwiz read buffer — buffers input bytes for incremental parsing.
/// Stub implementation for non-WASM targets.

const std = @import("std");

/// Read buffer — accumulates bytes for incremental parsing.
pub const ReadBuf = struct {
    allocator: std.mem.Allocator,
    buffer: std.ArrayListUnmanaged(u8),

    pub fn init(allocator: std.mem.Allocator) ReadBuf {
        return .{
            .allocator = allocator,
            .buffer = std.ArrayListUnmanaged(u8){},
        };
    }

    pub fn deinit(self: *ReadBuf) void {
        self.buffer.deinit(self.allocator);
    }

    /// Append bytes to the buffer.
    pub fn append(self: *ReadBuf, bytes: []const u8) void {
        self.buffer.appendSlice(self.allocator, bytes) catch {};
    }

    /// Get the buffered data.
    pub fn get(self: *ReadBuf) []const u8 {
        return self.buffer.items;
    }

    /// Clear the buffer.
    pub fn clear(self: *ReadBuf) void {
        self.buffer.clearRetainingCapacity();
    }
};

test "zeg utils vendored readbuf init" {
    const allocator = std.testing.allocator;
    var rb = ReadBuf.init(allocator);
    defer rb.deinit();

    try std.testing.expect(rb.buffer.items.len == 0);
}

