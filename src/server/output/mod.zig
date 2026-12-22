/// Output — terminal output rendering and VTE serialization.
///
/// Produces ANSI escape sequences for rendering pane content to clients.

const std = @import("std");
const TerminalCharacter = @import("../panes/terminal_character.zig").TerminalCharacter;
const CharacterStyles = @import("../panes/terminal_character.zig").CharacterStyles;
const AnsiCode = @import("../panes/terminal_character.zig").AnsiCode;

// ---------------------------------------------------------------------------
// SGR helpers
// ---------------------------------------------------------------------------

fn writeSgrNum(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, num: u8) !void {
    if (num >= 100) {
        try buf.appendSlice(allocator, &[_]u8{
            '0' + (num / 100),
            '0' + ((num / 10) % 10),
            '0' + (num % 10),
        });
    } else if (num >= 10) {
        try buf.appendSlice(allocator, &[_]u8{ '0' + (num / 10), '0' + (num % 10) });
    } else {
        try buf.append(allocator, '0' + num);
    }
}

fn writeSgrColor(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, prefix: u8, color: AnsiCode) !void {
    switch (color) {
        .named_color => |nc| {
            const idx: u8 = @intFromEnum(nc);
            try buf.appendSlice(allocator, "\x1b[");
            if (idx < 8) {
                const base: u8 = if (prefix == 38) 30 else 40;
                try writeSgrNum(buf, allocator, base + idx);
            } else {
                const base: u8 = if (prefix == 38) 90 else 100;
                try writeSgrNum(buf, allocator, base + (idx - 8));
            }
            try buf.append(allocator, 'm');
        },
        .color_index => |idx| {
            try buf.appendSlice(allocator, "\x1b[");
            try buf.appendSlice(allocator, &[_]u8{ '0' + (prefix / 10), '0' + (prefix % 10), ';', '5', ';' });
            try writeSgrNum(buf, allocator, @intCast(idx));
            try buf.append(allocator, 'm');
        },
        .rgb_code => |rgb| {
            try buf.appendSlice(allocator, "\x1b[");
            try buf.appendSlice(allocator, &[_]u8{ '0' + (prefix / 10), '0' + (prefix % 10), ';', '2', ';' });
            try writeSgrNum(buf, allocator, rgb[0]);
            try buf.append(allocator, ';');
            try writeSgrNum(buf, allocator, rgb[1]);
            try buf.append(allocator, ';');
            try writeSgrNum(buf, allocator, rgb[2]);
            try buf.append(allocator, 'm');
        },
        .reset => {
            try buf.appendSlice(allocator, "\x1b[");
            const code: u8 = if (prefix == 38) 39 else 49;
            try writeSgrNum(buf, allocator, code);
            try buf.append(allocator, 'm');
        },
        .on, .underline => {},
    }
}

/// Serialize CharacterStyles into SGR codes.
pub fn serializeStyles(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, styles: *const CharacterStyles) !void {
    try buf.appendSlice(allocator, "\x1b[0m");

    if (styles.bold) |c| if (c == .on) try buf.appendSlice(allocator, "\x1b[1m");
    if (styles.dim) |c| if (c == .on) try buf.appendSlice(allocator, "\x1b[2m");
    if (styles.italic) |c| if (c == .on) try buf.appendSlice(allocator, "\x1b[3m");
    if (styles.underline) |c| if (c == .on) try buf.appendSlice(allocator, "\x1b[4m");
    if (styles.slow_blink) |c| if (c == .on) try buf.appendSlice(allocator, "\x1b[5m");
    if (styles.fast_blink) |c| if (c == .on) try buf.appendSlice(allocator, "\x1b[6m");
    if (styles.reverse) |c| if (c == .on) try buf.appendSlice(allocator, "\x1b[7m");
    if (styles.hidden) |c| if (c == .on) try buf.appendSlice(allocator, "\x1b[8m");
    if (styles.strike) |c| if (c == .on) try buf.appendSlice(allocator, "\x1b[9m");

    if (styles.foreground) |fg| try writeSgrColor(buf, allocator, 38, fg);
    if (styles.background) |bg| try writeSgrColor(buf, allocator, 48, bg);
}

fn writeCodepoint(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, cp: u21) !void {
    if (cp < 0x80) {
        try buf.append(allocator, @as(u8, @intCast(cp)));
    } else if (cp < 0x800) {
        try buf.appendSlice(allocator, &[_]u8{
            @as(u8, 0xC0) | @as(u8, @intCast(cp >> 6)),
            @as(u8, 0x80) | @as(u8, @intCast(cp & 0x3F)),
        });
    } else if (cp < 0x10000) {
        try buf.appendSlice(allocator, &[_]u8{
            @as(u8, 0xE0) | @as(u8, @intCast(cp >> 12)),
            @as(u8, 0x80) | @as(u8, @intCast((cp >> 6) & 0x3F)),
            @as(u8, 0x80) | @as(u8, @intCast(cp & 0x3F)),
        });
    } else {
        // 4-byte UTF-8 for supplementary plane (emoji, etc.)
        try buf.appendSlice(allocator, &[_]u8{
            @as(u8, 0xF0) | @as(u8, @intCast((cp >> 18) & 0x07)),
            @as(u8, 0x80) | @as(u8, @intCast((cp >> 12) & 0x3F)),
            @as(u8, 0x80) | @as(u8, @intCast((cp >> 6) & 0x3F)),
            @as(u8, 0x80) | @as(u8, @intCast(cp & 0x3F)),
        });
    }
}

/// Write a character codepoint (UTF-8) to the buffer, handling
/// newline/tab as single-byte literals.
/// Width-0 cells are skipped — the terminal emulator renders the wide
/// character across both cells and advances its cursor by 2.
fn writeCharacterCodepoint(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, char: *const TerminalCharacter) !void {
    if (char.width == 0) return;
    switch (char.character) {
        '\n' => try buf.appendSlice(allocator, "\n"),
        '\t' => try buf.appendSlice(allocator, "\t"),
        else => try writeCodepoint(buf, allocator, char.character),
    }
}

/// Serialize a row as: cursor position + character cells with delta-encoded
/// SGR styles. Only emits style changes when adjacent characters differ,
/// avoiding the per-character full reset that zeg avoids.
///
/// `row_cols` is the number of display cells the row owns (the pane's content
/// width). Everything after the characters is blanked with spaces up to that
/// width and never further: a tiled pane shares its terminal rows with the
/// panes to its right, so erasing to the end of the *line* (`\x1b[0K`) would
/// wipe this pane's own right border and every cell of its neighbour, which
/// then has to be repainted later in the same frame. A terminal that does not
/// buffer a frame (i.e. ignores DECSET 2026) shows that erase/repaint cycle as
/// a flicker of the border(s) between panes — very visible while a full-screen
/// app (`pi`) streams dozens of frames per second.
pub fn serializeRow(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, chars: []const TerminalCharacter, row: usize, col_start: usize, row_cols: usize) !void {
    const r1 = row + 1;
    const c1 = col_start + 1;
    var pos_buf: [64]u8 = undefined;
    const pos = try std.fmt.bufPrint(&pos_buf, "\x1b[{d};{d}H", .{ r1, c1 });
    try buf.appendSlice(allocator, pos);

    var prev_styles: ?CharacterStyles = null;
    var cells: usize = 0;
    for (chars) |*c| {
        if (c.width == 0) continue;

        const need_styles = if (prev_styles) |ps| !ps.eql(c.styles) else true;
        if (need_styles) {
            try serializeStyles(buf, allocator, &c.styles);
            prev_styles = c.styles;
        }

        switch (c.character) {
            '\n' => try buf.appendSlice(allocator, "\n"),
            '\t' => try buf.appendSlice(allocator, "\t"),
            else => try writeCodepoint(buf, allocator, c.character),
        }
        cells += c.width;
    }

    // Clear the remainder of the row so ghost characters from a previous render
    // on the same terminal row (e.g. after a resize) do not persist.
    try appendRowClear(buf, allocator, row_cols -| cells);
}

/// Blank `count` cells from the cursor without moving it.
///
/// `ECH` (`CSI n X`) is used instead of spaces for a reason: spaces move the
/// host cursor, and a frame repaints every row of every pane, so the visible
/// cursor would be dragged to the right edge of each row and back to the caret
/// once per frame — a cursor that jumps and flickers on every keystroke, click
/// or streamed chunk. `ECH` leaves the cursor where the text ended (it is also
/// what `erase-to-end-of-line` did before, without touching the neighbour
/// pane). Reset SGR first: the erased cells keep the *current* background, so
/// an active background (pi's input line, a selection) would otherwise bleed
/// into the rest of the row.
fn appendRowClear(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, count: usize) !void {
    try buf.appendSlice(allocator, "\x1b[0m");
    if (count == 0) return;
    var seq_buf: [32]u8 = undefined;
    const seq = try std.fmt.bufPrint(&seq_buf, "\x1b[{d}X", .{count});
    try buf.appendSlice(allocator, seq);
}

/// Position at `row`/`col_start` and blank exactly `row_cols` cells (a row with
/// no content to draw). Same reasoning as `serializeRow`: never erase past the
/// pane's own columns.
pub fn blankRow(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, row: usize, col_start: usize, row_cols: usize) !void {
    var pos_buf: [64]u8 = undefined;
    const pos = try std.fmt.bufPrint(&pos_buf, "\x1b[{d};{d}H", .{ row + 1, col_start + 1 });
    try buf.appendSlice(allocator, pos);
    try appendRowClear(buf, allocator, row_cols);
}

/// Full screen clear (reset cursor to home).
pub fn clearScreen(buf: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    try buf.appendSlice(allocator, "\x1b[2J\x1b[H");
}

/// Switch to alternative screen buffer.
pub fn enterAltScreen(buf: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    try buf.appendSlice(allocator, "\x1b[?1049h");
}

/// Switch back from alternative screen buffer.
pub fn leaveAltScreen(buf: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    try buf.appendSlice(allocator, "\x1b[?1049l");
}

// ---------------------------------------------------------------------------
// Output — per-frame render buffer
// ---------------------------------------------------------------------------

/// Output accumulates VTE escape sequences for one render frame.
pub const Output = struct {
    buffer: std.ArrayList(u8),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) Output {
        return .{ .buffer = .empty, .allocator = allocator };
    }

    pub fn deinit(self: *Output) void {
        self.buffer.deinit(self.allocator);
    }

    pub fn write(self: *Output, bytes: []const u8) !void {
        try self.buffer.appendSlice(self.allocator, bytes);
    }

    pub fn writeRow(self: *Output, chars: []const TerminalCharacter, row: usize, col_start: usize, row_cols: usize) !void {
        try serializeRow(&self.buffer, self.allocator, chars, row, col_start, row_cols);
    }

    pub fn writeBlankRow(self: *Output, row: usize, col_start: usize, row_cols: usize) !void {
        try blankRow(&self.buffer, self.allocator, row, col_start, row_cols);
    }

    pub fn writeClearScreen(self: *Output) !void {
        try clearScreen(&self.buffer, self.allocator);
    }

    pub fn toOwnedSlice(self: *Output) ![]u8 {
        return self.buffer.toOwnedSlice(self.allocator);
    }

    pub fn reset(self: *Output) void {
        self.buffer.clearRetainingCapacity();
    }
};

test "zeg server output VTE clear screen" {
    var out = Output.init(std.testing.allocator);
    defer out.deinit();
    try out.writeClearScreen();
    try std.testing.expect(out.buffer.items.len > 0);
}

test "zeg server output VTE row serialization" {
    var chars = [_]TerminalCharacter{
        .{ .character = 'H', .styles = .{} },
        .{ .character = 'i', .styles = .{} },
    };
    var out = Output.init(std.testing.allocator);
    defer out.deinit();
    try out.writeRow(&chars, 0, 0, 10);
    try std.testing.expect(out.buffer.items.len > 0);
    // The blanking of the rest of the row must be preceded by an SGR reset so
    // the current (possibly non-default) background does not bleed into it, and
    // it must stop at the row's own columns (no erase-to-end-of-line).
    try std.testing.expect(std.mem.indexOf(u8, out.buffer.items, "\x1b[0m") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.buffer.items, "\x1b[K") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.buffer.items, "\x1b[8X") != null);
}

test "zeg server output 行尾只补空格不擦到 EOL" {
    // A pane with another pane to its right must clear only its own cells:
    // `\x1b[0K` would wipe its right border and the whole neighbour row, and
    // repainting both is visible as a flicker on terminals that do not buffer a
    // frame (no DECSET 2026) while a full-screen app streams.
    var chars = [_]TerminalCharacter{
        .{ .character = 'a', .styles = .{} },
        .{ .character = 'b', .styles = .{} },
    };
    var out = Output.init(std.testing.allocator);
    defer out.deinit();
    try out.writeRow(&chars, 0, 0, 10);
    const bytes = out.buffer.items;
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[K") == null);
    // ECH blanks the 8 remaining cells and leaves the cursor on the cell after
    // the text (spaces would drag the visible cursor to the pane's right edge).
    try std.testing.expect(std.mem.endsWith(u8, bytes, "\x1b[0m\x1b[8X"));

    // A row that still fills the pane emits no padding at all.
    var out2 = Output.init(std.testing.allocator);
    defer out2.deinit();
    try out2.writeRow(&chars, 0, 0, 2);
    try std.testing.expect(std.mem.endsWith(u8, out2.buffer.items, "\x1b[0m"));

    // Blank rows follow the same rule: exactly the pane's cells, no `\x1b[K`.
    var out3 = Output.init(std.testing.allocator);
    defer out3.deinit();
    try out3.writeBlankRow(2, 1, 4);
    try std.testing.expectEqualStrings("\x1b[3;2H\x1b[0m\x1b[4X", out3.buffer.items);
}

test "zeg server output VTE style serialization" {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(std.testing.allocator);

    var styles = CharacterStyles{};
    styles.bold = AnsiCode{ .on = {} };
    try serializeStyles(&buf, std.testing.allocator, &styles);

    try std.testing.expect(std.mem.indexOf(u8, buf.items, "1") != null);
}

test "zeg server output VTE colored row" {
    var styles = CharacterStyles{};
    styles.bold = AnsiCode{ .on = {} };
    styles.foreground = AnsiCode{ .named_color = .red };

    var chars = [_]TerminalCharacter{
        .{ .character = 'X', .styles = styles },
    };
    var out = Output.init(std.testing.allocator);
    defer out.deinit();
    try out.writeRow(&chars, 3, 5, 10);
    try std.testing.expect(out.buffer.items.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, out.buffer.items, "4;6") != null);
}

test "zeg server output reset and reuse" {
    var out = Output.init(std.testing.allocator);
    defer out.deinit();
    try out.write("hello");
    try std.testing.expect(out.buffer.items.len > 0);
    out.reset();
    try std.testing.expectEqual(@as(usize, 0), out.buffer.items.len);
}
