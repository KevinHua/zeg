/// Tiled pane grid — binary-space-partition layout tree.
///
/// Manages a BSP tree of panes within a tab, supporting split,
/// focus movement in four directions, close, and iteration.
const std = @import("std");
const utils = @import("utils");
const terminal_pane_mod = @import("../terminal_pane.zig");
const TerminalPane = terminal_pane_mod.TerminalPane;
const Pane = @import("../pane.zig").Pane;

/// Maximum number of panes a single tab may contain. Kept in sync with the
/// fixed-size buffer used by `collectPaneIds` (tab-close cleanup), so every
/// pane in a tab is guaranteed to fit.
pub const MAX_PANES_PER_TAB: usize = utils.consts.MAX_PANES_PER_TAB;

/// Direction for splitting.
pub const SplitDirection = enum { horizontal, vertical };

/// Focus movement direction (from thread_bus to avoid duplication).
const Direction = @import("../../thread_bus.zig").Direction;

/// A pane node in the BSP layout tree.
pub const PaneNode = struct {
    allocator: std.mem.Allocator,
    /// If not null, this is a leaf (actual pane).
    pane: ?Pane = null,
    /// If not null, this is a branch.
    left: ?*PaneNode = null,
    right: ?*PaneNode = null,
    /// Split direction (for branches).
    direction: SplitDirection = .horizontal,
    /// Split ratio (0.0 - 1.0, fraction for the first child).
    ratio: f64 = 0.5,
    /// Set size (if the user has explicitly sized this pane).
    set_size: ?usize = null,
    /// Computed layout position (set by computeLayout during resize).
    x: usize = 0,
    y: usize = 0,
    cols: usize = 0,
    rows: usize = 0,
    /// If true, skip drawing the pane frame.
    borderless: bool = false,

    /// Stacked panes — additional panes sharing this leaf position.
    /// Only `pane` is visible; stacked panes are cycled through on focus.
    stack: ?std.ArrayList(Pane) = null,
    /// 0-based creation index of the visible pane within the stack.
    /// `stack` holds the hidden panes in creation order (oldest first),
    /// so the visible pane sits at position `stack_head` and its displayed
    /// index is `stack_head + 1` (matches the order the panes were created).
    stack_head: usize = 0,

    pub fn init(allocator: std.mem.Allocator) PaneNode {
        return PaneNode{ .allocator = allocator };
    }

    pub fn deinit(self: *PaneNode) void {
        if (self.left) |left| {
            left.deinit();
            self.allocator.destroy(left);
        }
        if (self.right) |right| {
            right.deinit();
            self.allocator.destroy(right);
        }
        if (self.pane) |*p| {
            p.deinit(self.allocator);
        }
        if (self.stack) |*s| {
            for (s.items) |*sp| sp.deinit(self.allocator);
            s.deinit(self.allocator);
        }
    }

    /// True if this is a leaf node (has a pane, no children).
    pub fn isLeaf(self: *const PaneNode) bool {
        return self.pane != null;
    }

    /// Find a pane node by pane ID, depth-first.
    pub fn findById(self: *PaneNode, id: u32) ?*PaneNode {
        if (self.pane) |p| {
            if (p.id() == id) return self;
        }
        if (self.stack) |s| {
            for (s.items) |sp| {
                if (sp.id() == id) return self;
            }
        }
        if (self.left) |left| {
            if (left.findById(id)) |n| return n;
        }
        if (self.right) |right| {
            if (right.findById(id)) |n| return n;
        }
        return null;
    }

    /// Split this leaf node vertically (left/right) with a new pane.
    pub fn splitVertical(self: *PaneNode, new_pane: Pane) !void {
        var new_node = try self.allocator.create(PaneNode);
        new_node.* = PaneNode.init(self.allocator);
        new_node.pane = self.pane.?;
        new_node.ratio = 0.5;
        new_node.stack = self.stack;
        new_node.stack_head = self.stack_head;

        var new_leaf = try self.allocator.create(PaneNode);
        new_leaf.* = PaneNode.init(self.allocator);
        new_leaf.pane = new_pane;

        self.left = new_node;
        self.right = new_leaf;
        self.pane = null;
        self.stack = null;
        self.stack_head = 0;
        self.direction = .horizontal;
    }

    /// Split this leaf node horizontally (top/bottom) with a new pane.
    pub fn splitHorizontal(self: *PaneNode, new_pane: Pane) !void {
        var new_node = try self.allocator.create(PaneNode);
        new_node.* = PaneNode.init(self.allocator);
        new_node.pane = self.pane.?;
        new_node.ratio = 0.5;
        new_node.stack = self.stack;
        new_node.stack_head = self.stack_head;

        var new_leaf = try self.allocator.create(PaneNode);
        new_leaf.* = PaneNode.init(self.allocator);
        new_leaf.pane = new_pane;

        self.left = new_node;
        self.right = new_leaf;
        self.pane = null;
        self.stack = null;
        self.stack_head = 0;
        self.direction = .vertical;
    }
};

/// Tiled pane grid — root of the pane layout tree.
pub const TiledPaneGrid = struct {
    allocator: std.mem.Allocator,
    root: ?*PaneNode = null,
    focused_pane_id: ?u32 = null,
    fullscreen_pane_id: ?u32 = null,
    show_frames: bool = true,
    /// When true, frames are hidden and the layout is computed as if pane
    /// frames were off, regardless of `show_frames`. Used while pane mouse
    /// interaction is disabled; clearing it restores the user's frame
    /// preference.
    force_frames_off: bool = false,
    pane_count: usize = 0,
    /// Cached dimensions from last resizeAll call (used by ScreenThread
    /// to detect stale tabs on tab switch).
    cols: usize = 0,
    rows: usize = 0,

    pub fn init(allocator: std.mem.Allocator) TiledPaneGrid {
        return TiledPaneGrid{ .allocator = allocator };
    }

    pub fn deinit(self: *TiledPaneGrid) void {
        if (self.root) |root| {
            root.deinit();
            self.allocator.destroy(root);
        }
    }

    /// Create a new pane in the grid.
    /// First pane becomes root; subsequent panes split the focused pane.
    /// `split_dir` optionally specifies the split direction:
    ///   - `.horizontal` → panes side by side (vertical split line)
    ///   - `.vertical`   → panes stacked (horizontal split line)
    ///   - `null`        → use previous behavior (vertical split line / side by side)
    pub fn newPane(self: *TiledPaneGrid, pane: Pane, split_dir: ?SplitDirection) !void {
        if (self.root == null) {
            var node = try self.allocator.create(PaneNode);
            node.* = PaneNode.init(self.allocator);
            node.pane = pane;
            self.root = node;
            self.focused_pane_id = pane.id();
            self.pane_count = 1;
            return;
        }

        // Split the currently focused pane
        const focus_id = self.focused_pane_id orelse return;
        const target = self.root.?.findById(focus_id) orelse return;
        const dir = split_dir orelse .horizontal;
        switch (dir) {
            .horizontal => try target.splitVertical(pane),
            .vertical => try target.splitHorizontal(pane),
        }
        self.focused_pane_id = pane.id();
        self.pane_count += 1;
    }

    /// Add a new pane stacked on top of the currently focused pane.
    /// The new pane becomes visible; the previously visible one moves
    /// into the stack. All stacked panes share the same BSP position.
    pub fn newStackedPane(self: *TiledPaneGrid, pane: Pane) !void {
        if (self.root == null) {
            // No root yet — behave like newPane
            var node = try self.allocator.create(PaneNode);
            node.* = PaneNode.init(self.allocator);
            node.pane = pane;
            self.root = node;
            self.focused_pane_id = pane.id();
            self.pane_count = 1;
            return;
        }

        const focus_id = self.focused_pane_id orelse {
            // No focus — add as root
            var node = try self.allocator.create(PaneNode);
            node.* = PaneNode.init(self.allocator);
            node.pane = pane;
            self.root = node;
            self.focused_pane_id = pane.id();
            self.pane_count = 1;
            return;
        };

        try self.newStackedPaneAt(focus_id, pane);
    }

    /// Stack `pane` on the node containing `target_id`, even when that node is
    /// not currently focused. Used by role-targeted file-open requests
    /// (`role="editor"`).
    pub fn newStackedPaneAt(self: *TiledPaneGrid, target_id: u32, pane: Pane) !void {
        if (self.root == null) {
            var node = try self.allocator.create(PaneNode);
            node.* = PaneNode.init(self.allocator);
            node.pane = pane;
            self.root = node;
            self.focused_pane_id = pane.id();
            self.pane_count = 1;
            return;
        }

        const target = self.root.?.findById(target_id) orelse return error.PaneNotFound;

        // Init stack if needed
        if (target.stack == null) {
            target.stack = std.ArrayList(Pane).empty;
        }

        // Move the current visible pane into the stack, then make the new
        // pane visible. Keep `stack` ordered by creation order: the old
        // visible pane is inserted at its creation index (`stack_head`),
        // and the new pane is the newest (creation index = stack length).
        const old_visible = target.pane.?;
        try target.stack.?.insert(target.allocator, target.stack_head, old_visible);
        target.pane = pane;
        target.stack_head = target.stack.?.items.len;
        self.focused_pane_id = pane.id();
        self.pane_count += 1;
    }

    /// Close a pane by ID — removes it from the BSP tree and promotes
    /// the sibling pane to take its place. Handles stacked panes:
    /// if the pane has stacked alternatives, promotes the next one.
    pub fn closePane(self: *TiledPaneGrid, id: u32) void {
        if (self.root == null) return;
        // Closing a node promotes its sibling into the freed rectangle. The
        // surviving panes must be re-laid out immediately so the next render
        // covers the closed pane's cells (otherwise it stays visible until the
        // terminal is resized).
        defer self.resizeAll(self.cols, self.rows);

        // Find the node containing this pane
        const node = self.root.?.findById(id) orelse return;

        // --- Handle stacked pane close ---
        if (node.stack) |*s| {
            if (s.items.len > 0) {
                // Closing the visible pane — promote from stack
                if (node.pane) |*p| {
                    if (p.id() == id) {
                        p.deinit(self.allocator);
                        node.pane = s.orderedRemove(0);
                        node.stack_head = 0; // promoted pane is new head
                        self.focused_pane_id = node.pane.?.id();
                        self.pane_count -= 1;
                        return;
                    }
                }
                // Closing a hidden stacked pane — remove from stack
                var ci: usize = 0;
                while (ci < s.items.len) {
                    if (s.items[ci].id() == id) {
                        (&s.items[ci]).deinit(self.allocator);
                        // orderedRemove keeps the remaining hidden panes in
                        // creation order (swapRemove would scramble them).
                        _ = s.orderedRemove(ci);
                        // A pane created before the visible one shifts the
                        // visible pane's creation index down by one.
                        if (ci < node.stack_head) {
                            node.stack_head -= 1;
                        }
                        self.pane_count -= 1;
                        return;
                    }
                    ci += 1;
                }
            }
        }

        // --- BSP tree close (no stack or empty stack) ---
        if (self.pane_count <= 1) return;

        // Root is the only node — don't close the last pane
        if (self.root.?.pane) |p| {
            if (p.id() == id) return;
        }

        // Find parent of the target pane
        const parent = findParentOfPane(self.root.?, id) orelse return;
        const target_is_left = childContains(parent.left, id);

        // The sibling survives and gets promoted
        const maybe_target = if (target_is_left) parent.left else parent.right;
        const maybe_survivor = if (target_is_left) parent.right else parent.left;

        const survivor = maybe_survivor orelse return;
        const target_node = maybe_target orelse return;

        // Free the target subtree
        target_node.deinit();
        self.allocator.destroy(target_node);

        // Promote the survivor's content into the parent slot
        if (survivor.pane) |pane| {
            parent.pane = pane;
            survivor.pane = null;
            parent.left = null;
            parent.right = null;
        } else {
            // Survivor is a branch — promote its children
            parent.left = survivor.left;
            parent.right = survivor.right;
            parent.direction = survivor.direction;
            parent.ratio = survivor.ratio;
            survivor.left = null;
            survivor.right = null;
        }
        self.allocator.destroy(survivor);

        self.pane_count -= 1;

        // Update focused pane to the survivor
        if (parent.pane) |pane| {
            self.focused_pane_id = pane.id();
        } else if (parent.left) |left| {
            self.focused_pane_id = findFirstLeaf(left);
        }
    }

    /// Move focus in a direction using BSP tree walk.
    /// If no directional neighbor exists, falls back to cyclic focus.
    /// Remove a pane from the tree without freeing it — returns the Pane.
    /// Used by break_pane operations. Caller owns the returned Pane.
    pub fn removePane(self: *TiledPaneGrid, id: u32) ?Pane {
        if (self.root == null or self.pane_count <= 1) return null;

        // Root is the only node — don't remove the last pane
        if (self.root.?.pane) |p| {
            if (p.id() == id) return null;
        }

        const parent = findParentOfPane(self.root.?, id) orelse return null;
        const target_is_left = childContains(parent.left, id);

        const maybe_target = if (target_is_left) parent.left else parent.right;
        const maybe_survivor = if (target_is_left) parent.right else parent.left;

        const target_node = maybe_target orelse return null;
        const survivor = maybe_survivor orelse return null;

        // Extract the pane from the target node (don't deinit it)
        const extracted = target_node.pane orelse return null;
        target_node.pane = null;
        target_node.deinit();
        self.allocator.destroy(target_node);

        // Promote the survivor's content into the parent slot
        if (survivor.pane) |pane| {
            parent.pane = pane;
            survivor.pane = null;
            parent.left = null;
            parent.right = null;
        } else {
            parent.left = survivor.left;
            parent.right = survivor.right;
            parent.direction = survivor.direction;
            parent.ratio = survivor.ratio;
            survivor.left = null;
            survivor.right = null;
        }
        self.allocator.destroy(survivor);

        self.pane_count -= 1;

        // Update focused pane to the survivor
        if (parent.pane) |pane| {
            self.focused_pane_id = pane.id();
        } else if (parent.left) |left| {
            self.focused_pane_id = findFirstLeaf(left);
        }

        return extracted;
    }

    pub fn moveFocus(self: *TiledPaneGrid, direction: Direction) void {
        const focused = self.focused_pane_id orelse return;

        // Left/right are spatial: move to the pane physically in that
        // direction. Only when the focused pane sits at the head/tail of the
        // layout (no neighbour in that direction) do we fall back to stepping
        // through the stack to the next pane in order, so h/l never get stuck
        // cycling a stack while a real neighbour exists.
        if (direction == .left or direction == .right) {
            if (findDirectionalNeighbor(self.root, focused, direction)) |id| {
                self.focused_pane_id = id;
                return;
            }
            if (self.isInStack(focused)) {
                if (direction == .left) {
                    _ = self.focusPreviousInStack();
                } else {
                    _ = self.focusNextInStack();
                }
            }
            return;
        }

        // Up/down step through the stack first (j/k cycle the stack), falling
        // through to a spatial neighbour at the stack boundary.
        if (self.isInStack(focused)) {
            if (direction == .up) {
                if (self.focusPreviousInStack()) return;
            } else if (direction == .down) {
                if (self.focusNextInStack()) return;
            }
        }

        // Try directional neighbor via BSP tree walk
        const neighbor = findDirectionalNeighbor(self.root, focused, direction);
        if (neighbor) |id| {
            self.focused_pane_id = id;
            return;
        }
    }

    /// Move focus directionally only — no cyclic fallback.
    /// Returns the new focused pane ID, or null if at the edge of the tab.
    pub fn tryMoveFocusDirectional(self: *TiledPaneGrid, direction: Direction) ?u32 {
        const focused = self.focused_pane_id orelse return null;
        const neighbor = findDirectionalNeighbor(self.root, focused, direction);
        if (neighbor) |id| {
            self.focused_pane_id = id;
            return id;
        }
        return null;
    }

    /// Check if the given pane_id belongs to a stacked pane group.
    fn isInStack(self: *TiledPaneGrid, pane_id: u32) bool {
        const r = self.root orelse return false;
        const node = r.findById(pane_id) orelse return false;
        if (node.stack) |*s| return s.items.len > 0;
        return false;
    }

    /// True when `pane_id` is the currently visible pane of its stack node
    /// (or the node holds a single, un-stacked pane). Hidden stacked panes
    /// must not be rendered — they share the node's rect and would otherwise
    /// overdraw the visible pane's title and content.
    pub fn isVisiblePane(self: *TiledPaneGrid, pane_id: u32) bool {
        const r = self.root orelse return true;
        const node = r.findById(pane_id) orelse return true;
        if (node.pane) |p| return p.id() == pane_id;
        return false;
    }

    /// Ensure the focused pane ID matches the visible pane in its node.
    /// For stacked panes, this swaps the target pane from the stack into
    /// the visible slot and moves the previously visible pane into the stack.
    fn ensureFocusSync(self: *TiledPaneGrid) void {
        const id = self.focused_pane_id orelse return;
        const r = self.root orelse return;
        const node = r.findById(id) orelse return;

        // Already the visible pane — nothing to do
        if (node.pane) |p| {
            if (p.id() == id) return;
        }

        // Find the pane in the stack, make it visible and keep `stack` in
        // creation order (a plain swap would scramble it).
        if (node.stack) |*s| {
            for (s.items, 0..) |*sp, si| {
                if (sp.id() == id) {
                    const old_head = node.stack_head;
                    // Full creation position of the promoted pane.
                    const visible_pos = if (si < old_head) si else si + 1;
                    const old_visible = node.pane.?;
                    const target = s.orderedRemove(si);
                    node.pane = target;
                    // Insert the demoted pane back at its creation position
                    // among the remaining hidden panes.
                    const insert_at = if (visible_pos < old_head) old_head - 1 else old_head;
                    s.insert(node.allocator, insert_at, old_visible) catch {
                        // Extremely unlikely (OOM): fall back to appending so
                        // the pane is not lost from the stack.
                        s.append(node.allocator, old_visible) catch {};
                    };
                    node.stack_head = visible_pos;
                    return;
                }
            }
        }
    }

    /// Public repair hook: when `focused_pane_id` points at a hidden stacked
    /// sibling, promote it into the visible slot (keeping creation order).
    /// Used by `Tab.syncActivePane`/fullscreen toggles so focus and the host
    /// cursor can never be parked on a pane that is not on screen.
    pub fn ensureFocusedPaneVisible(self: *TiledPaneGrid) void {
        self.ensureFocusSync();
    }

    /// Focus the next pane (wrapping).
    pub fn focusNext(self: *TiledPaneGrid) void {
        var ids: [MAX_PANES_PER_TAB]u32 = undefined;
        const count = self.collectPaneIds(&ids);
        if (count == 0) return;
        const slice = ids[0..count];
        const focused = self.focused_pane_id orelse {
            self.focused_pane_id = slice[0];
            self.ensureFocusSync();
            return;
        };
        for (slice, 0..) |id, i| {
            if (id == focused) {
                self.focused_pane_id = slice[(i + 1) % slice.len];
                self.ensureFocusSync();
                return;
            }
        }
        self.focused_pane_id = slice[0];
        self.ensureFocusSync();
    }

    /// Focus the next pane:
    /// - A stacked group is walked internally in creation order (first ->
    ///   second -> ... -> last) without wrapping;
    /// - From the stack's LAST member, move to the next visible leaf (normal
    ///   pane or the first pane of the next stack), wrapping at the tab end.
    /// Entering a stack always starts at its first (creation-order) pane.
    pub fn focusNextVisiblePane(self: *TiledPaneGrid) void {
        // Step within the current stack first. At its last member this
        // returns false and we fall through to the next leaf.
        if (self.focused_pane_id) |focused| {
            if (self.isInStack(focused)) {
                if (self.focusNextInStackById(focused)) return;
            }
        }

        var rects: [MAX_PANES_PER_TAB]PaneRect = undefined;
        const rect_count = self.collectPaneRects(&rects);
        var ids: [MAX_PANES_PER_TAB]u32 = undefined;
        var n: usize = 0;
        for (rects[0..rect_count]) |rect| {
            const id = rect.pane.id();
            if (!self.isVisiblePane(id)) continue;
            if (n < ids.len) {
                ids[n] = id;
                n += 1;
            }
        }
        if (n == 0) return;
        var next_id = ids[0];
        if (self.focused_pane_id) |focused| {
            for (ids[0..n], 0..) |id, i| {
                if (id == focused) {
                    next_id = ids[(i + 1) % n];
                    break;
                }
            }
        }
        self.focusFirstInStack(next_id);
    }

    /// Make `pane_id`'s leaf focused. If that leaf has a stack, make its first
    /// (creation-order index 0) pane visible and focus it; otherwise just
    /// focus the pane.
    pub fn focusFirstInStack(self: *TiledPaneGrid, pane_id: u32) void {
        const root = self.root orelse {
            self.focused_pane_id = pane_id;
            return;
        };
        const node = root.findById(pane_id) orelse {
            self.focused_pane_id = pane_id;
            return;
        };
        const stack = if (node.stack) |*s| s else {
            self.focused_pane_id = pane_id;
            return;
        };
        if (stack.items.len == 0 or node.stack_head == 0) {
            self.focused_pane_id = node.pane.?.id();
            return;
        }
        // The visible pane sits at creation index `stack_head`; make
        // creation index 0 (`stack[0]`) visible and move the old visible pane
        // into its slot so creation order is preserved.
        const first = stack.orderedRemove(0);
        stack.insert(self.allocator, node.stack_head - 1, node.pane.?) catch {
            stack.insert(self.allocator, 0, first) catch {};
            self.focused_pane_id = node.pane.?.id();
            return;
        };
        node.pane = first;
        node.stack_head = 0;
        self.focused_pane_id = first.id();
    }

    /// Focus the previous pane (wrapping).
    pub fn focusPrevious(self: *TiledPaneGrid) void {
        var ids: [MAX_PANES_PER_TAB]u32 = undefined;
        const count = self.collectPaneIds(&ids);
        if (count == 0) return;
        const slice = ids[0..count];
        const focused = self.focused_pane_id orelse {
            self.focused_pane_id = slice[0];
            self.ensureFocusSync();
            return;
        };
        for (slice, 0..) |id, i| {
            if (id == focused) {
                self.focused_pane_id = slice[(i + count - 1) % count];
                self.ensureFocusSync();
                return;
            }
        }
        self.focused_pane_id = slice[0];
        self.ensureFocusSync();
    }

    /// Move focus to the next pane within the current stack (if any).
    /// Linear (non-wrapping): returns false at the last stacked pane
    /// so the caller can fall through to neighbor navigation.
    pub fn focusNextInStack(self: *TiledPaneGrid) bool {
        const focused = self.focused_pane_id orelse return false;
        return self.focusNextInStackById(focused);
    }

    /// Move focus to the next pane within the stack containing the given pane_id.
    /// Linear (non-wrapping): returns false at the last stacked pane.
    pub fn focusNextInStackById(self: *TiledPaneGrid, pane_id: u32) bool {
        const r = self.root orelse return false;
        const node = r.findById(pane_id) orelse return false;
        if (node.stack) |*s| {
            if (s.items.len == 0) return false;
            // stack_head = number of items consumed from the front.
            // Visible pane is at position stack_head. Remaining items
            // are at stack[stack_head..]. At boundary, all consumed.
            if (node.stack_head >= s.items.len) return false;
            const old_visible = node.pane.?;
            const next = s.items[node.stack_head];
            s.items[node.stack_head] = old_visible;
            node.pane = next;
            node.stack_head += 1;
            self.focused_pane_id = node.pane.?.id();
            return true;
        }
        return false;
    }

    /// Move focus to the previous pane within the current stack (if any).
    /// Linear (non-wrapping): returns false at the first stacked pane.
    pub fn focusPreviousInStack(self: *TiledPaneGrid) bool {
        const focused = self.focused_pane_id orelse return false;
        return self.focusPreviousInStackById(focused);
    }

    /// Move focus to the previous pane within the stack containing the given pane_id.
    /// Linear (non-wrapping): returns false at the first stacked pane.
    pub fn focusPreviousInStackById(self: *TiledPaneGrid, pane_id: u32) bool {
        const r = self.root orelse return false;
        const node = r.findById(pane_id) orelse return false;
        if (node.stack) |*s| {
            // stack_head = 0 means the visible pane is the first
            // (no previous consumed items in the stack).
            if (node.stack_head == 0) return false;
            const old_visible = node.pane.?;
            const prev_idx = node.stack_head - 1;
            const prev = s.items[prev_idx];
            s.items[prev_idx] = old_visible;
            node.pane = prev;
            node.stack_head = prev_idx;
            self.focused_pane_id = node.pane.?.id();
            return true;
        }
        return false;
    }

    /// Cycle focus through the stack containing `pane_id`, wrapping around.
    ///
    /// Unlike the linear `focusNextInStackById` / `focusPreviousInStackById`
    /// (which stop at the first/last stacked pane so keyboard navigation can
    /// fall through to the spatial neighbour), this always advances and loops
    /// back to the other end. It is used by mouse clicks on the stacked pane
    /// title bar so the user can traverse the stack back and forth.
    ///
    /// `forward` — true cycles to the next pane, false to the previous one.
    /// Returns false when the pane is not part of a multi-pane stack.
    pub fn cycleStackById(self: *TiledPaneGrid, pane_id: u32, forward: bool) bool {
        const r = self.root orelse return false;
        const node = r.findById(pane_id) orelse return false;
        const s = node.stack orelse return false;
        const len = s.items.len;
        if (len == 0) return false;
        const old_visible = node.pane orelse return false;

        if (forward) {
            if (node.stack_head >= len) {
                // At the tail: rotate the stack left so the first pane becomes
                // visible again and the previously visible pane moves to the end.
                const new_visible = s.items[0];
                var i: usize = 0;
                while (i + 1 < len) : (i += 1) s.items[i] = s.items[i + 1];
                s.items[len - 1] = old_visible;
                node.pane = new_visible;
                node.stack_head = 0;
            } else {
                const new_visible = s.items[node.stack_head];
                s.items[node.stack_head] = old_visible;
                node.pane = new_visible;
                node.stack_head += 1;
            }
        } else {
            if (node.stack_head == 0) {
                // At the head: rotate the stack right so the last pane becomes
                // visible and the previously visible pane moves to the front.
                const new_visible = s.items[len - 1];
                var i: usize = len - 1;
                while (i > 0) : (i -= 1) s.items[i] = s.items[i - 1];
                s.items[0] = old_visible;
                node.pane = new_visible;
                node.stack_head = len;
            } else {
                const prev_idx = node.stack_head - 1;
                const new_visible = s.items[prev_idx];
                s.items[prev_idx] = old_visible;
                node.pane = new_visible;
                node.stack_head = prev_idx;
            }
        }

        self.focused_pane_id = node.pane.?.id();
        return true;
    }

    /// Titles of every pane in the stack that contains `pane_id`, in creation
    /// order (the order the panes were stacked), plus the 0-based index of the
    /// visible pane. `buf` must hold at least `totalPaneCount` entries.
    /// Returns null when the pane is not part of a stack with siblings.
    pub const StackTitles = struct { count: usize, focused: usize };

    pub fn getStackTitles(self: *TiledPaneGrid, pane_id: u32, buf: [][]const u8) ?StackTitles {
        const r = self.root orelse return null;
        const node = r.findById(pane_id) orelse return null;
        const s = node.stack orelse return null;
        if (s.items.len == 0) return null;
        const visible = node.pane orelse return null;
        if (buf.len < s.items.len + 1) return null;

        // Creation order: hidden panes before the visible one, then the
        // visible pane, then the hidden panes after it (see `getStackInfo`).
        const head = @min(node.stack_head, s.items.len);
        var n: usize = 0;
        for (s.items[0..head]) |sp| {
            buf[n] = stackPaneTitle(sp);
            n += 1;
        }
        buf[n] = stackPaneTitle(visible);
        n += 1;
        for (s.items[head..]) |sp| {
            buf[n] = stackPaneTitle(sp);
            n += 1;
        }
        return .{ .count = n, .focused = head };
    }

    /// Focus the stack pane at 0-based creation index `target` (used by clicks
    /// on a stacked pane's tab bar). Returns false when nothing changed.
    pub fn focusStackIndex(self: *TiledPaneGrid, pane_id: u32, target: usize) bool {
        const info = self.getStackInfo(pane_id) orelse return false;
        if (target >= info.total) return false;
        const current = info.index - 1;
        if (current == target) return false;
        const forward = target > current;
        var steps: usize = if (forward) target - current else current - target;
        while (steps > 0) : (steps -= 1) {
            if (!self.cycleStackById(pane_id, forward)) return false;
        }
        return true;
    }

    /// Title shown for a pane inside a stacked title bar.
    fn stackPaneTitle(p: Pane) []const u8 {
        return switch (p) {
            .terminal => |tp| if (tp.title.len > 0) tp.title else "zeg",
            .plugin => |pp| if (pp.pane_title.len > 0) pp.pane_title else "plugin",
        };
    }

    /// Get stack position info for a pane: (1-based creation index, total count).
    /// The index follows the order the panes were created/stacked, so the
    /// most recently added pane reads N/N. Returns null if the pane has no
    /// stacked siblings.
    pub fn getStackInfo(self: *TiledPaneGrid, pane_id: u32) ?struct { index: usize, total: usize } {
        const r = self.root orelse return null;
        const node = r.findById(pane_id) orelse return null;
        const s = node.stack orelse return null;
        if (s.items.len == 0) return null;
        const total = 1 + s.items.len;
        if (node.pane) |p| {
            if (p.id() == pane_id) return .{ .index = node.stack_head + 1, .total = total };
        }
        // The visible pane occupies one slot in the creation order, so hidden
        // panes at/after its position are shifted by one.
        for (s.items, 0..) |sp, i| {
            if (sp.id() == pane_id) {
                const pos = if (i < node.stack_head) i else i + 1;
                return .{ .index = pos + 1, .total = total };
            }
        }
        return null;
    }

    /// Get a terminal pane by ID (returns null for plugin panes).
    pub fn getPane(self: *TiledPaneGrid, id: u32) ?*TerminalPane {
        const r = self.root orelse return null;
        const node = r.findById(id) orelse return null;

        // Check visible pane
        if (node.pane) |p| {
            if (p.id() == id) {
                return switch (p) {
                    .terminal => |tp| tp,
                    .plugin => null,
                };
            }
        }

        // Check stacked panes
        if (node.stack) |s| {
            for (s.items) |sp| {
                if (sp.id() == id) {
                    return switch (sp) {
                        .terminal => |tp| tp,
                        .plugin => null,
                    };
                }
            }
        }

        return null;
    }

    /// Get any pane by ID (terminal or plugin).
    pub fn getPaneAny(self: *TiledPaneGrid, id: u32) ?Pane {
        const r = self.root orelse return null;
        const node = r.findById(id) orelse return null;

        // Check visible pane
        if (node.pane) |p| {
            if (p.id() == id) return node.pane;
        }

        // Check stacked panes
        if (node.stack) |s| {
            for (s.items) |sp| {
                if (sp.id() == id) return sp;
            }
        }

        return null;
    }

    /// Check whether a pane with the given ID exists in this grid.
    pub fn containsPane(self: *TiledPaneGrid, id: u32) bool {
        const r = self.root orelse return false;
        return r.findById(id) != null;
    }

    // -----------------------------------------------------------------------
    // Internal helpers
    // -----------------------------------------------------------------------

    /// Replace the whole pane tree (used when applying a layout file).
    ///
    /// Takes ownership of `root` (it must be allocated with this grid's
    /// allocator) and frees every pane of the previous tree. The first leaf in
    /// pre-order becomes the focused pane, matching zeg's behaviour for
    /// layout files without `focus=true` panes.
    pub fn adoptTree(self: *TiledPaneGrid, root: *PaneNode) void {
        if (self.root) |old| {
            old.deinit();
            self.allocator.destroy(old);
        }
        self.root = root;
        self.pane_count = countTreePanes(root);
        self.fullscreen_pane_id = null;
        self.focused_pane_id = firstTreePaneId(root);
        // Compute the geometry right away: the cached size is still valid but
        // `resizeActiveTabIfNeeded` only resizes when that size changes, so
        // otherwise the new panes would keep a 0x0 rect until the next resize.
        if (self.cols > 0 and self.rows > 0) {
            const frame_adj: usize = if (self.framesVisible()) 2 else 0;
            computeLayout(root, 0, 0, self.cols, self.rows, frame_adj);
        }
    }

    /// Resize all panes: recompute BSP layout and resize each leaf pane.
    pub fn resizeAll(self: *TiledPaneGrid, cols: usize, rows: usize) void {
        self.cols = cols;
        self.rows = rows;
        if (self.root) |root| {
            const frame_adj: usize = if (self.framesVisible()) 2 else 0;
            computeLayout(root, 0, 0, cols, rows, frame_adj);
        }
    }

    /// A leaf pane rectangle with its computed position and size.
    pub const PaneRect = struct {
        pane: Pane,
        x: usize,
        y: usize,
        cols: usize,
        rows: usize,
        borderless: bool = false,
    };

    /// Collect all leaf pane rectangles into a buffer.
    /// Returns the number of panes written.
    pub fn collectPaneRects(self: *TiledPaneGrid, buf: []PaneRect) usize {
        const root = self.root orelse return 0;
        var count: usize = 0;
        collectLeafRects(root, buf, &count);
        return count;
    }

    /// Swap the root split direction (horizontal ↔ vertical).
    /// Has no effect if there's only one pane (no split).
    pub fn swapRootDirection(self: *TiledPaneGrid) void {
        if (self.root) |root| {
            if (root.left == null or root.right == null) return;
            root.direction = if (root.direction == .horizontal) .vertical else .horizontal;
        }
    }

    /// Resize the focused pane in a direction, adjusting the BSP split ratio.
    /// Moves the split boundary by `amount` (0.0–1.0, default 0.05).
    pub fn resizeFocusedPane(self: *TiledPaneGrid, direction: Direction, amount: f64) void {
        const focused = self.focused_pane_id orelse return;
        const r = self.root orelse return;

        var parents: [MAX_PANES_PER_TAB]*PaneNode = undefined;
        var is_left_side: [MAX_PANES_PER_TAB]bool = undefined;
        var depth: usize = 0;

        if (!buildPath(r, focused, &parents, &is_left_side, &depth)) return;

        const axis_horizontal = switch (direction) {
            .left, .right => true,
            .up, .down => false,
            .stacked => false,
        };

        // Walk up the ancestor chain to find the matching split boundary
        var level: usize = depth;
        while (level > 0) {
            level -= 1;
            const branch = parents[level];
            if (axis_horizontal and branch.direction != .horizontal) continue;
            if (!axis_horizontal and branch.direction != .vertical) continue;

            const pane_on_left = is_left_side[level];
            const adjustment = switch (direction) {
                .left => if (pane_on_left) amount else -amount,
                .right => if (pane_on_left) -amount else amount,
                .up => if (pane_on_left) amount else -amount,
                .down => if (pane_on_left) -amount else amount,
                .stacked => amount,
            };
            branch.ratio = @max(0.1, @min(0.9, branch.ratio + adjustment));
            return;
        }
    }

    /// Undirected resize: increase or decrease the focused pane by adjusting
    /// the nearest parent BSP split ratio (regardless of axis).
    pub fn resizeFocusedPaneAll(self: *TiledPaneGrid, resize_type: ResizeType, amount: f64) void {
        const focused = self.focused_pane_id orelse return;
        const r = self.root orelse return;

        var parents: [MAX_PANES_PER_TAB]*PaneNode = undefined;
        var is_left_side: [MAX_PANES_PER_TAB]bool = undefined;
        var depth: usize = 0;

        if (!buildPath(r, focused, &parents, &is_left_side, &depth)) return;
        if (depth == 0) return;

        // Use the immediate parent's split — regardless of axis.
        const branch = parents[depth - 1];
        const pane_on_left = is_left_side[depth - 1];
        const adjustment = switch (resize_type) {
            .increase => if (pane_on_left) amount else -amount,
            .decrease => if (pane_on_left) -amount else amount,
        };
        branch.ratio = @max(0.1, @min(0.9, branch.ratio + adjustment));
    }

    pub const ResizeType = enum { increase, decrease };

    /// Resize a specific pane by a signed mouse delta in cells.
    /// horizontal_delta: positive = pane grows right, negative = shrinks from right
    /// vertical_delta: positive = pane grows down, negative = shrinks from bottom
    /// total_cols/rows: display area dimensions, used to convert cells to ratio.
    pub fn resizePaneByMouseDelta(
        self: *TiledPaneGrid,
        pane_id: u32,
        horizontal_delta: i64,
        vertical_delta: i64,
        total_cols: usize,
        total_rows: usize,
    ) void {
        const r = self.root orelse return;

        var parents: [MAX_PANES_PER_TAB]*PaneNode = undefined;
        var is_left_side: [MAX_PANES_PER_TAB]bool = undefined;
        var depth: usize = 0;

        if (!buildPath(r, pane_id, &parents, &is_left_side, &depth)) return;

        if (horizontal_delta != 0) {
            const ratio_delta = @as(f64, @floatFromInt(horizontal_delta)) / @as(f64, @floatFromInt(@max(total_cols, 1)));
            adjustSplitRatio(&parents, &is_left_side, depth, .horizontal, ratio_delta);
        }

        if (vertical_delta != 0) {
            const ratio_delta = @as(f64, @floatFromInt(vertical_delta)) / @as(f64, @floatFromInt(@max(total_rows, 1)));
            adjustSplitRatio(&parents, &is_left_side, depth, .vertical, ratio_delta);
        }
    }

    /// Whether pane frames are actually drawn (user preference minus the
    /// temporary mouse-mode override).
    pub fn framesVisible(self: *const TiledPaneGrid) bool {
        return self.show_frames and !self.force_frames_off;
    }

    /// Toggle the user's pane frame preference.
    pub fn toggleFrames(self: *TiledPaneGrid) void {
        self.show_frames = !self.show_frames;
    }

    /// Set borderless state for a specific pane.
    pub fn setPaneBorderless(self: *TiledPaneGrid, pane_id: u32, borderless: bool) void {
        const r = self.root orelse return;
        const node = r.findById(pane_id) orelse return;
        node.borderless = borderless;
    }

    /// Toggle borderless state for the focused pane.
    pub fn togglePaneBorderless(self: *TiledPaneGrid, pane_id: u32) void {
        const r = self.root orelse return;
        const node = r.findById(pane_id) orelse return;
        node.borderless = !node.borderless;
    }

    /// Toggle fullscreen mode for the focused pane.
    /// When fullscreen, only the focused pane is visible at full size.
    pub fn toggleFullscreen(self: *TiledPaneGrid, term_cols: usize, content_rows: usize) void {
        const focused = self.focused_pane_id orelse return;
        if (self.fullscreen_pane_id) |fs_id| {
            if (fs_id == focused) {
                self.fullscreen_pane_id = null;
            } else {
                self.fullscreen_pane_id = focused;
            }
        } else {
            self.fullscreen_pane_id = focused;
        }

        // Fullscreen changes the pane's *content* area, not its BSP rect.
        // Restore all grids to the BSP layout first (this also reverts the
        // previously fullscreen pane when switching), then expand the new
        // fullscreen pane's grid. Without this, the PTY is resized while the
        // grid keeps the old width and every emitted line wraps.
        self.resizeAll(term_cols, content_rows);
        if (self.fullscreen_pane_id) |fs_id| {
            const node = self.root.?.findById(fs_id) orelse {
                self.fullscreen_pane_id = null;
                return;
            };
            const has_frame = self.framesVisible() and !node.borderless;
            const adj: usize = if (has_frame) 2 else 0;
            const cols = if (term_cols > adj) term_cols - adj else 1;
            const rows = if (content_rows > adj) content_rows - adj else 1;
            if (node.pane) |p| p.resize(cols, rows);
            if (node.stack) |s| {
                for (s.items) |sp| sp.resize(cols, rows);
            }
        }
    }

    /// Exit fullscreen mode.
    pub fn exitFullscreen(self: *TiledPaneGrid) void {
        self.fullscreen_pane_id = null;
    }

    /// Move the focused pane in a direction, swapping positions
    /// with the neighboring pane.
    pub fn movePane(self: *TiledPaneGrid, direction: Direction) void {
        const focused = self.focused_pane_id orelse return;
        const r = self.root orelse return;

        const neighbor_id = findDirectionalNeighbor(r, focused, direction) orelse return;
        swapPaneNodes(r, focused, neighbor_id);
    }

    /// Collect every pane ID in this grid (including hidden stacked panes)
    /// into `buf`. Returns the number written.
    pub fn collectPaneIds(self: *TiledPaneGrid, buf: *[MAX_PANES_PER_TAB]u32) usize {
        const root = self.root orelse return 0;
        var count: usize = 0;
        collectIdsRecursive(root, buf, &count);
        return count;
    }

    /// Collect serialized pane data from the BSP tree for session save.
    pub fn collectSessionPanes(
        self: *TiledPaneGrid,
        allocator: std.mem.Allocator,
        panes: *std.ArrayList(utils.session_serialization.SerializedPane),
    ) !void {
        const root = self.root orelse return;
        try collectSerializedRecursive(root, allocator, panes);
    }
};

// ===========================================================================
// BSP tree helper functions (file-scoped, operate on PaneNode)
// ===========================================================================

/// Collect all pane IDs recursively.
fn collectIdsRecursive(node: *const PaneNode, ids: *[MAX_PANES_PER_TAB]u32, count: *usize) void {
    if (node.pane) |p| {
        if (count.* < MAX_PANES_PER_TAB) {
            ids[count.*] = p.id();
            count.* += 1;
        }
        // Also include IDs from stacked panes
        if (node.stack) |s| {
            for (s.items) |sp| {
                if (count.* < MAX_PANES_PER_TAB) {
                    ids[count.*] = sp.id();
                    count.* += 1;
                }
            }
        }
        return;
    }
    if (node.left) |left| collectIdsRecursive(left, ids, count);
    if (node.right) |right| collectIdsRecursive(right, ids, count);
}

/// Serialize one pane (visible or hidden) with the given geometry.
fn serializePaneValue(
    allocator: std.mem.Allocator,
    p: Pane,
    x: usize,
    y: usize,
    rows: usize,
    cols: usize,
    stack: []const utils.session_serialization.SerializedPane,
    stack_head: u32,
) !utils.session_serialization.SerializedPane {
    return switch (p) {
        .terminal => |tp| .{
            .id = .{ .terminal = tp.id },
            .x = x,
            .y = y,
            .rows = rows,
            .cols = cols,
            .pid = if (tp.pid > 0) tp.pid else null,
            .title = if (tp.title.len > 0) try allocator.dupe(u8, tp.title) else "",
            .scrollback = tp.grid.getResurrectText(allocator, utils.session_serialization.MAX_SCROLLBACK_LINES) catch null,
            .stack = stack,
            .stack_head = stack_head,
        },
        .plugin => |pp| .{
            .id = .{ .plugin = pp.id() },
            .x = x,
            .y = y,
            .rows = rows,
            .cols = cols,
            .pid = if (pp.pid > 0) pp.pid else null,
            .title = if (pp.pane_title.len > 0) try allocator.dupe(u8, pp.pane_title) else "",
            .is_plugin = true,
            .stack = stack,
            .stack_head = stack_head,
        },
    };
}

/// Collect serialized pane data recursively from the BSP tree.
fn collectSerializedRecursive(
    node: *const PaneNode,
    allocator: std.mem.Allocator,
    panes: *std.ArrayList(utils.session_serialization.SerializedPane),
) !void {
    if (node.pane) |p| {
        // Serialize the hidden stacked panes so resurrection can rebuild the
        // stack instead of dropping everything but the visible pane.
        var hidden: []utils.session_serialization.SerializedPane = &.{};
        var stack_head: u32 = 0;
        if (node.stack) |s| {
            if (s.items.len > 0) {
                const list = try allocator.alloc(utils.session_serialization.SerializedPane, s.items.len);
                for (s.items, 0..) |sp, i| {
                    list[i] = try serializePaneValue(allocator, sp, node.x, node.y, node.rows, node.cols, &.{}, 0);
                }
                hidden = list;
                stack_head = @intCast(node.stack_head);
            }
        }
        try panes.append(allocator, try serializePaneValue(allocator, p, node.x, node.y, node.rows, node.cols, hidden, stack_head));
        return;
    }
    if (node.left) |left| try collectSerializedRecursive(left, allocator, panes);
    if (node.right) |right| try collectSerializedRecursive(right, allocator, panes);
}

/// A reconstructed BSP tree shape whose leaves have no panes attached yet.
/// `leaves` is in pre-order, so index `i` corresponds to the `i`-th pane in
/// the serialized list handed to `buildTreeShape`.
pub const TreeShape = struct {
    root: *PaneNode,
    leaves: []*PaneNode,
};

/// Rebuild the BSP tree shape from saved pane rectangles (stored in pre-order
/// by `collectSerializedRecursive`). Ratios are derived from the saved rects so
/// the layout scales to the new terminal size. Returns leaves without panes;
/// the caller attaches a pane to each leaf in order.
pub fn buildTreeShape(
    allocator: std.mem.Allocator,
    panes: []const utils.session_serialization.SerializedPane,
) !TreeShape {
    var leaves: std.ArrayList(*PaneNode) = .empty;
    errdefer leaves.deinit(allocator);
    const root = try buildShapeRec(allocator, panes, &leaves);
    return .{ .root = root, .leaves = try leaves.toOwnedSlice(allocator) };
}

const Rect = struct { x: usize, y: usize, cols: usize, rows: usize };

fn boundingBox(panes: []const utils.session_serialization.SerializedPane) Rect {
    var min_x: usize = std.math.maxInt(usize);
    var min_y: usize = std.math.maxInt(usize);
    var max_x: usize = 0;
    var max_y: usize = 0;
    for (panes) |p| {
        min_x = @min(min_x, p.x);
        min_y = @min(min_y, p.y);
        max_x = @max(max_x, p.x + p.cols);
        max_y = @max(max_y, p.y + p.rows);
    }
    return .{ .x = min_x, .y = min_y, .cols = max_x - min_x, .rows = max_y - min_y };
}

fn buildShapeRec(
    allocator: std.mem.Allocator,
    panes: []const utils.session_serialization.SerializedPane,
    leaves: *std.ArrayList(*PaneNode),
) !*PaneNode {
    if (panes.len <= 1) {
        const node = try allocator.create(PaneNode);
        node.* = PaneNode.init(allocator);
        try leaves.append(allocator, node);
        return node;
    }

    const region = boundingBox(panes);
    var split_dir: SplitDirection = .horizontal;
    var split_pos: usize = 0;
    var split_k: usize = 0;
    var found = false;

    // The saved order is pre-order, so the left subtree is always a prefix.
    // Try each split point and accept the first that partitions the region
    // cleanly (guillotine cut) in either direction.
    var k: usize = 1;
    while (k < panes.len) : (k += 1) {
        const lb = boundingBox(panes[0..k]);
        const rb = boundingBox(panes[k..]);

        const h_ok = lb.y == region.y and lb.rows == region.rows and
            rb.y == region.y and rb.rows == region.rows and
            lb.x == region.x and rb.x == lb.x + lb.cols and
            lb.cols + rb.cols == region.cols and lb.cols > 0 and rb.cols > 0;
        if (h_ok) {
            split_dir = .horizontal;
            split_pos = lb.x + lb.cols;
            split_k = k;
            found = true;
            break;
        }

        const v_ok = lb.x == region.x and lb.cols == region.cols and
            rb.x == region.x and rb.cols == region.cols and
            lb.y == region.y and rb.y == lb.y + lb.rows and
            lb.rows + rb.rows == region.rows and lb.rows > 0 and rb.rows > 0;
        if (v_ok) {
            split_dir = .vertical;
            split_pos = lb.y + lb.rows;
            split_k = k;
            found = true;
            break;
        }
    }

    if (!found) {
        // Should not happen for a guillotine-partitioned BSP; fall back to a
        // plain half split so restore never fails outright.
        split_dir = .horizontal;
        split_k = panes.len / 2;
        const lb = boundingBox(panes[0..split_k]);
        split_pos = lb.x + lb.cols;
    }

    const node = try allocator.create(PaneNode);
    node.* = PaneNode.init(allocator);
    node.direction = split_dir;
    if (split_dir == .horizontal) {
        node.ratio = if (region.cols > 0)
            @as(f64, @floatFromInt(split_pos - region.x)) / @as(f64, @floatFromInt(region.cols))
        else
            0.5;
    } else {
        node.ratio = if (region.rows > 0)
            @as(f64, @floatFromInt(split_pos - region.y)) / @as(f64, @floatFromInt(region.rows))
        else
            0.5;
    }
    node.left = try buildShapeRec(allocator, panes[0..split_k], leaves);
    node.right = try buildShapeRec(allocator, panes[split_k..], leaves);
    return node;
}

/// Count the panes held by a tree subtree (leaf panes plus stacked panes).
fn countTreePanes(node: *const PaneNode) usize {
    var count: usize = if (node.pane != null) 1 else 0;
    if (node.stack) |s| count += s.items.len;
    if (node.left) |left| count += countTreePanes(left);
    if (node.right) |right| count += countTreePanes(right);
    return count;
}

/// ID of the first pane in pre-order (the visual reading order of the tree).
fn firstTreePaneId(node: *const PaneNode) ?u32 {
    if (node.pane) |p| return p.id();
    if (node.left) |left| {
        if (firstTreePaneId(left)) |id| return id;
    }
    if (node.right) |right| return firstTreePaneId(right);
    return null;
}

/// Compute BSP layout: assign position and size to each node, resize leaf panes.
fn computeLayout(node: *PaneNode, x: usize, y: usize, cols: usize, rows: usize, frame_adj: usize) void {
    node.x = x;
    node.y = y;
    node.cols = cols;
    node.rows = rows;

    if (node.pane) |p| {
        const adj = if (node.borderless) @as(usize, 0) else frame_adj;
        const content_cols = if (cols > adj) cols - adj else 1;
        const content_rows = if (rows > adj) rows - adj else 1;
        p.resize(content_cols, content_rows);
        // Also resize stacked panes so their terminal grids stay up to date
        if (node.stack) |s| {
            for (s.items) |sp| {
                sp.resize(content_cols, content_rows);
            }
        }
        return;
    }

    const left = node.left orelse return;
    const right = node.right orelse return;
    switch (node.direction) {
        .horizontal => {
            const left_cols_float = @as(f64, @floatFromInt(cols)) * node.ratio;
            const left_cols = if (node.set_size) |s| @min(s, cols -| 1) else @max(@as(usize, @intFromFloat(@round(left_cols_float))), 1);
            const left_clamped = @min(left_cols, cols -| 1);
            const right_cols = cols - left_clamped;
            computeLayout(left, x, y, left_clamped, rows, frame_adj);
            computeLayout(right, x + left_clamped, y, right_cols, rows, frame_adj);
        },
        .vertical => {
            const top_rows_float = @as(f64, @floatFromInt(rows)) * node.ratio;
            const top_rows = if (node.set_size) |s| @min(s, rows -| 1) else @max(@as(usize, @intFromFloat(@round(top_rows_float))), 1);
            const top_clamped = @min(top_rows, rows -| 1);
            const bottom_rows = rows - top_clamped;
            computeLayout(left, x, y, cols, top_clamped, frame_adj);
            computeLayout(right, x, y + top_clamped, cols, bottom_rows, frame_adj);
        },
    }
}

/// Collect leaf pane rects recursively into a buffer.
fn collectLeafRects(node: *const PaneNode, buf: []TiledPaneGrid.PaneRect, count: *usize) void {
    if (node.pane) |p| {
        if (count.* < buf.len) {
            buf[count.*] = .{ .pane = p, .x = node.x, .y = node.y, .cols = node.cols, .rows = node.rows, .borderless = node.borderless };
            count.* += 1;
        }
        // Also collect panes hidden in the stack (their visible counterpart is node.pane).
        if (node.stack) |s| {
            for (s.items) |sp| {
                if (count.* < buf.len) {
                    buf[count.*] = .{ .pane = sp, .x = node.x, .y = node.y, .cols = node.cols, .rows = node.rows, .borderless = node.borderless };
                    count.* += 1;
                }
            }
        }
        return;
    }
    if (node.left) |left| collectLeafRects(left, buf, count);
    if (node.right) |right| collectLeafRects(right, buf, count);
}

/// Check if a node's subtree contains the given pane ID.
fn childContains(node: ?*PaneNode, id: u32) bool {
    const n = node orelse return false;
    if (n.pane) |p| return p.id() == id;
    if (childContains(n.left, id)) return true;
    if (childContains(n.right, id)) return true;
    return false;
}

/// Find the parent of a node that contains the given pane ID.
fn findParentOfPane(node: *PaneNode, id: u32) ?*PaneNode {
    if (node.pane != null) return null;

    if (node.left) |left| {
        if (left.pane) |p| {
            if (p.id() == id) return node;
        }
        if (findParentOfPane(left, id)) |parent| return parent;
    }
    if (node.right) |right| {
        if (right.pane) |p| {
            if (p.id() == id) return node;
        }
        if (findParentOfPane(right, id)) |parent| return parent;
    }
    return null;
}

/// Find the first (leftmost) leaf pane ID in a subtree.
fn findFirstLeaf(node: *PaneNode) ?u32 {
    if (node.pane) |p| return p.id();
    if (node.left) |left| {
        if (findFirstLeaf(left)) |id| return id;
    }
    if (node.right) |right| {
        if (findFirstLeaf(right)) |id| return id;
    }
    return null;
}

/// Find the last (rightmost) leaf pane ID in a subtree.
fn findLastLeaf(node: *PaneNode) ?u32 {
    if (node.pane) |p| return p.id();
    if (node.right) |right| {
        if (findLastLeaf(right)) |id| return id;
    }
    if (node.left) |left| {
        if (findLastLeaf(left)) |id| return id;
    }
    return null;
}

/// Build a path from root to the target pane, recording parent nodes and
/// whether the target descends through the left child at each level.
/// Returns true if the target was found.
fn buildPath(node: *PaneNode, target: u32, parents: []*PaneNode, is_left: []bool, depth: *usize) bool {
    if (node.pane) |p| return p.id() == target;

    if (node.left) |left| {
        parents[depth.*] = node;
        is_left[depth.*] = true;
        depth.* += 1;
        if (buildPath(left, target, parents, is_left, depth)) return true;
        depth.* -= 1;
    }
    if (node.right) |right| {
        parents[depth.*] = node;
        is_left[depth.*] = false;
        depth.* += 1;
        if (buildPath(right, target, parents, is_left, depth)) return true;
        depth.* -= 1;
    }
    return false;
}

/// Walk up the ancestor chain and adjust the first ancestor whose
/// split direction matches `axis` by `ratio_delta`.
fn adjustSplitRatio(
    parents: []*PaneNode,
    is_left_side: []bool,
    depth: usize,
    axis: SplitDirection,
    ratio_delta: f64,
) void {
    var level: usize = depth;
    while (level > 0) {
        level -= 1;
        const branch = parents[level];
        if (branch.direction != axis) continue;

        const pane_on_left = is_left_side[level];
        const adjustment = if (pane_on_left) ratio_delta else -ratio_delta;
        branch.ratio = @max(0.1, @min(0.9, branch.ratio + adjustment));
        return;
    }
}

/// Find pane neighbor in a direction via BSP tree walk.
/// Walks up the tree from the target; at each branch where the split
/// direction matches the movement axis, returns the first/last leaf
/// of the sibling subtree.
fn findDirectionalNeighbor(root: ?*PaneNode, target_id: u32, direction: Direction) ?u32 {
    const r = root orelse return null;

    var parents: [MAX_PANES_PER_TAB]*PaneNode = undefined;
    var indices: [MAX_PANES_PER_TAB]bool = undefined;
    var depth: usize = 0;

    if (!buildPath(r, target_id, &parents, &indices, &depth)) return null;

    var level: usize = depth;
    while (level > 0) {
        level -= 1;
        const branch = parents[level];
        const target_in_left = indices[level];

        const split_matches = switch (direction) {
            .left, .right => branch.direction == .horizontal,
            .up, .down => branch.direction == .vertical,
            .stacked => false,
        };
        if (!split_matches) continue;

        // Only take the sibling when the target is on the "near" side of the
        // split relative to the movement direction. E.g., moving right should
        // only take the right sibling when the target is on the left side.
        // When the target is already on the far side, continue walking up so
        // we don't wrap back to a pane in the wrong direction.
        const should_take_sibling = switch (direction) {
            .right => target_in_left,
            .left => !target_in_left,
            .down => target_in_left,
            .up => !target_in_left,
            .stacked => false,
        };
        if (!should_take_sibling) continue;

        const sibling = if (target_in_left) branch.right else branch.left;
        if (sibling) |sib| {
            return switch (direction) {
                .right, .down => findFirstLeaf(sib),
                .left, .up => findLastLeaf(sib),
                .stacked => null,
            };
        }
    }
    return null;
}

/// Swap the panes at two leaf nodes identified by pane ID.
fn swapPaneNodes(root: *PaneNode, id_a: u32, id_b: u32) void {
    const node_a = root.findById(id_a) orelse return;
    const node_b = root.findById(id_b) orelse return;
    const temp = node_a.pane;
    node_a.pane = node_b.pane;
    node_b.pane = temp;
}

// ===========================================================================
// Tests
// ===========================================================================

test "zeg server panes tiled_panes TiledPaneGrid 创建" {
    var grid = TiledPaneGrid.init(std.testing.allocator);
    defer grid.deinit();
    try std.testing.expect(grid.root == null);
}

test "zeg server panes tiled_panes TiledPaneGrid 添加第一个窗格" {
    var grid = TiledPaneGrid.init(std.testing.allocator);
    defer grid.deinit();

    const alloc = std.testing.allocator;
    const pane = try alloc.create(TerminalPane);
    pane.* = try TerminalPane.init(alloc, 1, 80, 24);

    try grid.newPane(Pane{ .terminal = pane }, null);
    try std.testing.expect(grid.root != null);
    try std.testing.expect(grid.root.?.pane != null);
    try std.testing.expectEqual(@as(u32, 1), grid.focused_pane_id.?);
}

test "zeg server panes tiled_panes TiledPaneGrid 拆分窗格" {
    var grid = TiledPaneGrid.init(std.testing.allocator);
    defer grid.deinit();

    const alloc = std.testing.allocator;
    const pane1 = try alloc.create(TerminalPane);
    pane1.* = try TerminalPane.init(alloc, 1, 80, 24);

    const pane2 = try alloc.create(TerminalPane);
    pane2.* = try TerminalPane.init(alloc, 2, 40, 24);

    try grid.newPane(Pane{ .terminal = pane1 }, null);
    try grid.newPane(Pane{ .terminal = pane2 }, null);
    try std.testing.expectEqual(@as(usize, 2), grid.pane_count);
    try std.testing.expect(grid.root.?.left != null);
    try std.testing.expect(grid.root.?.right != null);
}

test "zeg server panes tiled_panes PaneNode findById" {
    var node = PaneNode.init(std.testing.allocator);
    defer node.deinit();

    const alloc = std.testing.allocator;
    const pane = try alloc.create(TerminalPane);
    pane.* = try TerminalPane.init(alloc, 42, 80, 24);

    node.pane = Pane{ .terminal = pane };
    const found = node.findById(42);
    try std.testing.expect(found != null);
    try std.testing.expect(found.?.pane.?.id() == 42);
    try std.testing.expect(node.findById(99) == null);
}

test "zeg server panes tiled_panes focusNext 单窗格" {
    var grid = TiledPaneGrid.init(std.testing.allocator);
    defer grid.deinit();

    const alloc = std.testing.allocator;
    const pane1 = try alloc.create(TerminalPane);
    pane1.* = try TerminalPane.init(alloc, 1, 80, 24);

    try grid.newPane(Pane{ .terminal = pane1 }, null);
    grid.focusNext();
    try std.testing.expectEqual(@as(u32, 1), grid.focused_pane_id.?);
}

test "zeg server panes tiled_panes PaneNode splitVertical" {
    const alloc = std.testing.allocator;
    var node = try alloc.create(PaneNode);
    node.* = PaneNode.init(alloc);
    defer {
        node.deinit();
        alloc.destroy(node);
    }

    const pane1 = try alloc.create(TerminalPane);
    pane1.* = try TerminalPane.init(alloc, 1, 80, 24);

    const pane2 = try alloc.create(TerminalPane);
    pane2.* = try TerminalPane.init(alloc, 2, 40, 24);

    node.pane = Pane{ .terminal = pane1 };
    try node.splitVertical(Pane{ .terminal = pane2 });

    try std.testing.expect(node.pane == null);
    try std.testing.expect(node.left != null);
    try std.testing.expect(node.right != null);
    try std.testing.expect(node.left.?.pane.?.id() == 1);
    try std.testing.expect(node.right.?.pane.?.id() == 2);
}

test "zeg server panes tiled_panes TiledPaneGrid closePane 关闭并合并" {
    const alloc = std.testing.allocator;
    var grid = TiledPaneGrid.init(alloc);
    defer grid.deinit();

    const pane1 = try alloc.create(TerminalPane);
    pane1.* = try TerminalPane.init(alloc, 1, 80, 24);
    const pane2 = try alloc.create(TerminalPane);
    pane2.* = try TerminalPane.init(alloc, 2, 40, 24);

    try grid.newPane(Pane{ .terminal = pane1 }, null);
    try grid.newPane(Pane{ .terminal = pane2 }, null);
    grid.resizeAll(80, 24);
    try std.testing.expectEqual(@as(usize, 2), grid.pane_count);

    // Close pane 2 — pane 1 should survive, become root, and expand into the
    // freed rectangle immediately (no terminal resize needed to repaint).
    grid.closePane(2);
    try std.testing.expectEqual(@as(usize, 1), grid.pane_count);
    try std.testing.expect(grid.root != null);
    try std.testing.expect(grid.root.?.pane != null);
    try std.testing.expectEqual(@as(u32, 1), grid.root.?.pane.?.id());
    try std.testing.expectEqual(@as(u32, 1), grid.focused_pane_id.?);
    var rects: [MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
    const rect_count = grid.collectPaneRects(&rects);
    try std.testing.expectEqual(@as(usize, 1), rect_count);
    try std.testing.expectEqual(@as(usize, 0), rects[0].x);
    try std.testing.expectEqual(@as(usize, 0), rects[0].y);
    try std.testing.expectEqual(@as(usize, 80), rects[0].cols);
    try std.testing.expectEqual(@as(usize, 24), rects[0].rows);
}

test "zeg server panes tiled_panes TiledPaneGrid closePane 不关闭最后一个窗格" {
    const alloc = std.testing.allocator;
    var grid = TiledPaneGrid.init(alloc);
    defer grid.deinit();

    const pane1 = try alloc.create(TerminalPane);
    pane1.* = try TerminalPane.init(alloc, 1, 80, 24);

    try grid.newPane(Pane{ .terminal = pane1 }, null);
    try std.testing.expectEqual(@as(usize, 1), grid.pane_count);

    grid.closePane(1);
    try std.testing.expectEqual(@as(usize, 1), grid.pane_count); // Should not close last pane
}

test "zeg server panes tiled_panes TiledPaneGrid moveFocus 方向导航" {
    const alloc = std.testing.allocator;
    var grid = TiledPaneGrid.init(alloc);
    defer grid.deinit();

    const pane1 = try alloc.create(TerminalPane);
    pane1.* = try TerminalPane.init(alloc, 1, 80, 24);
    const pane2 = try alloc.create(TerminalPane);
    pane2.* = try TerminalPane.init(alloc, 2, 40, 24);

    try grid.newPane(Pane{ .terminal = pane1 }, null);
    grid.newPane(Pane{ .terminal = pane2 }, null) catch {};
    // After newPane, focused_pane_id = 2 (the new pane)

    // Moving left from pane 2 should find pane 1 (horizontal split)
    grid.moveFocus(.left);
    try std.testing.expectEqual(@as(u32, 1), grid.focused_pane_id.?);

    // Moving right from pane 1 should find pane 2
    grid.moveFocus(.right);
    try std.testing.expectEqual(@as(u32, 2), grid.focused_pane_id.?);
}

test "zeg server panes tiled_panes TiledPaneGrid moveFocus 多级水平树不" {
    const alloc = std.testing.allocator;
    var grid = TiledPaneGrid.init(alloc);
    defer grid.deinit();

    // Build tree: H(1, H(2, V(3, 4)))
    // Each newPane splits the currently focused pane and puts the new pane
    // in the "second" slot (right for .horizontal, bottom for .vertical).
    const p1 = try alloc.create(TerminalPane);
    p1.* = try TerminalPane.init(alloc, 1, 80, 24);
    try grid.newPane(Pane{ .terminal = p1 }, null);

    const p2 = try alloc.create(TerminalPane);
    p2.* = try TerminalPane.init(alloc, 2, 40, 24);
    grid.newPane(Pane{ .terminal = p2 }, .horizontal) catch {};

    const p3 = try alloc.create(TerminalPane);
    p3.* = try TerminalPane.init(alloc, 3, 27, 24);
    grid.newPane(Pane{ .terminal = p3 }, .horizontal) catch {};

    const p4 = try alloc.create(TerminalPane);
    p4.* = try TerminalPane.init(alloc, 4, 27, 12);
    grid.newPane(Pane{ .terminal = p4 }, .vertical) catch {};
    // Focus = pane 4 (rightmost-bottom leaf)

    // RIGHT from rightmost leaf MUST NOT wrap (the fix)
    grid.moveFocus(.right);
    try std.testing.expectEqual(@as(u32, 4), grid.focused_pane_id.?);

    // LEFT walks up: V(3,4) is vertical so LEFT skips it,
    // at H2(2,V) p4 is right child → sibling = p2
    grid.moveFocus(.left);
    try std.testing.expectEqual(@as(u32, 2), grid.focused_pane_id.?);

    // LEFT from p2: at H1(1,H2) p2 is in right subtree → sibling = p1
    grid.moveFocus(.left);
    try std.testing.expectEqual(@as(u32, 1), grid.focused_pane_id.?);

    // LEFT at leftmost leaf stays
    grid.moveFocus(.left);
    try std.testing.expectEqual(@as(u32, 1), grid.focused_pane_id.?);

    // RIGHT from p1 → first leaf of H1's right subtree = p2
    grid.moveFocus(.right);
    try std.testing.expectEqual(@as(u32, 2), grid.focused_pane_id.?);

    // RIGHT from p2 → first leaf of V = p3
    grid.moveFocus(.right);
    try std.testing.expectEqual(@as(u32, 3), grid.focused_pane_id.?);

    // From left leaf of vertical split, RIGHT doesn't match → stays
    grid.moveFocus(.right);
    try std.testing.expectEqual(@as(u32, 3), grid.focused_pane_id.?);

    // DOWN reaches bottom of vertical split
    grid.moveFocus(.down);
    try std.testing.expectEqual(@as(u32, 4), grid.focused_pane_id.?);

    // UP goes back to top of vertical split
    grid.moveFocus(.up);
    try std.testing.expectEqual(@as(u32, 3), grid.focused_pane_id.?);
}

test "zeg server panes tiled_panes TiledPaneGrid moveFocus 方向无邻居回退到循环" {
    const alloc = std.testing.allocator;
    var grid = TiledPaneGrid.init(alloc);
    defer grid.deinit();

    const pane1 = try alloc.create(TerminalPane);
    pane1.* = try TerminalPane.init(alloc, 1, 80, 24);

    try grid.newPane(Pane{ .terminal = pane1 }, null);
    // Single pane — moving up has no directional neighbor, falls back to cycle (stays on pane 1)
    grid.moveFocus(.up);
    try std.testing.expectEqual(@as(u32, 1), grid.focused_pane_id.?);
}

test "zeg server panes tiled_panes stacked j/k 线性游走" {
    const alloc = std.testing.allocator;
    var grid = TiledPaneGrid.init(alloc);
    defer grid.deinit();

    const p1 = try alloc.create(TerminalPane);
    p1.* = try TerminalPane.init(alloc, 1, 80, 24);
    try grid.newPane(Pane{ .terminal = p1 }, null);

    const p2 = try alloc.create(TerminalPane);
    p2.* = try TerminalPane.init(alloc, 2, 80, 24);
    try grid.newStackedPane(Pane{ .terminal = p2 });

    const p3 = try alloc.create(TerminalPane);
    p3.* = try TerminalPane.init(alloc, 3, 80, 24);
    try grid.newStackedPane(Pane{ .terminal = p3 });

    // The newest pane (created last) is visible and numbered accordingly.
    try std.testing.expectEqual(@as(u32, 3), grid.focused_pane_id.?);
    try std.testing.expectEqual(@as(usize, 3), grid.getStackInfo(3).?.index);
    try std.testing.expectEqual(@as(usize, 3), grid.getStackInfo(3).?.total);

    // k/up walks to older panes in creation order: 3 -> 2 -> 1 ...
    grid.moveFocus(.up);
    try std.testing.expectEqual(@as(usize, 2), grid.getStackInfo(grid.focused_pane_id.?).?.index);
    grid.moveFocus(.up);
    try std.testing.expectEqual(@as(usize, 1), grid.getStackInfo(grid.focused_pane_id.?).?.index);

    // ...and stops at the oldest pane instead of wrapping.
    const head = grid.focused_pane_id.?;
    grid.moveFocus(.up);
    try std.testing.expectEqual(head, grid.focused_pane_id.?);

    // j/down walks back toward newer panes and stops at the newest.
    grid.moveFocus(.down);
    try std.testing.expectEqual(@as(usize, 2), grid.getStackInfo(grid.focused_pane_id.?).?.index);
    grid.moveFocus(.down);
    try std.testing.expectEqual(@as(usize, 3), grid.getStackInfo(grid.focused_pane_id.?).?.index);
    const tail = grid.focused_pane_id.?;
    grid.moveFocus(.down);
    try std.testing.expectEqual(tail, grid.focused_pane_id.?);
}

test "zeg server panes tiled_panes cycleStackById 往复遍历" {
    const alloc = std.testing.allocator;
    var grid = TiledPaneGrid.init(alloc);
    defer grid.deinit();

    const p1 = try alloc.create(TerminalPane);
    p1.* = try TerminalPane.init(alloc, 1, 80, 24);
    try grid.newPane(Pane{ .terminal = p1 }, null);

    const p2 = try alloc.create(TerminalPane);
    p2.* = try TerminalPane.init(alloc, 2, 80, 24);
    try grid.newStackedPane(Pane{ .terminal = p2 });

    const p3 = try alloc.create(TerminalPane);
    p3.* = try TerminalPane.init(alloc, 3, 80, 24);
    try grid.newStackedPane(Pane{ .terminal = p3 });

    // The newest pane is visible and shows the highest index (3/3).
    try std.testing.expectEqual(@as(u32, 3), grid.focused_pane_id.?);
    try std.testing.expectEqual(@as(usize, 3), grid.getStackInfo(3).?.index);
    try std.testing.expectEqual(@as(usize, 3), grid.getStackInfo(3).?.total);

    // Forward cycling wraps: 3 -> 1 -> 2 -> 3 and visits every pane.
    var visited = std.AutoHashMap(u32, void).init(alloc);
    defer visited.deinit();
    try visited.put(grid.focused_pane_id.?, {});
    try std.testing.expect(grid.cycleStackById(grid.focused_pane_id.?, true));
    try std.testing.expectEqual(@as(usize, 1), grid.getStackInfo(grid.focused_pane_id.?).?.index);
    try visited.put(grid.focused_pane_id.?, {});
    try std.testing.expect(grid.cycleStackById(grid.focused_pane_id.?, true));
    try std.testing.expectEqual(@as(usize, 2), grid.getStackInfo(grid.focused_pane_id.?).?.index);
    try visited.put(grid.focused_pane_id.?, {});
    try std.testing.expect(grid.cycleStackById(grid.focused_pane_id.?, true));
    try std.testing.expectEqual(@as(usize, 3), grid.getStackInfo(grid.focused_pane_id.?).?.index);
    try std.testing.expectEqual(@as(usize, 3), visited.count());

    // Backward cycling: 3 -> 2 -> 1 -> 3 (wraps past the oldest).
    try std.testing.expect(grid.cycleStackById(grid.focused_pane_id.?, false));
    try std.testing.expectEqual(@as(usize, 2), grid.getStackInfo(grid.focused_pane_id.?).?.index);
    try std.testing.expect(grid.cycleStackById(grid.focused_pane_id.?, false));
    try std.testing.expectEqual(@as(usize, 1), grid.getStackInfo(grid.focused_pane_id.?).?.index);
    try std.testing.expect(grid.cycleStackById(grid.focused_pane_id.?, false));
    try std.testing.expectEqual(@as(usize, 3), grid.getStackInfo(grid.focused_pane_id.?).?.index);

    // A non-stacked pane cannot be cycled.
    try std.testing.expect(!grid.cycleStackById(999, true));
}

test "zeg server panes tiled_panes stacked 序号按创建顺序" {
    const alloc = std.testing.allocator;
    var grid = TiledPaneGrid.init(alloc);
    defer grid.deinit();

    const p1 = try alloc.create(TerminalPane);
    p1.* = try TerminalPane.init(alloc, 1, 80, 24);
    try grid.newPane(Pane{ .terminal = p1 }, null);

    const p2 = try alloc.create(TerminalPane);
    p2.* = try TerminalPane.init(alloc, 2, 80, 24);
    try grid.newStackedPane(Pane{ .terminal = p2 });

    // The second-created pane is visible and must read 2/2 (not 1/2).
    try std.testing.expectEqual(@as(u32, 2), grid.focused_pane_id.?);
    try std.testing.expectEqual(@as(usize, 2), grid.getStackInfo(2).?.index);
    try std.testing.expectEqual(@as(usize, 2), grid.getStackInfo(2).?.total);
    // The first-created pane (hidden) keeps index 1.
    try std.testing.expectEqual(@as(usize, 1), grid.getStackInfo(1).?.index);

    // Stepping to the first pane shows 1/2; the hidden second pane is 2/2.
    _ = grid.focusPreviousInStack();
    try std.testing.expectEqual(@as(u32, 1), grid.focused_pane_id.?);
    try std.testing.expectEqual(@as(usize, 1), grid.getStackInfo(1).?.index);
    try std.testing.expectEqual(@as(usize, 2), grid.getStackInfo(2).?.index);
}

test "zeg server panes tiled_panes getStackTitles 按创建顺序返回标题" {
    const alloc = std.testing.allocator;
    var grid = TiledPaneGrid.init(alloc);
    defer grid.deinit();

    const p1 = try alloc.create(TerminalPane);
    p1.* = try TerminalPane.init(alloc, 1, 80, 24);
    p1.setTitle("alpha");
    try grid.newPane(Pane{ .terminal = p1 }, null);

    const p2 = try alloc.create(TerminalPane);
    p2.* = try TerminalPane.init(alloc, 2, 80, 24);
    p2.setTitle("bravo");
    try grid.newStackedPane(Pane{ .terminal = p2 });

    const p3 = try alloc.create(TerminalPane);
    p3.* = try TerminalPane.init(alloc, 3, 80, 24);
    p3.setTitle("charlie");
    try grid.newStackedPane(Pane{ .terminal = p3 });

    var buf: [MAX_PANES_PER_TAB][]const u8 = undefined;

    // Newest pane is visible and last in creation order.
    var info = grid.getStackTitles(3, &buf).?;
    try std.testing.expectEqual(@as(usize, 3), info.count);
    try std.testing.expectEqual(@as(usize, 2), info.focused);
    try std.testing.expectEqualStrings("alpha", buf[0]);
    try std.testing.expectEqualStrings("bravo", buf[1]);
    try std.testing.expectEqualStrings("charlie", buf[2]);

    // Wrapping back to the first pane keeps the creation order intact.
    _ = grid.focusPreviousInStack();
    _ = grid.focusPreviousInStack();
    try std.testing.expectEqual(@as(u32, 1), grid.focused_pane_id.?);
    info = grid.getStackTitles(1, &buf).?;
    try std.testing.expectEqual(@as(usize, 0), info.focused);
    try std.testing.expectEqualStrings("alpha", buf[0]);
    try std.testing.expectEqualStrings("charlie", buf[2]);

    // A pane without stack siblings has no title bar.
    try std.testing.expect(grid.getStackTitles(1, buf[0..1]) == null);
}

test "zeg server panes tiled_panes focusStackIndex 按创建索引聚焦" {
    const alloc = std.testing.allocator;
    var grid = TiledPaneGrid.init(alloc);
    defer grid.deinit();

    const p1 = try alloc.create(TerminalPane);
    p1.* = try TerminalPane.init(alloc, 1, 80, 24);
    try grid.newPane(Pane{ .terminal = p1 }, null);
    for ([_]u32{ 2, 3, 4 }) |id| {
        const p = try alloc.create(TerminalPane);
        p.* = try TerminalPane.init(alloc, id, 80, 24);
        try grid.newStackedPane(Pane{ .terminal = p });
    }
    // Visible pane is the newest (creation index 3).
    try std.testing.expectEqual(@as(usize, 4), grid.getStackInfo(4).?.index);

    // Jump to the first pane (backwards) and to the third (forwards).
    try std.testing.expect(grid.focusStackIndex(4, 0));
    try std.testing.expectEqual(@as(u32, 1), grid.focused_pane_id.?);
    try std.testing.expect(grid.focusStackIndex(1, 2));
    try std.testing.expectEqual(@as(u32, 3), grid.focused_pane_id.?);
    // Already focused / out of range are no-ops.
    try std.testing.expect(!grid.focusStackIndex(3, 2));
    try std.testing.expect(!grid.focusStackIndex(3, 9));
}

test "zeg server panes tiled_panes 全局 focus 切换保持栈序号" {
    const alloc = std.testing.allocator;
    var grid = TiledPaneGrid.init(alloc);
    defer grid.deinit();

    const p1 = try alloc.create(TerminalPane);
    p1.* = try TerminalPane.init(alloc, 1, 80, 24);
    try grid.newPane(Pane{ .terminal = p1 }, null);

    const p2 = try alloc.create(TerminalPane);
    p2.* = try TerminalPane.init(alloc, 2, 80, 24);
    try grid.newStackedPane(Pane{ .terminal = p2 });

    const p3 = try alloc.create(TerminalPane);
    p3.* = try TerminalPane.init(alloc, 3, 80, 24);
    try grid.newStackedPane(Pane{ .terminal = p3 });

    try std.testing.expectEqual(@as(u32, 3), grid.focused_pane_id.?);
    try std.testing.expectEqual(@as(usize, 3), grid.getStackInfo(3).?.index);

    // Global pane cycling promotes a hidden stacked pane; it must keep its
    // creation index instead of getting renumbered by the swap.
    grid.focusNext();
    try std.testing.expectEqual(@as(u32, 1), grid.focused_pane_id.?);
    try std.testing.expectEqual(@as(usize, 1), grid.getStackInfo(1).?.index);

    grid.focusPrevious();
    try std.testing.expectEqual(@as(u32, 3), grid.focused_pane_id.?);
    try std.testing.expectEqual(@as(usize, 3), grid.getStackInfo(3).?.index);
}

test "zeg server panes tiled_panes stacked h/l 优先空间邻居" {
    const alloc = std.testing.allocator;
    var grid = TiledPaneGrid.init(alloc);
    defer grid.deinit();

    const p1 = try alloc.create(TerminalPane);
    p1.* = try TerminalPane.init(alloc, 1, 80, 24);
    try grid.newPane(Pane{ .terminal = p1 }, null);

    const p2 = try alloc.create(TerminalPane);
    p2.* = try TerminalPane.init(alloc, 2, 80, 24);
    try grid.newPane(Pane{ .terminal = p2 }, .horizontal); // pane2 to the right
    try std.testing.expectEqual(@as(u32, 2), grid.focused_pane_id.?);

    // Stack pane3 on top of the right pane; visible is 3.
    const p3 = try alloc.create(TerminalPane);
    p3.* = try TerminalPane.init(alloc, 3, 80, 24);
    try grid.newStackedPane(Pane{ .terminal = p3 });
    try std.testing.expectEqual(@as(u32, 3), grid.focused_pane_id.?);

    // h/left moves to the spatial neighbour, it does NOT cycle the stack.
    grid.moveFocus(.left);
    try std.testing.expectEqual(@as(u32, 1), grid.focused_pane_id.?);

    // l/right moves back to the stacked group's visible pane (the newest
    // one, numbered 2/2).
    grid.moveFocus(.right);
    try std.testing.expectEqual(@as(u32, 3), grid.focused_pane_id.?);
    try std.testing.expectEqual(@as(usize, 2), grid.getStackInfo(3).?.index);

    // There is no newer pane in the stack and no right neighbour, so l/right
    // stays put instead of wrapping.
    grid.moveFocus(.right);
    try std.testing.expectEqual(@as(u32, 3), grid.focused_pane_id.?);

    // h/left from the stacked right pane goes to the spatial neighbour pane1.
    grid.moveFocus(.left);
    try std.testing.expectEqual(@as(u32, 1), grid.focused_pane_id.?);

    // h/left at the leftmost pane (no neighbour, not stacked) is a no-op.
    grid.moveFocus(.left);
    try std.testing.expectEqual(@as(u32, 1), grid.focused_pane_id.?);
}

test "zeg server panes tiled_panes stacked 无空间邻居时 h/l 进入栈" {
    const alloc = std.testing.allocator;
    var grid = TiledPaneGrid.init(alloc);
    defer grid.deinit();

    const p1 = try alloc.create(TerminalPane);
    p1.* = try TerminalPane.init(alloc, 1, 80, 24);
    try grid.newPane(Pane{ .terminal = p1 }, null);

    const p2 = try alloc.create(TerminalPane);
    p2.* = try TerminalPane.init(alloc, 2, 80, 24);
    try grid.newStackedPane(Pane{ .terminal = p2 }); // visible p2 (2/2)

    // Move to the older pane; there is no spatial neighbour in any direction.
    _ = grid.focusPreviousInStack();
    try std.testing.expectEqual(@as(u32, 1), grid.focused_pane_id.?);

    // l/right steps into the stack (toward the newer pane) when there is no
    // spatial neighbour to move to.
    grid.moveFocus(.right);
    try std.testing.expectEqual(@as(u32, 2), grid.focused_pane_id.?);
    try std.testing.expectEqual(@as(usize, 2), grid.getStackInfo(2).?.index);

    // h/left steps back to the older pane.
    grid.moveFocus(.left);
    try std.testing.expectEqual(@as(u32, 1), grid.focused_pane_id.?);
    try std.testing.expectEqual(@as(usize, 1), grid.getStackInfo(1).?.index);
}

test "zeg server panes tiled_panes isVisiblePane 只显示栈顶" {
    const alloc = std.testing.allocator;
    var grid = TiledPaneGrid.init(alloc);
    defer grid.deinit();

    const p1 = try alloc.create(TerminalPane);
    p1.* = try TerminalPane.init(alloc, 1, 80, 24);
    try grid.newPane(Pane{ .terminal = p1 }, null);
    try std.testing.expect(grid.isVisiblePane(1));

    const p2 = try alloc.create(TerminalPane);
    p2.* = try TerminalPane.init(alloc, 2, 80, 24);
    try grid.newStackedPane(Pane{ .terminal = p2 }); // visible = 2, hidden = 1
    try std.testing.expect(grid.isVisiblePane(2));
    try std.testing.expect(!grid.isVisiblePane(1));

    // Cycling brings the hidden (older) pane out; only one pane is visible.
    _ = grid.focusPreviousInStack();
    try std.testing.expect(grid.isVisiblePane(1));
    try std.testing.expect(!grid.isVisiblePane(2));
}

test "zeg server panes tiled_panes findParentOfPane 查找父节点" {
    const alloc = std.testing.allocator;
    var node = try alloc.create(PaneNode);
    node.* = PaneNode.init(alloc);
    defer {
        node.deinit();
        alloc.destroy(node);
    }

    const pane1 = try alloc.create(TerminalPane);
    pane1.* = try TerminalPane.init(alloc, 1, 80, 24);
    const pane2 = try alloc.create(TerminalPane);
    pane2.* = try TerminalPane.init(alloc, 2, 40, 24);

    node.pane = Pane{ .terminal = pane1 };
    try node.splitVertical(Pane{ .terminal = pane2 });

    const parent = findParentOfPane(node, 2);
    try std.testing.expect(parent == node);
}

test "zeg server panes tiled_panes findFirstLastLeaf 首末叶子" {
    const alloc = std.testing.allocator;
    var node = try alloc.create(PaneNode);
    node.* = PaneNode.init(alloc);
    defer {
        node.deinit();
        alloc.destroy(node);
    }

    const pane1 = try alloc.create(TerminalPane);
    pane1.* = try TerminalPane.init(alloc, 1, 80, 24);
    const pane2 = try alloc.create(TerminalPane);
    pane2.* = try TerminalPane.init(alloc, 2, 40, 24);
    const pane3 = try alloc.create(TerminalPane);
    pane3.* = try TerminalPane.init(alloc, 3, 40, 24);

    node.pane = Pane{ .terminal = pane1 };
    try node.splitVertical(Pane{ .terminal = pane2 }); // horizontal split: left=pane1, right=pane2
    try node.left.?.splitHorizontal(Pane{ .terminal = pane3 }); // vertical split on pane1: left=pane1(old), right=pane3(new)

    try std.testing.expectEqual(@as(u32, 1), findFirstLeaf(node).?);
    try std.testing.expectEqual(@as(u32, 2), findLastLeaf(node).?);
}

test "zeg server panes tiled_panes collectSessionPanes 保存全部窗格" {
    const alloc = std.testing.allocator;
    var grid = TiledPaneGrid.init(alloc);
    defer grid.deinit();

    const p1 = try alloc.create(TerminalPane);
    p1.* = try TerminalPane.init(alloc, 1, 80, 24);
    const p2 = try alloc.create(TerminalPane);
    p2.* = try TerminalPane.init(alloc, 2, 40, 24);

    try grid.newPane(Pane{ .terminal = p1 }, null);
    try grid.newPane(Pane{ .terminal = p2 }, null);
    try std.testing.expectEqual(@as(usize, 2), grid.pane_count);

    var panes: std.ArrayList(utils.session_serialization.SerializedPane) = .empty;
    defer {
        for (panes.items) |pn| {
            if (pn.title.len > 0) alloc.free(pn.title);
            if (pn.scrollback) |sb| alloc.free(sb);
        }
        panes.deinit(alloc);
    }
    try grid.collectSessionPanes(alloc, &panes);
    try std.testing.expectEqual(@as(usize, 2), panes.items.len);
}

test "zeg server panes tiled_panes collectSessionPanes 保存栈窗格" {
    const alloc = std.testing.allocator;
    var grid = TiledPaneGrid.init(alloc);
    defer grid.deinit();

    const p1 = try alloc.create(TerminalPane);
    p1.* = try TerminalPane.init(alloc, 1, 80, 24);
    try grid.newPane(Pane{ .terminal = p1 }, null);

    const p2 = try alloc.create(TerminalPane);
    p2.* = try TerminalPane.init(alloc, 2, 80, 24);
    try grid.newStackedPane(Pane{ .terminal = p2 }); // visible p2 (2/2), hidden p1

    var panes: std.ArrayList(utils.session_serialization.SerializedPane) = .empty;
    defer {
        for (panes.items) |pn| {
            if (pn.title.len > 0) alloc.free(pn.title);
            if (pn.scrollback) |sb| alloc.free(sb);
            for (pn.stack) |sp| {
                if (sp.title.len > 0) alloc.free(sp.title);
                if (sp.scrollback) |sb| alloc.free(sb);
            }
            if (pn.stack.len > 0) alloc.free(pn.stack);
        }
        panes.deinit(alloc);
    }
    try grid.collectSessionPanes(alloc, &panes);
    // One serialized entry per BSP leaf, with the hidden stack nested inside.
    try std.testing.expectEqual(@as(usize, 1), panes.items.len);
    try std.testing.expectEqual(@as(usize, 1), panes.items[0].stack.len);
    try std.testing.expectEqual(@as(u32, 1), panes.items[0].stack_head);
    try std.testing.expectEqual(@as(u32, 2), panes.items[0].id.terminal);
    try std.testing.expectEqual(@as(u32, 1), panes.items[0].stack[0].id.terminal);
}

test "zeg server panes tiled_panes buildTreeShape 重建水平与垂直拆分" {
    const alloc = std.testing.allocator;
    const SP = utils.session_serialization.SerializedPane;

    // Horizontal split: left pane + right pane.
    {
        const panes = [_]SP{
            .{ .id = .{ .terminal = 1 }, .x = 0, .y = 0, .cols = 60, .rows = 24 },
            .{ .id = .{ .terminal = 2 }, .x = 60, .y = 0, .cols = 60, .rows = 24 },
        };
        const shape = try buildTreeShape(alloc, &panes);
        defer {
            shape.root.deinit();
            alloc.destroy(shape.root);
            alloc.free(shape.leaves);
        }
        try std.testing.expect(shape.root.direction == .horizontal);
        try std.testing.expectEqual(@as(usize, 2), shape.leaves.len);
        try std.testing.expectEqual(@as(f64, 0.5), shape.root.ratio);
    }

    // Vertical split: top pane + bottom pane.
    {
        const panes = [_]SP{
            .{ .id = .{ .terminal = 1 }, .x = 0, .y = 0, .cols = 120, .rows = 12 },
            .{ .id = .{ .terminal = 2 }, .x = 0, .y = 12, .cols = 120, .rows = 12 },
        };
        const shape = try buildTreeShape(alloc, &panes);
        defer {
            shape.root.deinit();
            alloc.destroy(shape.root);
            alloc.free(shape.leaves);
        }
        try std.testing.expect(shape.root.direction == .vertical);
        try std.testing.expectEqual(@as(usize, 2), shape.leaves.len);
    }

    // Nested: left pane beside a right column split into two.
    {
        const panes = [_]SP{
            .{ .id = .{ .terminal = 1 }, .x = 0, .y = 0, .cols = 60, .rows = 24 },
            .{ .id = .{ .terminal = 2 }, .x = 60, .y = 0, .cols = 60, .rows = 12 },
            .{ .id = .{ .terminal = 3 }, .x = 60, .y = 12, .cols = 60, .rows = 12 },
        };
        const shape = try buildTreeShape(alloc, &panes);
        defer {
            shape.root.deinit();
            alloc.destroy(shape.root);
            alloc.free(shape.leaves);
        }
        try std.testing.expect(shape.root.direction == .horizontal);
        try std.testing.expect(shape.root.right.?.direction == .vertical);
        try std.testing.expectEqual(@as(usize, 3), shape.leaves.len);
    }
}

test "zeg server panes tiled_panes force_frames_off 隐藏边框并恢复" {
    const alloc = std.testing.allocator;
    var grid = TiledPaneGrid.init(alloc);
    defer grid.deinit();

    const p1 = try alloc.create(TerminalPane);
    p1.* = try TerminalPane.init(alloc, 1, 80, 24);
    try grid.newPane(Pane{ .terminal = p1 }, null);

    // Default: frames visible, content is 2 cols/rows smaller than the rect.
    try std.testing.expect(grid.framesVisible());
    grid.resizeAll(80, 24);
    try std.testing.expectEqual(@as(usize, 78), grid.getPane(1).?.grid.cols);
    try std.testing.expectEqual(@as(usize, 22), grid.getPane(1).?.grid.rows);

    // Mouse disabled: frames forced off even though the user wants them, and
    // the content expands into the border cells.
    grid.force_frames_off = true;
    try std.testing.expect(!grid.framesVisible());
    grid.resizeAll(80, 24);
    try std.testing.expectEqual(@as(usize, 80), grid.getPane(1).?.grid.cols);
    try std.testing.expectEqual(@as(usize, 24), grid.getPane(1).?.grid.rows);

    // Mouse re-enabled: the original (on) frame state comes back.
    grid.force_frames_off = false;
    try std.testing.expect(grid.framesVisible());
    grid.resizeAll(80, 24);
    try std.testing.expectEqual(@as(usize, 78), grid.getPane(1).?.grid.cols);

    // A user preference of "off" stays off regardless of the override.
    grid.show_frames = false;
    grid.force_frames_off = true;
    try std.testing.expect(!grid.framesVisible());
}
