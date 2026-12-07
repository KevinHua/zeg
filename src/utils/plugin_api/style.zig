/// Plugin API style — styling types for plugins.
///
/// Provides Style, Palette, and related types for plugin styling operations.

const std = @import("std");
const data = @import("../data.zig");

/// Named colors available in the terminal.
pub const NamedColor = enum {
    black,
    red,
    green,
    yellow,
    blue,
    magenta,
    cyan,
    white,
    orange,
};

/// A single color in a palette.
pub const PaletteColor = struct {
    red: u8,
    green: u8,
    blue: u8,

    pub fn init(red: u8, green: u8, blue: u8) PaletteColor {
        return .{ .red = red, .green = green, .blue = blue };
    }

    pub fn black() PaletteColor { return .{ .red = 0, .green = 0, .blue = 0 }; }
    pub fn white() PaletteColor { return .{ .red = 255, .green = 255, .blue = 255 }; }
    pub fn colorRed() PaletteColor { return .{ .red = 255, .green = 0, .blue = 0 }; }
    pub fn colorGreen() PaletteColor { return .{ .red = 0, .green = 255, .blue = 0 }; }
    pub fn colorBlue() PaletteColor { return .{ .red = 0, .green = 0, .blue = 255 }; }
    pub fn yellow() PaletteColor { return .{ .red = 255, .green = 255, .blue = 0 }; }
    pub fn cyan() PaletteColor { return .{ .red = 0, .green = 255, .blue = 255 }; }
    pub fn magenta() PaletteColor { return .{ .red = 255, .green = 0, .blue = 255 }; }

    /// Convert to an RGB string (e.g., "rgb:ff0000").
    pub fn toRgbString(self: PaletteColor) [7]u8 {
        return .{
            'r', 'g', 'b', ':',
            @as(u8, @intFromFloat(@as(f64, @floatFromInt(self.red)) * 255 / 255)),
            '0', '0',
        };
    }

    /// Check if two colors are equal.
    pub fn eql(self: PaletteColor, other: PaletteColor) bool {
        return self.red == other.red and self.green == other.green and self.blue == other.blue;
    }
};

/// A color palette with base colors and emphasis levels.
pub const Palette = struct {
    base: PaletteColor,
    background: PaletteColor,
    emphasis_0: PaletteColor,
    emphasis_1: PaletteColor,
    emphasis_2: PaletteColor,
    emphasis_3: PaletteColor,

    pub fn init(base: PaletteColor) Palette {
        return .{
            .base = base,
            .background = PaletteColor.black(),
            .emphasis_0 = PaletteColor.white(),
            .emphasis_1 = base,
            .emphasis_2 = base,
            .emphasis_3 = base,
        };
    }

    /// Get the foreground color (base).
    pub fn getForeground(self: Palette) PaletteColor {
        return self.base;
    }

    /// Get the background color.
    pub fn getBackground(self: Palette) PaletteColor {
        return self.background;
    }

    /// Get an emphasis color by level.
    pub fn getEmphasis(self: Palette, level: u8) ?PaletteColor {
        return switch (level) {
            0 => self.emphasis_0,
            1 => self.emphasis_1,
            2 => self.emphasis_2,
            3 => self.emphasis_3,
            else => null,
        };
    }
};

/// Multiplayer colors for cooperative editing.
pub const MultiplayerColors = struct {
    player_1: PaletteColor,
    player_2: PaletteColor,
    player_3: PaletteColor,
    player_4: PaletteColor,
    player_5: PaletteColor,
    player_6: PaletteColor,
    player_7: PaletteColor,
    player_8: PaletteColor,
    player_9: PaletteColor,
    player_10: PaletteColor,

    pub fn init() MultiplayerColors {
        return .{
            .player_1 = PaletteColor.init(255, 0, 0),
            .player_2 = PaletteColor.init(0, 255, 0),
            .player_3 = PaletteColor.init(0, 0, 255),
            .player_4 = PaletteColor.init(255, 255, 0),
            .player_5 = PaletteColor.init(255, 0, 255),
            .player_6 = PaletteColor.init(0, 255, 255),
            .player_7 = PaletteColor.init(128, 0, 0),
            .player_8 = PaletteColor.init(0, 128, 0),
            .player_9 = PaletteColor.init(0, 0, 128),
            .player_10 = PaletteColor.init(128, 128, 0),
        };
    }

    /// Get a player's color by index (1-based).
    pub fn getPlayerColor(self: MultiplayerColors, player_num: u8) ?PaletteColor {
        return switch (player_num) {
            1 => self.player_1,
            2 => self.player_2,
            3 => self.player_3,
            4 => self.player_4,
            5 => self.player_5,
            6 => self.player_6,
            7 => self.player_7,
            8 => self.player_8,
            9 => self.player_9,
            10 => self.player_10,
            else => null,
        };
    }
};

/// A style declaration with rounded corners and session name visibility.
pub const Style = struct {
    colors: Palette,
    rounded_corners: bool,
    hide_session_name: bool,

    pub fn init(colors: Palette) Style {
        return .{
            .colors = colors,
            .rounded_corners = false,
            .hide_session_name = false,
        };
    }

    pub fn withRoundedCorners(self: Style) Style {
        return .{
            .colors = self.colors,
            .rounded_corners = true,
            .hide_session_name = self.hide_session_name,
        };
    }

    pub fn withHideSessionName(self: Style) Style {
        return .{
            .colors = self.colors,
            .rounded_corners = self.rounded_corners,
            .hide_session_name = true,
        };
    }
};

/// Styling for a component (foreground/background colors).
pub const Styling = struct {
    foreground: ?PaletteColor,
    background: ?PaletteColor,

    pub fn init(fg: PaletteColor) Styling {
        return .{
            .foreground = fg,
            .background = null,
        };
    }

    pub fn withBackground(self: Styling, bg: PaletteColor) Styling {
        return .{
            .foreground = self.foreground,
            .background = bg,
        };
    }

    /// Get the effective foreground color.
    pub fn getForeground(self: Styling) PaletteColor {
        return self.foreground orelse PaletteColor.white();
    }

    /// Get the effective background color.
    pub fn getBackground(self: Styling) PaletteColor {
        return self.background orelse PaletteColor.black();
    }
};

/// Theme hue for color theming.
pub const ThemeHue = enum {
    red,
    orange,
    yellow,
    green,
    cyan,
    blue,
    purple,
    pink,
};

// ===========================================================================
// Tests
// ===========================================================================

test "zeg utils plugin_api style Palette init" {
    const base = PaletteColor.init(255, 0, 0);
    const palette = Palette.init(base);
    try std.testing.expect(palette.getForeground().eql(base));
}

test "zeg utils plugin_api style Style withRoundedCorners" {
    const palette = Palette.init(PaletteColor.black());
    var style = Style.init(palette);
    try std.testing.expect(!style.rounded_corners);

    style = style.withRoundedCorners();
    try std.testing.expect(style.rounded_corners);
}

test "zeg utils plugin_api style MultiplayerColors getPlayerColor" {
    const colors = MultiplayerColors.init();
    try std.testing.expect(colors.getPlayerColor(1) != null);
    try std.testing.expect(colors.getPlayerColor(10) != null);
    try std.testing.expect(colors.getPlayerColor(11) == null);
}
