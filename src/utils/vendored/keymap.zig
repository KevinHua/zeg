/// Termwiz key mapping tables.
/// Stub implementation for non-WASM targets.

const std = @import("std");
const utils = @import("../../utils/mod.zig");

/// Key mapping table — maps raw bytes to BareKey.
pub const KeyMap = struct {
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) KeyMap {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *KeyMap) void {
        _ = self;
    }

    /// Map a raw byte to a BareKey.
    pub fn map(_: *const KeyMap, byte: u8) utils.data.BareKey {
        return switch (byte) {
            0x09 => .tab,
            0x0d => .enter,
            0x08, 0x7f => .backspace,
            0x1b => .esc,
            else => .{ .char = byte },
        };
    }
};

test "zeg utils vendored keymap init" {
    const allocator = std.testing.allocator;
    var km = KeyMap.init(allocator);
    defer km.deinit();

    try std.testing.expectEqual(utils.data.BareKey.tab, km.map(0x09));
}

