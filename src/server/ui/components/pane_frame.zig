/// PaneFrame — Unicode box-drawing borders and stacked tab titles.
const std = @import("std");
const utils = @import("utils");
const themes = @import("themes.zig");
const common = @import("common.zig");
const stack_title_bar = @import("stack_title_bar.zig");

const StackTitleBar = stack_title_bar.StackTitleBar;
const StackTabSpan = stack_title_bar.StackTabSpan;
const StackTabSink = stack_title_bar.StackTabSink;
const STACK_STRIP_END = stack_title_bar.STACK_STRIP_END;
const STACK_STRIP_END_W = stack_title_bar.STACK_STRIP_END_W;
const STACK_STRIP_START_W = stack_title_bar.STACK_STRIP_START_W;
const STACK_MORE_LEFT_W = stack_title_bar.STACK_MORE_LEFT_W;
const STACK_MORE_RIGHT_W = stack_title_bar.STACK_MORE_RIGHT_W;

const displayWidth = common.displayWidth;
const truncateDisplayWidth = common.truncateDisplayWidth;
const truncateDisplayWidthMiddle = common.truncateDisplayWidthMiddle;
const sgrFg = common.sgrFg;
const sgrBold = common.sgrBold;

const test_helpers = @import("test_helpers.zig");
const stripEscapeSequences = test_helpers.stripEscapeSequences;

/// Pane frame component — renders borders around panes using Unicode box-drawing.
pub const PaneFrame = struct {
    /// Append a decimal `usize` to `list` without leaking the intermediate
    /// buffer. `std.fmt.allocPrint` would return an owned slice that the
    /// caller must free; formatting into a stack buffer and copying avoids
    /// that (this is on the hot render path, called for every frame row).
    fn appendInt(list: *std.ArrayList(u8), allocator: std.mem.Allocator, value: usize) !void {
        var buf: [24]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{d}", .{value}) catch unreachable;
        try list.appendSlice(allocator, s);
    }

    /// Render a pane title as a styled header line.
    pub fn renderTitle(allocator: std.mem.Allocator, title: []const u8, max_width: usize) ![]u8 {
        if (max_width < 4) {
            if (max_width > 0 and title.len > 0) {
                return std.fmt.allocPrint(allocator, "{c}", .{title[0]});
            }
            return allocator.dupe(u8, "…");
        }
        var elide_buf: [1024]u8 = undefined;
        const display = truncateDisplayWidthMiddle(&elide_buf, title, max_width - 4);
        return std.fmt.allocPrint(allocator, "─ {s} ", .{display});
    }

    /// Reset all attributes, then apply an optional 256-color foreground and
    /// bold. Frame borders use this so styled title segments never leak into
    /// the rest of the border.
    fn frameStyle(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, fg: ?u8, bold: bool) !void {
        try buf.appendSlice(allocator, "\x1b[0m");
        if (fg) |c| try sgrFg(buf, allocator, c);
        if (bold) try sgrBold(buf, allocator);
    }

    /// Draw the title area of a stacked pane frame: the index/total indicator
    /// followed by one tab per pane of the stack. Returns the number of display
    /// columns written (never more than `avail`).
    fn appendStackTitle(
        buf: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
        bar: StackTitleBar,
        avail: usize,
        screen_x: usize,
        border_color: ?u8,
        sink: ?*StackTabSink,
    ) !usize {
        if (avail == 0) return 0;
        const border_fg: ?u8 = border_color;

        // Indicator: `│ [2/5]` + one space. Truncated when the pane is tiny.
        const ind_dw = displayWidth(bar.indicator);
        var used: usize = 0;
        if (ind_dw + 1 > avail) {
            const display = truncateDisplayWidth(bar.indicator, avail);
            try frameStyle(buf, allocator, border_fg orelse common.active_palette.emph0, true);
            try buf.appendSlice(allocator, display);
            return displayWidth(display);
        }
        try frameStyle(buf, allocator, border_fg orelse common.active_palette.emph0, true);
        try buf.appendSlice(allocator, bar.indicator);
        used += ind_dw + 1;
        try frameStyle(buf, allocator, border_fg, false);
        try buf.appendSlice(allocator, " ");

        const space = avail - used;
        used += try appendStackTabs(buf, allocator, bar, space, screen_x + used, border_fg, sink);

        // Leave the border style in place for the dashes that follow.
        try frameStyle(buf, allocator, border_fg, false);
        return used;
    }

    /// Total columns needed to draw tabs `lo..hi` plus separators and the `…`
    /// markers for the hidden sides.
    fn stackTabBlockWidth(tab_w: []const usize, lo: usize, hi: usize, total: usize) usize {
        var width: usize = STACK_STRIP_START_W;
        for (tab_w[lo..hi]) |w| width += w;
        if (hi > lo + 1) width += hi - lo - 1; // `│` separators
        if (lo > 0) width += STACK_MORE_LEFT_W; // left `…`
        // The strip is always closed by `│`; when titles are elided on the
        // right the `…` sits in front of it.
        if (hi < total) width += STACK_MORE_RIGHT_W else width += STACK_STRIP_END_W;
        return width;
    }

    /// Draw the stack's panes as tabs, keeping the window around the focused
    /// pane: titles are dropped from the far ends first, so switching panes
    /// scrolls hidden titles back into view. Returns the columns written.
    fn appendStackTabs(
        buf: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
        bar: StackTitleBar,
        space: usize,
        screen_x: usize,
        border_fg: ?u8,
        sink: ?*StackTabSink,
    ) !usize {
        const n = bar.titles.len;
        if (n == 0 or space < 3) return 0;
        const focused = @min(bar.focused, n - 1);

        var widths_buf: [utils.consts.MAX_PANES_PER_TAB]usize = undefined;
        const count = @min(n, widths_buf.len);
        for (0..count) |i| widths_buf[i] = displayWidth(bar.titles[i]) + 2;
        const tab_w = widths_buf[0..count];

        // Window around the focused tab. Growing alternates sides by distance
        // from the focus (ties go right), so the tabs that stay hidden are the
        // ones farthest from the focus and switching panes slides the window.
        var lo = focused;
        var hi = focused + 1;
        while (true) {
            const can_left = lo > 0;
            const can_right = hi < count;
            if (!can_left and !can_right) break;

            const left_dist: usize = if (can_left) focused - (lo - 1) else std.math.maxInt(usize);
            const right_dist: usize = if (can_right) hi - focused else std.math.maxInt(usize);
            const left_fits = can_left and stackTabBlockWidth(tab_w, lo - 1, hi, count) <= space;
            const right_fits = can_right and stackTabBlockWidth(tab_w, lo, hi + 1, count) <= space;

            // Nearest side first; fall back to the other when it does not fit.
            const prefer_left = left_dist < right_dist;
            if (prefer_left) {
                if (left_fits) {
                    lo -= 1;
                } else if (right_fits) {
                    hi += 1;
                } else break;
            } else {
                if (right_fits) {
                    hi += 1;
                } else if (left_fits) {
                    lo -= 1;
                } else break;
            }
        }

        // The focused tab alone may exceed the space (very narrow pane or a
        // long title): shrink it so the tab bar keeps its shape.
        var focused_width = tab_w[focused];
        const reserved = stackTabBlockWidth(tab_w, lo, hi, count) - focused_width;
        const max_focused = space -| reserved;
        if (focused_width > max_focused) focused_width = max_focused;

        var used: usize = 0;
        if (lo > 0) {
            try frameStyle(buf, allocator, common.active_palette.dim_fg, false);
            try buf.appendSlice(allocator, "…");
            used += 1;
        }
        // Opening separator: the strip is symmetric, so the first visible tab
        // is preceded by `│` just like the closing one on the right.
        try frameStyle(buf, allocator, common.active_palette.dim_fg, false);
        try buf.appendSlice(allocator, "│");
        used += STACK_STRIP_START_W;
        for (lo..hi) |idx| {
            if (idx > lo) {
                // `│` between tabs; the focused tab keeps its own padding.
                try frameStyle(buf, allocator, common.active_palette.dim_fg, false);
                try buf.appendSlice(allocator, "│");
                used += 1;
            }
            const start_col = screen_x + used;
            if (idx == focused) {
                const pad = focused_width -| 2;
                var elide_buf: [1024]u8 = undefined;
                const display = truncateDisplayWidthMiddle(&elide_buf, bar.titles[idx], pad);
                // Text-only highlight: a background here would touch the tab
                // bar's selected tile immediately above and read as one block.
                try frameStyle(buf, allocator, common.active_palette.emph0, true);
                try buf.appendSlice(allocator, " ");
                try buf.appendSlice(allocator, display);
                var trail = focused_width -| (1 + displayWidth(display));
                while (trail > 0) : (trail -= 1) try buf.appendSlice(allocator, " ");
            } else {
                const display = truncateDisplayWidth(bar.titles[idx], tab_w[idx] -| 2);
                try frameStyle(buf, allocator, common.active_palette.fg, false);
                try buf.appendSlice(allocator, " ");
                try buf.appendSlice(allocator, display);
                var trail = tab_w[idx] -| (1 + displayWidth(display));
                while (trail > 0) : (trail -= 1) try buf.appendSlice(allocator, " ");
            }
            used += if (idx == focused) focused_width else tab_w[idx];
            if (sink) |s| s.add(.{
                .start = start_col,
                .end = screen_x + used,
                .index = idx,
                .visible_id = bar.visible_id,
            });
        }
        if (hi < count) {
            // Elided on the right: close the strip with `│` right after the
            // `…`, so the separator mirrors the opening `│` on the left.
            try frameStyle(buf, allocator, common.active_palette.dim_fg, false);
            try buf.appendSlice(allocator, "…");
            try frameStyle(buf, allocator, border_fg orelse common.active_palette.emph0, true);
            try buf.appendSlice(allocator, STACK_STRIP_END);
            used += STACK_MORE_RIGHT_W;
        } else {
            // Complete strip: close it with `│` so both ends look the same.
            // The window selection above already reserved its column.
            try frameStyle(buf, allocator, border_fg orelse common.active_palette.emph0, true);
            try buf.appendSlice(allocator, STACK_STRIP_END);
            used += STACK_STRIP_END_W;
        }
        return used;
    }

    /// Render a pane frame as VTE escape sequences: top/bottom borders
    /// with title and left/right border characters.
    ///
    /// `border_color` — optional ANSI 256-color index for the frame border.
    /// `null` = default, 11 = yellow (focus), 216 = light orange (hover).
    /// `suffix` — optional right-aligned text on the top border (scroll info).
    /// `stack` — set for the panes of a stack: switches to the double-line top
    /// border and lets the stacked title bar draw either the classic
    /// index/total + title (`.simple`) or one tab per stacked pane (`.tab`).
    /// `tab_sink` — optional collector for the drawn tab spans (mouse clicks).
    pub fn renderFrame(
        output: anytype,
        x: usize,
        y: usize,
        width: usize,
        height: usize,
        title: []const u8,
        stack: ?StackTitleBar,
        suffix: ?[]const u8,
        term_cols: usize,
        term_rows: usize,
        border_color: ?u8,
        tab_sink: ?*StackTabSink,
    ) !void {
        const is_stacked = stack != null;
        const safe_w = if (x < term_cols) @min(width, term_cols - x) else 0;
        const safe_h = if (y < term_rows) @min(height, term_rows - y) else 0;
        if (safe_w < 2 or safe_h < 2) return;

        const allocator = output.allocator;

        // Emit border color prefix if specified
        const color_prefix: []const u8 = if (border_color) |bc|
            try std.fmt.allocPrint(allocator, "\x1b[38;5;{d}m", .{bc})
        else
            "";
        defer if (border_color != null) allocator.free(color_prefix);

        // Top border: "┌─<title>──<suffix>─┐" or "╔═<title>══<suffix>═╗"
        const tl = if (is_stacked) "╔═" else "┌─";
        const tr = if (is_stacked) "═╗" else "─┐";
        const hline = if (is_stacked) "═" else "─";
        var top = std.ArrayList(u8).empty;
        defer top.deinit(allocator);
        try top.appendSlice(allocator, "\x1b[");
        try appendInt(&top, allocator, y + 1);
        try top.appendSlice(allocator, ";");
        try appendInt(&top, allocator, x + 1);
        try top.appendSlice(allocator, "H");
        if (border_color != null) try top.appendSlice(allocator, color_prefix);
        try top.appendSlice(allocator, tl);

        const suffix_len = if (suffix) |s| s.len else 0;
        const suffix_dw = if (suffix) |s| displayWidth(s) else 0;
        const suffix_gap: usize = if (suffix_len > 0) 2 else 0; // " ─" before right border
        const content_width = safe_w -| 4; // minus "┌─" and "─┐"

        // Space the title area may use (the suffix keeps its right-aligned slot).
        const title_area = content_width -| (suffix_dw + suffix_gap);
        var title_used: usize = 0;
        if (stack) |bar| {
            title_used = try appendStackTitle(&top, allocator, bar, title_area, x + 2, border_color, tab_sink);
        } else {
            const title_dw = displayWidth(title);
            if (title_dw <= title_area) {
                if (title.len > 0) try top.appendSlice(allocator, title);
                title_used = title_dw;
            } else {
                var elide_buf: [1024]u8 = undefined;
                const display = truncateDisplayWidthMiddle(&elide_buf, title, title_area);
                try top.appendSlice(allocator, display);
                title_used = displayWidth(display);
            }
        }

        // Dashes fill the space between the title area and the suffix (or right
        // border). `title_used` is a display width, so wide characters and the
        // styled tab segments stay aligned.
        {
            var remaining: usize = content_width -| title_used -| suffix_dw -| suffix_gap;
            while (remaining > 0) : (remaining -= 1) try top.appendSlice(allocator, hline);
        }

        if (suffix) |s| {
            try top.appendSlice(allocator, " ");
            try top.appendSlice(allocator, s);
            try top.appendSlice(allocator, " ");
        }

        try top.appendSlice(allocator, tr);
        try top.appendSlice(allocator, "\x1b[0m");
        try output.write(top.items);

        // Bottom border: "└─<fill>─┘"
        var bottom = std.ArrayList(u8).empty;
        defer bottom.deinit(allocator);
        try bottom.appendSlice(allocator, "\x1b[");
        try appendInt(&bottom, allocator, y + safe_h);
        try bottom.appendSlice(allocator, ";");
        try appendInt(&bottom, allocator, x + 1);
        try bottom.appendSlice(allocator, "H");
        if (border_color != null) try bottom.appendSlice(allocator, color_prefix);
        try bottom.appendSlice(allocator, "└");
        var bw: usize = safe_w -| 2;
        while (bw > 0) : (bw -= 1) try bottom.appendSlice(allocator, "─");
        try bottom.appendSlice(allocator, "┘\x1b[0m");
        try output.write(bottom.items);

        // Left/right borders: │ at each row
        var row_idx: usize = 1;
        while (row_idx < safe_h -| 1) : (row_idx += 1) {
            var side = std.ArrayList(u8).empty;
            defer side.deinit(allocator);
            const ry = y + row_idx + 1;
            const lx = x + 1;
            const rx = x + safe_w;
            try side.appendSlice(allocator, "\x1b[");
            try appendInt(&side, allocator, ry);
            try side.appendSlice(allocator, ";");
            try appendInt(&side, allocator, lx);
            try side.appendSlice(allocator, "H");
            if (border_color != null) try side.appendSlice(allocator, color_prefix);
            try side.appendSlice(allocator, "│\x1b[");
            try appendInt(&side, allocator, ry);
            try side.appendSlice(allocator, ";");
            try appendInt(&side, allocator, rx);
            try side.appendSlice(allocator, "H");
            if (border_color != null) try side.appendSlice(allocator, color_prefix);
            try side.appendSlice(allocator, "│\x1b[0m");
            try output.write(side.items);
        }
    }
};

// ===========================================================================
// Tests
// ===========================================================================


test "zeg server ui components PaneFrame 标题" {
    const title = try PaneFrame.renderTitle(std.testing.allocator, "bash", 20);
    defer std.testing.allocator.free(title);
    try std.testing.expect(title.len > 0);
}

test "zeg server ui components PaneFrame renderFrame 无内存泄漏" {
    // Regression test: renderFrame used to build the cursor-position escapes
    // with `std.fmt.allocPrint` and never free the result, leaking a couple of
    // small allocations per border row on every rendered frame. Running it
    // under `std.testing.allocator` fails the test if any of them leak.
    const Sink = struct {
        allocator: std.mem.Allocator,
        buf: std.ArrayList(u8) = .empty,

        fn write(self: *@This(), bytes: []const u8) !void {
            try self.buf.appendSlice(self.allocator, bytes);
        }
    };
    var sink = Sink{ .allocator = std.testing.allocator };
    defer sink.buf.deinit(std.testing.allocator);

    try PaneFrame.renderFrame(&sink, 2, 1, 24, 6, "bash", null, "SCROLL: 1/2", 80, 24, 11, null);
    try PaneFrame.renderFrame(&sink, 0, 0, 40, 10, "plugin", .{
        .indicator = "☰[1/2]",
        .titles = &.{ "plugin", "shell" },
        .focused = 0,
    }, null, 80, 24, null, null);
    try std.testing.expect(sink.buf.items.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "bash") != null);
}

const FrameSink = struct {
    allocator: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,

    fn write(self: *@This(), bytes: []const u8) !void {
        try self.buf.appendSlice(self.allocator, bytes);
    }
};

/// The top border of a rendered frame (plain text), up to and including `╗`.
/// The side borders are drawn as separate `│` runs, so tests must not look for
/// separator characters in the whole frame text.
fn topBorderOf(plain: []const u8) []const u8 {
    const end = std.mem.indexOf(u8, plain, "╗") orelse return plain;
    return plain[0 .. end + "╗".len];
}

/// Render a stacked frame's top border and return its plain (SGR-stripped) text.
fn renderStackFrame(
    alloc: std.mem.Allocator,
    sink: *FrameSink,
    spans: *StackTabSink,
    titles: []const []const u8,
    focused: usize,
    width: usize,
) ![]u8 {
    var ind_buf: [32]u8 = undefined;
    const indicator = try std.fmt.bufPrint(&ind_buf, "│ [{d}/{d}]", .{ focused + 1, titles.len });
    sink.buf.clearRetainingCapacity();
    spans.clear();
    try PaneFrame.renderFrame(sink, 0, 0, width, 6, "", .{
        .indicator = indicator,
        .titles = titles,
        .focused = focused,
        .visible_id = 7,
    }, null, 120, 24, null, spans);
    return stripEscapeSequences(alloc, sink.buf.items);
}

test "zeg server ui components PaneFrame stacked tab 模式并列显示并高亮焦点" {
    const alloc = std.testing.allocator;
    var sink = FrameSink{ .allocator = alloc };
    defer sink.buf.deinit(alloc);
    var spans = StackTabSink{};

    const titles = [_][]const u8{ "alpha", "bravo", "charlie" };
    const plain = try renderStackFrame(alloc, &sink, &spans, &titles, 1, 60);
    defer alloc.free(plain);

    const top = topBorderOf(plain);
    try std.testing.expect(std.mem.indexOf(u8, top, "╔═│ [2/3]") != null);
    // The first tab is opened by its own `│`, mirroring the closing one.
    try std.testing.expect(std.mem.indexOf(u8, top, "│ [2/3] │ alpha") != null);
    // A complete strip is closed by a `│` flush against the `═` filler.
    try std.testing.expect(std.mem.indexOf(u8, top, "charlie │═") != null);
    const a = std.mem.indexOf(u8, top, "alpha").?;
    const b = std.mem.indexOf(u8, top, "bravo").?;
    const c = std.mem.indexOf(u8, top, "charlie").?;
    try std.testing.expect(a < b and b < c);

    // The focused tab highlights its text only (emphasis colour + bold, no
    // background) so it does not merge with the tab bar above.
    const p = themes.DEFAULT_PALETTE;
    const active = try std.fmt.allocPrint(alloc, "\x1b[0m\x1b[38;5;{d}m\x1b[1m bravo ", .{p.emph0});
    defer alloc.free(active);
    try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, active) != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "48;5;") == null);
    // Other titles keep the plain frame foreground.
    const inactive = try std.fmt.allocPrint(alloc, "\x1b[38;5;{d}m alpha ", .{p.fg});
    defer alloc.free(inactive);
    try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, inactive) != null);

    // One click span per tab, left to right, tagged with the visible pane id.
    try std.testing.expectEqual(@as(usize, 3), spans.len);
    for (spans.spans[0..spans.len], 0..) |span, i| {
        try std.testing.expectEqual(i, span.index);
        try std.testing.expectEqual(@as(u32, 7), span.visible_id);
        try std.testing.expect(span.start < span.end);
    }
    try std.testing.expect(spans.spans[0].end <= spans.spans[1].start);
    // The spans land right after "╔═", the indicator and the opening `│`.
    try std.testing.expectEqual(@as(usize, 2 + displayWidth("│ [2/3]") + 2), spans.spans[0].start);
    // Click hit-testing resolves the middle tab.
    const hit = spans.hit(7, spans.spans[1].start + 1).?;
    try std.testing.expectEqual(@as(usize, 1), hit.index);
    try std.testing.expect(spans.hit(8, spans.spans[1].start) == null);
}

test "zeg server ui components PaneFrame stacked tab 模式按焦点裁剪并滚动标题" {
    const alloc = std.testing.allocator;
    var sink = FrameSink{ .allocator = alloc };
    defer sink.buf.deinit(alloc);
    var spans = StackTabSink{};

    const titles = [_][]const u8{ "p1", "p2", "p3", "p4", "p5", "p6" };

    // Focus on the first pane: the window starts at the left, the right side
    // is elided (no left marker).
    {
        const plain = try renderStackFrame(alloc, &sink, &spans, &titles, 0, 24);
        defer alloc.free(plain);
        const top = topBorderOf(plain);
        try std.testing.expect(std.mem.indexOf(u8, top, "p1") != null);
        try std.testing.expect(std.mem.indexOf(u8, top, "p2") != null);
        try std.testing.expect(std.mem.indexOf(u8, top, "p3") == null);
        try std.testing.expect(std.mem.indexOf(u8, top, "…") != null);
        // No left elision: the opening `│` sits right after the indicator.
        try std.testing.expect(std.mem.indexOf(u8, top, "│ [1/6] │ p1") != null);
        // Truncated on the right: the `…` is closed by `│` too, so the strip
        // stays symmetric with the opening `│`.
        try std.testing.expect(std.mem.indexOf(u8, top, "…│═") != null);
        try std.testing.expectEqual(@as(usize, 2), spans.len);
        try std.testing.expectEqual(@as(usize, 0), spans.spans[0].index);
        try std.testing.expectEqual(@as(usize, 1), spans.spans[1].index);
    }

    // Switching to the last pane scrolls the window: the far titles are gone,
    // the ones next to the focus are back.
    {
        const plain = try renderStackFrame(alloc, &sink, &spans, &titles, 5, 24);
        defer alloc.free(plain);
        const top = topBorderOf(plain);
        try std.testing.expect(std.mem.indexOf(u8, top, "p5") != null);
        try std.testing.expect(std.mem.indexOf(u8, top, "p6") != null);
        try std.testing.expect(std.mem.indexOf(u8, top, "p1") == null);
        try std.testing.expect(std.mem.indexOf(u8, top, "p2") == null);
        try std.testing.expect(std.mem.indexOf(u8, top, "…") != null);
        // Left-elided: `…` is followed by the opening `│` of the first
        // visible tab (`…│ p5`).
        try std.testing.expect(std.mem.indexOf(u8, top, "…│ p5") != null);
        // The strip ends at the last tab and stays complete on the right, so
        // the closing `│` is drawn flush against the filler.
        try std.testing.expect(std.mem.indexOf(u8, top, "p6 │═") != null);
        try std.testing.expectEqual(@as(usize, 2), spans.len);
        try std.testing.expectEqual(@as(usize, 4), spans.spans[0].index);
        try std.testing.expectEqual(@as(usize, 5), spans.spans[1].index);
    }

    // Focus in the middle of a long stack: the window is centred on the focus
    // and both sides are elided. One column wider than the cases above because
    // the left `…` and the opening `│` now both cost a column.
    {
        const plain = try renderStackFrame(alloc, &sink, &spans, &titles, 2, 25);
        defer alloc.free(plain);
        const top = topBorderOf(plain);
        try std.testing.expect(std.mem.indexOf(u8, top, "p3") != null);
        try std.testing.expect(std.mem.indexOf(u8, top, "p4") != null);
        try std.testing.expect(std.mem.indexOf(u8, top, "p1") == null);
        try std.testing.expect(std.mem.indexOf(u8, top, "p6") == null);
        try std.testing.expect(std.mem.indexOf(u8, top, "…│ p3") != null);
        try std.testing.expect(std.mem.indexOf(u8, top, "…│═") != null);
        try std.testing.expectEqual(@as(usize, 2), spans.len);
        try std.testing.expectEqual(@as(usize, 2), spans.spans[0].index);
    }

    // A wide bar shows every title and no elision marker.
    {
        const plain = try renderStackFrame(alloc, &sink, &spans, &titles, 3, 120);
        defer alloc.free(plain);
        const top = topBorderOf(plain);
        for (titles) |t| try std.testing.expect(std.mem.indexOf(u8, top, t) != null);
        try std.testing.expect(std.mem.indexOf(u8, top, "…") == null);
        try std.testing.expect(std.mem.indexOf(u8, top, "│ [4/6] │ p1") != null);
        try std.testing.expect(std.mem.indexOf(u8, top, "p6 │═") != null);
        try std.testing.expectEqual(@as(usize, 6), spans.len);
    }
}


test "zeg server ui components PaneFrame 窄标题省略中间保留文件名" {
    const title = "Vim: /Users/demo/works/zeg/src/file_tree.zig";
    const rendered = try PaneFrame.renderTitle(std.testing.allocator, title, 40);
    defer std.testing.allocator.free(rendered);
    try std.testing.expect(std.mem.endsWith(u8, rendered, "file_tree.zig "));
    try std.testing.expect(std.mem.indexOf(u8, rendered, "…") != null);
}

