/// Clickable status-bar segments — `MenuTarget`, `MenuHit` and `MenuLayout`.

pub const MenuTarget = union(enum) {
    /// A key chord to feed through the normal keybinding dispatcher.
    key: []const u8,
    /// Index into `themes.builtin`, selected with the theme picker.
    theme: usize,
    /// The ` CTRL + ` prefix was clicked: expand the left mode menu for a few
    /// seconds, dropping the right-side hints (the screen owns the timeout).
    expand_main: void,
    /// The collapsed `ALT +` token was clicked: expand the global shortcut
    /// hints for a few seconds (the screen owns the timeout).
    expand_alt: void,
    /// The `] SWITCH` tile was clicked: advance the menu preview
    /// (NORMAL -> CTRL -> ALT -> NORMAL), same as `Ctrl+]`.
    cycle_menu: void,
    /// The `q x2 DETACH` tile was clicked: detach immediately. Ctrl+q twice
    /// is a gesture, not a single chord, so it cannot go through `.key`.
    detach: void,
};

/// A clickable span on the status bar (0-based display columns).
pub const MenuHit = struct {
    start: usize,
    end: usize,
    target: MenuTarget,
};

/// Layout of the most recently rendered status-bar menu.
///
/// Rendering records the exact spans it emitted (after compaction/truncation)
/// so mouse hit-testing never has to duplicate the layout algorithm. The
/// structure is intentionally small and fixed-size: status bars have far
/// fewer than 64 clickable segments, and this lives on the screen thread.
pub const MenuLayout = struct {
    pub const max_items = 64;

    items: [max_items]MenuHit = undefined,
    len: usize = 0,
    cols: usize = 0,
    valid: bool = false,

    /// Start a fresh layout for a status bar `cols` wide.
    pub fn clear(self: *MenuLayout, cols: usize) void {
        self.len = 0;
        self.cols = cols;
        self.valid = false;
    }

    /// Record one clickable segment. Segments that overlap existing ones are
    /// ignored (the first/most specific segment wins).
    pub fn add(self: *MenuLayout, start: usize, end: usize, target: MenuTarget) void {
        if (self.len >= max_items or end <= start) return;
        for (self.items[0..self.len]) |existing| {
            if (start < existing.end and end > existing.start) return;
        }
        self.items[self.len] = .{ .start = start, .end = end, .target = target };
        self.len += 1;
    }

    /// Mark the layout as usable for hit-testing.
    pub fn markValid(self: *MenuLayout) void {
        self.valid = true;
    }

    /// Copy another layout into this one.
    pub fn copyFrom(self: *MenuLayout, other: *const MenuLayout) void {
        self.* = other.*;
    }

    /// Append `other`, shifted right by `offset` columns.
    pub fn appendShifted(self: *MenuLayout, other: *const MenuLayout, offset: usize) void {
        for (other.items[0..other.len]) |item| {
            self.add(item.start + offset, item.end + offset, item.target);
        }
    }

    /// Return the clickable segment containing 0-based column `x`.
    pub fn hit(self: *const MenuLayout, x: usize) ?MenuHit {
        if (!self.valid or x >= self.cols) return null;
        for (self.items[0..self.len]) |item| {
            if (x >= item.start and x < item.end) return item;
        }
        return null;
    }
};
