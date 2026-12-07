/// Session serialization — save/load sessions for resurrection.

const std = @import("std");
const data = @import("data.zig");
const pane_size = @import("pane_size.zig");
const sessions = @import("sessions.zig");

pub const PaneId = data.PaneId;
pub const Size = pane_size.Size;

/// POSIX C declarations for file I/O and directory operations.
///
/// Note: on macOS ARM64, `open()` is a variadic C function. Zig's `extern "c" fn open`
/// cannot pass the variadic `mode` argument correctly, so files are created with mode 0.
/// We work around this by using `fchmod()` after file creation.
const C = struct {
    extern "c" fn open(path: [*:0]const u8, flags: i32, mode: u32) i32;
    extern "c" fn close(fd: i32) i32;
    extern "c" fn read(fd: i32, buf: [*]u8, count: usize) isize;
    extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
    extern "c" fn lseek(fd: i32, offset: i64, whence: i32) i64;
    extern "c" fn mkdir(path: [*:0]const u8, mode: u16) i32;
    extern "c" fn fchmod(fd: i32, mode: u16) i32;
    extern "c" fn unlink(path: [*:0]const u8) i32;
};

const SEEK_END: i32 = 2;
const SEEK_SET: i32 = 0;

// ---------------------------------------------------------------------------
// Serialized data types
// ---------------------------------------------------------------------------

/// Maximum scrollback rows serialized per pane for resurrection. Keeps
/// `session.json` bounded even for panes with a large scroll buffer.
pub const MAX_SCROLLBACK_LINES: usize = 2000;

/// A serialized pane for session resurrection.
pub const SerializedPane = struct {
    id: PaneId,
    x: usize,
    y: usize,
    rows: usize,
    cols: usize,
    pid: ?u32 = null,
    title: []const u8 = "",
    plugin_url: ?[]const u8 = null,
    command: ?[]const u8 = null,
    /// Stable layout role (`role="editor"`), restored before PTY spawn.
    role: ?[]const u8 = null,
    args: [][]const u8 = &.{},
    cwd: ?[]const u8 = null,
    is_plugin: bool = false,
    is_floating: bool = false,
    is_suppressed: bool = false,
    /// Plain text of the pane's scrollback + viewport, replayed into the new
    /// pane on resurrection so its content survives an EXITED session.
    scrollback: ?[]const u8 = null,
    /// Hidden panes of this pane's stack, in creation order (oldest first).
    /// Empty when the pane is not stacked.
    stack: []const SerializedPane = &.{},
    /// Creation index of this (visible) pane within its stack. Only meaningful
    /// when `stack` is non-empty.
    stack_head: u32 = 0,
};

/// A serialized tab for session resurrection.
pub const SerializedTab = struct {
    position: u32,
    name: []const u8,
    panes: []const SerializedPane = &.{},
    is_sync_active: bool = false,
};

/// Full session data for serialization.
pub const SerializedSession = struct {
    name: []const u8,
    tabs: []const SerializedTab = &.{},
    version: []const u8 = "",
};

/// Get the data directory for a specific session.
fn getSessionDataDir(allocator: std.mem.Allocator, data_dir: []const u8, name: []const u8) ![]u8 {
    if (!sessions.isValidSessionName(name)) return error.InvalidSessionName;
    return std.fmt.allocPrint(allocator, "{s}/sessions/{s}", .{ data_dir, name });
}

/// Get the session.json path for a specific session.
fn getSessionJsonPath(allocator: std.mem.Allocator, data_dir: []const u8, name: []const u8) ![]u8 {
    if (!sessions.isValidSessionName(name)) return error.InvalidSessionName;
    return std.fmt.allocPrint(allocator, "{s}/sessions/{s}/session.json", .{ data_dir, name });
}

/// Ensure a directory exists (create if needed), recursively.
fn ensureDir(path: []const u8) void {
    if (path.len == 0) return;
    const a = std.heap.page_allocator;
    var i: usize = if (path[0] == '/') 1 else 0;
    while (i <= path.len) : (i += 1) {
        if (i != path.len and path[i] != '/') continue;
        const prefix = path[0..i];
        const z = a.dupeSentinel(u8, prefix, 0) catch return;
        defer a.free(z);
        _ = C.mkdir(z, 0o755);
    }
}

/// Read the entire contents of a file into an allocated buffer.
fn readFileAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const z_path = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(z_path);

    const fd = C.open(z_path, 0, 0);
    if (fd < 0) return error.FileNotFound;
    defer _ = C.close(fd);

    const file_size = C.lseek(fd, 0, SEEK_END);
    if (file_size <= 0 or file_size >= 1024 * 1024) return error.FileTooLarge;
    _ = C.lseek(fd, 0, SEEK_SET);

    const buf = try allocator.alloc(u8, @intCast(file_size));
    const n = C.read(fd, buf.ptr, @intCast(file_size));
    if (n <= 0) {
        allocator.free(buf);
        return error.ReadFailed;
    }
    return buf;
}

/// Write content to a file, overwriting if it exists.
fn writeFileAlloc(path: []const u8, content: []const u8) !void {
    const a = std.heap.page_allocator;
    const z_path = try a.dupeSentinel(u8, path, 0);
    defer a.free(z_path);

    // open() on macOS ARM64 can't pass variadic mode arg correctly;
    // file gets mode 0. fchmod() sets the correct permissions afterward.
    const fd = C.open(z_path, @bitCast(std.posix.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }), 0o600);
    if (fd < 0) return error.FileCreateFailed;
    defer _ = C.close(fd);

    _ = C.fchmod(fd, 0o600);

    const n = C.write(fd, content.ptr, content.len);
    if (n < 0) return error.WriteFailed;
}

// ---------------------------------------------------------------------------
// JSON serialization helper (Zig 0.17: no std.io.Writer, use ArrayList directly)
// ---------------------------------------------------------------------------

fn appendStr(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try buf.appendSlice(allocator, s);
}

fn appendDecimal(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, value: anytype) !void {
    var tmp: [64]u8 = undefined;
    var n: usize = @intCast(value);
    var i: usize = 0;
    if (n == 0) {
        tmp[i] = '0';
        i = 1;
    } else {
        while (n > 0) : (n /= 10) {
            tmp[i] = @as(u8, @intCast((n % 10) + '0'));
            i += 1;
        }
        // Reverse in place
        var j: usize = 0;
        while (j < i / 2) {
            const t = tmp[j];
            tmp[j] = tmp[i - j - 1];
            tmp[i - j - 1] = t;
            j += 1;
        }
    }
    try buf.appendSlice(allocator, tmp[0..i]);
}

fn appendJsonString(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try buf.append(allocator, '"');
    for (s) |c| {
        switch (c) {
            '"' => try buf.appendSlice(allocator, "\\\""),
            '\\' => try buf.appendSlice(allocator, "\\\\"),
            '\n' => try buf.appendSlice(allocator, "\\n"),
            '\r' => try buf.appendSlice(allocator, "\\r"),
            '\t' => try buf.appendSlice(allocator, "\\t"),
            0...0x08, 0x0B...0x0C, 0x0E...0x1F => {
                try buf.appendSlice(allocator, "\\u00");
                try buf.append(allocator, @as(u8, @intCast(c >> 4)));
                try buf.append(allocator, @as(u8, @intCast(c & 0xF)));
            },
            else => try buf.append(allocator, c),
        }
    }
    try buf.append(allocator, '"');
}

fn appendPaneToJson(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, pane: SerializedPane) !void {
    try buf.append(allocator, '{');

    try appendStr(buf, allocator, "\"id\":\"");
    try appendStr(buf, allocator, paneIdToString(pane.id));
    try appendStr(buf, allocator, "\"");

    try appendStr(buf, allocator, ",\"x\":");
    try appendDecimal(buf, allocator, pane.x);
    try appendStr(buf, allocator, ",\"y\":");
    try appendDecimal(buf, allocator, pane.y);
    try appendStr(buf, allocator, ",\"rows\":");
    try appendDecimal(buf, allocator, pane.rows);
    try appendStr(buf, allocator, ",\"cols\":");
    try appendDecimal(buf, allocator, pane.cols);

    if (pane.pid) |pid| {
        try appendStr(buf, allocator, ",\"pid\":");
        try appendDecimal(buf, allocator, pid);
    }

    if (pane.title.len > 0) {
        try appendStr(buf, allocator, ",\"title\":");
        try appendJsonString(buf, allocator, pane.title);
    }

    if (pane.plugin_url) |url| {
        try appendStr(buf, allocator, ",\"plugin_url\":");
        try appendJsonString(buf, allocator, url);
    }

    if (pane.command) |cmd| {
        try appendStr(buf, allocator, ",\"command\":");
        try appendJsonString(buf, allocator, cmd);
    }

    if (pane.role) |role| {
        try appendStr(buf, allocator, ",\"role\":");
        try appendJsonString(buf, allocator, role);
    }

    if (pane.scrollback) |sb| {
        if (sb.len > 0) {
            try appendStr(buf, allocator, ",\"scrollback\":");
            try appendJsonString(buf, allocator, sb);
        }
    }

    try appendStr(buf, allocator, ",\"is_plugin\":");
    try appendStr(buf, allocator, if (pane.is_plugin) "true" else "false");

    try appendStr(buf, allocator, ",\"is_floating\":");
    try appendStr(buf, allocator, if (pane.is_floating) "true" else "false");

    try appendStr(buf, allocator, ",\"is_suppressed\":");
    try appendStr(buf, allocator, if (pane.is_suppressed) "true" else "false");

    // Stacked panes: the hidden panes (creation order) travel with the visible
    // one so an EXITED session can be resurrected with its stacks intact.
    if (pane.stack.len > 0) {
        try appendStr(buf, allocator, ",\"stack_head\":");
        try appendDecimal(buf, allocator, pane.stack_head);
        try appendStr(buf, allocator, ",\"stack\":[");
        for (pane.stack, 0..) |sp, i| {
            if (i > 0) try buf.append(allocator, ',');
            try appendPaneToJson(buf, allocator, sp);
        }
        try buf.append(allocator, ']');
    }

    try buf.append(allocator, '}');
}

fn appendTabToJson(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, tab: SerializedTab) !void {
    try buf.append(allocator, '{');

    try appendStr(buf, allocator, "\"position\":");
    try appendDecimal(buf, allocator, tab.position);
    try appendStr(buf, allocator, ",\"name\":");
    try appendJsonString(buf, allocator, tab.name);

    if (tab.panes.len > 0) {
        try appendStr(buf, allocator, ",\"panes\":[");
        for (tab.panes, 0..) |pane, i| {
            if (i > 0) try buf.append(allocator, ',');
            try appendPaneToJson(buf, allocator, pane);
        }
        try buf.append(allocator, ']');
    }

    try appendStr(buf, allocator, ",\"is_sync_active\":");
    try appendStr(buf, allocator, if (tab.is_sync_active) "true" else "false");

    try buf.append(allocator, '}');
}

/// Convert PaneId to string representation (allocates via page_allocator).
fn paneIdToString(id: PaneId) []const u8 {
    const a = std.heap.page_allocator;
    return switch (id) {
        .terminal => |idx| std.fmt.allocPrint(a, "terminal-{d}", .{idx}) catch "terminal-0",
        .plugin => |idx| std.fmt.allocPrint(a, "plugin-{d}", .{idx}) catch "plugin-0",
    };
}

/// Parse one serialized pane (recursively including its hidden stacked panes).
fn parseSerializedPane(a: std.mem.Allocator, pane_obj: std.json.ObjectMap) !SerializedPane {
    const title_str = if (pane_obj.get("title")) |t| t.string else "";
    var stack: []const SerializedPane = &.{};
    if (pane_obj.get("stack")) |stack_json| {
        var list: std.ArrayList(SerializedPane) = .empty;
        for (stack_json.array.items) |sp| {
            try list.append(a, try parseSerializedPane(a, sp.object));
        }
        stack = try list.toOwnedSlice(a);
    }
    return SerializedPane{
        .id = stringToPaneId(pane_obj.get("id").?.string),
        .x = @intCast(pane_obj.get("x").?.integer),
        .y = @intCast(pane_obj.get("y").?.integer),
        .rows = @intCast(pane_obj.get("rows").?.integer),
        .cols = @intCast(pane_obj.get("cols").?.integer),
        .pid = if (pane_obj.get("pid")) |p| @intCast(p.integer) else null,
        .title = try a.dupe(u8, title_str),
        .role = if (pane_obj.get("role")) |r| try a.dupe(u8, r.string) else null,
        .is_plugin = if (pane_obj.get("is_plugin")) |p| p.bool else false,
        .is_floating = if (pane_obj.get("is_floating")) |f| f.bool else false,
        .is_suppressed = if (pane_obj.get("is_suppressed")) |s| s.bool else false,
        .scrollback = if (pane_obj.get("scrollback")) |s| try a.dupe(u8, s.string) else null,
        .stack = stack,
        .stack_head = if (pane_obj.get("stack_head")) |h| @intCast(h.integer) else 0,
    };
}

/// Parse a string representation back to PaneId.
fn stringToPaneId(s: []const u8) PaneId {
    if (std.mem.startsWith(u8, s, "terminal-")) {
        const num = std.fmt.parseInt(u32, s["terminal-".len..], 10) catch 0;
        return PaneId{ .terminal = num };
    }
    if (std.mem.startsWith(u8, s, "plugin-")) {
        const num = std.fmt.parseInt(u32, s["plugin-".len..], 10) catch 0;
        return PaneId{ .plugin = num };
    }
    return PaneId{ .terminal = 0 };
}

// ---------------------------------------------------------------------------
// Serialization / deserialization
// ---------------------------------------------------------------------------

/// Serialize a session to its data directory as session.json.
pub fn saveSession(session: SerializedSession, data_dir: []const u8) !void {
    const a = std.heap.page_allocator;

    // Ensure the session data directory exists
    const session_dir = try getSessionDataDir(a, data_dir, session.name);
    defer a.free(session_dir);
    ensureDir(session_dir);

    // Build JSON manually
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);

    try appendStr(&buf, a, "{\"name\":");
    try appendJsonString(&buf, a, session.name);
    try appendStr(&buf, a, ",\"version\":");
    try appendJsonString(&buf, a, session.version);

    if (session.tabs.len > 0) {
        try appendStr(&buf, a, ",\"tabs\":[");
        for (session.tabs, 0..) |tab, i| {
            if (i > 0) try buf.append(a, ',');
            try appendTabToJson(&buf, a, tab);
        }
        try buf.append(a, ']');
    }

    try buf.append(a, '}');

    // Write to disk
    const json_path = try getSessionJsonPath(a, data_dir, session.name);
    defer a.free(json_path);
    try writeFileAlloc(json_path, buf.items);
}

/// Deserialize a session from its data directory.
pub fn loadSession(name: []const u8, data_dir: []const u8) !SerializedSession {
    const a = std.heap.page_allocator;

    const json_path = try getSessionJsonPath(a, data_dir, name);
    defer a.free(json_path);

    const content = try readFileAlloc(a, json_path);
    defer a.free(content);

    // Parse JSON using std.json.parseFromSlice (Zig 0.17 API)
    const parsed = try std.json.parseFromSlice(std.json.Value, a, content, .{});
    defer parsed.deinit();

    const root = parsed.value.object;

    const session_name = root.get("name").?.string;
    const version = if (root.get("version")) |v| v.string else "";

    // Parse tabs
    var tabs: std.ArrayList(SerializedTab) = .empty;
    errdefer tabs.deinit(a);

    if (root.get("tabs")) |tabs_json| {
        for (tabs_json.array.items) |tab_json| {
            const tab_obj = tab_json.object;
            const tab_name = tab_obj.get("name").?.string;
            const position = @as(u32, @intCast(tab_obj.get("position").?.integer));
            const is_sync = if (tab_obj.get("is_sync_active")) |s| s.bool else false;

            // Parse panes
            var panes: std.ArrayList(SerializedPane) = .empty;
            errdefer panes.deinit(a);
            if (tab_obj.get("panes")) |panes_json| {
                for (panes_json.array.items) |pane_json| {
                    try panes.append(a, try parseSerializedPane(a, pane_json.object));
                }
            }

            try tabs.append(a, .{
                .position = position,
                .name = try a.dupe(u8, tab_name),
                .panes = try panes.toOwnedSlice(a),
                .is_sync_active = is_sync,
            });
        }
    }

    return SerializedSession{
        .name = try a.dupe(u8, session_name),
        .tabs = try tabs.toOwnedSlice(a),
        .version = if (version.len > 0) try a.dupe(u8, version) else "",
    };
}

test "zeg utils session_serialization SerializedPane 构造" {
    const pane = SerializedPane{
        .id = .{ .terminal = 1 },
        .x = 0,
        .y = 0,
        .rows = 24,
        .cols = 80,
    };
    try std.testing.expect(pane.id == .terminal);
    try std.testing.expectEqual(@as(usize, 24), pane.rows);
}

test "zeg utils session_serialization SerializedSession 构造" {
    const session = SerializedSession{ .name = "test", .version = "1" };
    try std.testing.expectEqualStrings("test", session.name);
}

test "zeg utils session_serialization saveSession 写入" {
    const session = SerializedSession{
        .name = "ztest-session-01",
        .version = "0.1.0",
        .tabs = &.{
            .{
                .position = 0,
                .name = "main",
                .panes = &.{
                    .{ .id = .{ .terminal = 1 }, .x = 0, .y = 0, .rows = 24, .cols = 80 },
                },
            },
        },
    };
    try saveSession(session, "/tmp");
    // Note: test leaves behind a /tmp/sessions/ztest-session-01/session.json file
}

test "zeg utils session_serialization loadSession 读取" {
    // First save, then load
    const session = SerializedSession{
        .name = "ztest-session-load-01",
        .version = "0.1.0",
        .tabs = &.{
            .{ .position = 0, .name = "editor", .panes = &.{} },
        },
    };
    try saveSession(session, "/tmp");

    const loaded = try loadSession("ztest-session-load-01", "/tmp");
    defer {
        std.heap.page_allocator.free(loaded.name);
        if (loaded.version.len > 0) std.heap.page_allocator.free(loaded.version);
        for (loaded.tabs) |t| {
            std.heap.page_allocator.free(t.name);
            for (t.panes) |_| {}
            std.heap.page_allocator.free(t.panes);
        }
        std.heap.page_allocator.free(loaded.tabs);
    }
    try std.testing.expectEqualStrings("ztest-session-load-01", loaded.name);
    try std.testing.expectEqual(@as(usize, 1), loaded.tabs.len);
    try std.testing.expectEqualStrings("editor", loaded.tabs[0].name);
}

test "zeg utils session_serialization loadSession 不存在" {
    // Attempting to load a non-existent session should return FileNotFound
    const result = loadSession("nonexistent-zzz-01", "/tmp");
    try std.testing.expect(result == error.FileNotFound);
}

test "zeg utils session_serialization scrollback 往返" {
    const A = std.heap.page_allocator;
    const session = SerializedSession{
        .name = "ztest-session-scrollback",
        .version = "0.1.0",
        .tabs = &.{
            .{ .position = 0, .name = "main", .panes = &.{
                .{
                    .id = .{ .terminal = 1 },
                    .x = 0,
                    .y = 0,
                    .rows = 24,
                    .cols = 80,
                    .title = "Pane #1",
                    .scrollback = "line1\nline2\n",
                },
            } },
        },
    };
    try saveSession(session, "/tmp");

    const loaded = try loadSession("ztest-session-scrollback", "/tmp");
    defer {
        A.free(loaded.name);
        if (loaded.version.len > 0) A.free(loaded.version);
        for (loaded.tabs) |t| {
            A.free(t.name);
            for (t.panes) |pn| {
                if (pn.title.len > 0) A.free(pn.title);
                if (pn.scrollback) |sb| A.free(sb);
            }
            A.free(t.panes);
        }
        A.free(loaded.tabs);
    }
    try std.testing.expectEqual(@as(usize, 1), loaded.tabs[0].panes.len);
    try std.testing.expectEqualStrings("Pane #1", loaded.tabs[0].panes[0].title);
    try std.testing.expectEqualStrings("line1\nline2\n", loaded.tabs[0].panes[0].scrollback.?);
}

test "zeg utils session_serialization 栈窗格往返" {
    const A = std.heap.page_allocator;
    const hidden = try A.alloc(SerializedPane, 2);
    hidden[0] = .{ .id = .{ .terminal = 1 }, .x = 0, .y = 0, .rows = 24, .cols = 80, .title = "one" };
    hidden[1] = .{ .id = .{ .terminal = 3 }, .x = 0, .y = 0, .rows = 24, .cols = 80, .title = "three" };
    const session = SerializedSession{
        .name = "ztest-session-stack",
        .version = "0.1.0",
        .tabs = &.{
            .{ .position = 0, .name = "main", .panes = &.{
                .{
                    .id = .{ .terminal = 2 },
                    .x = 0,
                    .y = 0,
                    .rows = 24,
                    .cols = 80,
                    .title = "two",
                    .stack = hidden,
                    .stack_head = 1,
                },
            } },
        },
    };
    try saveSession(session, "/tmp");

    const loaded = try loadSession("ztest-session-stack", "/tmp");
    defer {
        A.free(loaded.name);
        if (loaded.version.len > 0) A.free(loaded.version);
        for (loaded.tabs) |t| {
            A.free(t.name);
            for (t.panes) |pn| {
                if (pn.title.len > 0) A.free(pn.title);
                if (pn.scrollback) |sb| A.free(sb);
                for (pn.stack) |sp| {
                    if (sp.title.len > 0) A.free(sp.title);
                    if (sp.scrollback) |sb| A.free(sb);
                }
                if (pn.stack.len > 0) A.free(pn.stack);
            }
            A.free(t.panes);
        }
        A.free(loaded.tabs);
    }
    const visible = loaded.tabs[0].panes[0];
    try std.testing.expectEqual(@as(usize, 2), visible.stack.len);
    try std.testing.expectEqual(@as(u32, 1), visible.stack_head);
    try std.testing.expectEqualStrings("two", visible.title);
    try std.testing.expectEqualStrings("one", visible.stack[0].title);
    try std.testing.expectEqualStrings("three", visible.stack[1].title);
}

test "zeg utils session_serialization 拒绝路径穿越的会话名" {
    const bad = SerializedSession{ .name = "../../etc", .version = "0.1.0" };
    try std.testing.expectError(error.InvalidSessionName, saveSession(bad, "/tmp"));
    try std.testing.expectError(error.InvalidSessionName, loadSession("../../etc", "/tmp"));
}
