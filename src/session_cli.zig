/// Session status probing, session picker and session kill/action helpers.
const std = @import("std");
const builtin = @import("builtin");
const utils = @import("utils");
const cli_types = @import("cli_types.zig");
const cli_posix = @import("cli_posix.zig");
const SOL_LOCAL = cli_posix.SOL_LOCAL;
const LOCAL_PEERPID = cli_posix.LOCAL_PEERPID;
const SOL_SOCKET = cli_posix.SOL_SOCKET;
const SO_PEERCRED = cli_posix.SO_PEERCRED;
const C = cli_posix.C;
const AF_UNIX = cli_posix.AF_UNIX;
const SOCK_STREAM = cli_posix.SOCK_STREAM;
const SOCKADDR_UN_LEN = cli_posix.SOCKADDR_UN_LEN;
const SockAddrUnix = cli_posix.SockAddrUnix;
const Termios = cli_posix.Termios;
const PICKER_LFLAG_MASK = cli_posix.PICKER_LFLAG_MASK;
const PICKER_IFLAG_MASK = cli_posix.PICKER_IFLAG_MASK;
const PollFd = cli_posix.PollFd;
const POLLIN = cli_posix.POLLIN;
const SIGTERM = cli_posix.SIGTERM;
const SIGKILL = cli_posix.SIGKILL;
const cli_output = @import("cli_output.zig");
const formatDuration = cli_output.formatDuration;
const stdoutPrint = cli_output.stdoutPrint;
const cli_runtime = @import("cli_runtime.zig");
const canConnectToServer = cli_runtime.canConnectToServer;

/// Reply to a `conn_status` query: attached-client count and the session's
/// cosmetic title (display name). `title` is allocated with the allocator the
/// caller passed to `querySessionStatus` and is empty when no title is set.
pub const SessionStatus = struct {
    client_count: u32,
    title: []u8,

    pub fn deinit(self: SessionStatus, allocator: std.mem.Allocator) void {
        if (self.title.len > 0) allocator.free(self.title);
    }
};

/// Ask a running server how many *other* clients are attached and what its
/// cosmetic title is. Returns null if the socket is stale or the server does
/// not answer in time.
///
/// The server treats every connection as a render target, so the `conn_status`
/// reply can arrive *behind* one or more `render` frames (a live, attached
/// session pushes a frame as soon as we connect). Skip everything that is not
/// the reply instead of parsing only the first frame — that used to make
/// `zeg ls` report every live session as "detached".
pub fn querySessionStatus(allocator: std.mem.Allocator, socket_path: []const u8) ?SessionStatus {
    const pa = std.heap.page_allocator;
    const fd = C.socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return null;
    defer _ = C.close(fd);

    var addr = SockAddrUnix{};
    if (socket_path.len >= addr.sun_path.len) return null;
    @memcpy(addr.sun_path[0..socket_path.len], socket_path);
    if (C.connect(fd, &addr, SOCKADDR_UN_LEN) < 0) return null;

    const msg = utils.ipc.framing.encodeClientToServerMsg(pa, .{ .conn_status = {} }) catch return null;
    defer pa.free(msg);
    var sent: usize = 0;
    while (sent < msg.len) {
        const n = C.write(fd, msg.ptr + sent, msg.len - sent);
        if (n <= 0) return null;
        sent += @intCast(n);
    }

    var waited_ms: i64 = 0;
    while (waited_ms < 500) {
        var pfd = [_]PollFd{.{ .fd = fd, .events = POLLIN, .revents = 0 }};
        const ready = C.poll(&pfd, 1, @intCast(500 - waited_ms));
        if (ready <= 0) return null;
        waited_ms += 100;

        var header: [4]u8 = undefined;
        var hgot: usize = 0;
        while (hgot < 4) {
            const n = C.read(fd, header[hgot..].ptr, 4 - hgot);
            if (n <= 0) return null;
            hgot += @intCast(n);
        }
        const total_len = std.mem.readInt(u32, &header, .little);
        if (total_len < 4 or total_len > 1024 * 1024) return null;
        const body = pa.alloc(u8, total_len - 4) catch return null;
        defer pa.free(body);
        var bgot: usize = 0;
        while (bgot < body.len) {
            const n = C.read(fd, body.ptr + bgot, body.len - bgot);
            if (n <= 0) return null;
            bgot += @intCast(n);
        }

        const parsed = std.json.parseFromSlice(utils.ipc.ServerToClientMsg, pa, body, .{}) catch continue;
        defer parsed.deinit();
        switch (parsed.value) {
            .conn_status => |st| return .{
                .client_count = st.client_count,
                .title = if (st.title.len > 0) (allocator.dupe(u8, st.title) catch return null) else "",
            },
            // Renders (and anything else the server streams) are not the reply.
            else => {},
        }
    }
    return null;
}

test "zeg cli querySessionStatus 跳过 render 帧取到 conn_status" {
    // A live, attached session pushes a render frame to every new connection, so
    // the `conn_status` reply arrives behind it. Parsing only the first frame
    // made `zeg ls` label every live session "detached".
    const aa = std.testing.allocator;
    var path_buf: [108]u8 = @splat(0);
    const path_len = (try std.fmt.bufPrint(path_buf[0 .. path_buf.len - 1], "/tmp/zeg-status-{d}.sock", .{C.getpid()})).len;
    const path: [:0]const u8 = path_buf[0..path_len :0];
    _ = C.unlink(path.ptr);

    const listen_fd = C.socket(AF_UNIX, SOCK_STREAM, 0);
    try std.testing.expect(listen_fd >= 0);
    defer _ = C.close(listen_fd);
    var addr = SockAddrUnix{};
    @memcpy(addr.sun_path[0..path.len], path);
    try std.testing.expect(C.bind(listen_fd, &addr, SOCKADDR_UN_LEN) == 0);
    defer _ = C.unlink(path.ptr);
    try std.testing.expect(C.listen(listen_fd, 1) == 0);

    const Fake = struct {
        fn readAll(fd: i32, buf: []u8) bool {
            var got: usize = 0;
            while (got < buf.len) {
                const n = C.read(fd, buf.ptr + got, buf.len - got);
                if (n <= 0) return false;
                got += @intCast(n);
            }
            return true;
        }

        fn writeFrame(fd: i32, body: []const u8) void {
            var hdr: [4]u8 = undefined;
            std.mem.writeInt(u32, &hdr, @intCast(4 + body.len), .little);
            _ = C.write(fd, &hdr, hdr.len);
            _ = C.write(fd, body.ptr, body.len);
        }

        fn run(lfd: i32) void {
            const conn = C.accept(lfd, null, null);
            if (conn < 0) return;
            defer _ = C.close(conn);
            // Drain the request (header + body), then answer like the server.
            var hdr: [4]u8 = undefined;
            if (!readAll(conn, &hdr)) return;
            const len = std.mem.readInt(u32, &hdr, .little);
            const req = std.heap.page_allocator.alloc(u8, len - 4) catch return;
            defer std.heap.page_allocator.free(req);
            if (!readAll(conn, req)) return;
            // A live session pushes a render frame to every new connection;
            // the real server sends it as a binary frame now. It must be
            // skipped (not JSON-parsed) before the conn_status reply.
            var render_body: [6]u8 = undefined;
            render_body[0] = utils.ipc.framing.render_frame_tag;
            std.mem.writeInt(u16, render_body[1..3], 0, .little); // cols
            std.mem.writeInt(u16, render_body[3..5], 0, .little); // rows
            render_body[5] = 'x';
            writeFrame(conn, &render_body);
            writeFrame(conn, "{\"conn_status\":{\"client_count\":3,\"title\":\"dev\"}}");
        }
    };

    const server = try std.Thread.spawn(.{}, Fake.run, .{listen_fd});
    defer server.join();

    const status = querySessionStatus(aa, path) orelse return error.TestUnexpectedResult;
    defer status.deinit(aa);
    try std.testing.expectEqual(@as(u32, 3), status.client_count);
    try std.testing.expectEqualStrings("dev", status.title);
}

/// A live (running) session discovered by a bare `zeg`. Resurrectable
/// (EXITED) sessions have no live socket and are therefore never included.
pub const LiveSession = struct {
    name: []const u8,
    socket_path: []const u8,
    /// Cosmetic session title (display name), empty when unset.
    title: []const u8 = "",
    /// Number of clients already attached (0 = idle/detached).
    client_count: u32,
    /// Epoch seconds of the session's last activity: the mtime of its saved
    /// `session.json` (written when the last client exits/detaches), falling
    /// back to the socket's creation time for sessions never saved yet.
    last_seconds: i64 = 0,
    /// True when `last_seconds` comes from a saved `session.json` (a real last
    /// exit) rather than the socket creation time.
    saved: bool = false,
};

/// What a bare `zeg` should do for the sessions it found.
pub const BareAction = enum {
    /// No live session: create one.
    new,
    /// One or more live sessions: list them all and let the user choose.
    pick,
};

/// Decide what a bare `zeg` should do:
///   * no live sessions → create a new one;
///   * one or more live sessions (attached or detached) → always show the
///     picker, so the user sees everything that is already running instead of
///     being silently bound to (or missing) an existing session.
pub fn decideBareAction(sessions: []const LiveSession) BareAction {
    return if (sessions.len == 0) .new else .pick;
}

/// Scan the per-user socket directory for live sessions, asking each server
/// how many clients it already has. Since the directory is per-user (and
/// sockets are owner-only), only this user's sessions are visible. Stale
/// sockets are skipped; EXITED/resurrectable sessions live under the data dir
/// and are naturally excluded.
pub fn listLiveSessions(allocator: std.mem.Allocator) ![]LiveSession {
    var result: std.ArrayList(LiveSession) = .empty;
    errdefer {
        for (result.items) |s| {
            allocator.free(s.name);
            allocator.free(s.socket_path);
            if (s.title.len > 0) allocator.free(s.title);
        }
        result.deinit(allocator);
    }

    const z_dir = try allocator.dupeSentinel(u8, cli_types.socket_dir, 0);
    defer allocator.free(z_dir);
    const dir = std.c.opendir(z_dir.ptr) orelse return try result.toOwnedSlice(allocator);
    defer _ = std.c.closedir(dir);

    // Saved sessions live under the data dir; their `session.json` mtime is
    // the last time the session exited/was detached.
    const session_dir = utils.sessions.getSessionDir(allocator) catch null;
    defer if (session_dir) |d| allocator.free(d);

    while (std.c.readdir(dir)) |entry| {
        const name_ptr: [*:0]const u8 = @ptrCast(&entry.name);
        const entry_name = std.mem.sliceTo(name_ptr, 0);
        if (!std.mem.endsWith(u8, entry_name, ".sock")) continue;
        const base = entry_name[0 .. entry_name.len - ".sock".len];
        if (base.len == 0) continue;

        const socket_path = try std.fmt.allocPrint(allocator, "{s}{s}", .{ cli_types.socket_dir, entry_name });
        errdefer allocator.free(socket_path);
        // A null answer means the socket is stale (server gone) — skip it.
        const status = querySessionStatus(allocator, socket_path) orelse {
            allocator.free(socket_path);
            continue;
        };
        const count = status.client_count;

        // Order by the last time the session was saved (i.e. its last client
        // exit/detach). Fall back to the socket mtime for a session that has
        // never been saved yet.
        var last_seconds: i64 = utils.sessions.fileMtimeSeconds(socket_path) orelse 0;
        var saved = false;
        if (session_dir) |d| {
            const json_path = std.fmt.allocPrint(allocator, "{s}/{s}/session.json", .{ d, base }) catch null;
            if (json_path) |jp| {
                defer allocator.free(jp);
                if (utils.sessions.fileMtimeSeconds(jp)) |m| {
                    last_seconds = m;
                    saved = true;
                }
            }
        }

        const name_dup = try allocator.dupe(u8, base);
        errdefer allocator.free(name_dup);
        try result.append(allocator, .{
            .name = name_dup,
            .socket_path = socket_path,
            .title = status.title,
            .client_count = count,
            .last_seconds = last_seconds,
            .saved = saved,
        });
    }

    // Most recent last-exit/activity first; ties break on name for stability.
    std.mem.sortUnstable(LiveSession, result.items, {}, liveSessionNewerFirst);

    return try result.toOwnedSlice(allocator);
}

/// Session ordering for the bare-`zeg` picker: most recent last-exit/activity
/// first, with the name ascending as a deterministic tie-breaker.
pub fn liveSessionNewerFirst(_: void, a: LiveSession, b: LiveSession) bool {
    if (a.last_seconds != b.last_seconds) return a.last_seconds > b.last_seconds;
    return std.mem.lessThan(u8, a.name, b.name);
}

// ---------------------------------------------------------------------------
// Interactive session picker (bare `zeg` / `zeg attach` with no name)
// ---------------------------------------------------------------------------

/// Keys understood by the session picker.
pub const PickerKey = union(enum) {
    up,
    down,
    enter,
    /// `n`: the trailing `[n] New session` entry, selected immediately.
    new_session,
    /// A digit: jump the highlight to that session index (Enter confirms).
    digit: u8,
    /// Esc / Ctrl+C: leave the picker without touching any session.
    cancel,
    /// Anything else (including unknown escape sequences) is ignored.
    unknown,
};

/// Minimal raw-mode handle for the picker: no line buffering, no echo and no
/// signal generation (we handle Ctrl+C ourselves so the terminal settings are
/// always restored). Output processing stays untouched, so `\n` still works.
pub const PickerTty = struct {
    orig: Termios = undefined,
    raw: bool = false,

    pub fn enter() PickerTty {
        var raw: Termios = undefined;
        if (C.tcgetattr(0, &raw) < 0) return .{};
        const orig = raw;
        raw.c_lflag &= ~@as(@TypeOf(raw.c_lflag), @intCast(PICKER_LFLAG_MASK));
        raw.c_iflag &= ~@as(@TypeOf(raw.c_iflag), @intCast(PICKER_IFLAG_MASK)); // keep CR distinct; Ctrl+S must not freeze
        raw.c_cc[@backingInt(std.posix.V.MIN)] = 1;
        raw.c_cc[@backingInt(std.posix.V.TIME)] = 0;
        if (C.tcsetattr(0, 0, &raw) < 0) return .{}; // TCSANOW
        return .{ .orig = orig, .raw = true };
    }

    pub fn leave(self: *PickerTty) void {
        if (!self.raw) return;
        self.raw = false;
        _ = C.tcsetattr(0, 0, &self.orig); // TCSANOW
    }
};

/// Read up to `buf.len` bytes, waiting at most `timeout_ms` for the first one.
pub fn readWithTimeout(buf: []u8, timeout_ms: i32) ?usize {
    var pfd = [_]PollFd{.{ .fd = 0, .events = POLLIN, .revents = 0 }};
    if (C.poll(&pfd, 1, timeout_ms) <= 0) return null;
    const n = C.read(0, buf.ptr, buf.len);
    if (n <= 0) return null;
    return @intCast(n);
}

/// Result of reading an ESC-prefixed key sequence.
pub const EscapeKey = union(enum) {
    up,
    down,
    /// Left/Right/Home/End and other sequences the pickers do not use.
    other,
    /// A lone Esc (or a truncated/invalid sequence).
    cancel,
};

/// Read the rest of an ESC-prefixed sequence. Arrow keys arrive as
/// `ESC [ A/B` (CSI) or `ESC O A/B` (SS3); a lone `ESC` cancels.
pub fn readEscapeKey() EscapeKey {
    // Distinguish a lone Esc from an escape sequence: arrow keys arrive in
    // one burst, so a 40ms gap means "just Esc".
    var prefix: [1]u8 = undefined;
    const got = readWithTimeout(&prefix, 40) orelse return .cancel;
    if (got != 1 or (prefix[0] != '[' and prefix[0] != 'O')) return .cancel;
    // Consume the rest of the sequence (parameters such as `1;2` for modified
    // arrows) up to its final byte, so leftover digits are never mistaken for
    // session indices.
    var final: u8 = 0;
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        var cb: [1]u8 = undefined;
        if (readWithTimeout(&cb, 40) != 1) return .cancel;
        if (cb[0] >= 0x40 and cb[0] <= 0x7e) {
            final = cb[0];
            break;
        }
    }
    return switch (final) {
        'A' => .up,
        'B' => .down,
        else => .other,
    };
}

/// Read one key chord for the attach picker.
pub fn readPickerKey() PickerKey {
    var b: [1]u8 = undefined;
    const n = C.read(0, &b, 1);
    if (n <= 0) return .cancel;

    switch (b[0]) {
        '\r', '\n' => return .enter,
        0x03 => return .cancel, // Ctrl+C (ISIG is off)
        0x1b => return switch (readEscapeKey()) {
            .up => .up,
            .down => .down,
            .other => .unknown,
            .cancel => .cancel,
        },
        'k' => return .up,
        'j' => return .down,
        'n', 'N' => return .new_session,
        '0'...'9' => return .{ .digit = b[0] - '0' },
        else => return .unknown,
    }
}

pub const SessionActionKind = enum { kill, delete };

/// The key that confirms this picker: `k` for kill, `d` for delete.
pub fn actionKey(kind: SessionActionKind) u8 {
    return switch (kind) {
        .kill => 'k',
        .delete => 'd',
    };
}

/// Keys understood by the delete/kill picker. Arrow keys move the focus;
/// the command's own key (`d` for delete, `k` for kill) confirms.
pub const ActionPickerKey = union(enum) {
    up,
    down,
    confirm,
    enter,
    cancel,
    unknown,
};

/// Read one key chord for the delete/kill picker.
pub fn readActionPickerKey(kind: SessionActionKind) ActionPickerKey {
    var b: [1]u8 = undefined;
    const n = C.read(0, &b, 1);
    if (n <= 0) return .cancel;

    switch (b[0]) {
        '\r', '\n' => return .enter,
        0x03 => return .cancel, // Ctrl+C (ISIG is off)
        0x1b => return switch (readEscapeKey()) {
            .up => .up,
            .down => .down,
            .other => .unknown,
            .cancel => .cancel,
        },
        else => {
            if (b[0] == actionKey(kind) or b[0] == std.ascii.toUpper(actionKey(kind))) return .confirm;
            return .unknown;
        },
    }
}

/// Display label for a live session: `name`, or `name: title` when the session
/// has a cosmetic title. The name is always the id (socket file) and never
/// changes when the title is edited.
pub fn sessionLabel(s: LiveSession) []const u8 {
    if (s.title.len == 0) return s.name;
    return std.fmt.allocPrint(std.heap.page_allocator, "{s}: {s}", .{ s.name, s.title }) catch s.name;
}

/// Free the label allocated by `sessionLabel` (no-op for the `name` fallback).
pub fn freeSessionLabel(s: LiveSession, label: []const u8) void {
    if (s.title.len == 0 or label.ptr == s.name.ptr) return;
    std.heap.page_allocator.free(label);
}

/// Move the picker highlight by one entry, wrapping around.
pub fn movePickerSelection(selected: usize, count: usize, down: bool) usize {
    if (count == 0) return 0;
    if (down) return (selected + 1) % count;
    return if (selected == 0) count - 1 else selected - 1;
}

/// Draw the picker block: one line per live session, the trailing `[n] New
/// session` and `Esc: cancel` entries, then the key hint. When `redraw` is set
/// the cursor is moved back over the previously drawn block first, so the list
/// updates in place.
pub fn printPickerList(sessions: []const LiveSession, selected: usize, now: i64, redraw: bool) void {
    const rows = sessions.len + 2;
    if (redraw) stdoutPrint("\x1b[{d}A", .{rows + 1});

    for (sessions, 0..) |s, i| {
        const is_selected = i == selected;
        const state: []const u8 = if (s.client_count == 0) "detached" else "attached";
        var age_buf: [32]u8 = undefined;
        const age: u64 = if (s.last_seconds > 0 and now > s.last_seconds)
            @intCast(now - s.last_seconds)
        else
            0;
        const age_str = formatDuration(age, &age_buf);
        const when: []const u8 = if (s.saved) "last exit" else "created";
        const label = sessionLabel(s);
        defer freeSessionLabel(s, label);
        stdoutPrint("\r\x1b[0K{s}{s}[{d}] {s} ({s}, {s} {s} ago){s}\n", .{
            if (is_selected) "> " else "  ",
            if (is_selected) "\x1b[7m" else "",
            i,
            label,
            state,
            when,
            age_str,
            if (is_selected) "\x1b[0m" else "",
        });
    }

    // Trailing "new session" entry: typed as `n`.
    const new_selected = selected == sessions.len;
    stdoutPrint("\r\x1b[0K{s}{s}[n] New session{s}\n", .{
        if (new_selected) "> " else "  ",
        if (new_selected) "\x1b[7m" else "",
        if (new_selected) "\x1b[0m" else "",
    });

    // Trailing cancel entry: Esc always cancels; Enter cancels when focused.
    const cancel_selected = selected == sessions.len + 1;
    stdoutPrint("\r\x1b[0K{s}{s}Esc: cancel{s}\n", .{
        if (cancel_selected) "> " else "  ",
        if (cancel_selected) "\x1b[7m" else "",
        if (cancel_selected) "\x1b[0m" else "",
    });

    // Key hint (also part of the redrawn block).
    stdoutPrint("\r\x1b[0K\x1b[2m(\xe2\x86\x91/\xe2\x86\x93 or j/k: move   Enter: attach   n: new session)\x1b[0m\n", .{});
}

/// Show the interactive session picker and return the chosen session index,
/// or null for "new session". Up/Down (or j/k) move the highlight, Enter
/// attaches, `n` creates a new session, digits jump to an entry, Esc/Ctrl+C
/// cancel the whole command. Only called on a tty: piped use never prompts.
pub fn promptLiveSessionChoice(sessions: []const LiveSession) ?usize {
    if (sessions.len == 0) return null;
    if (C.isatty(0) == 0 or C.isatty(1) == 0) return null;

    const now = C.time(null);
    const count = sessions.len + 2; // sessions + "[n] New session" + "Esc: cancel"
    var selected: usize = 0; // default: most recent session

    stdoutPrint("\nRunning zeg sessions (most recent first):\n", .{});

    var tty = PickerTty.enter();
    defer tty.leave();

    printPickerList(sessions, selected, now, false);

    while (true) {
        switch (readPickerKey()) {
            .up => {
                selected = movePickerSelection(selected, count, false);
                printPickerList(sessions, selected, now, true);
            },
            .down => {
                selected = movePickerSelection(selected, count, true);
                printPickerList(sessions, selected, now, true);
            },
            .enter => {
                if (selected == sessions.len + 1) {
                    // Focused `Esc: cancel` row: Enter exits the picker.
                    tty.leave();
                    stdoutPrint("\n", .{});
                    std.process.exit(0);
                }
                tty.leave();
                stdoutPrint("\n", .{});
                return if (selected < sessions.len) selected else null;
            },
            .new_session => {
                tty.leave();
                stdoutPrint("\n", .{});
                return null;
            },
            .digit => |d| {
                if (d < sessions.len) {
                    selected = d;
                    printPickerList(sessions, selected, now, true);
                }
            },
            .cancel => {
                // `std.process.exit` skips defers, so restore the tty first.
                tty.leave();
                stdoutPrint("\n", .{});
                std.process.exit(0);
            },
            .unknown => {},
        }
    }
}

// ---------------------------------------------------------------------------
// Interactive delete/kill picker (`zeg d` / `zeg k` without a name)
// ---------------------------------------------------------------------------

/// One row in the delete/kill picker. Unlike the attach picker there is no
/// trailing "new session" entry: confirming always acts on a session.
pub const ActionSession = struct {
    name: []const u8,
    title: []const u8 = "",
    client_count: u32 = 0,
    age_seconds: u64 = 0,
    is_dead: bool = false,
};

pub fn freeActionSessions(allocator: std.mem.Allocator, sessions: *std.ArrayList(ActionSession)) void {
    for (sessions.items) |s| {
        allocator.free(s.name);
        if (s.title.len > 0) allocator.free(s.title);
    }
    sessions.deinit(allocator);
}

/// Most recent activity first; live sessions before EXITED ones, then name for
/// a deterministic tie-break.
pub fn actionSessionNewerFirst(_: void, a: ActionSession, b: ActionSession) bool {
    if (a.is_dead != b.is_dead) return !a.is_dead;
    if (a.age_seconds != b.age_seconds) return a.age_seconds < b.age_seconds;
    return std.mem.lessThan(u8, a.name, b.name);
}

/// Collect the sessions the delete/kill picker should show. `kill` lists only
/// running sessions; `delete` also includes EXITED sessions with saved data.
pub fn listActionSessions(allocator: std.mem.Allocator, include_dead: bool) !std.ArrayList(ActionSession) {
    var result: std.ArrayList(ActionSession) = .empty;
    errdefer freeActionSessions(allocator, &result);

    var entries = try utils.sessions.listSessions(allocator);
    defer {
        for (entries.items) |e| allocator.free(e.name);
        entries.deinit(allocator);
    }

    for (entries.items) |e| {
        if (!include_dead and e.is_dead) continue;

        var title: []const u8 = "";
        var client_count: u32 = 0;
        if (!e.is_dead) {
            var sock_buf: [256]u8 = undefined;
            const sock: ?[]const u8 = std.fmt.bufPrint(&sock_buf, "{s}{s}.sock", .{ cli_types.socket_dir, e.name }) catch null;
            if (sock) |sp| {
                if (querySessionStatus(allocator, sp)) |status| {
                    defer status.deinit(allocator);
                    client_count = status.client_count;
                    if (status.title.len > 0) {
                        title = try allocator.dupe(u8, status.title);
                    }
                }
            }
        }
        errdefer if (title.len > 0) allocator.free(title);

        const name = try allocator.dupe(u8, e.name);
        errdefer allocator.free(name);
        try result.append(allocator, .{
            .name = name,
            .title = title,
            .client_count = client_count,
            .age_seconds = e.age_seconds,
            .is_dead = e.is_dead,
        });
    }

    std.mem.sortUnstable(ActionSession, result.items, {}, actionSessionNewerFirst);
    return result;
}

pub fn actionSessionLabel(s: ActionSession) []const u8 {
    if (s.title.len == 0) return s.name;
    return std.fmt.allocPrint(std.heap.page_allocator, "{s}: {s}", .{ s.name, s.title }) catch s.name;
}

pub fn freeActionSessionLabel(s: ActionSession, label: []const u8) void {
    if (s.title.len == 0 or label.ptr == s.name.ptr) return;
    std.heap.page_allocator.free(label);
}

pub fn actionVerb(kind: SessionActionKind) []const u8 {
    return switch (kind) {
        .kill => "kill",
        .delete => "delete",
    };
}

/// Draw the delete/kill picker block. `redraw_from` is the number of rows in
/// the previous block (null for the first draw); it lets the cursor return to
/// the top even when the list shrank after an action.
pub fn printActionPickerList(
    kind: SessionActionKind,
    sessions: []const ActionSession,
    selected: usize,
    redraw_from: ?usize,
) void {
    // Sessions + the trailing `Esc: cancel` row + the hint row.
    if (redraw_from) |count| stdoutPrint("\x1b[{d}A", .{count + 2});

    for (sessions, 0..) |s, i| {
        const is_selected = i == selected;
        const state: []const u8 = if (s.is_dead)
            "EXITED"
        else if (s.client_count == 0)
            "detached"
        else
            "attached";
        var age_buf: [32]u8 = undefined;
        const age_str = formatDuration(s.age_seconds, &age_buf);
        const label = actionSessionLabel(s);
        defer freeActionSessionLabel(s, label);
        stdoutPrint("\r\x1b[0K{s}{s}{s} ({s}, {s} ago){s}\n", .{
            if (is_selected) "> " else "  ",
            if (is_selected) "\x1b[7m" else "",
            label,
            state,
            age_str,
            if (is_selected) "\x1b[0m" else "",
        });
    }

    const cancel_selected = selected == sessions.len;
    stdoutPrint("\r\x1b[0K{s}{s}Esc: cancel{s}\n", .{
        if (cancel_selected) "> " else "  ",
        if (cancel_selected) "\x1b[7m" else "",
        if (cancel_selected) "\x1b[0m" else "",
    });
    stdoutPrint("\r\x1b[0K\x1b[2m(\xe2\x86\x91/\xe2\x86\x93: move   {c}: {s})\x1b[0m\n\x1b[J", .{ actionKey(kind), actionVerb(kind) });
}

/// Kill or delete the named session without writing to stdout (the picker owns
/// the screen and redraws it after the action).
pub fn runSessionAction(kind: SessionActionKind, name: []const u8) void {
    var sock_buf: [256]u8 = undefined;
    const socket = std.fmt.bufPrint(&sock_buf, "{s}{s}.sock", .{ cli_types.socket_dir, name }) catch return;
    switch (kind) {
        .kill => {
            _ = sendNamedKillSession(socket, name, false);
        },
        .delete => {
            // Wait for the server to finish saving its state before removing
            // the session directory, otherwise the exit snapshot would be
            // written back after the delete.
            if (canConnectToServer(socket)) _ = killOneServer(socket);
            utils.sessions.removeSessionData(name);
        },
    }
}

/// Interactive `zeg k` / `zeg d` without a session name. Returns after Esc, a
/// non-tty stdin/stdout, or when the last row has been acted on.
pub fn promptSessionAction(allocator: std.mem.Allocator, kind: SessionActionKind) void {
    var sessions = listActionSessions(allocator, kind == .delete) catch |err| {
        std.debug.print("zeg: could not list sessions: {s}\n", .{@errorName(err)});
        return;
    };
    defer freeActionSessions(allocator, &sessions);

    if (sessions.items.len == 0) {
        stdoutPrint("{s}\n", .{if (kind == .kill) "No running sessions found." else "No sessions found."});
        return;
    }

    // Piped use cannot move a focus. Print the names so scripts can still
    // discover them, and require an explicit name for the action.
    if (C.isatty(0) == 0 or C.isatty(1) == 0) {
        for (sessions.items) |s| stdoutPrint("{s}\n", .{s.name});
        std.debug.print("zeg: interactive selection requires a terminal; pass a session name.\n", .{});
        return;
    }

    var selected: usize = 0;
    stdoutPrint("\n{s} (most recent first):\n", .{if (kind == .kill) "Running zeg sessions" else "zeg sessions"});

    var tty = PickerTty.enter();
    defer tty.leave();

    printActionPickerList(kind, sessions.items, selected, null);

    while (sessions.items.len > 0) {
        switch (readActionPickerKey(kind)) {
            .up => {
                selected = movePickerSelection(selected, sessions.items.len + 1, false);
                printActionPickerList(kind, sessions.items, selected, sessions.items.len);
            },
            .down => {
                selected = movePickerSelection(selected, sessions.items.len + 1, true);
                printActionPickerList(kind, sessions.items, selected, sessions.items.len);
            },
            .enter => {
                if (selected == sessions.items.len) {
                    // The trailing `Esc: cancel` row: Enter cancels.
                    tty.leave();
                    stdoutPrint("\n", .{});
                    return;
                }
            },
            .confirm => {
                if (selected == sessions.items.len) {
                    // The trailing `Esc: cancel` row: activating it cancels.
                    tty.leave();
                    stdoutPrint("\n", .{});
                    return;
                }

                const victim = sessions.items[selected];
                const previous_count = sessions.items.len;
                runSessionAction(kind, victim.name);

                allocator.free(victim.name);
                if (victim.title.len > 0) allocator.free(victim.title);
                _ = sessions.orderedRemove(selected);

                if (sessions.items.len == 0) {
                    // Clear the old block before leaving, so the acted-on row
                    // does not linger on screen.
                    stdoutPrint("\x1b[{d}A\x1b[J", .{previous_count + 2});
                    break;
                }
                // `selected` is now either another session or the cancel row
                // (index == new length), so no clamp is needed.
                printActionPickerList(kind, sessions.items, selected, previous_count);
            },
            .cancel => {
                tty.leave();
                stdoutPrint("\n", .{});
                return;
            },
            .unknown => {},
        }
    }

    tty.leave();
    stdoutPrint("\n", .{});
}

/// Decide the socket a bare `zeg` (no session name, default socket) should use.
/// Returns the socket path to attach to (written into `buf`), or null when a
/// new session should be created.
pub fn chooseBareSession(allocator: std.mem.Allocator, buf: []u8) ?[]const u8 {
    const sessions = listLiveSessions(allocator) catch return null;
    defer {
        for (sessions) |s| {
            allocator.free(s.name);
            allocator.free(s.socket_path);
            if (s.title.len > 0) allocator.free(s.title);
        }
        allocator.free(sessions);
    }

    switch (decideBareAction(sessions)) {
        .new => return null,
        .pick => {
            // Headless (piped) use cannot prompt: keep the deterministic
            // fallback — reuse the first detached session, else start a new
            // one — instead of blocking on stdin.
            if (C.isatty(0) == 0 or C.isatty(1) == 0) {
                for (sessions) |s| {
                    if (s.client_count == 0) {
                        return std.fmt.bufPrint(buf, "{s}", .{s.socket_path}) catch null;
                    }
                }
                return null;
            }
            const choice = promptLiveSessionChoice(sessions) orelse return null;
            return std.fmt.bufPrint(buf, "{s}", .{sessions[choice].socket_path}) catch null;
        },
    }
}

/// Kill a single server listening on the given socket via IPC message,
/// falling back to SIGTERM → SIGKILL with short timeouts.
/// Returns true if a server was actually killed, false if the socket was stale.
pub fn killOneServer(socket_path: []const u8) bool {
    const fd = C.socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return false;
    defer _ = C.close(fd);

    var addr = SockAddrUnix{};
    if (socket_path.len >= addr.sun_path.len) return false;
    @memcpy(addr.sun_path[0..socket_path.len], socket_path);
    if (socket_path.len < addr.sun_path.len - 1) {
        addr.sun_path[socket_path.len] = 0;
    }

    if (C.connect(fd, &addr, SOCKADDR_UN_LEN) < 0) {
        _ = C.unlink(@ptrCast(socket_path.ptr));
        return false;
    }

    // Get the server's PID from the socket
    const pid = blk: {
        if (builtin.os.tag == .linux) {
            const Ucred = extern struct { pid: i32, uid: u32, gid: u32 };
            var cred = Ucred{ .pid = 0, .uid = 0, .gid = 0 };
            var cred_len: u32 = @sizeOf(Ucred);
            if (C.getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &cred, &cred_len) < 0) break :blk @as(i32, -1);
            break :blk cred.pid;
        } else {
            var pid_val: i32 = 0;
            var pid_len: u32 = @sizeOf(i32);
            if (C.getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid_val, &pid_len) < 0) break :blk @as(i32, -1);
            break :blk pid_val;
        }
    };

    // Send kill_session IPC message
    if (utils.ipc.framing.encodeClientToServerMsg(
        std.heap.c_allocator,
        utils.ipc.ClientToServerMsg{ .kill_session = .{} },
    )) |msg| {
        defer std.heap.c_allocator.free(msg);
        _ = C.write(fd, msg.ptr, msg.len);
    } else |_| {}

    // Short poll for graceful shutdown (500ms)
    var stopped = false;
    if (pid > 0) {
        var waited_ms: usize = 0;
        while (waited_ms < 500) : (waited_ms += 50) {
            _ = C.usleep(50000);
            if (C.kill(pid, 0) < 0) {
                stopped = true;
                break;
            }
        }
    }

    if (stopped) {
        _ = C.unlink(@ptrCast(socket_path.ptr));
        return true;
    }

    // SIGTERM fallback (500ms)
    if (pid > 0) {
        _ = C.kill(pid, SIGTERM);
        var waited_ms: usize = 0;
        while (waited_ms < 500) : (waited_ms += 50) {
            _ = C.usleep(50000);
            if (C.kill(pid, 0) < 0) {
                stopped = true;
                break;
            }
        }
    }

    if (!stopped and pid > 0) {
        _ = C.kill(pid, SIGKILL);
        var kwait: usize = 0;
        while (kwait < 500) : (kwait += 50) {
            _ = C.usleep(50000);
            if (C.kill(pid, 0) < 0) break;
        }
    }

    _ = C.unlink(@ptrCast(socket_path.ptr));
    return true;
}

/// Connect to the server and send a kill_session IPC message for a named session.
/// The server removes the session from its session map; the server stays running
/// if other sessions exist. Returns false when the socket cannot be reached.
/// `report_errors` is false for the interactive picker, which owns the screen.
pub fn sendNamedKillSession(socket_path: []const u8, session_name: []const u8, report_errors: bool) bool {
    const fd = C.socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return false;
    defer _ = C.close(fd);

    var addr = SockAddrUnix{};
    if (socket_path.len >= addr.sun_path.len) return false;
    @memcpy(addr.sun_path[0..socket_path.len], socket_path);
    if (socket_path.len < addr.sun_path.len - 1) {
        addr.sun_path[socket_path.len] = 0;
    }

    if (C.connect(fd, &addr, SOCKADDR_UN_LEN) < 0) {
        if (report_errors) std.debug.print("zeg: could not connect to server.\n", .{});
        return false;
    }

    const name_copy = std.heap.c_allocator.dupe(u8, session_name) catch return false;
    defer std.heap.c_allocator.free(name_copy);

    if (utils.ipc.framing.encodeClientToServerMsg(
        std.heap.c_allocator,
        utils.ipc.ClientToServerMsg{ .kill_session = .{ .name = name_copy } },
    )) |msg| {
        defer std.heap.c_allocator.free(msg);
        _ = C.write(fd, msg.ptr, msg.len);
    } else |_| return false;
    return true;
}
