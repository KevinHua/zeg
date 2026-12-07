/// Termwiz input parsing — key events, mouse events.
/// Stub implementation for non-WASM targets.

const std = @import("std");
const utils = @import("../../utils/mod.zig");

/// Key event types.
pub const KeyEvent = union(enum) {
    normal: utils.data.BareKey,
    ctrl: utils.data.BareKey,
    alt: utils.data.BareKey,
    shift: utils.data.BareKey,
    mouse: utils.input.mouse.MouseEvent,
};

/// Parse a key event from raw bytes.
pub fn parseKeyEvent(bytes: []const u8) KeyEvent {
    if (bytes.len == 0) return .{ .normal = utils.data.BareKey{ .char = 0 } };

    const b = bytes[0];
    // Ctrl+letter: 0x01-0x1a (Ctrl+A through Ctrl+Z)
    if (b >= 1 and b <= 26) {
        return .{ .ctrl = utils.data.BareKey{ .char = b + 96 } };
    }

    // Tab
    if (b == 0x09) return .{ .normal = utils.data.BareKey.tab };

    // Enter (CR or LF)
    if (b == 0x0d or b == 0x0a) return .{ .normal = utils.data.BareKey.enter };

    // Backspace (DEL or BS)
    if (b == 0x7f or b == 0x08) return .{ .normal = utils.data.BareKey.backspace };

    // Escape
    if (b == 0x1b) return .{ .normal = utils.data.BareKey.esc };

    // Regular printable character
    return .{ .normal = utils.data.BareKey{ .char = b } };
}

/// Parse a mouse event from raw bytes.
pub fn parseMouseEvent(bytes: []const u8) ?utils.input.mouse.MouseEvent {
    // SGR mouse protocol: \x1b[<button>;<col>;<row>M or m
    if (bytes.len >= 10 and bytes[0] == 0x1b and bytes[1] == '[') {
        var i: usize = 2;
        while (i < bytes.len and bytes[i] != ';') : (i += 1) {}
        if (i >= bytes.len - 2) return null;

        const cb = std.fmt.parseInt(u8, bytes[2..i], 10) catch return null;
        const col_start = i + 1;
        var j: usize = col_start;
        while (j < bytes.len and bytes[j] != ';') : (j += 1) {}
        if (j >= bytes.len - 1) return null;

        const col = std.fmt.parseInt(u32, bytes[col_start..j], 10) catch return null;
        const row_start = j + 1;

        var k: usize = row_start;
        while (k < bytes.len and bytes[k] != 'M' and bytes[k] != 'm') : (k += 1) {}
        if (k >= bytes.len) return null;

        const row = std.fmt.parseInt(u32, bytes[row_start..k], 10) catch return null;

        const event_type: utils.input.mouse.MouseEventEventType = switch (bytes[k]) {
            'M' => .press,
            'm' => .release,
            else => .motion,
        };

        // Cb layout: bits 0-1 button (0=left, 1=middle, 2=right, 3=none),
        // bit 5 motion, bit 6 wheel. Wheel events reuse the low button bits
        // for the direction, so exclude them from the button flags.
        const motion = (cb & 32) != 0;
        const is_wheel = (cb & 64) != 0;
        const btn = cb & 0x3;

        return utils.input.mouse.MouseEvent{
            .event_type = if (motion) .motion else event_type,
            .left = !is_wheel and btn == 0,
            .right = !is_wheel and btn == 2,
            .middle = !is_wheel and btn == 1,
            .wheel_up = is_wheel and btn == 0,
            .wheel_down = is_wheel and btn == 1,
            .shift = (cb & 4) != 0,
            .alt = (cb & 8) != 0,
            .ctrl = (cb & 16) != 0,
            .position = .{ .line = row - 1, .column = col - 1 },
        };
    }

    return null;
}

test "zeg utils vendored termwiz input parse key event" {
    const key = parseKeyEvent(&[_]u8{ 0x61 }); // 'a'
    switch (key) {
        .normal => |b| try std.testing.expectEqual('a', b.char),
        else => try std.testing.fail("Expected normal key event"),
    }

    const ctrl_a = parseKeyEvent(&[_]u8{ 0x01 }); // Ctrl+A
    switch (ctrl_a) {
        .ctrl => |b| try std.testing.expectEqual('a', b.char),
        else => try std.testing.fail("Expected ctrl key event"),
    }
}
