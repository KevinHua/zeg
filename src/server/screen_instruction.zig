/// Screen thread instruction and payload types.
const utils = @import("utils");

pub const ClientId = u16;
pub const TabIndex = usize;
pub const PaneId = utils.data.PaneId;
pub const Position = utils.position.Position;

/// Payload for plugin pane creation instructions.
pub const PluginPanePayload = struct {
    client_id: ClientId,
    file_path: []const u8,
    configuration: []const u8,
    should_float: bool,
    pane_name: ?[]const u8 = null,
};

/// ScreenInstruction — messages sent to the screen thread.
pub const ScreenInstruction = union(enum) {
    pty_bytes: PtyBytesPayload,
    render,
    render_to_clients,
    new_pane: NewPaneScreenPayload,
    resize: ResizeScreenPayload,
    resize_pane: ResizePanePayload,
    switch_focus: SwitchFocusPayload,
    move_focus_left: MoveFocusPayload,
    move_focus_down: MoveFocusPayload,
    move_focus_up: MoveFocusPayload,
    move_focus_right: MoveFocusPayload,
    move_focus_left_or_previous_tab: MoveFocusPayload,
    move_focus_right_or_next_tab: MoveFocusPayload,
    move_pane: MovePaneScreenPayload,
    move_pane_up: MovePaneScreenPayload,
    move_pane_down: MovePaneScreenPayload,
    move_pane_right: MovePaneScreenPayload,
    move_pane_left: MovePaneScreenPayload,
    move_pane_backwards: MovePaneScreenPayload,
    exit,
    clear_screen: ClearScreenPayload,
    dump_screen: DumpScreenPayload,
    dump_layout: DumpLayoutPayload,
    scroll_up: ScrollPayload,
    scroll_down: ScrollPayload,
    scroll_up_at: ScrollAtPayload,
    scroll_down_at: ScrollAtPayload,
    scroll_to_top: ScrollPayload,
    scroll_to_bottom: ScrollPayload,
    page_scroll_up: ScrollPayload,
    page_scroll_down: ScrollPayload,
    half_page_scroll_up: ScrollPayload,
    half_page_scroll_down: ScrollPayload,
    copy_mode_move_cursor: struct { client_id: ClientId, direction: utils.data.Direction },
    copy_mode_toggle_select: TogglePayload,
    copy_mode_yank: TogglePayload,
    /// Paste the in-memory clipboard (`clipboard_buffer`) into the focused
    /// pane (Ctrl+v).
    paste_clipboard: TogglePayload,
    toggle_focus_fullscreen: TogglePayload,
    toggle_pane_frames: TogglePayload,
    toggle_active_sync_tab: TogglePayload,
    /// Show/focus the built-in file-tree explorer pane, or close it when it
    /// already has focus (Ctrl+e).
    toggle_explorer: TogglePayload,
    close_focus: CloseFocusPayload,
    go_to_next_tab: GoToTabPayload,
    go_to_previous_tab: GoToTabPayload,
    go_to_tab: GoToTabIndexPayload,
    go_to_tab_by_id: GoToTabByIdPayload,
    go_to_tab_name: GoToTabByNamePayload,
    toggle_tab: GoToTabPayload,
    close_tab: CloseTabPayload,
    new_tab: NewTabScreenPayload,
    move_tab: MoveTabScreenPayload,
    detach,
    quit,
    switch_to_mode: SwitchModePayload,
    write: WritePayload,
    write_chars: WriteCharsPayload,
    paste: PastePayload,
    search: SearchPayload,
    search_input: SearchInputPayload,
    search_toggle_option: SearchToggleOptionPayload,
    toggle_mouse_mode,
    /// Expand the left ` CTRL + ` mode menu for a few seconds (`Ctrl +`, same
    /// as clicking the prefix). The right-side hints yield.
    expand_status_main,
    /// Expand the right-side ` ALT + ` status-bar hints for a few seconds
    /// (`Alt +`, same as clicking the token). The left menu yields.
    expand_status_hints,
    /// Cycle the first line through NORMAL -> CTRL (left menu expanded) ->
    /// ALT (right hints expanded) -> NORMAL (`Ctrl ]`).
    cycle_status_expansion,
    /// Collapse either transient status-bar expansion: raised by any menu
    /// click or key press while one is open.
    collapse_status_expansion,
    /// Runtime-only config override (`zeg options`); strings are owned by the screen thread.
    set_config_option: struct { key: []const u8, value: []const u8 },
    write_character: WriteCharacterPayload,
    focus_next_pane: FocusPayload,
    focus_previous_pane: FocusPayload,
    focus_next_in_stack: FocusPayload,
    focus_previous_in_stack: FocusPayload,
    add_red_pane_frame_color_override: struct { pane_ids: []const u32, text: []const u8 },
    add_highlight_pane_frame_color_override: struct { pane_ids: []const u32, text: []const u8 },

    // Tab/pane rename support
    tab_name_input: TabNameInputPayload,
    undo_rename_tab: TogglePayload,
    pane_name_input: PaneNameInputPayload,
    /// Mark the current rename-style inline prompt as the PANE menu's `e`
    /// export-file-name prompt (Enter writes the pane content to that file).
    start_pane_export: struct { client_id: ClientId },
    undo_rename_pane: TogglePayload,
    /// Set the chrome title from the server (after `set_session_title`).
    /// The slice is owned by the screen thread.
    session_title: struct { title: []const u8 },
    /// Show a transient status-bar hint requested by a client (remote-attach
    /// download results). `text` is owned by the screen thread.
    show_status_hint: struct { text: []const u8, duration_ms: u32 = 5000 },
    /// One typed chunk for the SESSION menu's title prompt (owned by screen).
    session_title_input: struct { client_id: ClientId, input: []const u8 },
    rename_terminal_pane: struct { client_id: ClientId, pane_id: u32, name: []const u8 },

    // Stacked pane support
    new_stacked_pane: NewPaneScreenPayload,

    // Floating pane support
    new_floating_pane: struct {
        client_id: ClientId,
        command: ?[]const u8 = null,
        cwd: ?[]const u8 = null,
        /// Pane title; owned by the screen thread.
        pane_name: ?[]const u8 = null,
        /// Close the pane when its command exits.
        close_on_exit: bool = false,
        /// Explicit floating geometry (`zeg run --floating --x/--y/--width/--height`).
        coordinates: ?utils.ipc.common.FloatingPaneCoordinates = null,
        /// CLI client blocked on this pane's exit (`--block-until-*`).
        blocked_client_id: ?u16 = null,
        unblock_condition: ?utils.data.UnblockCondition = null,
        /// Absolute file path for `zeg edit --floating` panes; owned by the
        /// screen thread.
        open_path: ?[]const u8 = null,
    },
    toggle_floating_panes: TogglePayload,
    show_floating_panes: struct { client_id: ClientId, tab_id: ?usize = null },
    hide_floating_panes: struct { client_id: ClientId, tab_id: ?usize = null },
    toggle_floating_visibility: struct { client_id: ClientId, tab_id: ?usize = null },
    toggle_floating_tile: struct { client_id: ClientId, tab_id: ?usize = null },
    toggle_pane_embed_or_floating: TogglePayload,

    // Background job support
    clear_pane_frame_color_override: struct { pane_ids: []const u32 },
    serialize_layout_for_resurrection,
    set_tab_bell_flash: struct { tab_id: usize, flashing: bool },

    // Input mode / dialog actions
    copy: TogglePayload,
    /// SESSION menu `h`: show the built-in help in a transient floating pane.
    show_help: TogglePayload,
    /// NORMAL Esc: hide the focused floating pane, otherwise forward Esc.
    escape: TogglePayload,
    /// An unbound key was pressed in a secondary menu: flash its title.
    flash_menu_title,
    confirm: TogglePayload,
    deny: TogglePayload,
    rename_backspace: TogglePayload,

    // Layout swap actions
    previous_swap_layout: TogglePayload,
    next_swap_layout: TogglePayload,

    // Pane-level operations
    close_terminal_pane: struct { client_id: ClientId, pane_id: u32 },
    /// Pane process exited — from PTY reader thread.
    pane_exit: struct {
        pane_id: u32,
        exit_status: ?i32 = null,
    },

    // Borderless pane support
    toggle_pane_borderless: struct { client_id: ClientId, pane_id: u32 },
    set_pane_borderless: struct { client_id: ClientId, pane_id: u32, borderless: bool },

    // Focus a specific pane by ID
    focus_pane_with_id: struct { client_id: ClientId, pane_id: u32 },

    // Plugin render output — bytes produced by a PluginInstance.render()
    plugin_render_output: PluginRenderPayload,

    // Deliver `zeg pipe --plugin <url> --payload <data>` data to matching plugins
    cli_pipe_to_plugin: struct {
        plugin: []const u8,
        payload: []const u8,
        cli_client_id: u16,
    },

    // Apply a KDL layout to the active tab
    apply_kdl_layout: []const u8,

    // IPC queries — responses are sent back via ServerInstruction.query_response
    query_tab_names: struct { client_id: ClientId },
    list_panes: struct {
        client_id: ClientId,
        show_tab: bool = false,
        show_command: bool = false,
        show_state: bool = false,
        show_geometry: bool = false,
        show_all: bool = false,
        output_json: bool = false,
    },
    list_tabs: struct {
        client_id: ClientId,
        show_state: bool = false,
        show_dimensions: bool = false,
        show_panes: bool = false,
        show_layout: bool = false,
        show_all: bool = false,
        output_json: bool = false,
    },
    list_clients: struct { client_id: ClientId },
    current_tab_info: struct { client_id: ClientId, output_json: bool = false },
    are_floating_panes_visible: struct { client_id: ClientId, tab_id: ?usize = null },

    // Mouse event forwarding
    mouse_event: MouseEventPayload,

    // Theme switching
    set_theme: SetThemePayload,

    // Apply a built-in UI theme by index (from the Ctrl+y picker).
    set_ui_theme: struct { client_id: ClientId, index: usize },

    // Web/mobile sticky modifier state. Display only: the browser applies the
    // modifiers to its next key event and sends `false` again afterwards.
    set_web_sticky_modifiers: struct { client_id: ClientId, ctrl: bool, alt: bool, shift: bool = false },

    // Pane color override
    set_pane_color: SetPaneColorPayload,

    // Open file in an editor pane (zeg edit CLI command)
    edit_file: EditFileScreenPayload,

    // Session operations
    save_session: TogglePayload,
    dump_layout_to_plugin: struct { plugin_id: u32, tab_index: ?usize },
    get_focused_pane_info: struct { client_id: ClientId, plugin_id: u32 },
    get_pane_info: struct { pane_id: PaneId },
    get_tab_info: struct { tab_id: usize },
    get_pane_scrollback: struct { pane_id: PaneId, client_id: ClientId, full_scrollback: bool },

    // Scroll-related operations
    clear_scroll: TogglePayload,
    set_selectable: struct { pane_id: PaneId, selectable: bool },
    show_plugin_cursor: struct { plugin_id: u32, client_id: ClientId },
    /// The link plugin registers itself so clicks can be routed to it. The
    /// host still detects/highlights links natively.
    register_link_plugin: struct { plugin_id: u32 },

    // Pane lifecycle operations
    close_pane: struct { pane_id: PaneId, client_id: ?ClientId, exit_status: ?i32 },
    hold_pane: struct { pane_id: PaneId, exit_status: ?i32, run_command: bool },
    update_pane_name: struct { name: []const u8, client_id: ClientId },

    // Apply a layout to a tab (full structured layout, not KDL string)
    apply_layout: struct { client_id: ClientId },

    // Tab operations — rename, move, close by id
    update_tab_name: struct { name: []const u8, client_id: ClientId },
    move_tab_left: TogglePayload,
    move_tab_right: TogglePayload,
    close_tab_with_id: struct { tab_id: usize },
    rename_tab_with_id: struct { tab_id: usize, name: []const u8 },
    break_panes_to_tab_with_id: struct { pane_ids: []const u32, tab_id: usize, client_id: ClientId },

    // Terminal-level settings
    terminal_resize: struct { cols: usize, rows: usize },
    terminal_pixel_dimensions: struct { cols: usize, rows: usize },
    terminal_background_color: []const u8,
    terminal_foreground_color: []const u8,
    terminal_color_registers: []const u8,

    // Host query forwarding (app-in-pane protocol)
    forward_host_query: struct { pane_id: PaneId },
    forwarded_reply_from_host: struct { token: u32, reply_bytes: []const u8 },
    resume_pane_after_forward: struct { pane_id: PaneId, reply_bytes: []const u8 },

    // Host terminal theme detection / override
    host_terminal_theme_changed: struct { mode: []const u8 },
    set_dark_theme: TogglePayload,
    set_light_theme: TogglePayload,
    toggle_theme: TogglePayload,

    // Input mode changes
    change_mode: struct { mode: usize, previous_mode: ?usize, client_id: ClientId },
    change_mode_for_all_clients: struct { mode: usize, previous_mode: ?usize },

    // Client lifecycle
    add_client: struct { client_id: ClientId, is_web_client: bool, tab_position: ?usize },
    remove_client: struct { client_id: ClientId },

    // Search operations
    update_search: struct { input: []const u8, client_id: ClientId },
    search_down: TogglePayload,
    search_up: TogglePayload,
    search_toggle_whole_word: TogglePayload,

    // Layout override
    store_layout_from_plugin: struct { layout_data: []u8 },
    override_layout: struct { client_id: ClientId },
    override_layout_complete: struct { client_id: ClientId },

    // Plugin pane creation
    new_tiled_plugin_pane: PluginPanePayload,
    new_floating_plugin_pane: PluginPanePayload,
    new_in_place_plugin_pane: PluginPanePayload,
    start_or_reload_plugin_pane: PluginPanePayload,
    add_plugin: struct { client_id: ClientId, plugin_id: u32 },
    update_plugin_loading_stage: struct { plugin_id: u32 },
    start_plugin_loading_indication: struct { plugin_id: u32 },
    progress_plugin_loading_offset: struct { plugin_id: u32 },
    request_state_update_for_plugins,
    launch_or_focus_plugin: PluginPanePayload,
    launch_plugin: PluginPanePayload,

    // Pane suppression
    suppress_pane: struct { pane_id: PaneId, client_id: ClientId },
    unsuppress_pane: struct { pane_id: PaneId, should_float: bool },
    unsuppress_or_expand_pane: struct { pane_id: PaneId, should_float: bool },

    // Pane/tab renaming by specific identifiers
    rename_pane: struct { pane_id: PaneId, name: []const u8 },
    rename_active_pane: struct { name: []const u8, client_id: ClientId },
    rename_tab: struct { tab_id: usize, name: []const u8 },

    // Plugin permissions
    request_plugin_permissions: struct { plugin_id: u32 },

    // Break pane operations (split to new tab or side)
    break_pane: struct { client_id: ClientId },
    break_pane_right: TogglePayload,
    break_pane_left: TogglePayload,

    // Session management
    update_session_infos: TogglePayload,
    replace_pane: struct { pane_id: PaneId, client_id: ClientId },
    rename_session: struct { name: []const u8, client_id: ClientId },
    list_clients_metadata: struct { client_id: ClientId },

    // Reconfigure styling/keybindings
    reconfigure: struct { client_id: ClientId },

    // Command/terminal pane operations
    rerun_command_pane: struct { pane_id: u32 },
    resize_pane_with_id: struct { pane_id: PaneId },
    write_to_pane_id: struct { pane_id: PaneId, bytes: []const u8 },
    write_key_to_pane_id: struct { pane_id: PaneId, bytes: []const u8 },
    copy_text_to_clipboard: struct { text: []const u8, plugin_id: u32 },

    // Plugin-initiated terminal pane creation (openFile / openTerminal)
    new_terminal_pane_from_plugin: struct { command: ?[]const u8, cwd: ?[]const u8 },

    // Directory change operation — write OSC 7 to the active pane
    change_host_directory: struct { cwd: []const u8 },

    // Direct pane-by-pane scroll/resize/move operations
    move_pane_with_pane_id: struct { pane_id: PaneId },
    move_pane_with_pane_id_in_direction: struct { pane_id: PaneId },
    clear_screen_for_pane_id: struct { pane_id: PaneId },
    scroll_up_in_pane_id: struct { pane_id: PaneId },
    scroll_down_in_pane_id: struct { pane_id: PaneId },
    scroll_to_top_in_pane_id: struct { pane_id: PaneId },
    scroll_to_bottom_in_pane_id: struct { pane_id: PaneId },
    page_scroll_up_in_pane_id: struct { pane_id: PaneId },
    page_scroll_down_in_pane_id: struct { pane_id: PaneId },
    toggle_pane_id_fullscreen: struct { pane_id: PaneId },
    toggle_pane_embed_or_eject_for_pane_id: struct { pane_id: PaneId },

    // Tab operations by index
    close_tab_with_index: struct { tab_index: usize },
    break_panes_to_new_tab: struct { pane_ids: []const u32, client_id: ClientId },
    break_panes_to_tab_with_index: struct { pane_ids: []const u32, tab_index: usize, client_id: ClientId },

    // Plugin interactions
    list_clients_to_plugin: struct { plugin_id: u32, client_id: ClientId },
    toggle_pane_pinned: TogglePayload,
    set_floating_pane_pinned: struct { pane_id: PaneId, pinned: bool },
    stack_panes: struct { pane_ids: []const u32, client_id: ClientId },
    change_floating_panes_coordinates: struct { client_id: ClientId },

    // Multi-pane group operations
    group_and_ungroup_panes: struct { client_id: ClientId },
    highlight_and_unhighlight_panes: struct { client_id: ClientId },
    float_multiple_panes: struct { pane_ids: []const u32, client_id: ClientId },
    embed_multiple_panes: struct { pane_ids: []const u32, client_id: ClientId },
    toggle_pane_in_group: TogglePayload,
    toggle_group_marking: TogglePayload,

    // Session/mouse/keyboard operations
    session_sharing_status_change: struct { sharing: bool },
    set_mouse_selection_support: struct { pane_id: PaneId, supported: bool },
    intercept_key_presses: struct { plugin_id: u32, client_id: ClientId },
    clear_key_presses_intercepts: struct { client_id: ClientId },
    replace_pane_with_existing_pane: struct { old_pane_id: PaneId, new_pane_id: PaneId, suppress: bool },

    // Watcher client operations (follow-mode)
    /// `cols`/`rows` are only used to bring up a session that has not spawned
    /// its PTY yet (read-only web viewer on a headless session). Merely
    /// attaching does not add the watcher to `clients`; a later
    /// `terminal_resize` (read-only viewers may still resize) does, so it then
    /// participates in `recomputeScreenSize` like any other client.
    add_watcher_client: struct { client_id: ClientId, cols: usize = 0, rows: usize = 0 },
    remove_watcher_client: struct { client_id: ClientId },
    set_followed_client: struct { client_id: ClientId },
    watcher_terminal_resize: struct { client_id: ClientId },
    clear_mouse_help_text: struct { client_id: ClientId },

    // Session switching (multi-session support)
    switch_session: struct { session_id: usize, name: []const u8 = "" },

    // Available layouts update
    update_available_layouts: TogglePayload,

    // Plugin regex highlight operations
    set_plugin_regex_highlights: struct { pane_id: PaneId, plugin_id: u32 },
    clear_plugin_highlights: struct { pane_id: PaneId, plugin_id: u32 },
    clear_all_plugin_highlights: struct { plugin_id: u32 },

    // Pane render subscriptions
    subscribe_to_pane_renders: struct {
        client_id: ClientId,
        pane_ids: []const PaneId = &.{},
        scrollback: ?u32 = null,
        ansi: bool = false,
    },
    notify_pane_closed_to_subscribers: struct { pane_id: PaneId },

    // Desktop notifications
    desktop_notification_response: struct { bytes: []const u8, client_id: ClientId },
    plugin_subscribed_to_ansi_pane_contents: struct { subscribed: bool },
    update_background_plugin_subscriptions: struct { plugin_id: u32, client_id: ClientId },
    post_message_to_plugin: struct { plugin_url: []const u8, message: []const u8 },
    broadcast_mode_update: struct { mode: []const u8 },

    // Pane-id-targeted scroll/resize variants (CLI-driven)
    scroll_up_with_pane_id: struct { pane_id: PaneId },
    scroll_down_with_pane_id: struct { pane_id: PaneId },
    scroll_to_top_with_pane_id: struct { pane_id: PaneId },
    scroll_to_bottom_with_pane_id: struct { pane_id: PaneId },
    page_scroll_up_with_pane_id: struct { pane_id: PaneId },
    page_scroll_down_with_pane_id: struct { pane_id: PaneId },
    half_page_scroll_up_with_pane_id: struct { pane_id: PaneId },
    half_page_scroll_down_with_pane_id: struct { pane_id: PaneId },
    resize_with_pane_id: struct {
        pane_id: PaneId,
        resize: utils.data.Resize = .increase,
        direction: ?utils.data.Direction = null,
    },
    move_pane_with_pane_id_cli: struct {
        pane_id: PaneId,
        direction: ?utils.data.Direction = null,
    },
    move_pane_backwards_with_pane_id: struct { pane_id: PaneId },
    clear_screen_with_pane_id: struct { pane_id: PaneId },
    toggle_fullscreen_with_pane_id: struct { pane_id: PaneId },
    toggle_pane_embed_or_floating_with_pane_id: struct { pane_id: PaneId },
    close_focus_with_pane_id: struct { pane_id: PaneId },
    rename_pane_with_pane_id: struct { pane_id: PaneId, name: []const u8 },
    undo_rename_pane_with_pane_id: struct { pane_id: PaneId },
    toggle_pane_pinned_with_pane_id: struct { pane_id: PaneId },
    focus_pane_with_pane_id: struct { pane_id: PaneId },

    // Tab-id-targeted operations (CLI-driven)
    undo_rename_tab_with_tab_id: struct { tab_id: usize },
    toggle_active_sync_tab_with_tab_id: struct { tab_id: usize },
    toggle_floating_panes_with_tab_id: struct { tab_id: usize },
    previous_swap_layout_with_tab_id: struct { tab_id: usize },
    next_swap_layout_with_tab_id: struct { tab_id: usize },
    move_tab_with_tab_id: struct {
        tab_id: usize,
        direction: utils.data.Direction = .right,
    },
};

pub const PluginRenderPayload = struct {
    plugin_id: u32,
    output: []const u8,
};

pub const PtyBytesPayload = struct { tab_id: u32, pane_id: u32, bytes: []const u8 };
pub const NewPaneScreenPayload = struct {
    pane_id: PaneId,
    tab_id: usize,
    direction: ?utils.data.Direction = null,
    /// Command to run in the new pane (e.g. from `zeg run`). Null = default shell.
    command: ?[]const u8 = null,
    /// Pane title (`zeg run --name`). Owned by the screen thread when set.
    pane_name: ?[]const u8 = null,
    /// Working directory for the new pane's process.
    cwd: ?[]const u8 = null,
    /// Close the pane when its command exits (`--close-on-exit`).
    close_on_exit: bool = false,
    /// If set, a CLI client is blocked on this pane's exit (`zeg run --block-*`).
    blocked_client_id: ?u16 = null,
    /// Unblock condition for the blocked client (null = unblock on any exit).
    unblock_condition: ?utils.data.UnblockCondition = null,
    /// For `new_stacked_pane`: stable layout role to stack on (e.g. editor).
    /// Owned by the screen thread when set.
    target_role: ?[]const u8 = null,
    /// Terminal pane that issued an edit request (from `ZEG_PANE_ID`). Used
    /// to stack beside the explorer when the target role is unavailable.
    source_pane_id: ?u32 = null,
    /// Absolute file path for `zeg edit` panes. The screen thread focuses an
    /// existing pane that already edits this file, or records it on the new
    /// pane. Owned by the screen thread when set.
    open_path: ?[]const u8 = null,
    /// Stable role to register for the new pane (e.g. `explorer`). Also
    /// exported as `ZEG_PANE_ROLE` to the pane's process; owned by the screen
    /// thread when set.
    pane_role: ?[]const u8 = null,
};
pub const EditFileScreenPayload = struct {
    file_path: []const u8,
    line_number: ?usize = null,
    cwd: ?[]const u8 = null,
    direction: ?utils.data.Direction = null,
    floating: bool = false,
    in_place: bool = false,
    close_replaced_pane: bool = false,
};
pub const ResizeScreenPayload = struct { client_id: ClientId, cols: usize, rows: usize };
pub const ResizePanePayload = struct { client_id: ClientId, resize: utils.data.Resize, direction: ?utils.data.Direction };
pub const SwitchFocusPayload = struct { client_id: ClientId };
pub const MoveFocusPayload = struct { client_id: ClientId };
pub const MovePaneScreenPayload = struct { client_id: ClientId };
pub const ClearScreenPayload = struct { client_id: ClientId };
pub const DumpScreenPayload = struct {
    path: ?[]const u8 = null,
    client_id: ClientId = 0,
    ansi: bool = false,
    /// Dump a specific pane (cross-tab). Null = active pane of active tab.
    pane_id: ?u32 = null,
    /// Include scrollback (lines above the viewport) in the dump.
    include_scrollback: bool = false,
};
pub const DumpLayoutPayload = struct { path: ?[]const u8 = null, client_id: ClientId = 0 };
pub const ScrollPayload = struct { client_id: ClientId };
pub const ScrollAtPayload = struct { position: Position, client_id: ClientId };
pub const TogglePayload = struct { client_id: ClientId };
pub const CloseFocusPayload = struct { client_id: ClientId };
pub const GoToTabPayload = struct { client_id: ClientId };
pub const GoToTabIndexPayload = struct { client_id: ClientId, tab_index: usize };
pub const CloseTabPayload = struct { client_id: ClientId };
pub const GoToTabByIdPayload = struct { client_id: ClientId, tab_id: usize };
pub const GoToTabByNamePayload = struct { client_id: ClientId, name: []const u8, create: bool };
pub const NewTabScreenPayload = struct {
    client_id: ClientId,
    tab_name: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    /// KDL layout to apply to the new tab (null = single default pane).
    layout_kdl: ?[]const u8 = null,
    /// Command to run in the new tab's first pane (`new-tab -- <CMD>`).
    command: ?[]const u8 = null,
    /// Close that pane when its command exits.
    close_on_exit: bool = false,
    /// CLI client to unblock when the first pane exits (`--block-until-*`).
    blocked_client_id: ?u16 = null,
    unblock_condition: ?utils.data.UnblockCondition = null,
};
pub const MoveTabScreenPayload = struct { client_id: ClientId, direction: utils.data.Direction };
pub const SwitchModePayload = struct { client_id: ClientId, mode: utils.data.InputMode };
pub const WritePayload = struct { client_id: ClientId, bytes: []const u8, key: ?utils.data.KeyWithModifier = null, free_after_use: bool = false };
pub const WriteCharsPayload = struct { client_id: ClientId, chars: []const u8, free_after_use: bool = false };
pub const PastePayload = struct {
    client_id: ClientId,
    chars: []const u8,
    /// Paste into a specific pane (cross-tab). Null = active pane.
    pane_id: ?u32 = null,
    /// The route thread handed us ownership of `chars`.
    free_after_use: bool = false,
};
pub const SearchPayload = struct { client_id: ClientId, direction: utils.data.Direction };
pub const SearchInputPayload = struct { client_id: ClientId, input: []const u8 };
pub const SearchToggleOptionPayload = struct { client_id: ClientId, option: SearchToggleOption };
pub const SearchToggleOption = enum(u8) { case_sensitivity, whole_word, regex };
pub const WriteCharacterPayload = struct { client_id: ClientId, bytes: []const u8, key: ?utils.data.KeyWithModifier = null };
pub const TabNameInputPayload = struct { client_id: ClientId, input: []const u8 };
pub const PaneNameInputPayload = struct { client_id: ClientId, input: []const u8 };
pub const FocusPayload = struct { client_id: ClientId };

pub const MouseEventPayload = struct {
    client_id: ClientId,
    event_kind: []const u8,
    x: usize,
    y: usize,
    left: bool = false,
    right: bool = false,
    middle: bool = false,
    wheel_up: bool = false,
    wheel_down: bool = false,
};

/// Which edge(s) of a pane frame border are being dragged for mouse resize.
pub const PaneEdge = enum {
    top,
    bottom,
    left,
    right,
    top_left,
    top_right,
    bottom_left,
    bottom_right,
};

/// State tracked during a mouse-driven pane resize drag.
pub const PaneResizeState = struct {
    pane_id: u32,
    edge: PaneEdge,
    start_x: usize,
    start_y: usize,
};

/// State tracked during a floating pane resize or move drag.
pub const FloatingPaneDrag = struct {
    pane_id: u32,
    mode: enum { resize, move },
    edge: PaneEdge, // meaningful for resize; unused for move
    start_x: usize,
    start_y: usize,
};

pub const SetThemePayload = struct {
    client_id: ClientId,
    theme: enum { dark, light, toggle },
};

pub const SetPaneColorPayload = struct {
    client_id: ClientId,
    pane_id: u32,
    fg: ?[]const u8,
    bg: ?[]const u8,
};
