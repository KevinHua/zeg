/// IPC common types for Zeg client-server protocol.
///
/// Reuses shared types from utils/data.zig where they already exist.

const std = @import("std");
const data = @import("../data.zig");

pub const Direction = data.Direction;
pub const InputMode = data.InputMode;
pub const UnblockCondition = data.UnblockCondition;
pub const Resize = data.Resize;
pub const PaneId = data.PaneId;
pub const KeyWithModifier = data.KeyWithModifier;
pub const BareKey = data.BareKey;
pub const KeyModifier = data.KeyModifier;
pub const PaletteColor = data.PaletteColor;
pub const WebSharing = data.WebSharing;

// ---------------------------------------------------------------------------
// Simple value types
// ---------------------------------------------------------------------------

pub const Size = struct {
    cols: u32,
    rows: u32,
};

pub const SizeInPixels = struct {
    width: u32,
    height: u32,
};

pub const PixelDimensions = struct {
    text_area_size: ?SizeInPixels = null,
    character_cell_size: ?SizeInPixels = null,
};

pub const PaneReference = struct {
    pane_id: u32,
    is_plugin: bool,
};

pub const ColorRegister = struct {
    index: u32,
    color: []const u8,
};

pub const RgbColor = struct {
    r: u32,
    g: u32,
    b: u32,
};

pub const Position = struct {
    /// May be negative to support scrollback offset
    line: i32,
    column: u64,
};

// ---------------------------------------------------------------------------
// Enums
// ---------------------------------------------------------------------------

pub const AnsiCode = enum {
    black,
    red,
    green,
    yellow,
    blue,
    magenta,
    cyan,
    white,
    bright_black,
    bright_red,
    bright_green,
    bright_yellow,
    bright_blue,
    bright_magenta,
    bright_cyan,
    bright_white,
};

pub const ExitReason = enum {
    normal,
    normal_detached,
    force_detached,
    cannot_attach,
    disconnect,
    web_clients_forbidden,
    err,
    custom_exit_status,
    kicked_by_host,
};

pub const SearchDirection = enum {
    down,
    up,
};

pub const SearchOption = enum {
    case_sensitivity,
    whole_word,
    regex,
};

pub const MouseEventType = enum {
    press,
    release,
    motion,
};

pub const SplitDirection = enum {
    horizontal,
    vertical,
};

pub const LayoutConstraint = enum {
    max_panes,
    min_panes,
    exact_panes,
    no_constraint,
};

pub const RunPluginLocation = enum {
    file,
    zeg,
    remote,
};

pub const OnForceClose = enum {
    quit,
    detach,
};

pub const Clipboard = enum {
    system,
    primary,
};

pub const StackDirection = enum {
    horizontal,
    vertical,
};

pub const HostTerminalThemeIndication = enum {
    dark,
    light,
};

// ---------------------------------------------------------------------------
// Layout / config types
// ---------------------------------------------------------------------------

pub const LayoutInfo = struct {
    file_path: ?[]const u8 = null,
    builtin_name: ?[]const u8 = null,
    url: ?[]const u8 = null,
    stringified: ?[]const u8 = null,
    layout_metadata: ?LayoutMetadata = null,
};

pub const LayoutMetadata = struct {
    tabs: []const TabMetadata,
    creation_time: []const u8,
    update_time: []const u8,
};

pub const TabMetadata = struct {
    pane_metadata: []const PaneMetadata,
    name: ?[]const u8 = null,
};

pub const PaneMetadata = struct {
    name: ?[]const u8 = null,
    is_plugin: bool,
    is_builtin_plugin: bool,
};

pub const TabLayoutInfo = struct {
    tab_index: u32,
    tab_name: ?[]const u8 = null,
    tiled_layout: TiledPaneLayout,
    floating_layouts: []const FloatingPaneLayout = &.{},
    swap_tiled_layouts: []const SwapTiledLayout = &.{},
    swap_floating_layouts: []const SwapFloatingLayout = &.{},
};

pub const TiledPaneLayout = struct {
    children_split_direction: SplitDirection,
    name: ?[]const u8 = null,
    children: []const TiledPaneLayout = &.{},
    split_size: ?SplitSize = null,
    run: ?Run = null,
    borderless: ?bool = null,
    focus: ?[]const u8 = null,
    exclude_from_sync: ?bool = null,
    children_are_stacked: bool = false,
    external_children_index: ?u32 = null,
    is_expanded_in_stack: bool = false,
    hide_floating_panes: bool = false,
    pane_initial_contents: ?[]const u8 = null,
    default_fg: ?[]const u8 = null,
    default_bg: ?[]const u8 = null,
};

pub const FloatingPaneLayout = struct {
    name: ?[]const u8 = null,
    height: ?PercentOrFixed = null,
    width: ?PercentOrFixed = null,
    x: ?PercentOrFixed = null,
    y: ?PercentOrFixed = null,
    pinned: ?bool = null,
    run: ?Run = null,
    focus: ?bool = null,
    already_running: bool = false,
    pane_initial_contents: ?[]const u8 = null,
    logical_position: ?u32 = null,
    borderless: ?bool = null,
    default_fg: ?[]const u8 = null,
    default_bg: ?[]const u8 = null,
};

pub const SwapTiledLayout = struct {
    constraint_map: []const LayoutConstraintTiledPair,
    name: ?[]const u8 = null,
};

pub const SwapFloatingLayout = struct {
    constraint_map: []const LayoutConstraintFloatingPair,
    name: ?[]const u8 = null,
};

pub const LayoutConstraintTiledPair = struct {
    constraint: LayoutConstraintWithValue,
    layout: TiledPaneLayout,
};

pub const LayoutConstraintFloatingPair = struct {
    constraint: LayoutConstraintWithValue,
    layouts: []const FloatingPaneLayout,
};

pub const SplitSize = union(enum) {
    percent: u32,
    fixed: u32,
};

pub const PercentOrFixed = union(enum) {
    percent: u32,
    fixed: u32,

    pub fn toFixed(self: PercentOrFixed, viewport_size: usize) usize {
        return switch (self) {
            .fixed => |f| f,
            .percent => |p| @as(usize, @intCast(p)) * viewport_size / 100,
        };
    }
};

pub const LayoutConstraintWithValue = struct {
    constraint_type: LayoutConstraint,
    value: ?u32 = null,
};

pub const PaneIdWithPlugin = struct {
    pane_id: u32,
    is_plugin: bool,
};

// ---------------------------------------------------------------------------
// NewPanePlacement
// ---------------------------------------------------------------------------

pub const NewPanePlacement = union(enum) {
    no_preference,
    tiled: Direction,
    floating: FloatingPaneCoordinates,
    in_place: NewPanePlacementInPlace,
    stacked: PaneId,
    no_preference_with_options: NoPreferencePlacement,
    tiled_with_options: TiledPlacement,
    stacked_with_options: StackedPlacement,
};

pub const NoPreferencePlacement = struct {
    borderless: ?bool = null,
};

pub const TiledPlacement = struct {
    direction: ?Direction = null,
    borderless: ?bool = null,
};

pub const StackedPlacement = struct {
    pane_id_to_stack_under: ?PaneId = null,
    borderless: ?bool = null,
};

pub const NewPanePlacementInPlace = struct {
    pane_id_to_replace: ?PaneId = null,
    close_replaced_pane: bool = false,
    borderless: ?bool = null,
};

// ---------------------------------------------------------------------------
// Plugin types
// ---------------------------------------------------------------------------

pub const RunPluginOrAlias = union(enum) {
    plugin: RunPlugin,
    alias: PluginAlias,
};

pub const RunPlugin = struct {
    allow_exec_host_cmd: bool = false,
    location: RunPluginLocationData,
    configuration: PluginUserConfiguration,
    initial_cwd: ?[]const u8 = null,
};

pub const PluginAlias = struct {
    name: []const u8,
    configuration: ?PluginUserConfiguration = null,
    initial_cwd: ?[]const u8 = null,
    run_plugin: ?RunPlugin = null,
};

pub const RunPluginLocationData = struct {
    location_type: RunPluginLocation,
    file_path: ?[]const u8 = null,
    zeg_tag: ?PluginTag = null,
    remote_url: ?[]const u8 = null,
};

pub const PluginTag = struct {
    tag: []const u8,
};

pub const PluginUserConfiguration = struct {
    configuration: []const StringMapEntry = &.{},
};

pub const StringMapEntry = struct {
    key: []const u8,
    value: []const u8,
};

pub const CommandOrPlugin = union(enum) {
    command: RunCommandAction,
    plugin: RunPluginOrAlias,
    file: CommandOrPluginFile,
};

pub const CommandOrPluginFile = struct {
    path: []const u8,
    line_number: ?i32 = null,
    cwd: ?[]const u8 = null,
};

pub const OriginatingPlugin = struct {
    plugin_id: u32,
    client_id: u32,
    context: []const StringMapEntry = &.{},
};

// ---------------------------------------------------------------------------
// MouseEvent
// ---------------------------------------------------------------------------

pub const MouseEvent = struct {
    event_type: MouseEventType,
    left: bool = false,
    right: bool = false,
    middle: bool = false,
    wheel_up: bool = false,
    wheel_down: bool = false,
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
    position: Position,
};

// ---------------------------------------------------------------------------
// Floating / OpenFile / Run types
// ---------------------------------------------------------------------------

pub const FloatingCoordinate = union(enum) {
    fixed: u32,
    percent: f32,
};

pub const FloatingPaneCoordinates = struct {
    x: ?FloatingCoordinate = null,
    y: ?FloatingCoordinate = null,
    width: ?FloatingCoordinate = null,
    height: ?FloatingCoordinate = null,
    pinned: ?bool = null,
    borderless: ?bool = null,
};

pub const OpenFilePayload = struct {
    file_to_open: []const u8,
    line_number: ?u32 = null,
    cwd: ?[]const u8 = null,
    originating_plugin: ?OriginatingPlugin = null,
};

pub const RunCommandAction = struct {
    command: []const u8,
    args: []const []const u8 = &.{},
    cwd: ?[]const u8 = null,
    direction: ?Direction = null,
    hold_on_close: bool = false,
    hold_on_start: bool = false,
    originating_plugin: ?OriginatingPlugin = null,
    use_terminal_title: bool = false,
};

pub const Run = union(enum) {
    command: RunCommandAction,
    plugin: RunPluginOrAlias,
    edit_file: RunEditFileAction,
    cwd: []const u8,
};

pub const RunEditFileAction = struct {
    file_path: []const u8,
    line_number: ?u32 = null,
    cwd: ?[]const u8 = null,
};

// ---------------------------------------------------------------------------
// ConnectToSession / SwitchSession
// ---------------------------------------------------------------------------

pub const ConnectToSession = struct {
    name: ?[]const u8 = null,
    tab_position: ?u32 = null,
    pane_id: ?PaneIdWithPlugin = null,
    layout: ?LayoutInfo = null,
    cwd: ?[]const u8 = null,
};

pub const SwitchSessionPayload = struct {
    name: []const u8,
    tab_position: ?u32 = null,
    pane_id: ?PaneIdWithPlugin = null,
    layout: ?LayoutInfo = null,
    cwd: ?[]const u8 = null,
};

// ---------------------------------------------------------------------------
// CliAssets
// ---------------------------------------------------------------------------

pub const CliAssets = struct {
    config_file_path: ?[]const u8 = null,
    config_dir: ?[]const u8 = null,
    should_ignore_config: bool = false,
    configuration_options: ?Options = null,
    layout: ?LayoutInfo = null,
    terminal_window_size: Size,
    data_dir: ?[]const u8 = null,
    is_debug: bool = false,
    max_panes: ?u32 = null,
    force_run_layout_commands: bool = false,
    cwd: ?[]const u8 = null,
};

// ---------------------------------------------------------------------------
// Options — comprehensive configuration
// ---------------------------------------------------------------------------

pub const Options = struct {
    simplified_ui: ?bool = null,
    theme: ?[]const u8 = null,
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
    scroll_buffer_size: ?u32 = null,
    copy_command: ?[]const u8 = null,
    copy_clipboard: ?Clipboard = null,
    copy_on_select: ?bool = null,
    scrollback_editor: ?[]const u8 = null,
    session_name: ?[]const u8 = null,
    attach_to_session: ?bool = null,
    auto_layout: ?bool = null,
    session_serialization: ?bool = null,
    serialize_pane_viewport: ?bool = null,
    scrollback_lines_to_serialize: ?u32 = null,
    styled_underlines: ?bool = null,
    serialization_interval: ?u64 = null,
    disable_session_metadata: ?bool = null,
    support_kitty_keyboard_protocol: ?bool = null,
    web_server: ?bool = null,
    web_sharing: ?WebSharing = null,
    stacked_resize: ?bool = null,
    show_startup_tips: ?bool = null,
    show_release_notes: ?bool = null,
    advanced_mouse_actions: ?bool = null,
    web_bind_ip: ?[]const u8 = null,
    web_bind_port: ?u32 = null,
    web_server_cert: ?[]const u8 = null,
    web_server_key: ?[]const u8 = null,
    enforce_https_for_localhost: ?bool = null,
    post_command_discovery_hook: ?[]const u8 = null,
    osc8_hyperlinks: ?bool = null,
    mouse_hover_effects: ?bool = null,
    client_async_worker_tasks: ?u64 = null,
    visual_bell: ?bool = null,
    focus_follows_mouse: ?bool = null,
    mouse_click_through: ?bool = null,
    theme_dark: ?[]const u8 = null,
    theme_light: ?[]const u8 = null,
};

// ===========================================================================
// Action sub-message types
// ===========================================================================

// --- Simple/unit action types (wrapped in structs for protobuf compat) ---

pub const QuitAction = struct {};
pub const FocusNextPaneAction = struct {};
pub const FocusPreviousPaneAction = struct {};
pub const SwitchFocusAction = struct {};
pub const MovePaneBackwardsAction = struct {};
pub const ClearScreenAction = struct {};
pub const DumpLayoutAction = struct {};
pub const SaveSessionAction = struct {};
pub const CloseFocusAction = struct {};
pub const UndoRenamePaneAction = struct {};
pub const NoOpAction = struct {};
pub const GoToNextTabAction = struct {};
pub const GoToPreviousTabAction = struct {};
pub const CloseTabAction = struct {};
pub const ToggleTabAction = struct {};
pub const UndoRenameTabAction = struct {};
pub const DetachAction = struct {};
pub const SetDarkThemeAction = struct {};
pub const SetLightThemeAction = struct {};
pub const ToggleThemeAction = struct {};
pub const CopyAction = struct {};
pub const ConfirmAction = struct {};
pub const DenyAction = struct {};
pub const ToggleMouseModeAction = struct {};
pub const PreviousSwapLayoutAction = struct {};
pub const NextSwapLayoutAction = struct {};
pub const QueryTabNamesAction = struct {};
pub const BreakPaneAction = struct {};
pub const BreakPaneRightAction = struct {};
pub const BreakPaneLeftAction = struct {};
pub const ListClientsAction = struct {};
pub const ToggleFocusFullscreenAction = struct {};
pub const TogglePaneFramesAction = struct {};
pub const ToggleActiveSyncTabAction = struct {};
pub const TogglePaneEmbedOrFloatingAction = struct {};
pub const ToggleFloatingPanesAction = struct {};
pub const TogglePanePinnedAction = struct {};
pub const TogglePaneInGroupAction = struct {};
pub const ToggleGroupMarkingAction = struct {};
pub const ScrollUpAction = struct {};
pub const ScrollDownAction = struct {};
pub const ScrollToBottomAction = struct {};
pub const ScrollToTopAction = struct {};
pub const PageScrollUpAction = struct {};
pub const PageScrollDownAction = struct {};
pub const HalfPageScrollUpAction = struct {};
pub const HalfPageScrollDownAction = struct {};

// --- Actions with data ---

pub const WriteAction = struct {
    key_with_modifier: ?KeyWithModifier = null,
    bytes: []const u8 = &.{},
    is_kitty_keyboard_protocol: bool = false,
};

pub const WriteCharsAction = struct {
    chars: []const u8,
};

pub const WriteToPaneIdAction = struct {
    pane_id: PaneId,
    bytes: []const u8 = &.{},
};

pub const WriteCharsToPaneIdAction = struct {
    pane_id: PaneId,
    chars: []const u8,
};

pub const PasteAction = struct {
    chars: []const u8,
    pane_id: ?PaneId = null,
};

pub const SwitchToModeAction = struct {
    input_mode: InputMode,
};

pub const SwitchModeForAllClientsAction = struct {
    input_mode: InputMode,
};

pub const ResizeAction = struct {
    resize: Resize,
    direction: ?Direction = null,
};

pub const MoveFocusAction = struct {
    direction: Direction,
};

pub const MoveFocusOrTabAction = struct {
    direction: Direction,
};

pub const MovePaneAction = struct {
    direction: ?Direction = null,
};

pub const DumpScreenAction = struct {
    file_path: ?[]const u8 = null,
    include_scrollback: bool = false,
    pane_id: ?PaneId = null,
    dump_to_stdout: bool = false,
    ansi: bool = false,
};

pub const ScrollUpAtAction = struct {
    position: Position,
};

pub const ScrollDownAtAction = struct {
    position: Position,
};

pub const NewPaneAction = struct {
    direction: ?Direction = null,
    pane_name: ?[]const u8 = null,
    start_suppressed: bool = false,
    near_current_pane: bool = false,
};

pub const NewBlockingPaneAction = struct {
    placement: NewPanePlacement,
    pane_name: ?[]const u8 = null,
    command: ?RunCommandAction = null,
    unblock_condition: ?UnblockCondition = null,
    near_current_pane: bool = false,
    tab_id: ?usize = null,
};

pub const EditFileAction = struct {
    payload: OpenFilePayload,
    direction: ?Direction = null,
    floating: bool = false,
    in_place: bool = false,
    start_suppressed: bool = false,
    coordinates: ?FloatingPaneCoordinates = null,
    near_current_pane: bool = false,
    close_replaced_pane: bool = false,
    tab_id: ?usize = null,
    /// Stack the editor on the pane with this stable layout role
    /// (`role="editor"`). Implies stacked mode.
    target_role: ?[]const u8 = null,
    /// Terminal pane that issued the request (from `ZEG_PANE_ID`). Used to
    /// stack next to the explorer when the target role is missing.
    source_pane: ?u32 = null,
};

pub const NewFloatingPaneAction = struct {
    command: ?RunCommandAction = null,
    pane_name: ?[]const u8 = null,
    coordinates: ?FloatingPaneCoordinates = null,
    near_current_pane: bool = false,
    tab_id: ?usize = null,
};

pub const NewTiledPaneAction = struct {
    direction: ?Direction = null,
    command: ?RunCommandAction = null,
    pane_name: ?[]const u8 = null,
    near_current_pane: bool = false,
    borderless: ?bool = null,
    tab_id: ?usize = null,
};

pub const NewInPlacePaneAction = struct {
    command: ?RunCommandAction = null,
    pane_name: ?[]const u8 = null,
    near_current_pane: bool = false,
    pane_id_to_replace: ?PaneId = null,
    close_replaced_pane: bool = false,
    tab_id: ?usize = null,
};

pub const NewStackedPaneAction = struct {
    command: ?RunCommandAction = null,
    pane_name: ?[]const u8 = null,
    near_current_pane: bool = false,
    tab_id: ?usize = null,
};

pub const ShowFloatingPanesAction = struct {
    tab_id: ?usize = null,
};

pub const HideFloatingPanesAction = struct {
    tab_id: ?usize = null,
};

pub const AreFloatingPanesVisibleAction = struct {
    tab_id: ?usize = null,
};

pub const PaneNameInputAction = struct {
    input: []const u8 = &.{},
};

pub const NewTabAction = struct {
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

pub const GoToTabAction = struct {
    index: u32,
};

pub const GoToTabNameAction = struct {
    name: []const u8,
    create: bool = false,
};

pub const TabNameInputAction = struct {
    input: []const u8 = &.{},
};

pub const MoveTabAction = struct {
    direction: Direction,
};

pub const RunAction = struct {
    command: RunCommandAction,
    near_current_pane: bool = false,
};

pub const SetPaneColorAction = struct {
    pane_id: PaneId,
    fg: ?[]const u8 = null,
    bg: ?[]const u8 = null,
};

pub const SwitchSessionAction = struct {
    name: []const u8,
    tab_position: ?usize = null,
    pane_id: ?PaneIdWithPlugin = null,
    layout: ?LayoutInfo = null,
    cwd: ?[]const u8 = null,
};

pub const LaunchOrFocusPluginAction = struct {
    plugin: RunPluginOrAlias,
    should_float: bool = false,
    move_to_focused_tab: bool = false,
    should_open_in_place: bool = false,
    close_replaced_pane: bool = false,
    skip_cache: bool = false,
    tab_id: ?usize = null,
};

pub const LaunchPluginAction = struct {
    plugin: RunPluginOrAlias,
    should_float: bool = false,
    should_open_in_place: bool = false,
    close_replaced_pane: bool = false,
    skip_cache: bool = false,
    cwd: ?[]const u8 = null,
    tab_id: ?usize = null,
};

pub const MouseEventAction = struct {
    event: MouseEvent,
};

pub const SkipConfirmAction = struct {
    action: *const Action,
};

pub const SearchInputAction = struct {
    input: []const u8 = &.{},
};

pub const SearchAction = struct {
    direction: SearchDirection,
};

pub const SearchToggleOptionAction = struct {
    option: SearchOption,
};

pub const OverrideLayoutAction = struct {
    tabs: []const TabLayoutInfo,
    retain_existing_terminal_panes: bool = false,
    retain_existing_plugin_panes: bool = false,
    apply_only_to_active_tab: bool = false,
};

pub const NewTiledPluginPaneAction = struct {
    plugin: RunPluginOrAlias,
    pane_name: ?[]const u8 = null,
    skip_cache: bool = false,
    cwd: ?[]const u8 = null,
    tab_id: ?usize = null,
};

pub const NewFloatingPluginPaneAction = struct {
    plugin: RunPluginOrAlias,
    pane_name: ?[]const u8 = null,
    skip_cache: bool = false,
    cwd: ?[]const u8 = null,
    coordinates: ?FloatingPaneCoordinates = null,
    tab_id: ?usize = null,
};

pub const NewInPlacePluginPaneAction = struct {
    plugin: RunPluginOrAlias,
    pane_name: ?[]const u8 = null,
    skip_cache: bool = false,
    close_replaced_pane: bool = false,
    tab_id: ?usize = null,
};

pub const StartOrReloadPluginAction = struct {
    plugin: RunPluginOrAlias,
};

pub const CloseTerminalPaneAction = struct {
    pane_id: u32,
};

pub const ClosePluginPaneAction = struct {
    pane_id: u32,
};

pub const FocusTerminalPaneWithIdAction = struct {
    pane_id: u32,
    should_float_if_hidden: bool = false,
    should_be_in_place_if_hidden: bool = false,
};

pub const FocusPluginPaneWithIdAction = struct {
    pane_id: u32,
    should_float_if_hidden: bool = false,
    should_be_in_place_if_hidden: bool = false,
};

pub const RenameTerminalPaneAction = struct {
    pane_id: u32,
    name: []const u8 = &.{},
};

pub const RenamePluginPaneAction = struct {
    pane_id: u32,
    name: []const u8 = &.{},
};

pub const RenameTabAction = struct {
    tab_index: u32,
    name: []const u8 = &.{},
};

pub const GoToTabByIdAction = struct {
    id: u64,
};

pub const CloseTabByIdAction = struct {
    id: u64,
};

pub const RenameTabByIdAction = struct {
    id: u64,
    name: []const u8,
};

pub const RenameSessionAction = struct {
    name: []const u8,
};

pub const CliPipeAction = struct {
    pipe_id: []const u8,
    name: ?[]const u8 = null,
    payload: ?[]const u8 = null,
    args: []const StringMapEntry = &.{},
    plugin: ?[]const u8 = null,
    configuration: []const StringMapEntry = &.{},
    launch_new: bool = false,
    skip_cache: bool = false,
    floating: ?bool = null,
    in_place: ?bool = null,
    cwd: ?[]const u8 = null,
    pane_title: ?[]const u8 = null,
};

pub const KeybindPipeAction = struct {
    name: ?[]const u8 = null,
    payload: ?[]const u8 = null,
    args: []const StringMapEntry = &.{},
    plugin: ?[]const u8 = null,
    plugin_id: ?u32 = null,
    configuration: []const StringMapEntry = &.{},
    launch_new: bool = false,
    skip_cache: bool = false,
    floating: ?bool = null,
    in_place: ?bool = null,
    cwd: ?[]const u8 = null,
    pane_title: ?[]const u8 = null,
};

pub const ListPanesAction = struct {
    show_tab: bool = false,
    show_command: bool = false,
    show_state: bool = false,
    show_geometry: bool = false,
    show_all: bool = false,
    output_json: bool = false,
};

pub const ListTabsAction = struct {
    show_state: bool = false,
    show_dimensions: bool = false,
    show_panes: bool = false,
    show_layout: bool = false,
    show_all: bool = false,
    output_json: bool = false,
};

pub const CurrentTabInfoAction = struct {
    output_json: bool = false,
};

pub const StackPanesAction = struct {
    pane_ids: []const PaneId = &.{},
};

pub const ChangeFloatingPaneCoordinatesAction = struct {
    pane_id: PaneId,
    coordinates: FloatingPaneCoordinates,
};

pub const TogglePaneBorderlessAction = struct {
    pane_id: PaneId,
};

pub const SetPaneBorderlessAction = struct {
    pane_id: PaneId,
    borderless: bool,
};

// --- Pane-targeting action types ---

pub const ScrollUpByPaneIdAction = struct { pane_id: PaneId };
pub const ScrollDownByPaneIdAction = struct { pane_id: PaneId };
pub const ScrollToTopByPaneIdAction = struct { pane_id: PaneId };
pub const ScrollToBottomByPaneIdAction = struct { pane_id: PaneId };
pub const PageScrollUpByPaneIdAction = struct { pane_id: PaneId };
pub const PageScrollDownByPaneIdAction = struct { pane_id: PaneId };
pub const HalfPageScrollUpByPaneIdAction = struct { pane_id: PaneId };
pub const HalfPageScrollDownByPaneIdAction = struct { pane_id: PaneId };

pub const ResizeByPaneIdAction = struct {
    pane_id: PaneId,
    resize: Resize,
    direction: ?Direction = null,
};

pub const MovePaneByPaneIdAction = struct {
    pane_id: PaneId,
    direction: ?Direction = null,
};

pub const MovePaneBackwardsByPaneIdAction = struct { pane_id: PaneId };
pub const ClearScreenByPaneIdAction = struct { pane_id: PaneId };

pub const ToggleFullscreenByPaneIdAction = struct { pane_id: PaneId };
pub const TogglePaneEmbedOrFloatingByPaneIdAction = struct { pane_id: PaneId };
pub const CloseFocusByPaneIdAction = struct { pane_id: PaneId };

pub const RenamePaneByPaneIdAction = struct {
    pane_id: PaneId,
    name: []const u8 = &.{},
};

pub const UndoRenamePaneByPaneIdAction = struct { pane_id: PaneId };
pub const TogglePanePinnedByPaneIdAction = struct { pane_id: PaneId };
pub const FocusPaneByPaneIdAction = struct { pane_id: PaneId };

// --- Tab-targeting action types ---

pub const UndoRenameTabByTabIdAction = struct { id: u64 };
pub const ToggleActiveSyncTabByTabIdAction = struct { id: u64 };
pub const ToggleFloatingPanesByTabIdAction = struct { id: u64 };
pub const PreviousSwapLayoutByTabIdAction = struct { id: u64 };
pub const NextSwapLayoutByTabIdAction = struct { id: u64 };

pub const MoveTabByTabIdAction = struct {
    id: u64,
    direction: Direction,
};

// ===========================================================================
// Action — 139 variants
// ===========================================================================

/// An action that can be performed by the user or triggered programmatically.
pub const Action = union(enum) {
    quit,
    write: WriteAction,
    write_chars: WriteCharsAction,
    write_to_pane_id: WriteToPaneIdAction,
    write_chars_to_pane_id: WriteCharsToPaneIdAction,
    paste: PasteAction,
    switch_to_mode: SwitchToModeAction,
    switch_mode_for_all_clients: SwitchModeForAllClientsAction,
    resize: ResizeAction,
    focus_next_pane,
    focus_previous_pane,
    switch_focus,
    move_focus: MoveFocusAction,
    move_focus_or_tab: MoveFocusOrTabAction,
    move_pane: MovePaneAction,
    move_pane_backwards,
    clear_screen,
    dump_screen: DumpScreenAction,
    dump_layout,
    save_session,
    scroll_up,
    scroll_up_at: ScrollUpAtAction,
    scroll_down,
    scroll_down_at: ScrollDownAtAction,
    scroll_to_bottom,
    scroll_to_top,
    page_scroll_up,
    page_scroll_down,
    half_page_scroll_up,
    half_page_scroll_down,
    toggle_focus_fullscreen,
    toggle_pane_frames,
    toggle_active_sync_tab,
    /// Show/focus/hide the built-in file-tree explorer pane (Ctrl+e).
    toggle_explorer,
    new_pane: NewPaneAction,
    new_blocking_pane: NewBlockingPaneAction,
    edit_file: EditFileAction,
    new_floating_pane: NewFloatingPaneAction,
    new_tiled_pane: NewTiledPaneAction,
    new_in_place_pane: NewInPlacePaneAction,
    new_stacked_pane: NewStackedPaneAction,
    toggle_pane_embed_or_floating,
    toggle_floating_panes,
    toggle_floating_panes_visibility,
    toggle_floating_tile,
    show_floating_panes: ShowFloatingPanesAction,
    hide_floating_panes: HideFloatingPanesAction,
    are_floating_panes_visible: AreFloatingPanesVisibleAction,
    close_focus,
    pane_name_input: PaneNameInputAction,
    undo_rename_pane,
    new_tab: NewTabAction,
    no_op,
    go_to_next_tab,
    go_to_previous_tab,
    close_tab,
    go_to_tab: GoToTabAction,
    go_to_tab_name: GoToTabNameAction,
    toggle_tab,
    tab_name_input: TabNameInputAction,
    undo_rename_tab,
    move_tab: MoveTabAction,
    run: RunAction,
    set_pane_color: SetPaneColorAction,
    detach,
    set_dark_theme,
    set_light_theme,
    toggle_theme,
    switch_session: SwitchSessionAction,
    launch_or_focus_plugin: LaunchOrFocusPluginAction,
    launch_plugin: LaunchPluginAction,
    mouse_event: MouseEventAction,
    copy,
    confirm,
    deny,
    skip_confirm: SkipConfirmAction,
    search_input: SearchInputAction,
    search: SearchAction,
    search_toggle_option: SearchToggleOptionAction,
    toggle_mouse_mode,
    previous_swap_layout,
    next_swap_layout,
    override_layout: OverrideLayoutAction,
    query_tab_names,
    new_tiled_plugin_pane: NewTiledPluginPaneAction,
    new_floating_plugin_pane: NewFloatingPluginPaneAction,
    new_in_place_plugin_pane: NewInPlacePluginPaneAction,
    start_or_reload_plugin: StartOrReloadPluginAction,
    close_terminal_pane: CloseTerminalPaneAction,
    close_plugin_pane: ClosePluginPaneAction,
    focus_terminal_pane_with_id: FocusTerminalPaneWithIdAction,
    focus_plugin_pane_with_id: FocusPluginPaneWithIdAction,
    rename_terminal_pane: RenameTerminalPaneAction,
    rename_plugin_pane: RenamePluginPaneAction,
    rename_tab: RenameTabAction,
    go_to_tab_by_id: GoToTabByIdAction,
    close_tab_by_id: CloseTabByIdAction,
    rename_tab_by_id: RenameTabByIdAction,
    break_pane,
    break_pane_right,
    break_pane_left,
    rename_session: RenameSessionAction,
    cli_pipe: CliPipeAction,
    keybind_pipe: KeybindPipeAction,
    list_clients,
    list_panes: ListPanesAction,
    list_tabs: ListTabsAction,
    current_tab_info: CurrentTabInfoAction,
    toggle_pane_pinned,
    stack_panes: StackPanesAction,
    change_floating_pane_coordinates: ChangeFloatingPaneCoordinatesAction,
    toggle_pane_borderless: TogglePaneBorderlessAction,
    set_pane_borderless: SetPaneBorderlessAction,
    toggle_pane_in_group,
    toggle_group_marking,
    scroll_up_by_pane_id: ScrollUpByPaneIdAction,
    scroll_down_by_pane_id: ScrollDownByPaneIdAction,
    scroll_to_top_by_pane_id: ScrollToTopByPaneIdAction,
    scroll_to_bottom_by_pane_id: ScrollToBottomByPaneIdAction,
    page_scroll_up_by_pane_id: PageScrollUpByPaneIdAction,
    page_scroll_down_by_pane_id: PageScrollDownByPaneIdAction,
    half_page_scroll_up_by_pane_id: HalfPageScrollUpByPaneIdAction,
    half_page_scroll_down_by_pane_id: HalfPageScrollDownByPaneIdAction,
    resize_by_pane_id: ResizeByPaneIdAction,
    move_pane_by_pane_id: MovePaneByPaneIdAction,
    move_pane_backwards_by_pane_id: MovePaneBackwardsByPaneIdAction,
    clear_screen_by_pane_id: ClearScreenByPaneIdAction,
    toggle_fullscreen_by_pane_id: ToggleFullscreenByPaneIdAction,
    toggle_pane_embed_or_floating_by_pane_id: TogglePaneEmbedOrFloatingByPaneIdAction,
    close_focus_by_pane_id: CloseFocusByPaneIdAction,
    rename_pane_by_pane_id: RenamePaneByPaneIdAction,
    undo_rename_pane_by_pane_id: UndoRenamePaneByPaneIdAction,
    toggle_pane_pinned_by_pane_id: TogglePanePinnedByPaneIdAction,
    focus_pane_by_pane_id: FocusPaneByPaneIdAction,
    undo_rename_tab_by_tab_id: UndoRenameTabByTabIdAction,
    toggle_active_sync_tab_by_tab_id: ToggleActiveSyncTabByTabIdAction,
    toggle_floating_panes_by_tab_id: ToggleFloatingPanesByTabIdAction,
    previous_swap_layout_by_tab_id: PreviousSwapLayoutByTabIdAction,
    next_swap_layout_by_tab_id: NextSwapLayoutByTabIdAction,
    move_tab_by_tab_id: MoveTabByTabIdAction,

    pub fn is_movement(self: Action) bool {
        return switch (self) {
            .scroll_up, .scroll_down, .scroll_to_top, .scroll_to_bottom,
            .page_scroll_up, .page_scroll_down, .half_page_scroll_up,
            .half_page_scroll_down => true,
            else => false,
        };
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "zeg utils ipc common_types Size 构造" {
    const s = Size{ .cols = 80, .rows = 24 };
    try std.testing.expectEqual(@as(u32, 80), s.cols);
    try std.testing.expectEqual(@as(u32, 24), s.rows);
}

test "zeg utils ipc common_types Direction 复用 data 模块" {
    try std.testing.expectEqual(data.Direction.left, Direction.left);
}

test "zeg utils ipc common_types Action 单元变体" {
    const a = Action.quit;
    try std.testing.expect(!Action.is_movement(a));
    const b = Action.scroll_up;
    try std.testing.expect(Action.is_movement(b));
}

test "zeg utils ipc common_types Action WriteAction 构造" {
    const a = Action{ .write = .{
        .bytes = &.{ 0x48, 0x65, 0x6C, 0x6C, 0x6F },
        .is_kitty_keyboard_protocol = false,
    } };
    _ = a;
}

test "zeg utils ipc common_types Options 默认值" {
    const opts = Options{};
    try std.testing.expect(opts.theme == null);
    try std.testing.expect(opts.default_shell == null);
}

test "zeg utils ipc common_types ExitReason 枚举完整" {
    try std.testing.expectEqual(@as(usize, 9), @typeInfo(ExitReason).@"enum".field_names.len);
}

test "zeg utils ipc common_types CliAssets 构造" {
    const assets = CliAssets{
        .terminal_window_size = Size{ .cols = 80, .rows = 24 },
    };
    try std.testing.expectEqual(@as(u32, 80), assets.terminal_window_size.cols);
}
