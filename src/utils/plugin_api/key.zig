/// Plugin API key — keyboard key types for plugins.
///
/// Provides BareKey, KeyModifier, and KeyWithModifier types for plugin key handling.

const std = @import("std");
const data = @import("../data.zig");
const BareKey = data.BareKey;
const KeyModifier = data.KeyModifier;
const KeyWithModifier = data.KeyWithModifier;

/// Named keys (function keys, arrows, etc.).
pub const NamedKey = enum {
    backspace,
    delete,
    insert,
    page_up,
    page_down,
    home,
    end,
    up,
    down,
    left,
    right,
    tab,
    esc,
    enter,
    caps_lock,
    scroll_lock,
    num_lock,
    print_screen,
    pause,
    menu,
};

/// Main key type for plugins.
pub const MainKey = union(enum) {
    char: u21,
    key: NamedKey,

    /// Convert to a BareKey.
    pub fn toBareKey(self: MainKey) BareKey {
        return switch (self) {
            .char => |c| BareKey{ .char = c },
            .key => |k| switch (k) {
                .backspace => BareKey.backspace,
                .delete => BareKey.delete,
                .insert => BareKey.insert,
                .page_up => BareKey.page_up,
                .page_down => BareKey.page_down,
                .home => BareKey.home,
                .end => BareKey.end,
                .up => BareKey.up,
                .down => BareKey.down,
                .left => BareKey.left,
                .right => BareKey.right,
                .tab => BareKey.tab,
                .esc => BareKey.esc,
                .enter => BareKey.enter,
                .caps_lock => BareKey.caps_lock,
                .scroll_lock => BareKey.scroll_lock,
                .num_lock => BareKey.num_lock,
                .print_screen => BareKey.print_screen,
                .pause => BareKey.pause,
                .menu => BareKey.menu,
            },
        };
    }

    /// Convert from a BareKey.
    pub fn fromBareKey(key: BareKey) MainKey {
        return switch (key) {
            .char => |c| MainKey{ .char = c },
            .page_down => MainKey{ .key = .page_up }, // page_down maps to page_up in protobuf
            .page_up => MainKey{ .key = .page_up },
            .left => MainKey{ .key = .left },
            .down => MainKey{ .key = .down },
            .up => MainKey{ .key = .up },
            .right => MainKey{ .key = .right },
            .home => MainKey{ .key = .home },
            .end => MainKey{ .key = .end },
            .backspace => MainKey{ .key = .backspace },
            .delete => MainKey{ .key = .delete },
            .insert => MainKey{ .key = .insert },
            .f => MainKey{ .key = .up }, // F keys map to up in protobuf
            .tab => MainKey{ .key = .tab },
            .esc => MainKey{ .key = .esc },
            .enter => MainKey{ .key = .enter },
            .caps_lock => MainKey{ .key = .caps_lock },
            .scroll_lock => MainKey{ .key = .scroll_lock },
            .num_lock => MainKey{ .key = .num_lock },
            .print_screen => MainKey{ .key = .print_screen },
            .pause => MainKey{ .key = .pause },
            .menu => MainKey{ .key = .menu },
        };
    }

    /// Check if this is a character key.
    pub fn isChar(self: MainKey) bool {
        return self == .char;
    }

    /// Check if this is a named key.
    pub fn isNamed(self: MainKey) bool {
        return self == .key;
    }

    /// Get the character value if this is a char key.
    pub fn asChar(self: MainKey) ?u21 {
        return switch (self) {
            .char => |c| c,
            else => null,
        };
    }

    /// Get the named key if this is a named key.
    pub fn asNamed(self: MainKey) ?NamedKey {
        return switch (self) {
            .key => |k| k,
            else => null,
        };
    }

    /// Convert to a string representation.
    pub fn toString(self: MainKey) []const u8 {
        return switch (self) {
            .char => |c| {
                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(c, &buf) catch 1;
                return std.heap.page_allocator.dupe(u8, buf[0..len]) catch "";
            },
            .key => |k| switch (k) {
                .backspace => "Backspace",
                .delete => "Delete",
                .insert => "Insert",
                .page_up => "PageUp",
                .page_down => "PageDown",
                .home => "Home",
                .end => "End",
                .up => "Up",
                .down => "Down",
                .left => "Left",
                .right => "Right",
                .tab => "Tab",
                .esc => "Esc",
                .enter => "Enter",
                .caps_lock => "CapsLock",
                .scroll_lock => "ScrollLock",
                .num_lock => "NumLock",
                .print_screen => "PrintScreen",
                .pause => "Pause",
                .menu => "Menu",
            },
        };
    }
};

/// A key with modifiers for plugins.
pub const KeyWithModifierMessage = struct {
    bare_key: BareKey,
    modifiers: std.EnumSet(KeyModifier),

    pub fn init(bare_key: BareKey) KeyWithModifierMessage {
        return .{
            .bare_key = bare_key,
            .modifiers = std.EnumSet(KeyModifier).empty,
        };
    }

    pub fn withShift(self: KeyWithModifierMessage) KeyWithModifierMessage {
        var copy = self;
        copy.modifiers.insert(.shift);
        return copy;
    }

    pub fn withAlt(self: KeyWithModifierMessage) KeyWithModifierMessage {
        var copy = self;
        copy.modifiers.insert(.alt);
        return copy;
    }

    pub fn withCtrl(self: KeyWithModifierMessage) KeyWithModifierMessage {
        var copy = self;
        copy.modifiers.insert(.ctrl);
        return copy;
    }

    pub fn withSuper(self: KeyWithModifierMessage) KeyWithModifierMessage {
        var copy = self;
        copy.modifiers.insert(.super);
        return copy;
    }

    /// Check if Ctrl is pressed.
    pub fn hasCtrl(self: KeyWithModifierMessage) bool {
        return self.modifiers.contains(.ctrl);
    }

    /// Check if Alt is pressed.
    pub fn hasAlt(self: KeyWithModifierMessage) bool {
        return self.modifiers.contains(.alt);
    }

    /// Check if Shift is pressed.
    pub fn hasShift(self: KeyWithModifierMessage) bool {
        return self.modifiers.contains(.shift);
    }

    /// Check if Super is pressed.
    pub fn hasSuper(self: KeyWithModifierMessage) bool {
        return self.modifiers.contains(.super);
    }

    /// Convert to a KeyWithModifier.
    pub fn toKeyWithModifier(self: KeyWithModifierMessage) KeyWithModifier {
        return KeyWithModifier.initWithModifiers(self.bare_key, self.modifiers);
    }

    /// Convert from a KeyWithModifier.
    pub fn fromKeyWithModifier(kwm: KeyWithModifier) KeyWithModifierMessage {
        return .{
            .bare_key = kwm.bare_key,
            .modifiers = kwm.key_modifiers,
        };
    }

    /// Get a string representation (e.g., "Ctrl+C") (allocates with page_allocator).
    pub fn toString(self: KeyWithModifierMessage) []const u8 {
        var buf: [64]u8 = undefined;
        var len: usize = 0;

        if (self.hasCtrl()) { @memcpy(buf[len..][0..5], "Ctrl+"); len += 5; }
        if (self.hasAlt()) { @memcpy(buf[len..][0..4], "Alt+"); len += 4; }
        if (self.hasShift()) { @memcpy(buf[len..][0..6], "Shift+"); len += 6; }
        if (self.hasSuper()) { @memcpy(buf[len..][0..6], "Super+"); len += 6; }

        switch (self.bare_key) {
            .char => |c| len += std.unicode.utf8Encode(c, buf[len..]) catch 1,
            .page_down => { @memcpy(buf[len..][0..8], "PageDown"); len += 8; },
            .page_up => { @memcpy(buf[len..][0..6], "PageUp"); len += 6; },
            .left => { @memcpy(buf[len..][0..4], "Left"); len += 4; },
            .down => { @memcpy(buf[len..][0..4], "Down"); len += 4; },
            .up => { @memcpy(buf[len..][0..2], "Up"); len += 2; },
            .right => { @memcpy(buf[len..][0..5], "Right"); len += 5; },
            .home => { @memcpy(buf[len..][0..4], "Home"); len += 4; },
            .end => { @memcpy(buf[len..][0..3], "End"); len += 3; },
            .backspace => { @memcpy(buf[len..][0..9], "Backspace"); len += 9; },
            .delete => { @memcpy(buf[len..][0..6], "Delete"); len += 6; },
            .insert => { @memcpy(buf[len..][0..6], "Insert"); len += 6; },
            .f => |n| len += (std.fmt.bufPrint(buf[len..], "F{}", .{n}) catch unreachable).len,
            .tab => { @memcpy(buf[len..][0..3], "Tab"); len += 3; },
            .esc => { @memcpy(buf[len..][0..3], "Esc"); len += 3; },
            .enter => { @memcpy(buf[len..][0..5], "Enter"); len += 5; },
            .caps_lock => { @memcpy(buf[len..][0..8], "CapsLock"); len += 8; },
            .scroll_lock => { @memcpy(buf[len..][0..10], "ScrollLock"); len += 10; },
            .num_lock => { @memcpy(buf[len..][0..7], "NumLock"); len += 7; },
            .print_screen => { @memcpy(buf[len..][0..11], "PrintScreen"); len += 11; },
            .pause => { @memcpy(buf[len..][0..5], "Pause"); len += 5; },
            .menu => { @memcpy(buf[len..][0..4], "Menu"); len += 4; },
            .mouse_event => { @memcpy(buf[len..][0..5], "Mouse"); len += 5; },
        }

        return std.heap.page_allocator.dupe(u8, buf[0..len]) catch "";
    }
};

// ===========================================================================
// Tests
// ===========================================================================

test "zeg utils plugin_api key MainKey isChar" {
    const mk = MainKey{ .char = 'a' };
    try std.testing.expect(mk.isChar());
    try std.testing.expect(!mk.isNamed());
}

test "zeg utils plugin_api key KeyWithModifierMessage toString" {
    const kwm = KeyWithModifierMessage.init(BareKey{ .char = 'c' }).withCtrl();
    const s = kwm.toString();
    try std.testing.expect(std.mem.startsWith(u8, s, "Ctrl+"));
}
