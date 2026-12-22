/// Client-to-server IPC messages.
const std = @import("std");
const data = @import("../data.zig");
const common = @import("common_types.zig");

const Size = common.Size;
const PixelDimensions = common.PixelDimensions;
const ColorRegister = common.ColorRegister;
const CliAssets = common.CliAssets;
const PaneReference = common.PaneReference;
const Action = common.Action;
const KeyWithModifier = data.KeyWithModifier;
const PaneId = data.PaneId;
const HostTerminalThemeIndication = common.HostTerminalThemeIndication;

// ---------------------------------------------------------------------------
// Sub-message types
// ---------------------------------------------------------------------------

pub const DetachSessionMsg = struct {
    client_ids: []const u32 = &.{},
};

pub const TerminalPixelDimensionsMsg = struct {
    pixel_dimensions: PixelDimensions,
};

pub const BackgroundColorMsg = struct {
    color: []const u8,
};

pub const ForegroundColorMsg = struct {
    color: []const u8,
};

pub const ColorRegistersMsg = struct {
    color_registers: []const ColorRegister = &.{},
};

pub const TerminalResizeMsg = struct {
    new_size: Size,
};

pub const FirstClientConnectedMsg = struct {
    cli_assets: CliAssets,
    is_web_client: bool = false,
};

pub const AttachClientMsg = struct {
    cli_assets: CliAssets,
    tab_position_to_focus: ?u32 = null,
    pane_to_focus: ?PaneReference = null,
    is_web_client: bool = false,
};

pub const AttachWatcherClientMsg = struct {
    terminal_size: Size,
    is_web_client: bool = false,
};

pub const ActionMsg = struct {
    action: Action,
    terminal_id: ?u32 = null,
    client_id: ?u32 = null,
    is_cli_client: bool = false,
};

pub const KeyMsg = struct {
    key: KeyWithModifier,
    raw_bytes: []const u8 = &.{},
    is_kitty_keyboard_protocol: bool = false,
};

pub const ClientExitedMsg = struct {};
pub const KillSessionMsg = struct {
    name: ?[]const u8 = null,
};
pub const ConnStatusMsg = struct {};

pub const WebServerStartedMsg = struct {
    base_url: []const u8,
};

pub const FailedToStartWebServerMsg = struct {
    err: []const u8,
};

pub const SubscribeToPaneRendersMsg = struct {
    pane_ids: []const PaneId = &.{},
    scrollback: ?u32 = null,
    ansi: bool = false,
};

pub const DesktopNotificationResponseMsg = struct {
    raw_bytes: []const u8 = &.{},
};

pub const ForwardedReplyFromHostMsg = struct {
    token: u32,
    reply_bytes: []const u8 = &.{},
};

pub const HostTerminalThemeChangedMsg = struct {
    mode: HostTerminalThemeIndication,
};

pub const StartWebServerMsg = struct {
    port: u16 = 8080,
    /// Bind address; null means loopback (127.0.0.1).
    ip: ?[]const u8 = null,
};

pub const StopWebServerMsg = struct {};

pub const SetConfigOptionMsg = struct {
    key: []const u8,
    value: []const u8,
};

pub const ListSessionsMsg = struct {};

/// Web/mobile sticky modifiers for the status bar's CTRL/ALT toggles.
/// Display-only: the browser applies the modifier to its next key message and
/// sends `false` again so the status bar unhighlights the token.
pub const WebStickyModifiersMsg = struct {
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,
};

/// Ask the session screen to show a transient status-bar hint (used by the
/// remote-attach shim to report a local file-tree download result back to the
/// session, which paints it for every attached client).
pub const ShowStatusHintMsg = struct {
    text: []const u8,
    duration_ms: u32 = 5000,
};

// ---------------------------------------------------------------------------
// ClientToServerMsg
// ---------------------------------------------------------------------------

pub const ClientToServerMsg = union(enum) {
    detach_session: DetachSessionMsg,
    terminal_pixel_dimensions: TerminalPixelDimensionsMsg,
    background_color: BackgroundColorMsg,
    foreground_color: ForegroundColorMsg,
    color_registers: ColorRegistersMsg,
    terminal_resize: TerminalResizeMsg,
    first_client_connected: FirstClientConnectedMsg,
    attach_client: AttachClientMsg,
    action: ActionMsg,
    key: KeyMsg,
    client_exited,
    kill_session: KillSessionMsg,
    conn_status,
    start_web_server: StartWebServerMsg,
    stop_web_server: StopWebServerMsg,
    set_config_option: SetConfigOptionMsg,
    web_server_started: WebServerStartedMsg,
    failed_to_start_web_server: FailedToStartWebServerMsg,
    attach_watcher_client: AttachWatcherClientMsg,
    subscribe_to_pane_renders: SubscribeToPaneRendersMsg,
    desktop_notification_response: DesktopNotificationResponseMsg,
    forwarded_reply_from_host: ForwardedReplyFromHostMsg,
    host_terminal_theme_changed: HostTerminalThemeChangedMsg,
    list_sessions: ListSessionsMsg,
    web_sticky_modifiers: WebStickyModifiersMsg,
    show_status_hint: ShowStatusHintMsg,
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "zeg utils ipc client_to_server ClientToServerMsg 构造" {
    const msg = ClientToServerMsg{ .client_exited = {} };
    _ = msg;
}

test "zeg utils ipc client_to_server ActionMsg 构造" {
    const msg = ClientToServerMsg{
        .action = .{
            .action = .no_op,
            .terminal_id = null,
        },
    };
    _ = msg;
}

test "zeg utils ipc client_to_server DetachSessionMsg 构造" {
    const msg = DetachSessionMsg{
        .client_ids = &.{ 1, 2, 3 },
    };
    try std.testing.expectEqual(@as(usize, 3), msg.client_ids.len);
}
