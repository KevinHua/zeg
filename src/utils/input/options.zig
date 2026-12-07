/// CLI and configuration options.

const std = @import("std");
const data = @import("../data.zig");

pub const WebSharing = data.WebSharing;
pub const InputMode = data.InputMode;

// ---------------------------------------------------------------------------
// OnForceClose
// ---------------------------------------------------------------------------

pub const OnForceClose = enum {
    quit,
    detach,
};

// ---------------------------------------------------------------------------
// Clipboard
// ---------------------------------------------------------------------------

pub const Clipboard = enum {
    system,
    primary,
};

// ---------------------------------------------------------------------------
// Options
// ---------------------------------------------------------------------------

/// Options that can be set through config file or CLI flags.
pub const Options = struct {
    simplified_ui: ?bool = null,
    theme: ?[]const u8 = null,
    theme_dark: ?[]const u8 = null,
    theme_light: ?[]const u8 = null,
    default_mode: ?InputMode = null,
    default_shell: ?[]const u8 = null,
    default_cwd: ?[]const u8 = null,
    default_layout: ?[]const u8 = null,
    layout_dir: ?[]const u8 = null,
    theme_dir: ?[]const u8 = null,
    mouse_mode: ?bool = null,
    pane_frames: ?bool = null,
    mirror_session: ?bool = null,
    on_force_close: ?OnForceClose = null,
    scroll_buffer_size: ?usize = null,
    copy_command: ?[]const u8 = null,
    copy_clipboard: ?Clipboard = null,
    copy_on_select: ?bool = null,
    osc8_hyperlinks: ?bool = null,
    scrollback_editor: ?[]const u8 = null,
    session_name: ?[]const u8 = null,
    attach_to_session: ?bool = null,
    auto_layout: ?bool = null,
    session_serialization: ?bool = null,
    serialize_pane_viewport: ?bool = null,
    scrollback_lines_to_serialize: ?usize = null,
    styled_underlines: ?bool = null,
    serialization_interval: ?u64 = null,
    disable_session_metadata: ?bool = null,
    support_kitty_keyboard_protocol: ?bool = null,
    web_server: ?bool = null,
    web_sharing: ?WebSharing = null,
    stacked_resize: ?bool = null,
};

test "zeg utils input options Options 默认值" {
    const opts = Options{};
    try std.testing.expect(opts.simplified_ui == null);
    try std.testing.expect(opts.session_name == null);
}

test "zeg utils input options OnForceClose 枚举" {
    try std.testing.expect(@as(usize, 2) == @typeInfo(OnForceClose).@"enum".field_names.len);
}

test "zeg utils input options Clipboard 枚举" {
    try std.testing.expect(@as(usize, 2) == @typeInfo(Clipboard).@"enum".field_names.len);
}
