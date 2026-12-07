/// Terminal pane — wrapper around Grid with pane-level operations.
///
/// A TerminalPane encapsulates a Grid and adds pane-level metadata:
/// pane_id, title, PID, coordinate tracking, scroll offset, etc.
const std = @import("std");
const grid_mod = @import("grid.zig");
const terminal_character = @import("terminal_character.zig");
const Grid = grid_mod.Grid;
const Row = grid_mod.Row;
const TerminalCharacter = terminal_character.TerminalCharacter;
const SearchState = @import("search.zig").SearchState;
const SearchResult = @import("search.zig").SearchResult;
const Selection = @import("selection.zig").Selection;
const utils = @import("utils");

/// Terminal pane: grid + metadata.
pub const TerminalPane = struct {
    allocator: std.mem.Allocator,
    grid: Grid,
    id: u32,
    pid: u32 = 0,
    title: []const u8 = "",
    /// Number of lines scrolled up from the bottom (0 = normal view).
    scroll_offset: usize = 0,
    /// Whether this pane is in alt screen mode (disables scrollback).
    alt_screen_active: bool = false,
    /// Terminal mode flags cached from grid.
    mouse_reporting: bool = false,
    /// Which mouse events the application subscribed to (from the grid).
    mouse_tracking: grid_mod.MouseTracking = .off,
    /// Mouse encoding requested (1005/1006) (from the grid).
    mouse_mode: grid_mod.MouseMode = .no_encoding,
    bracketed_paste: bool = false,
    /// Cursor visibility.
    cursor_hidden: bool = false,
    /// Search state for text search within this pane.
    search_state: SearchState,
    /// Active text selection, if any.
    selection: ?Selection = null,
    /// Copy mode cursor — position in combined buffer (lines_above + viewport).
    copy_cursor: ?CopyCursor = null,
    /// Whether this pane was spawned with an explicit command (vs a plain shell).
    is_command_pane: bool = false,
    /// Absolute path of the file this pane was opened to edit (`zeg edit`),
    /// empty for other panes. Used to focus an already-open editor instead of
    /// spawning a second one for the same file.
    opened_file: []const u8 = "",
    /// Whether the pane should close when its command exits (`--close-on-exit`).
    close_on_exit: bool = false,
    /// Transient Help overlay: keep its viewport pinned to the oldest output
    /// while `zeg --help` streams in, so the pane opens at the start instead of
    /// showing the tail.
    is_help_overlay: bool = false,
    /// Whether the pane's process has exited (held panes keep the UI visible).
    exited: bool = false,
    /// Exit status of the pane's process, if it exited.
    exit_status: ?i32 = null,

    pub const CopyCursor = struct {
        x: usize,
        y: usize,
    };

    pub fn init(allocator: std.mem.Allocator, id: u32, cols: usize, rows: usize) !TerminalPane {
        return TerminalPane{
            .allocator = allocator,
            // A pane can be laid out at zero size for a moment (a split being
            // dragged, a hidden floating pane); a grid needs at least 1x1 so
            // its scroll region and tab stops stay valid.
            .grid = try Grid.init(allocator, @max(cols, 1), @max(rows, 1)),
            .id = id,
            .title = "",
            .search_state = SearchState.init(allocator),
        };
    }

    pub fn deinit(self: *TerminalPane) void {
        self.grid.deinit();
        self.search_state.deinit();
        if (self.title.len > 0) self.allocator.free(self.title);
        if (self.opened_file.len > 0) self.allocator.free(self.opened_file);
    }

    /// Resize the pane.
    pub fn resize(self: *TerminalPane, cols: usize, rows: usize) void {
        self.grid.resize(cols, rows);
    }

    /// Process bytes from the PTY.
    pub fn processBytes(self: *TerminalPane, bytes: []const u8) void {
        self.grid.processString(bytes);
        // Sync cached state
        self.alt_screen_active = self.grid.use_alt_screen;
        self.mouse_reporting = self.grid.mouse_reporting;
        self.mouse_tracking = self.grid.mouse_tracking;
        self.mouse_mode = self.grid.mouse_mode;
        self.bracketed_paste = self.grid.bracketed_paste_mode;
        self.cursor_hidden = self.grid.cursor_hidden;
    }

    /// Set the pane title (saves previous title for undo). Titles are capped
    /// at MAX_TITLE_CHARS, like tab names and the session title. Over-long
    /// pane titles elide their middle (`Vim: /Users…/file_tree.zig`) so the
    /// file name stays visible even when the path prefix is long.
    pub fn setTitle(self: *TerminalPane, new_title: []const u8) void {
        if (self.title.len > 0) self.allocator.free(self.title);
        self.title = "";
        self.title = utils.data.truncateTitleMiddleAlloc(
            self.allocator,
            new_title,
            utils.data.MAX_TITLE_CHARS,
        ) catch return;
    }

    /// Undo the last title change.
    pub fn undoRename(self: *TerminalPane) void {
        if (self.title.len > 0) {
            self.allocator.free(self.title);
        }
        self.title = "";
    }

    /// Remember the file this pane edits (copied; empty clears it).
    pub fn setOpenedFile(self: *TerminalPane, path: []const u8) void {
        if (self.opened_file.len > 0) self.allocator.free(self.opened_file);
        self.opened_file = if (path.len > 0) self.allocator.dupe(u8, path) catch "" else "";
    }

    /// Get the visible viewport text.
    pub fn getVisibleText(self: *TerminalPane, allocator: std.mem.Allocator) ![]u8 {
        return self.grid.getViewportText(allocator);
    }

    /// Replace the pane's grid with previously serialized content (one row per
    /// line, split on '\n') for session resurrection, and show the bottom.
    pub fn restoreText(self: *TerminalPane, text: []const u8) void {
        self.grid.restoreText(text);
        self.scroll_offset = 0;
    }

    /// Get the character at a viewport position (accounting for scroll offset).
    pub fn getCell(self: *TerminalPane, x: usize, y: usize, pane_rows: usize) TerminalCharacter {
        _ = pane_rows;
        if (self.scroll_offset > 0) {
            // In scroll mode, show from scrollback buffer
            const lines_above = self.grid.lines_above.items.len;
            const scroll_start = if (self.scroll_offset <= lines_above)
                lines_above - self.scroll_offset
            else
                0;
            // y in viewport that maps to above+viewport
            if (y < self.scroll_offset) {
                // We need to access lines_above
                _ = scroll_start;
                return TerminalCharacter.EMPTY; // Simplified
            }
            return self.grid.getCell(x, y - self.scroll_offset);
        }
        return self.grid.getCell(x, y);
    }

    /// Scroll up by `count` lines.
    pub fn scrollUp(self: *TerminalPane, count: usize) void {
        const max_scroll = self.grid.lines_above.items.len;
        self.scroll_offset = @min(self.scroll_offset + count, max_scroll);
    }

    /// Scroll down by `count` lines.
    pub fn scrollDown(self: *TerminalPane, count: usize) void {
        if (self.scroll_offset >= count) {
            self.scroll_offset -= count;
        } else {
            self.scroll_offset = 0;
        }
    }

    /// Reset scroll offset to bottom.
    pub fn scrollToBottom(self: *TerminalPane) void {
        self.scroll_offset = 0;
    }

    /// Scroll to top.
    pub fn scrollToTop(self: *TerminalPane) void {
        self.scroll_offset = self.grid.lines_above.items.len;
    }

    /// Check if this pane is currently in scroll mode.
    pub fn isScrolling(self: *TerminalPane) bool {
        return self.scroll_offset > 0;
    }

    /// Write a single character directly to the grid.
    pub fn writeCharacter(self: *TerminalPane, char: u21) void {
        self.grid.writeCharacter(char);
    }

    /// Write bytes directly to the grid.
    pub fn writeString(self: *TerminalPane, bytes: []const u8) void {
        self.grid.writeString(bytes);
    }

    /// Write a character at a specific position.
    pub fn writeCharacterAt(self: *TerminalPane, x: usize, y: usize, char: TerminalCharacter) void {
        self.grid.writeCharacterAt(x, y, char);
    }

    /// Clear the pane.
    pub fn clear(self: *TerminalPane) void {
        self.grid.eraseDisplay();
        self.grid.cursor.x = 0;
        self.grid.cursor.y = 0;
        self.scroll_offset = 0;
    }

    /// Display an exit notice in a held pane (command exited, pane kept open).
    /// The PTY process is already gone, so we inject the text directly into the grid.
    pub fn writeExitNotice(self: *TerminalPane, status: ?i32) void {
        // Failed commands keep their output (compile errors, panic messages,
        // shell errors) above the notice. The old unconditional clear erased
        // exactly the information needed to diagnose a failed explorer or
        // command pane. Successful commands still get a clean notice screen.
        const failed = if (status) |code| code != 0 else true;
        if (failed) {
            self.grid.processString("\r\n");
        } else {
            self.clear();
        }

        var buf: [160]u8 = undefined;
        const msg = if (status) |code|
            std.fmt.bufPrint(
                &buf,
                "[Process exited with code {d}]\r\n\r\n[Press any key to close, or press Enter to re-run]\r\n",
                .{code},
            ) catch "[Process exited]\r\n"
        else
            std.fmt.bufPrint(
                &buf,
                "[Process exited due to a signal]\r\n\r\n[Press any key to close, or press Enter to re-run]\r\n",
                .{},
            ) catch "[Process exited]\r\n";
        self.grid.processString(msg);
        self.exited = true;
        self.exit_status = status;
    }

    /// Scroll the pane to show a search result.
    /// Scrolls only if the result is outside the visible area.
    /// Places the match ~2 rows from the top so it's clearly visible.
    pub fn scrollToSearchResult(self: *TerminalPane, result: SearchResult) void {
        const total = self.grid.lines_above.items.len + self.grid.viewport.items.len;
        if (total <= self.grid.rows) {
            self.scroll_offset = 0;
            return;
        }
        const max_scroll = total - self.grid.rows;
        const cur_start = max_scroll -| self.scroll_offset;
        const cur_end = cur_start + self.grid.rows;
        // Already visible — no scroll needed
        if (result.line >= cur_start and result.line < cur_end)
            return;
        // Position the match near the top with 2 rows of margin.
        const target_start = result.line -| 2;
        self.scroll_offset = if (target_start > max_scroll) 0 else max_scroll - target_start;
    }

    /// Initialize the copy cursor at the top-left of the *visible* window.
    ///
    /// The window height is the pane's own content height (`grid.rows`), not the
    /// terminal's: with pane frames on the content area is two rows shorter, and
    /// a floating/split pane is shorter still. Using the screen height put the
    /// cursor two or more rows above the first visible line, so entering copy
    /// mode with `v` gave no visual feedback until the cursor was moved down.
    pub fn copyCursorInit(self: *TerminalPane) void {
        const total_rows = self.grid.lines_above.items.len + self.grid.viewport.items.len;
        const visible_rows = self.grid.rows;
        // Row index of the first line drawn in the pane (matches the renderer:
        // (total - visible) - scroll_offset).
        const start_at = if (total_rows > visible_rows) (total_rows - visible_rows) -| self.scroll_offset else 0;
        self.copy_cursor = CopyCursor{ .x = 0, .y = start_at };
    }

    /// Move copy cursor horizontally.
    pub fn copyCursorMoveX(self: *TerminalPane, delta: i32) void {
        const cursor = &(self.copy_cursor orelse return);
        const row = self.getCombinedRow(cursor.y);
        const max_x = if (row) |r| if (r.chars.items.len > 0) r.chars.items.len - 1 else 0 else 0;
        const new_x = @as(i64, @intCast(cursor.x)) + delta;
        cursor.x = @as(usize, @intCast(@max(0, @min(new_x, @as(i64, @intCast(max_x))))));
    }

    /// Move copy cursor vertically.
    pub fn copyCursorMoveY(self: *TerminalPane, delta: i32) void {
        const cursor = &(self.copy_cursor orelse return);
        const total_rows = self.grid.lines_above.items.len + self.grid.viewport.items.len;
        const max_y = if (total_rows > 0) total_rows - 1 else 0;
        const new_y = @as(i64, @intCast(cursor.y)) + delta;
        cursor.y = @as(usize, @intCast(@max(0, @min(new_y, @as(i64, @intCast(max_y))))));
    }

    /// Get the combined-buffer row at index y, or null if out of range.
    fn getCombinedRow(self: *const TerminalPane, y: usize) ?*const grid_mod.Row {
        const above = &self.grid.lines_above;
        if (y < above.items.len) return &above.items[y];
        const vy = y - above.items.len;
        if (vy < self.grid.viewport.items.len) return &self.grid.viewport.items[vy];
        return null;
    }

    /// Adjust scroll_offset so the copy cursor stays within the visible window.
    /// Uses the pane's own content height for the same reason as
    /// `copyCursorInit`.
    pub fn copyCursorEnsureVisible(self: *TerminalPane) void {
        const cursor = self.copy_cursor orelse return;
        const total_rows = self.grid.lines_above.items.len + self.grid.viewport.items.len;
        const avail_rows = self.grid.rows;
        if (total_rows <= avail_rows) return;
        const start_at = (total_rows -| avail_rows) -| self.scroll_offset;
        if (cursor.y < start_at) {
            self.scroll_offset = (total_rows -| avail_rows) -| cursor.y;
        } else if (cursor.y >= start_at + avail_rows) {
            const needed_start = if (cursor.y + 1 > avail_rows) cursor.y + 1 - avail_rows else 0;
            self.scroll_offset = (total_rows -| avail_rows) -| needed_start;
        }
    }

    /// Clear copy cursor state.
    pub fn copyCursorClear(self: *TerminalPane) void {
        self.copy_cursor = null;
    }
};

// ===========================================================================
// Tests
// ===========================================================================

test "zeg server panes terminal_pane 创建和销毁" {
    var pane = try TerminalPane.init(std.testing.allocator, 1, 80, 24);
    defer pane.deinit();
    try std.testing.expectEqual(@as(u32, 1), pane.id);
}

test "zeg server panes terminal_pane 处理字节" {
    var pane = try TerminalPane.init(std.testing.allocator, 1, 80, 24);
    defer pane.deinit();

    pane.processBytes("Hello World");
    try std.testing.expectEqual(@as(usize, 11), pane.grid.cursor.x);
    try std.testing.expect(pane.grid.viewport.items[0].cell(0).character == 'H');
}

test "zeg server panes terminal_pane 失败退出保留错误输出" {
    var pane = try TerminalPane.init(std.testing.allocator, 1, 80, 24);
    defer pane.deinit();

    pane.processBytes("ACTUAL_ERROR: root not found\r\n");
    pane.writeExitNotice(7);
    const text = try pane.grid.getViewportText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "ACTUAL_ERROR") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Process exited with code 7") != null);
}

test "zeg server panes terminal_pane 信号退出不使用 -1" {
    var pane = try TerminalPane.init(std.testing.allocator, 1, 80, 24);
    defer pane.deinit();

    pane.processBytes("PANIC_OUTPUT\r\n");
    pane.writeExitNotice(null);
    const text = try pane.grid.getViewportText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "PANIC_OUTPUT") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "due to a signal") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "code -1") == null);
}

test "zeg server panes terminal_pane 滚动" {
    var pane = try TerminalPane.init(std.testing.allocator, 1, 80, 5);
    defer pane.deinit();

    // Fill the pane and scroll
    var i: usize = 0;
    while (i < 10) : (i += 1) {
        pane.processBytes("Line ");
        pane.processBytes(&.{'0' + @as(u8, @intCast(i))});
        pane.processBytes("\n");
    }

    pane.scrollUp(1);
    try std.testing.expect(pane.scroll_offset > 0);

    pane.scrollToBottom();
    try std.testing.expectEqual(@as(usize, 0), pane.scroll_offset);
}

test "zeg server panes terminal_pane copy 游标从可见区左上角开始" {
    var pane = try TerminalPane.init(std.testing.allocator, 1, 80, 5);
    defer pane.deinit();

    // 20 lines into a 5-row pane: 15 rows of scrollback content.
    var i: usize = 0;
    while (i < 20) : (i += 1) pane.processBytes("line\r\n");
    const total = pane.grid.lines_above.items.len + pane.grid.viewport.items.len;
    try std.testing.expect(total > pane.grid.rows);

    // Not scrolled: the cursor sits on the first visible row (the last
    // grid.rows rows of the combined buffer), column 0 — i.e. exactly where
    // the renderer draws the top row of the pane.
    pane.copyCursorInit();
    const first = pane.copy_cursor.?;
    try std.testing.expectEqual(@as(usize, 0), first.x);
    try std.testing.expectEqual(total - pane.grid.rows, first.y);

    // Scrolled up by 3: the window moved up with the view, so does the cursor.
    pane.scrollUp(3);
    pane.copyCursorInit();
    try std.testing.expectEqual(total - pane.grid.rows - 3, pane.copy_cursor.?.y);

    // Moving past the top keeps the cursor in the visible window (the offset
    // follows the cursor) instead of leaving it off-screen above.
    pane.scrollToBottom();
    pane.copyCursorInit();
    pane.copyCursorMoveY(-1);
    pane.copyCursorEnsureVisible();
    const visible_start = total - pane.grid.rows - pane.scroll_offset;
    const cursor_y = pane.copy_cursor.?.y;
    try std.testing.expect(cursor_y >= visible_start);
    try std.testing.expect(cursor_y < visible_start + pane.grid.rows);
}

test "zeg server panes terminal_pane 调整大小" {
    var pane = try TerminalPane.init(std.testing.allocator, 1, 80, 24);
    defer pane.deinit();

    pane.resize(120, 40);
    try std.testing.expectEqual(@as(usize, 120), pane.grid.cols);
    try std.testing.expectEqual(@as(usize, 40), pane.grid.rows);
}
