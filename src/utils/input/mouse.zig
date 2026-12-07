/// Mouse event types for input handling.

const std = @import("std");
const pos = @import("../position.zig");

pub const MouseEventType = enum {
    press,
    release,
    motion,
};

/// A mouse event as interpreted by Zeg from terminal input.
pub const MouseEvent = struct {
    event_type: MouseEventType,
    left: bool = false,
    right: bool = false,
    middle: bool = false,
    wheel_up: bool = false,
    wheel_down: bool = false,
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
    position: pos.Position = .{ .line = 0, .column = 0 },

    pub fn isButtonDown(self: MouseEvent) bool {
        return self.event_type == .press and (self.left or self.right or self.middle);
    }
};

test "zeg utils input mouse MouseEvent 构造" {
    const ev = MouseEvent{ .event_type = .press, .left = true };
    try std.testing.expect(ev.isButtonDown());
    try std.testing.expect(ev.left);
}

test "zeg utils input mouse MouseEvent 滚动" {
    const ev = MouseEvent{ .event_type = .press, .wheel_up = true };
    try std.testing.expect(!ev.isButtonDown());
}
