/// Server-to-client IPC messages.

const std = @import("std");
const common = @import("common_types.zig");
const data = @import("../data.zig");

const ExitReason = common.ExitReason;
const ConnectToSession = common.ConnectToSession;
const PaneId = common.PaneId;

// ---------------------------------------------------------------------------
// Sub-message types
// ---------------------------------------------------------------------------

pub const RenderMsg = struct {
    content: []const u8,
};

pub const UnblockInputThreadMsg = struct {};

pub const ExitMsg = struct {
    exit_reason: ExitReason,
    payload: ?[]const u8 = null,
};

pub const ConnectedMsg = struct {};

/// Reply to a `conn_status` query: how many clients are currently attached to
/// the session (excluding the querying connection). The bare-`zeg` picker
/// labels each session attached/detached with it, and headless (piped) use
/// reuses the first detached session instead of prompting.
pub const ConnStatusMsg = struct {
    client_count: u32,
    /// Cosmetic session title (display name). Empty when none is set; the
    /// session *name* stays the id and is never affected by it.
    title: []const u8 = "",
};

/// Broadcast when the session title (display name) changes.
pub const SessionTitleMsg = struct {
    title: []const u8,
};

pub const LogMsg = struct {
    lines: []const []const u8 = &.{},
};

pub const LogErrorMsg = struct {
    lines: []const []const u8 = &.{},
};

pub const SwitchSessionMsg = struct {
    connect_to_session: ConnectToSession,
};

pub const UnblockCliPipeInputMsg = struct {
    pipe_name: []const u8,
};

/// Sent to a CLI client blocked on a pane (`zeg run --block-until-*`) when the
/// pane exits. Carries the pane's exit code so the CLI can propagate it.
pub const BlockedPaneExitMsg = struct {
    exit_code: i32,
};

pub const CliPipeOutputMsg = struct {
    pipe_name: []const u8,
    output: []const u8,
};

pub const QueryTerminalSizeMsg = struct {};
pub const StartWebServerMsg = struct {};
pub const ConfigFileUpdatedMsg = struct {};

pub const RenamedSessionMsg = struct {
    name: []const u8,
};

pub const PaneRenderUpdateMsg = struct {
    pane_id: PaneId,
    viewport: []const []const u8 = &.{},
    scrollback: []const []const u8 = &.{},
    has_scrollback: bool = false,
    is_initial: bool = false,
};

pub const SubscribedPaneClosedMsg = struct {
    pane_id: PaneId,
};

pub const ForwardQueryToHostMsg = struct {
    token: u32,
    query_bytes: []const u8 = &.{},
};

/// Generic query response — carries serialized JSON data.
pub const QueryResponseMsg = struct {
    /// The query type this is responding to (e.g. "query_tab_names").
    query: []const u8,
    /// JSON-encoded response payload.
    data: []const u8,
};

// ---------------------------------------------------------------------------
// ServerToClientMsg — 17 variants
// ---------------------------------------------------------------------------

pub const SwitchInputModeMsg = struct {
    input_mode: data.InputMode,
};

/// Ask the client to enable/disable mouse reporting on the host terminal.
/// Used by `ToggleMouseMode` / the `mouse_mode` config option.
pub const SetMouseModeMsg = struct {
    active: bool,
};

/// Ask a web client to open a clicked link in its browser (native clients are
/// never sent this message).
pub const OpenUrlMsg = struct {
    url: []const u8,
};

/// Reply to the legacy `zeg web --start` (removed): bind address/port and token, so
/// the CLI can print the full URL.
pub const WebServerStartedMsg = struct {
    ip: []const u8,
    port: u16,
    token: []const u8,
    /// Session this web listener belongs to (used to print a ready-to-open
    /// terminal page URL).
    session_name: []const u8 = "",
    success: bool = true,
};

pub const StopWebServerMsg = struct {};
pub const OptionChangedMsg = struct { key: []const u8, value: []const u8 };

pub const ListSessionsResponseMsg = struct {
    sessions: []const []const u8 = &.{},
};

pub const ServerToClientMsg = union(enum) {
    render: RenderMsg,
    unblock_input_thread,
    exit: ExitMsg,
    connected,
    conn_status: ConnStatusMsg,
    session_title: SessionTitleMsg,
    log: LogMsg,
    log_error: LogErrorMsg,
    switch_session: SwitchSessionMsg,
    unblock_cli_pipe_input: UnblockCliPipeInputMsg,
    cli_pipe_output: CliPipeOutputMsg,
    blocked_pane_exit: BlockedPaneExitMsg,
    query_terminal_size,
    start_web_server: WebServerStartedMsg,
    stop_web_server,
    option_changed: OptionChangedMsg,
    renamed_session: RenamedSessionMsg,
    config_file_updated,
    pane_render_update: PaneRenderUpdateMsg,
    subscribed_pane_closed: SubscribedPaneClosedMsg,
    forward_query_to_host: ForwardQueryToHostMsg,
    query_response: QueryResponseMsg,
    switch_input_mode: SwitchInputModeMsg,
    set_mouse_mode: SetMouseModeMsg,
    open_url: OpenUrlMsg,
    list_sessions_response: ListSessionsResponseMsg,
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "zeg utils ipc server_to_client ServerToClientMsg 构造" {
    const msg = ServerToClientMsg{ .connected = {} };
    _ = msg;
}

test "zeg utils ipc server_to_client ExitMsg 构造" {
    const msg = ServerToClientMsg{
        .exit = .{
            .exit_reason = .normal,
        },
    };
    _ = msg;
}

test "zeg utils ipc server_to_client PaneRenderUpdateMsg 构造" {
    const msg = PaneRenderUpdateMsg{
        .pane_id = .{ .terminal = 1 },
        .viewport = &.{ "line1", "line2" },
    };
    try std.testing.expectEqual(@as(usize, 2), msg.viewport.len);
}

test "zeg utils ipc server_to_client OpenUrlMsg 构造" {
    const msg = ServerToClientMsg{ .open_url = .{ .url = "https://example.com" } };
    try std.testing.expectEqualStrings("https://example.com", msg.open_url.url);
}
