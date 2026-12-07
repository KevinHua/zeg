const std = @import("std");

/// Mouse button types.
pub const MouseButton = enum(u8) {
    left = 0,
    middle = 1,
    right = 2,
    release = 3,
    scroll_up = 64,
    scroll_down = 65,
};

/// Parsed mouse event from terminal input.
pub const MouseEvent = struct {
    button: MouseButton,
    col: usize,
    row: usize,
    modifiers: u8,
};

/// Mouse handler for translating terminal mouse events to pane actions.
pub const MouseHandler = struct {
    pub fn parseSgrMouseEvent(bytes: []const u8) ?MouseEvent {
        if (bytes.len < 6) return null;
        if (bytes[0] != 0x1b or bytes[1] != '[' or bytes[2] != '<') return null;
        // Find the terminating 'M' (press/release) or 'm' (motion)
        const terminator_byte = if (bytes[bytes.len - 1] == 'M') bytes[bytes.len - 1] else return null;
        _ = terminator_byte;
        // Parse: ESC [ < cb ; cx ; cy M
        // Simplified: split on ';'
        const payload = bytes[3 .. bytes.len - 1];
        var it = std.mem.splitScalar(u8, payload, ';');
        const cb = std.fmt.parseInt(u8, it.first(), 10) catch return null;
        const cx = std.fmt.parseInt(usize, it.next() orelse return null, 10) catch return null;
        const cy = std.fmt.parseInt(usize, it.next() orelse return null, 10) catch return null;
        // `cb` comes from pane output: an unknown button code must not become
        // an invalid enum value (UB once safety checks are off).
        const button = std.enums.fromInt(MouseButton, cb & 0x3f) orelse return null;
        return .{
            .button = button,
            .col = cx,
            .row = cy,
            .modifiers = (cb >> 2) & 0x7,
        };
    }
};

test "zeg server tab mouse_handler MouseEvent 解析" {
    // SGR mouse: ESC [ < 0 ; 10 ; 5 M
    const ev = MouseHandler.parseSgrMouseEvent("\x1b[<0;10;5M") orelse return error.TestExpectedNonNull;
    try std.testing.expectEqual(MouseButton.left, ev.button);
    try std.testing.expectEqual(@as(usize, 10), ev.col);
    try std.testing.expectEqual(@as(usize, 5), ev.row);
}
