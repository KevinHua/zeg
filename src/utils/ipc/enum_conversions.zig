/// IPC enum conversions — conversion between native and protobuf-like types.
///
/// Provides conversion functions for BareKey and KeyModifier types used in IPC messages.

const std = @import("std");
const data = @import("../data.zig");
const BareKey = data.BareKey;
const KeyModifier = data.KeyModifier;

/// Protobuf-like BareKey enum (simplified).
pub const ProtoBareKey = enum {
    page_down,
    page_up,
    left,
    down,
    up,
    right,
    home,
    end,
    backspace,
    delete,
    insert,
    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,
    char, // Character stored separately
    tab,
    esc,
    enter,
    caps_lock,
    scroll_lock,
    num_lock,
    print_screen,
    pause,
    menu,
    mouse_event,
    unspecified,
};

/// Protobuf-like KeyModifier enum (simplified).
pub const ProtoKeyModifier = enum {
    ctrl,
    alt,
    shift,
    super,
};

/// Convert a native BareKey to protobuf-like BareKey.
pub fn bareKeyToProto(key: BareKey) ProtoBareKey {
    return switch (key) {
        .page_down => .page_down,
        .page_up => .page_up,
        .left => .left,
        .down => .down,
        .up => .up,
        .right => .right,
        .home => .home,
        .end => .end,
        .backspace => .backspace,
        .delete => .delete,
        .insert => .insert,
        .f => |n| switch (n) {
            1 => .f1,
            2 => .f2,
            3 => .f3,
            4 => .f4,
            5 => .f5,
            6 => .f6,
            7 => .f7,
            8 => .f8,
            9 => .f9,
            10 => .f10,
            11 => .f11,
            12 => .f12,
            else => .unspecified,
        },
        .char => .char,
        .tab => .tab,
        .esc => .esc,
        .enter => .enter,
        .caps_lock => .caps_lock,
        .scroll_lock => .scroll_lock,
        .num_lock => .num_lock,
        .print_screen => .print_screen,
        .pause => .pause,
        .menu => .menu,
        .mouse_event => .mouse_event,
    };
}

/// Convert a protobuf-like BareKey to native BareKey.
pub fn bareKeyFromProto(key: ProtoBareKey) ?BareKey {
    return switch (key) {
        .page_down => BareKey.page_down,
        .page_up => BareKey.page_up,
        .left => BareKey.left,
        .down => BareKey.down,
        .up => BareKey.up,
        .right => BareKey.right,
        .home => BareKey.home,
        .end => BareKey.end,
        .backspace => BareKey.backspace,
        .delete => BareKey.delete,
        .insert => BareKey.insert,
        .f1 => BareKey{ .f = 1 },
        .f2 => BareKey{ .f = 2 },
        .f3 => BareKey{ .f = 3 },
        .f4 => BareKey{ .f = 4 },
        .f5 => BareKey{ .f = 5 },
        .f6 => BareKey{ .f = 6 },
        .f7 => BareKey{ .f = 7 },
        .f8 => BareKey{ .f = 8 },
        .f9 => BareKey{ .f = 9 },
        .f10 => BareKey{ .f = 10 },
        .f11 => BareKey{ .f = 11 },
        .f12 => BareKey{ .f = 12 },
        .char => null, // Character key needs character data
        .tab => BareKey.tab,
        .esc => BareKey.esc,
        .enter => BareKey.enter,
        .caps_lock => BareKey.caps_lock,
        .scroll_lock => BareKey.scroll_lock,
        .num_lock => BareKey.num_lock,
        .print_screen => BareKey.print_screen,
        .pause => BareKey.pause,
        .menu => BareKey.menu,
        .unspecified => null,
        .mouse_event => null,
    };
}

/// Convert a native KeyModifier to protobuf-like KeyModifier.
pub fn keyModifierToProto(modifier: KeyModifier) ProtoKeyModifier {
    return switch (modifier) {
        .ctrl => .ctrl,
        .alt => .alt,
        .shift => .shift,
        .super => .super,
        else => .ctrl, // Default to ctrl for unknown modifiers
    };
}

/// Convert a protobuf-like KeyModifier to native KeyModifier.
pub fn keyModifierFromProto(modifier: ProtoKeyModifier) ?KeyModifier {
    return switch (modifier) {
        .ctrl => .ctrl,
        .alt => .alt,
        .shift => .shift,
        .super => .super,
    };
}

// ===========================================================================
// Tests
// ===========================================================================

test "zeg utils ipc enum_conversions bareKeyToProto" {
    try std.testing.expect(bareKeyToProto(BareKey.left) == .left);
    try std.testing.expect(bareKeyToProto(BareKey{ .f = 1 }) == .f1);
    try std.testing.expect(bareKeyToProto(BareKey{ .char = 'a' }) == .char);
}

test "zeg utils ipc enum_conversions bareKeyFromProto" {
    const key = bareKeyFromProto(.left) orelse unreachable;
    try std.testing.expect(key == BareKey.left);

    const f1 = bareKeyFromProto(.f5) orelse unreachable;
    switch (f1) {
        .f => |val| try std.testing.expectEqual(@as(u32, 5), val),
        else => unreachable,
    }

    // Char key returns null (needs character data)
    try std.testing.expect(bareKeyFromProto(.char) == null);
}

test "zeg utils ipc enum_conversions keyModifierToProto" {
    try std.testing.expect(keyModifierToProto(.ctrl) == .ctrl);
    try std.testing.expect(keyModifierToProto(.shift) == .shift);
}

test "zeg utils ipc enum_conversions keyModifierFromProto" {
    try std.testing.expect(keyModifierFromProto(.ctrl) == .ctrl);
    try std.testing.expect(keyModifierFromProto(.alt) == .alt);
}
