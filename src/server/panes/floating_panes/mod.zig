/// Floating panes — overlapping panes that float above the tiled grid.

const std = @import("std");
const utils = @import("utils");
const TerminalPane = @import("../terminal_pane.zig").TerminalPane;

/// Maximum floating panes per tab. Matches the fixed-size arrays used when
/// restoring a session, so every floating pane can be fully restored with a
/// PTY (see `screen.zig` resurrection).
pub const MAX_FLOATING_PANES_PER_TAB: usize = 4;
/// Internal capacity: four normal floating panes plus one transient Help
/// pane. The Help pane does not count against `MAX_FLOATING_PANES_PER_TAB`.
pub const MAX_FLOATING_PANES_TOTAL: usize = MAX_FLOATING_PANES_PER_TAB + 1;

/// A floating pane with position, visibility, and pin state.
///
/// Pin state: pinned panes remain visible even when losing focus;
/// unpinned panes are hidden when focus moves away.
pub const FloatingPane = struct {
    pane: TerminalPane,
    x: usize,
    y: usize,
    cols: usize,
    rows: usize,
    visible: bool = true,
    pinned: bool = false,
    /// Transient Help overlay. It does not count toward the normal floating
    /// pane limit and is excluded from Alt+A arrange and session save.
    is_help: bool = false,
    /// True while this floating pane occupies the whole content area.
    fullscreen: bool = false,
    /// Geometry saved when entering floating fullscreen.
    fs_saved_x: usize = 0,
    fs_saved_y: usize = 0,
    fs_saved_cols: usize = 0,
    fs_saved_rows: usize = 0,
    /// Geometry/visibility saved while Alt+A has this pane tiled.
    /// `saved_cols == 0` means no saved state (not tiled).
    saved_x: usize = 0,
    saved_y: usize = 0,
    saved_cols: usize = 0,
    saved_rows: usize = 0,
    saved_visible: bool = false,
};

/// Floating pane grid — manages overlapping panes.
pub const FloatingPaneGrid = struct {
    allocator: std.mem.Allocator,
    panes: std.ArrayList(FloatingPane),
    focused_index: ?usize,
    /// Next number used for the default "Floating #n" title. Monotonic per
    /// tab so closing a pane does not make a later pane reuse its number.
    next_title_number: usize,

    pub fn init(allocator: std.mem.Allocator) FloatingPaneGrid {
        return .{
            .allocator = allocator,
            .panes = .empty,
            .focused_index = null,
            .next_title_number = 1,
        };
    }

    pub fn deinit(self: *FloatingPaneGrid) void {
        for (self.panes.items) |*fp| {
            fp.pane.deinit();
        }
        self.panes.deinit(self.allocator);
    }

    /// Create a new floating pane at the given position.
    /// If `id` is provided, uses it as the pane_id; otherwise auto-generates one.
    pub fn newFloatingPane(self: *FloatingPaneGrid, cols: usize, rows: usize, x: usize, y: usize, id: ?u32) !void {
        if (self.panes.items.len >= MAX_FLOATING_PANES_TOTAL) return error.FloatingPaneLimitReached;
        const pane_id = id orelse self.nextPaneId();
        // Grid and PTY use the content area size (cols-2, rows-2).
        // The frame is rendered around the grid, adding 1 on each side.
        const grid_cols = if (cols > 2) cols - 2 else cols;
        const grid_rows = if (rows > 2) rows - 2 else rows;
        const pane = try TerminalPane.init(self.allocator, pane_id, grid_cols, grid_rows);
        try self.panes.append(self.allocator, .{
            .pane = pane,
            .x = x,
            .y = y,
            .cols = cols,
            .rows = rows,
        });
        self.focused_index = self.panes.items.len - 1;

        // Default title: "Floating #n" (mirrors tiled panes' "Pane #n").
        const title_num = self.next_title_number;
        self.next_title_number += 1;
        const fp = &self.panes.items[self.panes.items.len - 1];
        if (std.fmt.allocPrint(self.allocator, "Floating #{d}", .{title_num})) |title| {
            defer self.allocator.free(title);
            fp.pane.setTitle(title);
        } else |_| {}
    }

    /// Close and remove a floating pane.
    pub fn closePane(self: *FloatingPaneGrid, index: usize) void {
        if (index >= self.panes.items.len) return;
        self.panes.items[index].pane.deinit();
        _ = self.panes.swapRemove(index);
        if (self.panes.items.len == 0) {
            self.focused_index = null;
        } else if (self.focused_index) |fi| {
            if (fi >= self.panes.items.len) {
                self.focused_index = self.panes.items.len - 1;
            }
        }
    }

    /// Move a floating pane to an absolute position.
    pub fn movePaneTo(self: *FloatingPaneGrid, index: usize, x: usize, y: usize) void {
        if (index >= self.panes.items.len) return;
        self.panes.items[index].x = x;
        self.panes.items[index].y = y;
    }

    /// Resize a floating pane and its terminal grid.
    pub fn resizePane(self: *FloatingPaneGrid, index: usize, cols: usize, rows: usize) void {
        if (index >= self.panes.items.len) return;
        const fp = &self.panes.items[index];
        fp.cols = cols;
        fp.rows = rows;
        // Grid uses content area size; frame adds 1 on each side.
        const grid_cols = if (cols > 2) cols - 2 else cols;
        const grid_rows = if (rows > 2) rows - 2 else rows;
        fp.pane.resize(grid_cols, grid_rows);
    }

    /// Toggle visibility of a floating pane.
    pub fn toggleVisibility(self: *FloatingPaneGrid, index: usize) void {
        if (index >= self.panes.items.len) return;
        self.panes.items[index].visible = !self.panes.items[index].visible;
    }

    /// Focus the next floating pane.
    pub fn focusNext(self: *FloatingPaneGrid) void {
        if (self.panes.items.len == 0) return;
        if (self.focused_index) |idx| {
            self.focused_index = (idx + 1) % self.panes.items.len;
        } else {
            self.focused_index = 0;
        }
    }

    /// Focus the previous floating pane.
    pub fn focusPrevious(self: *FloatingPaneGrid) void {
        if (self.panes.items.len == 0) return;
        if (self.focused_index) |idx| {
            self.focused_index = if (idx == 0) self.panes.items.len - 1 else idx - 1;
        } else {
            self.focused_index = 0;
        }
    }

    /// Get the currently focused floating pane.
    pub fn getFocusedPane(self: *FloatingPaneGrid) ?*FloatingPane {
        const idx = self.focused_index orelse return null;
        if (idx >= self.panes.items.len) return null;
        return &self.panes.items[idx];
    }

    /// Set all floating panes visible.
    pub fn showAll(self: *FloatingPaneGrid) void {
        for (self.panes.items) |*fp| {
            fp.visible = true;
        }
    }

    /// Set all floating panes invisible.
    pub fn hideAll(self: *FloatingPaneGrid) void {
        for (self.panes.items) |*fp| {
            fp.visible = false;
        }
    }

    /// Toggle visibility of all floating panes.
    pub fn toggleAllVisibility(self: *FloatingPaneGrid) void {
        if (self.isAnyVisible()) {
            self.hideAll();
        } else {
            self.showAll();
        }
    }

    /// Toggle fullscreen for the floating pane at `index`.
    ///
    /// `term_cols`/`content_rows` describe the available pane area (the
    /// terminal minus the tab and status bars). The previous floating
    /// geometry is restored on the next toggle. Returns true when the pane
    /// exists and the state changed.
    pub fn toggleFullscreen(
        self: *FloatingPaneGrid,
        index: usize,
        term_cols: usize,
        content_rows: usize,
    ) bool {
        if (index >= self.panes.items.len) return false;
        const fp = &self.panes.items[index];
        if (fp.fullscreen) return self.exitFullscreen(index, term_cols, content_rows);
        fp.fs_saved_x = fp.x;
        fp.fs_saved_y = fp.y;
        fp.fs_saved_cols = fp.cols;
        fp.fs_saved_rows = fp.rows;
        fp.fullscreen = true;
        self.resizePane(index, term_cols, content_rows);
        self.movePaneTo(index, 0, 0);
        return true;
    }

    /// Leave fullscreen and restore/clamp the saved floating geometry.
    pub fn exitFullscreen(
        self: *FloatingPaneGrid,
        index: usize,
        term_cols: usize,
        content_rows: usize,
    ) bool {
        if (index >= self.panes.items.len) return false;
        const fp = &self.panes.items[index];
        if (!fp.fullscreen) return false;
        const w = @max(@min(fp.fs_saved_cols, term_cols), 3);
        const h = @max(@min(fp.fs_saved_rows, content_rows), 3);
        const x = @min(fp.fs_saved_x, term_cols -| w);
        const y = @min(fp.fs_saved_y, content_rows -| h);
        fp.fullscreen = false;
        self.resizePane(index, w, h);
        self.movePaneTo(index, x, y);
        return true;
    }

    /// Restore every fullscreen floating pane except `active_id` (used when
    /// focus moves to another pane so a pinned fullscreen pane cannot cover
    /// the screen indefinitely). Returns true when any geometry changed.
    pub fn restoreInactiveFullscreen(
        self: *FloatingPaneGrid,
        active_id: ?u32,
        term_cols: usize,
        content_rows: usize,
    ) bool {
        var changed = false;
        for (self.panes.items, 0..) |fp, i| {
            if (!fp.fullscreen) continue;
            if (active_id != null and fp.pane.id == active_id.?) continue;
            if (self.exitFullscreen(i, term_cols, content_rows)) changed = true;
        }
        return changed;
    }

    /// Index of the visible fullscreen floating pane, if any.
    pub fn visibleFullscreenIndex(self: *const FloatingPaneGrid) ?usize {
        for (self.panes.items, 0..) |fp, i| {
            if (fp.visible and fp.fullscreen) return i;
        }
        return null;
    }

    /// Whether any floating pane is currently fullscreen.
    pub fn isAnyFullscreen(self: *const FloatingPaneGrid) bool {
        for (self.panes.items) |fp| {
            if (fp.fullscreen) return true;
        }
        return false;
    }

    /// Set the pinned state of a floating pane at index.
    pub fn setPinned(self: *FloatingPaneGrid, index: usize, pinned: bool) void {
        if (index >= self.panes.items.len) return;
        self.panes.items[index].pinned = pinned;
    }

    /// Toggle the pinned state of a floating pane at index.
    pub fn togglePin(self: *FloatingPaneGrid, index: usize) void {
        if (index >= self.panes.items.len) return;
        self.panes.items[index].pinned = !self.panes.items[index].pinned;
    }

    /// Check if a floating pane at index is pinned.
    pub fn isPinned(self: *FloatingPaneGrid, index: usize) bool {
        if (index >= self.panes.items.len) return false;
        return self.panes.items[index].pinned;
    }

    /// Hide all unpinned floating panes.
    /// Pinned panes remain visible regardless of focus state.
    pub fn hideUnpinned(self: *FloatingPaneGrid) void {
        for (self.panes.items) |*fp| {
            if (!fp.pinned) fp.visible = false;
        }
    }

    /// Check if any floating pane is visible.
    pub fn isAnyVisible(self: *FloatingPaneGrid) bool {
        for (self.panes.items) |fp| {
            if (fp.visible) return true;
        }
        return false;
    }

    /// Find a floating pane by pane ID, returning its index.
    pub fn getIndexByPaneId(self: *FloatingPaneGrid, pane_id: u32) ?usize {
        for (self.panes.items, 0..) |fp, i| {
            if (fp.pane.id == pane_id) return i;
        }
        return null;
    }

    /// Number of regular floating panes (the Help overlay is excluded from
    /// the user-visible four-pane limit).
    pub fn normalPaneCount(self: *const FloatingPaneGrid) usize {
        var count: usize = 0;
        for (self.panes.items) |fp| {
            if (!fp.is_help) count += 1;
        }
        return count;
    }

    pub fn findHelpIndex(self: *const FloatingPaneGrid) ?usize {
        for (self.panes.items, 0..) |fp, i| {
            if (fp.is_help) return i;
        }
        return null;
    }

    /// Raise a floating pane to the top of the z-order (last in the draw list,
    /// so it is drawn on top and hit-tested first) and mark it focused.
    /// Called whenever a floating pane gains focus so it is fully visible
    /// instead of being covered by newer panes.
    pub fn raise(self: *FloatingPaneGrid, index: usize) void {
        const n = self.panes.items.len;
        if (index >= n) return;
        if (index != n - 1) {
            // `orderedRemove` does not shrink capacity, so the append below
            // always has room and cannot fail (no OOM path to handle).
            const fp = self.panes.orderedRemove(index);
            self.panes.appendAssumeCapacity(fp);
        }
        self.focused_index = self.panes.items.len - 1;
    }

    /// Embed a floating pane at index back into the tiled grid.
    /// Transfers ownership of the TerminalPane out of the floating grid.
    /// Returns the TerminalPane, which the caller must insert into the tiled grid.
    pub fn embedPane(self: *FloatingPaneGrid, index: usize) ?TerminalPane {
        if (index >= self.panes.items.len) return null;
        const fp = self.panes.swapRemove(index);
        // Fix focused_index after removal
        if (self.panes.items.len == 0) {
            self.focused_index = null;
        } else if (self.focused_index) |fi| {
            if (fi >= self.panes.items.len) {
                self.focused_index = self.panes.items.len - 1;
            }
        }
        return fp.pane;
    }

    /// Collect serialized floating pane data for session save.
    pub fn collectSessionPanes(
        self: *FloatingPaneGrid,
        allocator: std.mem.Allocator,
        panes: *std.ArrayList(utils.session_serialization.SerializedPane),
    ) !void {
        for (self.panes.items) |*fp| {
            // The Help overlay is transient; never resurrect it as a shell.
            if (fp.is_help) continue;
            try panes.append(allocator, .{
                .id = .{ .terminal = fp.pane.id },
                .x = fp.x,
                .y = fp.y,
                .rows = fp.rows,
                .cols = fp.cols,
                .pid = if (fp.pane.pid > 0) fp.pane.pid else null,
                .title = if (fp.pane.title.len > 0) try allocator.dupe(u8, fp.pane.title) else "",
                .is_floating = true,
                .scrollback = fp.pane.grid.getResurrectText(allocator, utils.session_serialization.MAX_SCROLLBACK_LINES) catch null,
            });
        }
    }

    /// Get the next unique pane ID.
    fn nextPaneId(self: *FloatingPaneGrid) u32 {
        var max_id: u32 = 0;
        for (self.panes.items) |fp| {
            if (fp.pane.id > max_id) max_id = fp.pane.id;
        }
        return max_id + 1;
    }
};

// ===========================================================================
// Tests
// ===========================================================================

test "zeg server panes floating_panes FloatingPaneGrid 创建浮窗" {
    var grid = FloatingPaneGrid.init(std.testing.allocator);
    defer grid.deinit();

    try grid.newFloatingPane(80, 24, 0, 0, null);
    try std.testing.expectEqual(@as(usize, 1), grid.panes.items.len);
    try std.testing.expect(grid.focused_index == 0);

    try grid.newFloatingPane(40, 12, 5, 5, null);
    try std.testing.expectEqual(@as(usize, 2), grid.panes.items.len);

    grid.movePaneTo(1, 10, 10);
    try std.testing.expectEqual(@as(usize, 10), grid.panes.items[1].x);
    try std.testing.expectEqual(@as(usize, 10), grid.panes.items[1].y);

    grid.toggleVisibility(0);
    try std.testing.expect(!grid.panes.items[0].visible);

    grid.focusNext();
    grid.focusPrevious();
}

test "zeg server panes floating_panes FloatingPaneGrid 关闭" {
    var grid = FloatingPaneGrid.init(std.testing.allocator);
    defer grid.deinit();

    try grid.newFloatingPane(80, 24, 0, 0, null);
    try grid.newFloatingPane(40, 12, 5, 5, null);
    grid.closePane(0);
    try std.testing.expectEqual(@as(usize, 1), grid.panes.items.len);
}

test "zeg server panes floating_panes FloatingPaneGrid 可见性批量操作" {
    var grid = FloatingPaneGrid.init(std.testing.allocator);
    defer grid.deinit();

    try grid.newFloatingPane(80, 24, 0, 0, null);
    try grid.newFloatingPane(40, 12, 5, 5, null);
    try grid.newFloatingPane(20, 10, 10, 10, null);

    try std.testing.expect(grid.isAnyVisible());

    grid.hideAll();
    try std.testing.expect(!grid.isAnyVisible());
    try std.testing.expect(!grid.panes.items[0].visible);
    try std.testing.expect(!grid.panes.items[1].visible);
    try std.testing.expect(!grid.panes.items[2].visible);

    grid.showAll();
    try std.testing.expect(grid.isAnyVisible());
    try std.testing.expect(grid.panes.items[0].visible);
    try std.testing.expect(grid.panes.items[1].visible);
    try std.testing.expect(grid.panes.items[2].visible);

    grid.hideAll();
    grid.toggleAllVisibility();
    try std.testing.expect(grid.isAnyVisible());
}

test "zeg server panes floating_panes FloatingPaneGrid getIndexByPaneId" {
    var grid = FloatingPaneGrid.init(std.testing.allocator);
    defer grid.deinit();

    try grid.newFloatingPane(80, 24, 0, 0, null); // id=1
    try grid.newFloatingPane(40, 12, 5, 5, null); // id=2

    try std.testing.expectEqual(@as(usize, 1), grid.getIndexByPaneId(2).?);
    try std.testing.expect(grid.getIndexByPaneId(999) == null);
}

test "zeg server panes floating_panes FloatingPaneGrid embedPane" {
    var grid = FloatingPaneGrid.init(std.testing.allocator);
    defer grid.deinit();

    try grid.newFloatingPane(80, 24, 0, 0, null);
    try grid.newFloatingPane(40, 12, 5, 5, null);

    var pane = grid.embedPane(0) orelse return error.TestFailed;
    // Embedded pane should have the same ID
    try std.testing.expect(pane.id > 0);
    // Grid should have one fewer pane
    try std.testing.expectEqual(@as(usize, 1), grid.panes.items.len);
    // Pane is now owned by the caller, must be deinitialized
    pane.deinit();
}

test "zeg server panes floating_panes raise 置顶" {
    var grid = FloatingPaneGrid.init(std.testing.allocator);
    defer grid.deinit();
    try grid.newFloatingPane(40, 10, 5, 5, 1);
    try grid.newFloatingPane(40, 10, 6, 6, 2);
    try grid.newFloatingPane(40, 10, 7, 7, 3);

    // Raise the bottom pane to the top (last position) and focus it.
    grid.raise(0);
    try std.testing.expectEqual(@as(u32, 2), grid.panes.items[0].pane.id);
    try std.testing.expectEqual(@as(u32, 3), grid.panes.items[1].pane.id);
    try std.testing.expectEqual(@as(u32, 1), grid.panes.items[2].pane.id);
    try std.testing.expectEqual(@as(?usize, 2), grid.focused_index);

    // Raising the already-top pane is a no-op.
    grid.raise(2);
    try std.testing.expectEqual(@as(u32, 1), grid.panes.items[2].pane.id);
    try std.testing.expectEqual(@as(?usize, 2), grid.focused_index);

    // Raise a middle pane: [2, 3, 1] -> raise index 1 (pane 3) -> [2, 1, 3].
    grid.raise(1);
    try std.testing.expectEqual(@as(u32, 2), grid.panes.items[0].pane.id);
    try std.testing.expectEqual(@as(u32, 1), grid.panes.items[1].pane.id);
    try std.testing.expectEqual(@as(u32, 3), grid.panes.items[2].pane.id);
    try std.testing.expectEqual(@as(?usize, 2), grid.focused_index);
}

test "zeg server panes floating_panes 默认标题 Floating #n" {
    var grid = FloatingPaneGrid.init(std.testing.allocator);
    defer grid.deinit();

    try grid.newFloatingPane(40, 10, 0, 0, 1);
    try grid.newFloatingPane(40, 10, 1, 1, 2);
    try std.testing.expectEqualStrings("Floating #1", grid.panes.items[0].pane.title);
    try std.testing.expectEqualStrings("Floating #2", grid.panes.items[1].pane.title);

    // Closing a pane does not make the next one reuse its number.
    grid.closePane(0);
    try grid.newFloatingPane(40, 10, 2, 2, 3);
    try std.testing.expectEqualStrings("Floating #3", grid.panes.items[1].pane.title);
}
