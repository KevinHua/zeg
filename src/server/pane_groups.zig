/// Pane groups — group panes for synchronized operations.

const std = @import("std");
const PaneId = @import("panes/mod.zig").PaneId;

/// Represents a group of panes that can be operated on together.
pub const PaneGroups = struct {
    panes_in_group: std.AutoHashMap(u16, std.ArrayList(PaneId)),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) PaneGroups {
        return .{
            .panes_in_group = std.AutoHashMap(u16, std.ArrayList(PaneId)).init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *PaneGroups) void {
        var iter = self.panes_in_group.valueIterator();
        while (iter.next()) |list| list.deinit(self.allocator);
        self.panes_in_group.deinit();
    }

    pub fn getClientPaneGroup(self: *PaneGroups, client_id: u16) []const PaneId {
        if (self.panes_in_group.getPtr(client_id)) |list| {
            return list.items;
        }
        return &.{};
    }

    pub fn clearPaneGroup(self: *PaneGroups, client_id: u16) void {
        if (self.panes_in_group.getPtr(client_id)) |list| list.clearRetainingCapacity();
    }

    pub fn togglePaneIdInGroup(self: *PaneGroups, pane_id: PaneId, client_id: u16) void {
        const entry = self.panes_in_group.getPtr(client_id) orelse {
            var list = std.ArrayList(PaneId).empty;
            list.append(self.allocator, pane_id) catch return;
            self.panes_in_group.put(client_id, list) catch return;
            return;
        };
        const idx = indexOfPaneId(entry.items, pane_id);
        if (idx) |i| _ = entry.swapRemove(i) else entry.append(self.allocator, pane_id) catch {};
    }

    pub fn addPaneIdToGroup(self: *PaneGroups, pane_id: PaneId, client_id: u16) void {
        const entry = self.panes_in_group.getPtr(client_id) orelse {
            var list = std.ArrayList(PaneId).empty;
            list.append(self.allocator, pane_id) catch return;
            self.panes_in_group.put(client_id, list) catch return;
            return;
        };
        if (indexOfPaneId(entry.items, pane_id) == null) {
            entry.append(self.allocator, pane_id) catch {};
        }
    }

    pub fn groupAndUngroupPanes(
        self: *PaneGroups,
        pane_ids_to_group: []const PaneId,
        pane_ids_to_ungroup: []const PaneId,
        client_id: u16,
    ) void {
        const entry = self.panes_in_group.getPtr(client_id) orelse {
            var list = std.ArrayList(PaneId).empty;
            for (pane_ids_to_group) |pid| list.append(self.allocator, pid) catch {};
            self.panes_in_group.put(client_id, list) catch return;
            return;
        };
        for (pane_ids_to_group) |pid| {
            if (indexOfPaneId(entry.items, pid) == null) entry.append(self.allocator, pid) catch {};
        }
        // Remove panes that should be ungrouped
        var i: usize = 0;
        while (i < entry.items.len) {
            var found = false;
            for (pane_ids_to_ungroup) |e| {
                if (std.meta.eql(entry.items[i], e)) {
                    found = true;
                    break;
                }
            }
            if (found) _ = entry.swapRemove(i) else i += 1;
        }
    }

    pub fn overrideGroupsWith(self: *PaneGroups, new_groups: std.AutoHashMap(u16, std.ArrayList(PaneId))) void {
        var iter = self.panes_in_group.valueIterator();
        while (iter.next()) |list| list.deinit(self.allocator);
        self.panes_in_group.deinit();
        self.panes_in_group = new_groups;
    }
};

fn indexOfPaneId(items: []const PaneId, target: PaneId) ?usize {
    for (items, 0..) |item, i| {
        if (std.meta.eql(item, target)) return i;
    }
    return null;
}

test "zeg server pane_groups PaneGroups 分组操作" {
    var pg = PaneGroups.init(std.testing.allocator);
    defer pg.deinit();

    try std.testing.expect(pg.getClientPaneGroup(1).len == 0);

    pg.addPaneIdToGroup(.{ .terminal = 10 }, 1);
    try std.testing.expect(pg.getClientPaneGroup(1).len == 1);

    pg.togglePaneIdInGroup(.{ .terminal = 10 }, 1);
    try std.testing.expect(pg.getClientPaneGroup(1).len == 0);
}

test "zeg server pane_groups PaneGroups 多客户端" {
    var pg = PaneGroups.init(std.testing.allocator);
    defer pg.deinit();

    pg.addPaneIdToGroup(.{ .terminal = 10 }, 1);
    pg.addPaneIdToGroup(.{ .plugin = 20 }, 2);

    try std.testing.expect(pg.getClientPaneGroup(1).len == 1);
    try std.testing.expect(pg.getClientPaneGroup(2).len == 1);
    try std.testing.expect(pg.getClientPaneGroup(3).len == 0);

    pg.clearPaneGroup(1);
    try std.testing.expect(pg.getClientPaneGroup(1).len == 0);
}
