/// Route — message routing between threads.
///
/// Handles IPC frame reading, keybind lookup, and Action→Instruction dispatch.
const std = @import("std");
const utils = @import("utils");
const thread_bus = @import("thread_bus.zig");
const ThreadSenders = thread_bus.ThreadSenders;

const ClientToServerMsg = utils.ipc.ClientToServerMsg;
const IpcAction = utils.ipc.Action;
const Action = utils.input.actions.Action;
const InputMode = utils.data.InputMode;
const Keybinds = utils.input.keybinds.Keybinds;
const RunPluginOrAlias = utils.input.actions.RunPluginOrAlias;
const StringMapEntry = utils.ipc.common.StringMapEntry;
const TiledPaneLayout = utils.ipc.common.TiledPaneLayout;

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

/// Modes whose status bar shows a secondary-menu title. Unbound keys in these
/// modes flash that title instead of silently doing nothing. Inline text
/// inputs (rename, session title, prompt) are excluded because ordinary typing
/// is their normal input, not a menu selection.
fn isSecondaryMenuMode(mode: InputMode) bool {
    return switch (mode) {
        .normal, .locked, .rename_tab, .rename_pane, .session_title, .prompt => false,
        else => true,
    };
}

/// Extract the file_path from a RunPluginOrAlias, if directly available.
/// For `zeg` tags the tag is resolved against the plugin data dir and the
/// executable directory (see resolvePluginTag). Returns a slice owned by the
/// caller: for file locations it borrows the IPC arena (caller must dupe);
/// for zeg tags it is freshly allocated.
fn resolvePluginFilePath(allocator: std.mem.Allocator, plugin: RunPluginOrAlias) ?[]const u8 {
    return switch (plugin) {
        .plugin => |p| switch (p.location.location_type) {
            .file => p.location.file_path,
            .zeg => if (p.location.zeg_tag) |tag| blk: {
                const exe_dir: ?[]const u8 = if (std.c.getenv("ZEG_EXE_PATH")) |ep| std.mem.span(ep) else null;
                break :blk utils.input.plugins.resolvePluginTag(allocator, tag.tag, exe_dir);
            } else null,
            .remote => null,
        },
        .alias => |a| blk: {
            if (a.run_plugin) |rp| break :blk resolvePluginFilePath(allocator, .{ .plugin = rp });
            // A keybind/layout may name a location directly (e.g.
            // `LaunchOrFocusPlugin "zeg:tab-bar"` or `"file:/path.wasm"`).
            if (std.mem.startsWith(u8, a.name, "file:")) {
                break :blk allocator.dupe(u8, a.name["file:".len..]) catch null;
            }
            if (std.mem.startsWith(u8, a.name, "http://") or std.mem.startsWith(u8, a.name, "https://")) {
                break :blk null;
            }
            const exe_dir: ?[]const u8 = if (std.c.getenv("ZEG_EXE_PATH")) |ep| std.mem.span(ep) else null;
            // `zeg:` / `zeg:` prefixes are stripped by resolvePluginTag.
            break :blk utils.input.plugins.resolvePluginTag(allocator, a.name, exe_dir);
        },
    };
}

/// Resolve a plugin for the CLI client; on failure, unblock the client so it
/// doesn't hang waiting for a response that will never come.
fn resolvePluginOrUnblock(allocator: std.mem.Allocator, senders: ThreadSenders, client_id: u16, plugin: RunPluginOrAlias) ?[]const u8 {
    const fp = resolvePluginFilePath(allocator, plugin) orelse {
        _ = senders.sendToServer(.{ .unblock_input_thread = .{ .client_id = client_id } }) catch {};
        return null;
    };
    return fp;
}

/// Extract the plugin user configuration from a RunPluginOrAlias.
fn getPluginConfiguration(plugin: RunPluginOrAlias) ?utils.ipc.common.PluginUserConfiguration {
    return switch (plugin) {
        .plugin => |p| p.configuration,
        .alias => |a| a.configuration orelse (if (a.run_plugin) |rp| rp.configuration else null),
    };
}

/// Serialize a plugin user configuration (key/value pairs) into a JSON object
/// string like `{"key":"value"}` — the format plugins receive as config.
/// Returns null when there are no entries.
fn serializePluginConfiguration(allocator: std.mem.Allocator, config: utils.ipc.common.PluginUserConfiguration) !?[]u8 {
    if (config.configuration.len == 0) return null;
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    try buf.append(allocator, '{');
    for (config.configuration, 0..) |entry, i| {
        if (i > 0) try buf.append(allocator, ',');
        try buf.print(allocator, "\"{s}\":\"{s}\"", .{ entry.key, entry.value });
    }
    try buf.append(allocator, '}');
    return try buf.toOwnedSlice(allocator);
}

/// Serialize a TiledPaneLayout tree into a KDL format ArrayList.
fn serializePaneLayoutToKdl(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, layout: TiledPaneLayout, depth: usize) !void {
    const indent = "    ";
    for (0..depth) |_| try buf.appendSlice(allocator, indent);
    try buf.appendSlice(allocator, "pane");

    switch (layout.children_split_direction) {
        .horizontal => try buf.appendSlice(allocator, " split_direction=\"horizontal\""),
        .vertical => try buf.appendSlice(allocator, " split_direction=\"vertical\""),
    }

    if (layout.name) |name| {
        try buf.print(allocator, " name=\"{s}\"", .{name});
    }

    if (layout.run) |run| {
        switch (run) {
            .command => |cmd| {
                try buf.print(allocator, " command=\"{s}\"", .{cmd.command});
            },
            .plugin => |plugin_or_alias| {
                const file_path = switch (plugin_or_alias) {
                    .plugin => |rp| rp.location.file_path,
                    .alias => |a| if (a.run_plugin) |rp| rp.location.file_path else null,
                };
                if (file_path) |fp| {
                    try buf.print(allocator, " plugin location=\"{s}\"", .{fp});
                }
            },
            .edit_file => |edit| {
                try buf.print(allocator, " command=\"{s}\"", .{edit.file_path});
            },
            .cwd => |cwd| {
                try buf.print(allocator, " command=\"bash\" cwd=\"{s}\"", .{cwd});
            },
        }
    }

    if (layout.children.len > 0) {
        try buf.appendSlice(allocator, " {\n");
        for (layout.children) |child| {
            try serializePaneLayoutToKdl(buf, allocator, child, depth + 1);
            try buf.appendSlice(allocator, "\n");
        }
        for (0..depth) |_| try buf.appendSlice(allocator, indent);
        try buf.appendSlice(allocator, "}");
    }
}

// ---------------------------------------------------------------------------
// convertIpcAction — IPC → internal Action
// ---------------------------------------------------------------------------

/// Convert IPC StringMapEntry array to an optional StringHashMap.
fn convertStringMapEntries(allocator: std.mem.Allocator, entries: []const StringMapEntry) !?std.StringHashMap([]const u8) {
    if (entries.len == 0) return null;
    var map = std.StringHashMap([]const u8).init(allocator);
    errdefer map.deinit();
    for (entries) |entry| {
        try map.put(entry.key, entry.value);
    }
    return map;
}

/// Dummy action referenced by skip_confirm conversions — its payload is ignored
/// by routeAction (which treats skip_confirm as deny). Process-static, no leak.
var skip_confirm_dummy_action: Action = .no_op;

/// Convert an IPC (common_types) Action to an internal (input.actions) Action.
fn convertIpcAction(allocator: std.mem.Allocator, ipc: IpcAction) !Action {
    return switch (ipc) {
        .quit => Action.quit,
        .write => |w| Action{ .write = .{
            .key_with_modifier = w.key_with_modifier,
            .bytes = w.bytes,
            .is_kitty_keyboard_protocol = w.is_kitty_keyboard_protocol,
        } },
        .write_chars => |w| Action{ .write_chars = .{ .chars = w.chars } },
        .write_to_pane_id => |w| Action{ .write_to_pane_id = .{
            .bytes = w.bytes,
            .pane_id = w.pane_id,
        } },
        .write_chars_to_pane_id => |w| Action{ .write_chars_to_pane_id = .{
            .chars = w.chars,
            .pane_id = w.pane_id,
        } },
        .paste => |p| Action{ .paste = .{
            .chars = p.chars,
            .pane_id = p.pane_id,
        } },
        .switch_to_mode => |s| Action{ .switch_to_mode = .{ .input_mode = s.input_mode } },
        .switch_mode_for_all_clients => |s| Action{ .switch_mode_for_all_clients = .{ .input_mode = s.input_mode } },
        .resize => |r| Action{ .resize = .{ .resize = r.resize, .direction = r.direction } },
        .focus_next_pane => Action.focus_next_pane,
        .focus_previous_pane => Action.focus_previous_pane,
        .switch_focus => Action.switch_focus,
        .move_focus => |m| Action{ .move_focus = .{ .direction = m.direction } },
        .move_focus_or_tab => |m| Action{ .move_focus_or_tab = .{ .direction = m.direction } },
        .move_pane => |m| Action{ .move_pane = .{ .direction = m.direction } },
        .move_pane_backwards => Action.move_pane_backwards,
        .clear_screen => Action.clear_screen,
        .dump_screen => |d| Action{ .dump_screen = .{
            .file_path = d.file_path,
            .include_scrollback = d.include_scrollback,
            .pane_id = d.pane_id,
            .ansi = d.ansi,
        } },
        .dump_layout => Action.dump_layout,
        .save_session => Action.save_session,
        .scroll_up => Action.scroll_up,
        .scroll_up_at => |s| Action{ .scroll_up_at = .{ .position = utils.position.Position.init(s.position.line, @intCast(s.position.column)) } },
        .scroll_down => Action.scroll_down,
        .scroll_down_at => |s| Action{ .scroll_down_at = .{ .position = utils.position.Position.init(s.position.line, @intCast(s.position.column)) } },
        .scroll_to_bottom => Action.scroll_to_bottom,
        .scroll_to_top => Action.scroll_to_top,
        .page_scroll_up => Action.page_scroll_up,
        .page_scroll_down => Action.page_scroll_down,
        .half_page_scroll_up => Action.half_page_scroll_up,
        .half_page_scroll_down => Action.half_page_scroll_down,
        .toggle_focus_fullscreen => Action.toggle_focus_fullscreen,
        .toggle_pane_frames => Action.toggle_pane_frames,
        .toggle_active_sync_tab => Action.toggle_active_sync_tab,
        .toggle_explorer => Action.toggle_explorer,
        .new_pane => |n| Action{ .new_pane = .{
            .direction = n.direction,
            .pane_name = n.pane_name,
            .start_suppressed = n.start_suppressed,
        } },
        .new_blocking_pane => |n| Action{ .new_blocking_pane = .{
            .placement = n.placement,
            .pane_name = n.pane_name,
            .command = n.command,
            .unblock_condition = n.unblock_condition,
            .near_current_pane = n.near_current_pane,
            .tab_id = n.tab_id,
        } },
        .edit_file => |e| Action{ .edit_file = .{
            .payload = .{
                .path = e.payload.file_to_open,
                .line_number = if (e.payload.line_number) |n| @as(usize, @intCast(n)) else null,
                .cwd = e.payload.cwd,
                .originating_plugin = e.payload.originating_plugin,
            },
            .direction = e.direction,
            .floating = e.floating,
            .in_place = e.in_place,
            .start_suppressed = e.start_suppressed,
            .coordinates = e.coordinates,
            .near_current_pane = e.near_current_pane,
            .close_replaced_pane = e.close_replaced_pane,
            .tab_id = e.tab_id,
            .target_role = e.target_role,
            .source_pane = e.source_pane,
        } },
        .new_floating_pane => |n| Action{ .new_floating_pane = .{
            .command = n.command,
            .pane_name = n.pane_name,
            .coordinates = n.coordinates,
            .near_current_pane = n.near_current_pane,
            .tab_id = n.tab_id,
        } },
        .new_tiled_pane => |n| Action{ .new_tiled_pane = .{
            .direction = n.direction,
            .command = n.command,
            .pane_name = n.pane_name,
            .near_current_pane = n.near_current_pane,
            .borderless = n.borderless,
            .tab_id = n.tab_id,
        } },
        .new_in_place_pane => |n| Action{ .new_in_place_pane = .{
            .command = n.command,
            .pane_name = n.pane_name,
            .near_current_pane = n.near_current_pane,
            .pane_id_to_replace = n.pane_id_to_replace,
            .close_replaced_pane = n.close_replaced_pane,
            .tab_id = n.tab_id,
        } },
        .new_stacked_pane => |n| Action{ .new_stacked_pane = .{
            .command = n.command,
            .pane_name = n.pane_name,
            .near_current_pane = n.near_current_pane,
            .tab_id = n.tab_id,
        } },
        .toggle_fullscreen_by_pane_id => |t| Action{ .toggle_focus_fullscreen_by_pane_id = .{ .pane_id = t.pane_id } },
        .toggle_pane_embed_or_floating => Action.toggle_pane_embed_or_floating,
        .toggle_floating_panes => Action.toggle_floating_panes,
        .toggle_floating_panes_visibility => Action.toggle_floating_panes_visibility,
        .toggle_floating_tile => Action.toggle_floating_tile,
        .show_floating_panes => |s| Action{ .show_floating_panes = .{ .tab_id = s.tab_id } },
        .hide_floating_panes => |h| Action{ .hide_floating_panes = .{ .tab_id = h.tab_id } },
        .are_floating_panes_visible => |a| Action{ .are_floating_panes_visible = .{ .tab_id = a.tab_id } },
        .close_focus => Action.close_focus,
        .pane_name_input => |p| Action{ .pane_name_input = .{ .input = p.input } },
        .undo_rename_pane => Action.undo_rename_pane,
        .new_tab => |n| Action{ .new_tab = .{
            .tiled_layout = null,
            .floating_layouts = &.{},
            .swap_tiled_layouts = null,
            .swap_floating_layouts = null,
            .tab_name = n.tab_name,
            .should_change_focus_to_new_tab = n.should_change_focus_to_new_tab,
            .cwd = n.cwd,
            .initial_panes = if (n.initial_panes.len > 0) n.initial_panes else null,
            .first_pane_unblock_condition = n.first_pane_unblock_condition,
        } },
        .no_op => Action.no_op,
        .go_to_next_tab => Action.go_to_next_tab,
        .go_to_previous_tab => Action.go_to_previous_tab,
        .close_tab => Action.close_tab,
        .go_to_tab => |g| Action{ .go_to_tab = .{ .index = g.index } },
        .go_to_tab_name => |g| Action{ .go_to_tab_name = .{ .name = g.name, .create = g.create } },
        .toggle_tab => Action.toggle_tab,
        .tab_name_input => |t| Action{ .tab_name_input = .{ .input = t.input } },
        .undo_rename_tab => Action.undo_rename_tab,
        .move_tab => |m| Action{ .move_tab = .{ .direction = m.direction } },
        .run => |r| Action{ .run = .{ .command = r.command, .near_current_pane = r.near_current_pane } },
        .set_pane_color => |s| Action{ .set_pane_color = .{ .pane_id = s.pane_id, .fg = s.fg, .bg = s.bg } },
        .detach => Action.detach,
        .set_dark_theme => Action.set_dark_theme,
        .set_light_theme => Action.set_light_theme,
        .toggle_theme => Action.toggle_theme,
        .switch_session => |s| Action{ .switch_session = .{
            .name = s.name,
            .tab_position = s.tab_position,
            .pane_id = if (s.pane_id) |pid| .{ pid.pane_id, pid.is_plugin } else null,
            .layout = if (s.layout) |l| blk: {
                if (l.file_path) |fp| break :blk .{ .installed = fp };
                if (l.builtin_name) |bn| break :blk .{ .default_layout = bn };
                break :blk null;
            } else null,
            .cwd = s.cwd,
        } },
        .launch_or_focus_plugin => |l| Action{ .launch_or_focus_plugin = .{
            .plugin = l.plugin,
            .should_float = l.should_float,
            .move_to_focused_tab = l.move_to_focused_tab,
            .should_open_in_place = l.should_open_in_place,
            .close_replaced_pane = l.close_replaced_pane,
            .skip_cache = l.skip_cache,
            .tab_id = l.tab_id,
        } },
        .launch_plugin => |l| Action{ .launch_plugin = .{
            .plugin = l.plugin,
            .should_float = l.should_float,
            .should_open_in_place = l.should_open_in_place,
            .close_replaced_pane = l.close_replaced_pane,
            .skip_cache = l.skip_cache,
            .cwd = l.cwd,
            .tab_id = l.tab_id,
        } },
        .mouse_event => |m| Action{ .mouse_event = .{
            .event = .{
                .event_type = @fromBackingInt(@intCast(@backingInt(m.event.event_type))),
                .left = m.event.left,
                .right = m.event.right,
                .middle = m.event.middle,
                .wheel_up = m.event.wheel_up,
                .wheel_down = m.event.wheel_down,
                .shift = m.event.shift,
                .alt = m.event.alt,
                .ctrl = m.event.ctrl,
                .position = .{ .line = m.event.position.line, .column = @intCast(m.event.position.column) },
            },
        } },
        .copy => Action.copy,
        .confirm => Action.confirm,
        .deny => Action.deny,
        .skip_confirm => Action{ .skip_confirm = .{ .action = &skip_confirm_dummy_action } },
        .search_input => |s| Action{ .search_input = .{ .input = s.input } },
        .search => |s| Action{ .search = .{ .direction = switch (s.direction) {
            .down => .down,
            .up => .up,
        } } },
        .search_toggle_option => |s| Action{ .search_toggle_option = .{
            .option = @fromBackingInt(@intCast(@backingInt(s.option))),
        } },
        .toggle_mouse_mode => Action.toggle_mouse_mode,
        .previous_swap_layout => Action.previous_swap_layout,
        .next_swap_layout => Action.next_swap_layout,
        .override_layout => |o| Action{ .override_layout = .{
            .tabs = o.tabs,
            .retain_existing_terminal_panes = o.retain_existing_terminal_panes,
            .retain_existing_plugin_panes = o.retain_existing_plugin_panes,
            .apply_only_to_active_tab = o.apply_only_to_active_tab,
        } },
        .query_tab_names => Action.query_tab_names,
        .new_tiled_plugin_pane => |n| Action{ .new_tiled_plugin_pane = .{
            .plugin = n.plugin,
            .pane_name = n.pane_name,
            .skip_cache = n.skip_cache,
            .cwd = n.cwd,
            .tab_id = n.tab_id,
        } },
        .new_floating_plugin_pane => |n| Action{ .new_floating_plugin_pane = .{
            .plugin = n.plugin,
            .pane_name = n.pane_name,
            .skip_cache = n.skip_cache,
            .cwd = n.cwd,
            .coordinates = n.coordinates,
            .tab_id = n.tab_id,
        } },
        .new_in_place_plugin_pane => |n| Action{ .new_in_place_plugin_pane = .{
            .plugin = n.plugin,
            .pane_name = n.pane_name,
            .skip_cache = n.skip_cache,
            .close_replaced_pane = n.close_replaced_pane,
            .tab_id = n.tab_id,
        } },
        .start_or_reload_plugin => |s| Action{ .start_or_reload_plugin = .{ .plugin = s.plugin } },
        .close_terminal_pane => |c| Action{ .close_terminal_pane = .{ .pane_id = c.pane_id } },
        .close_plugin_pane => |c| Action{ .close_plugin_pane = .{ .pane_id = c.pane_id } },
        .focus_terminal_pane_with_id => |f| Action{ .focus_terminal_pane_with_id = .{
            .pane_id = f.pane_id,
            .should_float_if_hidden = f.should_float_if_hidden,
            .should_be_in_place_if_hidden = f.should_be_in_place_if_hidden,
        } },
        .focus_plugin_pane_with_id => |f| Action{ .focus_plugin_pane_with_id = .{
            .pane_id = f.pane_id,
            .should_float_if_hidden = f.should_float_if_hidden,
            .should_be_in_place_if_hidden = f.should_be_in_place_if_hidden,
        } },
        .rename_terminal_pane => |r| Action{ .rename_terminal_pane = .{ .pane_id = r.pane_id, .name = r.name } },
        .rename_plugin_pane => |r| Action{ .rename_plugin_pane = .{ .pane_id = r.pane_id, .name = r.name } },
        .rename_tab => |r| Action{ .rename_tab = .{ .tab_index = r.tab_index, .name = r.name } },
        .go_to_tab_by_id => |g| Action{ .go_to_tab_by_id = .{ .id = g.id } },
        .close_tab_by_id => |c| Action{ .close_tab_by_id = .{ .id = c.id } },
        .rename_tab_by_id => |r| Action{ .rename_tab_by_id = .{ .id = r.id, .name = r.name } },
        .break_pane => Action.break_pane,
        .break_pane_right => Action.break_pane_right,
        .break_pane_left => Action.break_pane_left,
        .rename_session => |r| Action{ .rename_session = .{ .name = r.name } },
        .cli_pipe => |c| Action{ .cli_pipe = .{
            .pipe_id = c.pipe_id,
            .name = c.name,
            .payload = c.payload,
            .args = try convertStringMapEntries(allocator, c.args),
            .plugin = c.plugin,
            .configuration = try convertStringMapEntries(allocator, c.configuration),
            .launch_new = c.launch_new,
            .skip_cache = c.skip_cache,
            .floating = c.floating,
            .in_place = c.in_place,
            .cwd = c.cwd,
            .pane_title = c.pane_title,
        } },
        .keybind_pipe => |k| Action{ .keybind_pipe = .{
            .name = k.name,
            .payload = k.payload,
            .args = try convertStringMapEntries(allocator, k.args),
            .plugin = k.plugin,
            .plugin_id = k.plugin_id,
            .configuration = try convertStringMapEntries(allocator, k.configuration),
            .launch_new = k.launch_new,
            .skip_cache = k.skip_cache,
            .floating = k.floating,
            .in_place = k.in_place,
            .cwd = k.cwd,
            .pane_title = k.pane_title,
        } },
        .list_clients => Action.list_clients,
        .list_panes => |l| Action{ .list_panes = .{
            .show_tab = l.show_tab,
            .show_command = l.show_command,
            .show_state = l.show_state,
            .show_geometry = l.show_geometry,
            .show_all = l.show_all,
            .output_json = l.output_json,
        } },
        .list_tabs => |l| Action{ .list_tabs = .{
            .show_state = l.show_state,
            .show_dimensions = l.show_dimensions,
            .show_panes = l.show_panes,
            .show_layout = l.show_layout,
            .show_all = l.show_all,
            .output_json = l.output_json,
        } },
        .current_tab_info => |c| Action{ .current_tab_info = .{ .output_json = c.output_json } },
        .toggle_pane_pinned => Action.toggle_pane_pinned,
        .stack_panes => |s| Action{ .stack_panes = .{ .pane_ids = s.pane_ids } },
        .change_floating_pane_coordinates => |c| Action{ .change_floating_pane_coordinates = .{
            .pane_id = c.pane_id,
            .coordinates = c.coordinates,
        } },
        .toggle_pane_borderless => |t| Action{ .toggle_pane_borderless = .{ .pane_id = t.pane_id } },
        .set_pane_borderless => |s| Action{ .set_pane_borderless = .{ .pane_id = s.pane_id, .borderless = s.borderless } },
        .toggle_pane_in_group => Action.toggle_pane_in_group,
        .toggle_group_marking => Action.toggle_group_marking,
        .scroll_up_by_pane_id => |s| Action{ .scroll_up_by_pane_id = .{ .pane_id = s.pane_id } },
        .scroll_down_by_pane_id => |s| Action{ .scroll_down_by_pane_id = .{ .pane_id = s.pane_id } },
        .scroll_to_top_by_pane_id => |s| Action{ .scroll_to_top_by_pane_id = .{ .pane_id = s.pane_id } },
        .scroll_to_bottom_by_pane_id => |s| Action{ .scroll_to_bottom_by_pane_id = .{ .pane_id = s.pane_id } },
        .page_scroll_up_by_pane_id => |s| Action{ .page_scroll_up_by_pane_id = .{ .pane_id = s.pane_id } },
        .page_scroll_down_by_pane_id => |s| Action{ .page_scroll_down_by_pane_id = .{ .pane_id = s.pane_id } },
        .half_page_scroll_up_by_pane_id => |s| Action{ .half_page_scroll_up_by_pane_id = .{ .pane_id = s.pane_id } },
        .half_page_scroll_down_by_pane_id => |s| Action{ .half_page_scroll_down_by_pane_id = .{ .pane_id = s.pane_id } },
        .resize_by_pane_id => |r| Action{ .resize_by_pane_id = .{ .pane_id = r.pane_id, .resize = r.resize, .direction = r.direction } },
        .move_pane_by_pane_id => |m| Action{ .move_pane_by_pane_id = .{ .pane_id = m.pane_id, .direction = m.direction } },
        .move_pane_backwards_by_pane_id => |m| Action{ .move_pane_backwards_by_pane_id = .{ .pane_id = m.pane_id } },
        .clear_screen_by_pane_id => |c| Action{ .clear_screen_by_pane_id = .{ .pane_id = c.pane_id } },
        .toggle_pane_embed_or_floating_by_pane_id => |t| Action{ .toggle_pane_embed_or_floating_by_pane_id = .{ .pane_id = t.pane_id } },
        .close_focus_by_pane_id => |c| Action{ .close_focus_by_pane_id = .{ .pane_id = c.pane_id } },
        .rename_pane_by_pane_id => |r| Action{ .rename_pane_by_pane_id = .{ .pane_id = r.pane_id, .name = r.name } },
        .undo_rename_pane_by_pane_id => |u| Action{ .undo_rename_pane_by_pane_id = .{ .pane_id = u.pane_id } },
        .toggle_pane_pinned_by_pane_id => |t| Action{ .toggle_pane_pinned_by_pane_id = .{ .pane_id = t.pane_id } },
        .focus_pane_by_pane_id => |f| Action{ .focus_pane_by_pane_id = .{ .pane_id = f.pane_id } },
        .undo_rename_tab_by_tab_id => |u| Action{ .undo_rename_tab_by_tab_id = .{ .id = u.id } },
        .toggle_active_sync_tab_by_tab_id => |t| Action{ .toggle_active_sync_tab_by_tab_id = .{ .id = t.id } },
        .toggle_floating_panes_by_tab_id => |t| Action{ .toggle_floating_panes_by_tab_id = .{ .id = t.id } },
        .previous_swap_layout_by_tab_id => |p| Action{ .previous_swap_layout_by_tab_id = .{ .id = p.id } },
        .next_swap_layout_by_tab_id => |n| Action{ .next_swap_layout_by_tab_id = .{ .id = n.id } },
        .move_tab_by_tab_id => |m| Action{ .move_tab_by_tab_id = .{ .id = m.id, .direction = m.direction } },
    };
}

// ---------------------------------------------------------------------------
// routeAction — convert internal Action into thread instructions
// ---------------------------------------------------------------------------

/// Dispatch an Action to the appropriate thread(s).
/// If in search mode, exit to normal mode, updating route's current_mode
/// and notifying the screen and server.
///
/// NOTE: Body commented out because per-pane mode memory (pane_saved_modes
/// in ScreenThread) now handles mode restoration on focus change, making
/// the global exit notification redundant for tab switches. The search
/// cleanup (title restore, highlight clear) still happens in ScreenThread's
/// tab switch handlers via cancelSearchMode() which calls switch_to_mode
/// internally. Keep this function skeleton — it may be needed again if
/// testing reveals edge cases where per-pane restore isn't sufficient.
fn exitSearchMode(current_mode: *InputMode, senders: ThreadSenders, client_id: u16) !void {
    _ = senders;
    _ = client_id;
    if (current_mode.* != .search and current_mode.* != .enter_search) return;
    current_mode.* = .normal;
    // try senders.sendToScreen(.{ .switch_to_mode = .{ .client_id = client_id, .mode = .normal } });
    // try senders.sendToScreen(.{ .change_mode_for_all_clients = .{
    //     .mode = @intFromEnum(InputMode.normal),
    //     .previous_mode = @intFromEnum(InputMode.search),
    // } });
    // try senders.sendToServer(.{ .change_mode = .{ .client_id = client_id, .mode = @intFromEnum(InputMode.normal) } });
}

/// If currently in a secondary/action mode (pane, tab, move, resize, session),
/// switch back to normal mode. Used after actions that create new panes/tabs
/// so the submenu exits after execution.
fn exitActionModeToNormal(current_mode: *InputMode, senders: ThreadSenders, client_id: u16) !void {
    switch (current_mode.*) {
        .pane, .tab, .move, .resize, .session => {
            current_mode.* = .normal;
            if (senders.shared_mode) |sm| {
                sm.store(@intCast(@backingInt(InputMode.normal)), .monotonic);
            }
            try senders.sendToScreen(.{ .switch_to_mode = .{
                .client_id = client_id,
                .mode = .normal,
            } });
            try senders.sendToServer(.{ .change_mode = .{
                .client_id = client_id,
                .mode = @intCast(@backingInt(InputMode.normal)),
            } });
        },
        else => {},
    }
}

/// Reset the shared input mode to NORMAL before a client leaves the session.
///
/// Detaching does not end the session: the screen thread, its panes, the
/// per-pane saved modes and the shared mode atomic all survive, and the next
/// `zeg attach` (or another attached terminal) keeps resolving keys against
/// them. A detach triggered from a menu — `Ctrl o` then `d` in SESSION — must
/// therefore leave NORMAL behind: otherwise the menu stays latched, and the
/// first plain `d` after reattaching detaches again instead of reaching the
/// pane. Publishes to all three owners of the mode so a fresh route thread,
/// the screen and the clients' bottom bars agree.
fn resetModeBeforeLeaving(current_mode: *InputMode, previous_mode: *InputMode, senders: ThreadSenders, client_id: u16) !void {
    current_mode.* = .normal;
    previous_mode.* = .normal;
    if (senders.shared_mode) |sm| {
        sm.store(@intCast(@backingInt(InputMode.normal)), .monotonic);
    }
    try senders.sendToScreen(.{ .switch_to_mode = .{
        .client_id = client_id,
        .mode = .normal,
    } });
    try senders.sendToServer(.{ .change_mode = .{
        .client_id = client_id,
        .mode = @intCast(@backingInt(InputMode.normal)),
    } });
}

/// Quote an argument for `sh -c "..."` so spaces/special chars survive.
/// Single quotes each arg, escaping embedded single quotes as '\''.
fn shellQuote(allocator: std.mem.Allocator, arg: []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    try buf.append(allocator, '\'');
    var it = std.mem.splitScalar(u8, arg, '\'');
    var first = true;
    while (it.next()) |part| {
        if (!first) try buf.appendSlice(allocator, "'\\''");
        try buf.appendSlice(allocator, part);
        first = false;
    }
    try buf.append(allocator, '\'');
    return buf.toOwnedSlice(allocator);
}

/// Editor command from $VISUAL / $EDITOR, falling back to `vi`.
fn getEditorFromEnv() []const u8 {
    if (std.c.getenv("VISUAL")) |v| {
        const s = std.mem.span(v);
        if (s.len > 0) return s;
    }
    if (std.c.getenv("EDITOR")) |v| {
        const s = std.mem.span(v);
        if (s.len > 0) return s;
    }
    return "vi";
}

/// Basename of the editor binary in `$VISUAL`/`$EDITOR`
/// (`/usr/bin/nano -w` -> `nano`). Borrowed from the environment string.
fn editorProgramBase(editor: []const u8) []const u8 {
    var tokens = std.mem.tokenizeAny(u8, editor, " \t");
    const bin = tokens.next() orelse "vi";
    const base = std.fs.path.basename(bin);
    return if (base.len == 0) "vi" else base;
}

/// Human-facing name of the editor program for the pane title: the basename
/// of the first token of `$VISUAL`/`$EDITOR`, with its first ASCII letter
/// uppercased (`vim` -> `Vim`, `/usr/bin/nano` -> `Nano`).
fn editorProgramNameAlloc(allocator: std.mem.Allocator, editor: []const u8) ![]u8 {
    const base = editorProgramBase(editor);
    const name = try allocator.dupe(u8, base);
    if (name.len > 0) name[0] = std.ascii.toUpper(name[0]);
    return name;
}

/// Title for an edit pane: `<Program>: <path>` (e.g. `Vim: src/main.zig`).
fn buildEditPaneTitleAlloc(
    allocator: std.mem.Allocator,
    editor: []const u8,
    file_path: []const u8,
) ![]u8 {
    const program = try editorProgramNameAlloc(allocator, editor);
    defer allocator.free(program);
    return std.fmt.allocPrint(allocator, "{s}: {s}", .{ program, file_path });
}

/// Build the shell command line that opens `file_path` in the user's editor,
/// mirroring zeg's `TerminalAction::OpenFile` handling:
/// - the editor command may carry arguments (`EDITOR="code -w"`)
/// - `+N` is only passed to editors that understand it (vim/nvim/emacs/nano/kak),
///   helix uses `file:N`, other editors just get the file
/// - the file path is shell-quoted, so names with spaces work
fn buildEditorCommandLine(allocator: std.mem.Allocator, file_path: []const u8, line_number: ?usize) ![]u8 {
    const editor = getEditorFromEnv();
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);

    var tokens = std.mem.tokenizeAny(u8, editor, " \t");
    const editor_bin = tokens.next() orelse "vi";
    try buf.appendSlice(allocator, editor_bin);
    while (tokens.next()) |tok| {
        const quoted = try shellQuote(allocator, tok);
        defer allocator.free(quoted);
        try buf.append(allocator, ' ');
        try buf.appendSlice(allocator, quoted);
    }

    const quoted_file = try shellQuote(allocator, file_path);
    defer allocator.free(quoted_file);

    const base = std.fs.path.basename(editor_bin);
    const plus_style = std.mem.eql(u8, base, "vim") or std.mem.eql(u8, base, "nvim") or
        std.mem.eql(u8, base, "emacs") or std.mem.eql(u8, base, "nano") or
        std.mem.eql(u8, base, "kak");
    const helix_style = std.mem.eql(u8, base, "hx") or std.mem.eql(u8, base, "helix");
    if (line_number) |ln| {
        if (plus_style) {
            const ln_arg = try std.fmt.allocPrint(allocator, " +{d} ", .{ln});
            defer allocator.free(ln_arg);
            try buf.appendSlice(allocator, ln_arg);
            try buf.appendSlice(allocator, quoted_file);
        } else if (helix_style) {
            try buf.append(allocator, ' ');
            try buf.appendSlice(allocator, quoted_file);
            const ln_arg = try std.fmt.allocPrint(allocator, ":{d}", .{ln});
            defer allocator.free(ln_arg);
            try buf.appendSlice(allocator, ln_arg);
        } else {
            try buf.append(allocator, ' ');
            try buf.appendSlice(allocator, quoted_file);
        }
    } else {
        try buf.append(allocator, ' ');
        try buf.appendSlice(allocator, quoted_file);
    }
    return buf.toOwnedSlice(allocator);
}

/// Build a shell command line (command + shell-quoted args) from a RunCommandAction.
/// Returns an owned string (free with allocator) or null if no command given.
fn buildRunCommandLine(allocator: std.mem.Allocator, cmd: ?utils.input.actions.RunCommandAction) !?[]u8 {
    const c = cmd orelse return null;
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, c.command);
    for (c.args) |arg| {
        try buf.append(allocator, ' ');
        const quoted = try shellQuote(allocator, arg);
        defer allocator.free(quoted);
        try buf.appendSlice(allocator, quoted);
    }
    return try buf.toOwnedSlice(allocator);
}

fn routeAction(allocator: std.mem.Allocator, senders: ThreadSenders, client_id: u16, action: Action, current_mode: *InputMode, previous_mode: *InputMode) !void {
    switch (action) {
        .quit => {
            // Deferred to the server: it is the only thread that knows how many
            // terminals are attached. By default the server ends the session
            // outright; with `quit_detach_when_shared true` it turns the quit
            // into a detach when other clients would otherwise lose the session
            // (and its panes).
            // When it becomes a detach, the menu mode must not stay latched.
            try resetModeBeforeLeaving(current_mode, previous_mode, senders, client_id);
            try senders.sendToServer(.{ .client_quit = client_id });
        },

        .write => |w| {
            // The bytes are forwarded through two channels (screen → PTY), so
            // they must outlive this route thread's JSON arena. Keybind callers
            // already hand us owned bytes (`free_after_use`); IPC actions
            // (`zeg action write`, web clients) do not.
            const bytes = if (w.free_after_use) w.bytes else try allocator.dupe(u8, w.bytes);
            try senders.sendToScreen(.{ .write = .{
                .client_id = client_id,
                .bytes = bytes,
                .key = w.key_with_modifier,
                .free_after_use = true,
            } });
        },

        .write_chars => |w| {
            try senders.sendToScreen(.{ .write_chars = .{
                .client_id = client_id,
                .chars = try allocator.dupe(u8, w.chars),
                .free_after_use = true,
            } });
        },

        .write_to_pane_id => |w| {
            const pid_u32 = switch (w.pane_id) {
                .terminal => |id| id,
                .plugin => |id| id,
            };
            try senders.sendToPty(.{ .write_to_pane_id = .{
                .pane_id = @intCast(pid_u32),
                .bytes = try allocator.dupe(u8, w.bytes),
                .free_after_use = true,
            } });
        },

        .write_chars_to_pane_id => |w| {
            const pid_u32 = switch (w.pane_id) {
                .terminal => |id| id,
                .plugin => |id| id,
            };
            try senders.sendToPty(.{ .write_to_pane_id = .{
                .pane_id = @intCast(pid_u32),
                .bytes = try allocator.dupe(u8, w.chars),
                .free_after_use = true,
            } });
        },

        .switch_to_mode => |s| {
            // Track previous mode when entering search input, so Esc can
            // return to the right place: Ctrl+S from a primary mode now lands
            // in SCROLL first, so `s` there → ENTER_SEARCH → Esc goes back to
            // SCROLL. The `.normal` case only applies to custom keybindings
            // that still jump straight to ENTER_SEARCH from NORMAL/PANE/TAB.
            if (s.input_mode == .enter_search) {
                previous_mode.* = current_mode.*;
            }
            // Esc from enter_search: keybind says .scroll, but if we came from
            // normal via a direct Ctrl+S → ENTER_SEARCH binding, return to
            // normal ("global menu" mode).
            var target = s.input_mode;
            if (current_mode.* == .enter_search and s.input_mode == .scroll and previous_mode.* == .normal) {
                target = .normal;
            }
            current_mode.* = target;
            if (senders.shared_mode) |sm| {
                sm.store(@intCast(@backingInt(target)), .monotonic);
            }
            try senders.sendToScreen(.{ .switch_to_mode = .{
                .client_id = client_id,
                .mode = target,
            } });
            try senders.sendToServer(.{ .change_mode = .{
                .client_id = client_id,
                .mode = @intCast(@backingInt(target)),
            } });
        },

        .switch_mode_for_all_clients => |s| {
            current_mode.* = s.input_mode;
            if (senders.shared_mode) |sm| {
                sm.store(@intCast(@backingInt(s.input_mode)), .monotonic);
            }
            try senders.sendToScreen(.{ .switch_to_mode = .{
                .client_id = client_id,
                .mode = s.input_mode,
            } });
            try senders.sendToServer(.{ .change_mode = .{
                .client_id = client_id,
                .mode = @intCast(@backingInt(s.input_mode)),
            } });
        },

        .resize => |r| {
            try senders.sendToScreen(.{ .resize_pane = .{
                .client_id = client_id,
                .resize = r.resize,
                .direction = r.direction,
            } });
        },

        .move_focus => |m| {
            switch (m.direction) {
                .left => try senders.sendToScreen(.{ .move_focus_left = .{ .client_id = client_id } }),
                .right => try senders.sendToScreen(.{ .move_focus_right = .{ .client_id = client_id } }),
                .up => try senders.sendToScreen(.{ .move_focus_up = .{ .client_id = client_id } }),
                .down => try senders.sendToScreen(.{ .move_focus_down = .{ .client_id = client_id } }),
                .stacked => {},
            }
        },

        .move_focus_or_tab => |m| {
            switch (m.direction) {
                .left => try senders.sendToScreen(.{ .move_focus_left_or_previous_tab = .{ .client_id = client_id } }),
                .right => try senders.sendToScreen(.{ .move_focus_right_or_next_tab = .{ .client_id = client_id } }),
                .up => try senders.sendToScreen(.{ .move_focus_up = .{ .client_id = client_id } }),
                .down => try senders.sendToScreen(.{ .move_focus_down = .{ .client_id = client_id } }),
                .stacked => {},
            }
        },

        .switch_focus => {
            try senders.sendToScreen(.{ .switch_focus = .{ .client_id = client_id } });
        },

        .focus_next_pane => {
            try senders.sendToScreen(.{ .focus_next_pane = .{ .client_id = client_id } });
        },

        .focus_previous_pane => {
            try senders.sendToScreen(.{ .focus_previous_pane = .{ .client_id = client_id } });
        },

        .focus_next_in_stack => {
            try senders.sendToScreen(.{ .focus_next_in_stack = .{ .client_id = client_id } });
        },

        .focus_previous_in_stack => {
            try senders.sendToScreen(.{ .focus_previous_in_stack = .{ .client_id = client_id } });
        },

        .move_pane => |m| {
            if (m.direction) |dir| {
                switch (dir) {
                    .left => try senders.sendToScreen(.{ .move_pane_left = .{ .client_id = client_id } }),
                    .right => try senders.sendToScreen(.{ .move_pane_right = .{ .client_id = client_id } }),
                    .up => try senders.sendToScreen(.{ .move_pane_up = .{ .client_id = client_id } }),
                    .down => try senders.sendToScreen(.{ .move_pane_down = .{ .client_id = client_id } }),
                    .stacked => {},
                }
            } else {
                try senders.sendToScreen(.{ .move_pane = .{ .client_id = client_id } });
            }
        },

        .move_pane_backwards => {
            try senders.sendToScreen(.{ .move_pane_backwards = .{ .client_id = client_id } });
        },

        .close_focus => {
            try senders.sendToScreen(.{ .close_focus = .{ .client_id = client_id } });
        },

        .clear_screen => {
            try senders.sendToScreen(.{ .clear_screen = .{ .client_id = client_id } });
        },

        .dump_screen => |d| {
            const path = if (d.file_path) |fp| try allocator.dupe(u8, fp) else null;
            const pid: ?u32 = if (d.pane_id) |p| switch (p) {
                .terminal => |id| id,
                .plugin => |id| id,
            } else null;
            try senders.sendToScreen(.{ .dump_screen = .{
                .path = path,
                .client_id = client_id,
                .ansi = d.ansi,
                .pane_id = pid,
                .include_scrollback = d.include_scrollback,
            } });
            // The screen thread sends query_response + unblock_input_thread
            // itself (stdout dump) — don't unblock here or the CLI client exits
            // before receiving the output.
            return;
        },

        .dump_layout => {
            try senders.sendToScreen(.{ .dump_layout = .{ .client_id = client_id } });
            // As above: the screen thread answers directly.
            return;
        },

        .scroll_up => {
            try senders.sendToScreen(.{ .scroll_up = .{ .client_id = client_id } });
        },

        .scroll_down => {
            try senders.sendToScreen(.{ .scroll_down = .{ .client_id = client_id } });
        },

        .scroll_up_at => |s| {
            try senders.sendToScreen(.{ .scroll_up_at = .{
                .position = s.position,
                .client_id = client_id,
            } });
        },

        .scroll_down_at => |s| {
            try senders.sendToScreen(.{ .scroll_down_at = .{
                .position = s.position,
                .client_id = client_id,
            } });
        },

        .scroll_to_top => {
            try senders.sendToScreen(.{ .scroll_to_top = .{ .client_id = client_id } });
        },

        .scroll_to_bottom => {
            try senders.sendToScreen(.{ .scroll_to_bottom = .{ .client_id = client_id } });
        },

        .page_scroll_up => {
            try senders.sendToScreen(.{ .page_scroll_up = .{ .client_id = client_id } });
        },

        .page_scroll_down => {
            try senders.sendToScreen(.{ .page_scroll_down = .{ .client_id = client_id } });
        },

        .half_page_scroll_up => {
            try senders.sendToScreen(.{ .half_page_scroll_up = .{ .client_id = client_id } });
        },

        .half_page_scroll_down => {
            try senders.sendToScreen(.{ .half_page_scroll_down = .{ .client_id = client_id } });
        },

        .copy_mode_move_up => {
            try senders.sendToScreen(.{ .copy_mode_move_cursor = .{ .client_id = client_id, .direction = .up } });
        },
        .copy_mode_move_down => {
            try senders.sendToScreen(.{ .copy_mode_move_cursor = .{ .client_id = client_id, .direction = .down } });
        },
        .copy_mode_move_left => {
            try senders.sendToScreen(.{ .copy_mode_move_cursor = .{ .client_id = client_id, .direction = .left } });
        },
        .copy_mode_move_right => {
            try senders.sendToScreen(.{ .copy_mode_move_cursor = .{ .client_id = client_id, .direction = .right } });
        },
        .copy_mode_toggle_select => {
            try senders.sendToScreen(.{ .copy_mode_toggle_select = .{ .client_id = client_id } });
        },
        .copy_mode_yank => {
            try senders.sendToScreen(.{ .copy_mode_yank = .{ .client_id = client_id } });
        },

        .toggle_focus_fullscreen => {
            try senders.sendToScreen(.{ .toggle_focus_fullscreen = .{ .client_id = client_id } });
        },

        .toggle_pane_frames => {
            try senders.sendToScreen(.{ .toggle_pane_frames = .{ .client_id = client_id } });
        },

        .toggle_active_sync_tab => {
            try senders.sendToScreen(.{ .toggle_active_sync_tab = .{ .client_id = client_id } });
        },

        .toggle_explorer => {
            // Leaves the menu like other pane-creating actions so the explorer
            // is usable immediately after spawning.
            try exitActionModeToNormal(current_mode, senders, client_id);
            try senders.sendToScreen(.{ .toggle_explorer = .{ .client_id = client_id } });
        },

        .new_pane => |n| {
            try exitActionModeToNormal(current_mode, senders, client_id);
            try senders.sendToScreen(.{ .new_pane = .{
                .pane_id = .{ .terminal = 0 },
                .tab_id = 0,
                .direction = n.direction,
            } });
        },

        .new_tab => |n| {
            try exitActionModeToNormal(current_mode, senders, client_id);
            // Dupe optional string fields before crossing thread boundary.
            const tab_name = if (n.tab_name) |tn| try allocator.dupe(u8, tn) else null;
            const cwd = if (n.cwd) |c| try allocator.dupe(u8, c) else null;
            // Serialize the tiled layout tree (if any) into KDL for the screen.
            var layout_kdl: ?[]u8 = null;
            if (n.tiled_layout) |tl| {
                var buf: std.ArrayList(u8) = .empty;
                defer buf.deinit(allocator);
                try serializePaneLayoutToKdl(&buf, allocator, tl, 0);
                layout_kdl = try buf.toOwnedSlice(allocator);
            }
            // `new-tab -- <CMD>`: run the command in the tab's first pane.
            var tab_command: ?[]u8 = null;
            var tab_close_on_exit = false;
            if (n.initial_panes) |initial| {
                if (initial.len > 0) {
                    if (initial[0] == .command) {
                        if (try buildRunCommandLine(allocator, initial[0].command)) |line| {
                            tab_command = line;
                            tab_close_on_exit = !initial[0].command.hold_on_close;
                        }
                    } else if (initial[0] == .file) {
                        const f = initial[0].file;
                        tab_command = try buildEditorCommandLine(allocator, f.path, if (f.line_number) |ln| @as(usize, @intCast(ln)) else null);
                        tab_close_on_exit = true;
                    }
                }
            }
            try senders.sendToScreen(.{ .new_tab = .{
                .client_id = client_id,
                .tab_name = tab_name,
                .cwd = cwd,
                .layout_kdl = layout_kdl,
                .command = tab_command,
                .close_on_exit = tab_close_on_exit,
                .blocked_client_id = if (n.first_pane_unblock_condition != null) client_id else null,
                .unblock_condition = n.first_pane_unblock_condition,
            } });
        },

        .go_to_next_tab => {
            try exitSearchMode(current_mode, senders, client_id);
            try senders.sendToScreen(.{ .go_to_next_tab = .{ .client_id = client_id } });
        },

        .go_to_previous_tab => {
            try exitSearchMode(current_mode, senders, client_id);
            try senders.sendToScreen(.{ .go_to_previous_tab = .{ .client_id = client_id } });
        },

        .go_to_tab => |g| {
            try exitSearchMode(current_mode, senders, client_id);
            // `GoToTab` indices are 1-based (zeg compatibility: `Alt 1` and
            // `zeg action go-to-tab 1` both select the first tab).
            try senders.sendToScreen(.{ .go_to_tab = .{
                .client_id = client_id,
                .tab_index = if (g.index > 0) @intCast(g.index - 1) else 0,
            } });
        },

        .close_tab => {
            try exitSearchMode(current_mode, senders, client_id);
            try senders.sendToScreen(.{ .close_tab = .{ .client_id = client_id } });
        },

        .move_tab => |m| {
            try senders.sendToScreen(.{ .move_tab = .{
                .client_id = client_id,
                .direction = m.direction,
            } });
        },

        .detach => {
            // Leave NORMAL behind: the session outlives the client, so a menu
            // mode (Ctrl+o then `d`) must not be resumed by the next attach.
            try resetModeBeforeLeaving(current_mode, previous_mode, senders, client_id);
            try senders.sendToServer(.{ .detach_client = client_id });
        },

        .no_op => {},

        .paste => |p| {
            const chars = try allocator.dupe(u8, p.chars);
            const pid: ?u32 = if (p.pane_id) |pid| switch (pid) {
                .terminal => |id| id,
                .plugin => |id| id,
            } else null;
            try senders.sendToScreen(.{ .paste = .{
                .client_id = client_id,
                .chars = chars,
                .pane_id = pid,
                .free_after_use = true,
            } });
        },

        .search => |s| {
            const dir: utils.data.Direction = switch (s.direction) {
                .down => .down,
                .up => .up,
            };
            try senders.sendToScreen(.{ .search = .{
                .client_id = client_id,
                .direction = dir,
            } });
        },

        .search_input => |s| {
            const input = try allocator.dupe(u8, s.input);
            try senders.sendToScreen(.{ .search_input = .{
                .client_id = client_id,
                .input = input,
            } });
        },

        .search_toggle_option => |s| {
            try senders.sendToScreen(.{ .search_toggle_option = .{
                .client_id = client_id,
                .option = switch (s.option) {
                    .case_sensitivity => @import("screen.zig").SearchToggleOption.case_sensitivity,
                    .whole_word => @import("screen.zig").SearchToggleOption.whole_word,
                    .regex => @import("screen.zig").SearchToggleOption.regex,
                },
            } });
        },

        .toggle_mouse_mode => {
            try senders.sendToScreen(.toggle_mouse_mode);
        },

        .expand_status_main => {
            // `Ctrl +`: show the left mode menu with all its names for a few
            // seconds; the right-side ` ALT + ` hints yield.
            try senders.sendToScreen(.expand_status_main);
        },

        .expand_status_hints => {
            // `Alt +`: show the right-side ` ALT + ` hints for a few seconds;
            // the left mode menu yields.
            try senders.sendToScreen(.expand_status_hints);
        },

        .cycle_status_menu => {
            // `Ctrl ]`: NORMAL -> CTRL (left menu) -> ALT (right hints) ->
            // NORMAL, restarting the 3-second preview each time.
            try senders.sendToScreen(.cycle_status_expansion);
        },

        .help => {
            try exitActionModeToNormal(current_mode, senders, client_id);
            try senders.sendToScreen(.{ .show_help = .{ .client_id = client_id } });
        },

        .escape => {
            try senders.sendToScreen(.{ .escape = .{ .client_id = client_id } });
        },

        .previous_swap_layout => {
            try senders.sendToScreen(.{ .previous_swap_layout = .{ .client_id = client_id } });
        },
        .next_swap_layout => {
            try senders.sendToScreen(.{ .next_swap_layout = .{ .client_id = client_id } });
        },
        .toggle_floating_panes => {
            try senders.sendToScreen(.{ .toggle_floating_panes = .{ .client_id = client_id } });
        },
        .toggle_floating_panes_visibility => {
            try senders.sendToScreen(.{ .toggle_floating_visibility = .{ .client_id = client_id } });
        },
        .toggle_floating_tile => {
            try senders.sendToScreen(.{ .toggle_floating_tile = .{ .client_id = client_id } });
        },
        .switch_session => |s| {
            // Dupe name before crossing the buffered channel boundary.
            // The JSON parse arena is freed after dispatchMessage returns,
            // so the server thread (on the other side of the channel) would
            // read freed memory without this copy.
            const name = try allocator.dupe(u8, s.name);
            try senders.sendToServer(.{ .switch_session = .{
                .session_id = 0,
                .name = name,
            } });
        },
        .launch_or_focus_plugin => |p| {
            const fp = resolvePluginOrUnblock(allocator, senders, client_id, p.plugin) orelse {
                return;
            };
            const file_path = try allocator.dupe(u8, fp);
            const config = try serializePluginConfiguration(allocator, getPluginConfiguration(p.plugin) orelse .{});
            try exitActionModeToNormal(current_mode, senders, client_id);
            try senders.sendToScreen(.{ .launch_or_focus_plugin = .{
                .client_id = client_id,
                .file_path = file_path,
                .configuration = config orelse "",
                .should_float = p.should_float,
                .pane_name = null,
            } });
        },
        .launch_plugin => |p| {
            const fp = resolvePluginOrUnblock(allocator, senders, client_id, p.plugin) orelse {
                return;
            };
            const file_path = try allocator.dupe(u8, fp);
            const config = try serializePluginConfiguration(allocator, getPluginConfiguration(p.plugin) orelse .{});
            try exitActionModeToNormal(current_mode, senders, client_id);
            try senders.sendToScreen(.{ .launch_plugin = .{
                .client_id = client_id,
                .file_path = file_path,
                .configuration = config orelse "",
                .should_float = p.should_float,
                .pane_name = null,
            } });
        },
        .run => |r| {
            try exitActionModeToNormal(current_mode, senders, client_id);
            const command = try buildRunCommandLine(allocator, r.command);
            const cwd = if (r.command.cwd) |c| try allocator.dupe(u8, c) else null;
            try senders.sendToScreen(.{ .new_pane = .{
                .pane_id = .{ .terminal = 0 },
                .tab_id = 0,
                .direction = r.command.direction,
                .command = command,
                .cwd = cwd,
                .close_on_exit = !r.command.hold_on_close,
            } });
        },
        .edit_file => |e| {
            const cwd = if (e.payload.cwd) |c| try allocator.dupe(u8, c) else null;
            // Build `$EDITOR [args] file` here (instead of in the screen
            // thread) so floating/in-place panes reuse the normal pane
            // creation paths and all variants get the `<Program>: <file>`
            // title (Vim:, Nano:, Pico:, ...).
            const editor = getEditorFromEnv();
            const command = try buildEditorCommandLine(allocator, e.payload.path, e.payload.line_number);
            const title = try buildEditPaneTitleAlloc(allocator, editor, e.payload.path);
            try exitActionModeToNormal(current_mode, senders, client_id);
            if (e.floating) {
                const open_path = try allocator.dupe(u8, e.payload.path);
                try senders.sendToScreen(.{
                    .new_floating_pane = .{
                        .client_id = client_id,
                        .command = command,
                        .cwd = cwd,
                        .pane_name = title,
                        // Editors exit with the pane when they quit.
                        .close_on_exit = true,
                        .coordinates = e.coordinates,
                        .open_path = open_path,
                    },
                });
            } else if (e.in_place or e.target_role != null) {
                // Zig has no pane suspension yet: approximate in-place with a
                // stacked pane. A target role resolves to the layout's editor
                // pane inside the screen thread (role maps live on the tab).
                const target_role = if (e.target_role) |r| try allocator.dupe(u8, r) else null;
                const open_path = try allocator.dupe(u8, e.payload.path);
                try senders.sendToScreen(.{ .new_stacked_pane = .{
                    .pane_id = .{ .terminal = 0 },
                    .tab_id = 0,
                    .direction = null,
                    .command = command,
                    .pane_name = title,
                    .cwd = cwd,
                    .close_on_exit = true,
                    .target_role = target_role,
                    .source_pane_id = e.source_pane,
                    .open_path = open_path,
                } });
            } else {
                const open_path = try allocator.dupe(u8, e.payload.path);
                try senders.sendToScreen(.{ .new_pane = .{
                    .pane_id = .{ .terminal = 0 },
                    .tab_id = 0,
                    .direction = e.direction,
                    .command = command,
                    .pane_name = title,
                    .cwd = cwd,
                    .close_on_exit = true,
                    .open_path = open_path,
                } });
            }
        },
        .new_blocking_pane => |n| {
            try exitActionModeToNormal(current_mode, senders, client_id);
            // A blocking pane runs a command; the CLI client stays connected and
            // is unblocked when the pane exits (conditionally, per --block-until-*).
            const command = try buildRunCommandLine(allocator, n.command);
            const cwd = if (n.command) |c| if (c.cwd) |cw| try allocator.dupe(u8, cw) else null else null;
            const pane_name = if (n.pane_name) |nm| try allocator.dupe(u8, nm) else null;
            const want_floating = n.placement == .floating;
            const want_stacked = switch (n.placement) {
                .stacked, .stacked_with_options, .in_place => true,
                else => false,
            };
            if (want_floating) {
                const coords = if (n.placement == .floating) n.placement.floating else null;
                try senders.sendToScreen(.{ .new_floating_pane = .{
                    .client_id = client_id,
                    .command = command,
                    .cwd = cwd,
                    .pane_name = pane_name,
                    .close_on_exit = n.command != null,
                    .coordinates = coords,
                    .blocked_client_id = client_id,
                    .unblock_condition = n.unblock_condition,
                } });
            } else if (want_stacked) {
                try senders.sendToScreen(.{ .new_stacked_pane = .{
                    .pane_id = .{ .terminal = 0 },
                    .tab_id = 0,
                    .direction = null,
                    .command = command,
                    .pane_name = pane_name,
                    .cwd = cwd,
                    .close_on_exit = n.command != null,
                    .blocked_client_id = client_id,
                    .unblock_condition = n.unblock_condition,
                } });
            } else {
                try senders.sendToScreen(.{
                    .new_pane = .{
                        .pane_id = .{ .terminal = 0 },
                        .tab_id = 0,
                        .direction = null,
                        .command = command,
                        .pane_name = pane_name,
                        .cwd = cwd,
                        // Blocking panes close when their command exits (that event
                        // is what unblocks the CLI client).
                        .close_on_exit = n.command != null,
                        .blocked_client_id = client_id,
                        .unblock_condition = n.unblock_condition,
                    },
                });
            }
            // Skip the trailing unblock_input_thread — the CLI client stays
            // connected until the pane exits (see blocked_pane_exit).
            return;
        },
        .new_floating_pane => |n| {
            try exitActionModeToNormal(current_mode, senders, client_id);
            const command = try buildRunCommandLine(allocator, n.command);
            const cwd = if (n.command) |c| if (c.cwd) |cw| try allocator.dupe(u8, cw) else null else null;
            const pane_name = if (n.pane_name) |nm| try allocator.dupe(u8, nm) else null;
            const close_on_exit = if (n.command) |c| !c.hold_on_close else false;
            try senders.sendToScreen(.{ .new_floating_pane = .{
                .client_id = client_id,
                .command = command,
                .cwd = cwd,
                .pane_name = pane_name,
                .close_on_exit = close_on_exit,
                .coordinates = n.coordinates,
            } });
        },
        .new_tiled_pane => |n| {
            try exitActionModeToNormal(current_mode, senders, client_id);
            const command = try buildRunCommandLine(allocator, n.command);
            const cwd = if (n.command) |c| if (c.cwd) |cw| try allocator.dupe(u8, cw) else null else null;
            const pane_name = if (n.pane_name) |nm| try allocator.dupe(u8, nm) else null;
            const close_on_exit = if (n.command) |c| !c.hold_on_close else false;
            try senders.sendToScreen(.{ .new_pane = .{
                .pane_id = .{ .terminal = 0 },
                .tab_id = 0,
                .direction = n.direction,
                .command = command,
                .pane_name = pane_name,
                .cwd = cwd,
                .close_on_exit = close_on_exit,
            } });
        },
        .new_stacked_pane => |n| {
            try exitActionModeToNormal(current_mode, senders, client_id);
            const command = try buildRunCommandLine(allocator, n.command);
            const cwd = if (n.command) |c| if (c.cwd) |cw| try allocator.dupe(u8, cw) else null else null;
            const pane_name = if (n.pane_name) |nm| try allocator.dupe(u8, nm) else null;
            const close_on_exit = if (n.command) |c| !c.hold_on_close else false;
            try senders.sendToScreen(.{ .new_stacked_pane = .{
                .pane_id = .{ .terminal = 0 },
                .tab_id = 0,
                .direction = null,
                .command = command,
                .pane_name = pane_name,
                .cwd = cwd,
                .close_on_exit = close_on_exit,
            } });
        },
        .new_in_place_pane => |n| {
            // Zig has no pane-suspension support yet, so an in-place pane is
            // approximated by a stacked pane in the current pane's slot (the
            // oldest pane stays underneath and is restored when it is closed).
            try exitActionModeToNormal(current_mode, senders, client_id);
            const command = try buildRunCommandLine(allocator, n.command);
            const cwd = if (n.command) |c| if (c.cwd) |cw| try allocator.dupe(u8, cw) else null else null;
            const pane_name = if (n.pane_name) |nm| try allocator.dupe(u8, nm) else null;
            const close_on_exit = if (n.command) |c| !c.hold_on_close else false;
            try senders.sendToScreen(.{ .new_stacked_pane = .{
                .pane_id = .{ .terminal = 0 },
                .tab_id = 0,
                .direction = null,
                .command = command,
                .pane_name = pane_name,
                .cwd = cwd,
                .close_on_exit = close_on_exit,
            } });
        },
        .toggle_pane_embed_or_floating => {
            try senders.sendToScreen(.{ .toggle_pane_embed_or_floating = .{ .client_id = client_id } });
        },
        .show_floating_panes => |s| {
            try senders.sendToScreen(.{ .show_floating_panes = .{
                .client_id = client_id,
                .tab_id = s.tab_id,
            } });
        },
        .hide_floating_panes => |h| {
            try senders.sendToScreen(.{ .hide_floating_panes = .{
                .client_id = client_id,
                .tab_id = h.tab_id,
            } });
        },
        .are_floating_panes_visible => |a| {
            try senders.sendToScreen(.{ .are_floating_panes_visible = .{
                .client_id = client_id,
                .tab_id = a.tab_id,
            } });
            return; // screen sends unblock after responding
        },
        .pane_name_input => |p| {
            const input = try allocator.dupe(u8, p.input);
            try senders.sendToScreen(.{ .pane_name_input = .{
                .client_id = client_id,
                .input = input,
            } });
        },
        .start_pane_export => {
            // The PANE menu's `e` binding always enters rename_pane mode first
            // (so typing reuses the inline input buffer); mark that prompt as
            // an export prompt on the screen thread.
            try senders.sendToScreen(.{ .start_pane_export = .{ .client_id = client_id } });
        },
        .undo_rename_pane => {
            try senders.sendToScreen(.{ .undo_rename_pane = .{ .client_id = client_id } });
        },
        .tab_name_input => |t| {
            const input = try allocator.dupe(u8, t.input);
            try senders.sendToScreen(.{ .tab_name_input = .{
                .client_id = client_id,
                .input = input,
            } });
        },
        .session_title_input => |st| {
            // Typed characters for the SESSION menu's title prompt; the screen
            // thread appends them (capped at 24 chars) and frees the copy.
            const input = try allocator.dupe(u8, st.input);
            senders.sendToScreen(.{ .session_title_input = .{
                .client_id = client_id,
                .input = input,
            } }) catch {
                allocator.free(input);
            };
        },
        .undo_rename_tab => {
            try senders.sendToScreen(.{ .undo_rename_tab = .{ .client_id = client_id } });
        },
        .set_pane_color => |s| {
            const pid_u32 = switch (s.pane_id) {
                .terminal => |id| id,
                .plugin => |id| id,
            };
            try senders.sendToScreen(.{ .set_pane_color = .{
                .client_id = client_id,
                .pane_id = pid_u32,
                .fg = s.fg,
                .bg = s.bg,
            } });
        },
        .set_dark_theme => {
            try senders.sendToScreen(.{ .set_theme = .{
                .client_id = client_id,
                .theme = .dark,
            } });
        },
        .set_light_theme => {
            try senders.sendToScreen(.{ .set_theme = .{
                .client_id = client_id,
                .theme = .light,
            } });
        },
        .toggle_theme => {
            try senders.sendToScreen(.{ .set_theme = .{
                .client_id = client_id,
                .theme = .toggle,
            } });
        },

        // Ctrl+1..9 (or a config binding using `SetUiTheme`) applies the
        // matching built-in theme from the Ctrl+y picker list. The screen
        // thread persists the choice so the next server start reuses it.
        .set_ui_theme => |t| {
            try senders.sendToScreen(.{ .set_ui_theme = .{
                .client_id = client_id,
                .index = t.index,
            } });
        },
        .go_to_tab_name => |g| {
            const name = try allocator.dupe(u8, g.name);
            try senders.sendToScreen(.{ .go_to_tab_name = .{
                .client_id = client_id,
                .name = name,
                .create = g.create,
            } });
        },
        .toggle_tab => {
            try exitSearchMode(current_mode, senders, client_id);
            try senders.sendToScreen(.{ .toggle_tab = .{ .client_id = client_id } });
        },
        .save_session => {
            try senders.sendToScreen(.{ .serialize_layout_for_resurrection = {} });
        },
        .mouse_event => |m| {
            try senders.sendToScreen(.{ .mouse_event = .{
                .client_id = client_id,
                .event_kind = @tagName(m.event.event_type),
                .x = @as(usize, @intCast(m.event.position.column)),
                .y = @as(usize, @intCast(m.event.position.line)),
                .left = m.event.left,
                .right = m.event.right,
                .middle = m.event.middle,
                .wheel_up = m.event.wheel_up,
                .wheel_down = m.event.wheel_down,
            } });
        },
        .copy => {
            try senders.sendToScreen(.{ .copy = .{ .client_id = client_id } });
        },
        .paste_clipboard => {
            try senders.sendToScreen(.{ .paste_clipboard = .{ .client_id = client_id } });
        },
        .confirm => {
            // Update route's current_mode so subsequent keypresses use the
            // correct mode. Confirming a rename leaves the rename sub-menu and
            // returns to NORMAL; confirming a search returns to SEARCH mode.
            const new_mode: InputMode = switch (current_mode.*) {
                .rename_tab, .session_title => .normal,
                .rename_pane => .pane,
                .enter_search => .search,
                else => .normal,
            };
            current_mode.* = new_mode;
            if (senders.shared_mode) |sm| {
                sm.store(@intCast(@backingInt(new_mode)), .monotonic);
            }
            try senders.sendToScreen(.{ .confirm = .{ .client_id = client_id } });
            try senders.sendToServer(.{ .change_mode = .{
                .client_id = client_id,
                .mode = @intCast(@backingInt(new_mode)),
            } });
        },
        .deny => {
            current_mode.* = .normal;
            if (senders.shared_mode) |sm| {
                sm.store(@intCast(@backingInt(InputMode.normal)), .monotonic);
            }
            try senders.sendToScreen(.{ .deny = .{ .client_id = client_id } });
            try senders.sendToServer(.{ .change_mode = .{
                .client_id = client_id,
                .mode = @intCast(@backingInt(InputMode.normal)),
            } });
        },
        .rename_backspace => {
            try senders.sendToScreen(.{ .rename_backspace = .{ .client_id = client_id } });
        },
        .skip_confirm => |s| {
            _ = s;
            try senders.sendToScreen(.{ .deny = .{ .client_id = client_id } });
        },
        .override_layout => |o| {
            // Serialize tab layout to KDL and apply via apply_kdl_layout
            if (o.tabs.len > 0) {
                var buf = std.ArrayList(u8).empty;
                defer buf.deinit(allocator);
                if (o.tabs.len == 1) {
                    // Single tab — just embed the pane layout directly
                    if (o.tabs[0].tab_name) |name| {
                        try buf.print(allocator, "tab name=\"{s}\" {{\n", .{name});
                    } else {
                        try buf.appendSlice(allocator, "tab {\n");
                    }
                    try serializePaneLayoutToKdl(&buf, allocator, o.tabs[0].tiled_layout, 1);
                    try buf.appendSlice(allocator, "\n}");
                } else {
                    // Multi-tab — wrap in a layout container
                    try buf.appendSlice(allocator, "layout {\n");
                    for (o.tabs) |tab| {
                        try buf.appendSlice(allocator, "    tab");
                        if (tab.tab_name) |name| {
                            try buf.print(allocator, " name=\"{s}\"", .{name});
                        }
                        try buf.appendSlice(allocator, " {\n");
                        try serializePaneLayoutToKdl(&buf, allocator, tab.tiled_layout, 2);
                        try buf.appendSlice(allocator, "\n    }\n");
                    }
                    try buf.appendSlice(allocator, "}\n");
                }
                const kdl = try buf.toOwnedSlice(allocator);
                try senders.sendToScreen(.{ .apply_kdl_layout = kdl });
            } else {
                // No tabs in payload — just re-render
                try senders.sendToScreen(.{ .override_layout = .{ .client_id = client_id } });
            }
        },
        .query_tab_names => {
            try senders.sendToScreen(.{ .query_tab_names = .{ .client_id = client_id } });
            return; // screen sends unblock after responding
        },
        .new_tiled_plugin_pane => |p| {
            const fp = resolvePluginOrUnblock(allocator, senders, client_id, p.plugin) orelse {
                return;
            };
            const file_path = try allocator.dupe(u8, fp);
            const config = try serializePluginConfiguration(allocator, getPluginConfiguration(p.plugin) orelse .{});
            // pane_name borrows the JSON arena (freed after dispatch returns).
            const pane_name = if (p.pane_name) |nm| try allocator.dupe(u8, nm) else null;
            try exitActionModeToNormal(current_mode, senders, client_id);
            try senders.sendToScreen(.{ .new_tiled_plugin_pane = .{
                .client_id = client_id,
                .file_path = file_path,
                .configuration = config orelse "",
                .should_float = false,
                .pane_name = pane_name,
            } });
        },
        .new_floating_plugin_pane => |p| {
            const fp = resolvePluginOrUnblock(allocator, senders, client_id, p.plugin) orelse {
                return;
            };
            const file_path = try allocator.dupe(u8, fp);
            const config = try serializePluginConfiguration(allocator, getPluginConfiguration(p.plugin) orelse .{});
            const pane_name = if (p.pane_name) |nm| try allocator.dupe(u8, nm) else null;
            try exitActionModeToNormal(current_mode, senders, client_id);
            try senders.sendToScreen(.{ .new_floating_plugin_pane = .{
                .client_id = client_id,
                .file_path = file_path,
                .configuration = config orelse "",
                .should_float = true,
                .pane_name = pane_name,
            } });
        },
        .new_in_place_plugin_pane => |p| {
            const fp = resolvePluginOrUnblock(allocator, senders, client_id, p.plugin) orelse {
                return;
            };
            const file_path = try allocator.dupe(u8, fp);
            const config = try serializePluginConfiguration(allocator, getPluginConfiguration(p.plugin) orelse .{});
            const pane_name = if (p.pane_name) |nm| try allocator.dupe(u8, nm) else null;
            try exitActionModeToNormal(current_mode, senders, client_id);
            try senders.sendToScreen(.{ .new_in_place_plugin_pane = .{
                .client_id = client_id,
                .file_path = file_path,
                .configuration = config orelse "",
                .should_float = false,
                .pane_name = pane_name,
            } });
        },
        .start_or_reload_plugin => |s| {
            const fp = resolvePluginOrUnblock(allocator, senders, client_id, s.plugin) orelse {
                return;
            };
            const file_path = try allocator.dupe(u8, fp);
            const config = try serializePluginConfiguration(allocator, getPluginConfiguration(s.plugin) orelse .{});
            try senders.sendToScreen(.{ .start_or_reload_plugin_pane = .{
                .client_id = client_id,
                .file_path = file_path,
                .configuration = config orelse "",
                .should_float = false,
                .pane_name = null,
            } });
        },
        .close_terminal_pane => |p| {
            try senders.sendToScreen(.{ .close_terminal_pane = .{
                .client_id = client_id,
                .pane_id = p.pane_id,
            } });
        },
        .close_plugin_pane => |c| {
            try senders.sendToScreen(.{ .close_terminal_pane = .{
                .client_id = client_id,
                .pane_id = c.pane_id,
            } });
        },
        .focus_terminal_pane_with_id => |f| {
            try senders.sendToScreen(.{ .focus_pane_with_id = .{
                .client_id = client_id,
                .pane_id = f.pane_id,
            } });
        },
        .focus_plugin_pane_with_id => |f| {
            try senders.sendToScreen(.{ .focus_pane_with_id = .{
                .client_id = client_id,
                .pane_id = f.pane_id,
            } });
        },
        .rename_terminal_pane => |r| {
            const name = try allocator.dupe(u8, r.name);
            try senders.sendToScreen(.{ .rename_terminal_pane = .{
                .client_id = client_id,
                .pane_id = r.pane_id,
                .name = name,
            } });
        },
        .rename_plugin_pane => |r| {
            const name = try allocator.dupe(u8, r.name);
            try senders.sendToScreen(.{ .rename_terminal_pane = .{
                .client_id = client_id,
                .pane_id = r.pane_id,
                .name = name,
            } });
        },
        .rename_tab => |r| {
            const name = try allocator.dupe(u8, r.name);
            try senders.sendToScreen(.{ .tab_name_input = .{
                .client_id = client_id,
                .input = name,
            } });
        },
        .go_to_tab_by_id => |g| {
            try senders.sendToScreen(.{ .go_to_tab_by_id = .{
                .client_id = client_id,
                .tab_id = @as(usize, @intCast(g.id)),
            } });
        },
        .close_tab_by_id => {
            try exitSearchMode(current_mode, senders, client_id);
            try senders.sendToScreen(.{ .close_tab = .{ .client_id = client_id } });
        },
        .rename_tab_by_id => |r| {
            const name = try allocator.dupe(u8, r.name);
            try senders.sendToScreen(.{ .tab_name_input = .{
                .client_id = client_id,
                .input = name,
            } });
        },
        .break_pane => {
            try senders.sendToScreen(.{ .break_pane = .{ .client_id = client_id } });
        },
        .break_pane_right => {
            try senders.sendToScreen(.{ .break_pane_right = .{ .client_id = client_id } });
        },
        .break_pane_left => {
            try senders.sendToScreen(.{ .break_pane_left = .{ .client_id = client_id } });
        },
        .rename_session => |r| {
            // Dupe before crossing the buffered channel: the JSON parse arena
            // is freed when dispatchMessage returns, and the server owns and
            // frees this slice (the route thread and the server share one allocator).
            const name = try allocator.dupe(u8, r.name);
            try senders.sendToServer(.{ .rename_session = .{ .name = name } });
        },
        .cli_pipe => |c| {
            // Associate the pipe with the client (FIFO unblock) as before.
            // `pipe_id` borrows the JSON arena; the server frees the copy it
            // receives, so hand it an owned slice.
            const pipe_id = try allocator.dupe(u8, c.pipe_id);
            try senders.sendToServer(.{ .associate_pipe_with_client = .{
                .pipe_id = pipe_id,
                .client_id = client_id,
            } });
            // If a target plugin and payload are given, deliver the data to the
            // matching plugin pane(s) via the screen thread. Normalize the
            // "file:" prefix so it matches the recorded pane URL.
            if (c.plugin) |plugin_raw| {
                const plugin_str = if (std.mem.startsWith(u8, plugin_raw, "file:")) plugin_raw["file:".len..] else plugin_raw;
                const plugin_url = try allocator.dupe(u8, plugin_str);
                const payload = if (c.payload) |pl| try allocator.dupe(u8, pl) else "";
                try senders.sendToScreen(.{ .cli_pipe_to_plugin = .{
                    .plugin = plugin_url,
                    .payload = payload,
                    .cli_client_id = client_id,
                } });
            }
        },
        .keybind_pipe => |k| {
            if (k.plugin_id) |pid| {
                // Same ownership rule as above: the plugin thread frees
                // `bytes` when `should_free` is set, so send it an owned copy.
                const bytes = if (k.payload) |pl| try allocator.dupe(u8, pl) else "";
                try senders.sendToPlugin(.{ .update = .{
                    .plugin_id = pid,
                    .bytes = bytes,
                    .should_free = bytes.len > 0,
                } });
            }
            // Match a plugin by URL (like `zeg pipe --plugin`) and deliver payload.
            if (k.plugin) |plugin_raw| {
                const plugin_str = if (std.mem.startsWith(u8, plugin_raw, "file:")) plugin_raw["file:".len..] else plugin_raw;
                const plugin_url = try allocator.dupe(u8, plugin_str);
                const payload = if (k.payload) |pl| try allocator.dupe(u8, pl) else "";
                try senders.sendToScreen(.{ .cli_pipe_to_plugin = .{
                    .plugin = plugin_url,
                    .payload = payload,
                    .cli_client_id = client_id,
                } });
            }
            // Also forward to server for FIFO dispatch (server frees the copy).
            if (k.name) |name| {
                const owned_name = try allocator.dupe(u8, name);
                try senders.sendToServer(.{ .unblock_cli_pipe_input = .{ .pipe_name = owned_name } });
            }
        },
        .list_clients => {
            try senders.sendToScreen(.{ .list_clients = .{ .client_id = client_id } });
            return; // screen sends unblock after responding
        },
        .list_panes => |l| {
            try senders.sendToScreen(.{ .list_panes = .{
                .client_id = client_id,
                .show_tab = l.show_tab,
                .show_command = l.show_command,
                .show_state = l.show_state,
                .show_geometry = l.show_geometry,
                .show_all = l.show_all,
                .output_json = l.output_json,
            } });
            return; // screen sends unblock after responding
        },
        .list_tabs => |l| {
            try senders.sendToScreen(.{ .list_tabs = .{
                .client_id = client_id,
                .show_state = l.show_state,
                .show_dimensions = l.show_dimensions,
                .show_panes = l.show_panes,
                .show_layout = l.show_layout,
                .show_all = l.show_all,
                .output_json = l.output_json,
            } });
            return; // screen sends unblock after responding
        },
        .current_tab_info => |c| {
            try senders.sendToScreen(.{ .current_tab_info = .{
                .client_id = client_id,
                .output_json = c.output_json,
            } });
            return; // screen sends unblock after responding
        },
        .toggle_pane_pinned => {
            try senders.sendToScreen(.{ .toggle_pane_pinned = .{ .client_id = client_id } });
        },
        .stack_panes => |s| {
            const pa = allocator;
            const pane_ids_flat = try pa.alloc(u32, s.pane_ids.len);
            // Ownership transfers to the screen thread (it frees the slice).
            for (s.pane_ids, pane_ids_flat) |pid, *dst| {
                dst.* = switch (pid) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
            }
            try senders.sendToScreen(.{ .stack_panes = .{
                .pane_ids = pane_ids_flat,
                .client_id = client_id,
            } });
        },
        .change_floating_pane_coordinates => |c| {
            _ = c;
            try senders.sendToScreen(.{ .change_floating_panes_coordinates = .{ .client_id = client_id } });
        },
        .toggle_pane_borderless => |t| {
            const pid_u32 = switch (t.pane_id) {
                .terminal => |id| id,
                .plugin => |id| id,
            };
            try senders.sendToScreen(.{ .toggle_pane_borderless = .{
                .client_id = client_id,
                .pane_id = pid_u32,
            } });
        },
        .set_pane_borderless => |s| {
            const pid_u32 = switch (s.pane_id) {
                .terminal => |id| id,
                .plugin => |id| id,
            };
            try senders.sendToScreen(.{ .set_pane_borderless = .{
                .client_id = client_id,
                .pane_id = pid_u32,
                .borderless = s.borderless,
            } });
        },
        .toggle_pane_in_group => {
            try senders.sendToScreen(.{ .toggle_pane_in_group = .{ .client_id = client_id } });
        },
        .toggle_group_marking => {
            try senders.sendToScreen(.{ .toggle_group_marking = .{ .client_id = client_id } });
        },
        .scroll_up_by_pane_id => |s| {
            try senders.sendToScreen(.{ .scroll_up_with_pane_id = .{ .pane_id = s.pane_id } });
        },
        .scroll_down_by_pane_id => |s| {
            try senders.sendToScreen(.{ .scroll_down_with_pane_id = .{ .pane_id = s.pane_id } });
        },
        .scroll_to_top_by_pane_id => |s| {
            try senders.sendToScreen(.{ .scroll_to_top_with_pane_id = .{ .pane_id = s.pane_id } });
        },
        .scroll_to_bottom_by_pane_id => |s| {
            try senders.sendToScreen(.{ .scroll_to_bottom_with_pane_id = .{ .pane_id = s.pane_id } });
        },
        .page_scroll_up_by_pane_id => |s| {
            try senders.sendToScreen(.{ .page_scroll_up_with_pane_id = .{ .pane_id = s.pane_id } });
        },
        .page_scroll_down_by_pane_id => |s| {
            try senders.sendToScreen(.{ .page_scroll_down_with_pane_id = .{ .pane_id = s.pane_id } });
        },
        .half_page_scroll_up_by_pane_id => |s| {
            try senders.sendToScreen(.{ .half_page_scroll_up_with_pane_id = .{ .pane_id = s.pane_id } });
        },
        .half_page_scroll_down_by_pane_id => |s| {
            try senders.sendToScreen(.{ .half_page_scroll_down_with_pane_id = .{ .pane_id = s.pane_id } });
        },
        .resize_by_pane_id => |r| {
            try senders.sendToScreen(.{ .resize_with_pane_id = .{
                .pane_id = r.pane_id,
                .resize = r.resize,
                .direction = r.direction,
            } });
        },
        .move_pane_by_pane_id => |m| {
            try senders.sendToScreen(.{ .move_pane_with_pane_id_cli = .{
                .pane_id = m.pane_id,
                .direction = m.direction,
            } });
        },
        .move_pane_backwards_by_pane_id => |m| {
            try senders.sendToScreen(.{ .move_pane_backwards_with_pane_id = .{ .pane_id = m.pane_id } });
        },
        .clear_screen_by_pane_id => |c| {
            try senders.sendToScreen(.{ .clear_screen_with_pane_id = .{ .pane_id = c.pane_id } });
        },
        .toggle_focus_fullscreen_by_pane_id => |t| {
            try senders.sendToScreen(.{ .toggle_fullscreen_with_pane_id = .{ .pane_id = t.pane_id } });
        },
        .toggle_pane_embed_or_floating_by_pane_id => |t| {
            try senders.sendToScreen(.{ .toggle_pane_embed_or_floating_with_pane_id = .{ .pane_id = t.pane_id } });
        },
        .close_focus_by_pane_id => |c| {
            try senders.sendToScreen(.{ .close_focus_with_pane_id = .{ .pane_id = c.pane_id } });
        },
        .rename_pane_by_pane_id => |r| {
            const pid = r.pane_id orelse return;
            // Dupe before crossing the thread boundary (JSON arena is freed after
            // dispatchMessage returns; screen's setTitle dupes its own copy).
            const name = try allocator.dupe(u8, r.name);
            try senders.sendToScreen(.{ .rename_pane_with_pane_id = .{ .pane_id = pid, .name = name } });
        },
        .undo_rename_pane_by_pane_id => |u| {
            try senders.sendToScreen(.{ .undo_rename_pane_with_pane_id = .{ .pane_id = u.pane_id } });
        },
        .toggle_pane_pinned_by_pane_id => |t| {
            try senders.sendToScreen(.{ .toggle_pane_pinned_with_pane_id = .{ .pane_id = t.pane_id } });
        },
        .focus_pane_by_pane_id => |f| {
            try senders.sendToScreen(.{ .focus_pane_with_pane_id = .{ .pane_id = f.pane_id } });
        },
        .undo_rename_tab_by_tab_id => |t| {
            try senders.sendToScreen(.{ .undo_rename_tab_with_tab_id = .{ .tab_id = @intCast(t.id) } });
        },
        .toggle_active_sync_tab_by_tab_id => |t| {
            try senders.sendToScreen(.{ .toggle_active_sync_tab_with_tab_id = .{ .tab_id = @intCast(t.id) } });
        },
        .toggle_floating_panes_by_tab_id => |t| {
            try senders.sendToScreen(.{ .toggle_floating_panes_with_tab_id = .{ .tab_id = @intCast(t.id) } });
        },
        .previous_swap_layout_by_tab_id => |p| {
            try senders.sendToScreen(.{ .previous_swap_layout_with_tab_id = .{ .tab_id = @intCast(p.id) } });
        },
        .next_swap_layout_by_tab_id => |n| {
            try senders.sendToScreen(.{ .next_swap_layout_with_tab_id = .{ .tab_id = @intCast(n.id) } });
        },
        .move_tab_by_tab_id => |m| {
            try senders.sendToScreen(.{ .move_tab_with_tab_id = .{
                .tab_id = @intCast(m.id),
                .direction = m.direction,
            } });
        },
    }

    // Send unblock to server so the CLI client can exit.
    // Output-producing actions (query_tab_names, list_clients, etc.)
    // return early above — screen sends unblock after responding.
    try senders.sendToServer(.{ .unblock_input_thread = .{ .client_id = client_id } });
}

// ---------------------------------------------------------------------------
// Double-tap Ctrl+q to detach
// ---------------------------------------------------------------------------

/// Maximum gap between the two Ctrl+q presses (milliseconds).
const DETACH_DOUBLE_TAP_MS: u64 = 400;

/// True for a bare Ctrl+q (one modifier: Ctrl). Used to detect the detach gesture.
fn isCtrlDoubleTapGesture(k: utils.data.KeyWithModifier) bool {
    return k.bare_key == .char and k.bare_key.char == 'q' and
        k.key_modifiers.count() == 1 and k.key_modifiers.contains(.ctrl);
}

/// Monotonic clock in milliseconds, for double-tap timing.
fn monotonicMs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(@divTrunc(ts.nsec, 1_000_000)));
}

/// Dispatch a click on the status bar as if the user had pressed `key_str`
/// in `mode`. The status bar records the key chord it renders for each
/// segment, so this reuses the normal keybinding lookup (including user
/// overrides) instead of duplicating action logic.
pub fn routeKeyInMode(
    allocator: std.mem.Allocator,
    senders: ThreadSenders,
    client_id: u16,
    keybinds: *const Keybinds,
    mode: InputMode,
    key_str: []const u8,
) !void {
    var current_mode = mode;
    var previous_mode: InputMode = .normal;
    // A status-bar menu click ends any transient ` Ctrl + ` / ` Alt + `
    // expansion immediately, then performs the advertised action.
    senders.sendToScreen(.collapse_status_expansion) catch {};
    const key = Keybinds.keyFromString(key_str);
    const actions = keybinds.getActionsForKeyInMode(current_mode, key) orelse return;
    for (actions) |action| {
        try routeAction(allocator, senders, client_id, action, &current_mode, &previous_mode);
    }
}

// ---------------------------------------------------------------------------
// dispatchMessage
// ---------------------------------------------------------------------------

/// Dispatch a parsed client message to the appropriate thread.
/// Tracks current_input_mode for keybind lookup.
fn dispatchMessage(allocator: std.mem.Allocator, senders: ThreadSenders, client_id: u16, msg: ClientToServerMsg, keybinds: *const Keybinds, current_mode: *InputMode, previous_mode: *InputMode, last_ctrl_q_ms: *u64) !void {
    switch (msg) {
        .action => |a| {
            const internal = try convertIpcAction(allocator, a.action);
            try routeAction(allocator, senders, client_id, internal, current_mode, previous_mode);
        },
        .key => |k| {
            // Mouse events are sent as BareKey.mouse_event by the client.
            // Route them directly to the screen thread, bypassing keybinds.
            if (k.key.bare_key == .mouse_event) {
                const m = k.key.bare_key.mouse_event;
                try senders.sendToScreen(.{ .mouse_event = .{
                    .client_id = client_id,
                    .event_kind = @tagName(m.event_type),
                    .x = @as(usize, @intCast(m.position.column)),
                    .y = @as(usize, @intCast(m.position.line)),
                    .left = m.left,
                    .right = m.right,
                    .middle = m.middle,
                    .wheel_up = m.wheel_up,
                    .wheel_down = m.wheel_down,
                } });
                return;
            }

            // Safety: raw_bytes that start with ESC[< are SGR mouse sequences
            // that weren't parsed as mouse_event (e.g. a partial read at the
            // stdin buffer boundary). Drop them to avoid corrupting the PTY.
            if (k.raw_bytes.len >= 3 and k.raw_bytes[0] == 0x1b and k.raw_bytes[1] == '[' and k.raw_bytes[2] == '<') {
                return;
            }

            const key_actions = keybinds.getActionsForKeyInMode(current_mode.*, k.key);

            // Any key press dismisses a transient status-bar expansion
            // (` Ctrl + ` / ` Alt + ` previews). The expansion keys themselves
            // are exempt: the screen toggles them, so pressing the same chord
            // again closes the preview instead of collapsing and reopening it.
            {
                var toggles_expansion = false;
                if (key_actions) |matched| {
                    for (matched) |act| switch (act) {
                        .expand_status_main, .expand_status_hints, .cycle_status_menu => toggles_expansion = true,
                        else => {},
                    };
                }
                if (!toggles_expansion) senders.sendToScreen(.collapse_status_expansion) catch {};
            }

            // Theme picker (Ctrl+y): a plain digit selects the matching
            // built-in theme and returns to normal mode. Handled before the
            // keybind lookup so the numbered list always works even if the
            // user has rebound the digits.
            if (current_mode.* == .theme and k.key.key_modifiers.count() == 0 and k.key.bare_key == .char) {
                const ch = k.key.bare_key.char;
                if (ch >= '1' and ch <= '9') {
                    const index: usize = ch - '1';
                    try senders.sendToScreen(.{ .set_ui_theme = .{
                        .client_id = client_id,
                        .index = index,
                    } });
                    try routeAction(allocator, senders, client_id, .{ .switch_to_mode = .{ .input_mode = .normal } }, current_mode, previous_mode);
                    return;
                }
            }

            // Double-tapping Ctrl+q detaches. Ctrl+q is a plain control byte,
            // so this works on every terminal — including macOS Terminal.app,
            // which cannot send Ctrl+Alt+q (needs Option-as-Meta) or
            // Ctrl+Shift+q (needs the Kitty keyboard protocol). Quitting is
            // deliberately not part of this gesture: it only happens from the
            // SESSION menu (`q`) or by closing the last pane/tab.
            if (isCtrlDoubleTapGesture(k.key)) {
                const now = monotonicMs();
                if (last_ctrl_q_ms.* != 0 and now -% last_ctrl_q_ms.* <= DETACH_DOUBLE_TAP_MS) {
                    last_ctrl_q_ms.* = 0;
                    utils.logging.log(.debug, "route", "Ctrl+q double-tap -> detach", .{});
                    try routeAction(allocator, senders, client_id, .detach, current_mode, previous_mode);
                    return;
                }
                last_ctrl_q_ms.* = now;
            }

            if (key_actions) |matched| {
                for (matched) |act| {
                    try routeAction(allocator, senders, client_id, act, current_mode, previous_mode);
                }
            } else {
                // Kitty keyboard-protocol input (`ESC[99;5u`, ...) must not be
                // forwarded verbatim: the program inside the pane speaks
                // classic xterm input, so Ctrl+C would never become 0x03 and
                // would not generate SIGINT. Re-serialize to legacy bytes.
                var legacy_buf: [24]u8 = undefined;
                var bytes: []const u8 = k.raw_bytes;
                var is_kitty = k.is_kitty_keyboard_protocol;
                if (is_kitty) {
                    if (k.key.legacyBytes(&legacy_buf)) |legacy| {
                        bytes = legacy;
                        is_kitty = false;
                    } else {
                        // No classic representation (e.g. Super+key): drop it
                        // instead of corrupting the pane's input stream.
                        return;
                    }
                }

                var fallback = keybinds.defaultActionForMode(
                    current_mode.*,
                    k.key,
                    bytes,
                    .normal,
                    is_kitty,
                );
                switch (fallback) {
                    .write => |*w| {
                        // raw_bytes/bytes live in this route thread's JSON
                        // arena and legacy_buf is on the stack; the action
                        // crosses buffered channels, so hand the PTY thread an
                        // owned copy. `free_after_use` makes it free it after
                        // writing to the PTY fd.
                        w.bytes = try allocator.dupe(u8, bytes);
                        w.free_after_use = true;
                    },
                    else => {},
                }
                if (fallback == .no_op and isSecondaryMenuMode(current_mode.*)) {
                    // Unknown key in a secondary menu: flash its title so the
                    // user sees that the menu is still active and the key was
                    // not accepted.
                    senders.sendToScreen(.flash_menu_title) catch {};
                }
                try routeAction(allocator, senders, client_id, fallback, current_mode, previous_mode);
            }
        },
        .terminal_resize => |tr| {
            try senders.sendToScreen(.{ .resize = .{
                .client_id = client_id,
                .cols = tr.new_size.cols,
                .rows = tr.new_size.rows,
            } });
        },
        .web_sticky_modifiers => |m| {
            try senders.sendToScreen(.{ .set_web_sticky_modifiers = .{
                .client_id = client_id,
                .ctrl = m.ctrl,
                .alt = m.alt,
                .shift = m.shift,
            } });
        },
        .show_status_hint => |s| {
            // The JSON parse arena is freed after dispatch: hand the screen an
            // owned copy, which it frees after copying into its status buffer.
            if (s.text.len == 0) {
                senders.sendToScreen(.{ .show_status_hint = .{
                    .text = "",
                    .duration_ms = s.duration_ms,
                } }) catch {};
            } else {
                const text = try allocator.dupe(u8, s.text);
                senders.sendToScreen(.{ .show_status_hint = .{
                    .text = text,
                    .duration_ms = s.duration_ms,
                } }) catch {
                    allocator.free(text);
                };
            }
        },
        .first_client_connected => |p| {
            try senders.sendToServer(.{ .first_client_connected = .{ .client_id = client_id, .is_web_client = p.is_web_client } });
            try senders.sendToScreen(.{ .add_client = .{
                .client_id = client_id,
                .is_web_client = p.is_web_client,
                .tab_position = null,
            } });
            try senders.sendToScreen(.render);
        },
        .attach_client => |p| {
            // The screen needs the client kind to offer the web-only sticky
            // CTRL/ALT toggles in the status bar.
            try senders.sendToScreen(.{ .add_client = .{
                .client_id = client_id,
                .is_web_client = p.is_web_client,
                .tab_position = if (p.tab_position_to_focus) |tp| @as(usize, @intCast(tp)) else null,
            } });
            try senders.sendToScreen(.render);
        },
        .client_exited => {
            try senders.sendToServer(.{ .client_exit = .{ .client_id = client_id } });
        },
        .kill_session => |payload| {
            if (payload.name) |name| {
                const duped = try allocator.dupe(u8, name);
                try senders.sendToServer(.{ .kill_session_by_name = duped });
            } else {
                try senders.sendToServer(.kill_session);
            }
        },
        .conn_status => {
            try senders.sendToServer(.{ .conn_status = .{ .client_id = client_id } });
        },
        .detach_session => {},
        .terminal_pixel_dimensions => {},
        .background_color => |b| {
            const color = try allocator.dupe(u8, b.color);
            try senders.sendToScreen(.{ .terminal_background_color = color });
        },
        .foreground_color => |f| {
            const color = try allocator.dupe(u8, f.color);
            try senders.sendToScreen(.{ .terminal_foreground_color = color });
        },
        .color_registers => {},
        .start_web_server => |s| {
            // `ip` borrows the parsed JSON (freed after dispatch), so give the
            // server thread ownership of a copy.
            const ip: ?[]const u8 = if (s.ip) |i| try allocator.dupe(u8, i) else null;
            try senders.sendToServer(.{ .start_web_server = .{
                .client_id = client_id,
                .ip = ip,
                .port = s.port,
            } });
        },
        .stop_web_server => {
            try senders.sendToServer(.{ .stop_web_server = client_id });
        },
        .set_config_option => |s| {
            // Dupe before crossing the buffered channel boundary: the JSON
            // parse arena is freed after dispatchMessage returns, so the server
            // thread would read freed memory without this copy.
            const key = try allocator.dupe(u8, s.key);
            const value = try allocator.dupe(u8, s.value);
            try senders.sendToServer(.{ .set_config_option = .{
                .client_id = client_id,
                .key = key,
                .value = value,
            } });
        },
        .list_sessions => {
            try senders.sendToServer(.{ .list_sessions = client_id });
        },
        .web_server_started => {},
        .failed_to_start_web_server => {},
        .attach_watcher_client => |p| {
            // Read-only web viewers attach as watchers: they receive renders
            // but do not participate in the shared terminal size. The size is
            // only used when the session has not spawned its PTY yet.
            try senders.sendToScreen(.{ .add_watcher_client = .{
                .client_id = client_id,
                .cols = p.terminal_size.cols,
                .rows = p.terminal_size.rows,
            } });
        },
        .subscribe_to_pane_renders => |s| {
            // pane_ids is a slice into the JSON parse arena, freed after
            // dispatchMessage returns — dupe it before crossing the thread
            // boundary (screen dups it again into its subscription map).
            const pa = allocator;
            const ids = try pa.alloc(utils.data.PaneId, s.pane_ids.len);
            @memcpy(ids, s.pane_ids);
            try senders.sendToScreen(.{ .subscribe_to_pane_renders = .{
                .client_id = client_id,
                .pane_ids = ids,
                .scrollback = s.scrollback,
                .ansi = s.ansi,
            } });
        },
        .desktop_notification_response => {},
        .forwarded_reply_from_host => |f| {
            const bytes = try allocator.dupe(u8, f.reply_bytes);
            try senders.sendToScreen(.{ .forwarded_reply_from_host = .{
                .token = f.token,
                .reply_bytes = bytes,
            } });
        },
        .host_terminal_theme_changed => {},
    }
}

// ---------------------------------------------------------------------------
// routeThreadMain
// ---------------------------------------------------------------------------

/// Route thread main — reads IPC frames, dispatches to server/screen threads.
pub fn routeThreadMain(allocator: std.mem.Allocator, senders: ThreadSenders, fd: i32, client_id: u16, keybinds: *const Keybinds) !void {
    var current_mode: InputMode = .normal;
    var previous_mode: InputMode = .normal;
    var last_ctrl_q_ms: u64 = 0;

    while (true) {
        // Read the 4-byte header in full: a single read() may return fewer
        // bytes (partial reads happen on signals/backpressure). Using a
        // partially-filled header would read uninitialized stack bytes.
        var header: [4]u8 = undefined;
        var header_read: usize = 0;
        while (header_read < header.len) {
            const r = C.read(fd, header[header_read..].ptr, header.len - header_read);
            if (r <= 0) break;
            header_read += @as(usize, @intCast(r));
        }
        if (header_read < header.len) break;

        const frame_len = std.mem.readInt(u32, &header, .little);
        if (frame_len < 4 or frame_len > 1024 * 1024) {
            break;
        }

        const payload_len = frame_len - 4;
        const payload = try allocator.alloc(u8, payload_len);
        defer allocator.free(payload);

        var total_read: usize = 0;
        while (total_read < payload_len) {
            const r = C.read(fd, payload.ptr + total_read, payload_len - total_read);
            if (r <= 0) return error.ConnectionClosed;
            total_read += @as(usize, @intCast(r));
        }

        const msg = std.json.parseFromSlice(ClientToServerMsg, allocator, payload, .{}) catch {
            continue;
        };
        defer msg.deinit();

        // Sync from shared mode — picks up mode changes from screen's
        // restoreModeFromPane (focus changes that restore a pane's saved mode).
        if (senders.shared_mode) |sm| {
            current_mode = @as(InputMode, @fromBackingInt(@intCast(sm.load(.monotonic))));
        }

        try dispatchMessage(allocator, senders, client_id, msg.value, keybinds, &current_mode, &previous_mode, &last_ctrl_q_ms);
    }
}

const C = struct {
    extern "c" fn read(fd: i32, buf: [*]u8, count: usize) isize;
};
const E = struct {
    extern "c" fn __error() *i32;
};

// ===========================================================================
// Tests
// ===========================================================================

test "zeg server route dispatchMessage 不崩溃" {
    const senders = ThreadSenders{};
    const msg = ClientToServerMsg{ .client_exited = {} };
    var mode: InputMode = .normal;
    var kb = Keybinds.init(std.testing.allocator);
    defer kb.deinit();
    var last_ctrl_q_ms: u64 = 0;
    try dispatchMessage(std.testing.allocator, senders, 1, msg, &kb, &mode, &mode, &last_ctrl_q_ms);
}

test "zeg server route dispatchMessage web sticky modifiers 转发到 screen" {
    const ScreenInstruction = thread_bus.ScreenInstruction;
    var ch = thread_bus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();
    const senders = ThreadSenders{
        .to_screen = thread_bus.SenderWithContext(ScreenInstruction).init(&ch),
    };
    var mode: InputMode = .normal;
    var kb = Keybinds.init(std.testing.allocator);
    defer kb.deinit();
    var last_ctrl_q_ms: u64 = 0;
    try dispatchMessage(
        std.testing.allocator,
        senders,
        7,
        .{ .web_sticky_modifiers = .{ .ctrl = true, .alt = false } },
        &kb,
        &mode,
        &mode,
        &last_ctrl_q_ms,
    );
    const instr = ch.receive() orelse return error.TestUnexpectedResult;
    switch (instr) {
        .set_web_sticky_modifiers => |p| {
            try std.testing.expectEqual(@as(u16, 7), p.client_id);
            try std.testing.expect(p.ctrl);
            try std.testing.expect(!p.alt);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "zeg server route routeKeyInMode 按模式分发菜单点击" {
    var kb = Keybinds.init(std.testing.allocator);
    defer kb.deinit();
    kb.populateDefaults(std.testing.allocator);

    var shared = std.atomic.Value(u8).init(@backingInt(InputMode.normal));
    const senders = ThreadSenders{ .shared_mode = &shared };

    // First-line PANE tile: Ctrl+p enters pane mode.
    try routeKeyInMode(std.testing.allocator, senders, 1, &kb, .normal, "Ctrl p");
    try std.testing.expectEqual(@backingInt(InputMode.pane), shared.load(.monotonic));

    // Second-line PANE "New pane" item: n runs NewPane and returns to normal.
    shared.store(@backingInt(InputMode.pane), .monotonic);
    try routeKeyInMode(std.testing.allocator, senders, 1, &kb, .pane, "n");
    try std.testing.expectEqual(@backingInt(InputMode.normal), shared.load(.monotonic));

    // Unknown display-only chords are a harmless no-op.
    try routeKeyInMode(std.testing.allocator, senders, 1, &kb, .normal, "Ctrl+unknown");
}

test "zeg server route routeAction switch_to_mode" {
    const senders = ThreadSenders{};
    var mode: InputMode = .normal;
    var prev: InputMode = .normal;
    try routeAction(std.testing.allocator, senders, 1, .{ .switch_to_mode = .{ .input_mode = .pane } }, &mode, &prev);
    try std.testing.expect(mode == .pane);
}

test "zeg server route expand_status_main 转发到 screen" {
    const ScreenInstruction = thread_bus.ScreenInstruction;
    var ch = thread_bus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();
    const senders = ThreadSenders{
        .to_screen = thread_bus.SenderWithContext(ScreenInstruction).init(&ch),
    };
    var mode: InputMode = .normal;
    var prev: InputMode = .normal;
    try routeAction(std.testing.allocator, senders, 1, .expand_status_main, &mode, &prev);
    const instr = ch.receive() orelse return error.TestUnexpectedResult;
    try std.testing.expect(instr == .expand_status_main);
    try std.testing.expectEqual(InputMode.normal, mode);
}

test "zeg server route cycle_status_menu 转发到 screen" {
    const ScreenInstruction = thread_bus.ScreenInstruction;
    var ch = thread_bus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();
    const senders = ThreadSenders{
        .to_screen = thread_bus.SenderWithContext(ScreenInstruction).init(&ch),
    };
    var mode: InputMode = .normal;
    var prev: InputMode = .normal;
    try routeAction(std.testing.allocator, senders, 1, .cycle_status_menu, &mode, &prev);
    const instr = ch.receive() orelse return error.TestUnexpectedResult;
    try std.testing.expect(instr == .cycle_status_expansion);
    try std.testing.expectEqual(InputMode.normal, mode);
}

test "zeg server route routeKeyInMode 菜单点击先折叠展开的状态栏菜单" {
    const ScreenInstruction = thread_bus.ScreenInstruction;
    var kb = Keybinds.init(std.testing.allocator);
    defer kb.deinit();
    kb.populateDefaults(std.testing.allocator);
    var ch = thread_bus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();
    var shared = std.atomic.Value(u8).init(@backingInt(InputMode.normal));
    const senders = ThreadSenders{
        .to_screen = thread_bus.SenderWithContext(ScreenInstruction).init(&ch),
        .shared_mode = &shared,
    };
    try routeKeyInMode(std.testing.allocator, senders, 1, &kb, .normal, "Ctrl p");
    // A status-bar menu click collapses the transient expansion first, then
    // switches mode.
    const first = ch.receive() orelse return error.TestUnexpectedResult;
    try std.testing.expect(first == .collapse_status_expansion);
    const second = ch.receive() orelse return error.TestUnexpectedResult;
    try std.testing.expect(second == .switch_to_mode);
    try std.testing.expectEqual(@backingInt(InputMode.pane), shared.load(.monotonic));
}

test "zeg server route expand_status_hints 转发到 screen" {
    const ScreenInstruction = thread_bus.ScreenInstruction;
    var ch = thread_bus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();
    const senders = ThreadSenders{
        .to_screen = thread_bus.SenderWithContext(ScreenInstruction).init(&ch),
    };
    var mode: InputMode = .normal;
    var prev: InputMode = .normal;
    try routeAction(std.testing.allocator, senders, 1, .expand_status_hints, &mode, &prev);
    const instr = ch.receive() orelse return error.TestUnexpectedResult;
    try std.testing.expect(instr == .expand_status_hints);
    // Expanding hints never leaves NORMAL.
    try std.testing.expectEqual(InputMode.normal, mode);
}

test "zeg server route routeAction move_focus" {
    const senders = ThreadSenders{};
    var mode: InputMode = .normal;
    var prev: InputMode = .normal;
    try routeAction(std.testing.allocator, senders, 1, .{ .move_focus = .{ .direction = .left } }, &mode, &prev);
    try routeAction(std.testing.allocator, senders, 1, .{ .move_focus = .{ .direction = .right } }, &mode, &prev);
    try routeAction(std.testing.allocator, senders, 1, .{ .move_focus = .{ .direction = .up } }, &mode, &prev);
    try routeAction(std.testing.allocator, senders, 1, .{ .move_focus = .{ .direction = .down } }, &mode, &prev);
}

test "zeg server route routeAction no_op" {
    const senders = ThreadSenders{};
    var mode: InputMode = .normal;
    var prev: InputMode = .normal;
    try routeAction(std.testing.allocator, senders, 1, .no_op, &mode, &prev);
}

test "zeg server route routeAction detach 先恢复 NORMAL 再断开" {
    const ScreenInstruction = thread_bus.ScreenInstruction;
    const ServerInstruction = thread_bus.ServerInstruction;
    var screen_ch = thread_bus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer screen_ch.deinit();
    var server_ch = thread_bus.Channel(ServerInstruction).init(std.testing.allocator);
    defer server_ch.deinit();

    // SESSION menu up (Ctrl+o), the user presses `d` (= Detach).
    var shared = std.atomic.Value(u8).init(@backingInt(InputMode.session));
    const senders = ThreadSenders{
        .to_screen = thread_bus.SenderWithContext(ScreenInstruction).init(&screen_ch),
        .to_server = thread_bus.SenderWithContext(ServerInstruction).init(&server_ch),
        .shared_mode = &shared,
    };
    var mode: InputMode = .session;
    var prev: InputMode = .normal;
    try routeAction(std.testing.allocator, senders, 3, .detach, &mode, &prev);

    // The screen leaves the menu and the shared mode the next attach reads is
    // NORMAL, so a plain `d` reaches the pane instead of detaching again.
    const to_screen = screen_ch.receive() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.meta.eql(to_screen, ScreenInstruction{ .switch_to_mode = .{ .client_id = 3, .mode = .normal } }));
    try std.testing.expectEqual(@as(u8, @backingInt(InputMode.normal)), shared.load(.monotonic));
    try std.testing.expectEqual(InputMode.normal, mode);
    try std.testing.expectEqual(InputMode.normal, prev);

    // The client's own mode is synced first, then the detach is requested.
    const first_server = server_ch.receive() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.meta.eql(first_server, ServerInstruction{ .change_mode = .{ .client_id = 3, .mode = @intCast(@backingInt(InputMode.normal)) } }));
    const second_server = server_ch.receive() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.meta.eql(second_server, ServerInstruction{ .detach_client = 3 }));
}

test "zeg server route convertIpcAction quit" {
    const converted = try convertIpcAction(std.testing.allocator, .quit);
    try std.testing.expect(converted == .quit);
}

test "zeg server route convertIpcAction switch_to_mode" {
    const converted = try convertIpcAction(std.testing.allocator, .{ .switch_to_mode = .{ .input_mode = .resize } });
    try std.testing.expect(converted == .switch_to_mode);
}

test "zeg server route isCtrlDoubleTapGesture 只匹配纯 Ctrl+q" {
    const KM = utils.data.KeyModifier;
    const KWM = utils.data.KeyWithModifier;

    var ctrl = std.EnumSet(KM).empty;
    ctrl.insert(.ctrl);
    try std.testing.expect(isCtrlDoubleTapGesture(KWM.initWithModifiers(.{ .char = 'q' }, ctrl)));

    // Plain q, Ctrl+Shift+q and Ctrl+Alt+q must not trigger the double-tap.
    try std.testing.expect(!isCtrlDoubleTapGesture(KWM.init(.{ .char = 'q' })));
    var ctrl_shift = std.EnumSet(KM).empty;
    ctrl_shift.insert(.ctrl);
    ctrl_shift.insert(.shift);
    try std.testing.expect(!isCtrlDoubleTapGesture(KWM.initWithModifiers(.{ .char = 'q' }, ctrl_shift)));
    var ctrl_alt = std.EnumSet(KM).empty;
    ctrl_alt.insert(.ctrl);
    ctrl_alt.insert(.alt);
    try std.testing.expect(!isCtrlDoubleTapGesture(KWM.initWithModifiers(.{ .char = 'q' }, ctrl_alt)));
}

test "zeg server route PANE e 进入导出输入模式" {
    var kb = Keybinds.init(std.testing.allocator);
    defer kb.deinit();
    kb.populateDefaults(std.testing.allocator);

    var shared = std.atomic.Value(u8).init(@backingInt(InputMode.pane));
    const senders = ThreadSenders{ .shared_mode = &shared };

    try routeKeyInMode(std.testing.allocator, senders, 1, &kb, .pane, "e");
    // The first bound action enters rename_pane (the inline input buffer); the
    // second marks the screen prompt as an export prompt.
    try std.testing.expectEqual(@backingInt(InputMode.rename_pane), shared.load(.monotonic));
}

test "zeg server route 编辑窗格标题使用具体编辑器程序名" {
    const cases = [_]struct { editor: []const u8, path: []const u8, want: []const u8 }{
        .{ .editor = "vim", .path = "src/main.zig", .want = "Vim: src/main.zig" },
        .{ .editor = "/usr/local/bin/nano -w", .path = "/tmp/a b.txt", .want = "Nano: /tmp/a b.txt" },
        .{ .editor = "pico", .path = "notes.txt", .want = "Pico: notes.txt" },
        .{ .editor = "code --wait", .path = "lib/x.zig", .want = "Code: lib/x.zig" },
        .{ .editor = "", .path = "x", .want = "Vi: x" },
    };
    for (cases) |case| {
        const title = try buildEditPaneTitleAlloc(std.testing.allocator, case.editor, case.path);
        defer std.testing.allocator.free(title);
        try std.testing.expectEqualStrings(case.want, title);
    }
}

test "zeg server route 二级菜单模式识别" {
    try std.testing.expect(!isSecondaryMenuMode(.normal));
    try std.testing.expect(!isSecondaryMenuMode(.locked));
    try std.testing.expect(!isSecondaryMenuMode(.rename_tab));
    try std.testing.expect(!isSecondaryMenuMode(.rename_pane));
    try std.testing.expect(isSecondaryMenuMode(.pane));
    try std.testing.expect(isSecondaryMenuMode(.tab));
    try std.testing.expect(isSecondaryMenuMode(.scroll));
    try std.testing.expect(isSecondaryMenuMode(.search));
    try std.testing.expect(isSecondaryMenuMode(.enter_search));
    try std.testing.expect(isSecondaryMenuMode(.session));
    try std.testing.expect(isSecondaryMenuMode(.theme));
    try std.testing.expect(isSecondaryMenuMode(.copy));
    try std.testing.expect(isSecondaryMenuMode(.tmux));
}
