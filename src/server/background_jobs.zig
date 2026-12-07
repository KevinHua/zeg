/// Background jobs — asynchronous tasks running in separate threads.
///
/// Handles run_command (process execution with output capture) and
/// web_request (HTTP requests) by executing the work and sending
/// protobuf-encoded results back to the requesting plugin.

const std = @import("std");
const builtin = @import("builtin");
const thread_bus = @import("thread_bus.zig");
const Bus = thread_bus.Bus;
const BackgroundJob = thread_bus.BackgroundJob;
const utils = @import("utils");
const pb = utils.plugin_api.pb;

/// C externs for process execution (no Zig 0.17 std wrappers for these).
const C = struct {
    extern "c" fn popen(command: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
    extern "c" fn pclose(stream: *anyopaque) c_int;
    extern "c" fn fread(buf: *anyopaque, size: usize, count: usize, stream: *anyopaque) usize;
    extern "c" fn feof(stream: *anyopaque) c_int;
};

/// Upper bound on the output captured from a plugin-triggered process. The
/// plugin picks the command/URL, so without a cap it could make the server
/// thread allocate until the machine swaps.
const MAX_CAPTURED_BYTES: usize = 4 * 1024 * 1024;

/// Quote a string for the POSIX shell used by `popen` below. URLs come from
/// terminal output, so they must never be interpolated unquoted.
fn shellQuote(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '\'');
    for (value) |c| {
        if (c == '\'') {
            try out.appendSlice(allocator, "'\\''");
        } else {
            try out.append(allocator, c);
        }
    }
    try out.append(allocator, '\'');
    return out.toOwnedSlice(allocator);
}

/// Substitute the quoted URL into a custom opener command. `{}` is replaced
/// where it appears; without a placeholder the URL is appended as one
/// argument. The URL is already shell-quoted.
fn appendUrlToCommand(allocator: std.mem.Allocator, template: []const u8, quoted_url: []const u8) ![]u8 {
    if (std.mem.indexOf(u8, template, "{}") == null) {
        return std.fmt.allocPrint(allocator, "{s} {s}", .{ template, quoted_url });
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var rest = template;
    while (std.mem.indexOf(u8, rest, "{}")) |at| {
        try out.appendSlice(allocator, rest[0..at]);
        try out.appendSlice(allocator, quoted_url);
        rest = rest[at + 2 ..];
    }
    try out.appendSlice(allocator, rest);
    return out.toOwnedSlice(allocator);
}

/// Open `url` with the platform's default handler. The background-jobs thread
/// is the right place for this blocking `popen`/`pclose` pair.
///
/// `ZEG_OPEN_URL_COMMAND` overrides the platform opener. It may contain `{}`
/// for the quoted URL; otherwise the URL is appended. This is the hook for
/// SSH users: point it at a bridge that opens the URL on their local machine.
fn openUrl(allocator: std.mem.Allocator, url: []const u8) void {
    const quoted = shellQuote(allocator, url) catch return;
    defer allocator.free(quoted);

    const custom = if (std.c.getenv("ZEG_OPEN_URL_COMMAND")) |cmd_z| std.mem.span(cmd_z) else "";
    const command = if (custom.len > 0)
        appendUrlToCommand(allocator, custom, quoted) catch return
    else blk: {
        const opener = switch (builtin.os.tag) {
            .macos => "open",
            else => "xdg-open",
        };
        break :blk std.fmt.allocPrint(allocator, "{s} {s} >/dev/null 2>&1", .{ opener, quoted }) catch return;
    };
    defer allocator.free(command);
    const z = allocator.dupeSentinel(u8, command, 0) catch return;
    defer allocator.free(z);
    const stream = C.popen(z, "r") orelse return;
    _ = C.pclose(stream);
}

/// Main event loop for the background jobs thread.
pub fn backgroundJobsMain(allocator: std.mem.Allocator, bus: *Bus(BackgroundJob)) void {
    while (true) {
        const instr = bus.recv() orelse break;
        switch (instr) {
            .display_pane_error => |p| {
                _ = bus.senders.sendToScreen(.{ .add_red_pane_frame_color_override = .{
                    .pane_ids = p.pane_ids,
                    .text = p.text,
                } }) catch {};
            },
            .render_to_clients => {
                _ = bus.senders.sendToScreen(.render_to_clients) catch {};
            },
            .highlight_panes_with_message => |p| {
                _ = bus.senders.sendToScreen(.{ .add_highlight_pane_frame_color_override = .{
                    .pane_ids = p.pane_ids,
                    .text = p.text,
                } }) catch {};
            },
            .clear_help_text => |p| {
                _ = bus.senders.sendToServer(.{ .clear_mouse_help_text = p.client_id }) catch {};
            },
            .set_timer => |p| {
                const us: u32 = @intFromFloat(p.secs * 1_000_000.0);
                const Sleep = struct { extern "c" fn usleep(usecs: u32) c_int; };
                _ = Sleep.usleep(us);

                var pb_buf = std.ArrayList(u8).empty;
                defer pb_buf.deinit(allocator);
                var w = pb.encode.Writer{ .buf = &pb_buf, .allocator = allocator };
                pb.codec.encodeEvent(&w, .{ .timer = @as(f32, @floatFromInt(p.callback_id)) }) catch { return; };

                const owned = allocator.dupe(u8, pb_buf.items) catch { return; };
                _ = bus.senders.sendToPlugin(.{ .update = .{
                    .plugin_id = p.plugin_id,
                    .bytes = owned,
                    .should_free = true,
                } }) catch { allocator.free(owned); };
            },
            .run_command => |p| {
                // Free received instruction data (heap-allocated by the sender with the shared allocator)
                defer {
                    if (p.command.len > 0) allocator.free(p.command);
                    for (p.args) |arg| if (arg.len > 0) allocator.free(arg);
                    allocator.free(p.args);
                }
                // Execute command, capture output, send RunCommandResult to plugin
                var cmd_buf = std.ArrayList(u8).empty;
                defer cmd_buf.deinit(allocator);
                cmd_buf.appendSlice(allocator, p.command) catch {};
                for (p.args) |arg| {
                    // Args are passed as one argv entry each (same as
                    // route.zig's buildRunCommandLine): unquoted they would be
                    // split and every shell metacharacter would be live.
                    const quoted = shellQuote(allocator, arg) catch continue;
                    defer allocator.free(quoted);
                    cmd_buf.append(allocator, ' ') catch {};
                    cmd_buf.appendSlice(allocator, quoted) catch {};
                }
                const full_cmd = cmd_buf.toOwnedSlice(allocator) catch { return; };
                defer allocator.free(full_cmd);
                const shell_cmd = std.fmt.allocPrint(allocator, "{s} 2>&1", .{full_cmd}) catch { return; };
                defer allocator.free(shell_cmd);
                const cmd_z = allocator.dupeSentinel(u8, shell_cmd, 0) catch { return; };
                defer allocator.free(cmd_z);

                const stream = C.popen(cmd_z, "r") orelse {
                    return;
                };
                var output = std.ArrayList(u8).empty;
                defer output.deinit(allocator);
                var buf: [4096]u8 = undefined;
                while (C.feof(stream) == 0) {
                    const n = C.fread(&buf, 1, buf.len, stream);
                    if (n > 0) {
                        const room = MAX_CAPTURED_BYTES -| output.items.len;
                        output.appendSlice(allocator, buf[0..@min(@as(usize, @intCast(n)), room)]) catch {};
                        if (output.items.len >= MAX_CAPTURED_BYTES) break;
                    }
                }
                const exit_status = C.pclose(stream);

                var pb_buf = std.ArrayList(u8).empty;
                defer pb_buf.deinit(allocator);
                var w = pb.encode.Writer{ .buf = &pb_buf, .allocator = allocator };
                pb.codec.encodeEvent(&w, .{ .run_command_result = .{
                    .exit_code = if (exit_status >= 0) @as(i32, @intCast(exit_status)) else null,
                    .stdout = output.items,
                    .stderr = &.{},
                } }) catch { return; };

                const owned = allocator.dupe(u8, pb_buf.items) catch { return; };
                _ = bus.senders.sendToPlugin(.{ .update = .{
                    .plugin_id = p.plugin_id,
                    .bytes = owned,
                    .should_free = true,
                } }) catch { allocator.free(owned); };
            },
            .web_request => |p| {
                // Free received instruction data on exit (heap-allocated by the sender with the shared allocator)
                defer {
                    if (p.url.len > 0) allocator.free(p.url);
                    if (p.verb.len > 0) allocator.free(p.verb);
                    if (p.body.len > 0) allocator.free(p.body);
                }
                // Use curl via popen to make the HTTP request. Both the verb
                // and the URL are plugin-supplied: quote them like `openUrl`
                // does, otherwise a `'` in the URL closes the quote and the
                // rest runs as shell commands.
                const quoted_verb = shellQuote(allocator, p.verb) catch { return; };
                defer allocator.free(quoted_verb);
                const quoted_url = shellQuote(allocator, p.url) catch { return; };
                defer allocator.free(quoted_url);
                const shell = std.fmt.allocPrint(allocator, "curl -s -o /dev/stdout -w '%{{http_code}}' -X {s} {s} 2>/dev/null", .{ quoted_verb, quoted_url }) catch { return; };
                defer allocator.free(shell);
                const shell_z = allocator.dupeSentinel(u8, shell, 0) catch { return; };
                defer allocator.free(shell_z);

                const stream = C.popen(shell_z, "r") orelse {
                    sendWebRequestError(allocator, bus, p.plugin_id, "popen failed");
                    return;
                };
                var body = std.ArrayList(u8).empty;
                defer body.deinit(allocator);
                var buf: [4096]u8 = undefined;
                while (C.feof(stream) == 0) {
                    const n = C.fread(&buf, 1, buf.len, stream);
                    if (n > 0) {
                        const room = MAX_CAPTURED_BYTES -| body.items.len;
                        body.appendSlice(allocator, buf[0..@min(@as(usize, @intCast(n)), room)]) catch {};
                        if (body.items.len >= MAX_CAPTURED_BYTES) break;
                    }
                }
                const exit = C.pclose(stream);
                _ = exit;

                // Last 3 chars of output are the HTTP status code (from -w '%{http_code}')
                const status_start = if (body.items.len >= 3) body.items.len - 3 else 0;
                const status_str = body.items[status_start..];
                const status: i32 = std.fmt.parseInt(i32, status_str, 10) catch 0;
                if (body.items.len >= 3) body.shrinkAndFree(allocator, body.items.len - 3);

                var pb_buf = std.ArrayList(u8).empty;
                defer pb_buf.deinit(allocator);
                var w = pb.encode.Writer{ .buf = &pb_buf, .allocator = allocator };
                pb.codec.encodeEvent(&w, .{ .web_request_result = .{
                    .status = status,
                    .headers = &.{},
                    .body = body.items,
                } }) catch { return; };

                const owned = allocator.dupe(u8, pb_buf.items) catch { return; };
                _ = bus.senders.sendToPlugin(.{ .update = .{
                    .plugin_id = p.plugin_id,
                    .bytes = owned,
                    .should_free = true,
                } }) catch { allocator.free(owned); };
            },
            .open_url => |p| {
                defer allocator.free(p.url);
                openUrl(allocator, p.url);
            },
            .exit => break,
        }
    }
}

/// Send an error result for a failed web request.
fn sendWebRequestError(allocator: std.mem.Allocator, bus: *Bus(BackgroundJob), plugin_id: u32, err_msg: []const u8) void {
    var pb_buf = std.ArrayList(u8).empty;
    defer pb_buf.deinit(allocator);

    var w = pb.encode.Writer{ .buf = &pb_buf, .allocator = allocator };
    pb.codec.encodeEvent(&w, .{ .web_request_result = .{
        .status = 0,
        .headers = &.{},
        .body = err_msg,
    } }) catch return;

    const owned = allocator.dupe(u8, pb_buf.items) catch return;
    _ = bus.senders.sendToPlugin(.{ .update = .{
        .plugin_id = plugin_id,
        .bytes = owned,
        .should_free = true,
    } }) catch {
        allocator.free(owned);
    };
}

// ===========================================================================
// Tests
// ===========================================================================

test "zeg server background_jobs BackgroundJob 构造" {
    const job: BackgroundJob = .exit;
    try std.testing.expect(job == .exit);
}


test "zeg server background_jobs shellQuote 防止 shell 注入" {
    const a = std.testing.allocator;
    const plain = try shellQuote(a, "https://example.com/a?b=1&c=2");
    defer a.free(plain);
    try std.testing.expectEqualStrings("'https://example.com/a?b=1&c=2'", plain);

    const quote = try shellQuote(a, "https://example.com/a'b");
    defer a.free(quote);
    try std.testing.expectEqualStrings("'https://example.com/a'\\''b'", quote);
}

test "zeg server background_jobs appendUrlToCommand 支持占位符和追加" {
    const a = std.testing.allocator;
    const replaced = try appendUrlToCommand(a, "ssh host open {}", "'https://x/a b'");
    defer a.free(replaced);
    try std.testing.expectEqualStrings("ssh host open 'https://x/a b'", replaced);

    const appended = try appendUrlToCommand(a, "xdg-open", "'https://x'");
    defer a.free(appended);
    try std.testing.expectEqualStrings("xdg-open 'https://x'", appended);

    const twice = try appendUrlToCommand(a, "bridge {} --url={}", "'u'");
    defer a.free(twice);
    try std.testing.expectEqualStrings("bridge 'u' --url='u'", twice);
}
