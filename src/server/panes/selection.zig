/// Selection — text selection in terminal panes.
///
/// Supports three selection modes: rectangle (block), stream (normal),
/// and line-based selection.

const std = @import("std");
const terminal_character = @import("terminal_character.zig");
const TerminalCharacter = terminal_character.TerminalCharacter;
const grid_mod = @import("grid.zig");
const Grid = grid_mod.Grid;

/// Selection type.
pub const SelectionType = enum {
    /// Normal streaming selection.
    normal,
    /// Rectangular (block) selection.
    rectangle,
    /// Line-based selection.
    line,
};

/// A position on screen.
pub const Position = struct {
    x: usize,
    y: usize,
};

/// Active text selection.
pub const Selection = struct {
    start: Position,
    end: Position,
    selection_type: SelectionType = .normal,
    active: bool = false,

    /// The content of the grid this selection was made on (for comparison).
    grid_cols: usize = 0,
    grid_rows: usize = 0,

    pub fn init(x: usize, y: usize) Selection {
        return Selection{
            .start = .{ .x = x, .y = y },
            .end = .{ .x = x, .y = y },
            .active = true,
        };
    }

    /// Update the selection end point (during drag).
    pub fn update(self: *Selection, x: usize, y: usize) void {
        self.end = .{ .x = x, .y = y };
    }

    /// Get a row from the combined buffer (lines_above + viewport).
    fn getCombinedRow(grid: *const Grid, y: usize) ?*const grid_mod.Row {
        if (y < grid.lines_above.items.len) return &grid.lines_above.items[y];
        const vy = y - grid.lines_above.items.len;
        if (vy < grid.viewport.items.len) return &grid.viewport.items[vy];
        return null;
    }

    /// Cell range (start inclusive, end exclusive) of a word in a combined row.
    pub const WordRange = struct { start: usize, end: usize };

    /// A width-0 cell holding a space is the right half of a wide character,
    /// not a real space. It belongs to the preceding character for selection.
    fn isWideFiller(tc: TerminalCharacter) bool {
        return tc.width == 0 and tc.character == ' ';
    }

    /// Whether `ch` separates words for double-click selection.
    ///
    /// Whitespace and punctuation (including CJK/fullwidth forms) are
    /// separators; a run of non-separator characters between them is selected
    /// as one unit. This makes a Chinese clause between `，。！？` selectable
    /// without splitting every character, while still splitting English text
    /// on spaces/punctuation. `_` stays a word character.
    ///
    /// `std.unicode` has no general-category tables, so the Unicode ranges are
    /// spelled out (General Punctuation, Supplemental Punctuation, CJK
    /// Symbols and Punctuation, CJK/fullwidth forms, vertical forms).
    pub fn isWordSeparator(ch: u21) bool {
        if (ch < 0x80) {
            return switch (ch) {
                ' ', '\t', '\n', '\r', 0x0b, 0x0c => true,
                '!', '"', '#', '$', '%', '&', '\'', '(', ')', '*', '+', ',', '-', '.', '/',
                ':', ';', '<', '=', '>', '?', '@', '[', '\\', ']', '^', '`', '{', '|', '}', '~' => true,
                else => false,
            };
        }
        return switch (ch) {
            0x00A0, 0x00AB, 0x00BB, 0x1680, 0x200B, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000 => true,
            0x2000...0x200A => true,
            0x2010...0x2027 => true,
            0x2030...0x205E => true,
            0x2E00...0x2E7F => true,
            0x3001...0x303F => true,
            0xFE10...0xFE1F => true,
            0xFE30...0xFE6F => true,
            0xFF01...0xFF0F => true,
            0xFF1A...0xFF20 => true,
            0xFF3B...0xFF40 => true,
            0xFF5B...0xFF65 => true,
            0xFFE0...0xFFEE => true,
            else => false,
        };
    }

    /// Word (or single separator) bounds around `(x, y)` in the combined
    /// buffer. Used by double-click selection; returns null for an empty row.
    pub fn wordBoundsAt(grid: *const Grid, x: usize, y: usize) ?WordRange {
        const row = getCombinedRow(grid, y) orelse return null;
        const len = row.chars.items.len;
        if (len == 0) return null;

        var xi = @min(x, len - 1);
        // Clicking the right half of a wide character selects that character.
        while (xi > 0 and isWideFiller(row.chars.items[xi])) xi -= 1;

        const cell = row.chars.items[xi];
        const width: usize = @max(cell.width, 1);

        if (isWordSeparator(cell.character)) {
            // Select just the punctuation/space cell (plus a wide char's filler).
            var end = xi + width;
            while (end < len and isWideFiller(row.chars.items[end])) end += 1;
            return .{ .start = xi, .end = end };
        }

        var start = xi;
        while (start > 0) {
            const prev = row.chars.items[start - 1];
            if (isWideFiller(prev)) {
                start -= 1;
                continue;
            }
            if (isWordSeparator(prev.character)) break;
            start -= 1;
        }

        var end = xi + width;
        while (end < len) {
            const next = row.chars.items[end];
            if (isWideFiller(next)) {
                end += 1;
                continue;
            }
            if (isWordSeparator(next.character)) break;
            end += 1;
        }
        if (end <= start) end = @min(start + 1, len);
        return .{ .start = start, .end = end };
    }

    /// Get the selected text from a grid (supports combined buffer: lines_above + viewport).
    pub fn getSelectedText(self: *Selection, grid: *const Grid, allocator: std.mem.Allocator) ![]u8 {
        if (!self.active) return &[_]u8{};

        var result = std.ArrayList(u8).empty;
        errdefer result.deinit(allocator);

        const min_y = @min(self.start.y, self.end.y);
        const max_y = @max(self.start.y, self.end.y);
        const min_x = @min(self.start.x, self.end.x);
        const max_x = @max(self.start.x, self.end.x);
        const total_rows = grid.lines_above.items.len + grid.viewport.items.len;

        switch (self.selection_type) {
            .normal => {
                // Determine if selection is forward (top-left to bottom-right) or backward
                const forward = self.start.y < self.end.y or
                    (self.start.y == self.end.y and self.start.x <= self.end.x);
                var y = min_y;
                while (y <= max_y) : (y += 1) {
                    const row = getCombinedRow(grid, y) orelse break;
                    const anchor_y = if (forward) self.start.y else self.end.y;
                    const anchor_x = if (forward) self.start.x else self.end.x;
                    const terminal_y = if (forward) self.end.y else self.start.y;
                    const terminal_x = if (forward) self.end.x else self.start.x;
                    const x_start: usize = if (y == anchor_y) anchor_x else 0;
                    const x_end: usize = if (y == terminal_y) terminal_x else row.chars.items.len;
                    var x = x_start;
                    while (x < x_end and x < row.chars.items.len) : (x += 1) {
                        const tc = row.chars.items[x];
                        if (isWideFiller(tc)) continue;
                        if (tc.character == ' ') {
                            try result.append(allocator, ' ');
                        } else {
                            var buf: [4]u8 = undefined;
                            const len = std.unicode.utf8Encode(tc.character, &buf) catch 0;
                            try result.appendSlice(allocator, buf[0..len]);
                        }
                    }
                    if (y < max_y) try result.append(allocator, '\n');
                }
            },
            .rectangle => {
                var y = min_y;
                while (y <= max_y) : (y += 1) {
                    const row = getCombinedRow(grid, y) orelse break;
                    var x = min_x;
                    while (x <= max_x and x < row.chars.items.len) : (x += 1) {
                        const tc = row.chars.items[x];
                        if (isWideFiller(tc)) continue;
                        if (tc.character == ' ') {
                            try result.append(allocator, ' ');
                        } else {
                            var buf: [4]u8 = undefined;
                            const len = std.unicode.utf8Encode(tc.character, &buf) catch 0;
                            try result.appendSlice(allocator, buf[0..len]);
                        }
                    }
                    if (y < max_y) try result.append(allocator, '\n');
                }
            },
            .line => {
                var y: usize = 0;
                while (y < total_rows) : (y += 1) {
                    const row = getCombinedRow(grid, y) orelse break;
                    for (row.chars.items) |*tc| {
                        if (isWideFiller(tc.*)) continue;
                        if (tc.character == ' ') {
                            try result.append(allocator, ' ');
                        } else {
                            var buf: [4]u8 = undefined;
                            const len = std.unicode.utf8Encode(tc.character, &buf) catch 0;
                            try result.appendSlice(allocator, buf[0..len]);
                        }
                    }
                    try result.append(allocator, '\n');
                }
            },
        }

        return result.toOwnedSlice(allocator);
    }

    /// Clear the selection.
    pub fn clear(self: *Selection) void {
        self.active = false;
        self.start = .{ .x = 0, .y = 0 };
        self.end = .{ .x = 0, .y = 0 };
    }

    /// Toggle between selection types.
    pub fn toggleType(self: *Selection) void {
        self.selection_type = switch (self.selection_type) {
            .normal => .rectangle,
            .rectangle => .line,
            .line => .normal,
        };
    }
};

// ===========================================================================
// Tests
// ===========================================================================

test "zeg server panes selection Selection 创建" {
    const sel = Selection.init(5, 3);
    try std.testing.expect(sel.active);
    try std.testing.expectEqual(@as(usize, 5), sel.start.x);
    try std.testing.expectEqual(@as(usize, 3), sel.start.y);
}

test "zeg server panes selection 更新终点" {
    var sel = Selection.init(0, 0);
    sel.update(10, 5);
    try std.testing.expectEqual(@as(usize, 10), sel.end.x);
    try std.testing.expectEqual(@as(usize, 5), sel.end.y);
}

test "zeg server panes selection 清除" {
    var sel = Selection.init(3, 3);
    sel.clear();
    try std.testing.expect(!sel.active);
}

test "zeg server panes selection 模式切换" {
    var sel = Selection.init(0, 0);
    try std.testing.expectEqual(.normal, sel.selection_type);
    sel.toggleType();
    try std.testing.expectEqual(.rectangle, sel.selection_type);
    sel.toggleType();
    try std.testing.expectEqual(.line, sel.selection_type);
}

test "zeg server panes selection 双击词边界 ascii" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 40, 3);
    defer grid.deinit();
    grid.writeString("hello, world!");

    const hello = Selection.wordBoundsAt(&grid, 2, 0).?;
    try std.testing.expectEqual(@as(usize, 0), hello.start);
    try std.testing.expectEqual(@as(usize, 5), hello.end);
    var sel = Selection.init(hello.start, 0);
    sel.update(hello.end, 0);
    const text = try sel.getSelectedText(&grid, allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("hello", text);

    const comma = Selection.wordBoundsAt(&grid, 5, 0).?;
    try std.testing.expectEqual(@as(usize, 5), comma.start);
    try std.testing.expectEqual(@as(usize, 6), comma.end);

    const world = Selection.wordBoundsAt(&grid, 8, 0).?;
    try std.testing.expectEqual(@as(usize, 7), world.start);
    try std.testing.expectEqual(@as(usize, 12), world.end);
    const text2 = blk: {
        var s2 = Selection.init(world.start, 0);
        s2.update(world.end, 0);
        break :blk try s2.getSelectedText(&grid, allocator);
    };
    defer allocator.free(text2);
    try std.testing.expectEqualStrings("world", text2);
}

test "zeg server panes selection 彩色行复制为纯文本" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 40, 3);
    defer grid.deinit();
    // Feed the ANSI bytes through the VTE parser (writeString is plain text).
    for ("\x1b[31mRED\x1b[0m \x1b[48;5;236mBG\x1b[49m \x1b]8;;http://example.com\x1b\\LINK\x1b]8;;\x1b\\") |byte| {
        grid.processByte(byte);
    }

    var sel = Selection.init(0, 0);
    sel.update(11, 0);
    const text = try sel.getSelectedText(&grid, allocator);
    defer allocator.free(text);
    // Colours, background and the OSC 8 hyperlink are grid styles, not text:
    // the selection contains only the visible characters.
    try std.testing.expectEqualStrings("RED BG LINK", text);
    try std.testing.expect(std.mem.indexOfScalar(u8, text, 0x1b) == null);
}

test "zeg server panes selection 双击词边界 中文标点与宽字符" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 60, 3);
    defer grid.deinit();
    grid.writeString("今天天气很好，我们出去玩吧！");

    // Locate the punctuation/next clause without assuming cell widths.
    var comma_x: usize = 0;
    var we_x: usize = 0;
    for (grid.viewport.items[0].chars.items, 0..) |tc, idx| {
        if (tc.character == '，') comma_x = idx;
        if (tc.character == '我') we_x = idx;
    }

    // Clicking inside the first clause selects it as a whole (wide-char
    // fillers must not turn into spaces in the copied text).
    const first = Selection.wordBoundsAt(&grid, 1, 0).?;
    var sel = Selection.init(first.start, 0);
    sel.update(first.end, 0);
    const text = try sel.getSelectedText(&grid, allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("今天天气很好", text);

    // Punctuation selects just itself.
    const comma = Selection.wordBoundsAt(&grid, comma_x, 0).?;
    var sel_comma = Selection.init(comma.start, 0);
    sel_comma.update(comma.end, 0);
    const comma_text = try sel_comma.getSelectedText(&grid, allocator);
    defer allocator.free(comma_text);
    try std.testing.expectEqualStrings("，", comma_text);

    // Clicking in the second clause selects up to the next punctuation.
    const second = Selection.wordBoundsAt(&grid, we_x, 0).?;
    var sel_second = Selection.init(second.start, 0);
    sel_second.update(second.end, 0);
    const second_text = try sel_second.getSelectedText(&grid, allocator);
    defer allocator.free(second_text);
    try std.testing.expectEqualStrings("我们出去玩吧", second_text);
}

test "zeg server panes selection 双击词边界 空格分隔中文" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 40, 3);
    defer grid.deinit();
    grid.writeString("中文 测试");

    const first = Selection.wordBoundsAt(&grid, 0, 0).?;
    var sel = Selection.init(first.start, 0);
    sel.update(first.end, 0);
    const text = try sel.getSelectedText(&grid, allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("中文", text);

    const second = Selection.wordBoundsAt(&grid, 5, 0).?;
    var sel2 = Selection.init(second.start, 0);
    sel2.update(second.end, 0);
    const text2 = try sel2.getSelectedText(&grid, allocator);
    defer allocator.free(text2);
    try std.testing.expectEqualStrings("测试", text2);
}

test "zeg server panes selection 获取文本" {
    var grid = try Grid.init(std.testing.allocator, 80, 5);
    defer grid.deinit();

    grid.writeString("Hello");
    grid.lineFeed();
    grid.writeString("World");

    var sel = Selection.init(0, 0);
    sel.update(4, 1);

    const text = try sel.getSelectedText(&grid, std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expect(text.len > 0);
}
