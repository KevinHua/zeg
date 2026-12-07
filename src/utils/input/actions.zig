/// Action types — actions that can be bound to keys.

const std = @import("std");
const command = @import("command.zig");
const common = @import("../ipc/common_types.zig");
const data = @import("../data.zig");
const position = @import("../position.zig");

pub const Direction = data.Direction;
pub const PaneId = data.PaneId;
pub const Resize = data.Resize;
pub const InputMode = data.InputMode;
pub const KeyWithModifier = data.KeyWithModifier;
pub const UnblockCondition = data.UnblockCondition;
pub const LayoutInfo = data.LayoutInfo;
pub const NewPanePlacement = common.NewPanePlacement;
pub const FloatingPaneCoordinates = common.FloatingPaneCoordinates;
pub const RunPluginOrAlias = common.RunPluginOrAlias;
pub const TiledPaneLayout = common.TiledPaneLayout;
pub const FloatingPaneLayout = common.FloatingPaneLayout;
pub const SwapTiledLayout = common.SwapTiledLayout;
pub const SwapFloatingLayout = common.SwapFloatingLayout;
pub const TabLayoutInfo = common.TabLayoutInfo;
pub const RunCommandAction = command.RunCommandAction;
pub const OpenFilePayload = command.OpenFilePayload;
pub const MouseEvent = @import("mouse.zig").MouseEvent;
pub const CommandOrPlugin = common.CommandOrPlugin;

pub const Position = position.Position;

// ---------------------------------------------------------------------------
// ResizeDirection
// ---------------------------------------------------------------------------

pub const ResizeDirection = enum {
    left,
    right,
    up,
    down,
    increase,
    decrease,
};

// ---------------------------------------------------------------------------
// SearchDirection
// ---------------------------------------------------------------------------

pub const SearchDirection = enum {
    down,
    up,
};

// ---------------------------------------------------------------------------
// SearchOption
// ---------------------------------------------------------------------------

pub const SearchOption = enum {
    case_sensitivity,
    whole_word,
    regex,
};

// ---------------------------------------------------------------------------
// Action —  100+ variants
// ---------------------------------------------------------------------------

pub const Action = union(enum) {
    quit,

    write: struct {
        key_with_modifier: ?KeyWithModifier,
        bytes: []const u8,
        is_kitty_keyboard_protocol: bool,
        free_after_use: bool = false,
    },

    write_chars: struct {
        chars: []const u8,
    },

    write_to_pane_id: struct {
        bytes: []const u8,
        pane_id: PaneId,
    },

    write_chars_to_pane_id: struct {
        chars: []const u8,
        pane_id: PaneId,
    },

    paste: struct {
        chars: []const u8,
        pane_id: ?PaneId,
    },

    switch_to_mode: struct {
        input_mode: InputMode,
    },

    switch_mode_for_all_clients: struct {
        input_mode: InputMode,
    },

    resize: struct {
        resize: Resize,
        direction: ?Direction,
    },

    focus_next_pane,
    focus_previous_pane,
    focus_next_in_stack,
    focus_previous_in_stack,
    switch_focus,

    move_focus: struct {
        direction: Direction,
    },

    move_focus_or_tab: struct {
        direction: Direction,
    },

    move_pane: struct {
        direction: ?Direction,
    },

    move_pane_backwards,
    clear_screen,

    dump_screen: struct {
        file_path: ?[]const u8,
        include_scrollback: bool,
        pane_id: ?PaneId,
        ansi: bool,
    },

    dump_layout,
    save_session,
    scroll_up,
    scroll_up_at: struct { position: Position },
    scroll_down,
    scroll_down_at: struct { position: Position },
    scroll_to_bottom,
    scroll_to_top,
    page_scroll_up,
    page_scroll_down,
    half_page_scroll_up,
    half_page_scroll_down,

    // Copy mode cursor movement
    copy_mode_move_left,
    copy_mode_move_right,
    copy_mode_move_up,
    copy_mode_move_down,
    copy_mode_toggle_select,
    copy_mode_yank,

    toggle_focus_fullscreen,
    toggle_pane_frames,
    toggle_active_sync_tab,

    /// Ctrl+e: toggle the built-in file-tree explorer pane. A tab without an
    /// explorer pane gets a new one on the right; otherwise the existing pane
    /// is focused, and closing it hides the explorer when it already has focus.
    toggle_explorer,

    new_pane: struct {
        direction: ?Direction,
        pane_name: ?[]const u8,
        start_suppressed: bool,
    },

    new_blocking_pane: struct {
        placement: NewPanePlacement,
        pane_name: ?[]const u8,
        command: ?RunCommandAction,
        unblock_condition: ?UnblockCondition,
        near_current_pane: bool,
        tab_id: ?usize,
    },

    edit_file: struct {
        payload: OpenFilePayload,
        direction: ?Direction,
        floating: bool,
        in_place: bool,
        close_replaced_pane: bool,
        start_suppressed: bool,
        coordinates: ?FloatingPaneCoordinates,
        near_current_pane: bool,
        tab_id: ?usize,
        target_role: ?[]const u8 = null,
        /// Terminal pane that requested the edit (placement fallback).
        source_pane: ?u32 = null,
    },

    new_floating_pane: struct {
        command: ?RunCommandAction,
        pane_name: ?[]const u8,
        coordinates: ?FloatingPaneCoordinates,
        near_current_pane: bool,
        tab_id: ?usize,
    },

    new_tiled_pane: struct {
        direction: ?Direction,
        command: ?RunCommandAction,
        pane_name: ?[]const u8,
        near_current_pane: bool,
        borderless: ?bool,
        tab_id: ?usize,
    },

    new_in_place_pane: struct {
        command: ?RunCommandAction,
        pane_name: ?[]const u8,
        near_current_pane: bool,
        pane_id_to_replace: ?PaneId,
        close_replaced_pane: bool,
        tab_id: ?usize,
    },

    new_stacked_pane: struct {
        command: ?RunCommandAction,
        pane_name: ?[]const u8,
        near_current_pane: bool,
        tab_id: ?usize,
    },

    toggle_pane_embed_or_floating,
    toggle_floating_panes,
    /// Ctrl+F: show all floating panes or hide them all (no cycling).
    toggle_floating_panes_visibility,
    /// Alt+A: tile/restore the visible floating panes in the focused tiled pane.
    toggle_floating_tile,

    show_floating_panes: struct { tab_id: ?usize },
    hide_floating_panes: struct { tab_id: ?usize },
    are_floating_panes_visible: struct { tab_id: ?usize },
    close_focus,

    pane_name_input: struct { input: []const u8 },
    /// Start the PANE menu's inline "export pane content to a file" prompt
    /// (bound to `e`). Always paired with a `switch_to_mode(.rename_pane)` so
    /// the typed text reuses the rename input buffer; the screen clears that
    /// buffer and marks the prompt as an export prompt.
    start_pane_export,
    undo_rename_pane,
    rename_backspace,

    new_tab: struct {
        tiled_layout: ?TiledPaneLayout,
        floating_layouts: []const FloatingPaneLayout,
        swap_tiled_layouts: ?[]const SwapTiledLayout,
        swap_floating_layouts: ?[]const SwapFloatingLayout,
        tab_name: ?[]const u8,
        should_change_focus_to_new_tab: bool,
        cwd: ?[]const u8,
        initial_panes: ?[]const CommandOrPlugin,
        first_pane_unblock_condition: ?UnblockCondition,
    },

    no_op,
    go_to_next_tab,
    go_to_previous_tab,
    close_tab,

    go_to_tab: struct { index: u32 },

    go_to_tab_name: struct {
        name: []const u8,
        create: bool,
    },

    toggle_tab,
    tab_name_input: struct { input: []const u8 },
    /// Raw bytes typed while the SESSION menu's title prompt is active.
    session_title_input: struct { input: []const u8 },
    undo_rename_tab,

    move_tab: struct { direction: Direction },

    run: struct {
        command: RunCommandAction,
        near_current_pane: bool,
    },

    set_pane_color: struct {
        pane_id: PaneId,
        fg: ?[]const u8,
        bg: ?[]const u8,
    },

    detach,
    set_dark_theme,
    set_light_theme,
    toggle_theme,

    /// Apply one of the built-in UI themes by 0-based index, using the same
    /// list and numbering as the Ctrl+y picker (Ctrl+1..9). Also remembered
    /// as the sticky theme for the next server start.
    set_ui_theme: struct { index: usize },

    switch_session: struct {
        name: []const u8,
        tab_position: ?usize,
        pane_id: ?struct { u32, bool },
        layout: ?LayoutInfo,
        cwd: ?[]const u8,
    },

    launch_or_focus_plugin: struct {
        plugin: RunPluginOrAlias,
        should_float: bool,
        move_to_focused_tab: bool,
        should_open_in_place: bool,
        close_replaced_pane: bool,
        skip_cache: bool,
        tab_id: ?usize,
    },

    launch_plugin: struct {
        plugin: RunPluginOrAlias,
        should_float: bool,
        should_open_in_place: bool,
        close_replaced_pane: bool,
        skip_cache: bool,
        cwd: ?[]const u8,
        tab_id: ?usize,
    },

    mouse_event: struct { event: MouseEvent },

    copy,
    /// Paste zeg's in-memory clipboard into the focused pane (Ctrl+v). The
    /// buffer is filled by every copy (selection, copy-mode yank, OSC 52 from
    /// pane applications), so copied text can be re-inserted without asking
    /// the host terminal to paste.
    paste_clipboard,
    confirm,
    deny,

    skip_confirm: struct { action: *const Action },

    search_input: struct { input: []const u8 },

    search: struct { direction: SearchDirection },

    search_toggle_option: struct { option: SearchOption },

    toggle_mouse_mode,
    /// Expand the left ` CTRL + ` mode menu for a few seconds: it gets the
    /// whole line (all names as far as they fit) and the right-side ` ALT + `
    /// hints yield (`Ctrl +`, or a click on the ` CTRL + ` prefix).
    expand_status_main,
    /// Expand the right-side ` ALT + ` status-bar hints for a few seconds:
    /// the hints get their columns and the left menu yields (`Alt +`, or a
    /// click on the collapsed ` ALT + ` token).
    expand_status_hints,
    /// Cycle the first status-bar line through NORMAL -> CTRL (left menu
    /// expanded) -> ALT (right hints expanded) -> NORMAL (`Ctrl ]`).
    cycle_status_menu,
    /// Show the built-in help in a transient floating pane.
    help,
    /// NORMAL Esc: hide the focused floating pane, otherwise pass Esc through.
    escape,
    previous_swap_layout,
    next_swap_layout,

    override_layout: struct {
        tabs: []const TabLayoutInfo,
        retain_existing_terminal_panes: bool,
        retain_existing_plugin_panes: bool,
        apply_only_to_active_tab: bool,
    },

    query_tab_names,

    new_tiled_plugin_pane: struct {
        plugin: RunPluginOrAlias,
        pane_name: ?[]const u8,
        skip_cache: bool,
        cwd: ?[]const u8,
        tab_id: ?usize,
    },

    new_floating_plugin_pane: struct {
        plugin: RunPluginOrAlias,
        pane_name: ?[]const u8,
        skip_cache: bool,
        cwd: ?[]const u8,
        coordinates: ?FloatingPaneCoordinates,
        tab_id: ?usize,
    },

    new_in_place_plugin_pane: struct {
        plugin: RunPluginOrAlias,
        pane_name: ?[]const u8,
        skip_cache: bool,
        close_replaced_pane: bool,
        tab_id: ?usize,
    },

    start_or_reload_plugin: struct { plugin: RunPluginOrAlias },

    close_terminal_pane: struct { pane_id: u32 },
    close_plugin_pane: struct { pane_id: u32 },

    focus_terminal_pane_with_id: struct {
        pane_id: u32,
        should_float_if_hidden: bool,
        should_be_in_place_if_hidden: bool,
    },

    focus_plugin_pane_with_id: struct {
        pane_id: u32,
        should_float_if_hidden: bool,
        should_be_in_place_if_hidden: bool,
    },

    rename_terminal_pane: struct {
        pane_id: u32,
        name: []const u8,
    },

    rename_plugin_pane: struct {
        pane_id: u32,
        name: []const u8,
    },

    rename_tab: struct {
        tab_index: u32,
        name: []const u8,
    },

    go_to_tab_by_id: struct { id: u64 },
    close_tab_by_id: struct { id: u64 },

    rename_tab_by_id: struct {
        id: u64,
        name: []const u8,
    },

    break_pane,
    break_pane_right,
    break_pane_left,

    rename_session: struct { name: []const u8 },

    cli_pipe: struct {
        pipe_id: []const u8,
        name: ?[]const u8,
        payload: ?[]const u8,
        args: ?std.StringHashMap([]const u8),
        plugin: ?[]const u8,
        configuration: ?std.StringHashMap([]const u8),
        launch_new: bool,
        skip_cache: bool,
        floating: ?bool,
        in_place: ?bool,
        cwd: ?[]const u8,
        pane_title: ?[]const u8,
    },

    keybind_pipe: struct {
        name: ?[]const u8,
        payload: ?[]const u8,
        args: ?std.StringHashMap([]const u8),
        plugin: ?[]const u8,
        plugin_id: ?u32,
        configuration: ?std.StringHashMap([]const u8),
        launch_new: bool,
        skip_cache: bool,
        floating: ?bool,
        in_place: ?bool,
        cwd: ?[]const u8,
        pane_title: ?[]const u8,
    },

    list_clients,

    list_panes: struct {
        show_tab: bool,
        show_command: bool,
        show_state: bool,
        show_geometry: bool,
        show_all: bool,
        output_json: bool,
    },

    list_tabs: struct {
        show_state: bool,
        show_dimensions: bool,
        show_panes: bool,
        show_layout: bool,
        show_all: bool,
        output_json: bool,
    },

    current_tab_info: struct { output_json: bool },

    toggle_pane_pinned,

    stack_panes: struct { pane_ids: []const PaneId },

    change_floating_pane_coordinates: struct {
        pane_id: PaneId,
        coordinates: FloatingPaneCoordinates,
    },

    toggle_pane_borderless: struct { pane_id: PaneId },

    set_pane_borderless: struct {
        pane_id: PaneId,
        borderless: bool,
    },

    toggle_pane_in_group,
    toggle_group_marking,

    // Pane-targeting CLI-only variants
    scroll_up_by_pane_id: struct { pane_id: PaneId },
    scroll_down_by_pane_id: struct { pane_id: PaneId },
    scroll_to_top_by_pane_id: struct { pane_id: PaneId },
    scroll_to_bottom_by_pane_id: struct { pane_id: PaneId },
    page_scroll_up_by_pane_id: struct { pane_id: PaneId },
    page_scroll_down_by_pane_id: struct { pane_id: PaneId },
    half_page_scroll_up_by_pane_id: struct { pane_id: PaneId },
    half_page_scroll_down_by_pane_id: struct { pane_id: PaneId },

    resize_by_pane_id: struct {
        pane_id: PaneId,
        resize: Resize,
        direction: ?Direction,
    },

    move_pane_by_pane_id: struct {
        pane_id: PaneId,
        direction: ?Direction,
    },

    move_pane_backwards_by_pane_id: struct { pane_id: PaneId },
    clear_screen_by_pane_id: struct { pane_id: PaneId },

    toggle_focus_fullscreen_by_pane_id: struct { pane_id: PaneId },
    toggle_pane_embed_or_floating_by_pane_id: struct { pane_id: PaneId },
    close_focus_by_pane_id: struct { pane_id: PaneId },

    rename_pane_by_pane_id: struct {
        pane_id: ?PaneId,
        name: []const u8,
    },

    undo_rename_pane_by_pane_id: struct { pane_id: PaneId },
    toggle_pane_pinned_by_pane_id: struct { pane_id: PaneId },
    focus_pane_by_pane_id: struct { pane_id: PaneId },

    // Tab-targeting CLI-only variants
    undo_rename_tab_by_tab_id: struct { id: u64 },
    toggle_active_sync_tab_by_tab_id: struct { id: u64 },
    toggle_floating_panes_by_tab_id: struct { id: u64 },
    previous_swap_layout_by_tab_id: struct { id: u64 },
    next_swap_layout_by_tab_id: struct { id: u64 },
    move_tab_by_tab_id: struct { id: u64, direction: Direction },

    /// Check equality ignoring mutable attributes.
    pub fn shallowEq(self: Action, other: Action) bool {
        return std.meta.eql(self, other);
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "zeg utils input actions Action NoOp" {
    const a: Action = .no_op;
    try std.testing.expect(a == .no_op);
}

test "zeg utils input actions Action SwitchToMode" {
    const a: Action = .{ .switch_to_mode = .{ .input_mode = .normal } };
    try std.testing.expect(a == .switch_to_mode);
}

test "zeg utils input actions Action ResizeDirection enum" {
    const dir: ResizeDirection = .left;
    try std.testing.expect(dir == .left);
}

test "zeg utils input actions Action SearchDirection enum" {
    const dir: SearchDirection = .down;
    try std.testing.expect(dir == .down);
}

test "zeg utils input actions Action SearchOption enum" {
    const opt: SearchOption = .case_sensitivity;
    try std.testing.expect(opt == .case_sensitivity);
}
