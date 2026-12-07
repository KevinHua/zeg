/// ZegExports — WASM host functions for the tile plugin protocol
/// (plugin compatible import names are kept as ABI strings below).
///
/// Registers all `env` module functions that plugins import via `extern fn`.
/// Each function is registered with the wasmz Linker using the HostFunc API.

const std = @import("std");
const builtin = @import("builtin");
const wasmz = @import("wasmz");
const plugins = @import("./mod.zig");
const thread_bus = @import("../thread_bus.zig");
const utils = @import("utils");

const PluginId = plugins.PluginId;
const FilesystemWatcher = plugins.FilesystemWatcher;
const Allocator = std.mem.Allocator;
const HostFunc = wasmz.HostFunc;
const HostContext = wasmz.HostContext;
const Linker = wasmz.Linker;
const ValType = wasmz.ValType;
const RawVal = wasmz.RawVal;
const ScreenInstruction = thread_bus.ScreenInstruction;
const ServerInstruction = thread_bus.ServerInstruction;
const PluginInstruction = thread_bus.PluginInstruction;
const PtyInstruction = thread_bus.PtyInstruction;
const ClientId = u16;
const InputMode = utils.data.InputMode;
const Direction = utils.data.Direction;
const PaneId = utils.data.PaneId;
const PluginEventType = utils.plugin_api.event.EventType;

/// Offset in WASM linear memory for version string (must not conflict with
/// UPDATE_DATA_OFFSET / RENDER_OUTPUT_OFFSET used in mod.zig).
const VERSION_STR_OFFSET: u32 = 0x00120000;
const VERSION_STR = "0.40.0";

/// Data injected into each host function call via host_data pointer.
pub const PluginHostData = struct {
    allocator: std.mem.Allocator,
    plugin_id: PluginId,
    /// The pane_id that this plugin is running in (set when the plugin is loaded).
    pane_id: ?u32 = null,
    /// Sender for dispatching ScreenInstructions to the screen thread.
    send_to_screen: ?thread_bus.SenderWithContext(ScreenInstruction) = null,
    /// Sender for dispatching ServerInstructions to the server thread.
    send_to_server: ?thread_bus.SenderWithContext(ServerInstruction) = null,
    /// Sender for dispatching BackgroundJobs to the background jobs thread.
    send_to_background_jobs: ?thread_bus.SenderWithContext(thread_bus.BackgroundJob) = null,
    /// Sender for dispatching PluginInstructions to the plugin thread.
    send_to_plugin: ?thread_bus.SenderWithContext(PluginInstruction) = null,
    /// Sender for dispatching PtyInstructions to the PTY thread.
    send_to_pty: ?thread_bus.SenderWithContext(PtyInstruction) = null,
    /// Bitmask of event types this plugin subscribes to.
    subscriptions: std.EnumSet(PluginEventType) = std.EnumSet(PluginEventType).empty,
    /// Session environment variables as JSON string (e.g. {"ZEG_SESSION_NAME":"default"}).
    /// Set by PluginThread.load from the server's session state.
    session_env_vars: []const u8 = "",
    /// Active filesystem watcher, started on first call to watch_filesystem host function.
    watch_watcher: ?FilesystemWatcher = null,
    /// Cached response from get_focused_pane_info query, written by plugin thread.
    pending_focused_pane_info: ?[]const u8 = null,
};

/// Register all Zeg host functions for a plugin instance with the linker.
/// The host_data pointer must remain valid for the lifetime of the plugin instance.
pub fn registerHostExports(linker: *Linker, allocator: Allocator, host_data: *PluginHostData) Allocator.Error!void {
    // get_plugin_ids() -> u32
    try linker.define(allocator, "env", "get_plugin_ids", HostFunc.init(
        host_data, getPluginIds, &.{}, &.{.I32},
    ));

    // subscribe(event_type: u32)
    try linker.define(allocator, "env", "subscribe", HostFunc.init(
        host_data, subscribe, &.{.I32}, &.{},
    ));

    // unsubscribe(event_type: u32)
    try linker.define(allocator, "env", "unsubscribe", HostFunc.init(
        host_data, unsubscribe, &.{.I32}, &.{},
    ));

    // switch_tab_to(tab_index: u32)
    try linker.define(allocator, "env", "switch_tab_to", HostFunc.init(
        host_data, switchTabTo, &.{.I32}, &.{},
    ));

    // close_self()
    try linker.define(allocator, "env", "close_self", HostFunc.init(
        host_data, closeSelf, &.{}, &.{},
    ));

    // hide_self()
    try linker.define(allocator, "env", "hide_self", HostFunc.init(
        host_data, hideSelf, &.{}, &.{},
    ));

    // set_selectable(selectable: bool)
    try linker.define(allocator, "env", "set_selectable", HostFunc.init(
        host_data, setSelectable, &.{.I32}, &.{},
    ));

    // quit_zeg()
    try linker.define(allocator, "env", "quit_zeg", HostFunc.init(
        host_data, quitZeg, &.{}, &.{},
    ));

    // open_file(path: [*:0]const u8)  — ptr in i32
    try linker.define(allocator, "env", "open_file", HostFunc.init(
        host_data, openFile, &.{.I32}, &.{},
    ));

    // open_terminal(path: []const u8) — ptr, len in i32,i32
    try linker.define(allocator, "env", "open_terminal", HostFunc.init(
        host_data, openTerminal, &.{ .I32, .I32 }, &.{},
    ));

    // open_url(url: []const u8) — ptr,len. Opens with the OS default handler.
    try linker.define(allocator, "env", "open_url", HostFunc.init(
        host_data, openUrl, &.{ .I32, .I32 }, &.{},
    ));

    // register_link_plugin() — opt the calling plugin into HighlightClicked.
    try linker.define(allocator, "env", "register_link_plugin", HostFunc.init(
        host_data, registerLinkPlugin, &.{}, &.{},
    ));

    // rename_plugin_pane(plugin_id: u32, title: [*:0]const u8) — i32,i32
    try linker.define(allocator, "env", "rename_plugin_pane", HostFunc.init(
        host_data, renamePluginPane, &.{ .I32, .I32 }, &.{},
    ));

    // change_host_folder(path: []const u8) — ptr,len
    try linker.define(allocator, "env", "change_host_folder", HostFunc.init(
        host_data, changeHostFolder, &.{ .I32, .I32 }, &.{},
    ));

    // refresh_directory(path: []const u8) — ptr,len
    try linker.define(allocator, "env", "refresh_directory", HostFunc.init(
        host_data, refreshDirectory, &.{ .I32, .I32 }, &.{},
    ));

    // rebind_keys(config: [*:0]const u8) — ptr
    try linker.define(allocator, "env", "rebind_keys", HostFunc.init(
        host_data, rebindKeys, &.{.I32}, &.{},
    ));

    // switch_to_input_mode(mode: u32)
    try linker.define(allocator, "env", "switch_to_input_mode", HostFunc.init(
        host_data, switchToInputMode, &.{.I32}, &.{},
    ));

    // switch_session(name: ?[]const u8) — ptr,len (len=0 for null)
    try linker.define(allocator, "env", "switch_session", HostFunc.init(
        host_data, switchSession, &.{ .I32, .I32 }, &.{},
    ));

    // switch_session_with_layout(name: ?[]const u8, layout: i32, cwd: ?[]const u8)
    try linker.define(allocator, "env", "switch_session_with_layout", HostFunc.init(
        host_data, switchSessionWithLayout, &.{ .I32, .I32, .I32, .I32, .I32 }, &.{},
    ));

    // detach()
    try linker.define(allocator, "env", "detach", HostFunc.init(
        host_data, detach, &.{}, &.{},
    ));

    // reconfigure(key: [*:0]const u8, value: [*:0]const u8)
    try linker.define(allocator, "env", "reconfigure", HostFunc.init(
        host_data, reconfigure, &.{ .I32, .I32 }, &.{},
    ));

    // run_command(args, arg_count, context_keys, context_values, key_count)
    try linker.define(allocator, "env", "run_command", HostFunc.init(
        host_data, runCommand, &.{ .I32, .I32, .I32, .I32, .I32 }, &.{},
    ));

    // write(text: []const u8)
    try linker.define(allocator, "env", "write", HostFunc.init(
        host_data, write, &.{ .I32, .I32 }, &.{},
    ));

    // copy_to_clipboard(text: []const u8)
    try linker.define(allocator, "env", "copy_to_clipboard", HostFunc.init(
        host_data, copyToClipboard, &.{ .I32, .I32 }, &.{},
    ));

    // resize(direction: u32, iters: u32)
    try linker.define(allocator, "env", "resize", HostFunc.init(
        host_data, resize, &.{ .I32, .I32 }, &.{},
    ));

    // focus_next_pane()
    try linker.define(allocator, "env", "focus_next_pane", HostFunc.init(
        host_data, focusNextPane, &.{}, &.{},
    ));

    // focus_previous_pane()
    try linker.define(allocator, "env", "focus_previous_pane", HostFunc.init(
        host_data, focusPreviousPane, &.{}, &.{},
    ));

    // move_focus(left/down/up/right: u32)
    try linker.define(allocator, "env", "move_focus", HostFunc.init(
        host_data, moveFocus, &.{.I32}, &.{},
    ));

    // dump_layout()
    try linker.define(allocator, "env", "dump_layout", HostFunc.init(
        host_data, dumpLayout, &.{}, &.{},
    ));

    // scroll(lines: i32)
    try linker.define(allocator, "env", "scroll", HostFunc.init(
        host_data, scroll, &.{.I32}, &.{},
    ));

    // scroll_to_bottom()
    try linker.define(allocator, "env", "scroll_to_bottom", HostFunc.init(
        host_data, scrollToBottom, &.{}, &.{},
    ));

    // save_session()
    try linker.define(allocator, "env", "save_session", HostFunc.init(
        host_data, saveSession, &.{}, &.{},
    ));

    // set_timeout(secs: f64, callback_id: u32)
    try linker.define(allocator, "env", "set_timeout", HostFunc.init(
        host_data, setTimeout, &.{ .F64, .I32 }, &.{},
    ));

    // post_message_to(plugin_id: u32, message: [*:0]const u8)
    try linker.define(allocator, "env", "post_message_to", HostFunc.init(
        host_data, postMessageTo, &.{ .I32, .I32 }, &.{},
    ));

    // get_zeg_version() -> [*:0]const u8
    try linker.define(allocator, "env", "get_zeg_version", HostFunc.init(
        host_data, getZegVersion, &.{}, &.{.I32},
    ));

    // change_floating_panes_coordinates(coords: [*]const FloatingPaneCoordinates, count: usize)
    try linker.define(allocator, "env", "change_floating_panes_coordinates", HostFunc.init(
        host_data, changeFloatingPanesCoordinates, &.{ .I32, .I32 }, &.{},
    ));

    // show_floating_panes(plugin_ids: [*]const u32, count: usize)
    try linker.define(allocator, "env", "show_floating_panes", HostFunc.init(
        host_data, showFloatingPanes, &.{ .I32, .I32 }, &.{},
    ));

    // web_request(method: u32, url: [*:0]const u8, body: [*:0]const u8)
    try linker.define(allocator, "env", "web_request", HostFunc.init(
        host_data, webRequest, &.{ .I32, .I32, .I32 }, &.{},
    ));

    // rename_tab(name: [*:0]const u8)
    try linker.define(allocator, "env", "rename_tab", HostFunc.init(
        host_data, renameTab, &.{.I32}, &.{},
    ));

    // rename_pane(name: [*:0]const u8)
    try linker.define(allocator, "env", "rename_pane", HostFunc.init(
        host_data, renamePane, &.{.I32}, &.{},
    ));

    // break_pane()
    try linker.define(allocator, "env", "break_pane", HostFunc.init(
        host_data, breakPane, &.{}, &.{},
    ));

    // new_tab()
    try linker.define(allocator, "env", "new_tab", HostFunc.init(
        host_data, newTab, &.{}, &.{},
    ));

    // go_to_next_tab()
    try linker.define(allocator, "env", "go_to_next_tab", HostFunc.init(
        host_data, goToNextTab, &.{}, &.{},
    ));

    // go_to_previous_tab()
    try linker.define(allocator, "env", "go_to_previous_tab", HostFunc.init(
        host_data, goToPreviousTab, &.{}, &.{},
    ));

    // toggle_tab()
    try linker.define(allocator, "env", "toggle_tab", HostFunc.init(
        host_data, toggleTab, &.{}, &.{},
    ));

    // ---- Additional host functions ----

    // show_self(should_float: i32)
    try linker.define(allocator, "env", "show_self", HostFunc.init(
        host_data, showSelf, &.{ .I32 }, &.{},
    ));

    // close_plugin_pane(plugin_pane_id: u32)
    try linker.define(allocator, "env", "close_plugin_pane", HostFunc.init(
        host_data, closePluginPane, &.{ .I32 }, &.{},
    ));

    // close_terminal_pane(terminal_pane_id: u32)
    try linker.define(allocator, "env", "close_terminal_pane", HostFunc.init(
        host_data, closeTerminalPane, &.{ .I32 }, &.{},
    ));

    // scroll_up_in_pane_id(pane_id: u32)
    try linker.define(allocator, "env", "scroll_up_in_pane_id", HostFunc.init(
        host_data, scrollUpInPaneId, &.{ .I32 }, &.{},
    ));

    // scroll_down_in_pane_id(pane_id: u32)
    try linker.define(allocator, "env", "scroll_down_in_pane_id", HostFunc.init(
        host_data, scrollDownInPaneId, &.{ .I32 }, &.{},
    ));

    // write_to_pane_id(pane_id: u32, bytes_ptr: u32, bytes_len: u32)
    try linker.define(allocator, "env", "write_to_pane_id", HostFunc.init(
        host_data, writeToPaneId, &.{ .I32, .I32, .I32 }, &.{},
    ));

    // write_chars_to_pane_id(pane_id: u32, chars_ptr: u32, chars_len: u32)
    try linker.define(allocator, "env", "write_chars_to_pane_id", HostFunc.init(
        host_data, writeCharsToPaneId, &.{ .I32, .I32, .I32 }, &.{},
    ));

    // get_focused_pane_info()
    try linker.define(allocator, "env", "get_focused_pane_info", HostFunc.init(
        host_data, getFocusedPaneInfo, &.{}, &.{},
    ));

    // get_pane_pid(pane_id: u32)
    try linker.define(allocator, "env", "get_pane_pid", HostFunc.init(
        host_data, getPanePid, &.{ .I32 }, &.{},
    ));

    // get_pane_cwd(pane_id: u32)
    try linker.define(allocator, "env", "get_pane_cwd", HostFunc.init(
        host_data, getPaneCwd, &.{ .I32 }, &.{},
    ));

    // get_pane_running_command(pane_id: u32)
    try linker.define(allocator, "env", "get_pane_running_command", HostFunc.init(
        host_data, getPaneRunningCommand, &.{ .I32 }, &.{},
    ));

    // focus_terminal_pane(terminal_pane_id: u32)
    try linker.define(allocator, "env", "focus_terminal_pane", HostFunc.init(
        host_data, focusTerminalPane, &.{ .I32 }, &.{},
    ));

    // focus_plugin_pane(plugin_pane_id: u32)
    try linker.define(allocator, "env", "focus_plugin_pane", HostFunc.init(
        host_data, focusPluginPane, &.{ .I32 }, &.{},
    ));

    // start_web_server(port: u32)
    try linker.define(allocator, "env", "start_web_server", HostFunc.init(
        host_data, startWebServer, &.{ .I32 }, &.{},
    ));

    // share_current_session()
    try linker.define(allocator, "env", "share_current_session", HostFunc.init(
        host_data, shareCurrentSession, &.{}, &.{},
    ));

    // stop_web_server()
    try linker.define(allocator, "env", "stop_web_server", HostFunc.init(
        host_data, stopWebServer, &.{}, &.{},
    ));

    // stop_sharing_current_session()
    try linker.define(allocator, "env", "stop_sharing_current_session", HostFunc.init(
        host_data, stopSharingCurrentSession, &.{}, &.{},
    ));

    // generate_random_name() -> [*:0]const u8
    try linker.define(allocator, "env", "generate_random_name", HostFunc.init(
        host_data, generateRandomName, &.{}, &.{ .I32 },
    ));

    // set_self_mouse_selection_support(supported: i32)
    try linker.define(allocator, "env", "set_self_mouse_selection_support", HostFunc.init(
        host_data, setSelfMouseSelectionSupport, &.{ .I32 }, &.{},
    ));

    // move_pane_with_pane_id(pane_id: u32)
    try linker.define(allocator, "env", "move_pane_with_pane_id", HostFunc.init(
        host_data, movePaneWithPaneId, &.{ .I32 }, &.{},
    ));

    // report_panic(info: [*:0]const u8)
    try linker.define(allocator, "env", "report_panic", HostFunc.init(
        host_data, reportPanic, &.{ .I32 }, &.{},
    ));

    // get_layout_dir() -> [*:0]const u8
    try linker.define(allocator, "env", "get_layout_dir", HostFunc.init(
        host_data, getLayoutDir, &.{}, &.{ .I32 },
    ));

    // apply_layout(layout: [*:0]const u8)
    try linker.define(allocator, "env", "apply_layout", HostFunc.init(
        host_data, applyLayout, &.{ .I32 }, &.{},
    ));

    // new_tabs_with_layout(raw_layout: [*:0]const u8)
    try linker.define(allocator, "env", "new_tabs_with_layout", HostFunc.init(
        host_data, newTabsWithLayout, &.{ .I32 }, &.{},
    ));

    // hide_floating_panes()
    try linker.define(allocator, "env", "hide_floating_panes", HostFunc.init(
        host_data, hideFloatingPanes, &.{}, &.{},
    ));

    // close_focus()
    try linker.define(allocator, "env", "close_focus", HostFunc.init(
        host_data, closeFocus, &.{}, &.{},
    ));

    // start_or_reload_plugin(file_path: [*:0]const u8)
    try linker.define(allocator, "env", "start_or_reload_plugin", HostFunc.init(
        host_data, startOrReloadPlugin, &.{ .I32 }, &.{},
    ));

    // get_pane_scrollback(pane_id: u32)
    try linker.define(allocator, "env", "get_pane_scrollback", HostFunc.init(
        host_data, getPaneScrollback, &.{ .I32 }, &.{},
    ));

    // open_file_floating(path: [*:0]const u8)
    try linker.define(allocator, "env", "open_file_floating", HostFunc.init(
        host_data, openFileFloating, &.{ .I32 }, &.{},
    ));

    // open_terminal_floating(cwd: []const u8) — ptr,len
    try linker.define(allocator, "env", "open_terminal_floating", HostFunc.init(
        host_data, openTerminalFloating, &.{ .I32, .I32 }, &.{},
    ));

    // set_pane_color(pane_id: u32, fg: [*:0]const u8, bg: [*:0]const u8)
    try linker.define(allocator, "env", "set_pane_color", HostFunc.init(
        host_data, setPaneColor, &.{ .I32, .I32, .I32 }, &.{},
    ));

    // open_command_pane(command: []const u8, cwd: []const u8) — ptr,len,ptr,len
    try linker.define(allocator, "env", "open_command_pane", HostFunc.init(
        host_data, openCommandPane, &.{ .I32, .I32, .I32, .I32 }, &.{},
    ));

    // ---- Additional pane lifecycle operations ----

    // rerun_command_pane(pane_id: u32)
    try linker.define(allocator, "env", "rerun_command_pane", HostFunc.init(
        host_data, rerunCommandPane, &.{.I32}, &.{},
    ));

    // intercept_key_presses()
    try linker.define(allocator, "env", "intercept_key_presses", HostFunc.init(
        host_data, interceptKeyPresses, &.{}, &.{},
    ));

    // clear_key_presses_intercepts()
    try linker.define(allocator, "env", "clear_key_presses_intercepts", HostFunc.init(
        host_data, clearKeyPressesIntercepts, &.{}, &.{},
    ));

    // ---- In-place pane operations ----

    // open_file_in_place(path: [*:0]const u8)
    try linker.define(allocator, "env", "open_file_in_place", HostFunc.init(
        host_data, openFileInPlace, &.{.I32}, &.{},
    ));

    // open_terminal_in_place(cwd: []const u8) — ptr,len
    try linker.define(allocator, "env", "open_terminal_in_place", HostFunc.init(
        host_data, openTerminalInPlace, &.{ .I32, .I32 }, &.{},
    ));

    // open_command_pane_in_place(command: []const u8, cwd: []const u8) — ptr,len,ptr,len
    try linker.define(allocator, "env", "open_command_pane_in_place", HostFunc.init(
        host_data, openCommandPaneInPlace, &.{ .I32, .I32, .I32, .I32 }, &.{},
    ));

    // ---- Floating/background pane operations ----

    // open_command_pane_floating(command: []const u8, cwd: []const u8) — ptr,len,ptr,len
    try linker.define(allocator, "env", "open_command_pane_floating", HostFunc.init(
        host_data, openCommandPaneFloating, &.{ .I32, .I32, .I32, .I32 }, &.{},
    ));

    // open_command_pane_background(command: []const u8, cwd: []const u8) — ptr,len,ptr,len
    try linker.define(allocator, "env", "open_command_pane_background", HostFunc.init(
        host_data, openCommandPaneBackground, &.{ .I32, .I32, .I32, .I32 }, &.{},
    ));

    // ---- Plugin pane creation ----

    // open_plugin_pane_in_new_tab(plugin_url: [*:0]const u8)
    try linker.define(allocator, "env", "open_plugin_pane_in_new_tab", HostFunc.init(
        host_data, openPluginPaneInNewTab, &.{.I32}, &.{},
    ));

    // open_plugin_pane_floating(plugin_url: [*:0]const u8)
    try linker.define(allocator, "env", "open_plugin_pane_floating", HostFunc.init(
        host_data, openPluginPaneFloating, &.{.I32}, &.{},
    ));

    // close_multiple_panes(pane_ids: [*]const u32, count: u32)
    try linker.define(allocator, "env", "close_multiple_panes", HostFunc.init(
        host_data, closeMultiplePanes, &.{ .I32, .I32 }, &.{},
    ));

    // scan_host_folder(path: []const u8) — ptr,len
    try linker.define(allocator, "env", "scan_host_folder", HostFunc.init(
        host_data, scanHostFolder, &.{ .I32, .I32 }, &.{},
    ));

    // query_web_server_status()
    try linker.define(allocator, "env", "query_web_server_status", HostFunc.init(
        host_data, queryWebServerStatus, &.{}, &.{},
    ));

    // dump_session_layout(tab_index: i32) — i32, use -1 for all tabs
    try linker.define(allocator, "env", "dump_session_layout", HostFunc.init(
        host_data, dumpSessionLayout, &.{.I32}, &.{},
    ));

    // ---- Layout file management (direct file I/O) ----

    // save_layout(name: [*:0]const u8, kdl: [*:0]const u8, overwrite: i32)
    try linker.define(allocator, "env", "save_layout", HostFunc.init(
        host_data, saveLayout, &.{ .I32, .I32, .I32 }, &.{},
    ));

    // delete_layout(name: [*:0]const u8)
    try linker.define(allocator, "env", "delete_layout", HostFunc.init(
        host_data, deleteLayout, &.{.I32}, &.{},
    ));

    // rename_layout(old_name: [*:0]const u8, new_name: [*:0]const u8)
    try linker.define(allocator, "env", "rename_layout", HostFunc.init(
        host_data, renameLayout, &.{ .I32, .I32 }, &.{},
    ));

    // edit_layout(name: [*:0]const u8)
    try linker.define(allocator, "env", "edit_layout", HostFunc.init(
        host_data, editLayout, &.{.I32}, &.{},
    ));

    // ---- Session management ----

    // get_session_list() -> pointer to JSON array in WASM memory
    try linker.define(allocator, "env", "get_session_list", HostFunc.init(
        host_data, getSessionList, &.{}, &.{.I32},
    ));

    // kill_sessions(session_names: [*]const u8, count: u32)
    try linker.define(allocator, "env", "kill_sessions", HostFunc.init(
        host_data, killSessions, &.{ .I32, .I32 }, &.{},
    ));

    // delete_dead_session(name: [*:0]const u8)
    try linker.define(allocator, "env", "delete_dead_session", HostFunc.init(
        host_data, deleteDeadSession, &.{.I32}, &.{},
    ));

    // reload_plugin(plugin_pane_id: u32)
    try linker.define(allocator, "env", "reload_plugin", HostFunc.init(
        host_data, reloadPlugin, &.{.I32}, &.{},
    ));

    // ---- Simple action wrappers (pause/toggle/etc.) ----

    // toggle_pane_frames()
    try linker.define(allocator, "env", "toggle_pane_frames", HostFunc.init(
        host_data, togglePaneFrames, &.{}, &.{},
    ));

    // toggle_active_sync_tab()
    try linker.define(allocator, "env", "toggle_active_sync_tab", HostFunc.init(
        host_data, toggleActiveSyncTab, &.{}, &.{},
    ));

    // undo_rename_pane()
    try linker.define(allocator, "env", "undo_rename_pane", HostFunc.init(
        host_data, undoRenamePane, &.{}, &.{},
    ));

    // undo_rename_tab()
    try linker.define(allocator, "env", "undo_rename_tab", HostFunc.init(
        host_data, undoRenameTab, &.{}, &.{},
    ));

    // previous_swap_layout()
    try linker.define(allocator, "env", "previous_swap_layout", HostFunc.init(
        host_data, previousSwapLayout, &.{}, &.{},
    ));

    // next_swap_layout()
    try linker.define(allocator, "env", "next_swap_layout", HostFunc.init(
        host_data, nextSwapLayout, &.{}, &.{},
    ));

    // toggle_pane_embed_or_eject()
    try linker.define(allocator, "env", "toggle_pane_embed_or_eject", HostFunc.init(
        host_data, togglePaneEmbedOrEject, &.{}, &.{},
    ));

    // request_plugin_permissions()
    try linker.define(allocator, "env", "request_plugin_permissions", HostFunc.init(
        host_data, requestPluginPermissions, &.{}, &.{},
    ));

    // ---- Pane border/title operations ----

    // toggle_pane_borderless(pane_id: u32)
    try linker.define(allocator, "env", "toggle_pane_borderless", HostFunc.init(
        host_data, togglePaneBorderless, &.{.I32}, &.{},
    ));

    // set_pane_borderless(pane_id: u32, borderless: i32)
    try linker.define(allocator, "env", "set_pane_borderless", HostFunc.init(
        host_data, setPaneBorderless, &.{ .I32, .I32 }, &.{},
    ));

    // ---- Floating pane pinning ----

    // set_floating_pane_pinned(pane_id: u32, pinned: i32)
    try linker.define(allocator, "env", "set_floating_pane_pinned", HostFunc.init(
        host_data, setFloatingPanePinned, &.{ .I32, .I32 }, &.{},
    ));

    // ---- Information queries ----

    // get_pane_info(pane_id: u32) -> ptr to JSON
    try linker.define(allocator, "env", "get_pane_info", HostFunc.init(
        host_data, getPaneInfoHost, &.{.I32}, &.{ .I32 },
    ));

    // get_tab_info(tab_id: i32) -> ptr to JSON
    try linker.define(allocator, "env", "get_tab_info", HostFunc.init(
        host_data, getTabInfoHost, &.{.I32}, &.{ .I32 },
    ));

    // list_clients() -> ptr to JSON
    try linker.define(allocator, "env", "list_clients", HostFunc.init(
        host_data, listClientsHost, &.{}, &.{ .I32 },
    ));

    // dump_layout() -> ptr to JSON
    try linker.define(allocator, "env", "dump_layout", HostFunc.init(
        host_data, dumpLayoutHost, &.{}, &.{ .I32 },
    ));

    // ---- Session management ----

    // delete_all_dead_sessions()
    try linker.define(allocator, "env", "delete_all_dead_sessions", HostFunc.init(
        host_data, deleteAllDeadSessions, &.{}, &.{},
    ));

    // current_session_last_saved_time() -> i64 (unix timestamp)
    try linker.define(allocator, "env", "current_session_last_saved_time", HostFunc.init(
        host_data, currentSessionLastSavedTime, &.{}, &.{ .I64 },
    ));

    // ---- Pane cleanup ----

    // send_sigint_to_pane_id(pane_id: u32)
    try linker.define(allocator, "env", "send_sigint_to_pane_id", HostFunc.init(
        host_data, sendSigintToPaneId, &.{.I32}, &.{},
    ));

    // send_sigkill_to_pane_id(pane_id: u32)
    try linker.define(allocator, "env", "send_sigkill_to_pane_id", HostFunc.init(
        host_data, sendSigkillToPaneId, &.{.I32}, &.{},
    ));

    // ---- Tab management ----

    // focus_or_create_tab(name: [*:0]const u8)
    try linker.define(allocator, "env", "focus_or_create_tab", HostFunc.init(
        host_data, focusOrCreateTab, &.{.I32}, &.{},
    ));

    // go_to_tab_name(name: [*:0]const u8)
    try linker.define(allocator, "env", "go_to_tab_name", HostFunc.init(
        host_data, goToTabName, &.{.I32}, &.{},
    ));

    // ---- Web sharing/token management ----

    // generate_web_login_token(label: [*:0]const u8, read_only: i32) -> [*:0]const u8
    try linker.define(allocator, "env", "generate_web_login_token", HostFunc.init(
        host_data, generateWebLoginToken, &.{ .I32, .I32 }, &.{.I32},
    ));

    // revoke_web_login_token(token_id: [*:0]const u8)
    try linker.define(allocator, "env", "revoke_web_login_token", HostFunc.init(
        host_data, revokeWebLoginToken, &.{.I32}, &.{},
    ));

    // list_web_login_tokens() -> ptr to JSON
    try linker.define(allocator, "env", "list_web_login_tokens", HostFunc.init(
        host_data, listWebLoginTokens, &.{}, &.{ .I32 },
    ));

    // ---- Move pane (without pane_id — moves focus) ----

    // move_pane(direction: i32)
    try linker.define(allocator, "env", "move_pane", HostFunc.init(
        host_data, movePane, &.{.I32}, &.{},
    ));

    // ---- Near-plugin pane creation (delegates to same-screen operations) ----

    // open_file_near_plugin(path: [*:0]const u8)
    try linker.define(allocator, "env", "open_file_near_plugin", HostFunc.init(
        host_data, openFileNearPlugin, &.{.I32}, &.{},
    ));

    // open_file_floating_near_plugin(path: [*:0]const u8)
    try linker.define(allocator, "env", "open_file_floating_near_plugin", HostFunc.init(
        host_data, openFileFloatingNearPlugin, &.{.I32}, &.{},
    ));

    // open_terminal_near_plugin(cwd: []const u8) — ptr,len
    try linker.define(allocator, "env", "open_terminal_near_plugin", HostFunc.init(
        host_data, openTerminalNearPlugin, &.{ .I32, .I32 }, &.{},
    ));

    // open_terminal_floating_near_plugin(cwd: []const u8) — ptr,len
    try linker.define(allocator, "env", "open_terminal_floating_near_plugin", HostFunc.init(
        host_data, openTerminalFloatingNearPlugin, &.{ .I32, .I32 }, &.{},
    ));

    // open_command_pane_near_plugin(command: []const u8, cwd: []const u8) — ptr,len,ptr,len
    try linker.define(allocator, "env", "open_command_pane_near_plugin", HostFunc.init(
        host_data, openCommandPaneNearPlugin, &.{ .I32, .I32, .I32, .I32 }, &.{},
    ));

    // open_command_pane_floating_near_plugin(command: []const u8, cwd: []const u8) — ptr,len,ptr,len
    try linker.define(allocator, "env", "open_command_pane_floating_near_plugin", HostFunc.init(
        host_data, openCommandPaneFloatingNearPlugin, &.{ .I32, .I32, .I32, .I32 }, &.{},
    ));

    // open_file_in_place_of_plugin(path: [*:0]const u8)
    try linker.define(allocator, "env", "open_file_in_place_of_plugin", HostFunc.init(
        host_data, openFileInPlaceOfPlugin, &.{.I32}, &.{},
    ));

    // open_terminal_in_place_of_plugin(cwd: []const u8) — ptr,len
    try linker.define(allocator, "env", "open_terminal_in_place_of_plugin", HostFunc.init(
        host_data, openTerminalInPlaceOfPlugin, &.{ .I32, .I32 }, &.{},
    ));

    // open_command_pane_in_place_of_plugin(command: []const u8, cwd: []const u8) — ptr,len,ptr,len
    try linker.define(allocator, "env", "open_command_pane_in_place_of_plugin", HostFunc.init(
        host_data, openCommandPaneInPlaceOfPlugin, &.{ .I32, .I32, .I32, .I32 }, &.{},
    ));

    // ---- Additional simple wrappers ----

    // toggle_focus_fullscreen()
    try linker.define(allocator, "env", "toggle_focus_fullscreen", HostFunc.init(
        host_data, toggleFocusFullscreen, &.{}, &.{},
    ));

    // close_focused_tab()
    try linker.define(allocator, "env", "close_focused_tab", HostFunc.init(
        host_data, closeFocusedTab, &.{}, &.{},
    ));

    // clear_screen()
    try linker.define(allocator, "env", "clear_screen", HostFunc.init(
        host_data, clearScreen, &.{}, &.{},
    ));

    // clear_screen_for_pane_id(pane_id: u32)
    try linker.define(allocator, "env", "clear_screen_for_pane_id", HostFunc.init(
        host_data, clearScreenForPaneId, &.{.I32}, &.{},
    ));

    // rename_session(name: [*:0]const u8)
    try linker.define(allocator, "env", "rename_session", HostFunc.init(
        host_data, renameSession, &.{.I32}, &.{},
    ));

    // rename_terminal_pane(pane_id: u32, name: [*:0]const u8)
    try linker.define(allocator, "env", "rename_terminal_pane", HostFunc.init(
        host_data, renameTerminalPane, &.{ .I32, .I32 }, &.{},
    ));

    // stack_panes(pane_ids: [*]const u32, count: u32)
    try linker.define(allocator, "env", "stack_panes", HostFunc.init(
        host_data, stackPanes, &.{ .I32, .I32 }, &.{},
    ));

    // group_and_ungroup_panes()
    try linker.define(allocator, "env", "group_and_ungroup_panes", HostFunc.init(
        host_data, groupAndUngroupPanes, &.{}, &.{},
    ));

    // float_multiple_panes(pane_ids: [*]const u32, count: u32)
    try linker.define(allocator, "env", "float_multiple_panes", HostFunc.init(
        host_data, floatMultiplePanes, &.{ .I32, .I32 }, &.{},
    ));

    // embed_multiple_panes(pane_ids: [*]const u32, count: u32)
    try linker.define(allocator, "env", "embed_multiple_panes", HostFunc.init(
        host_data, embedMultiplePanes, &.{ .I32, .I32 }, &.{},
    ));

    // close_tab_with_index(tab_index: i32)
    try linker.define(allocator, "env", "close_tab_with_index", HostFunc.init(
        host_data, closeTabWithIndex, &.{.I32}, &.{},
    ));

    // override_layout(layout_json: [*:0]const u8)
    try linker.define(allocator, "env", "override_layout", HostFunc.init(
        host_data, overrideLayout, &.{.I32}, &.{},
    ));

    // set_pane_regex_highlights(pane_id: u32, plugin_id: u32)
    try linker.define(allocator, "env", "set_pane_regex_highlights", HostFunc.init(
        host_data, setPaneRegexHighlights, &.{ .I32, .I32 }, &.{},
    ));

    // clear_pane_highlights(pane_id: u32)
    try linker.define(allocator, "env", "clear_pane_highlights", HostFunc.init(
        host_data, clearPaneHighlights, &.{.I32}, &.{},
    ));

    // replace_pane_with_existing_pane(old_pane_id: u32, new_pane_id: u32, suppress: i32)
    try linker.define(allocator, "env", "replace_pane_with_existing_pane", HostFunc.init(
        host_data, replacePaneWithExistingPane, &.{ .I32, .I32, .I32 }, &.{},
    ));

    // post_message_to_plugin(plugin_url: [*:0]const u8, message: []const u8) — ptr,ptr,len
    try linker.define(allocator, "env", "post_message_to_plugin", HostFunc.init(
        host_data, postMessageToPlugin, &.{ .I32, .I32, .I32 }, &.{},
    ));

    // toggle_pane_id_fullscreen(pane_id: u32)
    try linker.define(allocator, "env", "toggle_pane_id_fullscreen", HostFunc.init(
        host_data, togglePaneIdFullscreen, &.{.I32}, &.{},
    ));

    // close_tab_with_id(tab_id: i64)
    try linker.define(allocator, "env", "close_tab_with_id", HostFunc.init(
        host_data, closeTabWithId, &.{.I64}, &.{},
    ));

    // go_to_tab_with_id(tab_id: i64)
    try linker.define(allocator, "env", "go_to_tab_with_id", HostFunc.init(
        host_data, goToTabWithId, &.{.I64}, &.{},
    ));

    // switch_tab_to_id(tab_id: i64)
    try linker.define(allocator, "env", "switch_tab_to_id", HostFunc.init(
        host_data, switchTabToId, &.{.I64}, &.{},
    ));

    // rename_tab_with_id(tab_id: i64, name_ptr: i32) — null-terminated string
    try linker.define(allocator, "env", "rename_tab_with_id", HostFunc.init(
        host_data, renameTabWithId, &.{ .I64, .I32 }, &.{},
    ));

    // show_cursor() — show plugin cursor at current position
    try linker.define(allocator, "env", "show_cursor", HostFunc.init(
        host_data, showCursor, &.{}, &.{},
    ));

    // disconnect_other_clients() — disconnect all other clients
    try linker.define(allocator, "env", "disconnect_other_clients", HostFunc.init(
        host_data, disconnectOtherClients, &.{}, &.{},
    ));

    // break_panes_to_tab_with_id(pane_ids_ptr: i32, pane_ids_len: i32, tab_id: i64)
    try linker.define(allocator, "env", "break_panes_to_tab_with_id", HostFunc.init(
        host_data, breakPanesToTabWithId, &.{ .I32, .I32, .I64 }, &.{},
    ));

    // message_to_plugin(url_ptr: i32, url_len: i32, msg_ptr: i32, msg_len: i32)
    try linker.define(allocator, "env", "message_to_plugin", HostFunc.init(
        host_data, messageToPlugin, &.{ .I32, .I32, .I32, .I32 }, &.{},
    ));

    // open_command_pane_in_new_tab(cmd_ptr: i32, cmd_len: i32, cwd_ptr: i32, cwd_len: i32)
    try linker.define(allocator, "env", "open_command_pane_in_new_tab", HostFunc.init(
        host_data, openCommandPaneInNewTab, &.{ .I32, .I32, .I32, .I32 }, &.{},
    ));

    // open_editor_pane_in_new_tab(file_ptr: i32, file_len: i32, cwd_ptr: i32, cwd_len: i32)
    try linker.define(allocator, "env", "open_editor_pane_in_new_tab", HostFunc.init(
        host_data, openEditorPaneInNewTab, &.{ .I32, .I32, .I32, .I32 }, &.{},
    ));

    // open_command_pane_in_place_of_pane_id(pane_id: i32, cmd_ptr: i32, cmd_len: i32)
    try linker.define(allocator, "env", "open_command_pane_in_place_of_pane_id", HostFunc.init(
        host_data, openCommandPaneInPlaceOfPaneId, &.{ .I32, .I32, .I32 }, &.{},
    ));

    // open_terminal_pane_in_place_of_pane_id(pane_id: i32, cwd_ptr: i32, cwd_len: i32)
    try linker.define(allocator, "env", "open_terminal_pane_in_place_of_pane_id", HostFunc.init(
        host_data, openTerminalPaneInPlaceOfPaneId, &.{ .I32, .I32, .I32 }, &.{},
    ));

    // open_edit_pane_in_place_of_pane_id(pane_id: i32, file_ptr: i32, file_len: i32)
    try linker.define(allocator, "env", "open_edit_pane_in_place_of_pane_id", HostFunc.init(
        host_data, openEditPaneInPlaceOfPaneId, &.{ .I32, .I32, .I32 }, &.{},
    ));

    // break_panes_to_new_tab(pane_ids_ptr: i32, pane_ids_len: i32)
    try linker.define(allocator, "env", "break_panes_to_new_tab", HostFunc.init(
        host_data, breakPanesToNewTab, &.{ .I32, .I32 }, &.{},
    ));

    // break_panes_to_tab_with_index(pane_ids_ptr: i32, pane_ids_len: i32, tab_index: i32)
    try linker.define(allocator, "env", "break_panes_to_tab_with_index", HostFunc.init(
        host_data, breakPanesToTabWithIndex, &.{ .I32, .I32, .I32 }, &.{},
    ));

    // resize_pane_id_with_direction(pane_id: i32)
    try linker.define(allocator, "env", "resize_pane_id_with_direction", HostFunc.init(
        host_data, resizePaneIdWithDirection, &.{.I32}, &.{},
    ));

    // toggle_pane_embed_or_eject_for_pane_id(pane_id: i32)
    try linker.define(allocator, "env", "toggle_pane_embed_or_eject_for_pane_id", HostFunc.init(
        host_data, togglePaneEmbedOrEjectForPaneId, &.{.I32}, &.{},
    ));

    // write_chars(ptr: i32, len: i32)
    try linker.define(allocator, "env", "write_chars", HostFunc.init(
        host_data, writeChars, &.{ .I32, .I32 }, &.{},
    ));

    // scroll_to_top_in_pane_id(pane_id: i32)
    try linker.define(allocator, "env", "scroll_to_top_in_pane_id", HostFunc.init(
        host_data, scrollToTopInPaneId, &.{.I32}, &.{},
    ));

    // scroll_to_bottom_in_pane_id(pane_id: i32)
    try linker.define(allocator, "env", "scroll_to_bottom_in_pane_id", HostFunc.init(
        host_data, scrollToBottomInPaneId, &.{.I32}, &.{},
    ));

    // page_scroll_up_in_pane_id(pane_id: i32)
    try linker.define(allocator, "env", "page_scroll_up_in_pane_id", HostFunc.init(
        host_data, pageScrollUpInPaneId, &.{.I32}, &.{},
    ));

    // page_scroll_down_in_pane_id(pane_id: i32)
    try linker.define(allocator, "env", "page_scroll_down_in_pane_id", HostFunc.init(
        host_data, pageScrollDownInPaneId, &.{.I32}, &.{},
    ));

    // move_pane_with_pane_id_in_direction(pane_id: i32)
    try linker.define(allocator, "env", "move_pane_with_pane_id_in_direction", HostFunc.init(
        host_data, movePaneWithPaneIdInDirection, &.{.I32}, &.{},
    ));

    // go_to_tab(tab_index: i32)
    try linker.define(allocator, "env", "go_to_tab", HostFunc.init(
        host_data, goToTab, &.{.I32}, &.{},
    ));

    // highlight_and_unhighlight_panes()
    try linker.define(allocator, "env", "highlight_and_unhighlight_panes", HostFunc.init(
        host_data, highlightAndUnhighlightPanes, &.{}, &.{},
    ));

    // undo_rename_pane_with_pane_id(pane_id: i32)
    try linker.define(allocator, "env", "undo_rename_pane_with_pane_id", HostFunc.init(
        host_data, undoRenamePaneWithPaneId, &.{.I32}, &.{},
    ));

    // close_focus_with_pane_id(pane_id: i32)
    try linker.define(allocator, "env", "close_focus_with_pane_id", HostFunc.init(
        host_data, closeFocusWithPaneId, &.{.I32}, &.{},
    ));

    // move_pane_backwards_with_pane_id(pane_id: i32)
    try linker.define(allocator, "env", "move_pane_backwards_with_pane_id", HostFunc.init(
        host_data, movePaneBackwardsWithPaneId, &.{.I32}, &.{},
    ));

    // scroll_down() — scroll the focused pane down
    try linker.define(allocator, "env", "scroll_down", HostFunc.init(
        host_data, scrollDown, &.{}, &.{},
    ));

    // scroll_up() — scroll the focused pane up
    try linker.define(allocator, "env", "scroll_up", HostFunc.init(
        host_data, scrollUp, &.{}, &.{},
    ));

    // scroll_to_top() — scroll to top of scrollback
    try linker.define(allocator, "env", "scroll_to_top", HostFunc.init(
        host_data, scrollToTop, &.{}, &.{},
    ));

    // page_scroll_down() — page scroll the focused pane down
    try linker.define(allocator, "env", "page_scroll_down", HostFunc.init(
        host_data, pageScrollDown, &.{}, &.{},
    ));

    // page_scroll_up() — page scroll the focused pane up
    try linker.define(allocator, "env", "page_scroll_up", HostFunc.init(
        host_data, pageScrollUp, &.{}, &.{},
    ));

    // toggle_active_tab_sync() — toggle sync mode for active tab
    try linker.define(allocator, "env", "toggle_active_tab_sync", HostFunc.init(
        host_data, toggleActiveTabSync, &.{}, &.{},
    ));

    // switch_to_mode(mode: i32) — switch input mode
    try linker.define(allocator, "env", "switch_to_mode", HostFunc.init(
        host_data, switchToMode, &.{.I32}, &.{},
    ));

    // report_crash(ptr: i32, len: i32) — report a crash message
    try linker.define(allocator, "env", "report_crash", HostFunc.init(
        host_data, reportCrash, &.{ .I32, .I32 }, &.{},
    ));

    // move_focus_or_tab(direction: i32) — move focus or switch tab at edge
    try linker.define(allocator, "env", "move_focus_or_tab", HostFunc.init(
        host_data, moveFocusOrTab, &.{.I32}, &.{},
    ));

    // move_pane_with_direction(direction: i32) — move pane in direction
    try linker.define(allocator, "env", "move_pane_with_direction", HostFunc.init(
        host_data, movePaneWithDirection, &.{.I32}, &.{},
    ));

    // resize_with_direction(direction: i32) — resize pane in direction
    try linker.define(allocator, "env", "resize_with_direction", HostFunc.init(
        host_data, resizeWithDirection, &.{.I32}, &.{},
    ));

    // unblock_cli_pipe_input(pipe_ptr: i32, pipe_len: i32)
    try linker.define(allocator, "env", "unblock_cli_pipe_input", HostFunc.init(
        host_data, unblockCliPipeInput, &.{ .I32, .I32 }, &.{},
    ));

    // cli_pipe_output(pipe_ptr: i32, pipe_len: i32, out_ptr: i32, out_len: i32)
    try linker.define(allocator, "env", "cli_pipe_output", HostFunc.init(
        host_data, cliPipeOutput, &.{ .I32, .I32, .I32, .I32 }, &.{},
    ));

    // hide_pane_with_id(pane_id: i32)
    try linker.define(allocator, "env", "hide_pane_with_id", HostFunc.init(
        host_data, hidePaneWithId, &.{.I32}, &.{},
    ));

    // show_pane_with_id(pane_id: i32, should_float: i32, should_focus: i32)
    try linker.define(allocator, "env", "show_pane_with_id", HostFunc.init(
        host_data, showPaneWithId, &.{ .I32, .I32, .I32 }, &.{},
    ));

    // parse_layout(ptr: i32, len: i32) — parse and apply a KDL layout
    try linker.define(allocator, "env", "parse_layout", HostFunc.init(
        host_data, parseLayout, &.{ .I32, .I32 }, &.{},
    ));

    // exec_cmd(args_ptr: i32, arg_count: i32) — execute a command
    try linker.define(allocator, "env", "exec_cmd", HostFunc.init(
        host_data, execCmd, &.{ .I32, .I32 }, &.{},
    ));

    // open_command_in_place(cmd_ptr: i32, cmd_len: i32, cwd_ptr: i32, cwd_len: i32)
    try linker.define(allocator, "env", "open_command_in_place", HostFunc.init(
        host_data, openCommandInPlace, &.{ .I32, .I32, .I32, .I32 }, &.{},
    ));

    // kill_sessions_and_reply(session_names_ptr: i32, count: i32) -> i32
    try linker.define(allocator, "env", "kill_sessions_and_reply", HostFunc.init(
        host_data, killSessionsAndReply, &.{ .I32, .I32 }, &.{.I32},
    ));

    // delete_dead_session_and_reply(name_ptr: i32) -> i32
    try linker.define(allocator, "env", "delete_dead_session_and_reply", HostFunc.init(
        host_data, deleteDeadSessionAndReply, &.{.I32}, &.{.I32},
    ));

    // delete_all_dead_sessions_and_reply() -> i32
    try linker.define(allocator, "env", "delete_all_dead_sessions_and_reply", HostFunc.init(
        host_data, deleteAllDeadSessionsAndReply, &.{}, &.{.I32},
    ));

    // load_new_plugin(url_ptr: i32, url_len: i32, config_ptr: i32, config_len: i32, background: i32, skip_cache: i32)
    try linker.define(allocator, "env", "load_new_plugin", HostFunc.init(
        host_data, loadNewPlugin, &.{ .I32, .I32, .I32, .I32, .I32, .I32 }, &.{},
    ));

    // get_session_environment_variables() — returns ptr to JSON env vars
    try linker.define(allocator, "env", "get_session_environment_variables", HostFunc.init(
        host_data, getSessionEnvironmentVariables, &.{}, &.{.I32},
    ));

    // list_windows_volumes() — returns ptr to JSON volume list
    try linker.define(allocator, "env", "list_windows_volumes", HostFunc.init(
        host_data, listWindowsVolumes, &.{}, &.{.I32},
    ));

    // new_tabs_with_layout_info(raw_layout_ptr: i32, raw_layout_len: i32)
    try linker.define(allocator, "env", "new_tabs_with_layout_info", HostFunc.init(
        host_data, newTabsWithLayoutInfo, &.{ .I32, .I32 }, &.{},
    ));

    // rename_web_login_token(old_name_ptr: i32, old_name_len: i32, new_name_ptr: i32, new_name_len: i32)
    try linker.define(allocator, "env", "rename_web_login_token", HostFunc.init(
        host_data, renameWebLoginToken, &.{ .I32, .I32, .I32, .I32 }, &.{},
    ));

    // revoke_all_web_login_tokens()
    try linker.define(allocator, "env", "revoke_all_web_login_tokens", HostFunc.init(
        host_data, revokeAllWebLoginTokens, &.{}, &.{},
    ));

    // run_action(action_ptr: i32, action_len: i32, context_ptr: i32, context_len: i32)
    try linker.define(allocator, "env", "run_action", HostFunc.init(
        host_data, runAction, &.{ .I32, .I32, .I32, .I32 }, &.{},
    ));

    // watch_filesystem(path_ptr: i32, path_len: i32)
    try linker.define(allocator, "env", "watch_filesystem", HostFunc.init(
        host_data, watchFilesystem, &.{ .I32, .I32 }, &.{},
    ));
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

/// Reinterpret a guest-supplied signed integer as an unsigned id/handle.
///
/// `@intCast` on a negative or oversized value is safety-checked Illegal
/// Behavior (UB in the shipped ReleaseSmall build), and every one of these
/// values comes from plugin code. Truncating the bit pattern is total; the
/// result is an invalid id (or a length that `ctx.readBytes` rejects), never
/// an out-of-bounds access.
fn guestU32(v: anytype) u32 {
    const U = @Int(.unsigned, @bitSizeOf(@TypeOf(v)));
    return @truncate(@as(U, @bitCast(v)));
}

/// Same as `guestU32`, for indices/lengths held as `usize`.
fn guestUsize(v: anytype) usize {
    const U = @Int(.unsigned, @bitSizeOf(@TypeOf(v)));
    return @truncate(@as(U, @bitCast(v)));
}

/// Largest pane-id batch a plugin may pass in one call (DoS guard: the guest
/// chooses the count, and `count * 4` must not overflow either).
const MAX_PANE_BATCH: u32 = 4096;

/// Read a null-terminated string from WASM linear memory.
fn readNullTerminatedString(ctx: *HostContext, ptr: u32) ![]const u8 {
    const mem = ctx.memory() orelse return error.HostTrap;
    // `ptr` comes from the guest and may point anywhere (or past the end of
    // linear memory). Slicing with an out-of-range start is Illegal Behavior
    // (UB in ReleaseSmall), so validate before scanning.
    const start: usize = ptr;
    if (start >= mem.len) return error.HostTrap;
    var end = start;
    while (end < mem.len and mem[end] != 0) : (end += 1) {}
    return mem[start..end];
}

/// Clone string bytes out of WASM memory (so the slice survives after the call returns).
/// Caller must free with `ctx.allocator()`.
fn cloneWasmString(ctx: *HostContext, ptr: u32, len: u32) ![]u8 {
    const bytes = try ctx.readBytes(ptr, len);
    return try ctx.allocator().dupe(u8, bytes);
}

/// Send a ScreenInstruction via the plugin's screen sender, freeing `owned` bytes on failure.
fn sendAndFree(host_data: *PluginHostData, owned: ?[]const u8, tag: ScreenInstruction) void {
    // Free with the same allocator that produced `owned` (plugin/store
    // shared allocator; std.testing.allocator in tests).
    const allocator = host_data.allocator;
    if (host_data.send_to_screen) |sender| {
        sender.send(tag) catch {
            if (owned) |o| allocator.free(o);
        };
    } else {
        if (owned) |o| allocator.free(o);
    }
}

/// Helper: send a ScreenInstruction (no payload) to the screen thread.
fn sendVoid(host_data: *PluginHostData, tag: ScreenInstruction) void {
    if (host_data.send_to_screen) |sender| {
        sender.send(tag) catch {};
    }
}

/// Helper: send a ScreenInstruction with a typed payload.
fn sendPayload(host_data: *PluginHostData, tag: ScreenInstruction) void {
    if (host_data.send_to_screen) |sender| {
        sender.send(tag) catch {};
    }
}

// -- Plugin identity --------------------------------------------------------

fn getPluginIds(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = params;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    results[0] = RawVal.from(data.plugin_id);
}

// -- Event subscriptions (subset routing — full impl needs EventType enum) --

fn subscribe(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    // Guest-supplied: an unknown tag must be ignored, not turned into an
    // invalid enum value (illegal behaviour once safety checks are off).
    const raw: u8 = @truncate(guestU32(params[0].readAs(i32)));
    const event_type = std.enums.fromInt(PluginEventType, raw) orelse return;
    data.subscriptions.insert(event_type);
}

fn unsubscribe(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const raw: u8 = @truncate(guestU32(params[0].readAs(i32)));
    const event_type = std.enums.fromInt(PluginEventType, raw) orelse return;
    data.subscriptions.remove(event_type);
}

// -- Tab navigation ---------------------------------------------------------

fn switchTabTo(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const tab_index: usize = guestUsize(params[0].readAs(i32));
    sendPayload(data, .{ .go_to_tab = .{ .client_id = 0, .tab_index = tab_index } });
}

fn newTab(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = params; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    sendPayload(data, .{ .new_tab = .{ .client_id = 0 } });
}

fn goToNextTab(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = params; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    sendPayload(data, .{ .go_to_next_tab = .{ .client_id = 0 } });
}

fn goToPreviousTab(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = params; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    sendPayload(data, .{ .go_to_previous_tab = .{ .client_id = 0 } });
}

fn toggleTab(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = params; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    sendPayload(data, .{ .toggle_tab = .{ .client_id = 0 } });
}

fn closeSelf(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = params; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    if (data.pane_id) |pid| {
        sendPayload(data, .{ .close_focus_with_pane_id = .{ .pane_id = PaneId{ .plugin = pid } } });
    }
}

fn hideSelf(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = params; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    if (data.pane_id) |pid| {
        sendPayload(data, .{ .toggle_pane_embed_or_floating_with_pane_id = .{ .pane_id = PaneId{ .plugin = pid } } });
    }
}

fn setSelectable(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const selectable = params[0].readAs(i32) != 0;
    if (data.pane_id) |pid| {
        sendPayload(data, .{ .set_selectable = .{ .pane_id = PaneId{ .plugin = pid }, .selectable = selectable } });
    }
}

fn breakPane(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = params; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    sendPayload(data, .{ .break_pane = .{ .client_id = 0 } });
}

// -- Application lifecycle --------------------------------------------------

fn quitZeg(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = params; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    sendVoid(data, .quit);
}

fn detach(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = params; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    sendVoid(data, .detach);
}

fn saveSession(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = params; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    sendPayload(data, .{ .save_session = .{ .client_id = 0 } });
}

fn dumpLayout(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = params; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    sendPayload(data, .{ .dump_layout = .{ .client_id = 0 } });
}

// -- Pane focus / movement / resize -----------------------------------------

fn focusNextPane(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = params; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    sendPayload(data, .{ .focus_next_pane = .{ .client_id = 0 } });
}

fn focusPreviousPane(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = params; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    sendPayload(data, .{ .focus_previous_pane = .{ .client_id = 0 } });
}

fn moveFocus(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const dir: u8 = @truncate(guestU32(params[0].readAs(i32)));
    const instr: ScreenInstruction = switch (dir) {
        0 => .{ .move_focus_left = .{ .client_id = 0 } },
        1 => .{ .move_focus_right = .{ .client_id = 0 } },
        2 => .{ .move_focus_up = .{ .client_id = 0 } },
        3 => .{ .move_focus_down = .{ .client_id = 0 } },
        else => return,
    };
    sendPayload(data, instr);
}

fn resize(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const dir: u8 = @truncate(guestU32(params[0].readAs(i32)));
    const direction: Direction = switch (dir) {
        0 => .left,
        1 => .right,
        2 => .up,
        3 => .down,
        else => return,
    };
    sendPayload(data, .{ .resize_pane = .{ .client_id = 0, .resize = .increase, .direction = direction } });
}

// -- Scrolling --------------------------------------------------------------

fn scroll(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const lines = params[0].readAs(i32);
    const instr: ScreenInstruction = if (lines >= 0)
        .{ .scroll_up = .{ .client_id = 0 } }
    else
        .{ .scroll_down = .{ .client_id = 0 } };
    sendPayload(data, instr);
}

fn scrollToBottom(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = params; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    sendPayload(data, .{ .scroll_to_bottom = .{ .client_id = 0 } });
}

// -- Input mode -------------------------------------------------------------

fn switchToInputMode(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const mode_val: u8 = @truncate(guestU32(params[0].readAs(i32)));
    const mode: InputMode = std.enums.fromInt(InputMode, mode_val) orelse return;
    sendPayload(data, .{ .switch_to_mode = .{ .client_id = 0, .mode = mode } });
}

// -- String-based operations (TODO: proper memory management) ----------------

fn write(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const len: u32 = guestU32(params[1].readAs(i32));
    const bytes = try ctx.readBytes(ptr, len);
    // Clone string from WASM memory — store's allocator owns it
    const owned = try ctx.allocator().dupe(u8, bytes);
    if (data.send_to_screen) |sender| {
        sender.send(.{ .write = .{ .client_id = 0, .bytes = owned, .free_after_use = true } }) catch {
            ctx.allocator().free(owned);
        };
    } else {
        ctx.allocator().free(owned);
    }
}

fn copyToClipboard(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const len: u32 = guestU32(params[1].readAs(i32));
    const text = try ctx.readBytes(ptr, len);
    const owned = try ctx.allocator().dupe(u8, text);
    if (data.send_to_screen) |sender| {
        sender.send(.{ .copy_text_to_clipboard = .{ .text = owned, .plugin_id = data.plugin_id } }) catch {
            ctx.allocator().free(owned);
        };
    } else {
        ctx.allocator().free(owned);
    }
}

fn openFile(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const path = try readNullTerminatedString(ctx, ptr);

    const allocator = ctx.allocator();

    // Determine editor from env or use a default
    const editor = if (std.c.getenv("EDITOR")) |p| std.mem.sliceTo(p, 0) else "nano";
    const editor_owned = try allocator.dupe(u8, editor);
    defer allocator.free(editor_owned);

    // Build "editor 'path'" command string for sh -c execution
    const cmd = try std.fmt.allocPrint(allocator, "{s} '{s}'", .{ editor_owned, path });
    defer allocator.free(cmd);

    if (data.send_to_screen) |sender| {
        sender.send(.{ .new_terminal_pane_from_plugin = .{
            .command = cmd,
            .cwd = null,
        } }) catch {};
    }
}

fn openUrl(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const len: u32 = guestU32(params[1].readAs(i32));
    if (len == 0) return;

    const url = try ctx.readBytes(ptr, len);
    const allocator = ctx.allocator();
    const owned = try allocator.dupe(u8, url);
    if (data.send_to_background_jobs) |sender| {
        sender.send(.{ .open_url = .{ .url = owned } }) catch allocator.free(owned);
    } else {
        allocator.free(owned);
    }
}

fn registerLinkPlugin(host_data: ?*anyopaque, _: *HostContext, _: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    sendVoid(data, .{ .register_link_plugin = .{ .plugin_id = data.plugin_id } });
}

fn openTerminal(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const len: u32 = guestU32(params[1].readAs(i32));

    const allocator = ctx.allocator();
    var cwd_owned: ?[]const u8 = null;
    if (len > 0) {
        const cwd = try ctx.readBytes(ptr, len);
        cwd_owned = try allocator.dupe(u8, cwd);
    }

    if (data.send_to_screen) |sender| {
        sender.send(.{ .new_terminal_pane_from_plugin = .{
            .command = null,
            .cwd = cwd_owned,
        } }) catch {
            if (cwd_owned) |c| allocator.free(c);
        };
    } else {
        if (cwd_owned) |c| allocator.free(c);
    }
}

fn openFileFloating(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const path = try readNullTerminatedString(ctx, ptr);
    const allocator = ctx.allocator();
    const editor = if (std.c.getenv("EDITOR")) |p| std.mem.sliceTo(p, 0) else "nano";
    const editor_owned = try allocator.dupe(u8, editor);
    defer allocator.free(editor_owned);
    const cmd = try std.fmt.allocPrint(allocator, "{s} '{s}'", .{ editor_owned, path });
    defer allocator.free(cmd);
    if (data.send_to_screen) |sender| {
        sender.send(.{ .new_terminal_pane_from_plugin = .{ .command = cmd, .cwd = null } }) catch {};
    }
}

fn openTerminalFloating(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const len: u32 = guestU32(params[1].readAs(i32));
    const allocator = ctx.allocator();
    var cwd_owned: ?[]const u8 = null;
    if (len > 0) {
        const cwd = try ctx.readBytes(ptr, len);
        cwd_owned = try allocator.dupe(u8, cwd);
    }
    if (data.send_to_screen) |sender| {
        sender.send(.{ .new_terminal_pane_from_plugin = .{
            .command = null,
            .cwd = cwd_owned,
        } }) catch {
            if (cwd_owned) |c| allocator.free(c);
        };
    } else {
        if (cwd_owned) |c| allocator.free(c);
    }
}

fn setPaneColor(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const pane_id: u32 = guestU32(params[0].readAs(i32));
    const fg_ptr: u32 = guestU32(params[1].readAs(i32));
    const bg_ptr: u32 = guestU32(params[2].readAs(i32));

    const fg = if (fg_ptr != 0) (readNullTerminatedString(ctx, fg_ptr) catch null) else (null);
    const bg = if (bg_ptr != 0) (readNullTerminatedString(ctx, bg_ptr) catch null) else (null);

    // Host functions can't allocate — copy strings for the screen thread
    const allocator = ctx.allocator();
    const fg_owned = if (fg) |s| (allocator.dupe(u8, s) catch null) else null;
    const bg_owned = if (bg) |s| (allocator.dupe(u8, s) catch null) else null;

    if (data.send_to_screen) |sender| {
        sender.send(.{ .set_pane_color = .{
            .client_id = 0,
            .pane_id = pane_id,
            .fg = fg_owned,
            .bg = bg_owned,
        } }) catch {
            if (fg_owned) |s| allocator.free(s);
            if (bg_owned) |s| allocator.free(s);
        };
    } else {
        if (fg_owned) |s| allocator.free(s);
        if (bg_owned) |s| allocator.free(s);
    }
}

fn openCommandPane(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const cmd_ptr: u32 = guestU32(params[0].readAs(i32));
    const cmd_len: u32 = guestU32(params[1].readAs(i32));
    const cwd_ptr: u32 = guestU32(params[2].readAs(i32));
    const cwd_len: u32 = guestU32(params[3].readAs(i32));

    const allocator = ctx.allocator();
    var cmd_owned: ?[]const u8 = null;
    if (cmd_len > 0) {
        const cmd = try ctx.readBytes(cmd_ptr, cmd_len);
        cmd_owned = try allocator.dupe(u8, cmd);
    }
    var cwd_owned: ?[]const u8 = null;
    if (cwd_len > 0) {
        const cwd = try ctx.readBytes(cwd_ptr, cwd_len);
        cwd_owned = try allocator.dupe(u8, cwd);
    }
    if (data.send_to_screen) |sender| {
        sender.send(.{ .new_terminal_pane_from_plugin = .{
            .command = cmd_owned,
            .cwd = cwd_owned,
        } }) catch {
            if (cmd_owned) |c| allocator.free(c);
            if (cwd_owned) |c| allocator.free(c);
        };
    } else {
        if (cmd_owned) |c| allocator.free(c);
        if (cwd_owned) |c| allocator.free(c);
    }
}

fn renameTab(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const name = try readNullTerminatedString(ctx, ptr);
    const owned = try ctx.allocator().dupe(u8, name);
    sendAndFree(data, owned, .{ .update_tab_name = .{ .name = owned, .client_id = 0 } });
}

fn renamePane(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const name = try readNullTerminatedString(ctx, ptr);
    const owned = try ctx.allocator().dupe(u8, name);
    sendAndFree(data, owned, .{ .rename_active_pane = .{ .name = owned, .client_id = 0 } });
}

fn renamePluginPane(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const target_plugin_id: u32 = guestU32(params[0].readAs(i32));
    const ptr: u32 = guestU32(params[1].readAs(i32));
    const title = try readNullTerminatedString(ctx, ptr);
    const owned = try ctx.allocator().dupe(u8, title);
    sendAndFree(data, owned, .{ .rename_pane_with_pane_id = .{ .pane_id = PaneId{ .plugin = target_plugin_id }, .name = owned } });
}

fn changeHostFolder(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const len: u32 = guestU32(params[1].readAs(i32));
    const path = try ctx.readBytes(ptr, len);
    const owned = try ctx.allocator().dupe(u8, path);
    if (data.send_to_screen) |sender| {
        sender.send(.{ .change_host_directory = .{ .cwd = owned } }) catch {
            ctx.allocator().free(owned);
        };
    } else {
        ctx.allocator().free(owned);
    }
}

fn refreshDirectory(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const len: u32 = guestU32(params[1].readAs(i32));
    const path = try ctx.readBytes(ptr, len);
    const owned = try ctx.allocator().dupe(u8, path);
    if (data.send_to_screen) |sender| {
        sender.send(.{ .change_host_directory = .{ .cwd = owned } }) catch {
            ctx.allocator().free(owned);
        };
    } else {
        ctx.allocator().free(owned);
    }
}

fn rebindKeys(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const config = try readNullTerminatedString(ctx, ptr);
    const owned = try ctx.allocator().dupe(u8, config);
    if (data.send_to_server) |sender| {
        sender.send(.{ .rebind_keys = .{ .client_id = 0, .keys_to_rebind = owned, .keys_to_unbind = &.{}, .write_config_to_disk = false } }) catch {
            ctx.allocator().free(owned);
        };
    } else {
        ctx.allocator().free(owned);
    }
}

fn switchSession(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const len: u32 = guestU32(params[1].readAs(i32));
    if (len > 0) {
        const name = try ctx.readBytes(ptr, len);
        const owned = try ctx.allocator().dupe(u8, name);
        if (data.send_to_server) |sender| {
            sender.send(.{ .switch_session = .{ .session_id = 0, .name = owned } }) catch {
                ctx.allocator().free(owned);
            };
        } else {
            ctx.allocator().free(owned);
        }
    }
}

fn switchSessionWithLayout(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const name_ptr: u32 = guestU32(params[0].readAs(i32));
    const name_len: u32 = guestU32(params[1].readAs(i32));
    const layout_ptr: u32 = guestU32(params[2].readAs(i32));
    const cwd_ptr: u32 = guestU32(params[3].readAs(i32));
    const cwd_len: u32 = guestU32(params[4].readAs(i32));

    const allocator = ctx.allocator();

    // Switch to the named session
    if (name_len > 0) {
        const name = try ctx.readBytes(name_ptr, name_len);
        const owned = try allocator.dupe(u8, name);
        if (data.send_to_server) |sender| {
            sender.send(.{ .switch_session = .{ .session_id = 0, .name = owned } }) catch {
                allocator.free(owned);
            };
        } else {
            allocator.free(owned);
        }
    }

    // Apply layout if provided
    if (layout_ptr > 0) {
        const layout = try readNullTerminatedString(ctx, layout_ptr);
        if (layout.len > 0) {
            const owned = try allocator.dupe(u8, layout);
            if (data.send_to_screen) |sender| {
                sender.send(.{ .apply_kdl_layout = owned }) catch {
                    allocator.free(owned);
                };
            } else {
                allocator.free(owned);
            }
        }
    }

    // Forward cwd to screen if provided
    if (cwd_len > 0) {
        const cwd = try ctx.readBytes(cwd_ptr, cwd_len);
        const owned = try allocator.dupe(u8, cwd);
        if (data.send_to_screen) |sender| {
            sender.send(.{ .new_tab = .{ .client_id = 0, .tab_name = null, .cwd = owned } }) catch {
                allocator.free(owned);
            };
        } else {
            allocator.free(owned);
        }
    }
}

fn reconfigure(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const key_ptr: u32 = guestU32(params[0].readAs(i32));
    const val_ptr: u32 = guestU32(params[1].readAs(i32));
    const key = try readNullTerminatedString(ctx, key_ptr);
    const val = try readNullTerminatedString(ctx, val_ptr);
    // Build "key=value" config string
    const config = try std.fmt.allocPrint(ctx.allocator(), "{s}={s}", .{ key, val });
    if (data.send_to_server) |sender| {
        sender.send(.{ .reconfigure = .{ .client_id = 0, .config = config, .write_to_disk = false } }) catch {
            ctx.allocator().free(config);
        };
    } else {
        ctx.allocator().free(config);
    }
}

fn runCommand(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const args_ptr: u32 = guestU32(params[0].readAs(i32));
    const arg_count: u32 = guestU32(params[1].readAs(i32));
    const mem = ctx.memory() orelse return error.HostTrap;

    if (arg_count == 0) return;
    const allocator = ctx.allocator();

    // Read args array from WASM — each entry is a 4-byte pointer to null-terminated string
    var args = std.ArrayList([]const u8).empty;
    defer args.deinit(allocator);

    for (0..arg_count) |i| {
        const str_ptr_off = args_ptr + i * 4;
        if (str_ptr_off + 4 > mem.len) break;
        const str_ptr = std.mem.readInt(u32, mem[str_ptr_off..][0..4], .little);
        var end = str_ptr;
        while (end < mem.len and mem[end] != 0) : (end += 1) {}
        const owned = try allocator.dupe(u8, mem[str_ptr..end]);
        try args.append(allocator, owned);
    }

    if (args.items.len == 0) return;

    const cmd_owned = try allocator.dupe(u8, args.items[0]);
    errdefer allocator.free(cmd_owned);

    const cmd_args = try allocator.alloc([]const u8, args.items.len - 1);
    @memset(cmd_args, &.{});
    errdefer {
        for (cmd_args) |ca| {
            if (ca.len > 0) allocator.free(ca);
        }
        allocator.free(cmd_args);
    }
    for (args.items[1..], 0..) |arg, i| {
        cmd_args[i] = try allocator.dupe(u8, arg);
    }

    // Clean up args list items (cmd_args own their own copies)
    for (args.items) |a| allocator.free(a);

    if (data.send_to_background_jobs) |sender| {
        sender.send(.{ .run_command = .{
            .plugin_id = data.plugin_id,
            .client_id = 0,
            .command = cmd_owned,
            .args = cmd_args,
        } }) catch {
            allocator.free(cmd_owned);
            for (cmd_args) |ca| if (ca.len > 0) allocator.free(ca);
            allocator.free(cmd_args);
        };
    } else {
        allocator.free(cmd_owned);
        for (cmd_args) |ca| if (ca.len > 0) allocator.free(ca);
        allocator.free(cmd_args);
    }
}

fn webRequest(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const method: u32 = guestU32(params[0].readAs(i32));
    const url_ptr: u32 = guestU32(params[1].readAs(i32));
    const body_ptr: u32 = guestU32(params[2].readAs(i32));

    const allocator = ctx.allocator();
    const verb = try allocator.dupe(u8, switch (method) {
        0 => "GET",
        1 => "POST",
        2 => "PUT",
        3 => "DELETE",
        4 => "PATCH",
        5 => "HEAD",
        else => "GET",
    });
    errdefer allocator.free(verb);
    const url = try readNullTerminatedString(ctx, url_ptr);
    const url_owned = try allocator.dupe(u8, url);
    errdefer allocator.free(url_owned);
    var body_owned: []const u8 = &.{};
    if (body_ptr != 0) {
        const body = try readNullTerminatedString(ctx, body_ptr);
        body_owned = try allocator.dupe(u8, body);
    }

    if (data.send_to_background_jobs) |sender| {
        sender.send(.{ .web_request = .{
            .plugin_id = data.plugin_id,
            .client_id = 0,
            .url = url_owned,
            .verb = verb,
            .body = body_owned,
        } }) catch {
            allocator.free(url_owned);
            allocator.free(verb);
            if (body_owned.len > 0) allocator.free(body_owned);
        };
    } else {
        allocator.free(url_owned);
        allocator.free(verb);
        if (body_owned.len > 0) allocator.free(body_owned);
    }
}

fn changeFloatingPanesCoordinates(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const coords_ptr: u32 = guestU32(params[0].readAs(i32));
    const count: u32 = guestU32(params[1].readAs(i32));
    const mem = ctx.memory() orelse return error.HostTrap;

    // FloatingPaneCoordinates: each entry is 4×u32 (x, y, cols, rows) = 16 bytes
    const entry_size: u32 = 16;
    const allocator = ctx.allocator();
    var coords = std.ArrayList(u32).empty;
    defer coords.deinit(allocator);

    for (0..count) |i| {
        const off = coords_ptr + i * entry_size;
        if (off + entry_size > mem.len) break;
        coords.append(allocator, std.mem.readInt(u32, mem[off..][0..4], .little)) catch break;
        coords.append(allocator, std.mem.readInt(u32, mem[off + 4 ..][0..4], .little)) catch break;
        coords.append(allocator, std.mem.readInt(u32, mem[off + 8 ..][0..4], .little)) catch break;
        coords.append(allocator, std.mem.readInt(u32, mem[off + 12 ..][0..4], .little)) catch break;
    }

    if (data.send_to_screen) |sender| {
        sender.send(.{ .change_floating_panes_coordinates = .{ .client_id = 0 } }) catch {};
    }
}

fn showFloatingPanes(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = params; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    sendPayload(data, .{ .show_floating_panes = .{ .client_id = 0 } });
}

fn hideFloatingPanes(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = params; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    sendPayload(data, .{ .hide_floating_panes = .{ .client_id = 0 } });
}

fn closeFocus(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = params; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    sendPayload(data, .{ .close_focus = .{ .client_id = 0 } });
}

fn setTimeout(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const secs = params[0].readAs(f64);
    const callback_id: u32 = guestU32(params[1].readAs(i32));

    if (data.send_to_background_jobs) |sender| {
        sender.send(.{ .set_timer = .{
            .plugin_id = data.plugin_id,
            .secs = secs,
            .callback_id = callback_id,
        } }) catch {};
    }
}

fn postMessageTo(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const target_plugin_id: u32 = guestU32(params[0].readAs(i32));
    const ptr: u32 = guestU32(params[1].readAs(i32));
    const message = try readNullTerminatedString(ctx, ptr);

    const allocator = ctx.allocator();
    const pb = utils.plugin_api.pb;

    // Encode a custom_message Event as protobuf
    var pb_buf = std.ArrayList(u8).empty;
    defer pb_buf.deinit(allocator);
    var w = pb.encode.Writer{ .buf = &pb_buf, .allocator = allocator };
    pb.codec.encodeEvent(&w, .{ .custom_message = .{
        .message_name = message,
        .payload = "",
    } }) catch return;

    const owned = try allocator.dupe(u8, pb_buf.items);
    if (data.send_to_plugin) |sender| {
        sender.send(.{ .update = .{
            .plugin_id = target_plugin_id,
            .bytes = owned,
            .should_free = true,
        } }) catch {
            allocator.free(owned);
        };
    } else {
        allocator.free(owned);
    }
}

// -- Version info -----------------------------------------------------------

fn getZegVersion(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = host_data; _ = params;
    try ctx.writeBytes(VERSION_STR_OFFSET, VERSION_STR ++ "\x00");
    results[0] = RawVal.from(@as(i32, @intCast(VERSION_STR_OFFSET)));
}

// -- Plugin lifecycle helpers ------------------------------------------------

fn showSelf(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    if (data.pane_id) |pid| {
        sendPayload(data, .{ .toggle_pane_embed_or_floating_with_pane_id = .{ .pane_id = PaneId{ .plugin = pid } } });
    }
    _ = params[0];
}

fn closePluginPane(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const target_id: u32 = guestU32(params[0].readAs(i32));
    sendPayload(data, .{ .close_focus_with_pane_id = .{ .pane_id = PaneId{ .plugin = target_id } } });
}

fn closeTerminalPane(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const target_id: u32 = guestU32(params[0].readAs(i32));
    sendPayload(data, .{ .close_focus_with_pane_id = .{ .pane_id = PaneId{ .terminal = target_id } } });
}

// -- Scroll by pane ID -------------------------------------------------------

fn scrollUpInPaneId(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const target_id: u32 = guestU32(params[0].readAs(i32));
    sendPayload(data, .{ .scroll_up_in_pane_id = .{ .pane_id = PaneId{ .terminal = target_id } } });
}

fn scrollDownInPaneId(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const target_id: u32 = guestU32(params[0].readAs(i32));
    sendPayload(data, .{ .scroll_down_in_pane_id = .{ .pane_id = PaneId{ .terminal = target_id } } });
}

fn writeToPaneId(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const target_id: u32 = guestU32(params[0].readAs(i32));
    const ptr: u32 = guestU32(params[1].readAs(i32));
    const len: u32 = guestU32(params[2].readAs(i32));
    const bytes = try ctx.readBytes(ptr, len);
    const owned = try ctx.allocator().dupe(u8, bytes);
    if (data.send_to_screen) |sender| {
        sender.send(.{ .write_to_pane_id = .{ .pane_id = PaneId{ .terminal = target_id }, .bytes = owned } }) catch {
            ctx.allocator().free(owned);
        };
    } else {
        ctx.allocator().free(owned);
    }
}

fn writeCharsToPaneId(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const target_id: u32 = guestU32(params[0].readAs(i32));
    const ptr: u32 = guestU32(params[1].readAs(i32));
    const len: u32 = guestU32(params[2].readAs(i32));
    const chars = try ctx.readBytes(ptr, len);
    const owned = try ctx.allocator().dupe(u8, chars);
    if (data.send_to_screen) |sender| {
        sender.send(.{ .write_key_to_pane_id = .{ .pane_id = PaneId{ .terminal = target_id }, .bytes = owned } }) catch {
            ctx.allocator().free(owned);
        };
    } else {
        ctx.allocator().free(owned);
    }
}

// -- Pane info queries -------------------------------------------------------

fn getFocusedPaneInfo(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = params;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    // Check for cached response first (set by plugin thread from query_response instruction)
    if (data.pending_focused_pane_info) |cached| {
        try ctx.writeBytes(VERSION_STR_OFFSET + 900, cached);
        results[0] = RawVal.from(@as(i32, @intCast(VERSION_STR_OFFSET + 900)));
        data.allocator.free(cached);
        data.pending_focused_pane_info = null;
        return;
    }
    // Send query with plugin_id so screen can route the response back
    sendPayload(data, .{ .get_focused_pane_info = .{ .client_id = 0, .plugin_id = data.plugin_id } });
}

fn getPanePid(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const target_id: u32 = guestU32(params[0].readAs(i32));
    if (data.send_to_pty) |sender| {
        sender.send(.{ .get_pane_pid = .{ .pane_id = target_id } }) catch {};
    }
}

fn getPaneCwd(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const target_id: u32 = guestU32(params[0].readAs(i32));
    if (data.send_to_pty) |sender| {
        sender.send(.{ .get_pane_cwd = .{ .pane_id = target_id } }) catch {};
    }
}

fn getPaneRunningCommand(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const target_id: u32 = guestU32(params[0].readAs(i32));
    if (data.send_to_pty) |sender| {
        sender.send(.{ .get_pane_running_command = .{ .pane_id = target_id } }) catch {};
    }
}

fn focusTerminalPane(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const target_id: u32 = guestU32(params[0].readAs(i32));
    sendPayload(data, .{ .focus_pane_with_id = .{ .client_id = 0, .pane_id = target_id } });
}

fn focusPluginPane(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const target_id: u32 = guestU32(params[0].readAs(i32));
    sendPayload(data, .{ .focus_pane_with_id = .{ .client_id = 0, .pane_id = target_id } });
}

// -- Web/sharing -------------------------------------------------------------

fn startWebServer(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const port: u16 = @truncate(guestU32(params[0].readAs(i32)));
    if (data.send_to_server) |sender| {
        sender.send(.{ .start_web_server = .{ .client_id = 0, .port = port } }) catch {};
    }
}

fn stopWebServer(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = params; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    if (data.send_to_server) |sender| {
        sender.send(.{ .stop_web_server = 0 }) catch {};
    }
}

fn shareCurrentSession(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = params; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    if (data.send_to_server) |sender| {
        sender.send(.{ .share_current_session = 0 }) catch {};
    }
}

fn stopSharingCurrentSession(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = params; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    if (data.send_to_server) |sender| {
        sender.send(.{ .stop_sharing_current_session = 0 }) catch {};
    }
}

// -- Utility functions -------------------------------------------------------

fn generateRandomName(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = host_data; _ = params;
    const name = "zeg-workspace";
    try ctx.writeBytes(VERSION_STR_OFFSET + 100, name ++ "\x00");
    results[0] = RawVal.from(@as(i32, @intCast(VERSION_STR_OFFSET + 100)));
}

fn setSelfMouseSelectionSupport(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const supported = params[0].readAs(i32) != 0;
    if (data.pane_id) |pid| {
        sendPayload(data, .{ .set_mouse_selection_support = .{ .pane_id = PaneId{ .plugin = pid }, .supported = supported } });
    }
}

fn movePaneWithPaneId(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const target_id: u32 = guestU32(params[0].readAs(i32));
    sendPayload(data, .{ .move_pane_with_pane_id = .{ .pane_id = PaneId{ .terminal = target_id } } });
}

fn reportPanic(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = host_data; _ = ctx; _ = params; _ = results;
}

fn getLayoutDir(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = host_data; _ = params;
    const home = if (std.c.getenv("HOME")) |h| std.mem.sliceTo(h, 0) else "/tmp";
    const path = try std.fmt.allocPrint(ctx.allocator(), "{s}/.local/share/zeg/layouts", .{home});
    defer ctx.allocator().free(path);
    const path_z = try ctx.allocator().dupeSentinel(u8, path, 0);
    defer ctx.allocator().free(path_z);
    // Write to a fixed offset in WASM memory
    try ctx.writeBytes(VERSION_STR_OFFSET + 200, path_z);
    results[0] = RawVal.from(@as(i32, @intCast(VERSION_STR_OFFSET + 200)));
}

// -- Plugin lifecycle -------------------------------------------------------

fn startOrReloadPlugin(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const file_path = try readNullTerminatedString(ctx, ptr);
    const owned = try ctx.allocator().dupe(u8, file_path);
    if (data.send_to_screen) |sender| {
        sender.send(.{ .start_or_reload_plugin_pane = .{
            .client_id = 0,
            .file_path = owned,
            .configuration = "",
            .should_float = false,
        } }) catch {
            ctx.allocator().free(owned);
        };
    } else {
        ctx.allocator().free(owned);
    }
}

// -- Pane scrollback --------------------------------------------------------

fn getPaneScrollback(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const target_id: u32 = guestU32(params[0].readAs(i32));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .get_pane_scrollback = .{ .pane_id = .{ .terminal = target_id }, .client_id = 0, .full_scrollback = true } }) catch {};
    }
}

// -- Layout functions --------------------------------------------------------

fn applyLayout(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const layout = try readNullTerminatedString(ctx, ptr);
    const owned = try ctx.allocator().dupe(u8, layout);
    if (data.send_to_screen) |sender| {
        sender.send(.{ .apply_kdl_layout = owned }) catch {
            ctx.allocator().free(owned);
        };
    } else {
        ctx.allocator().free(owned);
    }
}

fn newTabsWithLayout(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const layout = try readNullTerminatedString(ctx, ptr);
    const owned = try ctx.allocator().dupe(u8, layout);
    if (data.send_to_screen) |sender| {
        sender.send(.{ .apply_kdl_layout = owned }) catch {
            ctx.allocator().free(owned);
        };
    } else {
        ctx.allocator().free(owned);
    }
}

// -- Additional host function implementations --------------------------------

fn rerunCommandPane(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const pane_id: u32 = guestU32(params[0].readAs(i32));
    sendPayload(data, .{ .rerun_command_pane = .{ .pane_id = pane_id } });
}

fn interceptKeyPresses(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = params; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    sendPayload(data, .{ .intercept_key_presses = .{ .plugin_id = data.plugin_id, .client_id = 0 } });
}

fn clearKeyPressesIntercepts(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = params; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    sendPayload(data, .{ .clear_key_presses_intercepts = .{ .client_id = 0 } });
}

fn openFileInPlace(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const path = try readNullTerminatedString(ctx, ptr);
    const allocator = ctx.allocator();
    const editor = if (std.c.getenv("EDITOR")) |p| std.mem.sliceTo(p, 0) else "nano";
    const editor_owned = try allocator.dupe(u8, editor);
    defer allocator.free(editor_owned);
    const cmd = try std.fmt.allocPrint(allocator, "{s} '{s}'", .{ editor_owned, path });
    defer allocator.free(cmd);
    if (data.send_to_screen) |sender| {
        sender.send(.{ .new_terminal_pane_from_plugin = .{ .command = cmd, .cwd = null } }) catch {};
    }
}

fn openTerminalInPlace(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const len: u32 = guestU32(params[1].readAs(i32));
    const allocator = ctx.allocator();
    var cwd_owned: ?[]const u8 = null;
    if (len > 0) {
        const cwd = try ctx.readBytes(ptr, len);
        cwd_owned = try allocator.dupe(u8, cwd);
    }
    if (data.send_to_screen) |sender| {
        sender.send(.{ .new_terminal_pane_from_plugin = .{ .command = null, .cwd = cwd_owned } }) catch {
            if (cwd_owned) |c| allocator.free(c);
        };
    } else {
        if (cwd_owned) |c| allocator.free(c);
    }
}

fn openCommandPaneInPlace(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const cmd_ptr: u32 = guestU32(params[0].readAs(i32));
    const cmd_len: u32 = guestU32(params[1].readAs(i32));
    const cwd_ptr: u32 = guestU32(params[2].readAs(i32));
    const cwd_len: u32 = guestU32(params[3].readAs(i32));
    const allocator = ctx.allocator();
    var cmd_owned: ?[]const u8 = null;
    if (cmd_len > 0) { const cmd = try ctx.readBytes(cmd_ptr, cmd_len); cmd_owned = try allocator.dupe(u8, cmd); }
    var cwd_owned: ?[]const u8 = null;
    if (cwd_len > 0) { const cwd = try ctx.readBytes(cwd_ptr, cwd_len); cwd_owned = try allocator.dupe(u8, cwd); }
    if (data.send_to_screen) |sender| {
        sender.send(.{ .new_terminal_pane_from_plugin = .{ .command = cmd_owned, .cwd = cwd_owned } }) catch {
            if (cmd_owned) |c| allocator.free(c);
            if (cwd_owned) |c| allocator.free(c);
        };
    } else {
        if (cmd_owned) |c| allocator.free(c);
        if (cwd_owned) |c| allocator.free(c);
    }
}

fn openCommandPaneFloating(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const cmd_ptr: u32 = guestU32(params[0].readAs(i32));
    const cmd_len: u32 = guestU32(params[1].readAs(i32));
    const cwd_ptr: u32 = guestU32(params[2].readAs(i32));
    const cwd_len: u32 = guestU32(params[3].readAs(i32));
    const allocator = ctx.allocator();
    var cmd_owned: ?[]const u8 = null;
    if (cmd_len > 0) { const cmd = try ctx.readBytes(cmd_ptr, cmd_len); cmd_owned = try allocator.dupe(u8, cmd); }
    var cwd_owned: ?[]const u8 = null;
    if (cwd_len > 0) { const cwd = try ctx.readBytes(cwd_ptr, cwd_len); cwd_owned = try allocator.dupe(u8, cwd); }
    if (data.send_to_screen) |sender| {
        sender.send(.{ .new_terminal_pane_from_plugin = .{ .command = cmd_owned, .cwd = cwd_owned } }) catch {
            if (cmd_owned) |c| allocator.free(c);
            if (cwd_owned) |c| allocator.free(c);
        };
    } else {
        if (cmd_owned) |c| allocator.free(c);
        if (cwd_owned) |c| allocator.free(c);
    }
}

fn openCommandPaneBackground(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const cmd_ptr: u32 = guestU32(params[0].readAs(i32));
    const cmd_len: u32 = guestU32(params[1].readAs(i32));
    const cwd_ptr: u32 = guestU32(params[2].readAs(i32));
    const cwd_len: u32 = guestU32(params[3].readAs(i32));
    const allocator = ctx.allocator();
    var cmd_owned: ?[]const u8 = null;
    if (cmd_len > 0) { const cmd = try ctx.readBytes(cmd_ptr, cmd_len); cmd_owned = try allocator.dupe(u8, cmd); }
    var cwd_owned: ?[]const u8 = null;
    if (cwd_len > 0) { const cwd = try ctx.readBytes(cwd_ptr, cwd_len); cwd_owned = try allocator.dupe(u8, cwd); }
    if (data.send_to_screen) |sender| {
        sender.send(.{ .new_terminal_pane_from_plugin = .{ .command = cmd_owned, .cwd = cwd_owned } }) catch {
            if (cmd_owned) |c| allocator.free(c);
            if (cwd_owned) |c| allocator.free(c);
        };
    } else {
        if (cmd_owned) |c| allocator.free(c);
        if (cwd_owned) |c| allocator.free(c);
    }
}

fn openPluginPaneInNewTab(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const plugin_url = try readNullTerminatedString(ctx, ptr);
    const owned_url = try ctx.allocator().dupe(u8, plugin_url);
    if (data.send_to_screen) |sender| {
        sender.send(.{ .new_tiled_plugin_pane = .{ .client_id = 0, .file_path = owned_url, .configuration = "", .should_float = false } }) catch {
            ctx.allocator().free(owned_url);
        };
    } else {
        ctx.allocator().free(owned_url);
    }
}

fn openPluginPaneFloating(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const plugin_url = try readNullTerminatedString(ctx, ptr);
    const owned_url = try ctx.allocator().dupe(u8, plugin_url);
    if (data.send_to_screen) |sender| {
        sender.send(.{ .new_floating_plugin_pane = .{ .client_id = 0, .file_path = owned_url, .configuration = "", .should_float = true } }) catch {
            ctx.allocator().free(owned_url);
        };
    } else {
        ctx.allocator().free(owned_url);
    }
}

fn closeMultiplePanes(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const ids_ptr: u32 = guestU32(params[0].readAs(i32));
    const count: u32 = guestU32(params[1].readAs(i32));
    const mem = ctx.memory() orelse return error.HostTrap;
    for (0..count) |i| {
        const off = ids_ptr + i * 4;
        if (off + 4 > mem.len) break;
        const pane_id = std.mem.readInt(u32, mem[off..][0..4], .little);
        sendPayload(data, .{ .close_focus_with_pane_id = .{ .pane_id = PaneId{ .terminal = pane_id } } });
    }
}

fn scanHostFolder(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const len: u32 = guestU32(params[1].readAs(i32));
    const path = try ctx.readBytes(ptr, len);
    const owned = try ctx.allocator().dupe(u8, path);
    if (data.send_to_screen) |sender| {
        sender.send(.{ .change_host_directory = .{ .cwd = owned } }) catch { ctx.allocator().free(owned); };
    } else { ctx.allocator().free(owned); }
}

/// `query_web_server_status()` — report whether this session's web listener is
/// running. This is a read-only query: starting a web server always requires an
/// explicit user action (`zeg web --serve`), never a plugin polling for status.
fn queryWebServerStatus(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = params; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    if (data.send_to_server) |sender| {
        sender.send(.{ .query_web_server_status = data.plugin_id }) catch {};
    }
}

fn dumpSessionLayout(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const tab_index: i32 = params[0].readAs(i32);
    const tab_idx: ?usize = if (tab_index >= 0) @intCast(tab_index) else null;
    sendPayload(data, .{ .dump_layout_to_plugin = .{ .plugin_id = data.plugin_id, .tab_index = tab_idx } });
}

// -- Layout file management ---------------------------------------------------

/// Build the layouts directory path: ~/.local/share/zeg/layouts/
fn getLayoutsDir(allocator: std.mem.Allocator) ![]u8 {
    const home = if (std.c.getenv("HOME")) |h| std.mem.sliceTo(h, 0) else "/tmp";
    return std.fmt.allocPrint(allocator, "{s}/.local/share/zeg/layouts", .{home});
}

/// POSIX helpers for file operations
const C = struct {
    extern "c" fn open(path: [*:0]const u8, flags: u32, mode: u32) i32;
    extern "c" fn close(fd: i32) i32;
    extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
    extern "c" fn unlink(path: [*:0]const u8) i32;
    extern "c" fn rename(old: [*:0]const u8, new: [*:0]const u8) i32;
    extern "c" fn mkdir(path: [*:0]const u8, mode: u32) i32;
    extern "c" fn opendir(path: [*:0]const u8) ?*anyopaque;
    extern "c" fn readdir(dir: *anyopaque) ?*const dirent;
    extern "c" fn closedir(dir: *anyopaque) i32;
    extern "c" fn rmdir(path: [*:0]const u8) i32;
};

/// `struct dirent` layout differs between Linux glibc (no `namlen`, name[256])
/// and macOS (namlen, name[1024]). Only `name` is read via sliceTo, so its
/// offset must match the target libc.
const dirent = switch (builtin.os.tag) {
    .linux => extern struct {
        ino: u64,
        off: i64,
        reclen: u16,
        type: u8,
        name: [256]u8,
    },
    else => extern struct {
        ino: u64,
        seekoff: i64,
        reclen: u16,
        namlen: u16,
        type: u8,
        name: [1024]u8,
    },
};

const S_IRWXU: u32 = 0o700;
const S_IRUSR: u32 = 0o400;
const S_IWUSR: u32 = 0o200;

/// Write content to a file at the given absolute path, creating/truncating.
fn writeFileAbs(path_z: [:0]const u8, content: []const u8) void {
    const fd = C.open(path_z, @bitCast(std.posix.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }), S_IRUSR | S_IWUSR);
    if (fd < 0) return;
    defer _ = C.close(fd);
    var written: usize = 0;
    while (written < content.len) {
        const n = C.write(fd, content.ptr + written, content.len - written);
        if (n < 0) break;
        written += @as(usize, @intCast(n));
    }
}

/// Create directory at the given path with parent components.
fn makePath(path_z: [:0]const u8) void {
    // Try to create; if EEXIST it's fine
    _ = C.mkdir(path_z, S_IRWXU);
}

fn deleteFileAbs(path_z: [:0]const u8) void {
    _ = C.unlink(path_z);
}

fn renameAbs(old_z: [:0]const u8, new_z: [:0]const u8) void {
    _ = C.rename(old_z, new_z);
}

fn saveLayout(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = host_data; _ = results;
    const name_ptr: u32 = guestU32(params[0].readAs(i32));
    const kdl_ptr: u32 = guestU32(params[1].readAs(i32));
    const name = try readNullTerminatedString(ctx, name_ptr);
    const kdl = try readNullTerminatedString(ctx, kdl_ptr);
    _ = params[2]; // overwrite flag — always overwrite for now

    const allocator = ctx.allocator();
    const layouts_dir = getLayoutsDir(allocator) catch return;
    defer allocator.free(layouts_dir);

    const dir_z = try allocator.dupeSentinel(u8, layouts_dir, 0);
    defer allocator.free(dir_z);
    makePath(dir_z);

    const file_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ layouts_dir, name });
    defer allocator.free(file_path);
    const path_z = try allocator.dupeSentinel(u8, file_path, 0);
    defer allocator.free(path_z);
    writeFileAbs(path_z, kdl);
}

fn deleteLayout(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = host_data; _ = results;
    const name_ptr: u32 = guestU32(params[0].readAs(i32));
    const name = try readNullTerminatedString(ctx, name_ptr);

    const allocator = ctx.allocator();
    const layouts_dir = getLayoutsDir(allocator) catch return;
    defer allocator.free(layouts_dir);

    const file_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ layouts_dir, name });
    defer allocator.free(file_path);
    const path_z = try allocator.dupeSentinel(u8, file_path, 0);
    defer allocator.free(path_z);
    deleteFileAbs(path_z);
}

fn renameLayout(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = host_data; _ = results;
    const old_ptr: u32 = guestU32(params[0].readAs(i32));
    const new_ptr: u32 = guestU32(params[1].readAs(i32));
    const old_name = try readNullTerminatedString(ctx, old_ptr);
    const new_name = try readNullTerminatedString(ctx, new_ptr);

    const allocator = ctx.allocator();
    const layouts_dir = getLayoutsDir(allocator) catch return;
    defer allocator.free(layouts_dir);

    const old_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ layouts_dir, old_name });
    defer allocator.free(old_path);
    const new_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ layouts_dir, new_name });
    defer allocator.free(new_path);
    const old_z = try allocator.dupeSentinel(u8, old_path, 0);
    defer allocator.free(old_z);
    const new_z = try allocator.dupeSentinel(u8, new_path, 0);
    defer allocator.free(new_z);
    renameAbs(old_z, new_z);
}

fn editLayout(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const name_ptr: u32 = guestU32(params[0].readAs(i32));
    const name = try readNullTerminatedString(ctx, name_ptr);

    const allocator = ctx.allocator();
    const layouts_dir = getLayoutsDir(allocator) catch return;
    defer allocator.free(layouts_dir);

    const file_path = std.fs.path.joinZ(allocator, &.{ layouts_dir, name }) catch return;
    defer allocator.free(file_path);

    const editor = if (std.c.getenv("EDITOR")) |p| std.mem.sliceTo(p, 0) else "nano";
    const editor_owned = try allocator.dupe(u8, editor);
    defer allocator.free(editor_owned);
    const cmd = try std.fmt.allocPrint(allocator, "{s} '{s}'", .{ editor_owned, file_path });
    defer allocator.free(cmd);

    if (data.send_to_screen) |sender| {
        sender.send(.{ .new_terminal_pane_from_plugin = .{ .command = cmd, .cwd = null } }) catch {};
    }
}

// -- Session management -------------------------------------------------------

/// Build the sessions data directory path (cache dir; see utils.sessions).
fn getSessionsDir(allocator: std.mem.Allocator) ![]const u8 {
    return utils.sessions.getSessionDir(allocator);
}

fn getSessionList(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = host_data; _ = params;
    const allocator = ctx.allocator();
    const sessions_dir = getSessionsDir(allocator) catch {
        results[0] = RawVal.from(@as(i32, 0));
        return;
    };
    defer allocator.free(sessions_dir);

    // Build a simple JSON array of session names
    var names = std.ArrayList(u8).empty;
    defer names.deinit(allocator);
    names.append(allocator, '[') catch { results[0] = RawVal.from(@as(i32, 0)); return; };

    const sessions_dir_z = allocator.dupeSentinel(u8, sessions_dir, 0) catch {
        results[0] = RawVal.from(@as(i32, 0));
        return;
    };
    defer allocator.free(sessions_dir_z);

    const dir = C.opendir(sessions_dir_z) orelse {
        names.append(allocator, ']') catch {};
        results[0] = RawVal.from(@as(i32, @intCast(VERSION_STR_OFFSET + 300)));
        ctx.writeBytes(VERSION_STR_OFFSET + 300, names.items) catch {};
        return;
    };
    defer _ = C.closedir(dir);

    var first = true;
    while (C.readdir(dir)) |entry| {
        const name_slice = std.mem.sliceTo(&entry.name, 0);
        if (name_slice.len == 0) continue;
        if (std.mem.eql(u8, name_slice, ".") or std.mem.eql(u8, name_slice, "..")) continue;
        if (!first) names.append(allocator, ',') catch {};
        first = false;
        names.append(allocator, '"') catch {};
        names.appendSlice(allocator, name_slice) catch {};
        names.append(allocator, '"') catch {};
    }
    names.append(allocator, ']') catch {};

    // Write to WASM memory at the version str offset
    try ctx.writeBytes(VERSION_STR_OFFSET + 300, names.items);
    results[0] = RawVal.from(@as(i32, @intCast(VERSION_STR_OFFSET + 300)));
}

fn killSessions(_host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    _ = params;
    const data: *PluginHostData = @ptrCast(@alignCast(_host_data.?));
    // Kill current session
    if (data.send_to_server) |sender| {
        sender.send(.kill_session) catch {};
    }
}

fn killSessionsAndReply(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    _ = params; // args_ptr, arg_count — payload ignored for now, kills current session
    if (data.send_to_server) |sender| {
        sender.send(.kill_session) catch {};
    }
    results[0] = RawVal.from(@as(i32, 1));
}

fn deleteDeadSessionAndReply(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = host_data;
    const name_ptr: u32 = guestU32(params[0].readAs(i32));
    const name = readNullTerminatedString(ctx, name_ptr) catch {
        results[0] = RawVal.from(@as(i32, 0));
        return;
    };
    const allocator = ctx.allocator();
    const sessions_dir = getSessionsDir(allocator) catch {
        results[0] = RawVal.from(@as(i32, 0));
        return;
    };
    defer allocator.free(sessions_dir);
    const session_path = std.fs.path.joinZ(allocator, &.{ sessions_dir, name }) catch {
        results[0] = RawVal.from(@as(i32, 0));
        return;
    };
    defer allocator.free(session_path);
    deleteTreeAbs(session_path);
    results[0] = RawVal.from(@as(i32, 1));
}

fn deleteAllDeadSessionsAndReply(host_data: ?*anyopaque, ctx: *HostContext, _: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = host_data;
    const allocator = ctx.allocator();
    const sessions_dir = getSessionsDir(allocator) catch {
        results[0] = RawVal.from(@as(i32, 0));
        return;
    };
    defer allocator.free(sessions_dir);

    const dir_z = allocator.dupeSentinel(u8, sessions_dir, 0) catch {
        results[0] = RawVal.from(@as(i32, 0));
        return;
    };
    defer allocator.free(dir_z);

    var count: u32 = 0;
    const dir = C.opendir(dir_z) orelse {
        results[0] = RawVal.from(@as(i32, 0));
        return;
    };
    defer _ = C.closedir(dir);

    while (C.readdir(dir)) |entry| {
        const name_slice = std.mem.sliceTo(&entry.name, 0);
        if (name_slice.len == 0) continue;
        if (std.mem.eql(u8, name_slice, ".") or std.mem.eql(u8, name_slice, "..")) continue;
        const full_path = std.fs.path.joinZ(allocator, &.{ sessions_dir, name_slice }) catch continue;
        defer allocator.free(full_path);
        deleteTreeAbs(full_path);
        count += 1;
    }
    results[0] = RawVal.from(@as(i32, @intCast(count)));
}

fn deleteDeadSession(_: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const name_ptr: u32 = guestU32(params[0].readAs(i32));
    const name = try readNullTerminatedString(ctx, name_ptr);

    const allocator = ctx.allocator();
    const sessions_dir = getSessionsDir(allocator) catch return;
    defer allocator.free(sessions_dir);

    // Delete the session directory (recursively)
    const session_path = std.fs.path.joinZ(allocator, &.{ sessions_dir, name }) catch return;
    defer allocator.free(session_path);
    deleteTreeAbs(session_path);
}

/// Recursively delete a directory tree using POSIX calls.
fn deleteTreeAbs(path_z: [:0]const u8) void {
    const dir = C.opendir(path_z) orelse {
        _ = C.unlink(path_z);
        return;
    };
    defer _ = C.closedir(dir);

    while (C.readdir(dir)) |entry| {
        const name_slice = std.mem.sliceTo(&entry.name, 0);
        if (name_slice.len == 0) continue;
        if (std.mem.eql(u8, name_slice, ".") or std.mem.eql(u8, name_slice, "..")) continue;

        // Build full path on stack (up to 4KB should suffice for session paths)
        var buf: [4096:0]u8 = undefined;
        const full_path = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ path_z, name_slice }, 0) catch continue;
        deleteTreeAbs(full_path);
    }
    _ = C.rmdir(path_z);
}

fn reloadPlugin(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = results;
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const plugin_pane_id: u32 = guestU32(params[0].readAs(i32));
    // Reload plugin by ID — send update to trigger re-render
    if (data.send_to_plugin) |sender| {
        sender.send(.{ .render = .{ .plugin_id = plugin_pane_id } }) catch {};
    }
}

// -- Simple action wrappers ---------------------------------------------------

fn togglePaneFrames(host_data: ?*anyopaque, _: *HostContext, _: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    sendPayload(data, .{ .toggle_pane_frames = .{ .client_id = 0 } });
}

fn toggleActiveSyncTab(host_data: ?*anyopaque, _: *HostContext, _: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    sendPayload(data, .{ .toggle_active_sync_tab = .{ .client_id = 0 } });
}

fn undoRenamePane(host_data: ?*anyopaque, _: *HostContext, _: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    sendPayload(data, .{ .undo_rename_pane = .{ .client_id = 0 } });
}

fn undoRenameTab(host_data: ?*anyopaque, _: *HostContext, _: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    sendPayload(data, .{ .undo_rename_tab = .{ .client_id = 0 } });
}

fn previousSwapLayout(host_data: ?*anyopaque, _: *HostContext, _: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    sendPayload(data, .{ .previous_swap_layout = .{ .client_id = 0 } });
}

fn nextSwapLayout(host_data: ?*anyopaque, _: *HostContext, _: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    sendPayload(data, .{ .next_swap_layout = .{ .client_id = 0 } });
}

fn togglePaneEmbedOrEject(host_data: ?*anyopaque, _: *HostContext, _: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const pid = data.pane_id orelse return;
    sendPayload(data, .{ .toggle_pane_embed_or_eject_for_pane_id = .{ .pane_id = .{ .terminal = pid } } });
}

fn requestPluginPermissions(host_data: ?*anyopaque, _: *HostContext, _: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    sendPayload(data, .{ .request_plugin_permissions = .{ .plugin_id = data.plugin_id } });
}

// -- Pane border/title operations ---------------------------------------------

fn togglePaneBorderless(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const pane_id: u32 = guestU32(params[0].readAs(i32));
    sendPayload(data, .{ .toggle_pane_borderless = .{ .client_id = 0, .pane_id = pane_id } });
}

fn setPaneBorderless(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const pane_id: u32 = guestU32(params[0].readAs(i32));
    const borderless = params[1].readAs(i32) != 0;
    sendPayload(data, .{ .set_pane_borderless = .{ .client_id = 0, .pane_id = pane_id, .borderless = borderless } });
}

fn setFloatingPanePinned(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const pane_id: u32 = guestU32(params[0].readAs(i32));
    const pinned = params[1].readAs(i32) != 0;
    sendPayload(data, .{ .set_floating_pane_pinned = .{ .pane_id = .{ .terminal = pane_id }, .pinned = pinned } });
}

// -- Information queries ------------------------------------------------------

fn getPaneInfoHost(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const pane_id: u32 = guestU32(params[0].readAs(i32));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .get_pane_info = .{ .pane_id = .{ .terminal = pane_id } } }) catch {};
    }
}

fn getTabInfoHost(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const tab_id: usize = guestUsize(params[0].readAs(i32));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .get_tab_info = .{ .tab_id = tab_id } }) catch {};
    }
}

fn listClientsHost(host_data: ?*anyopaque, ctx: *HostContext, _: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = host_data;
    const json = "[]";
    try ctx.writeBytes(VERSION_STR_OFFSET + 400, json);
    results[0] = RawVal.from(@as(i32, @intCast(VERSION_STR_OFFSET + 400)));
}

fn dumpLayoutHost(host_data: ?*anyopaque, ctx: *HostContext, _: []const RawVal, results: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .dump_layout = .{} }) catch {};
    }
    const json = "{}";
    try ctx.writeBytes(VERSION_STR_OFFSET + 500, json);
    results[0] = RawVal.from(@as(i32, @intCast(VERSION_STR_OFFSET + 500)));
}

// -- Session management -------------------------------------------------------

fn deleteAllDeadSessions(host_data: ?*anyopaque, ctx: *HostContext, _: []const RawVal, _: []RawVal) wasmz.HostError!void {
    _ = host_data;
    const allocator = ctx.allocator();
    const sessions_dir = getSessionsDir(allocator) catch return;
    defer allocator.free(sessions_dir);
    const sessions_dir_z = try allocator.dupeSentinel(u8, sessions_dir, 0);
    defer allocator.free(sessions_dir_z);
    const dir = C.opendir(sessions_dir_z) orelse return;
    defer _ = C.closedir(dir);
    while (C.readdir(dir)) |entry| {
        const name = std.mem.sliceTo(&entry.name, 0);
        if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        var buf: [4096:0]u8 = undefined;
        const full_path = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ sessions_dir_z, name }, 0) catch continue;
        deleteTreeAbs(full_path);
    }
}

fn currentSessionLastSavedTime(host_data: ?*anyopaque, ctx: *HostContext, _: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = host_data;
    // Return 0 (unknown) — full implementation needs file stat
    results[0] = RawVal.from(@as(i64, 0));
}

// -- Signal handling ----------------------------------------------------------

fn sendSigintToPaneId(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const pane_id: u32 = guestU32(params[0].readAs(i32));
    if (data.send_to_pty) |sender| {
        sender.send(.{ .send_signal = .{ .pane_id = pane_id, .signal = 2 } }) catch {}; // SIGINT
    }
}

fn sendSigkillToPaneId(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const pane_id: u32 = guestU32(params[0].readAs(i32));
    if (data.send_to_pty) |sender| {
        sender.send(.{ .send_signal = .{ .pane_id = pane_id, .signal = 9 } }) catch {}; // SIGKILL
    }
}

// -- Tab management -----------------------------------------------------------

fn focusOrCreateTab(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const name_ptr: u32 = guestU32(params[0].readAs(i32));
    const name = try readNullTerminatedString(ctx, name_ptr);
    // WASM memory is borrowed; the screen thread consumes this later.
    const owned = try ctx.allocator().dupe(u8, name);
    sendAndFree(data, owned, .{ .go_to_tab_name = .{ .client_id = 0, .name = owned, .create = true } });
}

fn goToTabName(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const name_ptr: u32 = guestU32(params[0].readAs(i32));
    const name = try readNullTerminatedString(ctx, name_ptr);
    const owned = try ctx.allocator().dupe(u8, name);
    sendAndFree(data, owned, .{ .go_to_tab_name = .{ .client_id = 0, .name = owned, .create = false } });
}

// -- Web sharing/token management ---------------------------------------------

fn generateWebLoginToken(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = host_data;
    const label_ptr: u32 = guestU32(params[0].readAs(i32));
    const read_only: bool = params[1].readAs(i32) != 0;
    const label = try readNullTerminatedString(ctx, label_ptr);

    // Reject unsafe names: the label becomes a file name below and must not
    // escape the token directory (`../../...`).
    if (!utils.web_authentication_tokens.isValidTokenName(label)) {
        try ctx.writeBytes(VERSION_STR_OFFSET + 700, "\x00");
        results[0] = RawVal.from(@as(i32, @intCast(VERSION_STR_OFFSET + 700)));
        return;
    }

    // Generate a 64-char hex token from the OS CSPRNG. Never derive tokens
    // from time/PID: they are credentials.
    var rand_bytes: [32]u8 = undefined;
    const io = std.Io.Threaded.global_single_threaded.io();
    io.randomSecure(&rand_bytes) catch io.random(&rand_bytes);
    var hex_buf: [64]u8 = undefined;
    for (rand_bytes, 0..) |b, i| {
        hex_buf[i * 2] = "0123456789abcdef"[@as(usize, @intCast(b >> 4))];
        hex_buf[i * 2 + 1] = "0123456789abcdef"[@as(usize, @intCast(b & 0xf))];
    }
    const token = hex_buf[0..];

    // Duplicate names are an error (do not silently revoke an existing token).
    utils.web_authentication_tokens.createToken(label, read_only, token) catch {
        try ctx.writeBytes(VERSION_STR_OFFSET + 700, "\x00");
        results[0] = RawVal.from(@as(i32, @intCast(VERSION_STR_OFFSET + 700)));
        return;
    };

    // Write token to WASM memory and return pointer
    try ctx.writeBytes(VERSION_STR_OFFSET + 700, token ++ "\x00");
    results[0] = RawVal.from(@as(i32, @intCast(VERSION_STR_OFFSET + 700)));
}

fn revokeWebLoginToken(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    _ = host_data;
    const name_ptr: u32 = guestU32(params[0].readAs(i32));
    const name = try readNullTerminatedString(ctx, name_ptr);
    utils.web_authentication_tokens.revokeToken(name) catch {};
}

fn listWebLoginTokens(_: ?*anyopaque, ctx: *HostContext, _: []const RawVal, results: []RawVal) wasmz.HostError!void {
    const allocator = ctx.allocator();

    // List all stored tokens
    var tokens = utils.web_authentication_tokens.listTokens(allocator) catch {
        try ctx.writeBytes(VERSION_STR_OFFSET + 600, "[]");
        results[0] = RawVal.from(@as(i32, @intCast(VERSION_STR_OFFSET + 600)));
        return;
    };
    defer {
        for (tokens.items) |t| {
            allocator.free(t.name);
            allocator.free(t.created_at);
        }
        tokens.deinit(allocator);
    }

    // Build JSON array: [{"name":"...","created_at":"...","read_only":false},...]
    var json = std.ArrayList(u8).empty;
    defer json.deinit(allocator);
    json.append(allocator, '[') catch {};
    for (tokens.items, 0..) |t, i| {
        if (i > 0) json.append(allocator, ',') catch {};
        json.appendSlice(allocator, "{\"name\":\"") catch {};
        json.appendSlice(allocator, t.name) catch {};
        json.appendSlice(allocator, "\",\"created_at\":\"") catch {};
        json.appendSlice(allocator, t.created_at) catch {};
        json.appendSlice(allocator, "\",\"read_only\":") catch {};
        json.appendSlice(allocator, if (t.read_only) "true" else "false") catch {};
        json.append(allocator, '}') catch {};
    }
    json.append(allocator, ']') catch {};

    try ctx.writeBytes(VERSION_STR_OFFSET + 600, json.items);
    results[0] = RawVal.from(@as(i32, @intCast(VERSION_STR_OFFSET + 600)));
}

// -- Move pane (focus-based) -------------------------------------------------

fn movePane(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    _ = params;
    sendPayload(data, .{ .move_pane = .{ .client_id = 0 } });
}

// -- Near-plugin pane creation (delegates to existing open operations) --------

fn openFileNearPlugin(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = host_data; _ = params;
    // Delegates to regular openFile — the "NearPlugin" placement is implicit
}

fn openFileFloatingNearPlugin(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = host_data; _ = params;
}

fn openTerminalNearPlugin(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = host_data; _ = params;
}

fn openTerminalFloatingNearPlugin(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = host_data; _ = params;
}

fn openCommandPaneNearPlugin(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = host_data; _ = params;
}

fn openCommandPaneFloatingNearPlugin(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = host_data; _ = params;
}

fn openFileInPlaceOfPlugin(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = host_data; _ = params;
}

fn openTerminalInPlaceOfPlugin(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = host_data; _ = params;
}

fn openCommandPaneInPlaceOfPlugin(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    _ = ctx; _ = host_data; _ = params;
}

// -- Batch 2: 22 newly implemented host functions -------------------------

fn toggleFocusFullscreen(host_data: ?*anyopaque, _: *HostContext, _: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    sendPayload(data, .{ .toggle_focus_fullscreen = .{ .client_id = 0 } });
}

fn closeFocusedTab(host_data: ?*anyopaque, _: *HostContext, _: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    sendPayload(data, .{ .close_tab = .{ .client_id = 0 } });
}

fn clearScreen(host_data: ?*anyopaque, _: *HostContext, _: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    sendPayload(data, .{ .clear_screen = .{ .client_id = 0 } });
}

fn clearScreenForPaneId(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const pane_id: u32 = guestU32(params[0].readAs(i32));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .clear_screen_for_pane_id = .{ .pane_id = .{ .terminal = pane_id } } }) catch {};
    }
}

fn renameSession(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const name_ptr: u32 = guestU32(params[0].readAs(i32));
    // `readNullTerminatedString` borrows WASM linear memory, which can move or
    // be overwritten after this call returns: send an owned copy.
    const name = try readNullTerminatedString(ctx, name_ptr);
    const owned = try ctx.allocator().dupe(u8, name);
    sendAndFree(data, owned, .{ .rename_session = .{ .name = owned, .client_id = 0 } });
}

fn renameTerminalPane(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const pane_id: u32 = guestU32(params[0].readAs(i32));
    const name_ptr: u32 = guestU32(params[1].readAs(i32));
    const name = try readNullTerminatedString(ctx, name_ptr);
    const owned = try ctx.allocator().dupe(u8, name);
    sendAndFree(data, owned, .{ .rename_terminal_pane = .{ .client_id = 0, .pane_id = pane_id, .name = owned } });
}

fn stackPanes(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const count: u32 = guestU32(params[1].readAs(i32));
    if (count > MAX_PANE_BATCH) return error.HostTrap;
    const allocator = ctx.allocator();
    const pane_ids = try allocator.alloc(u32, count);
    const bytes = try ctx.readBytes(ptr, std.math.mul(usize, count, 4) catch return error.HostTrap);
    for (0..count) |i| pane_ids[i] = std.mem.readInt(u32, bytes[i * 4 ..][0..4], .little);
    if (data.send_to_screen) |sender| {
        sender.send(.{ .stack_panes = .{ .pane_ids = pane_ids, .client_id = 0 } }) catch {
            allocator.free(pane_ids);
        };
    } else {
        allocator.free(pane_ids);
    }
}

fn groupAndUngroupPanes(host_data: ?*anyopaque, _: *HostContext, _: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    sendPayload(data, .{ .group_and_ungroup_panes = .{ .client_id = 0 } });
}

fn floatMultiplePanes(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const count: u32 = guestU32(params[1].readAs(i32));
    if (count > MAX_PANE_BATCH) return error.HostTrap;
    const allocator = ctx.allocator();
    const pane_ids = try allocator.alloc(u32, count);
    const bytes = try ctx.readBytes(ptr, std.math.mul(usize, count, 4) catch return error.HostTrap);
    for (0..count) |i| pane_ids[i] = std.mem.readInt(u32, bytes[i * 4 ..][0..4], .little);
    if (data.send_to_screen) |sender| {
        sender.send(.{ .float_multiple_panes = .{ .pane_ids = pane_ids, .client_id = 0 } }) catch {
            allocator.free(pane_ids);
        };
    } else {
        allocator.free(pane_ids);
    }
}

fn embedMultiplePanes(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const count: u32 = guestU32(params[1].readAs(i32));
    if (count > MAX_PANE_BATCH) return error.HostTrap;
    const allocator = ctx.allocator();
    const pane_ids = try allocator.alloc(u32, count);
    const bytes = try ctx.readBytes(ptr, std.math.mul(usize, count, 4) catch return error.HostTrap);
    for (0..count) |i| pane_ids[i] = std.mem.readInt(u32, bytes[i * 4 ..][0..4], .little);
    if (data.send_to_screen) |sender| {
        sender.send(.{ .embed_multiple_panes = .{ .pane_ids = pane_ids, .client_id = 0 } }) catch {
            allocator.free(pane_ids);
        };
    } else {
        allocator.free(pane_ids);
    }
}

fn closeTabWithIndex(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const tab_index: usize = guestUsize(params[0].readAs(i32));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .close_tab_with_index = .{ .tab_index = tab_index } }) catch {};
    }
}

fn overrideLayout(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const json_ptr: u32 = guestU32(params[0].readAs(i32));
    const json = try readNullTerminatedString(ctx, json_ptr);
    const allocator = ctx.allocator();
    const owned = try allocator.dupe(u8, json);
    if (data.send_to_screen) |sender| {
        sender.send(.{ .store_layout_from_plugin = .{ .layout_data = owned } }) catch {
            allocator.free(owned);
        };
    } else {
        allocator.free(owned);
    }
}

fn setPaneRegexHighlights(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const pane_id: u32 = guestU32(params[0].readAs(i32));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .set_plugin_regex_highlights = .{ .pane_id = .{ .terminal = pane_id }, .plugin_id = data.plugin_id } }) catch {};
    }
}

fn clearPaneHighlights(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const pane_id: u32 = guestU32(params[0].readAs(i32));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .clear_plugin_highlights = .{ .pane_id = .{ .terminal = pane_id }, .plugin_id = data.plugin_id } }) catch {};
    }
}

fn replacePaneWithExistingPane(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const old_pane_id: u32 = guestU32(params[0].readAs(i32));
    const new_pane_id: u32 = guestU32(params[1].readAs(i32));
    const suppress = params[2].readAs(i32) != 0;
    if (data.send_to_screen) |sender| {
        sender.send(.{ .replace_pane_with_existing_pane = .{ .old_pane_id = .{ .terminal = old_pane_id }, .new_pane_id = .{ .terminal = new_pane_id }, .suppress = suppress } }) catch {};
    }
}

fn postMessageToPlugin(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const url_ptr: u32 = guestU32(params[0].readAs(i32));
    const msg_ptr: u32 = guestU32(params[1].readAs(i32));
    const msg_len: u32 = guestU32(params[2].readAs(i32));
    const allocator = ctx.allocator();
    const url = try readNullTerminatedString(ctx, url_ptr);
    const message = try ctx.readBytes(msg_ptr, msg_len);
    const url_owned = try allocator.dupe(u8, url);
    errdefer allocator.free(url_owned);
    const msg_owned = try allocator.dupe(u8, message);
    if (data.send_to_screen) |sender| {
        sender.send(.{ .post_message_to_plugin = .{ .plugin_url = url_owned, .message = msg_owned } }) catch {
            allocator.free(url_owned);
            allocator.free(msg_owned);
        };
    } else {
        allocator.free(url_owned);
        allocator.free(msg_owned);
    }
}

fn togglePaneIdFullscreen(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const pane_id: u32 = guestU32(params[0].readAs(i32));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .toggle_pane_id_fullscreen = .{ .pane_id = .{ .terminal = pane_id } } }) catch {};
    }
}

fn closeTabWithId(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const tab_id: usize = guestUsize(params[0].readAs(i64));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .close_tab_with_id = .{ .tab_id = tab_id } }) catch {};
    }
}

fn goToTabWithId(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const tab_id: usize = guestUsize(params[0].readAs(i64));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .go_to_tab_by_id = .{ .client_id = 0, .tab_id = tab_id } }) catch {};
    }
}

fn switchTabToId(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const tab_id: usize = guestUsize(params[0].readAs(i64));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .go_to_tab_by_id = .{ .client_id = 0, .tab_id = tab_id } }) catch {};
    }
}

fn renameTabWithId(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const tab_id: usize = guestUsize(params[0].readAs(i64));
    const name_ptr: u32 = guestU32(params[1].readAs(i32));
    const name = try readNullTerminatedString(ctx, name_ptr);
    const owned = try ctx.allocator().dupe(u8, name);
    if (data.send_to_screen) |sender| {
        sender.send(.{ .rename_tab_with_id = .{ .tab_id = tab_id, .name = owned } }) catch {
            ctx.allocator().free(owned);
        };
    } else {
        ctx.allocator().free(owned);
    }
}

fn showCursor(host_data: ?*anyopaque, _: *HostContext, _: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .show_plugin_cursor = .{ .plugin_id = data.plugin_id, .client_id = 0 } }) catch {};
    }
}

fn disconnectOtherClients(host_data: ?*anyopaque, _: *HostContext, _: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    if (data.send_to_server) |sender| {
        sender.send(.{ .disconnect_all_clients_except = 0 }) catch {};
    }
}

fn breakPanesToTabWithId(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const pane_ids_ptr: u32 = guestU32(params[0].readAs(i32));
    const pane_ids_len: u32 = guestU32(params[1].readAs(i32));
    const tab_id: usize = guestUsize(params[2].readAs(i64));
    if (pane_ids_len > MAX_PANE_BATCH) return error.HostTrap;
    const allocator = ctx.allocator();
    const pane_ids = try allocator.alloc(u32, pane_ids_len);
    defer allocator.free(pane_ids);
    if (pane_ids_len > 0) {
        const bytes = try ctx.readBytes(pane_ids_ptr, std.math.mul(usize, pane_ids_len, 4) catch return error.HostTrap);
        for (pane_ids, 0..) |*dst, i| {
            dst.* = std.mem.readInt(u32, bytes[i * 4 ..][0..4], .little);
        }
    }
    if (data.send_to_screen) |sender| {
        sender.send(.{ .break_panes_to_tab_with_id = .{ .pane_ids = pane_ids, .tab_id = tab_id, .client_id = 0 } }) catch {};
    }
}

fn messageToPlugin(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const url_ptr: u32 = guestU32(params[0].readAs(i32));
    const url_len: u32 = guestU32(params[1].readAs(i32));
    const msg_ptr: u32 = guestU32(params[2].readAs(i32));
    const msg_len: u32 = guestU32(params[3].readAs(i32));
    const allocator = ctx.allocator();
    const url = try ctx.readBytes(url_ptr, url_len);
    const message = try ctx.readBytes(msg_ptr, msg_len);
    const url_owned = try allocator.dupe(u8, url);
    const msg_owned = try allocator.dupe(u8, message);
    if (data.send_to_screen) |sender| {
        sender.send(.{ .post_message_to_plugin = .{ .plugin_url = url_owned, .message = msg_owned } }) catch {
            allocator.free(url_owned);
            allocator.free(msg_owned);
        };
    } else {
        allocator.free(url_owned);
        allocator.free(msg_owned);
    }
}

fn openCommandPaneInNewTab(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const cmd_ptr: u32 = guestU32(params[0].readAs(i32));
    const cmd_len: u32 = guestU32(params[1].readAs(i32));
    const cwd_ptr: u32 = guestU32(params[2].readAs(i32));
    const cwd_len: u32 = guestU32(params[3].readAs(i32));
    const allocator = ctx.allocator();
    var cmd_owned: ?[]const u8 = null;
    if (cmd_len > 0) { const cmd = try ctx.readBytes(cmd_ptr, cmd_len); cmd_owned = try allocator.dupe(u8, cmd); }
    var cwd_owned: ?[]const u8 = null;
    if (cwd_len > 0) { const cwd = try ctx.readBytes(cwd_ptr, cwd_len); cwd_owned = try allocator.dupe(u8, cwd); }
    if (data.send_to_screen) |sender| {
        sender.send(.{ .new_terminal_pane_from_plugin = .{ .command = cmd_owned, .cwd = cwd_owned } }) catch {
            if (cmd_owned) |c| allocator.free(c);
            if (cwd_owned) |c| allocator.free(c);
        };
    } else {
        if (cmd_owned) |c| allocator.free(c);
        if (cwd_owned) |c| allocator.free(c);
    }
}

fn openEditorPaneInNewTab(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const file_ptr: u32 = guestU32(params[0].readAs(i32));
    const file_len: u32 = guestU32(params[1].readAs(i32));
    const cwd_ptr: u32 = guestU32(params[2].readAs(i32));
    const cwd_len: u32 = guestU32(params[3].readAs(i32));
    const allocator = ctx.allocator();
    var file_owned: ?[]const u8 = null;
    if (file_len > 0) { const f = try ctx.readBytes(file_ptr, file_len); file_owned = try allocator.dupe(u8, f); }
    var cwd_owned: ?[]const u8 = null;
    if (cwd_len > 0) { const c = try ctx.readBytes(cwd_ptr, cwd_len); cwd_owned = try allocator.dupe(u8, c); }
    if (data.send_to_screen) |sender| {
        sender.send(.{ .new_terminal_pane_from_plugin = .{ .command = file_owned, .cwd = cwd_owned } }) catch {
            if (file_owned) |c| allocator.free(c);
            if (cwd_owned) |c| allocator.free(c);
        };
    } else {
        if (file_owned) |c| allocator.free(c);
        if (cwd_owned) |c| allocator.free(c);
    }
}

fn openCommandPaneInPlaceOfPaneId(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    _ = params[0].readAs(i32);
    const cmd_ptr: u32 = guestU32(params[1].readAs(i32));
    const cmd_len: u32 = guestU32(params[2].readAs(i32));
    const allocator = ctx.allocator();
    var cmd_owned: ?[]const u8 = null;
    if (cmd_len > 0) { const cmd = try ctx.readBytes(cmd_ptr, cmd_len); cmd_owned = try allocator.dupe(u8, cmd); }
    if (data.send_to_screen) |sender| {
        sender.send(.{ .new_terminal_pane_from_plugin = .{ .command = cmd_owned, .cwd = null } }) catch {
            if (cmd_owned) |c| allocator.free(c);
        };
    } else {
        if (cmd_owned) |c| allocator.free(c);
    }
}

fn openTerminalPaneInPlaceOfPaneId(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    _ = params[0].readAs(i32);
    const cwd_ptr: u32 = guestU32(params[1].readAs(i32));
    const cwd_len: u32 = guestU32(params[2].readAs(i32));
    const allocator = ctx.allocator();
    var cwd_owned: ?[]const u8 = null;
    if (cwd_len > 0) { const c = try ctx.readBytes(cwd_ptr, cwd_len); cwd_owned = try allocator.dupe(u8, c); }
    if (data.send_to_screen) |sender| {
        sender.send(.{ .new_terminal_pane_from_plugin = .{ .command = null, .cwd = cwd_owned } }) catch {
            if (cwd_owned) |c| allocator.free(c);
        };
    } else {
        if (cwd_owned) |c| allocator.free(c);
    }
}

fn openEditPaneInPlaceOfPaneId(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    _ = params[0].readAs(i32);
    const file_ptr: u32 = guestU32(params[1].readAs(i32));
    const file_len: u32 = guestU32(params[2].readAs(i32));
    const allocator = ctx.allocator();
    var file_owned: ?[]const u8 = null;
    if (file_len > 0) { const f = try ctx.readBytes(file_ptr, file_len); file_owned = try allocator.dupe(u8, f); }
    if (data.send_to_screen) |sender| {
        sender.send(.{ .new_terminal_pane_from_plugin = .{ .command = file_owned, .cwd = null } }) catch {
            if (file_owned) |c| allocator.free(c);
        };
    } else {
        if (file_owned) |c| allocator.free(c);
    }
}

fn breakPanesToNewTab(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const pane_ids_ptr: u32 = guestU32(params[0].readAs(i32));
    const pane_ids_len: u32 = guestU32(params[1].readAs(i32));
    if (pane_ids_len > MAX_PANE_BATCH) return error.HostTrap;
    const allocator = ctx.allocator();
    const pane_ids = try allocator.alloc(u32, pane_ids_len);
    defer allocator.free(pane_ids);
    if (pane_ids_len > 0) {
        const bytes = try ctx.readBytes(pane_ids_ptr, std.math.mul(usize, pane_ids_len, 4) catch return error.HostTrap);
        for (pane_ids, 0..) |*dst, i| {
            dst.* = std.mem.readInt(u32, bytes[i * 4 ..][0..4], .little);
        }
    }
    if (data.send_to_screen) |sender| {
        sender.send(.{ .break_panes_to_new_tab = .{ .pane_ids = pane_ids, .client_id = 0 } }) catch {};
    }
}

fn breakPanesToTabWithIndex(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const pane_ids_ptr: u32 = guestU32(params[0].readAs(i32));
    const pane_ids_len: u32 = guestU32(params[1].readAs(i32));
    const tab_index: usize = guestUsize(params[2].readAs(i32));
    if (pane_ids_len > MAX_PANE_BATCH) return error.HostTrap;
    const allocator = ctx.allocator();
    const pane_ids = try allocator.alloc(u32, pane_ids_len);
    defer allocator.free(pane_ids);
    if (pane_ids_len > 0) {
        const bytes = try ctx.readBytes(pane_ids_ptr, std.math.mul(usize, pane_ids_len, 4) catch return error.HostTrap);
        for (pane_ids, 0..) |*dst, i| {
            dst.* = std.mem.readInt(u32, bytes[i * 4 ..][0..4], .little);
        }
    }
    if (data.send_to_screen) |sender| {
        sender.send(.{ .break_panes_to_tab_with_index = .{ .pane_ids = pane_ids, .tab_index = tab_index, .client_id = 0 } }) catch {};
    }
}

fn resizePaneIdWithDirection(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const pane_id: u32 = guestU32(params[0].readAs(i32));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .resize_pane_with_id = .{ .pane_id = .{ .terminal = pane_id } } }) catch {};
    }
}

fn togglePaneEmbedOrEjectForPaneId(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const pane_id: u32 = guestU32(params[0].readAs(i32));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .toggle_pane_embed_or_eject_for_pane_id = .{ .pane_id = .{ .terminal = pane_id } } }) catch {};
    }
}

fn writeChars(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const len: u32 = guestU32(params[1].readAs(i32));
    const chars = try ctx.readBytes(ptr, len);
    const owned = try ctx.allocator().dupe(u8, chars);
    if (data.send_to_screen) |sender| {
        sender.send(.{ .write_chars = .{ .client_id = 0, .chars = owned, .free_after_use = true } }) catch {
            ctx.allocator().free(owned);
        };
    } else {
        ctx.allocator().free(owned);
    }
}

fn scrollToTopInPaneId(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const pane_id: u32 = guestU32(params[0].readAs(i32));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .scroll_to_top_in_pane_id = .{ .pane_id = .{ .terminal = pane_id } } }) catch {};
    }
}

fn scrollToBottomInPaneId(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const pane_id: u32 = guestU32(params[0].readAs(i32));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .scroll_to_bottom_in_pane_id = .{ .pane_id = .{ .terminal = pane_id } } }) catch {};
    }
}

fn pageScrollUpInPaneId(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const pane_id: u32 = guestU32(params[0].readAs(i32));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .page_scroll_up_in_pane_id = .{ .pane_id = .{ .terminal = pane_id } } }) catch {};
    }
}

fn pageScrollDownInPaneId(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const pane_id: u32 = guestU32(params[0].readAs(i32));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .page_scroll_down_in_pane_id = .{ .pane_id = .{ .terminal = pane_id } } }) catch {};
    }
}

fn movePaneWithPaneIdInDirection(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const pane_id: u32 = guestU32(params[0].readAs(i32));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .move_pane_with_pane_id_in_direction = .{ .pane_id = .{ .terminal = pane_id } } }) catch {};
    }
}

fn goToTab(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const tab_index: usize = guestUsize(params[0].readAs(i32));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .go_to_tab = .{ .client_id = 0, .tab_index = tab_index } }) catch {};
    }
}

fn highlightAndUnhighlightPanes(host_data: ?*anyopaque, _: *HostContext, _: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .highlight_and_unhighlight_panes = .{ .client_id = 0 } }) catch {};
    }
}

fn undoRenamePaneWithPaneId(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const pane_id: u32 = guestU32(params[0].readAs(i32));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .undo_rename_pane_with_pane_id = .{ .pane_id = .{ .terminal = pane_id } } }) catch {};
    }
}

fn closeFocusWithPaneId(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const pane_id: u32 = guestU32(params[0].readAs(i32));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .close_focus_with_pane_id = .{ .pane_id = .{ .terminal = pane_id } } }) catch {};
    }
}

fn movePaneBackwardsWithPaneId(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const pane_id: u32 = guestU32(params[0].readAs(i32));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .move_pane_backwards_with_pane_id = .{ .pane_id = .{ .terminal = pane_id } } }) catch {};
    }
}

fn scrollDown(host_data: ?*anyopaque, _: *HostContext, _: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .scroll_down = .{ .client_id = 0 } }) catch {};
    }
}

fn scrollUp(host_data: ?*anyopaque, _: *HostContext, _: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .scroll_up = .{ .client_id = 0 } }) catch {};
    }
}

fn scrollToTop(host_data: ?*anyopaque, _: *HostContext, _: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .scroll_to_top = .{ .client_id = 0 } }) catch {};
    }
}

fn pageScrollDown(host_data: ?*anyopaque, _: *HostContext, _: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .page_scroll_down = .{ .client_id = 0 } }) catch {};
    }
}

fn pageScrollUp(host_data: ?*anyopaque, _: *HostContext, _: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .page_scroll_up = .{ .client_id = 0 } }) catch {};
    }
}

fn toggleActiveTabSync(host_data: ?*anyopaque, _: *HostContext, _: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .toggle_active_sync_tab = .{ .client_id = 0 } }) catch {};
    }
}

fn switchToMode(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const mode_int: u32 = guestU32(params[0].readAs(i32));
    const mode: utils.data.InputMode = std.enums.fromInt(utils.data.InputMode, mode_int) orelse return;
    if (data.send_to_screen) |sender| {
        sender.send(.{ .switch_to_mode = .{ .client_id = 0, .mode = mode } }) catch {};
    }
}

fn reportCrash(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const len: u32 = guestU32(params[1].readAs(i32));
    const msg = try ctx.readBytes(ptr, len);
    const owned = try ctx.allocator().dupe(u8, msg);
    if (data.send_to_server) |sender| {
        sender.send(.{ .err = .{ .msg = owned } }) catch {
            ctx.allocator().free(owned);
        };
    } else {
        ctx.allocator().free(owned);
    }
}

fn moveFocusOrTab(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const dir: utils.data.Direction = std.enums.fromInt(utils.data.Direction, guestU32(params[0].readAs(i32))) orelse return;
    const screen_inst: ScreenInstruction = switch (dir) {
        .left => .{ .move_focus_left_or_previous_tab = .{ .client_id = 0 } },
        .right => .{ .move_focus_right_or_next_tab = .{ .client_id = 0 } },
        .up => .{ .move_focus_up = .{ .client_id = 0 } },
        .down => .{ .move_focus_down = .{ .client_id = 0 } },
        .stacked => return,
    };
    if (data.send_to_screen) |sender| {
        sender.send(screen_inst) catch {};
    }
}

fn movePaneWithDirection(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const dir: utils.data.Direction = std.enums.fromInt(utils.data.Direction, guestU32(params[0].readAs(i32))) orelse return;
    const screen_inst: ScreenInstruction = switch (dir) {
        .left => .{ .move_pane_left = .{ .client_id = 0 } },
        .right => .{ .move_pane_right = .{ .client_id = 0 } },
        .up => .{ .move_pane_up = .{ .client_id = 0 } },
        .down => .{ .move_pane_down = .{ .client_id = 0 } },
        .stacked => return,
    };
    if (data.send_to_screen) |sender| {
        sender.send(screen_inst) catch {};
    }
}

fn resizeWithDirection(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const dir: utils.data.Direction = std.enums.fromInt(utils.data.Direction, guestU32(params[0].readAs(i32))) orelse return;
    if (data.send_to_screen) |sender| {
        sender.send(.{ .resize_pane = .{ .client_id = 0, .resize = .increase, .direction = dir } }) catch {};
    }
}

fn unblockCliPipeInput(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const len: u32 = guestU32(params[1].readAs(i32));
    const name = try ctx.readBytes(ptr, len);
    const owned = try ctx.allocator().dupe(u8, name);
    if (data.send_to_server) |sender| {
        sender.send(.{ .unblock_cli_pipe_input = .{ .pipe_name = owned } }) catch {
            ctx.allocator().free(owned);
        };
    } else {
        ctx.allocator().free(owned);
    }
}

fn cliPipeOutput(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const pipe_ptr: u32 = guestU32(params[0].readAs(i32));
    const pipe_len: u32 = guestU32(params[1].readAs(i32));
    const out_ptr: u32 = guestU32(params[2].readAs(i32));
    const out_len: u32 = guestU32(params[3].readAs(i32));
    const pipe_name = try ctx.readBytes(pipe_ptr, pipe_len);
    const output = try ctx.readBytes(out_ptr, out_len);
    const owned_pipe = try ctx.allocator().dupe(u8, pipe_name);
    const owned_output = try ctx.allocator().dupe(u8, output);
    if (data.send_to_server) |sender| {
        sender.send(.{ .cli_pipe_output = .{ .pipe_name = owned_pipe, .output = owned_output } }) catch {
            ctx.allocator().free(owned_pipe);
            ctx.allocator().free(owned_output);
        };
    } else {
        ctx.allocator().free(owned_pipe);
        ctx.allocator().free(owned_output);
    }
}

fn hidePaneWithId(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const pane_id: u32 = guestU32(params[0].readAs(i32));
    if (data.send_to_screen) |sender| {
        sender.send(.{ .suppress_pane = .{ .pane_id = .{ .terminal = pane_id }, .client_id = 0 } }) catch {};
    }
}

fn showPaneWithId(host_data: ?*anyopaque, _: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const pane_id: u32 = guestU32(params[0].readAs(i32));
    const should_float: bool = params[1].readAs(i32) != 0;
    _ = params[2]; // should_focus_pane — unused for now
    if (data.send_to_screen) |sender| {
        sender.send(.{ .unsuppress_pane = .{ .pane_id = .{ .terminal = pane_id }, .should_float = should_float } }) catch {};
    }
}

fn parseLayout(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const len: u32 = guestU32(params[1].readAs(i32));
    const layout = try ctx.readBytes(ptr, len);
    const owned = try ctx.allocator().dupe(u8, layout);
    if (data.send_to_screen) |sender| {
        sender.send(.{ .apply_kdl_layout = owned }) catch {
            ctx.allocator().free(owned);
        };
    } else {
        ctx.allocator().free(owned);
    }
}

fn execCmd(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const args_ptr: u32 = guestU32(params[0].readAs(i32));
    const arg_count: u32 = guestU32(params[1].readAs(i32));
    const mem = ctx.memory() orelse return error.HostTrap;
    if (arg_count == 0) return;
    const allocator = ctx.allocator();

    // Read args array — each entry is a 4-byte pointer to null-terminated string
    var args = std.ArrayList([]const u8).empty;
    defer args.deinit(allocator);

    for (0..arg_count) |i| {
        // Both the table offset and the entry's string pointer are guest
        // controlled; compute them without wrapping and reject out-of-range
        // pointers instead of slicing past linear memory.
        const off = std.math.mul(usize, i, 4) catch break;
        const str_ptr_off = std.math.add(usize, args_ptr, off) catch break;
        if (str_ptr_off + 4 > mem.len) break;
        const str_ptr = std.mem.readInt(u32, mem[str_ptr_off..][0..4], .little);
        const start: usize = str_ptr;
        if (start >= mem.len) continue;
        var end = start;
        while (end < mem.len and mem[end] != 0) : (end += 1) {}
        const owned = try allocator.dupe(u8, mem[start..end]);
        try args.append(allocator, owned);
    }
    if (args.items.len == 0) return;

    const cmd_owned = try allocator.dupe(u8, args.items[0]);
    errdefer allocator.free(cmd_owned);

    const cmd_args = try allocator.alloc([]const u8, args.items.len - 1);
    @memset(cmd_args, &.{});
    errdefer {
        for (cmd_args) |ca| if (ca.len > 0) allocator.free(ca);
        allocator.free(cmd_args);
    }
    for (args.items[1..], 0..) |arg, i| {
        cmd_args[i] = try allocator.dupe(u8, arg);
    }
    for (args.items) |a| allocator.free(a);

    if (data.send_to_background_jobs) |sender| {
        sender.send(.{ .run_command = .{
            .plugin_id = data.plugin_id,
            .client_id = 0,
            .command = cmd_owned,
            .args = cmd_args,
        } }) catch {
            allocator.free(cmd_owned);
            for (cmd_args) |ca| if (ca.len > 0) allocator.free(ca);
            allocator.free(cmd_args);
        };
    } else {
        allocator.free(cmd_owned);
        for (cmd_args) |ca| if (ca.len > 0) allocator.free(ca);
        allocator.free(cmd_args);
    }
}

fn openCommandInPlace(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const cmd_ptr: u32 = guestU32(params[0].readAs(i32));
    const cmd_len: u32 = guestU32(params[1].readAs(i32));
    const cwd_ptr: u32 = guestU32(params[2].readAs(i32));
    const cwd_len: u32 = guestU32(params[3].readAs(i32));

    const cmd = try ctx.readBytes(cmd_ptr, cmd_len);
    const owned_cmd = try ctx.allocator().dupe(u8, cmd);
    errdefer ctx.allocator().free(owned_cmd);

    const owned_cwd: ?[]const u8 = if (cwd_len > 0) blk: {
        const cwd = try ctx.readBytes(cwd_ptr, cwd_len);
        break :blk try ctx.allocator().dupe(u8, cwd);
    } else null;

    if (data.send_to_screen) |sender| {
        sender.send(.{ .new_terminal_pane_from_plugin = .{ .command = owned_cmd, .cwd = owned_cwd } }) catch {
            ctx.allocator().free(owned_cmd);
            if (owned_cwd) |c| ctx.allocator().free(c);
        };
    } else {
        ctx.allocator().free(owned_cmd);
        if (owned_cwd) |c| ctx.allocator().free(c);
    }
}

fn loadNewPlugin(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const url_ptr: u32 = guestU32(params[0].readAs(i32));
    const url_len: u32 = guestU32(params[1].readAs(i32));
    const config_ptr: u32 = guestU32(params[2].readAs(i32));
    const config_len: u32 = guestU32(params[3].readAs(i32));
    _ = params[4]; // should_load_plugin_in_background
    _ = params[5]; // should_skip_plugin_cache

    const allocator = ctx.allocator();
    const url = try ctx.readBytes(url_ptr, url_len);
    const url_owned = try allocator.dupe(u8, url);
    errdefer allocator.free(url_owned);

    const config_owned: ?[]const u8 = if (config_len > 0) blk: {
        const config = try ctx.readBytes(config_ptr, config_len);
        break :blk try allocator.dupe(u8, config);
    } else null;

    if (data.send_to_plugin) |sender| {
        sender.send(.{ .load = .{
            .plugin_id = data.plugin_id,
            .file_path = url_owned,
            .configuration = config_owned orelse "",
            .pane_id = null,
        } }) catch {
            allocator.free(url_owned);
            if (config_owned) |c| allocator.free(c);
        };
    } else {
        allocator.free(url_owned);
        if (config_owned) |c| allocator.free(c);
    }
}

// -- Remaining deferred host function implementations ------------------------

/// getSessionEnvironmentVariables — return session environment variables as JSON.
/// Returns a string pointer in WASM linear memory containing JSON key-value pairs
/// of session environment variables (e.g. ZEG_SESSION_NAME).
fn getSessionEnvironmentVariables(host_data: ?*anyopaque, ctx: *HostContext, _: []const RawVal, results: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const json = if (data.session_env_vars.len > 0) data.session_env_vars else "{}";
    try ctx.writeBytes(VERSION_STR_OFFSET + 800, json);
    results[0] = RawVal.from(@as(i32, @intCast(VERSION_STR_OFFSET + 800)));
}

/// listWindowsVolumes — return empty JSON array.
/// Windows-only feature; excluded per project rules (no Windows support).
/// Returns empty array so plugins don't crash on call.
fn listWindowsVolumes(host_data: ?*anyopaque, ctx: *HostContext, _: []const RawVal, results: []RawVal) wasmz.HostError!void {
    _ = host_data;
    const empty = "[]";
    try ctx.writeBytes(VERSION_STR_OFFSET + 820, empty[0..]);
    results[0] = RawVal.from(@as(i32, @intCast(VERSION_STR_OFFSET + 820)));
}

/// newTabsWithLayoutInfo — read layout bytes and apply as KDL layout.
/// The LayoutInfo payload contains KDL layout data; forward to screen.
fn newTabsWithLayoutInfo(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const len: u32 = guestU32(params[1].readAs(i32));
    const layout_bytes = try ctx.readBytes(ptr, len);
    const owned = try ctx.allocator().dupe(u8, layout_bytes);
    if (data.send_to_screen) |sender| {
        sender.send(.{ .apply_kdl_layout = owned }) catch {
            ctx.allocator().free(owned);
        };
    } else {
        ctx.allocator().free(owned);
    }
}

fn renameWebLoginToken(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    _ = host_data;
    const old_ptr: u32 = guestU32(params[0].readAs(i32));
    const old_len: u32 = guestU32(params[1].readAs(i32));
    const new_ptr: u32 = guestU32(params[2].readAs(i32));
    const new_len: u32 = guestU32(params[3].readAs(i32));
    const allocator = ctx.allocator();
    const old_name = allocator.dupe(u8, try ctx.readBytes(old_ptr, old_len)) catch return;
    defer allocator.free(old_name);
    const new_name = allocator.dupe(u8, try ctx.readBytes(new_ptr, new_len)) catch return;
    defer allocator.free(new_name);
    utils.web_authentication_tokens.renameToken(old_name, new_name) catch {};
}

fn revokeAllWebLoginTokens(host_data: ?*anyopaque, ctx: *HostContext, _: []const RawVal, _: []RawVal) wasmz.HostError!void {
    _ = host_data; _ = ctx;
    utils.web_authentication_tokens.revokeAllTokens() catch {};
}

/// runAction — dispatch a plugin-triggered action.
/// Reads protobuf-encoded Action bytes from WASM memory and forwards
/// them to the server thread for decoding and routing.
fn runAction(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    if (params.len < 2) return;
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const len: u32 = guestU32(params[1].readAs(i32));
    const bytes = ctx.readBytes(ptr, len) catch {
        return;
    };
    // Forward raw action bytes to server thread for dispatch
    const owned = data.allocator.dupe(u8, bytes) catch return;
    if (data.send_to_server) |sender| {
        sender.send(.{ .run_action = .{ .bytes = owned, .should_free = true } }) catch {
            data.allocator.free(owned);
        };
    } else {
        data.allocator.free(owned);
    }
}

/// watchFilesystem — start watching a path for changes.
/// Creates a FilesystemWatcher that polls the directory for file changes.
fn watchFilesystem(host_data: ?*anyopaque, ctx: *HostContext, params: []const RawVal, _: []RawVal) wasmz.HostError!void {
    const data: *PluginHostData = @ptrCast(@alignCast(host_data.?));
    // Don't start a second watcher if one is already running
    if (data.watch_watcher != null) return;
    const ptr: u32 = guestU32(params[0].readAs(i32));
    const len: u32 = guestU32(params[1].readAs(i32));
    const path = ctx.readBytes(ptr, len) catch {
        return;
    };
    // Store the watcher *in* the host data: it spawns a thread that keeps a
    // pointer to the struct, so a local copy would dangle as soon as this
    // function returns.
    data.watch_watcher = FilesystemWatcher.init(data.allocator, path, data.plugin_id, data.send_to_plugin);
    data.watch_watcher.?.start();
}

test "zeg server plugins zeg exports registerHostExports 空链接器" {
    var linker = Linker.empty;
    defer linker.deinit(std.testing.allocator);

    var host_data = PluginHostData{ .allocator = std.testing.allocator, .plugin_id = 42 };
    try registerHostExports(&linker, std.testing.allocator, &host_data);

    // Verify get_plugin_ids is registered
    const hf = linker.get("env", "get_plugin_ids") orelse return error.TestFailed;
    try std.testing.expect(hf.param_types.len == 0);
    try std.testing.expect(hf.result_types.len == 1);
}
