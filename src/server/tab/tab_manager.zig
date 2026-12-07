/// Tab manager — manages tabs, each with a tiled and floating pane grid.
const std = @import("std");
const tiled_panes_mod = @import("../panes/tiled_panes/mod.zig");
const TiledPaneGrid = tiled_panes_mod.TiledPaneGrid;
const SplitDirection = tiled_panes_mod.SplitDirection;
const floating_panes_mod = @import("../panes/floating_panes/mod.zig");
const FloatingPaneGrid = floating_panes_mod.FloatingPaneGrid;
const TerminalPane = @import("../panes/terminal_pane.zig").TerminalPane;
const Pane = @import("../panes/pane.zig").Pane;
const Direction = @import("../thread_bus.zig").Direction;
const utils = @import("utils");

/// Maximum panes per tab (also the size of the tab-close pane-id buffer).
pub const MAX_PANES_PER_TAB = tiled_panes_mod.MAX_PANES_PER_TAB;

/// Maximum number of tabs in one session.
pub const MAX_TABS = utils.consts.MAX_TABS;

/// Maximum floating panes per tab (matches the session-restore arrays).
pub const MAX_FLOATING_PANES_PER_TAB = floating_panes_mod.MAX_FLOATING_PANES_PER_TAB;

pub const TabInfo = struct {
    id: usize,
    position: usize,
    name: []const u8,
};

/// A single tab with its pane layouts.
pub const Tab = struct {
    allocator: std.mem.Allocator,
    id: usize,
    position: usize,
    name: []const u8,
    prev_name: []const u8, // for undo_rename
    tiled_grid: TiledPaneGrid,
    floating_grid: FloatingPaneGrid,
    active_pane_id: ?u32,
    /// Stable layout roles (`role="editor"`) → pane id. Used by file-open
    /// requests so layouts do not depend on unstable pane ids. Keys are owned
    /// by this map and freed in `clearRoles`.
    roles: std.StringHashMapUnmanaged(u32) = .empty,
    /// Pane ID to restore focus to when hiding floating panes.
    previous_active_pane_id: ?u32 = null,
    synced: bool = false,
    /// True while Alt+A has the visible floating panes tiled in a 2x2 grid.
    floating_tiled: bool = false,
    /// True while that arrangement is backed by floating-pane focus. Focusing a
    /// normal (tiled) pane then ends the arrangement and hides the floats again
    /// (see `endFloatingTile`). An arrangement started while a tiled pane had
    /// focus (e.g. only pinned floats are visible) is left alone and only ends
    /// with another Alt+A.
    floating_tile_armed: bool = false,

    pub fn init(allocator: std.mem.Allocator, id: usize, position: usize, name: []const u8) !Tab {
        return Tab{
            .allocator = allocator,
            .id = id,
            .position = position,
            .name = try allocator.dupe(u8, name),
            .prev_name = try allocator.dupe(u8, name),
            .tiled_grid = TiledPaneGrid.init(allocator),
            .floating_grid = FloatingPaneGrid.init(allocator),
            .active_pane_id = null,
        };
    }

    /// Total panes in this tab: tiled (including hidden stacked panes) plus
    /// floating panes. Used to enforce `MAX_PANES_PER_TAB` at creation time.
    pub fn totalPaneCount(self: *Tab) usize {
        return self.tiled_grid.pane_count + self.floating_grid.panes.items.len;
    }

    /// Collect every pane ID owned by this tab (tiled incl. hidden stacked
    /// panes, plus floating panes). Used to stop their PTY processes when the
    /// tab is closed.
    pub fn collectPaneIds(self: *Tab, buf: *[MAX_PANES_PER_TAB]u32) usize {
        var n = self.tiled_grid.collectPaneIds(buf);
        for (self.floating_grid.panes.items) |*fp| {
            if (n < buf.len) {
                buf[n] = fp.pane.id;
                n += 1;
            }
        }
        return n;
    }

    pub fn deinit(self: *Tab) void {
        self.tiled_grid.deinit();
        self.floating_grid.deinit();
        self.clearRoles();
        self.allocator.free(self.name);
        self.allocator.free(self.prev_name);
    }

    /// Drop every role mapping (used when a layout replaces the tab's panes).
    pub fn clearRoles(self: *Tab) void {
        var it = self.roles.keyIterator();
        while (it.next()) |key| self.allocator.free(key.*);
        self.roles.deinit(self.allocator);
        self.roles = .empty;
    }

    /// Register a stable role for a pane. Re-registering the same role replaces
    /// the pane id without allocating a second key.
    pub fn setRole(self: *Tab, role: []const u8, pane_id: u32) void {
        if (role.len == 0) return;
        if (self.roles.getPtr(role)) |value| {
            value.* = pane_id;
            return;
        }
        const key = self.allocator.dupe(u8, role) catch return;
        self.roles.put(self.allocator, key, pane_id) catch self.allocator.free(key);
    }

    /// Resolve a role in this tab. Stale mappings (pane already closed) are
    /// removed lazily.
    pub fn paneIdForRole(self: *Tab, role: []const u8) ?u32 {
        const pane_id = self.roles.get(role) orelse return null;
        if (self.getPaneAny(pane_id) == null) {
            if (self.roles.fetchRemove(role)) |entry| self.allocator.free(entry.key);
            return null;
        }
        return pane_id;
    }

    /// Reverse lookup used when serializing a session. Returns a borrowed key.
    pub fn roleForPane(self: *Tab, pane_id: u32) ?[]const u8 {
        var it = self.roles.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* == pane_id) return entry.key_ptr.*;
        }
        return null;
    }

    /// Set the active (focused) pane.
    ///
    /// Floating panes are tracked by the floating grid's `focused_index`; the
    /// tiled grid's focus is left untouched so returning to the tiled area
    /// resumes at the last tiled pane. Writing a floating pane id into
    /// `tiled_grid.focused_pane_id` would corrupt tiled focus movement.
    pub fn setActivePane(self: *Tab, pane_id: u32) void {
        self.active_pane_id = pane_id;
        if (self.floating_grid.getIndexByPaneId(pane_id)) |fi| {
            // Bring the focused floating pane to the top so it is fully
            // visible instead of staying behind newer floating panes.
            self.floating_grid.raise(fi);
            self.noteFloatingFocus();
            return;
        }
        self.tiled_grid.focused_pane_id = pane_id;
    }

    /// Repair `active_pane_id` when it no longer matches the pane that is
    /// actually visible/focused. This can happen when a focus path only
    /// updated `tiled_grid.focused_pane_id` (e.g. clicking a stacked pane's
    /// title tab) or when a tab was left focused on a pane that later became
    /// a hidden stacked sibling. Rendering uses `active_pane_id` for the
    /// cursor and frame highlight, so leaving it stale parks the host cursor
    /// on the previously visible pane until the user clicks a pane.
    ///
    /// The floating grid keeps its own focus; a visible floating pane is left
    /// alone. Otherwise the tiled grid's focused pane wins, with the visible
    /// floating focus as a fallback.
    pub fn syncActivePane(self: *Tab) void {
        // A visible floating pane owns focus; the tiled grid may still hold a
        // stale hidden stacked focus behind it.
        if (self.active_pane_id) |id| {
            if (self.floating_grid.getIndexByPaneId(id)) |fi| {
                if (self.floating_grid.panes.items[fi].visible) return;
            }
        }

        const active_visible_tiled = if (self.active_pane_id) |id|
            self.tiled_grid.containsPane(id) and self.tiled_grid.isVisiblePane(id)
        else
            false;

        // With no visible tiled active pane, a hidden `focused_pane_id` is all
        // we have to go on: promote it first. Otherwise active and focused can
        // both point at the same hidden sibling and the fallback below finds
        // no visible target, leaving the host cursor on that hidden pane.
        if (!active_visible_tiled) self.tiled_grid.ensureFocusedPaneVisible();

        if (self.active_pane_id) |id| {
            if (self.tiled_grid.containsPane(id) and self.tiled_grid.isVisiblePane(id)) {
                if (self.tiled_grid.focused_pane_id == null or self.tiled_grid.focused_pane_id.? == id) return;
                // The active pane is visible but the grid focus points at a
                // hidden stack sibling (stale focus path): keep the pane that
                // is actually on screen and repair the grid focus instead of
                // letting a later fullscreen toggle target the hidden pane.
                const focused = self.tiled_grid.focused_pane_id.?;
                if (!self.tiled_grid.isVisiblePane(focused)) {
                    self.tiled_grid.focused_pane_id = id;
                    return;
                }
            }
        }
        if (self.tiled_grid.focused_pane_id) |fid| {
            if (self.tiled_grid.containsPane(fid) and self.tiled_grid.isVisiblePane(fid)) {
                self.active_pane_id = fid;
                return;
            }
        }
        if (self.floating_grid.focused_index) |fi| {
            if (fi < self.floating_grid.panes.items.len and self.floating_grid.panes.items[fi].visible) {
                self.active_pane_id = self.floating_grid.panes.items[fi].pane.id;
            }
        }
    }

    /// Focus a stacked pane by its title-tab index and keep `active_pane_id`
    /// in sync so the cursor/highlight move with it.
    pub fn focusStackIndex(self: *Tab, pane_id: u32, target: usize) bool {
        const changed = self.tiled_grid.focusStackIndex(pane_id, target);
        if (changed) self.active_pane_id = self.tiled_grid.focused_pane_id;
        return changed;
    }

    /// Note that a floating pane just got focus. While the Alt+A arrangement is
    /// active this arms it, so moving focus back to a normal pane ends it.
    fn noteFloatingFocus(self: *Tab) void {
        if (self.floating_tiled) self.floating_tile_armed = true;
    }

    /// Move focus in a direction.
    pub fn moveFocus(self: *Tab, direction: Direction) void {
        self.tiled_grid.moveFocus(direction);
        self.active_pane_id = self.tiled_grid.focused_pane_id;
    }

    /// Move focus directionally only — no cyclic fallback.
    /// Returns true if focus moved to a directional neighbor, false if at edge.
    pub fn moveFocusDirectional(self: *Tab, direction: Direction) bool {
        if (self.tiled_grid.tryMoveFocusDirectional(direction)) |id| {
            self.active_pane_id = id;
            return true;
        }
        return false;
    }

    /// Toggle pane frame visibility for this tab.
    pub fn toggleFrames(self: *Tab) void {
        self.tiled_grid.toggleFrames();
    }

    /// Swap the root layout direction (horizontal ↔ vertical).
    pub fn swapLayout(self: *Tab) void {
        self.tiled_grid.swapRootDirection();
    }

    /// Toggle fullscreen mode for the focused pane.
    ///
    /// Repairs a stale grid focus first: `focused_pane_id` may still point at
    /// a hidden stacked sibling (e.g. after a focus path that only updated the
    /// grid). Without this, fullscreen would target that hidden pane and the
    /// cursor would be positioned for the pane actually on screen.
    pub fn toggleFullscreen(self: *Tab, term_cols: usize, content_rows: usize) void {
        self.syncActivePane();
        if (self.active_pane_id) |id| {
            if (self.floating_grid.getIndexByPaneId(id)) |fi| {
                _ = self.floating_grid.toggleFullscreen(fi, term_cols, content_rows);
                return;
            }
        }
        self.tiled_grid.ensureFocusedPaneVisible();
        self.tiled_grid.toggleFullscreen(term_cols, content_rows);
    }

    /// Exit fullscreen mode.
    pub fn exitFullscreen(self: *Tab) void {
        self.tiled_grid.exitFullscreen();
    }

    /// Move the focused pane in a direction, swapping its position
    /// with the neighboring pane.
    pub fn movePane(self: *Tab, direction: Direction) void {
        self.tiled_grid.movePane(direction);
    }

    /// Create a new tiled pane by splitting the focused pane.
    /// `split_dir` optionally specifies the focus-movement direction:
    ///   left/right → side-by-side split, up/down → stacked split.
    pub fn newPane(self: *Tab, pane: *TerminalPane, split_dir: ?Direction) !void {
        if (self.totalPaneCount() >= MAX_PANES_PER_TAB) return error.PaneLimitReached;
        if (split_dir) |d| {
            if (d == .stacked) {
                try self.tiled_grid.newStackedPane(Pane{ .terminal = pane });
                self.active_pane_id = self.tiled_grid.focused_pane_id;
                if (pane.title.len == 0) {
                    const title = std.fmt.allocPrint(pane.allocator, "Pane #{d}", .{self.tiled_grid.pane_count}) catch return;
                    defer pane.allocator.free(title);
                    pane.setTitle(title);
                }
                return;
            }
        }
        const grid_split: ?SplitDirection = if (split_dir) |d|
            switch (d) {
                .left, .right => SplitDirection.horizontal,
                .up, .down => SplitDirection.vertical,
                .stacked => unreachable,
            }
        else
            null;
        try self.tiled_grid.newPane(Pane{ .terminal = pane }, grid_split);
        self.active_pane_id = self.tiled_grid.focused_pane_id;
        // Set default title with tab-local pane number.
        if (pane.title.len == 0) {
            const title = std.fmt.allocPrint(pane.allocator, "Pane #{d}", .{self.tiled_grid.pane_count}) catch return;
            defer pane.allocator.free(title);
            pane.setTitle(title);
        }
    }

    /// Create a new pane from a Pane union (used for plugin panes).
    pub fn newPaneFromUnion(self: *Tab, pane: Pane, split_dir: ?Direction) !void {
        if (self.totalPaneCount() >= MAX_PANES_PER_TAB) return error.PaneLimitReached;
        if (split_dir) |d| {
            if (d == .stacked) {
                try self.tiled_grid.newStackedPane(pane);
                self.active_pane_id = self.tiled_grid.focused_pane_id;
                return;
            }
        }
        const grid_split: ?SplitDirection = if (split_dir) |d|
            switch (d) {
                .left, .right => SplitDirection.horizontal,
                .up, .down => SplitDirection.vertical,
                .stacked => unreachable,
            }
        else
            null;
        try self.tiled_grid.newPane(pane, grid_split);
        self.active_pane_id = self.tiled_grid.focused_pane_id;
    }

    /// Close the currently focused pane.
    pub fn closeFocusedPane(self: *Tab) void {
        const id = self.active_pane_id orelse return;
        self.tiled_grid.closePane(id);
        self.active_pane_id = self.tiled_grid.focused_pane_id;
    }

    /// Resize all panes to the given terminal dimensions.
    pub fn resize(self: *Tab, cols: usize, rows: usize) void {
        self.tiled_grid.resizeAll(cols, rows);
    }

    /// Resize the focused pane in a direction, adjusting the BSP split ratio.
    pub fn resizeFocusedPane(self: *Tab, direction: Direction, amount: f64) void {
        self.tiled_grid.resizeFocusedPane(direction, amount);
    }

    /// Undirected resize: increase or decrease the focused pane by adjusting
    /// the nearest parent BSP split ratio (regardless of axis).
    pub fn resizeFocusedPaneAll(self: *Tab, resize_type: TiledPaneGrid.ResizeType, amount: f64) void {
        self.tiled_grid.resizeFocusedPaneAll(resize_type, amount);
    }

    /// Focus the next pane.
    pub fn focusNext(self: *Tab) void {
        // Alt+P: cycle visible panes only; a stacked group is one step and is
        // entered from its first (creation-order) pane.
        self.tiled_grid.focusNextVisiblePane();
        self.active_pane_id = self.tiled_grid.focused_pane_id;
    }

    /// Focus the previous pane.
    pub fn focusPrevious(self: *Tab) void {
        self.tiled_grid.focusPrevious();
        self.active_pane_id = self.tiled_grid.focused_pane_id;
    }

    /// Cycle to next pane in the focused stack group. Returns true if cycled.
    pub fn focusNextInStack(self: *Tab) bool {
        const result = self.tiled_grid.focusNextInStack();
        self.active_pane_id = self.tiled_grid.focused_pane_id;
        return result;
    }

    /// Cycle to next pane in the stack containing pane_id. Returns true if cycled.
    pub fn focusNextInStackById(self: *Tab, pane_id: u32) bool {
        const result = self.tiled_grid.focusNextInStackById(pane_id);
        self.active_pane_id = self.tiled_grid.focused_pane_id;
        return result;
    }

    /// Cycle to previous pane in the focused stack group. Returns true if cycled.
    pub fn focusPreviousInStack(self: *Tab) bool {
        const result = self.tiled_grid.focusPreviousInStack();
        self.active_pane_id = self.tiled_grid.focused_pane_id;
        return result;
    }

    /// Cycle through the stack containing `pane_id`, wrapping around.
    /// `forward` selects the next (true) or previous (false) stacked pane.
    /// Used by mouse clicks on the stacked pane title bar. Returns true if cycled.
    pub fn cycleStackById(self: *Tab, pane_id: u32, forward: bool) bool {
        const result = self.tiled_grid.cycleStackById(pane_id, forward);
        self.active_pane_id = self.tiled_grid.focused_pane_id;
        return result;
    }

    /// Get a pane by ID from the tiled grid.
    pub fn getPane(self: *Tab, id: u32) ?*TerminalPane {
        // Check tiled grid first
        if (self.tiled_grid.getPane(id)) |pane| return pane;
        // Then check floating grid
        const fi = self.floating_grid.getIndexByPaneId(id) orelse return null;
        return &self.floating_grid.panes.items[fi].pane;
    }

    /// Get the currently focused terminal pane, if any.
    /// Checks both tiled and floating grids.
    pub fn getActivePane(self: *Tab) ?*TerminalPane {
        const id = self.active_pane_id orelse return null;
        return self.getPane(id);
    }

    /// Get any pane by ID (terminal or plugin), for the rendering pipeline.
    /// Checks both tiled and floating grids.
    pub fn getPaneAny(self: *Tab, id: u32) ?Pane {
        // Check tiled grid first
        if (self.tiled_grid.getPaneAny(id)) |pane| return pane;
        // Then check floating grid
        const fi = self.floating_grid.getIndexByPaneId(id) orelse return null;
        return Pane{ .terminal = &self.floating_grid.panes.items[fi].pane };
    }

    // --------------------------------------------------------------------------
    // Floating pane operations
    // --------------------------------------------------------------------------

    /// Create a new stacked pane on top of the currently focused pane.
    pub fn newStackedPane(self: *Tab, pane: *TerminalPane) !void {
        if (self.totalPaneCount() >= MAX_PANES_PER_TAB) return error.PaneLimitReached;
        try self.tiled_grid.newStackedPane(Pane{ .terminal = pane });
        self.active_pane_id = self.tiled_grid.focused_pane_id;
        // Set default title with tab-local pane number.
        if (pane.title.len == 0) {
            const title = try std.fmt.allocPrint(pane.allocator, "Pane #{d}", .{self.tiled_grid.pane_count});
            defer pane.allocator.free(title);
            pane.setTitle(title);
        }
    }

    /// Create a new stacked pane on top of an explicit target pane (used by
    /// file-open requests targeting `role="editor"`).
    pub fn newStackedPaneAt(self: *Tab, target_pane_id: u32, pane: *TerminalPane) !void {
        if (self.totalPaneCount() >= MAX_PANES_PER_TAB) return error.PaneLimitReached;
        try self.tiled_grid.newStackedPaneAt(target_pane_id, Pane{ .terminal = pane });
        self.active_pane_id = self.tiled_grid.focused_pane_id;
        if (pane.title.len == 0) {
            const title = try std.fmt.allocPrint(pane.allocator, "Pane #{d}", .{self.tiled_grid.pane_count});
            defer pane.allocator.free(title);
            pane.setTitle(title);
        }
    }

    /// Create a new floating pane at the given position.
    pub fn newFloatingPane(self: *Tab, cols: usize, rows: usize, x: usize, y: usize, id: ?u32) !void {
        if (self.floating_grid.normalPaneCount() >= MAX_FLOATING_PANES_PER_TAB) return error.FloatingPaneLimitReached;
        if (self.totalPaneCount() >= MAX_PANES_PER_TAB) return error.PaneLimitReached;
        try self.floating_grid.newFloatingPane(cols, rows, x, y, id);
    }

    /// Create the transient Help floating pane. It is excluded from the normal
    /// floating-pane limit and from Alt+A arrangement/session save.
    pub fn newHelpFloatingPane(self: *Tab, cols: usize, rows: usize, x: usize, y: usize, id: ?u32) !void {
        if (self.floating_grid.findHelpIndex() != null) return error.HelpPaneAlreadyExists;
        if (self.totalPaneCount() >= MAX_PANES_PER_TAB) return error.PaneLimitReached;
        try self.floating_grid.newFloatingPane(cols, rows, x, y, id);
        const idx = self.floating_grid.focused_index orelse return error.HelpPaneFailure;
        self.floating_grid.panes.items[idx].is_help = true;
        self.active_pane_id = self.floating_grid.panes.items[idx].pane.id;
    }

    /// Alt+F / ToggleFloatingPanes: cycle through this tab's floating panes.
    ///
    /// - No floating panes: create a centered one and focus it.
    /// - All hidden: show all of them and focus/raise the last focused pane.
    /// - Several visible: keep them visible and focus/raise the next pane.
    /// - Exactly one visible: hide it and show/focus the next one (wrapping);
    ///   if it is the only floating pane, just hide it and return to tiled.
    ///
    /// Returns the new pane id when a pane was created (the caller must spawn
    /// its PTY), otherwise null.
    pub fn cycleFloatingPanes(self: *Tab, term_cols: usize, term_rows: usize, pane_id: ?u32) ?u32 {
        const n = self.floating_grid.panes.items.len;

        if (n == 0) return self.createFloatingPane(term_cols, term_rows, pane_id);

        if (!self.floating_grid.isAnyVisible()) {
            // All hidden — show all of them, then focus/raise the pane that
            // was focused before hiding.
            if (self.active_pane_id) |prev| {
                if (self.tiled_grid.containsPane(prev)) self.previous_active_pane_id = prev;
            }
            const idx = @min(self.floating_grid.focused_index orelse 0, n - 1);
            self.floating_grid.showAll();
            self.floating_grid.raise(idx);
            self.active_pane_id = self.floating_grid.panes.items[self.floating_grid.focused_index.?].pane.id;
            self.noteFloatingFocus();
            return null;
        }

        // Count visible floating panes and remember the last visible one.
        var visible_count: usize = 0;
        var visible_index: usize = 0;
        for (self.floating_grid.panes.items, 0..) |fp, i| {
            if (fp.visible) {
                visible_count += 1;
                visible_index = i;
            }
        }

        if (visible_count > 1) {
            // Several panes are shown: keep them all visible and just move the
            // focus/raise to the next floating pane.
            var cur: usize = visible_index;
            if (self.active_pane_id) |aid| {
                if (self.floating_grid.getIndexByPaneId(aid)) |fi| {
                    if (self.floating_grid.panes.items[fi].visible) cur = fi;
                }
            }
            const next = (cur + 1) % n;
            self.floating_grid.panes.items[next].visible = true;
            self.floating_grid.raise(next);
            self.active_pane_id = self.floating_grid.panes.items[self.floating_grid.focused_index.?].pane.id;
            self.noteFloatingFocus();
            return null;
        }

        // Exactly one floating pane is visible: hide it and (if there are
        // others) show/raise/focus the next one, wrapping around.
        self.floating_grid.hideAll();
        if (n == 1) {
            // Only one floating pane — Alt+F hides it and returns to tiled.
            if (self.tiledFocusAfterHidingFloating()) |tid| {
                self.active_pane_id = tid;
                self.tiled_grid.focused_pane_id = tid;
            }
            return null;
        }

        const next = (visible_index + 1) % n;
        self.floating_grid.panes.items[next].visible = true;
        self.floating_grid.raise(next);
        self.active_pane_id = self.floating_grid.panes.items[self.floating_grid.focused_index.?].pane.id;
        self.noteFloatingFocus();
        return null;
    }

    /// Pane to focus when all floating panes are hidden: the saved
    /// `previous_active_pane_id` only if it is a tiled pane, otherwise the
    /// last focused tiled pane. Never returns a hidden floating pane.
    fn tiledFocusAfterHidingFloating(self: *Tab) ?u32 {
        if (self.previous_active_pane_id) |prev| {
            if (self.tiled_grid.containsPane(prev)) return prev;
        }
        return self.tiled_grid.focused_pane_id;
    }

    /// Recalculate all floating pane dimensions on terminal resize.
    /// Uses the same formula as cycleFloatingPanes: 60% of terminal, capped at 120×32, centered.
    pub fn resizeFloatingPanes(self: *Tab, term_cols: usize, term_rows: usize) void {
        const fcols = @min(@max(term_cols * 60 / 100, 20), 120);
        const frows = @min(@max(term_rows * 60 / 100, 5), 32);
        const fx = (term_cols -| fcols) / 2;
        const fy = (term_rows -| frows) / 2;
        // The pane area excludes the tab bar and status bar (2 rows).
        const content_rows = term_rows -| 2;
        for (self.floating_grid.panes.items, 0..) |fp, i| {
            if (fp.fullscreen) {
                self.floating_grid.resizePane(i, term_cols, content_rows);
                self.floating_grid.movePaneTo(i, 0, 0);
                continue;
            }
            self.floating_grid.resizePane(i, fcols, frows);
            self.floating_grid.movePaneTo(i, fx, fy);
        }
    }

    /// Show all floating panes and focus/raise the last focused one so the
    /// renderer's `hideUnpinned()` does not immediately hide unpinned panes.
    pub fn showFloatingPanes(self: *Tab) void {
        const n = self.floating_grid.panes.items.len;
        if (n == 0) return;
        if (self.active_pane_id) |prev| {
            if (self.tiled_grid.containsPane(prev)) self.previous_active_pane_id = prev;
        }
        self.floating_grid.showAll();
        const idx = @min(self.floating_grid.focused_index orelse 0, n - 1);
        self.floating_grid.raise(idx);
        self.active_pane_id = self.floating_grid.panes.items[self.floating_grid.focused_index.?].pane.id;
        // Showing the floats focuses one of them; an active arrangement is then
        // armed so leaving it hides the panes again.
        self.noteFloatingFocus();
    }

    /// Esc from a focused floating pane: hide only that pane and move focus to
    /// the next visible floating pane, or back to the previous tiled pane.
    /// Returns false when the focused pane is not floating.
    pub fn hideFocusedFloatingPane(self: *Tab) bool {
        const id = self.active_pane_id orelse return false;
        const idx = self.floating_grid.getIndexByPaneId(id) orelse return false;
        self.floating_grid.panes.items[idx].visible = false;
        if (self.topmostVisibleFloatingPaneId()) |fid| {
            self.setActivePane(fid);
        } else {
            self.active_pane_id = self.previous_active_pane_id orelse
                self.tiled_grid.focused_pane_id;
            self.previous_active_pane_id = null;
        }
        return true;
    }

    /// Hide all floating panes and restore focus to the previous tiled pane.
    pub fn hideFloatingPanes(self: *Tab) void {
        self.floating_grid.hideAll();
        if (self.tiledFocusAfterHidingFloating()) |tid| {
            self.active_pane_id = tid;
            self.tiled_grid.focused_pane_id = tid;
        }
    }

    /// Ctrl+F: show all floating panes or hide them all. Creates one when none
    /// exist (like Alt+F); it does not cycle.
    pub fn toggleFloatingVisibility(self: *Tab, term_cols: usize, term_rows: usize, pane_id: ?u32) ?u32 {
        if (self.floating_grid.panes.items.len == 0) {
            // No floating panes yet — create one (same as Alt+F).
            return self.createFloatingPane(term_cols, term_rows, pane_id);
        }
        if (self.floating_grid.isAnyVisible()) {
            self.hideFloatingPanes();
            return null;
        }
        self.showFloatingPanes();
        return null;
    }

    /// Create a centered floating pane and focus it. Returns the new pane id
    /// (the caller must spawn its PTY), or null on failure.
    fn createFloatingPane(self: *Tab, term_cols: usize, term_rows: usize, pane_id: ?u32) ?u32 {
        if (self.totalPaneCount() >= MAX_PANES_PER_TAB) return null;
        if (self.floating_grid.normalPaneCount() >= MAX_FLOATING_PANES_PER_TAB) return null;
        if (self.active_pane_id) |prev| {
            if (self.tiled_grid.containsPane(prev)) self.previous_active_pane_id = prev;
        }
        const fcols = @min(@max(term_cols * 60 / 100, 20), 120);
        const frows = @min(@max(term_rows * 60 / 100, 5), 32);
        const fx = (term_cols -| fcols) / 2;
        const fy = (term_rows -| frows) / 2;
        self.floating_grid.newFloatingPane(fcols, frows, fx, fy, pane_id) catch return null;
        const idx = self.floating_grid.focused_index orelse return null;
        const id = self.floating_grid.panes.items[idx].pane.id;
        self.active_pane_id = id;
        return id;
    }

    /// Restore the geometry/visibility saved when `toggleFloatingTile` started
    /// and clear `floating_tiled`. Panes without saved geometry (created while
    /// the arrangement was active, or hidden when it started) are left alone.
    fn restoreFloatingTileGeometry(self: *Tab) void {
        for (self.floating_grid.panes.items, 0..) |*fp, i| {
            if (fp.saved_cols == 0) continue;
            const sx = fp.saved_x;
            const sy = fp.saved_y;
            const sw = fp.saved_cols;
            const sh = fp.saved_rows;
            const sv = fp.saved_visible;
            self.floating_grid.movePaneTo(i, sx, sy);
            self.floating_grid.resizePane(i, sw, sh);
            self.floating_grid.panes.items[i].visible = sv;
            self.floating_grid.panes.items[i].saved_cols = 0;
        }
        self.floating_tiled = false;
        self.floating_tile_armed = false;
    }
    /// Leave the Alt+A arrangement because focus went back to a normal (tiled)
    /// pane: restore the pre-arrangement geometry and hide the (unpinned)
    /// floating panes again (Alt+f brings them back at their original
    /// geometry). Pinned panes stay visible, matching the focus rule used by
    /// the renderer.
    /// Returns true when the arrangement was active; the caller should resize
    /// the floating panes' PTYs.
    pub fn endFloatingTile(self: *Tab) bool {
        if (!self.floating_tiled) return false;
        self.restoreFloatingTileGeometry();
        self.floating_grid.hideUnpinned();
        return true;
    }

    /// Alt+A: tile the visible floating panes into a 2x2 grid over the whole
    /// tab content area (`tab_cols` x `tab_rows`, i.e. the pane area without
    /// the tab/status bars); each pane takes 1/4 of the tab. Pressing again
    /// restores the geometry/visibility saved when tiling started.
    /// Returns true when pane geometry changed (the caller should resize the
    /// floating panes' PTYs).
    pub fn toggleFloatingTile(self: *Tab, tab_cols: usize, tab_rows: usize) bool {
        if (self.floating_tiled) {
            // Restore the geometry/visibility saved when tiling started.
            self.restoreFloatingTileGeometry();
            // If the focused pane is a floating pane that is hidden again,
            // return focus to the tiled area.
            if (self.active_pane_id) |aid| {
                if (self.floating_grid.getIndexByPaneId(aid)) |fi| {
                    if (!self.floating_grid.panes.items[fi].visible) {
                        if (self.tiledFocusAfterHidingFloating()) |tid| {
                            self.active_pane_id = tid;
                            self.tiled_grid.focused_pane_id = tid;
                        }
                    }
                }
            }
            return true;
        }

        // The whole tab content area (the pane area below the tab bar and
        // above the status bar). Floating panes use this same coordinate
        // space, so a 2x2 grid here is 1/4 of the tab per pane.
        const content_x: usize = 0;
        const content_y: usize = 0;
        const content_cols = tab_cols;
        const content_rows = tab_rows;

        // Visible floating panes, in grid order.
        var visible: [MAX_FLOATING_PANES_PER_TAB]usize = undefined;
        var visible_count: usize = 0;
        for (self.floating_grid.panes.items, 0..) |fp, i| {
            if (!fp.visible or fp.is_help) continue;
            if (visible_count < visible.len) {
                visible[visible_count] = i;
                visible_count += 1;
            }
        }
        if (visible_count == 0) return false;

        // 2x2 quarter-area cells (odd remainder goes right/bottom). Require
        // enough room for every cell to be a usable framed floating pane.
        const left_w = (content_cols + 1) / 2;
        const right_w = content_cols - left_w;
        const top_h = (content_rows + 1) / 2;
        const bottom_h = content_rows - top_h;
        if (left_w < 4 or right_w < 4 or top_h < 3 or bottom_h < 3) return false;

        // Save the original geometry/visibility, then tile the visible panes.
        // The Help overlay is not part of the arrangement.
        for (self.floating_grid.panes.items) |*fp| {
            if (fp.is_help) continue;
            fp.saved_x = fp.x;
            fp.saved_y = fp.y;
            fp.saved_cols = fp.cols;
            fp.saved_rows = fp.rows;
            fp.saved_visible = fp.visible;
        }
        // Fill order prefers the right-hand side: top-right, bottom-right,
        // bottom-left, and only with four panes top-left. This keeps the
        // left-hand side free for the normal tiled panes when one to three
        // floats are arranged.
        const slot_col = [_]usize{ 1, 1, 0, 0 }; // right, right, left, left
        const slot_row = [_]usize{ 0, 1, 1, 0 }; // top, bottom, bottom, top
        for (visible[0..visible_count], 0..) |pi, slot| {
            if (slot >= 4) break;
            const col = slot_col[slot];
            const row = slot_row[slot];
            const w = if (col == 0) left_w else right_w;
            const h = if (row == 0) top_h else bottom_h;
            const x = content_x + if (col == 0) 0 else left_w;
            const y = content_y + if (row == 0) 0 else top_h;
            self.floating_grid.movePaneTo(pi, x, y);
            self.floating_grid.resizePane(pi, w, h);
        }
        self.floating_tiled = true;
        // The usual case: the user is looking at a floating pane and presses
        // Alt+A. Leaving the floats (focus back to a normal pane) then ends the
        // arrangement. Tiling from a tiled pane (only pinned floats visible)
        // leaves it unarmed so the arrangement stays until Alt+A again.
        self.floating_tile_armed = if (self.active_pane_id) |aid| self.floating_grid.getIndexByPaneId(aid) != null else false;
        return true;
    }

    /// Highest (topmost) visible floating pane in the z-order, or null when no
    /// floating pane is visible. Later entries are drawn on top, so scan from
    /// the end.
    pub fn topmostVisibleFloatingPaneId(self: *Tab) ?u32 {
        var i = self.floating_grid.panes.items.len;
        while (i > 0) {
            i -= 1;
            const fp = self.floating_grid.panes.items[i];
            if (fp.visible) return fp.pane.id;
        }
        return null;
    }

    /// Keep focus sensible after a floating pane was closed/its process exited.
    /// If another floating pane is still visible, focus the topmost one so the
    /// remaining floats do not disappear. Only when no float is visible fall
    /// back to the normal pane that had focus before the floats.
    pub fn refocusAfterFloatingPaneClosed(self: *Tab, closed_id: u32) void {
        if (self.active_pane_id != closed_id) return;
        if (self.topmostVisibleFloatingPaneId()) |fid| {
            // setActivePane also raises the pane to the top of the z-order.
            self.setActivePane(fid);
        } else {
            self.active_pane_id = self.previous_active_pane_id orelse
                self.tiled_grid.focused_pane_id;
            self.previous_active_pane_id = null;
        }
    }

    /// Check if any floating pane is visible.
    pub fn areFloatingPanesVisible(self: *Tab) bool {
        return self.floating_grid.isAnyVisible();
    }

    /// Get a floating pane by its pane ID, if it exists.
    pub fn getFloatingPaneById(self: *Tab, pane_id: u32) ?*TerminalPane {
        const idx = self.floating_grid.getIndexByPaneId(pane_id) orelse return null;
        return &self.floating_grid.panes.items[idx].pane;
    }

    /// Set the tab name (e.g. from tab_name_input action).
    pub fn setName(self: *Tab, new_name: []const u8) void {
        // Save current name for undo
        self.allocator.free(self.prev_name);
        self.prev_name = self.name;
        // Tab names share the global title limit (MAX_TITLE_CHARS).
        const capped = utils.data.truncateTitle(new_name);
        self.name = self.allocator.dupe(u8, capped) catch return;
    }

    /// Undo the last rename.
    pub fn undoRename(self: *Tab) void {
        if (self.prev_name.len == 0) return;
        self.allocator.free(self.name);
        self.name = self.prev_name;
        self.prev_name = "";
    }

    /// Toggle the focused pane between tiled and floating.
    /// If the focused pane is in the tiled grid, create a floating copy
    /// and remove it from the tiled grid. If a floating pane is focused,
    /// embed it back into the tiled grid.
    pub fn toggleEmbedOrFloating(self: *Tab) void {
        // Check if any floating pane is focused (has focus in floating grid)
        if (self.floating_grid.focused_index) |idx| {
            // Embed the floating pane back into the tiled grid
            const pane = self.floating_grid.embedPane(idx) orelse return;
            const alloc = self.allocator;
            const pane_ptr = alloc.create(TerminalPane) catch {
                @constCast(&pane).deinit();
                return;
            };
            pane_ptr.* = pane;
            self.tiled_grid.newPane(Pane{ .terminal = pane_ptr }, null) catch {
                pane_ptr.deinit();
                return;
            };
            self.active_pane_id = self.tiled_grid.focused_pane_id;
        } else if (self.tiled_grid.focused_pane_id) |id| {
            // Move focused tiled pane to floating
            if (self.floating_grid.normalPaneCount() >= MAX_FLOATING_PANES_PER_TAB) return;
            self.floating_grid.newFloatingPane(80, 24, 0, 0, null) catch return;
            self.tiled_grid.closePane(id);
            self.active_pane_id = self.tiled_grid.focused_pane_id;
        }
    }
};

/// Tab manager — manages a list of tabs.
pub const TabManager = struct {
    allocator: std.mem.Allocator,
    tabs: std.ArrayList(Tab),
    active_tab_idx: usize,
    prev_active_tab_idx: usize,
    next_tab_id: usize,
    next_pane_id: u32,
    /// Initial pane-frame visibility for newly created tabs, from the
    /// `pane_frames` config option (defaults to on).
    pane_frames: bool = true,
    /// While true, newly created tabs hide pane frames too. Mirrors
    /// `ScreenThread.mouse_mode_active == false` so tabs opened with pane
    /// mouse interaction disabled keep the borderless layout.
    force_frames_off: bool = false,

    pub fn init(allocator: std.mem.Allocator) TabManager {
        return TabManager{
            .allocator = allocator,
            .tabs = .empty,
            .active_tab_idx = 0,
            .prev_active_tab_idx = 0,
            .next_tab_id = 1,
            .next_pane_id = 1,
        };
    }

    pub fn deinit(self: *TabManager) void {
        for (self.tabs.items) |*t| t.deinit();
        self.tabs.deinit(self.allocator);
    }

    /// Create a new tab with default dimensions.
    /// If `name` is empty, a default name "Tab #N" is generated.
    pub fn newTabWithPane(self: *TabManager, cols: usize, rows: usize, name: []const u8) !void {
        if (self.tabs.items.len >= MAX_TABS) return error.TabLimitReached;
        const id = self.next_tab_id;
        self.next_tab_id += 1;

        const auto_name = if (name.len == 0) std.fmt.allocPrint(self.allocator, "Tab #{d}", .{id}) catch null else null;
        defer if (auto_name) |s| self.allocator.free(s);
        const tab_name = auto_name orelse name;
        var tab = try Tab.init(self.allocator, id, self.tabs.items.len, tab_name);
        tab.tiled_grid.show_frames = self.pane_frames;
        tab.tiled_grid.force_frames_off = self.force_frames_off;

        const pane_id = self.next_pane_id;
        self.next_pane_id += 1;
        const pane = try self.allocator.create(TerminalPane);
        pane.* = try TerminalPane.init(self.allocator, pane_id, cols, rows);
        try tab.newPane(pane, null);

        // Compute BSP layout so the pane node gets its x/y/cols/rows set.
        // Without this call the PaneNode retains its default cols=0/rows=0,
        // causing renderToBus() to skip rendering any pane content.
        tab.resize(cols, rows);

        try self.tabs.append(self.allocator, tab);
        self.prev_active_tab_idx = self.active_tab_idx;
        self.active_tab_idx = self.tabs.items.len - 1;
    }

    /// Allocate a unique pane ID.
    pub fn allocatePaneId(self: *TabManager) u32 {
        const id = self.next_pane_id;
        self.next_pane_id += 1;
        return id;
    }

    /// Get the currently active tab.
    pub fn activeTab(self: *TabManager) ?*Tab {
        if (self.tabs.items.len == 0) return null;
        return &self.tabs.items[self.active_tab_idx];
    }

    /// Repair the active tab's `active_pane_id` after a tab switch so the
    /// cursor/highlight never stay on a pane that is no longer the focused one.
    fn syncActiveTab(self: *TabManager) void {
        if (self.active_tab_idx < self.tabs.items.len) {
            self.tabs.items[self.active_tab_idx].syncActivePane();
        }
    }

    /// Get a tab by index.
    pub fn getTab(self: *TabManager, index: usize) ?*Tab {
        if (index >= self.tabs.items.len) return null;
        return &self.tabs.items[index];
    }

    /// Find a tab that contains the given pane ID. Searches all tabs.
    pub fn getTabByPaneId(self: *TabManager, pane_id: u32) ?*Tab {
        for (self.tabs.items) |*tab| {
            if (tab.tiled_grid.containsPane(pane_id)) return tab;
            if (tab.floating_grid.getIndexByPaneId(pane_id) != null) return tab;
        }
        return null;
    }

    /// Find a tab by its ID (not its index in the array).
    pub fn getTabById(self: *TabManager, tab_id: usize) ?*Tab {
        for (self.tabs.items) |*tab| {
            if (tab.id == tab_id) return tab;
        }
        return null;
    }

    /// Switch to a different tab.
    pub fn switchTab(self: *TabManager, index: usize) void {
        if (index < self.tabs.items.len) {
            self.prev_active_tab_idx = self.active_tab_idx;
            self.active_tab_idx = index;
            self.syncActiveTab();
        }
    }

    /// Switch to a tab by its numeric ID (linear search).
    pub fn switchTabById(self: *TabManager, id: usize) void {
        for (self.tabs.items, 0..) |*t, i| {
            if (t.id == id) {
                self.prev_active_tab_idx = self.active_tab_idx;
                self.active_tab_idx = i;
                self.syncActiveTab();
                return;
            }
        }
    }

    /// Switch to a tab by name. If `create` is true and no tab matches,
    /// create a new tab with the given name.
    pub fn switchTabByName(self: *TabManager, name: []const u8, create: bool) !void {
        for (self.tabs.items, 0..) |*t, i| {
            if (std.mem.eql(u8, t.name, name)) {
                self.prev_active_tab_idx = self.active_tab_idx;
                self.active_tab_idx = i;
                self.syncActiveTab();
                return;
            }
        }
        if (create) {
            try self.newTabWithPane(80, 24, name);
        }
    }

    /// Switch to the next tab (wrapping).
    pub fn nextTab(self: *TabManager) void {
        if (self.tabs.items.len > 1) {
            self.prev_active_tab_idx = self.active_tab_idx;
            self.active_tab_idx = (self.active_tab_idx + 1) % self.tabs.items.len;
            self.syncActiveTab();
        }
    }

    /// Switch to the previous tab (wrapping).
    pub fn previousTab(self: *TabManager) void {
        if (self.tabs.items.len > 1) {
            self.prev_active_tab_idx = self.active_tab_idx;
            self.active_tab_idx = if (self.active_tab_idx == 0) self.tabs.items.len - 1 else self.active_tab_idx - 1;
            self.syncActiveTab();
        }
    }

    /// Toggle between the current and the previously active tab.
    ///
    /// Returns true when the active tab actually changed. With fewer than two
    /// tabs this is a no-op — it never closes or exits anything. `prev` is
    /// validated because tab removal can leave it pointing past the end.
    pub fn toggleTab(self: *TabManager) bool {
        if (self.tabs.items.len <= 1) return false;
        const target = if (self.prev_active_tab_idx < self.tabs.items.len and
            self.prev_active_tab_idx != self.active_tab_idx)
            self.prev_active_tab_idx
        else
            (self.active_tab_idx + 1) % self.tabs.items.len;
        if (target == self.active_tab_idx) return false;
        const tmp = self.active_tab_idx;
        self.active_tab_idx = target;
        self.prev_active_tab_idx = tmp;
        self.syncActiveTab();
        return true;
    }

    /// Remove a tab that contains the given pane ID — used when the last
    /// pane in a tab exits.
    pub fn removeTabByPaneId(self: *TabManager, pane_id: u32) void {
        for (self.tabs.items, 0..) |*t, i| {
            if (t.tiled_grid.containsPane(pane_id)) {
                t.deinit();
                _ = self.tabs.swapRemove(i);
                if (self.active_tab_idx >= self.tabs.items.len)
                    self.active_tab_idx = self.tabs.items.len - 1;
                for (self.tabs.items, 0..) |*tab, j| tab.position = j;
                return;
            }
        }
    }

    /// Close the currently active tab.
    pub fn closeActiveTab(self: *TabManager) void {
        if (self.tabs.items.len <= 1) return; // Keep at least one tab
        self.prev_active_tab_idx = self.active_tab_idx;
        var tab = &self.tabs.items[self.active_tab_idx];
        tab.deinit();
        _ = self.tabs.swapRemove(self.active_tab_idx);
        if (self.active_tab_idx >= self.tabs.items.len) {
            self.active_tab_idx = self.tabs.items.len - 1;
        }
        // Fix positions of remaining tabs
        for (self.tabs.items, 0..) |*t, i| {
            t.position = i;
        }
    }

    /// Break the focused pane out of its current tab into a new tab.
    /// Returns the new tab's index, or null if the focused pane is the only pane.
    pub fn breakFocusedPaneToNewTab(self: *TabManager) ?usize {
        if (self.tabs.items.len >= MAX_TABS) return null;
        const tab = self.activeTab() orelse return null;
        const pane_id = tab.active_pane_id orelse return null;
        if (tab.tiled_grid.pane_count <= 1) return null; // Last pane, can't break

        const extracted = tab.tiled_grid.removePane(pane_id) orelse return null;

        // Determine the focused pane after removal
        tab.active_pane_id = tab.tiled_grid.focused_pane_id;

        // Create new tab with the extracted pane
        const id = self.next_tab_id;
        self.next_tab_id += 1;

        const break_name_alloc = std.fmt.allocPrint(self.allocator, "Tab #{d}", .{id}) catch null;
        defer if (break_name_alloc) |s| self.allocator.free(s);
        const break_name = break_name_alloc orelse "break";
        var new_tab = Tab.init(self.allocator, id, self.tabs.items.len, break_name) catch {
            // Can't create tab — try to reinsert the pane
            tab.tiled_grid.newPane(extracted, null) catch {};
            return null;
        };

        new_tab.tiled_grid.newPane(extracted, null) catch {
            new_tab.deinit();
            tab.tiled_grid.newPane(extracted, null) catch {};
            return null;
        };

        new_tab.active_pane_id = extracted.id();
        self.tabs.append(self.allocator, new_tab) catch {
            new_tab.deinit();
            return null;
        };
        self.prev_active_tab_idx = self.active_tab_idx;
        self.active_tab_idx = self.tabs.items.len - 1;

        // Fix positions
        for (self.tabs.items, 0..) |*t, i| {
            t.position = i;
        }

        return self.active_tab_idx;
    }

    /// Move the active tab left or right (reorder).
    pub fn moveTab(self: *TabManager, direction: Direction) void {
        const idx = self.active_tab_idx;
        if (direction == .left and idx > 0) {
            const tmp = self.tabs.items[idx];
            self.tabs.items[idx] = self.tabs.items[idx - 1];
            self.tabs.items[idx - 1] = tmp;
            self.active_tab_idx = idx - 1;
        } else if (direction == .right and idx < self.tabs.items.len - 1) {
            const tmp = self.tabs.items[idx];
            self.tabs.items[idx] = self.tabs.items[idx + 1];
            self.tabs.items[idx + 1] = tmp;
            self.active_tab_idx = idx + 1;
        }
        for (self.tabs.items, 0..) |*t, i| {
            t.position = i;
        }
    }

    pub fn tabCount(self: *TabManager) usize {
        return self.tabs.items.len;
    }
};

test "zeg server tab tab_manager pane limit 32" {
    const alloc = std.testing.allocator;
    var tab = try Tab.init(alloc, 1, 0, "limit");
    defer tab.deinit();

    // Stacked panes don't shrink the layout, so we can reach the limit.
    var id: u32 = 1;
    while (id <= MAX_PANES_PER_TAB) : (id += 1) {
        const p = try alloc.create(TerminalPane);
        p.* = try TerminalPane.init(alloc, id, 80, 24);
        try tab.newStackedPane(p);
    }
    try std.testing.expectEqual(MAX_PANES_PER_TAB, tab.totalPaneCount());

    // One more tiled/stacked/floating pane must be refused without changing
    // the count, and the caller retains ownership of the rejected pane.
    const extra = try alloc.create(TerminalPane);
    extra.* = try TerminalPane.init(alloc, 999, 80, 24);
    defer {
        extra.deinit();
        alloc.destroy(extra);
    }
    try std.testing.expectError(error.PaneLimitReached, tab.newStackedPane(extra));
    try std.testing.expectError(error.PaneLimitReached, tab.newPane(extra, null));
    try std.testing.expectError(error.PaneLimitReached, tab.newFloatingPane(80, 24, 0, 0, 1000));
    try std.testing.expectEqual(MAX_PANES_PER_TAB, tab.totalPaneCount());
}

test "zeg server tab tab_manager tab limit 16" {
    const alloc = std.testing.allocator;
    var tm = TabManager.init(alloc);
    defer tm.deinit();

    var i: usize = 0;
    while (i < MAX_TABS) : (i += 1) {
        try tm.newTabWithPane(80, 24, "");
    }
    try std.testing.expectEqual(MAX_TABS, tm.tabCount());

    // One more tab is refused and the count stays at the limit.
    try std.testing.expectError(error.TabLimitReached, tm.newTabWithPane(80, 24, "overflow"));
    try std.testing.expectEqual(MAX_TABS, tm.tabCount());
}

test "zeg server tab tab_manager floating fullscreen 保存与恢复几何" {
    const alloc = std.testing.allocator;
    var tab = try Tab.init(alloc, 1, 0, "float-fs");
    defer tab.deinit();

    const tiled = try alloc.create(TerminalPane);
    tiled.* = try TerminalPane.init(alloc, 1, 80, 22);
    try tab.newPane(tiled, null);
    try tab.newFloatingPane(40, 12, 5, 6, 100);
    tab.setActivePane(100);

    const fp = &tab.floating_grid.panes.items[0];
    const old_x = fp.x;
    const old_y = fp.y;
    const old_cols = fp.cols;
    const old_rows = fp.rows;

    // Enter fullscreen: the floating pane fills the pane area.
    tab.toggleFullscreen(80, 22);
    try std.testing.expect(fp.fullscreen);
    try std.testing.expectEqual(@as(usize, 0), fp.x);
    try std.testing.expectEqual(@as(usize, 0), fp.y);
    try std.testing.expectEqual(@as(usize, 80), fp.cols);
    try std.testing.expectEqual(@as(usize, 22), fp.rows);
    try std.testing.expectEqual(@as(usize, 78), fp.pane.grid.cols);
    try std.testing.expectEqual(@as(usize, 20), fp.pane.grid.rows);

    // Toggle again: the original floating geometry comes back.
    tab.toggleFullscreen(80, 22);
    try std.testing.expect(!fp.fullscreen);
    try std.testing.expectEqual(old_x, fp.x);
    try std.testing.expectEqual(old_y, fp.y);
    try std.testing.expectEqual(old_cols, fp.cols);
    try std.testing.expectEqual(old_rows, fp.rows);

    // Moving focus away restores a fullscreen floating pane (pinned panes
    // must not keep covering the tiled panes).
    tab.toggleFullscreen(80, 22);
    try std.testing.expect(fp.fullscreen);
    tab.setActivePane(1);
    try std.testing.expect(tab.floating_grid.restoreInactiveFullscreen(tab.active_pane_id, 80, 22));
    try std.testing.expect(!fp.fullscreen);
    try std.testing.expectEqual(old_cols, fp.cols);
}

test "zeg server tab tab_manager floating pane limit 4" {
    const alloc = std.testing.allocator;
    var tab = try Tab.init(alloc, 1, 0, "float-limit");
    defer tab.deinit();

    var id: u32 = 1;
    while (id <= MAX_FLOATING_PANES_PER_TAB) : (id += 1) {
        try tab.newFloatingPane(40, 12, id, id, id);
    }
    try std.testing.expectEqual(MAX_FLOATING_PANES_PER_TAB, tab.floating_grid.panes.items.len);

    // The 5th floating pane is refused and the count stays at 4.
    try std.testing.expectError(error.FloatingPaneLimitReached, tab.newFloatingPane(40, 12, 0, 0, 999));
    try std.testing.expectEqual(MAX_FLOATING_PANES_PER_TAB, tab.floating_grid.panes.items.len);
}

test "zeg server tab tab_manager cycle floating 轮换显示" {
    const alloc = std.testing.allocator;
    var tab = try Tab.init(alloc, 1, 0, "float-cycle");
    defer tab.deinit();

    const p = try alloc.create(TerminalPane);
    p.* = try TerminalPane.init(alloc, 1, 80, 22);
    try tab.newPane(p, null);
    tab.resize(80, 22);

    try tab.newFloatingPane(40, 10, 5, 5, 100);
    try tab.newFloatingPane(40, 10, 6, 6, 101);
    tab.active_pane_id = 101;
    tab.floating_grid.focused_index = 1;

    // Several visible: keep both visible and move focus to the next (100).
    _ = tab.cycleFloatingPanes(80, 22, null);
    try std.testing.expect(tab.floating_grid.panes.items[0].visible);
    try std.testing.expect(tab.floating_grid.panes.items[1].visible);
    try std.testing.expectEqual(@as(?u32, 100), tab.active_pane_id);
    try std.testing.expectEqual(@as(u32, 100), tab.floating_grid.panes.items[1].pane.id);

    // Again: focus moves to 101, both stay visible.
    _ = tab.cycleFloatingPanes(80, 22, null);
    try std.testing.expect(tab.floating_grid.panes.items[0].visible);
    try std.testing.expect(tab.floating_grid.panes.items[1].visible);
    try std.testing.expectEqual(@as(?u32, 101), tab.active_pane_id);

    // Exactly one visible: cycle hides it and shows/focuses the next (100).
    tab.floating_grid.panes.items[0].visible = false; // hide 100, only 101 shown
    _ = tab.cycleFloatingPanes(80, 22, null);
    try std.testing.expectEqual(@as(?u32, 100), tab.active_pane_id);
    try std.testing.expect(tab.floating_grid.panes.items[1].visible);
    try std.testing.expect(!tab.floating_grid.panes.items[0].visible);

    // One visible again: cycles back to 101.
    _ = tab.cycleFloatingPanes(80, 22, null);
    try std.testing.expectEqual(@as(?u32, 101), tab.active_pane_id);

    // All hidden: show all and focus the last focused float (101).
    tab.hideFloatingPanes();
    try std.testing.expect(!tab.floating_grid.isAnyVisible());
    _ = tab.cycleFloatingPanes(80, 22, null);
    try std.testing.expect(tab.floating_grid.panes.items[0].visible);
    try std.testing.expect(tab.floating_grid.panes.items[1].visible);
    try std.testing.expectEqual(@as(?u32, 101), tab.active_pane_id);

    // Single floating pane: hides on the next press and focus returns to the
    // tiled pane (never to a hidden float).
    tab.floating_grid.closePane(0);
    try std.testing.expectEqual(@as(usize, 1), tab.floating_grid.panes.items.len);
    _ = tab.cycleFloatingPanes(80, 22, null);
    try std.testing.expectEqual(@as(?u32, 1), tab.active_pane_id);
    try std.testing.expect(!tab.floating_grid.isAnyVisible());
}

test "zeg server tab tab_manager toggle floating visibility 显示/隐藏所有" {
    const alloc = std.testing.allocator;
    var tab = try Tab.init(alloc, 1, 0, "float-vis");
    defer tab.deinit();

    const p = try alloc.create(TerminalPane);
    p.* = try TerminalPane.init(alloc, 1, 80, 22);
    try tab.newPane(p, null);
    tab.resize(80, 22);

    try tab.newFloatingPane(40, 10, 5, 5, 100);
    try tab.newFloatingPane(40, 10, 6, 6, 101);
    tab.active_pane_id = 101;
    tab.floating_grid.focused_index = 1;

    // Visible -> hide all and return focus to the tiled pane.
    _ = tab.toggleFloatingVisibility(80, 22, null);
    try std.testing.expect(!tab.floating_grid.isAnyVisible());
    try std.testing.expectEqual(@as(?u32, 1), tab.active_pane_id);

    // Hidden -> show all; both floats are visible and the last focused one is
    // raised/focused.
    _ = tab.toggleFloatingVisibility(80, 22, null);
    try std.testing.expect(tab.floating_grid.panes.items[0].visible);
    try std.testing.expect(tab.floating_grid.panes.items[1].visible);
    try std.testing.expectEqual(@as(?u32, 101), tab.active_pane_id);
    try std.testing.expectEqual(@as(u32, 101), tab.floating_grid.panes.items[1].pane.id);

    // No floating panes: Ctrl+F creates a centered one and focuses it.
    tab.floating_grid.closePane(0);
    tab.floating_grid.closePane(0);
    try std.testing.expectEqual(@as(usize, 0), tab.floating_grid.panes.items.len);
    try std.testing.expectEqual(@as(?u32, 200), tab.toggleFloatingVisibility(80, 22, 200));
    try std.testing.expectEqual(@as(usize, 1), tab.floating_grid.panes.items.len);
    try std.testing.expectEqual(@as(?u32, 200), tab.active_pane_id);
    try std.testing.expect(tab.floating_grid.isAnyVisible());
}

test "zeg server tab tab_manager toggle floating tile 平铺与还原" {
    const alloc = std.testing.allocator;
    var tab = try Tab.init(alloc, 1, 0, "float-tile");
    defer tab.deinit();

    const p = try alloc.create(TerminalPane);
    p.* = try TerminalPane.init(alloc, 1, 80, 22);
    try tab.newPane(p, null);
    tab.resize(80, 22);

    // Three visible floating panes plus one hidden pane.
    try tab.newFloatingPane(40, 10, 5, 5, 100);
    try tab.newFloatingPane(40, 10, 6, 6, 101);
    try tab.newFloatingPane(40, 10, 7, 7, 102);
    try tab.newFloatingPane(30, 8, 9, 9, 103);
    tab.floating_grid.panes.items[3].visible = false;

    // Tile into the focused tiled pane's content area (2x2 quarter cells).
    try std.testing.expect(tab.toggleFloatingTile(80, 22));
    try std.testing.expect(tab.floating_tiled);
    const f0 = &tab.floating_grid.panes.items[0];
    const f1 = &tab.floating_grid.panes.items[1];
    const f2 = &tab.floating_grid.panes.items[2];
    const hidden = &tab.floating_grid.panes.items[3];
    // 1/4 of the whole tab (80x22 pane area): 2 columns of 40, 2 rows of 11.
    // With three visible panes the fill order is top-right, bottom-right,
    // bottom-left (top-left stays free).
    try std.testing.expectEqual(@as(usize, 40), f0.x);
    try std.testing.expectEqual(@as(usize, 0), f0.y);
    try std.testing.expectEqual(@as(usize, 40), f0.cols);
    try std.testing.expectEqual(@as(usize, 11), f0.rows);
    try std.testing.expectEqual(@as(usize, 40), f1.x);
    try std.testing.expectEqual(@as(usize, 11), f1.y);
    try std.testing.expectEqual(@as(usize, 40), f1.cols);
    try std.testing.expectEqual(@as(usize, 11), f1.rows);
    try std.testing.expectEqual(@as(usize, 0), f2.x);
    try std.testing.expectEqual(@as(usize, 11), f2.y);
    try std.testing.expectEqual(@as(usize, 40), f2.cols);
    try std.testing.expectEqual(@as(usize, 11), f2.rows);
    // Originals saved per pane.
    try std.testing.expectEqual(@as(usize, 5), f0.saved_x);
    try std.testing.expectEqual(@as(usize, 5), f0.saved_y);
    try std.testing.expectEqual(@as(usize, 40), f0.saved_cols);
    try std.testing.expectEqual(@as(usize, 10), f0.saved_rows);
    // A hidden pane is left alone (not tiled, still hidden).
    try std.testing.expect(!hidden.visible);
    try std.testing.expectEqual(@as(usize, 30), hidden.cols);

    // Toggle back: geometry/visibility restored.
    try std.testing.expect(tab.toggleFloatingTile(80, 22));
    try std.testing.expect(!tab.floating_tiled);
    try std.testing.expectEqual(@as(usize, 5), tab.floating_grid.panes.items[0].x);
    try std.testing.expectEqual(@as(usize, 5), tab.floating_grid.panes.items[0].y);
    try std.testing.expectEqual(@as(usize, 40), tab.floating_grid.panes.items[0].cols);
    try std.testing.expectEqual(@as(usize, 10), tab.floating_grid.panes.items[0].rows);
    try std.testing.expectEqual(@as(usize, 38), tab.floating_grid.panes.items[0].pane.grid.cols);
    try std.testing.expectEqual(@as(usize, 8), tab.floating_grid.panes.items[0].pane.grid.rows);
    try std.testing.expectEqual(@as(usize, 0), tab.floating_grid.panes.items[0].saved_cols);
    try std.testing.expect(!tab.floating_grid.panes.items[3].visible);
}

test "zeg server tab tab_manager floating tile 优先右上右下左下左上" {
    const alloc = std.testing.allocator;
    const expected_x = [_]usize{ 40, 40, 0, 0 };
    const expected_y = [_]usize{ 0, 11, 11, 0 };

    for (1..5) |n| {
        var tab = try Tab.init(alloc, n, 0, "tile-order");
        defer tab.deinit();

        const p = try alloc.create(TerminalPane);
        p.* = try TerminalPane.init(alloc, 1, 80, 22);
        try tab.newPane(p, null);
        tab.resize(80, 22);

        for (0..n) |i| {
            try tab.newFloatingPane(40, 10, 5, 5, @intCast(100 + i));
        }
        try std.testing.expect(tab.toggleFloatingTile(80, 22));
        for (0..n) |i| {
            try std.testing.expectEqual(expected_x[i], tab.floating_grid.panes.items[i].x);
            try std.testing.expectEqual(expected_y[i], tab.floating_grid.panes.items[i].y);
        }
    }
}

test "zeg server tab tab_manager 浮动窗格关闭后焦点转到最高可见窗格" {
    const alloc = std.testing.allocator;
    var tab = try Tab.init(alloc, 1, 0, "float-refocus");
    defer tab.deinit();

    const p = try alloc.create(TerminalPane);
    p.* = try TerminalPane.init(alloc, 1, 80, 22);
    try tab.newPane(p, null);
    tab.resize(80, 22);
    tab.previous_active_pane_id = 1;

    try tab.newFloatingPane(40, 10, 5, 5, 100);
    try tab.newFloatingPane(40, 10, 6, 6, 101);
    try tab.newFloatingPane(40, 10, 7, 7, 102);
    tab.setActivePane(101);

    // Close the focused middle pane: the topmost remaining float (102) takes
    // focus instead of the tiled pane, so the other floats stay visible.
    const middle = tab.floating_grid.getIndexByPaneId(101) orelse return error.TestUnexpectedResult;
    tab.floating_grid.closePane(middle);
    tab.refocusAfterFloatingPaneClosed(101);
    try std.testing.expectEqual(@as(?u32, 102), tab.active_pane_id);
    try std.testing.expect(tab.areFloatingPanesVisible());

    // Close the topmost; focus moves to the last remaining visible float.
    const top = tab.floating_grid.getIndexByPaneId(102) orelse return error.TestUnexpectedResult;
    tab.floating_grid.closePane(top);
    tab.refocusAfterFloatingPaneClosed(102);
    try std.testing.expectEqual(@as(?u32, 100), tab.active_pane_id);
    try std.testing.expect(tab.areFloatingPanesVisible());

    // Last float gone: only now return to the normal pane remembered earlier.
    const last = tab.floating_grid.getIndexByPaneId(100) orelse return error.TestUnexpectedResult;
    tab.floating_grid.closePane(last);
    tab.refocusAfterFloatingPaneClosed(100);
    try std.testing.expectEqual(@as(?u32, 1), tab.active_pane_id);
    try std.testing.expectEqual(@as(?u32, null), tab.previous_active_pane_id);
    try std.testing.expect(!tab.areFloatingPanesVisible());
}

test "zeg server tab tab_manager 平铺后焦点回到普通窗格会结束平铺并隐藏浮动窗格" {
    const alloc = std.testing.allocator;
    var tab = try Tab.init(alloc, 1, 0, "float-end-tile");
    defer tab.deinit();

    const p = try alloc.create(TerminalPane);
    p.* = try TerminalPane.init(alloc, 1, 80, 22);
    try tab.newPane(p, null);
    tab.resize(80, 22);

    try tab.newFloatingPane(40, 10, 5, 5, 100);
    try tab.newFloatingPane(40, 10, 6, 6, 101);
    try std.testing.expect(tab.toggleFloatingTile(80, 22));
    try std.testing.expect(tab.floating_tiled);
    // Arranged: the first float goes to the top-right cell.
    try std.testing.expectEqual(@as(usize, 40), tab.floating_grid.panes.items[0].x);
    try std.testing.expectEqual(@as(usize, 0), tab.floating_grid.panes.items[0].y);

    // Focus a normal (tiled) pane, then end the arrangement.
    tab.setActivePane(1);
    try std.testing.expect(tab.endFloatingTile());
    try std.testing.expect(!tab.floating_tiled);
    try std.testing.expect(!tab.areFloatingPanesVisible());
    // Geometry restored so Alt+f shows them where they used to be.
    try std.testing.expectEqual(@as(usize, 5), tab.floating_grid.panes.items[0].x);
    try std.testing.expectEqual(@as(usize, 5), tab.floating_grid.panes.items[0].y);
    try std.testing.expectEqual(@as(usize, 40), tab.floating_grid.panes.items[0].cols);
    try std.testing.expectEqual(@as(usize, 10), tab.floating_grid.panes.items[0].rows);
    // A second call is a no-op (nothing to restore, nothing to hide).
    try std.testing.expect(!tab.endFloatingTile());

    // Pinned panes stay visible: the focus rule keeps pinned floats on screen.
    tab.floating_grid.panes.items[0].pinned = true;
    try std.testing.expect(tab.toggleFloatingTile(80, 22) == false); // hidden -> no visible panes to tile
    tab.showFloatingPanes();
    try std.testing.expect(tab.toggleFloatingTile(80, 22));
    tab.setActivePane(1);
    try std.testing.expect(tab.endFloatingTile());
    try std.testing.expect(tab.floating_grid.panes.items[0].visible);
    try std.testing.expect(!tab.floating_grid.panes.items[1].visible);
}

test "zeg server tab tab_manager focusNext 跳过 stacked 内部并从第一个开始" {
    const alloc = std.testing.allocator;
    var tab = try Tab.init(alloc, 1, 0, "focus-stack");
    defer tab.deinit();

    const p1 = try alloc.create(TerminalPane);
    p1.* = try TerminalPane.init(alloc, 1, 40, 22);
    try tab.newPane(p1, null);
    const p2 = try alloc.create(TerminalPane);
    p2.* = try TerminalPane.init(alloc, 2, 40, 22);
    try tab.newPane(p2, .right);
    const p3 = try alloc.create(TerminalPane);
    p3.* = try TerminalPane.init(alloc, 3, 40, 22);
    try tab.newStackedPane(p3);
    tab.resize(80, 22);

    // Visible panes: p1 and the stacked group (visible p3, hidden first p2).
    tab.active_pane_id = 3;
    tab.tiled_grid.focused_pane_id = 3;

    // p3 is the stack's LAST member -> next visible leaf p1.
    tab.focusNext();
    try std.testing.expectEqual(@as(?u32, 1), tab.active_pane_id);

    // p1 -> the stack, entering at its FIRST pane p2.
    tab.focusNext();
    try std.testing.expectEqual(@as(?u32, 2), tab.active_pane_id);
    try std.testing.expect(tab.tiled_grid.isVisiblePane(2));
    try std.testing.expect(!tab.tiled_grid.isVisiblePane(3));

    // p2 -> the next stack member p3 (walk inside the stack in creation order).
    tab.focusNext();
    try std.testing.expectEqual(@as(?u32, 3), tab.active_pane_id);
    try std.testing.expect(tab.tiled_grid.isVisiblePane(3));
    try std.testing.expect(!tab.tiled_grid.isVisiblePane(2));

    // p3 (last stack member) -> next normal pane p1; no wrap inside the stack.
    tab.focusNext();
    try std.testing.expectEqual(@as(?u32, 1), tab.active_pane_id);

    // p1 -> the stack again, still starting at its first pane p2.
    tab.focusNext();
    try std.testing.expectEqual(@as(?u32, 2), tab.active_pane_id);
}

test "zeg server tab tab_manager 堆叠标题点击同步 active pane" {
    const alloc = std.testing.allocator;
    var tab = try Tab.init(alloc, 1, 0, "stack-title-sync");
    defer tab.deinit();

    const p1 = try alloc.create(TerminalPane);
    p1.* = try TerminalPane.init(alloc, 1, 40, 22);
    try tab.newPane(p1, null);
    const p2 = try alloc.create(TerminalPane);
    p2.* = try TerminalPane.init(alloc, 2, 40, 22);
    try tab.newStackedPane(p2);
    const p3 = try alloc.create(TerminalPane);
    p3.* = try TerminalPane.init(alloc, 3, 40, 22);
    try tab.newStackedPane(p3);
    tab.resize(80, 22);

    // Newest stacked pane (3) is visible and focused.
    try std.testing.expectEqual(@as(?u32, 3), tab.active_pane_id);

    // A focus path that only updates the grid leaves active_pane_id on the
    // now-hidden sibling (the old stacked-title-click bug).
    try std.testing.expect(tab.tiled_grid.focusStackIndex(3, 0));
    try std.testing.expectEqual(@as(u32, 1), tab.tiled_grid.focused_pane_id.?);
    try std.testing.expect(!tab.tiled_grid.isVisiblePane(3));
    try std.testing.expectEqual(@as(?u32, 3), tab.active_pane_id);
    tab.syncActivePane();
    try std.testing.expectEqual(@as(?u32, 1), tab.active_pane_id);

    // The Tab wrapper keeps the active pane in sync immediately.
    try std.testing.expect(tab.focusStackIndex(1, 2));
    try std.testing.expectEqual(@as(?u32, 3), tab.active_pane_id);
    try std.testing.expect(tab.tiled_grid.isVisiblePane(3));
}

test "zeg server tab tab_manager Help 浮窗不计普通限额且不参与 arrange" {
    const alloc = std.testing.allocator;
    var tab = try Tab.init(alloc, 1, 0, "help");
    defer tab.deinit();
    const tiled = try alloc.create(TerminalPane);
    tiled.* = try TerminalPane.init(alloc, 1, 100, 30);
    try tab.newPane(tiled, null);
    tab.resize(100, 30);

    var id: u32 = 100;
    while (tab.floating_grid.normalPaneCount() < MAX_FLOATING_PANES_PER_TAB) : (id += 1) {
        try tab.newFloatingPane(40, 10, 5, 5, id);
    }
    // A fifth regular floating pane is still refused.
    try std.testing.expectError(error.FloatingPaneLimitReached, tab.newFloatingPane(40, 10, 0, 0, 999));

    // The Help overlay may be opened on top of the four normal floats and is
    // excluded from the normal count.
    try tab.newHelpFloatingPane(30, 8, 20, 10, 200);
    try std.testing.expectEqual(MAX_FLOATING_PANES_PER_TAB, tab.floating_grid.normalPaneCount());
    const help_idx = tab.floating_grid.findHelpIndex().?;
    const help_x = tab.floating_grid.panes.items[help_idx].x;
    const help_y = tab.floating_grid.panes.items[help_idx].y;
    try std.testing.expect(tab.floating_grid.panes.items[help_idx].is_help);

    // Alt+A tiles only the four regular floats; the Help overlay keeps its
    // geometry and is not marked as tiled.
    tab.floating_grid.showAll();
    try std.testing.expect(tab.toggleFloatingTile(100, 30));
    try std.testing.expectEqual(help_x, tab.floating_grid.panes.items[help_idx].x);
    try std.testing.expectEqual(help_y, tab.floating_grid.panes.items[help_idx].y);
    try std.testing.expectEqual(@as(usize, 0), tab.floating_grid.panes.items[help_idx].saved_cols);
}

test "zeg server tab tab_manager Esc 隐藏焦点浮动窗格并转移焦点" {
    const alloc = std.testing.allocator;
    var tab = try Tab.init(alloc, 1, 0, "esc-hide");
    defer tab.deinit();
    const tiled = try alloc.create(TerminalPane);
    tiled.* = try TerminalPane.init(alloc, 1, 80, 22);
    try tab.newPane(tiled, null);
    tab.resize(80, 22);
    try tab.newFloatingPane(30, 8, 5, 5, 100);
    try tab.newFloatingPane(30, 8, 8, 8, 101);
    tab.floating_grid.showAll();
    tab.setActivePane(101);

    try std.testing.expect(tab.hideFocusedFloatingPane());
    try std.testing.expect(!tab.floating_grid.panes.items[tab.floating_grid.getIndexByPaneId(101).?].visible);
    try std.testing.expectEqual(@as(?u32, 100), tab.active_pane_id);

    try std.testing.expect(tab.hideFocusedFloatingPane());
    try std.testing.expect(!tab.floating_grid.panes.items[tab.floating_grid.getIndexByPaneId(100).?].visible);
    try std.testing.expectEqual(@as(?u32, 1), tab.active_pane_id);
    try std.testing.expect(!tab.hideFocusedFloatingPane());
}
