/// Active panes — tracks which pane is active for each client.
///
/// Manages the mapping from client IDs to their currently focused pane,
/// handling focus/unfocus events when panes are switched.

const std = @import("std");
const PaneId = @import("mod.zig").PaneId;

/// Opaque handle to the OS API for writing focus/unfocus events.
pub const ServerOsApi = struct {
    write_to_tty_stdin: *const fn (fd: i32, data: []const u8) anyerror!void,
};

/// Tracks which pane is currently focused for each client.
pub const ActivePanes = struct {
    active_panes: std.AutoHashMap(u32, PaneId), // client_id -> pane_id
    os_api: ServerOsApi,

    pub fn init(os_api: ServerOsApi) ActivePanes {
        return .{
            .active_panes = std.AutoHashMap(u32, PaneId).init(std.testing.allocator),
            .os_api = os_api,
        };
    }

    pub fn deinit(self: *ActivePanes) void {
        self.active_panes.deinit();
    }

    /// Get the active pane for a client.
    pub fn get(self: *const ActivePanes, client_id: u32) ?PaneId {
        return self.active_panes.get(client_id);
    }

    /// Insert a new active pane for a client, unfocusing the previous one.
    pub fn insert(self: *ActivePanes, client_id: u32, pane_id: PaneId) void {
        self.unfocusPaneForClient(client_id);
        self.active_panes.put(client_id, pane_id) catch {};
    }

    /// Clear all active panes.
    pub fn clear(self: *ActivePanes) void {
        var it = self.active_panes.valueIterator();
        while (it.next()) |pane_id| {
            self.unfocusPane(pane_id.*);
        }
        self.active_panes.clearAndFree();
    }

    /// Check if there are any active panes.
    pub fn isEmpty(self: *const ActivePanes) bool {
        return self.active_panes.count() == 0;
    }

    /// Iterate over all client->pane mappings.
    pub fn iter(self: *const ActivePanes) std.AutoHashMap(u32, PaneId).Iterator {
        return self.active_panes.iterator();
    }

    /// Iterate over all pane IDs.
    pub fn values(self: *const ActivePanes) std.AutoHashMap(u32, PaneId).ValueIterator {
        return self.active_panes.valueIterator();
    }

    /// Remove a client's active pane, returning the removed pane ID.
    pub fn remove(self: *ActivePanes, client_id: u32) ?PaneId {
        if (self.active_panes.fetchRemove(client_id)) |entry| {
            self.unfocusPane(entry.value);
            return entry.value;
        }
        return null;
    }

    /// Unfocus all active panes.
    pub fn unfocusAllPanes(self: *const ActivePanes) void {
        var it = self.active_panes.valueIterator();
        while (it.next()) |pane_id| {
            self.unfocusPane(pane_id.*);
        }
    }

    /// Focus all active panes (no-op in this simplified version).
    pub fn focusAllPanes(self: *const ActivePanes) void {
        // In the full implementation, this would send focus events.
        _ = self;
    }

    /// Clone the active panes map.
    pub fn cloneActivePanes(self: *const ActivePanes) std.AutoHashMap(u32, PaneId) {
        var clone = std.AutoHashMap(u32, PaneId).init(std.testing.allocator);
        var it = self.active_panes.iterator();
        while (it.next()) |entry| {
            clone.put(entry.key.*, entry.value) catch {};
        }
        return clone;
    }

    /// Check if a client has an active pane.
    pub fn containsKey(self: *const ActivePanes, client_id: u32) bool {
        return self.active_panes.contains(client_id);
    }

    fn unfocusPaneForClient(self: *ActivePanes, client_id: u32) void {
        if (self.active_panes.get(client_id)) |pane_id| {
            self.unfocusPane(pane_id);
        }
    }

    fn unfocusPane(self: *ActivePanes, pane_id: PaneId) void {
        // In the full implementation, this would send unfocus events to the pane.
        _ = self;
        _ = pane_id;
    }

    fn focusPane(self: *ActivePanes, pane_id: PaneId) void {
        // In the full implementation, this would send focus events to the pane.
        _ = self;
        _ = pane_id;
    }
};

// ===========================================================================
// Tests
// ===========================================================================

test "zeg server panes active_panes insert and get" {
    const os_api = ServerOsApi{ .write_to_tty_stdin = undefined };

    var ap = ActivePanes.init(os_api);
    defer ap.deinit();

    try std.testing.expect(ap.isEmpty());

    const pid1: PaneId = .{ .terminal = 1 };
    ap.insert(1, pid1);
    try std.testing.expectEqual(pid1, ap.get(1).?);
    try std.testing.expect(!ap.isEmpty());
}

test "zeg server panes active_panes remove" {
    const os_api = ServerOsApi{ .write_to_tty_stdin = undefined };

    var ap = ActivePanes.init(os_api);
    defer ap.deinit();

    const pid1: PaneId = .{ .terminal = 1 };
    ap.insert(1, pid1);

    const removed = ap.remove(1) orelse unreachable;
    try std.testing.expectEqual(pid1, removed);
    try std.testing.expect(ap.isEmpty());
}

test "zeg server panes active_panes clear" {
    const os_api = ServerOsApi{ .write_to_tty_stdin = undefined };

    var ap = ActivePanes.init(os_api);
    defer ap.deinit();

    const pid1: PaneId = .{ .terminal = 1 };
    const pid2: PaneId = .{ .terminal = 2 };
    ap.insert(1, pid1);
    ap.insert(2, pid2);

    try std.testing.expectEqual(@as(u32, 2), ap.active_panes.count());
    ap.clear();
    try std.testing.expect(ap.isEmpty());
}
