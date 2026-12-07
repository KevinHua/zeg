/// Plugin event types — events that plugins can receive from the host.
///
/// Reuses shared types from utils/data.zig and utils/ipc/common_types.zig.

const std = @import("std");
const data = @import("../data.zig");
const ipc_common = @import("../ipc/common_types.zig");
const plugin_action = @import("action.zig");

pub const InputMode = data.InputMode;
pub const PaneId = data.PaneId;
pub const PaletteColor = data.PaletteColor;
pub const ThemeHue = data.ThemeHue;
pub const Palette = data.Palette;
pub const Style = data.Style;
pub const Styling = data.Styling;
pub const WebSharing = data.WebSharing;
pub const PermissionStatus = data.PermissionStatus;
pub const CopyDestination = data.CopyDestination;
pub const Direction = data.Direction;
pub const Position = ipc_common.Position;
pub const LayoutInfo = ipc_common.LayoutInfo;
pub const LayoutMetadata = ipc_common.LayoutMetadata;
pub const TabMetadata = ipc_common.TabMetadata;
pub const PaneMetadata = ipc_common.PaneMetadata;
pub const RunCommandAction = ipc_common.RunCommandAction;
pub const ContextItem = ipc_common.StringMapEntry;

// ---------------------------------------------------------------------------
// Event-specific payload types
// ---------------------------------------------------------------------------

pub const ModeUpdatePayload = struct {
    current_mode: InputMode,
    keybinds: []const InputModeKeybinds = &.{},
    style: Style = .{},
    arrow_fonts_support: bool = false,
    session_name: ?[]const u8 = null,
    base_mode: ?InputMode = null,
    editor: ?[]const u8 = null,
    shell: ?[]const u8 = null,
    web_clients_allowed: ?bool = null,
    web_sharing: ?WebSharing = null,
    currently_marking_pane_group: ?bool = null,
    is_web_client: ?bool = null,
    web_bind_ip: ?[]const u8 = null,
    web_bind_port: ?u32 = null,
    web_server_capability: ?bool = null,
};

pub const InputModeKeybinds = struct {
    mode: InputMode,
    key_bind: []const KeyBind = &.{},
};

pub const KeyBind = struct {
    key: Key,
    action: []const plugin_action.Action = &.{},
};

pub const Key = struct {
    modifier: ?KeyModifier = null,
    named_key: ?NamedKey = null,
    char: ?Char = null,
    additional_modifiers: []const KeyModifier = &.{},
};

pub const KeyModifier = enum {
    ctrl,
    alt,
    shift,
    super,
};

pub const NamedKey = enum {
    page_down,
    page_up,
    left_arrow,
    down_arrow,
    up_arrow,
    right_arrow,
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
    tab,
    esc,
    caps_lock,
    scroll_lock,
    num_lock,
    print_screen,
    pause,
    menu,
    enter,
};

pub const Char = enum {
    a, b, c, d, e, f, g, h, i, j, k, l, m,
    n, o, p, q, r, s, t, u, v, w, x, y, z,
    zero, one, two, three, four, five, six, seven, eight, nine,
};

pub const TabUpdatePayload = struct {
    tab_info: []const TabInfo = &.{},
};

pub const PaneUpdatePayload = struct {
    pane_manifest: []const PaneManifest = &.{},
};

pub const SessionUpdatePayload = struct {
    session_manifests: []const SessionManifest = &.{},
    resurrectable_sessions: []const ResurrectableSession = &.{},
};

pub const AvailableLayoutInfoPayload = struct {
    available_layouts: []const LayoutInfo = &.{},
    layouts_with_errors: []const LayoutWithError = &.{},
};

pub const CustomMessagePayload = struct {
    message_name: []const u8,
    payload: []const u8,
};

pub const FileListPayload = struct {
    paths: []const []const u8 = &.{},
    paths_metadata: []const FileMetadata = &.{},
};

pub const PermissionRequestResultPayload = struct {
    granted: bool,
};

pub const RunCommandResultPayload = struct {
    exit_code: ?i32 = null,
    stdout: []const u8 = &.{},
    stderr: []const u8 = &.{},
    context: []const ContextItem = &.{},
};

pub const WebRequestResultPayload = struct {
    status: i32,
    headers: []const Header = &.{},
    body: []const u8 = &.{},
    context: []const ContextItem = &.{},
};

pub const CommandPaneOpenedPayload = struct {
    terminal_pane_id: u32,
    context: []const ContextItem = &.{},
};

pub const CommandPaneExitedPayload = struct {
    terminal_pane_id: u32,
    exit_code: ?i32 = null,
    context: []const ContextItem = &.{},
};

pub const EditPaneOpenedPayload = struct {
    terminal_pane_id: u32,
    context: []const ContextItem = &.{},
};

pub const EditPaneExitedPayload = struct {
    terminal_pane_id: u32,
    exit_code: ?i32 = null,
    context: []const ContextItem = &.{},
};

pub const PaneClosedPayload = struct {
    pane_id: PaneId,
};

pub const CommandPaneReRunPayload = struct {
    terminal_pane_id: u32,
    context: []const ContextItem = &.{},
};

pub const FailedToWriteConfigToDiskPayload = struct {
    file_path: ?[]const u8 = null,
};

pub const ListClientsPayload = struct {
    client_info: []const ClientInfo = &.{},
};

pub const HostFolderChangedPayload = struct {
    new_host_folder_path: []const u8,
};

pub const FailedToChangeHostFolderPayload = struct {
    error_message: ?[]const u8 = null,
};

pub const PastedTextPayload = struct {
    pasted_text: []const u8,
};

pub const WebServerStatusPayload = struct {
    web_server_status_indication: WebServerStatusIndication,
    payload: ?[]const u8 = null,
};

pub const FailedToStartWebServerPayload = struct {
    err: []const u8,
};

pub const PaneRenderReportPayload = struct {
    pane_contents: []const PaneContentsEntry = &.{},
};

pub const UserActionPayload = struct {
    action: plugin_action.Action,
    client_id: u32,
    terminal_id: ?u32 = null,
    cli_client_id: ?u32 = null,
};

pub const ActionCompletePayload = struct {
    action: plugin_action.Action,
    pane_id: ?PaneId = null,
    context: []const ContextItem = &.{},
};

pub const CwdChangedPayload = struct {
    pane_id: PaneId,
    new_cwd: []const u8,
    focused_client_ids: []const u32 = &.{},
};

pub const PluginConfigurationChangedPayload = struct {
    configuration: []const ContextItem = &.{},
};

pub const HighlightClickedPayload = struct {
    pane_id: PaneId,
    pattern: []const u8,
    matched_string: []const u8,
    context: []const ContextItem = &.{},
};

pub const InitialKeybindsPayload = struct {
    keybinds: []const InputModeKeybinds = &.{},
};

pub const CommandChangedPayload = struct {
    pane_id: PaneId,
    command: []const []const u8 = &.{},
    is_foreground: bool = false,
    focused_client_ids: []const u32 = &.{},
};

pub const HostTerminalThemeChangedPayload = struct {
    mode: HostTerminalThemeIndication,
};

// ---------------------------------------------------------------------------
// Supporting types
// ---------------------------------------------------------------------------

pub const HostTerminalThemeIndication = enum {
    dark,
    light,
};

pub const MouseEventName = enum {
    mouse_scroll_up,
    mouse_scroll_down,
    mouse_left_click,
    mouse_right_click,
    mouse_hold,
    mouse_release,
    mouse_hover,
};

pub const MouseEventPayload = union(enum) {
    scroll_up: u32,
    scroll_down: u32,
    position: Position,
};

pub const TabInfo = struct {
    position: u32,
    name: []const u8,
    active: bool = false,
    panes_to_hide: u32 = 0,
    is_fullscreen_active: bool = false,
    is_sync_panes_active: bool = false,
    are_floating_panes_visible: bool = false,
    other_focused_clients: []const u32 = &.{},
    active_swap_layout_name: ?[]const u8 = null,
    is_swap_layout_dirty: bool = false,
    viewport_rows: u32 = 0,
    viewport_columns: u32 = 0,
    display_area_rows: u32 = 0,
    display_area_columns: u32 = 0,
    selectable_tiled_panes_count: u32 = 0,
    selectable_floating_panes_count: u32 = 0,
    tab_id: u32 = 0,
    has_bell_notification: bool = false,
    is_flashing_bell: bool = false,
};

pub const PaneManifest = struct {
    tab_index: u32,
    panes: []const PaneInfo = &.{},
};

pub const PaneInfo = struct {
    id: u32,
    is_plugin: bool = false,
    is_focused: bool = false,
    is_fullscreen: bool = false,
    is_floating: bool = false,
    is_suppressed: bool = false,
    title: []const u8 = "",
    exited: bool = false,
    exit_status: ?i32 = null,
    is_held: bool = false,
    pane_x: u32 = 0,
    pane_content_x: u32 = 0,
    pane_y: u32 = 0,
    pane_content_y: u32 = 0,
    pane_rows: u32 = 0,
    pane_content_rows: u32 = 0,
    pane_columns: u32 = 0,
    pane_content_columns: u32 = 0,
    cursor_coordinates_in_pane: ?Position = null,
    terminal_command: ?[]const u8 = null,
    plugin_url: ?[]const u8 = null,
    is_selectable: bool = false,
    index_in_pane_group: []const IndexInPaneGroup = &.{},
    default_fg: ?[]const u8 = null,
    default_bg: ?[]const u8 = null,
};

pub const IndexInPaneGroup = struct {
    client_id: u32,
    index: u32,
};

pub const SessionManifest = struct {
    name: []const u8,
    tabs: []const TabInfo = &.{},
    panes: []const PaneManifest = &.{},
    connected_clients: u32 = 0,
    is_current_session: bool = false,
    available_layouts: []const LayoutInfo = &.{},
    plugins: []const PluginInfo = &.{},
    web_clients_allowed: bool = false,
    web_client_count: u32 = 0,
    tab_history: []const ClientTabHistory = &.{},
    pane_history: []const ClientPaneHistory = &.{},
    creation_time: u64 = 0,
};

pub const PluginInfo = struct {
    plugin_id: u32,
    plugin_url: []const u8,
    plugin_config: []const ContextItem = &.{},
};

pub const ClientTabHistory = struct {
    client_id: u32,
    tab_history: []const u32 = &.{},
};

pub const ClientPaneHistory = struct {
    client_id: u32,
    pane_history: []const PaneId = &.{},
};

pub const ResurrectableSession = struct {
    name: []const u8,
    creation_time: u64,
};

pub const ClientInfo = struct {
    client_id: u32,
    pane_id: PaneId,
    running_command: []const u8,
    is_current_client: bool = false,
};

pub const FileMetadata = data.FileMetadata;

pub const PaneContents = struct {
    viewport: []const []const u8 = &.{},
    selected_text: ?SelectedText = null,
    lines_above_viewport: []const []const u8 = &.{},
    lines_below_viewport: []const []const u8 = &.{},
};

pub const SelectedText = struct {
    start: Position,
    end: Position,
};

pub const PaneContentsEntry = struct {
    pane_id: PaneId,
    pane_contents: PaneContents,
};

pub const LayoutWithError = struct {
    layout_name: []const u8,
    err: LayoutParsingError,
};

pub const LayoutParsingError = union(enum) {
    kdl_error: KdlErrorVariant,
    syntax_error,
};

pub const KdlErrorVariant = struct {
    kdl_error: KdlError,
    file_name: []const u8,
    source_code: []const u8,
};

pub const KdlError = struct {
    error_message: []const u8,
    offset: ?u64 = null,
    len: ?u64 = null,
    help_message: ?[]const u8 = null,
};

pub const SyntaxError = struct {};

pub const WebServerStatusIndication = enum {
    online,
    offline,
    different_version,
};

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

// ---------------------------------------------------------------------------
// EventType — 47 variants
// ---------------------------------------------------------------------------

pub const EventType = enum {
    mode_update,
    tab_update,
    pane_update,
    key,
    mouse,
    timer,
    copy_to_clipboard,
    system_clipboard_failure,
    input_received,
    visible,
    custom_message,
    file_system_create,
    file_system_read,
    file_system_update,
    file_system_delete,
    permission_request_result,
    session_update,
    run_command_result,
    web_request_result,
    command_pane_opened,
    command_pane_exited,
    pane_closed,
    edit_pane_opened,
    edit_pane_exited,
    command_pane_re_run,
    failed_to_write_config_to_disk,
    list_clients,
    host_folder_changed,
    failed_to_change_host_folder,
    pasted_text,
    config_was_written_to_disk,
    web_server_status,
    before_close,
    failed_to_start_web_server,
    intercepted_key_press,
    pane_render_report,
    user_action,
    action_complete,
    cwd_changed,
    available_layout_info,
    plugin_configuration_changed,
    highlight_clicked,
    pane_render_report_with_ansi,
    initial_keybinds,
    command_changed,
    host_terminal_theme_changed,
};

// ---------------------------------------------------------------------------
// Event — union with 40 payload variants
// ---------------------------------------------------------------------------

pub const Event = union(enum) {
    mode_update: ModeUpdatePayload,
    tab_update: TabUpdatePayload,
    pane_update: PaneUpdatePayload,
    key: Key,
    mouse: MouseEventName,
    timer: f32,
    copy_to_clipboard: CopyDestination,
    visible: bool,
    custom_message: CustomMessagePayload,
    file_system: FileListPayload,
    permission_request_result: PermissionRequestResultPayload,
    session_update: SessionUpdatePayload,
    run_command_result: RunCommandResultPayload,
    web_request_result: WebRequestResultPayload,
    command_pane_opened: CommandPaneOpenedPayload,
    command_pane_exited: CommandPaneExitedPayload,
    pane_closed: PaneClosedPayload,
    edit_pane_opened: EditPaneOpenedPayload,
    edit_pane_exited: EditPaneExitedPayload,
    command_pane_re_run: CommandPaneReRunPayload,
    failed_to_write_config_to_disk: FailedToWriteConfigToDiskPayload,
    list_clients: ListClientsPayload,
    host_folder_changed: HostFolderChangedPayload,
    failed_to_change_host_folder: FailedToChangeHostFolderPayload,
    pasted_text: PastedTextPayload,
    web_server_status: WebServerStatusPayload,
    failed_to_start_web_server: FailedToStartWebServerPayload,
    intercepted_key_press: Key,
    pane_render_report: PaneRenderReportPayload,
    user_action: UserActionPayload,
    action_complete: ActionCompletePayload,
    cwd_changed: CwdChangedPayload,
    available_layout_info: AvailableLayoutInfoPayload,
    plugin_configuration_changed: PluginConfigurationChangedPayload,
    highlight_clicked: HighlightClickedPayload,
    pane_render_report_with_ansi: PaneRenderReportPayload,
    initial_keybinds: InitialKeybindsPayload,
    command_changed: CommandChangedPayload,
    host_terminal_theme_changed: HostTerminalThemeChangedPayload,
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "zeg utils plugin_api event EventType 枚举完整" {
    try std.testing.expectEqual(@as(usize, 46), @typeInfo(EventType).@"enum".field_names.len);
}

test "zeg utils plugin_api event Event 构造" {
    const e = Event{ .visible = true };
    _ = e;
}

test "zeg utils plugin_api event TabInfo 构造" {
    const ti = TabInfo{
        .position = 0,
        .name = "test",
        .active = true,
    };
    try std.testing.expectEqual(@as(u32, 0), ti.position);
}
