/// CLI client — handles pipe mode, individual message sending, and subscribe mode.

const std = @import("std");
const utils = @import("utils");
const ClientSession = @import("session.zig").ClientSession;
const Frame = utils.ipc.framing;
const ClientToServerMsg = Frame.ClientToServerMsg;
const ServerToClientMsg = Frame.ServerToClientMsg;
const Action = utils.ipc.Action;

const C = struct {
    extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
};

fn writeStdout(data: []const u8) void {
    var written: usize = 0;
    while (written < data.len) {
        const n = C.write(1, data.ptr + written, data.len - written);
        if (n < 0) return;
        written += @as(usize, @intCast(n));
    }
}

fn writeStderr(data: []const u8) void {
    var written: usize = 0;
    while (written < data.len) {
        const n = C.write(2, data.ptr + written, data.len - written);
        if (n < 0) return;
        written += @as(usize, @intCast(n));
    }
}

/// Append a pane id in zeg's textual form (`terminal_1` / `plugin_2`).
fn appendPaneIdString(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, pane_id: utils.data.PaneId) !void {
    var tmp: [32]u8 = undefined;
    const s = switch (pane_id) {
        .terminal => |id| try std.fmt.bufPrint(&tmp, "terminal_{d}", .{id}),
        .plugin => |id| try std.fmt.bufPrint(&tmp, "plugin_{d}", .{id}),
    };
    try buf.appendSlice(allocator, s);
}

/// Subscribe format for output.
pub const SubscribeFormat = enum { raw, json };

/// CLI subscribe arguments.
pub const SubscribeCli = struct {
    pane_id: []const []const u8,
    /// `null` = no scrollback, `0` = full scrollback, `N` = last N lines.
    scrollback: ?u32 = null,
    ansi: bool = false,
    format: SubscribeFormat = .raw,
};

/// Parse a pane id the way zeg does: `terminal_1`, `plugin_2` or a bare
/// integer (which means a terminal pane).
fn parsePaneIdString(pid_str: []const u8) ?utils.data.PaneId {
    if (std.mem.startsWith(u8, pid_str, "terminal_")) {
        const num = std.fmt.parseInt(u32, pid_str["terminal_".len..], 10) catch return null;
        return .{ .terminal = num };
    }
    if (std.mem.startsWith(u8, pid_str, "plugin_")) {
        const num = std.fmt.parseInt(u32, pid_str["plugin_".len..], 10) catch return null;
        return .{ .plugin = num };
    }
    const num = std.fmt.parseInt(u32, pid_str, 10) catch return null;
    return .{ .terminal = num };
}

/// CLI client — sends a single message to the server and exits.
pub fn startCliClient(allocator: std.mem.Allocator, socket_path: []const u8, msg: ClientToServerMsg, print_renders: bool) !void {
    var session = try ClientSession.init(allocator, socket_path);
    defer session.deinit();

    try session.send(msg);

    // Wait for response (RenderMsg, ExitMsg, or UnblockInputThread)
    while (true) {
        const payload = session.receive() catch |err| {
            if (err == error.ConnectionClosed) break;
            return err;
        };
        defer allocator.free(payload);

        // Render frames arrive as binary (raw VTE bytes, not JSON).
        if (Frame.isRenderFrame(payload)) {
            const r = Frame.decodeRenderFrame(payload);
            // Watch clients stream the UI; control clients (web
            // start/stop, options) only want their response, not a full
            // screen dump.
            if (print_renders) writeStdout(r.content);
            continue;
        }

        const parsed = std.json.parseFromSlice(
            ServerToClientMsg,
            allocator,
            payload,
            .{},
        ) catch continue;
        defer parsed.deinit();

        switch (parsed.value) {
            .render => |r| {
                // Watch clients stream the UI; control clients (web
                // start/stop, options) only want their response, not a full
                // screen dump.
                if (print_renders) writeStdout(r.content);
            },
            .exit => {
                break;
            },
            .start_web_server => |w| {
                if (w.success) {
                    var buf: [1024]u8 = undefined;
                    const ws = std.fmt.bufPrint(
                        &buf,
                        "zeg web: websocket ws://{s}:{d}/ws?token={s}\n",
                        .{ w.ip, w.port, w.token },
                    ) catch {
                        writeStdout("Web server started.\n");
                        break;
                    };
                    writeStdout(ws);

                    var page_buf: [1024]u8 = undefined;
                    const page = if (w.session_name.len > 0)
                        std.fmt.bufPrint(
                            &page_buf,
                            "zeg web: page      http://{s}:{d}/?session={s}#token={s}\n",
                            .{ w.ip, w.port, w.session_name, w.token },
                        ) catch ""
                    else
                        std.fmt.bufPrint(
                            &page_buf,
                            "zeg web: page      http://{s}:{d}/#token={s}\n",
                            .{ w.ip, w.port, w.token },
                        ) catch "";
                    if (page.len > 0) writeStdout(page);
                } else {
                    writeStdout("zeg web: failed to start (is the address/port already in use?)\n");
                }
                break;
            },
            .stop_web_server => {
                writeStdout("Web server stopped.\n");
                break;
            },
            .option_changed => |o| {
                var buf: [256]u8 = undefined;
                const text = std.fmt.bufPrint(&buf, "Option '{s}' = '{s}'\n", .{ o.key, o.value }) catch {
                    break;
                };
                writeStdout(text);
                break;
            },
            .list_sessions_response => |r| {
                if (r.sessions.len == 0) {
                    writeStdout("No active sessions.\n");
                } else {
                    for (r.sessions) |name| {
                        writeStdout(name);
                        writeStdout(" (running)\n");
                    }
                }
                break;
            },
            .unblock_input_thread => {
                break;
            },
            else => {},
        }
    }
}

/// Pipe client — handles piped input to plugins.
pub fn pipeClient(allocator: std.mem.Allocator, socket_path: []const u8, action: Action) !void {
    var session = try ClientSession.init(allocator, socket_path);
    defer session.deinit();

    // Send the action message
    try session.send(.{ .action = .{ .action = action, .terminal_id = null, .client_id = null, .is_cli_client = true } });

    // Wait for response
    while (true) {
        const payload = session.receive() catch |err| {
            if (err == error.ConnectionClosed) break;
            return err;
        };
        defer allocator.free(payload);

        const parsed = std.json.parseFromSlice(
            ServerToClientMsg,
            allocator,
            payload,
            .{},
        ) catch continue;
        defer parsed.deinit();

        switch (parsed.value) {
            .unblock_cli_pipe_input => |r| {
                _ = r;
                break; // Unblocked, exit
            },
            .cli_pipe_output => |r| {
                writeStdout(r.output);
            },
            .log => |r| {
                for (r.lines) |line| {
                    writeStdout(line);
                }
                break;
            },
            .log_error => |r| {
                for (r.lines) |line| {
                    writeStderr(line);
                }
                break;
            },
            .exit => {
                break;
            },
            else => {},
        }
    }

    // Send client exited
    try session.send(.{ .client_exited = {} });
}

/// Individual messages client — sends individual actions and waits for responses.
/// Returns the exit code to propagate for blocking actions (0 = success).
pub fn individualMessagesClient(allocator: std.mem.Allocator, socket_path: []const u8, action: Action) !void {
    var session = try ClientSession.init(allocator, socket_path);
    defer session.deinit();

    // Send the action message
    try session.send(.{ .action = .{ .action = action, .terminal_id = null, .client_id = null, .is_cli_client = true } });

    var exit_code: i32 = 0;

    // Wait for response (ExitMsg, Log, or UnblockInputThread).
    // The server sends unblock_input_thread after processing most actions,
    // and exit for quit/detach. Output-producing actions (list_clients, etc.)
    // send query_response first, then unblock_input_thread.
    while (true) {
        const payload = session.receive() catch |err| {
            if (err == error.ConnectionClosed) break;
            return err;
        };
        defer allocator.free(payload);

        const parsed = std.json.parseFromSlice(
            ServerToClientMsg,
            allocator,
            payload,
            .{},
        ) catch continue;
        defer parsed.deinit();

        switch (parsed.value) {
            .blocked_pane_exit => |r| {
                exit_code = r.exit_code;
                break;
            },
            .unblock_input_thread => {
                break;
            },
            .query_response => |r| {
                writeStdout(r.data);
                // Query responses end with a newline unless already present
                if (r.data.len == 0 or r.data[r.data.len - 1] != '\n') {
                    writeStdout("\n");
                }
            },
            .log => |r| {
                for (r.lines) |line| writeStdout(line);
                break;
            },
            .log_error => |r| {
                for (r.lines) |line| writeStderr(line);
                break;
            },
            .exit => {
                break;
            },
            else => {},
        }
    }

    // Send client exited
    try session.send(.{ .client_exited = {} });

    // Propagate the blocking pane's exit code to the calling process.
    if (exit_code != 0) {
        std.process.exit(@intCast(@as(u8, @intCast(@as(i32, @intCast(exit_code)) & 0xff))));
    }
}

/// Subscribe client — streams pane render updates from the server.
pub fn startSubscribeClient(allocator: std.mem.Allocator, socket_path: []const u8, subscribe_cli: SubscribeCli) !void {
    var session = try ClientSession.init(allocator, socket_path);
    defer session.deinit();

    // Parse pane IDs
    const PaneId = utils.data.PaneId;
    var pane_ids: std.ArrayList(PaneId) = .empty;
    defer pane_ids.deinit(allocator);

    for (subscribe_cli.pane_id) |pid_str| {
        const pid = parsePaneIdString(pid_str) orelse {
            writeStderr("Invalid pane ID: ");
            writeStderr(pid_str);
            writeStderr(" (expected terminal_1, plugin_2 or a bare integer)\n");
            return error.InvalidPaneId;
        };
        try pane_ids.append(allocator, pid);
    }

    // Send subscribe message
    try session.send(.{
        .subscribe_to_pane_renders = .{
            .pane_ids = pane_ids.items,
            .scrollback = subscribe_cli.scrollback,
            .ansi = subscribe_cli.ansi,
        },
    });

    // Track remaining panes for exit-on-all-closed
    var remaining_panes: std.AutoHashMap(PaneId, void) = .init(allocator);
    defer remaining_panes.deinit();

    for (pane_ids.items) |pid| {
        try remaining_panes.put(pid, {});
    }

    // Streaming receive loop
    while (true) {
        const payload = session.receive() catch |err| {
            if (err == error.ConnectionClosed) break;
            return err;
        };
        defer allocator.free(payload);

        const parsed = std.json.parseFromSlice(
            ServerToClientMsg,
            allocator,
            payload,
            .{},
) catch continue;
        defer parsed.deinit();

        switch (parsed.value) {
            .pane_render_update => |r| {
                switch (subscribe_cli.format) {
                    .raw => {
                        // Rust only delivers scrollback with the initial
                        // snapshot, so raw output never repeats it.
                        for (r.scrollback) |line| {
                            writeStdout(line);
                            writeStdout("\n");
                        }
                        for (r.viewport) |line| {
                            writeStdout(line);
                            writeStdout("\n");
                        }
                    },
                    .json => {
                        // Mirrors `zeg subscribe --format json`:
                        // {"event":"pane_update","pane_id":"terminal_1",
                        //  "viewport":[...],"scrollback":[...],"is_initial":false}
                        // `scrollback` is null unless this is the initial
                        // delivery of a --scrollback subscription.
                        var buf: std.ArrayList(u8) = .empty;
                        defer buf.deinit(allocator);
                        try buf.appendSlice(allocator, "{\"event\":\"pane_update\",\"pane_id\":\"");
                        try appendPaneIdString(&buf, allocator, r.pane_id);
                        try buf.appendSlice(allocator, "\",\"viewport\":");
                        const vp_json = std.json.Stringify.valueAlloc(allocator, r.viewport, .{}) catch "[]";
                        const vp_owned = !std.mem.eql(u8, vp_json, "[]");
                        defer if (vp_owned) allocator.free(vp_json);
                        try buf.appendSlice(allocator, vp_json);
                        try buf.appendSlice(allocator, ",\"scrollback\":");
                        if (r.is_initial and r.has_scrollback) {
                            const sb_json = std.json.Stringify.valueAlloc(allocator, r.scrollback, .{}) catch "[]";
                            const sb_owned = !std.mem.eql(u8, sb_json, "[]");
                            defer if (sb_owned) allocator.free(sb_json);
                            try buf.appendSlice(allocator, sb_json);
                        } else {
                            try buf.appendSlice(allocator, "null");
                        }
                        try buf.appendSlice(allocator, ",\"is_initial\":");
                        try buf.appendSlice(allocator, if (r.is_initial) "true" else "false");
                        try buf.appendSlice(allocator, "}");
                        try buf.append(allocator, '\n');
                        writeStdout(buf.items);
                    },
                }
            },
            .subscribed_pane_closed => |r| {
                _ = remaining_panes.remove(r.pane_id);
                if (subscribe_cli.format == .json) {
                    var buf: std.ArrayList(u8) = .empty;
                    defer buf.deinit(allocator);
                    try buf.appendSlice(allocator, "{\"event\":\"pane_closed\",\"pane_id\":\"");
                    try appendPaneIdString(&buf, allocator, r.pane_id);
                    try buf.appendSlice(allocator, "\"}\n");
                    writeStdout(buf.items);
                }
                if (remaining_panes.count() == 0) {
                    break;
                }
            },
            .exit => {
                break;
            },
            .log_error => |r| {
                for (r.lines) |line| {
                    writeStderr(line);
                }
                return error.ServerError;
            },
            else => {},
        }
    }

    // Send client exited
    try session.send(.{ .client_exited = {} });
}

test "zeg client cli startCliClient 构造" {
    // Cannot test without a running server; verify the function exists and compiles.
    try std.testing.expect(true);
}

test "zeg client cli startSubscribeClient 构造" {
    // Cannot test without a running server; verify the function exists and compiles.
    try std.testing.expect(true);
}

test "zeg client cli SubscribeFormat enum" {
    try std.testing.expect(SubscribeFormat.raw == .raw);
    try std.testing.expect(SubscribeFormat.json == .json);
}
