/// TabBar — single-line tab bar matching the default tab-bar plugin.
const std = @import("std");
const common = @import("common.zig");

const ACTIVE_SEP = common.ACTIVE_SEP;
const displayWidth = common.displayWidth;
const truncateDisplayWidth = common.truncateDisplayWidth;
const sgrBg = common.sgrBg;
const sgrFgBg = common.sgrFgBg;
const sgrFg = common.sgrFg;
const sgrBold = common.sgrBold;

const test_helpers = @import("test_helpers.zig");
const renderedWidth = test_helpers.renderedWidth;

const TabTileLayout = struct {
    index: usize,
    /// Possibly truncated label (never split mid-UTF-8).
    label: []const u8,
    label_cols: usize,
    /// First display column of the tile (the space before the label).
    start: usize,
    /// One past the last display column of the tile.
    end: usize,
};

/// Display-column layout of the tab bar. Computed once per render and reused by
/// mouse hit-testing so rendering and clicking can never disagree.
const TabBarLayout = struct {
    pub const max_tiles = 64;

    prefix: []const u8 = "",
    prefix_cols: usize = 0,
    scroll_start: usize = 0,
    /// Tabs hidden behind the left ` ← +N ` indicator (0 = none).
    left_hidden: usize = 0,
    tiles: [max_tiles]TabTileLayout = undefined,
    tile_count: usize = 0,
    /// Tabs that did not fit on the right.
    hidden: usize = 0,
};

/// Tab bar component.
/// Renders session name prefix, tabs with arrow separators,
/// overflow indicators, and background fill.
///
/// Long labels are truncated to the columns that are actually available
/// ("omit the trailing characters") instead of dropping the tab: tab names,
/// pane titles and the session title are all capped at `MAX_TITLE_CHARS` (30)
/// characters, but even that can be wider than the bar.
pub const TabBar = struct {
    tabs: [][]const u8,
    active_idx: usize = 0,
    session_name: []const u8 = "",
    /// Cosmetic session title (display name). Rendered as `name: title` after
    /// the session name; empty means "no title, show the name only".
    session_title: ?[]const u8 = null,
    flash_inverse: bool = false,

    /// Session prefix text: ` Zeg (name) ` without a title, or
    /// ` Zeg (name: title) ` when a cosmetic title is set.
    fn formatPrefix(self: *const TabBar, allocator: std.mem.Allocator) ![]u8 {
        const title = self.session_title orelse "";
        if (title.len == 0) {
            return std.fmt.allocPrint(allocator, " Zeg ({s}) ", .{self.session_name});
        }
        return std.fmt.allocPrint(allocator, " Zeg ({s}: {s}) ", .{ self.session_name, title });
    }

    /// Format a tab label: use the tab name if set, otherwise "Tab #N".
    fn tabLabel(name: []const u8, index: usize, buf: *[32]u8) []const u8 {
        if (name.len > 0) return name;
        return std.fmt.bufPrint(buf, "Tab #{d}", .{index + 1}) catch "Tab";
    }

    /// Number of decimal digits in `n` (at least 1).
    fn digitCount(n: usize) usize {
        var v = n;
        var d: usize = 1;
        while (v >= 10) : (v /= 10) d += 1;
        return d;
    }

    /// Display width of the left overflow indicator (` ← +N ` = 5 + digits).
    fn leftIndicatorCols(n: usize) usize {
        return 5 + digitCount(n);
    }

    /// Display width of the right overflow indicator (` +N → ` = 5 + digits).
    fn rightIndicatorCols(n: usize) usize {
        return 5 + digitCount(n);
    }

    /// Compute the layout for `max_width` columns. `prefix_full` is the
    /// untruncated session prefix; `scratch` supplies storage for generated
    /// "Tab #N" labels (their slices are borrowed by `out`).
    fn computeLayout(
        self: *const TabBar,
        max_width: usize,
        prefix_full: []const u8,
        scratch: *[TabBarLayout.max_tiles][32]u8,
        out: *TabBarLayout,
    ) void {
        out.* = .{};
        if (self.tabs.len == 0 or max_width == 0) return;

        // ---- Session prefix: keep, truncate, or drop ----
        // Keep at least room for the leading separator plus a one-column tab.
        const min_tile_cols: usize = 4;
        var prefix = prefix_full;
        var prefix_cols = displayWidth(prefix);
        if (prefix_cols + min_tile_cols > max_width) {
            const room = max_width -| min_tile_cols;
            if (room >= 4) {
                prefix = truncateDisplayWidth(prefix, room);
                prefix_cols = displayWidth(prefix);
            } else {
                prefix = prefix[0..0];
                prefix_cols = 0;
            }
        }
        out.prefix = prefix;
        out.prefix_cols = prefix_cols;

        // ---- scroll_start: never hide the active tab ----
        // Position of the first tab after the leading separator / left indicator.
        const tabs_origin: usize = prefix_cols + 1;
        if (self.active_idx < self.tabs.len) {
            var try_start: usize = 0;
            while (try_start <= self.active_idx) : (try_start += 1) {
                var used: usize = 0;
                var found = false;
                for (self.tabs[try_start..], try_start..) |name, i| {
                    const w = displayWidth(tabLabel(name, i, &scratch[i % scratch.len])) + 3;
                    if (used + w > max_width -| tabs_origin) break;
                    used += w;
                    if (i == self.active_idx) {
                        found = true;
                        break;
                    }
                }
                if (found) {
                    out.scroll_start = try_start;
                    break;
                }
            }
        }

        // ---- Leading separator / left overflow indicator ----
        var pos: usize = prefix_cols;
        out.left_hidden = out.scroll_start;
        if (out.left_hidden > 0) {
            pos += leftIndicatorCols(out.left_hidden);
        }
        pos += 1; // separator after the prefix / left indicator

        // ---- Tiles (labels truncated to the available columns) ----
        for (self.tabs[out.scroll_start..], out.scroll_start..) |name, i| {
            const avail = max_width -| pos;
            if (avail < 3) break; // need at least " x "
            const label = tabLabel(name, i, &scratch[i % scratch.len]);
            const trailing_tabs = self.tabs.len -| i - 1;
            // Leave room for the right overflow indicator when more tabs follow.
            const reserve: usize = if (trailing_tabs > 0) rightIndicatorCols(trailing_tabs) else 0;
            var label_room = avail -| 2; // the spaces either side of the label
            if (reserve > 0 and label_room >= reserve + 1) label_room -= reserve;
            const shown = truncateDisplayWidth(label, label_room);
            const shown_cols = displayWidth(shown);
            if (shown_cols == 0) break;

            const tile_start = pos;
            pos += 1 + shown_cols + 1; // " label "
            if (pos < max_width) pos += 1; // trailing separator
            out.tiles[out.tile_count] = .{
                .index = i,
                .label = shown,
                .label_cols = shown_cols,
                .start = tile_start,
                .end = pos,
            };
            out.tile_count += 1;
        }

        out.hidden = self.tabs.len -| out.scroll_start -| out.tile_count;
    }

    /// Render tab bar into an allocator.
    /// Returns the rendered tab bar as an owned slice.
    pub fn render(self: *const TabBar, allocator: std.mem.Allocator, max_width: usize) ![]u8 {
        var buf = std.ArrayList(u8).empty;
        errdefer buf.deinit(allocator);
        try self.renderToBuf(&buf, allocator, max_width);
        return buf.toOwnedSlice(allocator);
    }

    fn renderToBuf(self: *const TabBar, buf: *std.ArrayList(u8), allocator: std.mem.Allocator, max_width: usize) !void {
        if (self.tabs.len == 0) return;

        const prefix_full = try self.formatPrefix(allocator);
        defer allocator.free(prefix_full);
        var scratch: [TabBarLayout.max_tiles][32]u8 = undefined;
        var layout: TabBarLayout = .{};
        self.computeLayout(max_width, prefix_full, &scratch, &layout);

        // Background fill first, so every branch starts from a clean bar.
        try sgrBg(buf, allocator, common.active_palette.barBg());
        try buf.appendSlice(allocator, "\x1b[0K");

        // Extremely narrow: no room for a tile; draw bare separators.
        if (layout.tile_count == 0) {
            if (max_width >= 1) {
                try sgrFgBg(buf, allocator, common.active_palette.fg, common.active_palette.barBg());
                try buf.appendSlice(allocator, ACTIVE_SEP);
            }
            return;
        }

        // Session prefix (already truncated by computeLayout).
        if (layout.prefix.len > 0) {
            try sgrFgBg(buf, allocator, common.active_palette.fg, common.active_palette.barBg());
            try sgrBold(buf, allocator);
            try buf.appendSlice(allocator, layout.prefix);
        }

        // Left overflow indicator or plain leading separator.
        if (layout.left_hidden > 0) {
            const left_msg = try std.fmt.allocPrint(allocator, " ← +{d} ", .{layout.left_hidden});
            defer allocator.free(left_msg);
            try sgrFgBg(buf, allocator, common.active_palette.fg, common.active_palette.unsel_bg);
            try sgrBold(buf, allocator);
            try buf.appendSlice(allocator, left_msg);
        }
        try sgrFgBg(buf, allocator, common.active_palette.fg, common.active_palette.barBg());
        try buf.appendSlice(allocator, ACTIVE_SEP);

        // Tiles, using the pre-computed (truncated) labels.
        for (layout.tiles[0..layout.tile_count], 0..) |tile, t| {
            const active = tile.index == self.active_idx;
            const alternate = t % 2 == 1;
            const tile_bg: u8 = if (active) common.active_palette.sel_bg else if (alternate) common.active_palette.alt_bg else common.active_palette.unsel_bg;
            const tab_fg: u8 = if (active) common.active_palette.sel_fg else common.active_palette.fg;

            try sgrFgBg(buf, allocator, tab_fg, tile_bg);
            try sgrBold(buf, allocator);
            if (active and self.flash_inverse) try buf.appendSlice(allocator, "\x1b[7m");
            try buf.append(allocator, ' ');
            try buf.appendSlice(allocator, tile.label);
            try buf.append(allocator, ' ');
            if (active and self.flash_inverse) try buf.appendSlice(allocator, "\x1b[27m");

            // Trailing separator (omitted when it would run past the bar edge).
            if (tile.end > tile.start + 2 + tile.label_cols) {
                try sgrFgBg(buf, allocator, common.active_palette.fg, common.active_palette.barBg());
                try buf.appendSlice(allocator, ACTIVE_SEP);
            }
        }

        // Right overflow indicator (only when it fits).
        if (layout.hidden > 0) {
            const right_msg = try std.fmt.allocPrint(allocator, " +{d} → ", .{layout.hidden});
            defer allocator.free(right_msg);
            const used = layout.tiles[layout.tile_count - 1].end;
            if (used + displayWidth(right_msg) <= max_width) {
                try sgrFgBg(buf, allocator, common.active_palette.fg, common.active_palette.unsel_bg);
                try sgrBold(buf, allocator);
                try buf.appendSlice(allocator, right_msg);
            }
        }
    }

    /// Write the tab bar at the top row of the terminal.
    pub fn renderToOutput(self: *const TabBar, output: anytype, cols: usize) !void {
        const alloc = output.allocator;
        try output.write("\x1b[1;1H");

        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(alloc);
        try self.renderToBuf(&buf, alloc, cols);
        try output.write(buf.items);
        try output.write("\x1b[0m");
    }

    /// Return which tab (if any) is at the given 0-based display column.
    /// Uses the exact same layout as rendering, so clicks always match the
    /// visible (possibly truncated) labels.
    pub fn tabIndexAtCol(self: *const TabBar, col: usize, max_width: usize) ?usize {
        if (self.tabs.len == 0) return null;

        const allocator = std.heap.page_allocator;
        const prefix_full = self.formatPrefix(allocator) catch return null;
        defer allocator.free(prefix_full);
        var scratch: [TabBarLayout.max_tiles][32]u8 = undefined;
        var layout: TabBarLayout = .{};
        self.computeLayout(max_width, prefix_full, &scratch, &layout);

        for (layout.tiles[0..layout.tile_count]) |tile| {
            if (col >= tile.start and col < tile.end) return tile.index;
        }
        return null;
    }
};

test "zeg server ui components TabBar 构造" {
    var tabs_list = [_][]const u8{ "tab1", "tab2" };
    const bar = TabBar{ .tabs = &tabs_list, .active_idx = 0 };
    try std.testing.expectEqual(@as(usize, 0), bar.active_idx);
}

test "zeg server ui components TabBar 渲染" {
    var tabs_list = [_][]const u8{ "one", "two" };
    const bar = TabBar{ .tabs = &tabs_list, .active_idx = 1 };
    const rendered = try bar.render(std.testing.allocator, 40);
    defer std.testing.allocator.free(rendered);
    try std.testing.expect(rendered.len > 0);
}

test "zeg server ui components TabBar overflow" {
    var tabs_list = [_][]const u8{ "tab1", "tab2", "tab3", "tab4", "tab5", "tab6", "tab7", "tab8" };
    const bar = TabBar{ .tabs = &tabs_list, .active_idx = 3 };
    const rendered = try bar.render(std.testing.allocator, 40);
    defer std.testing.allocator.free(rendered);
    // Should fit within allocated width (or at least not crash)
    try std.testing.expect(rendered.len > 0);
}


test "zeg server ui components TabBar 会话标题作为显示名" {
    var tabs_buf = [_][]const u8{"Tab #1"};
    const tabs: [][]const u8 = &tabs_buf;
    const no_title = TabBar{ .tabs = tabs, .session_name = "dev" };
    const plain = try no_title.render(std.testing.allocator, 80);
    defer std.testing.allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "Zeg (dev)") != null);

    const with_title = TabBar{ .tabs = tabs, .session_name = "dev", .session_title = "api work" };
    const titled = try with_title.render(std.testing.allocator, 80);
    defer std.testing.allocator.free(titled);
    // Title is appended after the name, separated by ": ".
    try std.testing.expect(std.mem.indexOf(u8, titled, "Zeg (dev: api work)") != null);

    // An empty title is the same as no title.
    const empty_title = TabBar{ .tabs = tabs, .session_name = "dev", .session_title = "" };
    const plain2 = try empty_title.render(std.testing.allocator, 80);
    defer std.testing.allocator.free(plain2);
    try std.testing.expect(std.mem.indexOf(u8, plain2, "Zeg (dev)") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain2, "dev:") == null);
}


test "zeg server ui components TabBar 标题过长时省略尾部字符" {
    // A 30-character tab name in a bar that only has room for a few columns:
    // the label is truncated instead of dropping the tab, and the bar never
    // exceeds the requested width.
    var tabs_buf = [_][]const u8{"abcdefghijklmnopqrstuvwxyz0123"};
    const tabs: [][]const u8 = &tabs_buf;
    const bar = TabBar{ .tabs = tabs, .session_name = "dev" };

    const max_width: usize = 24;
    const rendered = try bar.render(std.testing.allocator, max_width);
    defer std.testing.allocator.free(rendered);

    try std.testing.expect(renderedWidth(rendered) <= max_width);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "abcdefghijklmnopqrstuvwxyz0123") == null);
    // Some leading part of the label is still shown.
    try std.testing.expect(std.mem.indexOf(u8, rendered, "abc") != null);

    // Every visible column inside the tile still maps to tab 0.
    var hits: usize = 0;
    var col: usize = 0;
    while (col < max_width) : (col += 1) {
        if (bar.tabIndexAtCol(col, max_width) == 0) hits += 1;
    }
    try std.testing.expect(hits > 0);

    // Plenty of room: the whole label is shown.
    const wide = try bar.render(std.testing.allocator, 120);
    defer std.testing.allocator.free(wide);
    try std.testing.expect(std.mem.indexOf(u8, wide, "abcdefghijklmnopqrstuvwxyz0123") != null);
}

test "zeg server ui components TabBar 宽字符标题按显示宽度截断" {
    var tabs_buf = [_][]const u8{"会话标题会话标题会话标题会话标题会话标题"};
    const tabs: [][]const u8 = &tabs_buf;
    const bar = TabBar{ .tabs = tabs, .session_name = "dev" };

    const max_width: usize = 20;
    const rendered = try bar.render(std.testing.allocator, max_width);
    defer std.testing.allocator.free(rendered);

    try std.testing.expect(renderedWidth(rendered) <= max_width);
    // Never split a multi-byte character: the visible output stays valid UTF-8.
    var i: usize = 0;
    while (i < rendered.len) {
        if (rendered[i] == 0x1b) break; // ANSI: skip validation beyond escapes
        i += std.unicode.utf8ByteSequenceLength(rendered[i]) catch return error.TestUnexpectedResult;
    }
    try std.testing.expect(std.mem.indexOf(u8, rendered, "会话") != null);
}

