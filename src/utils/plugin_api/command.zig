/// Plugin command types — commands plugins can send to the host.
///
/// Reuses types from data.zig, ipc/common_types.zig, action.zig, and event.zig.

const std = @import("std");
const data = @import("../data.zig");
const ipc_common = @import("../ipc/common_types.zig");
const plugin_action = @import("action.zig");
const plugin_event = @import("event.zig");

pub const PaneId = data.PaneId;
pub const PermissionType = data.PermissionType;
pub const InputMode = data.InputMode;
pub const Direction = data.Direction;
pub const RunCommandAction = ipc_common.RunCommandAction;
pub const FloatingPaneCoordinates = ipc_common.FloatingPaneCoordinates;
pub const Action = plugin_action.Action;
pub const ContextItem = plugin_event.ContextItem;
pub const Key = plugin_event.Key;
pub const PaneIdAndShouldFloat = plugin_action.PaneIdAndShouldFloat;
pub const EventType = plugin_event.EventType;
pub const PaneInfo = plugin_event.PaneInfo;
pub const TabInfo = plugin_event.TabInfo;
pub const SessionManifest = plugin_event.SessionManifest;
pub const LayoutInfo = ipc_common.LayoutInfo;
pub const LayoutMetadata = ipc_common.LayoutMetadata;
pub const TabMetadata = ipc_common.TabMetadata;
pub const PaneMetadata = ipc_common.PaneMetadata;

// ---------------------------------------------------------------------------
// Payload types unique to plugin commands
// ---------------------------------------------------------------------------

pub const SubscribePayload = struct {
    event_types: []const EventType = &.{},
};

pub const UnsubscribePayload = struct {
    event_types: []const EventType = &.{},
};

pub const FileToOpen = struct {
    path: []const u8,
    line_number: ?i32 = null,
    cwd: ?[]const u8 = null,
};

pub const OpenFilePayload = struct {
    file_to_open: FileToOpen,
    floating_pane_coordinates: ?FloatingPaneCoordinates = null,
    context: []const ContextItem = &.{},
};

pub const OpenCommandPanePayload = struct {
    command_to_run: CommandToRun,
    floating_pane_coordinates: ?FloatingPaneCoordinates = null,
    context: []const ContextItem = &.{},
};

pub const CommandToRun = struct {
    path: []const u8,
    args: []const []const u8 = &.{},
    cwd: ?[]const u8 = null,
};

pub const SwitchTabToPayload = struct {
    tab_index: u32,
};

pub const SetTimeoutPayload = struct {
    seconds: f64,
};

pub const ExecCmdPayload = struct {
    command_line: []const []const u8 = &.{},
};

pub const RunCommandPayloadPlugin = struct {
    command_line: []const []const u8 = &.{},
    env_variables: []const EnvVariable = &.{},
    cwd: []const u8,
    context: []const ContextItem = &.{},
};

pub const EnvVariable = struct {
    name: []const u8,
    value: []const u8,
};

pub const WebRequestPayload = struct {
    url: []const u8,
    verb: HttpVerb,
    headers: []const plugin_event.Header = &.{},
    body: []const u8 = &.{},
    context: []const ContextItem = &.{},
};

pub const HttpVerb = enum {
    get,
    post,
    put,
    delete,
};

pub const PluginMessagePayload = struct {
    message: PluginMessage,
};

pub const PluginMessage = struct {
    name: []const u8,
    payload: []const u8,
    worker_name: ?[]const u8 = null,
};

pub const ResizePayload = struct {
    direction: Direction,
    resize: data.Resize,
};

pub const MovePayload = struct {
    direction: Direction,
};

pub const RequestPluginPermissionPayload = struct {
    permissions: []const PermissionType = &.{},
};

pub const SwitchSessionPayloadPlugin = struct {
    name: ?[]const u8 = null,
    tab_position: ?u32 = null,
    pane_id: ?u32 = null,
    pane_id_is_plugin: ?bool = null,
    layout: ?LayoutInfo = null,
    cwd: ?[]const u8 = null,
};

pub const IdAndNewName = struct {
    id: u32,
    new_name: []const u8,
};

pub const MessageToPluginPayload = struct {
    plugin_url: ?[]const u8 = null,
    plugin_config: []const ContextItem = &.{},
    message_name: []const u8,
    message_payload: ?[]const u8 = null,
    message_args: []const ContextItem = &.{},
    new_plugin_args: ?NewPluginArgs = null,
    destination_plugin_id: ?u32 = null,
    floating_pane_coordinates: ?FloatingPaneCoordinates = null,
};

pub const NewPluginArgs = struct {
    should_float: ?bool = null,
    pane_id_to_replace: ?PaneId = null,
    pane_title: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    skip_cache: bool = false,
    should_focus: ?bool = null,
};

pub const KillSessionsPayload = struct {
    session_names: []const []const u8 = &.{},
};

pub const CliPipeOutputPayload = struct {
    pipe_name: []const u8,
    output: []const u8,
};

pub const NewTabsWithLayoutInfoPayload = struct {
    layout_info: LayoutInfo,
};

pub const ReconfigurePayload = struct {
    config: []const u8,
    write_to_disk: bool = false,
};

pub const HidePaneWithIdPayload = struct {
    pane_id: PaneId,
};

pub const ShowPaneWithIdPayload = struct {
    pane_id: PaneId,
    should_float_if_hidden: bool = false,
    should_focus_pane: bool = false,
};

pub const RerunCommandPanePayload = struct {
    terminal_pane_id: u32,
};

pub const ResizePaneIdWithDirectionPayload = struct {
    resize: ResizePayload,
    pane_id: PaneId,
};

pub const WriteToPaneIdPayload = struct {
    bytes_to_write: []const u8 = &.{},
    pane_id: PaneId,
};

pub const WriteCharsToPaneIdPayload = struct {
    chars_to_write: []const u8,
    pane_id: PaneId,
};

pub const MovePaneWithPaneIdPayload = struct {
    pane_id: PaneId,
};

pub const MovePaneWithPaneIdInDirectionPayload = struct {
    pane_id: PaneId,
    direction: Direction,
};

pub const ClearScreenForPaneIdPayload = struct {
    pane_id: PaneId,
};

pub const ScrollInPaneIdPayload = struct {
    pane_id: PaneId,
};

pub const TogglePaneIdFullscreenPayload = struct {
    pane_id: PaneId,
};

pub const TogglePaneEmbedOrEjectForPaneIdPayload = struct {
    pane_id: PaneId,
};

pub const CloseTabWithIndexPayload = struct {
    tab_index: u32,
};

pub const BreakPanesToNewTabPayload = struct {
    pane_ids: []const PaneId = &.{},
    should_change_focus_to_new_tab: bool = true,
    new_tab_name: ?[]const u8 = null,
};

pub const BreakPanesToTabWithIndexPayload = struct {
    pane_ids: []const PaneId = &.{},
    tab_index: u32,
    should_change_focus_to_target_tab: bool = false,
};

pub const BreakPanesToTabWithIdPayload = struct {
    pane_ids: []const PaneId = &.{},
    tab_id: u64,
    should_change_focus_to_target_tab: bool = false,
};

pub const ReloadPluginPayload = struct {
    plugin_id: u32,
};

pub const LoadNewPluginPayload = struct {
    plugin_url: []const u8,
    plugin_config: []const ContextItem = &.{},
    should_load_plugin_in_background: bool = false,
    should_skip_plugin_cache: bool = false,
};

pub const RebindKeysPayload = struct {
    keys_to_rebind: []const KeyToRebind = &.{},
    keys_to_unbind: []const KeyToUnbind = &.{},
    write_config_to_disk: bool = false,
};

pub const KeyToRebind = struct {
    input_mode: InputMode,
    key: Key,
    actions: []const Action = &.{},
};

pub const KeyToUnbind = struct {
    input_mode: InputMode,
    key: Key,
};

pub const ChangeHostFolderPayload = struct {
    new_host_folder: []const u8,
};

pub const SetFloatingPanePinnedPayload = struct {
    pane_id: PaneId,
    should_be_pinned: bool,
};

pub const StackPanesPayload = struct {
    pane_ids: []const PaneId = &.{},
};

pub const ChangeFloatingPanesCoordinatesPayload = struct {
    pane_ids_and_coordinates: []const PaneIdAndFloatingCoordinates = &.{},
};

pub const PaneIdAndFloatingCoordinates = struct {
    pane_id: PaneId,
    floating_pane_coordinates: FloatingPaneCoordinates,
};

pub const OpenPaneNearPluginPayload = struct {
    file_to_open: FileToOpen,
    command_to_run: CommandToRun,
    floating_pane_coordinates: ?FloatingPaneCoordinates = null,
    context: []const ContextItem = &.{},
    close_plugin_after_replace: bool = false,
};

pub const GroupAndUngroupPanesPayload = struct {
    pane_ids_to_group: []const PaneId = &.{},
    pane_ids_to_ungroup: []const PaneId = &.{},
    for_all_clients: bool = false,
};

pub const HighlightAndUnhighlightPanesPayload = struct {
    pane_ids_to_highlight: []const PaneId = &.{},
    pane_ids_to_unhighlight: []const PaneId = &.{},
};

pub const CloseMultiplePanesPayload = struct {
    pane_ids: []const PaneId = &.{},
};

pub const FloatMultiplePanesPayload = struct {
    pane_ids: []const PaneId = &.{},
};

pub const EmbedMultiplePanesPayload = struct {
    pane_ids: []const PaneId = &.{},
};

pub const SetSelfMouseSelectionSupportPayload = struct {
    support_mouse_selection: bool,
};

pub const GenerateWebLoginTokenPayload = struct {
    token_label: ?[]const u8 = null,
    read_only: ?bool = null,
};

pub const RevokeWebLoginTokenPayload = struct {
    token_label: []const u8,
};

pub const RenameWebLoginTokenPayload = struct {
    old_name: []const u8,
    new_name: []const u8,
};

pub const ReplacePaneWithExistingPanePayload = struct {
    pane_id_to_replace: PaneId,
    existing_pane_id: PaneId,
    suppress_replaced_pane: bool = false,
};

pub const NewTabPayloadSimple = struct {
    name: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
};

pub const GetPaneScrollbackPayload = struct {
    pane_id: PaneId,
    get_full_scrollback: bool = false,
};

pub const RunActionPayload = struct {
    action: Action,
    context: []const ContextItem = &.{},
};

pub const ShowCursorPayload = struct {
    position: ?CursorPosition = null,
};

pub const CursorPosition = struct {
    x: u32,
    y: u32,
};

pub const CopyToClipboardPayload = struct {
    text: []const u8,
};

pub const GetPanePidPayload = struct {
    pane_id: PaneId,
};

pub const OverrideLayoutPayload = struct {
    layout_info: LayoutInfo,
    context: []const ContextItem = &.{},
    retain_existing_terminal_panes: bool = false,
    retain_existing_plugin_panes: bool = false,
    apply_only_to_active_tab: bool = false,
};

pub const SaveLayoutPayload = struct {
    layout_name: []const u8,
    layout_kdl: []const u8,
    overwrite: bool = false,
};

pub const DeleteLayoutPayload = struct {
    layout_name: []const u8,
};

pub const EditLayoutPayload = struct {
    layout_name: []const u8,
    context: []const ContextItem = &.{},
};

pub const DumpLayoutPayload = struct {
    layout_name: []const u8,
};

pub const GenerateRandomNamePayload = struct {};

pub const ParseLayoutPayload = struct {
    layout_string: []const u8,
};

pub const RenameLayoutPayload = struct {
    old_layout_name: []const u8,
    new_layout_name: []const u8,
};

pub const TogglePaneBorderlessPayload = struct {
    pane_id: PaneId,
};

pub const SetPaneBorderlessPayload = struct {
    pane_id: PaneId,
    borderless: bool,
};

pub const SaveSessionPayload = struct {};

pub const DumpSessionLayoutPayload = struct {
    tab_index: ?u32 = null,
};

pub const GetFocusedPaneInfoPayload = struct {};

pub const GetPaneInfoPayload = struct {
    pane_id: PaneId,
};

pub const GetTabInfoPayload = struct {
    tab_id: u64,
};

pub const GetPaneRunningCommandPayload = struct {
    pane_id: PaneId,
};

pub const GetPaneCwdPayload = struct {
    pane_id: PaneId,
};

pub const GetSessionEnvironmentVariablesPayload = struct {};

pub const SwitchTabToIdPayload = struct {
    tab_id: u64,
};

pub const GoToTabWithIdPayload = struct {
    tab_id: u64,
};

pub const CloseTabWithIdPayload = struct {
    tab_id: u64,
};

pub const RenameTabWithIdPayload = struct {
    tab_id: u64,
    new_name: []const u8,
};

pub const OpenPaneInNewTabPayload = struct {
    plugin_url: []const u8,
    configuration: []const ContextItem = &.{},
    context: []const ContextItem = &.{},
};

pub const OpenCommandPaneInPlaceOfPaneIdPayload = struct {
    pane_id_to_replace: PaneId,
    command_to_run: CommandToRun,
    close_replaced_pane: bool = false,
    context: []const ContextItem = &.{},
};

pub const OpenTerminalPaneInPlaceOfPaneIdPayload = struct {
    pane_id_to_replace: PaneId,
    cwd: ?FileToOpen = null,
    close_replaced_pane: bool = false,
};

pub const OpenEditPaneInPlaceOfPaneIdPayload = struct {
    pane_id_to_replace: PaneId,
    file_to_open: FileToOpen,
    close_replaced_pane: bool = false,
    context: []const ContextItem = &.{},
};

pub const HideFloatingPanesPayload = struct {
    tab_id: ?u32 = null,
};

pub const ShowFloatingPanesPayload = struct {
    tab_id: ?u32 = null,
};

pub const SetPaneColorPayload = struct {
    pane_id: PaneId,
    fg: ?[]const u8 = null,
    bg: ?[]const u8 = null,
};

pub const SetPaneRegexHighlightsPayload = struct {
    pane_id: PaneId,
    highlights: []const RegexHighlight = &.{},
};

pub const RegexHighlight = data.RegexHighlight;

pub const ClearPaneHighlightsPayload = struct {
    pane_id: PaneId,
};

pub const OpenPluginPaneFloatingPayload = struct {
    plugin_url: []const u8,
    configuration: []const ContextItem = &.{},
    floating_pane_coordinates: ?FloatingPaneCoordinates = null,
    context: []const ContextItem = &.{},
};

pub const GetSessionListPayload = struct {};

pub const ListWebLoginTokensPayload = struct {};
pub const RevokeAllWebLoginTokensPayload = struct {};

pub const InterceptKeyPressesPayload = struct {
    keys_to_intercept: []const Key = &.{},
};

pub const ClearKeyPressesInterceptsPayload = struct {};

// ---------------------------------------------------------------------------
// CommandName — 214 variants
// ---------------------------------------------------------------------------

pub const CommandName = enum {
    subscribe,
    unsubscribe,
    set_selectable,
    get_plugin_ids,
    get_zeg_version,
    open_file,
    open_file_floating,
    open_terminal,
    open_terminal_floating,
    open_command_pane,
    open_command_pane_floating,
    switch_tab_to,
    set_timeout,
    exec_cmd,
    post_message_to,
    post_message_to_plugin,
    hide_self,
    show_self,
    switch_to_mode,
    new_tabs_with_layout,
    new_tab,
    go_to_next_tab,
    go_to_previous_tab,
    resize,
    resize_with_direction,
    focus_next_pane,
    focus_previous_pane,
    move_focus,
    move_focus_or_tab,
    detach,
    write,
    write_chars,
    toggle_tab,
    move_pane,
    move_pane_with_direction,
    clear_screen,
    scroll_up,
    scroll_down,
    scroll_to_top,
    scroll_to_bottom,
    page_scroll_up,
    page_scroll_down,
    toggle_focus_fullscreen,
    toggle_pane_frames,
    toggle_pane_embed_or_eject,
    undo_rename_pane,
    close_focus,
    toggle_active_tab_sync,
    close_focused_tab,
    undo_rename_tab,
    quit_zeg,
    previous_swap_layout,
    next_swap_layout,
    go_to_tab_name,
    focus_or_create_tab,
    go_to_tab,
    start_or_reload_plugin,
    close_terminal_pane,
    close_plugin_pane,
    focus_terminal_pane,
    focus_plugin_pane,
    rename_terminal_pane,
    rename_plugin_pane,
    rename_tab,
    report_crash,
    request_plugin_permissions,
    switch_session,
    open_terminal_in_place,
    open_command_in_place,
    open_file_in_place,
    run_command,
    web_request,
    delete_dead_session,
    delete_all_dead_sessions,
    rename_session,
    unblock_cli_pipe_input,
    block_cli_pipe_input,
    cli_pipe_output,
    message_to_plugin,
    disconnect_other_clients,
    kill_sessions,
    scan_host_folder,
    watch_filesystem,
    dump_session_layout,
    close_self,
    new_tabs_with_layout_info,
    reconfigure,
    hide_pane_with_id,
    show_pane_with_id,
    open_command_pane_background,
    rerun_command_pane,
    resize_pane_id_with_direction,
    write_to_pane_id,
    write_chars_to_pane_id,
    move_pane_with_pane_id,
    move_pane_with_pane_id_in_direction,
    clear_screen_for_pane_id,
    scroll_up_in_pane_id,
    scroll_down_in_pane_id,
    scroll_to_top_in_pane_id,
    scroll_to_bottom_in_pane_id,
    page_scroll_up_in_pane_id,
    page_scroll_down_in_pane_id,
    toggle_pane_id_fullscreen,
    toggle_pane_embed_or_eject_for_pane_id,
    close_tab_with_index,
    break_panes_to_new_tab,
    break_panes_to_tab_with_index,
    reload_plugin,
    load_new_plugin,
    rebind_keys,
    list_clients,
    change_host_folder,
    set_floating_pane_pinned,
    stack_panes,
    change_floating_panes_coordinates,
    open_command_pane_near_plugin,
    open_terminal_near_plugin,
    open_terminal_floating_near_plugin,
    open_terminal_in_place_of_plugin,
    open_command_pane_floating_near_plugin,
    open_command_pane_in_place_of_plugin,
    open_file_near_plugin,
    open_file_floating_near_plugin,
    open_file_in_place_of_plugin,
    start_web_server,
    group_and_ungroup_panes,
    highlight_and_unhighlight_panes,
    close_multiple_panes,
    float_multiple_panes,
    embed_multiple_panes,
    share_current_session,
    stop_sharing_current_session,
    stop_web_server,
    query_web_server_status,
    set_self_mouse_selection_support,
    generate_web_login_token,
    revoke_web_login_token,
    list_web_login_tokens,
    revoke_all_web_login_tokens,
    rename_web_login_token,
    intercept_key_presses,
    clear_key_presses_intercepts,
    replace_pane_with_existing_pane,
    get_pane_scrollback,
    run_action,
    show_cursor,
    copy_to_clipboard,
    send_sigint_to_pane_id,
    send_sigkill_to_pane_id,
    get_pane_pid,
    override_layout,
    save_layout,
    delete_layout,
    edit_layout,
    generate_random_name,
    dump_layout,
    parse_layout,
    rename_layout,
    get_layout_dir,
    get_focused_pane_info,
    toggle_pane_borderless,
    set_pane_borderless,
    save_session,
    current_session_last_saved_time,
    get_pane_info,
    get_tab_info,
    get_pane_running_command,
    get_pane_cwd,
    switch_tab_to_id,
    go_to_tab_with_id,
    close_tab_with_id,
    rename_tab_with_id,
    break_panes_to_tab_with_id,
    get_session_environment_variables,
    open_command_pane_in_new_tab,
    open_plugin_pane_in_new_tab,
    open_editor_pane_in_new_tab,
    open_command_pane_in_place_of_pane_id,
    open_terminal_pane_in_place_of_pane_id,
    open_edit_pane_in_place_of_pane_id,
    hide_floating_panes,
    show_floating_panes,
    set_pane_color,
    set_pane_regex_highlights,
    clear_pane_highlights,
    open_plugin_pane_floating,
    list_windows_volumes,
    get_session_list,
    kill_sessions_and_reply,
    delete_dead_session_and_reply,
    delete_all_dead_sessions_and_reply,
};

// ---------------------------------------------------------------------------
// PluginCommand — union with 200+ variants
// ---------------------------------------------------------------------------

pub const PluginCommand = union(enum) {
    subscribe: SubscribePayload,
    unsubscribe: UnsubscribePayload,
    set_selectable: bool,
    get_plugin_ids,
    get_zeg_version,
    open_file: OpenFilePayload,
    open_file_floating: OpenFilePayload,
    open_terminal: OpenFilePayload,
    open_terminal_floating: OpenFilePayload,
    open_command_pane: OpenCommandPanePayload,
    open_command_pane_floating: OpenCommandPanePayload,
    switch_tab_to: SwitchTabToPayload,
    set_timeout: SetTimeoutPayload,
    exec_cmd: ExecCmdPayload,
    post_message_to: PluginMessagePayload,
    post_message_to_plugin: PluginMessagePayload,
    hide_self,
    show_self: bool,
    switch_to_mode: InputMode,
    new_tabs_with_layout: []const u8,
    new_tab: NewTabPayloadSimple,
    go_to_next_tab,
    go_to_previous_tab,
    resize: ResizePayload,
    resize_with_direction: ResizePayload,
    focus_next_pane,
    focus_previous_pane,
    move_focus: MovePayload,
    move_focus_or_tab: MovePayload,
    detach,
    write: []const u8,
    write_chars: []const u8,
    toggle_tab,
    move_pane,
    move_pane_with_direction: MovePayload,
    clear_screen,
    scroll_up,
    scroll_down,
    scroll_to_top,
    scroll_to_bottom,
    page_scroll_up,
    page_scroll_down,
    toggle_focus_fullscreen,
    toggle_pane_frames,
    toggle_pane_embed_or_eject,
    undo_rename_pane,
    close_focus,
    toggle_active_tab_sync,
    close_focused_tab,
    undo_rename_tab,
    quit_zeg,
    previous_swap_layout,
    next_swap_layout,
    go_to_tab_name: []const u8,
    focus_or_create_tab: []const u8,
    go_to_tab: u32,
    start_or_reload_plugin: []const u8,
    close_terminal_pane: u32,
    close_plugin_pane: u32,
    focus_terminal_pane: PaneIdAndShouldFloat,
    focus_plugin_pane: PaneIdAndShouldFloat,
    rename_terminal_pane: IdAndNewName,
    rename_plugin_pane: IdAndNewName,
    rename_tab: IdAndNewName,
    report_crash: []const u8,
    request_plugin_permissions: RequestPluginPermissionPayload,
    switch_session: SwitchSessionPayloadPlugin,
    open_terminal_in_place: OpenFilePayload,
    open_command_in_place: OpenCommandPanePayload,
    open_file_in_place: OpenFilePayload,
    run_command: RunCommandPayloadPlugin,
    web_request: WebRequestPayload,
    delete_dead_session: []const u8,
    delete_all_dead_sessions,
    rename_session: []const u8,
    unblock_cli_pipe_input: []const u8,
    block_cli_pipe_input: []const u8,
    cli_pipe_output: CliPipeOutputPayload,
    message_to_plugin: MessageToPluginPayload,
    disconnect_other_clients,
    kill_sessions: KillSessionsPayload,
    scan_host_folder: []const u8,
    watch_filesystem,
    dump_session_layout: DumpSessionLayoutPayload,
    close_self,
    new_tabs_with_layout_info: NewTabsWithLayoutInfoPayload,
    reconfigure: ReconfigurePayload,
    hide_pane_with_id: HidePaneWithIdPayload,
    show_pane_with_id: ShowPaneWithIdPayload,
    open_command_pane_background: OpenCommandPanePayload,
    rerun_command_pane: RerunCommandPanePayload,
    resize_pane_id_with_direction: ResizePaneIdWithDirectionPayload,
    write_to_pane_id: WriteToPaneIdPayload,
    write_chars_to_pane_id: WriteCharsToPaneIdPayload,
    move_pane_with_pane_id: MovePaneWithPaneIdPayload,
    move_pane_with_pane_id_in_direction: MovePaneWithPaneIdInDirectionPayload,
    clear_screen_for_pane_id: ClearScreenForPaneIdPayload,
    scroll_up_in_pane_id: ScrollInPaneIdPayload,
    scroll_down_in_pane_id: ScrollInPaneIdPayload,
    scroll_to_top_in_pane_id: ScrollInPaneIdPayload,
    scroll_to_bottom_in_pane_id: ScrollInPaneIdPayload,
    page_scroll_up_in_pane_id: ScrollInPaneIdPayload,
    page_scroll_down_in_pane_id: ScrollInPaneIdPayload,
    toggle_pane_id_fullscreen: TogglePaneIdFullscreenPayload,
    toggle_pane_embed_or_eject_for_pane_id: TogglePaneEmbedOrEjectForPaneIdPayload,
    close_tab_with_index: CloseTabWithIndexPayload,
    break_panes_to_new_tab: BreakPanesToNewTabPayload,
    break_panes_to_tab_with_index: BreakPanesToTabWithIndexPayload,
    reload_plugin: ReloadPluginPayload,
    load_new_plugin: LoadNewPluginPayload,
    rebind_keys: RebindKeysPayload,
    list_clients,
    change_host_folder: ChangeHostFolderPayload,
    set_floating_pane_pinned: SetFloatingPanePinnedPayload,
    stack_panes: StackPanesPayload,
    change_floating_panes_coordinates: ChangeFloatingPanesCoordinatesPayload,
    open_command_pane_near_plugin: OpenPaneNearPluginPayload,
    open_terminal_near_plugin: OpenPaneNearPluginPayload,
    open_terminal_floating_near_plugin: OpenPaneNearPluginPayload,
    open_terminal_in_place_of_plugin: OpenPaneNearPluginPayload,
    open_command_pane_floating_near_plugin: OpenPaneNearPluginPayload,
    open_command_pane_in_place_of_plugin: OpenPaneNearPluginPayload,
    open_file_near_plugin: OpenPaneNearPluginPayload,
    open_file_floating_near_plugin: OpenPaneNearPluginPayload,
    open_file_in_place_of_plugin: OpenPaneNearPluginPayload,
    group_and_ungroup_panes: GroupAndUngroupPanesPayload,
    highlight_and_unhighlight_panes: HighlightAndUnhighlightPanesPayload,
    close_multiple_panes: CloseMultiplePanesPayload,
    float_multiple_panes: FloatMultiplePanesPayload,
    embed_multiple_panes: EmbedMultiplePanesPayload,
    set_self_mouse_selection_support: SetSelfMouseSelectionSupportPayload,
    generate_web_login_token: GenerateWebLoginTokenPayload,
    revoke_web_login_token: RevokeWebLoginTokenPayload,
    list_web_login_tokens,
    revoke_all_web_login_tokens,
    rename_web_login_token: RenameWebLoginTokenPayload,
    intercept_key_presses: InterceptKeyPressesPayload,
    clear_key_presses_intercepts,
    replace_pane_with_existing_pane: ReplacePaneWithExistingPanePayload,
    get_pane_scrollback: GetPaneScrollbackPayload,
    run_action: RunActionPayload,
    show_cursor: ShowCursorPayload,
    copy_to_clipboard: CopyToClipboardPayload,
    send_sigint_to_pane_id: PaneId,
    send_sigkill_to_pane_id: PaneId,
    get_pane_pid: GetPanePidPayload,
    override_layout: OverrideLayoutPayload,
    save_layout: SaveLayoutPayload,
    delete_layout: DeleteLayoutPayload,
    edit_layout: EditLayoutPayload,
    generate_random_name,
    dump_layout: DumpLayoutPayload,
    parse_layout: ParseLayoutPayload,
    rename_layout: RenameLayoutPayload,
    get_layout_dir,
    get_focused_pane_info,
    toggle_pane_borderless: TogglePaneBorderlessPayload,
    set_pane_borderless: SetPaneBorderlessPayload,
    save_session,
    current_session_last_saved_time,
    get_pane_info: GetPaneInfoPayload,
    get_tab_info: GetTabInfoPayload,
    get_pane_running_command: GetPaneRunningCommandPayload,
    get_pane_cwd: GetPaneCwdPayload,
    switch_tab_to_id: SwitchTabToIdPayload,
    go_to_tab_with_id: GoToTabWithIdPayload,
    close_tab_with_id: CloseTabWithIdPayload,
    rename_tab_with_id: RenameTabWithIdPayload,
    break_panes_to_tab_with_id: BreakPanesToTabWithIdPayload,
    get_session_environment_variables,
    open_command_pane_in_new_tab: OpenPaneInNewTabPayload,
    open_plugin_pane_in_new_tab: OpenPaneInNewTabPayload,
    open_editor_pane_in_new_tab: OpenFilePayload,
    open_command_pane_in_place_of_pane_id: OpenCommandPaneInPlaceOfPaneIdPayload,
    open_terminal_pane_in_place_of_pane_id: OpenTerminalPaneInPlaceOfPaneIdPayload,
    open_edit_pane_in_place_of_pane_id: OpenEditPaneInPlaceOfPaneIdPayload,
    hide_floating_panes: HideFloatingPanesPayload,
    show_floating_panes: ShowFloatingPanesPayload,
    set_pane_color: SetPaneColorPayload,
    set_pane_regex_highlights: SetPaneRegexHighlightsPayload,
    clear_pane_highlights: ClearPaneHighlightsPayload,
    open_plugin_pane_floating: OpenPluginPaneFloatingPayload,
    get_session_list,
    kill_sessions_and_reply: KillSessionsPayload,
    delete_dead_session_and_reply: []const u8,
    delete_all_dead_sessions_and_reply,
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "zeg utils plugin_api command CommandName 枚举完整" {
    try std.testing.expectEqual(@as(usize, 192), @typeInfo(CommandName).@"enum".field_names.len);
}

test "zeg utils plugin_api command PluginCommand 构造" {
    const cmd = PluginCommand{ .get_plugin_ids = {} };
    _ = cmd;
}

test "zeg utils plugin_api command SetTimeoutPayload" {
    const p = SetTimeoutPayload{ .seconds = 1.5 };
    try std.testing.expectEqual(@as(f64, 1.5), p.seconds);
}
