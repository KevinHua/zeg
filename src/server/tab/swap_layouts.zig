const std = @import("std");

/// Layout swap direction.
pub const SwapDirection = enum { horizontal, vertical };

/// Swap layout state for a tab.
pub const SwapLayouts = struct {
    tab_states: std.AutoHashMap(usize, SwapDirection),

    pub fn init(allocator: std.mem.Allocator) SwapLayouts {
        return .{ .tab_states = std.AutoHashMap(usize, SwapDirection).init(allocator) };
    }

    pub fn deinit(self: *SwapLayouts) void {
        self.tab_states.deinit();
    }

    pub fn setSwap(self: *SwapLayouts, tab_id: usize, dir: SwapDirection) void {
        self.tab_states.put(tab_id, dir) catch {};
    }

    pub fn getSwap(self: *SwapLayouts, tab_id: usize) ?SwapDirection {
        return self.tab_states.get(tab_id);
    }

    pub fn clearSwap(self: *SwapLayouts, tab_id: usize) void {
        _ = self.tab_states.remove(tab_id);
    }
};

test "zeg server tab swap_layouts SwapLayouts 操作" {
    var sl = SwapLayouts.init(std.testing.allocator);
    defer sl.deinit();
    try std.testing.expect(sl.getSwap(1) == null);
    sl.setSwap(1, .horizontal);
    try std.testing.expect(sl.getSwap(1) == .horizontal);
    sl.clearSwap(1);
    try std.testing.expect(sl.getSwap(1) == null);
}
