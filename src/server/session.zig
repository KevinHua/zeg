/// Session state — client tracking for the Zeg server.
///
/// Manages client ID allocation and connection lifecycle.

const std = @import("std");
const thread_bus = @import("thread_bus.zig");
const ErrorContext = thread_bus.ErrorContext;
const utils = @import("utils");

// ---------------------------------------------------------------------------
// ClientInfo
// ---------------------------------------------------------------------------

/// Information about a connected client.
pub const ClientInfo = struct {
    id: u16,
    pid: u32, // client process PID (0 if unknown)
    host_terminal_theme: ?HostTerminalTheme = null,
    pixel_dimensions: ?PixelDimensions = null,
    session_id: u64,
};

pub const HostTerminalTheme = enum { dark, light };
pub const PixelDimensions = struct { width: u32, height: u32 };

// ---------------------------------------------------------------------------
// SessionState
// ---------------------------------------------------------------------------

/// Tracks connected clients and their state.
pub const SessionState = struct {
    allocator: std.mem.Allocator,
    clients: std.AutoHashMap(u16, ClientInfo),
    next_client_id: u16,
    session_id: u64,
    name: []const u8,
    /// Cosmetic display name shown after the session name (`name: title`).
    /// The socket/id stays `name`; the title is never used for addressing.
    title: []const u8,

    pub fn init(allocator: std.mem.Allocator, session_id: u64) SessionState {
        return .{
            .allocator = allocator,
            .clients = std.AutoHashMap(u16, ClientInfo).init(allocator),
            .next_client_id = 1,
            .session_id = session_id,
            .name = "",
            .title = "",
        };
    }

    pub fn deinit(self: *SessionState) void {
        if (self.name.len > 0) self.allocator.free(self.name);
        if (self.title.len > 0) self.allocator.free(self.title);
        self.clients.deinit();
    }

    /// Register a new client, assigning a unique client ID.
    pub fn addClient(self: *SessionState, pid: u32) !u16 {
        const id = self.next_client_id;
        self.next_client_id += 1;
        try self.clients.put(id, .{
            .id = id,
            .pid = pid,
            .session_id = self.session_id,
            .host_terminal_theme = null,
            .pixel_dimensions = null,
        });
        return id;
    }

    /// Remove a client by ID.
    pub fn removeClient(self: *SessionState, client_id: u16) void {
        _ = self.clients.fetchRemove(client_id);
    }

    /// Check if a client is connected.
    pub fn hasClient(self: *SessionState, client_id: u16) bool {
        return self.clients.contains(client_id);
    }

    /// Get the number of connected clients.
    pub fn clientCount(self: *SessionState) usize {
        return self.clients.count();
    }

    /// Get the first client ID (for the primary client).
    pub fn firstClientId(self: *SessionState) ?u16 {
        var it = self.clients.keyIterator();
        return it.next().?.*;
    }

    /// Update client pixel dimensions.
    pub fn setPixelDimensions(self: *SessionState, client_id: u16, dims: PixelDimensions) void {
        if (self.clients.getPtr(client_id)) |info| {
            info.pixel_dimensions = dims;
        }
    }

    /// Rename the session.
    ///
    /// The name is a path component (`<sessions>/<name>/session.json`) and is
    /// settable from clients (web included) and plugins, so an unsafe name
    /// (`../..`) must be ignored rather than written to disk later.
    pub fn rename(self: *SessionState, new_name: []const u8) void {
        if (!utils.sessions.isValidSessionName(new_name)) return;
        if (self.name.len > 0) self.allocator.free(self.name);
        self.name = self.allocator.dupe(u8, new_name) catch "";
    }

    /// Set (or clear, with an empty string) the cosmetic session title.
    /// Capped at `MAX_TITLE_CHARS` characters.
    pub fn setTitle(self: *SessionState, new_title: []const u8) void {
        if (self.title.len > 0) self.allocator.free(self.title);
        self.title = "";
        const trimmed = std.mem.trim(u8, new_title, " ");
        const capped = utils.data.truncateTitle(trimmed);
        if (capped.len > 0) {
            self.title = self.allocator.dupe(u8, capped) catch "";
        }
    }
};

// ===========================================================================
// Tests
// ===========================================================================

test "zeg server session SessionState 添加和移除客户端" {
    var state = SessionState.init(std.testing.allocator, 1);
    defer state.deinit();

    const id1 = try state.addClient(12345);
    try std.testing.expectEqual(@as(u16, 1), id1);
    try std.testing.expect(state.hasClient(id1));
    try std.testing.expectEqual(@as(usize, 1), state.clientCount());

    const id2 = try state.addClient(12346);
    try std.testing.expectEqual(@as(u16, 2), id2);
    try std.testing.expectEqual(@as(usize, 2), state.clientCount());

    state.removeClient(id1);
    try std.testing.expect(!state.hasClient(id1));
    try std.testing.expectEqual(@as(usize, 1), state.clientCount());
}

test "zeg server session SessionState 空状态" {
    var state = SessionState.init(std.testing.allocator, 0);
    defer state.deinit();
    try std.testing.expectEqual(@as(usize, 0), state.clientCount());
    try std.testing.expect(!state.hasClient(1));
}

test "zeg server session SessionState 默认 client_id 递增" {
    var state = SessionState.init(std.testing.allocator, 42);
    defer state.deinit();

    const id1 = try state.addClient(100);
    const id2 = try state.addClient(200);
    try std.testing.expect(id1 < id2);
    try std.testing.expectEqual(@as(u16, 1), id1);
    try std.testing.expectEqual(@as(u16, 2), id2);
}

test "zeg server session SessionState pixel dimensions 更新" {
    var state = SessionState.init(std.testing.allocator, 1);
    defer state.deinit();

    const id = try state.addClient(100);
    state.setPixelDimensions(id, .{ .width = 1920, .height = 1080 });

    const info = state.clients.get(id).?;
    try std.testing.expectEqual(@as(u32, 1920), info.pixel_dimensions.?.width);
}

test "zeg server session SessionState rename" {
    var state = SessionState.init(std.testing.allocator, 1);
    defer state.deinit();

    try std.testing.expectEqualStrings("", state.name);

    state.rename("my-session");
    try std.testing.expectEqualStrings("my-session", state.name);

    state.rename("renamed");
    try std.testing.expectEqualStrings("renamed", state.name);
}
