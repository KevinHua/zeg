/// Web client configuration types.

const std = @import("std");

/// Theme colors for the web client overlay.
pub const WebClientTheme = struct {
    background: ?[]const u8 = null,
    foreground: ?[]const u8 = null,
    black: ?[]const u8 = null,
    blue: ?[]const u8 = null,
    bright_black: ?[]const u8 = null,
    bright_blue: ?[]const u8 = null,
    bright_cyan: ?[]const u8 = null,
    bright_green: ?[]const u8 = null,
    bright_magenta: ?[]const u8 = null,
    bright_red: ?[]const u8 = null,
    bright_white: ?[]const u8 = null,
    bright_yellow: ?[]const u8 = null,
    cursor: ?[]const u8 = null,
    cursor_accent: ?[]const u8 = null,
    cyan: ?[]const u8 = null,
    green: ?[]const u8 = null,
    magenta: ?[]const u8 = null,
    red: ?[]const u8 = null,
    selection_background: ?[]const u8 = null,
    selection_foreground: ?[]const u8 = null,
    selection_inactive_background: ?[]const u8 = null,
    white: ?[]const u8 = null,
    yellow: ?[]const u8 = null,
};

/// Web client configuration from the config file.
pub const WebClientConfig = struct {
    theme: WebClientTheme = .{},
};

test "zeg utils input web_client WebClientTheme 默认值" {
    const theme = WebClientTheme{};
    try std.testing.expect(theme.background == null);
    try std.testing.expect(theme.foreground == null);
}
