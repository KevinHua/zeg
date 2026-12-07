/// CLI argument types — CliArgs, Command, CliAction, Sessions, etc.

const std = @import("std");
const data = @import("data.zig");
const input = @import("input/mod.zig");
const setup = @import("setup.zig");

pub const Direction = data.Direction;
pub const InputMode = data.InputMode;
pub const Resize = data.Resize;
pub const UnblockCondition = data.UnblockCondition;
pub const Options = input.Options;

// ---------------------------------------------------------------------------
// SubscribeFormat
// ---------------------------------------------------------------------------

pub const SubscribeFormat = enum {
    raw,
    json,
};

// ---------------------------------------------------------------------------
// SubscribeCli
// ---------------------------------------------------------------------------

pub const SubscribeCli = struct {
    pane_id: [][]const u8 = &.{},
    scrollback: ?usize = null,
    format: SubscribeFormat = .raw,
    ansi: bool = false,
};

// ---------------------------------------------------------------------------
// WebCli
// ---------------------------------------------------------------------------

pub const WebCli = struct {
    start: bool = false,
    stop: bool = false,
    status: bool = false,
    timeout: ?u64 = null,
    daemonize: bool = false,
    server_startup_timeout: ?u64 = null,
    create_token: bool = false,
    token_name: ?[]const u8 = null,
    create_read_only_token: bool = false,
    revoke_token: ?[]const u8 = null,
    revoke_all_tokens: bool = false,
    list_tokens: bool = false,
    ip: ?[]const u8 = null,
    port: ?u16 = null,
    cert: ?[]const u8 = null,
    key: ?[]const u8 = null,

    pub fn getStart(self: WebCli) bool {
        return self.start or
            !(self.stop or self.status or self.create_token or
                self.create_read_only_token or self.revoke_token != null or
                self.revoke_all_tokens or self.list_tokens);
    }
};

// ---------------------------------------------------------------------------
// SessionCommand, Sessions
// ---------------------------------------------------------------------------

pub const SessionCommand = union(enum) {
    options: Options,
};

pub const Sessions = union(enum) {
    list_sessions: ListSessionsPayload,
    list_aliases,
    attach: AttachPayload,
    watch: WatchPayload,
    kill_session: KillSessionPayload,
    delete_session: DeleteSessionPayload,
    kill_all_sessions: KillAllPayload,
    delete_all_sessions: DeleteAllPayload,
    run: RunPayload,
};

pub const ListSessionsPayload = struct {
    no_formatting: bool = false,
    short: bool = false,
    reverse: bool = false,
};

pub const AttachPayload = struct {
    session_name: ?[]const u8 = null,
    create: bool = false,
    create_background: bool = false,
    index: ?usize = null,
    options: ?SessionCommand = null,
    force_run_commands: bool = false,
    token: ?[]const u8 = null,
    remember: bool = false,
    forget: bool = false,
    ca_cert: ?[]const u8 = null,
    insecure: bool = false,
};

pub const WatchPayload = struct {
    session_name: ?[]const u8 = null,
};

pub const KillSessionPayload = struct {
    target_session: ?[]const u8 = null,
};

pub const DeleteSessionPayload = struct {
    target_session: ?[]const u8 = null,
    force: bool = false,
};

pub const KillAllPayload = struct {
    yes: bool = false,
};

pub const DeleteAllPayload = struct {
    yes: bool = false,
    force: bool = false,
};

pub const RunPayload = struct {
    command: [][]const u8 = &.{},
    direction: ?Direction = null,
    cwd: ?[]const u8 = null,
    floating: bool = false,
    in_place: bool = false,
    close_replaced_pane: bool = false,
    name: ?[]const u8 = null,
    close_on_exit: bool = false,
    start_suspended: bool = false,
    x: ?[]const u8 = null,
    y: ?[]const u8 = null,
    width: ?[]const u8 = null,
    height: ?[]const u8 = null,
    pinned: ?bool = null,
    stacked: bool = false,
    block_until_closes: bool = false,
};

// ---------------------------------------------------------------------------
// CliAction
// ---------------------------------------------------------------------------

pub const CliAction = union(enum) {
    write: WritePayload,
    write_chars: WriteCharsPayload,
    paste: PastePayload,
    send_keys: SendKeysPayload,
    resize: ResizePayload,
    focus_next_pane,
    focus_previous_pane,
    focus_pane_id: FocusPanePayload,
    move_focus: MoveFocusPayload,
    move_focus_or_tab: MoveFocusPayload,
    move_pane: MovePanePayload,
    move_pane_backwards: MovePaneByIdPayload,
    focus_pane: FocusPanePayload,
    new_pane: NewPaneCliPayload,
    edit: EditCliPayload,
    edit_in_place: EditCliPayload,
    switch_focus,
    close_pane: ClosePanePayload,
    toggle_pane_fullscreen: ToggleFullscreenPayload,
    toggle_pane_frames,
    toggle_pane_embed_or_floating: ToggleEmbedPayload,
    toggle_floating_panes,
    scroll_up: ScrollPanePayload,
    scroll_down: ScrollPanePayload,
    scroll_to_top: ScrollPanePayload,
    scroll_to_bottom: ScrollPanePayload,
    page_scroll_up: ScrollPanePayload,
    page_scroll_down: ScrollPanePayload,
    half_page_scroll_up: ScrollPanePayload,
    half_page_scroll_down: ScrollPanePayload,
    clear_screen: ClearScreenPayload,
    toggle_pane_pinned: TogglePinnedPayload,
    toggle_active_tab_sync,
    rename_pane: RenamePanePayload,
    rename_session: RenameSessionPayload,
    rename_tab: RenameTabCliPayload,
    go_to_tab: GoToTabPayload,
    go_to_tab_name: GoToTabNamePayload,
    go_to_next_tab,
    go_to_previous_tab,
    close_tab: CloseTabPayload,
    move_tab: MoveTabCliPayload,
    new_tab: NewTabCliPayload,
    detach,
    detach_and_exit,
    switch_session: SwitchSessionPayload,
    dump_layout,
    dump_screen: DumpScreenPayload,
    launch_plugin: LaunchPluginPayload,
    launch_or_focus_plugin: LaunchOrFocusPluginPayload,
    start_or_reload_plugin: StartReloadPluginPayload,
    query_tab_names,
    list_clients,
    list_panes: ListPanesPayload,
    list_tabs: ListTabsPayload,
    current_tab_info: CurrentTabInfoPayload,
    pipe: PipeCliPayload,
    action: ActionCliPayload,
    plugin: PluginCliPayload,
    message_plugin: MessagePluginPayload,
    pipe_plugin: PipePluginPayload,
    replace_pane: ReplacePanePayload,
    old_pipe: OldPipePayload,
    run_action: RunActionPayload,
    subscribe_to_pane_renders: SubscribePanePayload,
    get_pane_scrollback: GetPaneScrollbackPayload,
    override_layout: OverrideLayoutPayload,
    undo_rename_pane: UndoRenamePaneCliPayload,
    session_name: SessionNamePayload,
};

pub const WritePayload = struct { bytes: []const u8, pane_id: ?[]const u8 = null };
pub const WriteCharsPayload = struct { chars: []const u8, pane_id: ?[]const u8 = null };
pub const PastePayload = struct { chars: []const u8, pane_id: ?[]const u8 = null };
pub const SendKeysPayload = struct { keys: [][]const u8, pane_id: ?[]const u8 = null };
pub const ResizePayload = struct { resize: Resize, direction: ?Direction = null, pane_id: ?[]const u8 = null };
pub const FocusPanePayload = struct { pane_id: []const u8 };
pub const MoveFocusPayload = struct { direction: Direction };
pub const MovePanePayload = struct { direction: ?Direction = null, pane_id: ?[]const u8 = null };
pub const MovePaneByIdPayload = struct { pane_id: ?[]const u8 = null };
pub const NewPaneCliPayload = struct {
    direction: ?Direction = null,
    cwd: ?[]const u8 = null,
    floating: bool = false,
    in_place: bool = false,
    close_replaced_pane: bool = false,
    name: ?[]const u8 = null,
    close_on_exit: bool = false,
    start_suspended: bool = false,
    x: ?[]const u8 = null,
    y: ?[]const u8 = null,
    width: ?[]const u8 = null,
    height: ?[]const u8 = null,
    pinned: ?bool = null,
    stacked: bool = false,
    block_until_closes: bool = false,
    command: [][]const u8 = &.{},
};
pub const EditCliPayload = struct {
    file: []const u8,
    line_number: ?usize = null,
    cwd: ?[]const u8 = null,
    floating: bool = false,
    in_place: bool = false,
    close_replaced_pane: bool = false,
    direction: ?Direction = null,
    start_suspended: bool = false,
    x: ?[]const u8 = null,
    y: ?[]const u8 = null,
    width: ?[]const u8 = null,
    height: ?[]const u8 = null,
    pinned: ?bool = null,
};
pub const ClosePanePayload = struct { pane_id: ?[]const u8 = null };
pub const ToggleFullscreenPayload = struct { pane_id: ?[]const u8 = null };
pub const ToggleEmbedPayload = struct { pane_id: ?[]const u8 = null };
pub const ScrollPanePayload = struct { pane_id: ?[]const u8 = null };
pub const ClearScreenPayload = struct { pane_id: ?[]const u8 = null };
pub const TogglePinnedPayload = struct { pane_id: ?[]const u8 = null };
pub const RenamePanePayload = struct { pane_id: ?[]const u8 = null, name: []const u8 };
pub const RenameSessionPayload = struct { name: []const u8 };
pub const RenameTabCliPayload = struct { tab_index: ?usize = null, name: []const u8 = "" };
pub const GoToTabPayload = struct { tab_index: u32 };
pub const GoToTabNamePayload = struct { tab_name: []const u8, create: bool = false };
pub const CloseTabPayload = struct { tab_index: ?usize = null };
pub const MoveTabCliPayload = struct { direction: Direction, tab_index: ?usize = null };
pub const NewTabCliPayload = struct {
    layout: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    name: ?[]const u8 = null,
};
pub const SwitchSessionPayload = struct { name: []const u8, tab_index: ?usize = null };
pub const DumpScreenPayload = struct { file: ?[]const u8 = null, pane_id: ?[]const u8 = null, ansi: bool = false };
pub const LaunchPluginPayload = struct { plugin: ?[]const u8 = null, url: ?[]const u8 = null, configuration: ?[]const u8 = null, floating: bool = false, skip_cache: bool = false, cwd: ?[]const u8 = null };
pub const LaunchOrFocusPluginPayload = struct { plugin: ?[]const u8 = null, url: ?[]const u8 = null, configuration: ?[]const u8 = null, floating: bool = false, skip_cache: bool = false };
pub const StartReloadPluginPayload = struct { plugin: ?[]const u8 = null, url: ?[]const u8 = null };
pub const ListPanesPayload = struct { show_tab: bool = false, show_command: bool = false, show_state: bool = false, show_geometry: bool = false, show_all: bool = false, output_json: bool = false };
pub const ListTabsPayload = struct { show_state: bool = false, show_dimensions: bool = false, show_panes: bool = false, show_layout: bool = false, show_all: bool = false, output_json: bool = false };
pub const CurrentTabInfoPayload = struct { output_json: bool = false };
pub const PipeCliPayload = struct { pipe_id: []const u8, name: ?[]const u8 = null, payload: ?[]const u8 = null, args: ?std.StringHashMap([]const u8) = null, plugin: ?[]const u8 = null, configuration: ?std.StringHashMap([]const u8) = null, launch_new: bool = false, skip_cache: bool = false, floating: ?bool = null, in_place: ?bool = null, cwd: ?[]const u8 = null, pane_title: ?[]const u8 = null };
pub const ActionCliPayload = struct { action: []const u8 };
pub const PluginCliPayload = struct { plugin: []const u8 };
pub const MessagePluginPayload = struct { plugin_id: u32, message: []const u8, payload: ?[]const u8 = null };
pub const PipePluginPayload = struct { plugin_id: u32, pipe_id: ?[]const u8 = null, payload: ?[]const u8 = null, args: ?std.StringHashMap([]const u8) = null, configuration: ?std.StringHashMap([]const u8) = null };
pub const ReplacePanePayload = struct { pane_id: []const u8, plugin: ?[]const u8 = null, url: ?[]const u8 = null, configuration: ?[]const u8 = null, skip_cache: bool = false };
pub const OldPipePayload = struct { pipe_id: []const u8, plugin: ?[]const u8 = null, args: ?std.StringHashMap([]const u8) = null, payload: ?[]const u8 = null, configuration: ?std.StringHashMap([]const u8) = null };
pub const RunActionPayload = struct { action: []const u8 };
pub const SubscribePanePayload = struct { pane_id: []const u8 };
pub const GetPaneScrollbackPayload = struct { pane_id: []const u8 };
pub const OverrideLayoutPayload = struct { layout: []const u8, layout_string: ?[]const u8 = null };
pub const UndoRenamePaneCliPayload = struct { pane_id: ?[]const u8 = null };
pub const SessionNamePayload = struct { name: []const u8 };

// ---------------------------------------------------------------------------
// Command
// ---------------------------------------------------------------------------

pub const Command = union(enum) {
    options: Options,
    setup: Setup,
    web: WebCli,
    action: CliAction,
    sessions: Sessions,
    subscribe: SubscribeCli,
};

const Setup = @import("setup.zig").Setup;

// ---------------------------------------------------------------------------
// CliArgs
// ---------------------------------------------------------------------------

pub const CliArgs = struct {
    data_dir: ?[]const u8 = null,
    server: ?[]const u8 = null,
    session: ?[]const u8 = null,
    config: ?[]const u8 = null,
    config_dir: ?[]const u8 = null,
    command: ?Command = null,
    debug: bool = false,
    help: bool = false,
    version: bool = false,

    pub fn options(self: CliArgs) ?Options {
        if (self.command) |cmd| {
            if (cmd == .options) {
                return cmd.options;
            }
        }
        return null;
    }
};

test "zeg utils cli CliArgs 默认值" {
    const args = CliArgs{};
    try std.testing.expect(!args.debug);
    try std.testing.expect(args.command == null);
}

/// Parse command-line arguments into CliArgs.
pub fn parseCliArgs(allocator: std.mem.Allocator, args: []const []const u8) !CliArgs {
    var result = CliArgs{};
    var i: usize = 1; // skip program name
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--debug")) {
            result.debug = true;
        } else if (std.mem.eql(u8, arg, "--config") or std.mem.eql(u8, arg, "-c")) {
            i += 1;
            if (i < args.len) result.config = args[i];
        } else if (std.mem.eql(u8, arg, "--data-dir") or std.mem.eql(u8, arg, "-d")) {
            i += 1;
            if (i < args.len) result.data_dir = args[i];
        } else if (std.mem.eql(u8, arg, "--session") or std.mem.eql(u8, arg, "-s") or std.mem.eql(u8, arg, "-n")) {
            i += 1;
            if (i < args.len) result.session = args[i];
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            result.help = true;
            break;
        } else if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-V")) {
            result.version = true;
            break;
        } else if (std.mem.eql(u8, arg, "attach")) {
            const payload = try parseAttachArgs(allocator, args[i + 1 ..]);
            result.command = Command{ .sessions = .{ .attach = payload } };
        } else if (std.mem.eql(u8, arg, "list-sessions")) {
            result.command = Command{ .sessions = .{ .list_sessions = .{} } };
        } else if (std.mem.eql(u8, arg, "kill-session")) {
            i += 1;
            result.command = Command{ .sessions = .{ .kill_session = .{ .target_session = if (i < args.len) args[i] else null } } };
        }
    }
    return result;
}

fn parseAttachArgs(allocator: std.mem.Allocator, args: []const []const u8) !AttachPayload {
    _ = allocator;
    var result = AttachPayload{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--create") or std.mem.eql(u8, args[i], "-c")) {
            result.create = true;
        }
    }
    return result;
}

test "zeg utils cli CliArgs 解析 debug" {
    const parsed = try parseCliArgs(std.testing.allocator, &[_][]const u8{ "zeg", "--debug" });
    try std.testing.expect(parsed.debug);
    try std.testing.expect(parsed.command == null);
}

test "zeg utils cli CliArgs 解析 config" {
    const parsed = try parseCliArgs(std.testing.allocator, &[_][]const u8{ "zeg", "--config", "/tmp/config.kdl" });
    try std.testing.expectEqualStrings("/tmp/config.kdl", parsed.config.?);
}

test "zeg utils cli CliArgs 解析 attach" {
    const parsed = try parseCliArgs(std.testing.allocator, &[_][]const u8{ "zeg", "attach", "my-session" });
    try std.testing.expect(parsed.command != null);
    try std.testing.expect(parsed.command.? == .sessions);
}
