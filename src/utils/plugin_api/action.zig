/// Plugin action types — actions that plugins can trigger.
///
/// Reuses shared types from utils/data.zig and utils/ipc/common_types.zig.

const std = @import("std");
const data = @import("../data.zig");
const ipc_common = @import("../ipc/common_types.zig");

pub const Direction = data.Direction;
pub const InputMode = data.InputMode;
pub const PaneId = data.PaneId;
pub const UnblockCondition = data.UnblockCondition;
pub const Resize = data.Resize;
pub const KeyWithModifier = data.KeyWithModifier;

pub const SplitDirection = ipc_common.SplitDirection;
pub const PercentOrFixed = ipc_common.PercentOrFixed;
pub const LayoutConstraint = ipc_common.LayoutConstraint;
pub const LayoutConstraintWithValue = ipc_common.LayoutConstraintWithValue;
pub const RunPluginLocation = ipc_common.RunPluginLocation;
pub const RunPluginLocationData = ipc_common.RunPluginLocationData;
pub const PluginTag = ipc_common.PluginTag;
pub const RunPluginOrAlias = ipc_common.RunPluginOrAlias;
pub const RunPlugin = ipc_common.RunPlugin;
pub const PluginAlias = ipc_common.PluginAlias;
pub const CommandOrPluginFile = ipc_common.CommandOrPluginFile;
pub const CommandOrPlugin = ipc_common.CommandOrPlugin;
pub const RunCommandAction = ipc_common.RunCommandAction;
pub const FloatingPaneCoordinates = ipc_common.FloatingPaneCoordinates;
pub const TiledPaneLayout = ipc_common.TiledPaneLayout;
pub const FloatingPaneLayout = ipc_common.FloatingPaneLayout;
pub const SwapTiledLayout = ipc_common.SwapTiledLayout;
pub const SwapFloatingLayout = ipc_common.SwapFloatingLayout;
pub const LayoutConstraintTiledPair = ipc_common.LayoutConstraintTiledPair;
pub const LayoutConstraintFloatingPair = ipc_common.LayoutConstraintFloatingPair;
pub const NewPanePlacement = ipc_common.NewPanePlacement;
pub const Position = ipc_common.Position;
pub const SearchDirection = ipc_common.SearchDirection;
pub const SearchOption = ipc_common.SearchOption;

// ---------------------------------------------------------------------------
// Plugin-specific types from action.proto that differ from ipc_common
// ---------------------------------------------------------------------------

pub const WritePayload = struct {
    bytes_to_write: []const u8 = &.{},
    key_with_modifier: ?KeyWithModifier = null,
    is_kitty_keyboard_protocol: bool = false,
};

pub const WriteCharsPayload = struct {
    chars: []const u8,
};

pub const DumpScreenPayload = struct {
    file_path: []const u8,
    include_scrollback: bool = false,
    pane_id: ?PaneId = null,
    dump_to_stdout: bool = false,
    ansi: bool = false,
};

pub const ScrollAtPayload = struct {
    position: Position,
};

pub const NewPanePayload = struct {
    direction: ?Direction = null,
    pane_name: ?[]const u8 = null,
};

pub const NewBlockingPanePayload = struct {
    placement: NewPanePlacement,
    pane_name: ?[]const u8 = null,
    command: ?RunCommandAction = null,
    unblock_condition: ?UnblockCondition = null,
    near_current_pane: bool = false,
};

pub const NewInPlacePanePayload = struct {
    command: ?RunCommandAction = null,
    pane_name: ?[]const u8 = null,
    near_current_pane: bool = false,
    pane_id_to_replace: ?PaneId = null,
    close_replaced_pane: bool = false,
};

pub const EditFilePayload = struct {
    file_to_edit: []const u8,
    line_number: ?u32 = null,
    cwd: ?[]const u8 = null,
    direction: ?Direction = null,
    should_float: bool = false,
    near_current_pane: bool = false,
};

pub const NewFloatingPanePayload = struct {
    command: ?RunCommandAction = null,
    near_current_pane: bool = false,
};

pub const NewTiledPanePayload = struct {
    command: ?RunCommandAction = null,
    direction: ?Direction = null,
    near_current_pane: bool = false,
    borderless: ?bool = null,
};

pub const SwitchToModePayload = struct {
    input_mode: InputMode,
};

pub const LaunchOrFocusPluginPayload = struct {
    plugin_url: []const u8,
    should_float: bool = false,
    plugin_configuration: []const NameAndValue = &.{},
    move_to_focused_tab: bool = false,
    should_open_in_place: bool = false,
    skip_plugin_cache: bool = false,
};

pub const GoToTabNamePayload = struct {
    tab_name: []const u8,
    create: bool = false,
};

pub const NewPluginPanePayload = struct {
    plugin_url: []const u8,
    pane_name: ?[]const u8 = null,
    skip_plugin_cache: bool = false,
};

pub const MovePanePayload = struct {
    direction: ?Direction = null,
};

pub const CliPipePayload = struct {
    name: ?[]const u8 = null,
    payload: []const u8,
    args: []const NameAndValue = &.{},
    plugin: ?[]const u8 = null,
};

pub const SetPaneBorderlessPayload = struct {
    pane_id: PaneId,
    borderless: bool,
};

pub const ShowFloatingPanesPayload = struct {
    tab_id: ?u32 = null,
};

pub const HideFloatingPanesPayload = struct {
    tab_id: ?u32 = null,
};

pub const AreFloatingPanesVisiblePayload = struct {
    tab_id: ?u32 = null,
};

pub const MouseEventPayload = struct {
    event_type: u32,
    left: bool = false,
    right: bool = false,
    middle: bool = false,
    wheel_up: bool = false,
    wheel_down: bool = false,
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
    line: i64,
    column: i64,
};

pub const PaneIdAndShouldFloat = struct {
    pane_id: u32,
    should_float: bool = false,
    should_be_in_place: bool = false,
};

pub const IdAndName = struct {
    name: []const u8 = &.{},
    id: u32,
};

pub const TabIdAndName = struct {
    tab_id: u64,
    name: []const u8,
};

pub const NameAndValue = struct {
    name: []const u8,
    value: []const u8,
};

pub const PluginConfiguration = struct {
    name_and_value: []const NameAndValue = &.{},
};

pub const MoveTabDirection = enum {
    left,
    right,
};

pub const NewTabPayload = struct {
    tiled_layout: ?TiledPaneLayout = null,
    floating_layouts: []const FloatingPaneLayout = &.{},
    swap_tiled_layouts: []const SwapTiledLayout = &.{},
    swap_floating_layouts: []const SwapFloatingLayout = &.{},
    tab_name: ?[]const u8 = null,
    should_change_focus_to_new_tab: bool = true,
    cwd: ?[]const u8 = null,
    initial_panes: []const CommandOrPlugin = &.{},
    first_pane_unblock_condition: ?UnblockCondition = null,
};

pub const TabLayoutInfo = struct {
    tab_index: u32,
    tab_name: ?[]const u8 = null,
    tiled_layout: TiledPaneLayout,
    floating_layouts: []const FloatingPaneLayout = &.{},
    swap_tiled_layouts: []const SwapTiledLayout = &.{},
    swap_floating_layouts: []const SwapFloatingLayout = &.{},
};

pub const OverrideLayoutPayload = struct {
    tabs: []const TabLayoutInfo,
    retain_existing_terminal_panes: bool = false,
    retain_existing_plugin_panes: bool = false,
    apply_only_to_active_tab: bool = false,
};

pub const PluginConfigurationItem = struct {
    name: []const u8,
    value: []const u8,
};

// ---------------------------------------------------------------------------
// ActionName — 103 variants
// ---------------------------------------------------------------------------

pub const ActionName = enum {
    quit,
    write,
    write_chars,
    switch_to_mode,
    switch_mode_for_all_clients,
    resize,
    focus_next_pane,
    focus_previous_pane,
    focus_next_in_stack,
    focus_previous_in_stack,
    switch_focus,
    move_focus,
    move_focus_or_tab,
    move_pane,
    move_pane_backwards,
    clear_screen,
    dump_screen,
    scroll_up,
    scroll_up_at,
    scroll_down,
    scroll_down_at,
    scroll_to_bottom,
    scroll_to_top,
    page_scroll_up,
    page_scroll_down,
    half_page_scroll_up,
    half_page_scroll_down,
    toggle_focus_fullscreen,
    toggle_pane_frames,
    toggle_active_sync_tab,
    new_pane,
    edit_file,
    new_floating_pane,
    new_tiled_pane,
    toggle_pane_embed_or_floating,
    toggle_floating_panes,
    close_focus,
    pane_name_input,
    undo_rename_pane,
    new_tab,
    no_op,
    go_to_next_tab,
    go_to_previous_tab,
    close_tab,
    go_to_tab,
    go_to_tab_name,
    toggle_tab,
    tab_name_input,
    undo_rename_tab,
    run,
    detach,
    left_click,
    right_click,
    middle_click,
    launch_or_focus_plugin,
    left_mouse_release,
    right_mouse_release,
    middle_mouse_release,
    search_input,
    search,
    search_toggle_option,
    toggle_mouse_mode,
    previous_swap_layout,
    next_swap_layout,
    query_tab_names,
    new_tiled_plugin_pane,
    new_floating_plugin_pane,
    start_or_reload_plugin,
    close_terminal_pane,
    close_plugin_pane,
    focus_terminal_pane_with_id,
    focus_plugin_pane_with_id,
    rename_terminal_pane,
    rename_plugin_pane,
    rename_tab,
    break_pane,
    break_pane_right,
    break_pane_left,
    rename_session,
    launch_plugin,
    cli_pipe,
    move_tab,
    keybind_pipe,
    toggle_pane_pinned,
    mouse_event,
    toggle_pane_in_group,
    toggle_group_marking,
    new_stacked_pane,
    switch_session,
    new_blocking_pane,
    new_in_place_pane,
    override_layout,
    set_pane_borderless,
    go_to_tab_by_id,
    close_tab_by_id,
    rename_tab_by_id,
    show_floating_panes,
    hide_floating_panes,
    are_floating_panes_visible,
    set_dark_theme,
    set_light_theme,
    toggle_theme,
};

// ---------------------------------------------------------------------------
// Action — union with optional payload
// ---------------------------------------------------------------------------

pub const Action = union(enum) {
    quit,
    write: WritePayload,
    write_chars: WriteCharsPayload,
    switch_to_mode: SwitchToModePayload,
    switch_mode_for_all_clients: SwitchToModePayload,
    resize: ipc_common.ResizeAction,
    focus_next_pane,
    focus_previous_pane,
    focus_next_in_stack,
    focus_previous_in_stack,
    switch_focus,
    move_focus: Direction,
    move_focus_or_tab: Direction,
    move_pane: MovePanePayload,
    move_pane_backwards,
    clear_screen,
    dump_screen: DumpScreenPayload,
    scroll_up,
    scroll_up_at: ScrollAtPayload,
    scroll_down,
    scroll_down_at: ScrollAtPayload,
    scroll_to_bottom,
    scroll_to_top,
    page_scroll_up,
    page_scroll_down,
    half_page_scroll_up,
    half_page_scroll_down,
    toggle_focus_fullscreen,
    toggle_pane_frames,
    toggle_active_sync_tab,
    new_pane: NewPanePayload,
    edit_file: EditFilePayload,
    new_floating_pane: NewFloatingPanePayload,
    new_tiled_pane: NewTiledPanePayload,
    toggle_pane_embed_or_floating,
    toggle_floating_panes,
    close_focus,
    pane_name_input: []const u8,
    undo_rename_pane,
    new_tab: NewTabPayload,
    no_op,
    go_to_next_tab,
    go_to_previous_tab,
    close_tab,
    go_to_tab: u32,
    go_to_tab_name: GoToTabNamePayload,
    toggle_tab,
    tab_name_input: []const u8,
    undo_rename_tab,
    run: RunCommandAction,
    detach,
    left_click: Position,
    right_click: Position,
    middle_click: Position,
    launch_or_focus_plugin: LaunchOrFocusPluginPayload,
    left_mouse_release: Position,
    right_mouse_release: Position,
    middle_mouse_release: Position,
    search_input: []const u8,
    search: SearchDirection,
    search_toggle_option: SearchOption,
    toggle_mouse_mode,
    previous_swap_layout,
    next_swap_layout,
    query_tab_names,
    new_tiled_plugin_pane: NewPluginPanePayload,
    new_floating_plugin_pane: NewPluginPanePayload,
    start_or_reload_plugin: []const u8,
    close_terminal_pane: u32,
    close_plugin_pane: u32,
    focus_terminal_pane_with_id: PaneIdAndShouldFloat,
    focus_plugin_pane_with_id: PaneIdAndShouldFloat,
    rename_terminal_pane: IdAndName,
    rename_plugin_pane: IdAndName,
    rename_tab: IdAndName,
    break_pane,
    break_pane_right,
    break_pane_left,
    rename_session: []const u8,
    launch_plugin: LaunchOrFocusPluginPayload,
    cli_pipe: CliPipePayload,
    move_tab: MoveTabDirection,
    keybind_pipe,
    toggle_pane_pinned,
    mouse_event: MouseEventPayload,
    toggle_pane_in_group,
    toggle_group_marking,
    new_stacked_pane,
    switch_session,
    new_blocking_pane: NewBlockingPanePayload,
    new_in_place_pane: NewInPlacePanePayload,
    override_layout: OverrideLayoutPayload,
    set_pane_borderless: SetPaneBorderlessPayload,
    go_to_tab_by_id: u64,
    close_tab_by_id: u64,
    rename_tab_by_id: TabIdAndName,
    show_floating_panes: ShowFloatingPanesPayload,
    hide_floating_panes: HideFloatingPanesPayload,
    are_floating_panes_visible: AreFloatingPanesVisiblePayload,
    set_dark_theme,
    set_light_theme,
    toggle_theme,
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "zeg utils plugin_api action ActionName 枚举完整" {
    try std.testing.expectEqual(@as(usize, 102), @typeInfo(ActionName).@"enum".field_names.len);
}

test "zeg utils plugin_api action Action 单元变体" {
    const a = Action.quit;
    _ = a;
    const b = Action{ .write = .{ .bytes_to_write = &.{ 0x48 } } };
    _ = b;
}
