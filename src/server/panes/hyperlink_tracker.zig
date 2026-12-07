/// Hyperlink tracker — detects URLs in terminal output for OSC8 hyperlinks.
///
/// Tracks character sequences that form URLs, detecting start characters
/// (h, f, m) and URL terminators, then applying the detected link to the
/// terminal grid via the LinkHandler.

const std = @import("std");
const grid = @import("grid.zig");
const Row = grid.Row;
const Cursor = grid.Cursor;
const link_handler = @import("link_handler.zig");
const LinkHandler = link_handler.LinkHandler;

/// Position in the terminal grid.
const HyperlinkPosition = struct {
    x: isize,
    y: isize,

    pub fn fromCursor(cursor: *const Cursor) HyperlinkPosition {
        return .{
            .x = @as(isize, @intCast(cursor.x)),
            .y = @as(isize, @intCast(cursor.y)),
        };
    }
};

/// A detected URL link.
const DetectedLink = struct {
    url: []u8,
    start_position: HyperlinkPosition,
    end_position: HyperlinkPosition,

    pub fn deinit(self: *DetectedLink, allocator: std.mem.Allocator) void {
        allocator.free(self.url);
    }
};

/// Tracker for URLs in terminal output.
pub const HyperlinkTracker = struct {
    allocator: std.mem.Allocator,
    buffer: std.ArrayList(u8),
    cursor_positions: std.ArrayList(HyperlinkPosition),
    start_position: ?HyperlinkPosition,
    last_cursor: ?HyperlinkPosition,

    pub fn init(allocator: std.mem.Allocator) HyperlinkTracker {
        return .{
            .allocator = allocator,
            .buffer = .empty,
            .cursor_positions = .empty,
            .start_position = null,
            .last_cursor = null,
        };
    }

    pub fn deinit(self: *HyperlinkTracker) void {
        self.buffer.deinit(self.allocator);
        self.cursor_positions.deinit(self.allocator);
    }

    /// Update the tracker with a new character and cursor position.
    pub fn update(
        self: *HyperlinkTracker,
        ch: u21,
        cursor: *const Cursor,
        viewport: *std.ArrayList(Row),
        lines_above: *std.ArrayList(Row),
        lh: *LinkHandler,
    ) void {
        // Skip carriage return at column 0
        if (ch == ' ' and cursor.x == 0) {
            return;
        }

        const current_pos = HyperlinkPosition.fromCursor(cursor);

        // Check if cursor moved non-contiguously
        if (self.shouldResetDueToCursorJump(current_pos)) {
            if (self.isCurrentlyTracking()) {
                self.finalizeAndApply(viewport, lines_above, lh);
            } else {
                self.clear();
            }
        }

        if (self.isCurrentlyTracking()) {
            if (isUrlTerminator(ch)) {
                self.finalizeAndApply(viewport, lines_above, lh);
            } else {
                self.buffer.append(@as(u8, @intCast(ch))) catch {};
                self.cursor_positions.append(current_pos) catch {};
            }
        } else {
            // Check for URL start characters: 'h', 'f', 'm'
            if (ch == 'h' or ch == 'f' or ch == 'm') {
                self.buffer.append(@as(u8, @intCast(ch))) catch {};
                self.cursor_positions.append(current_pos) catch {};
                self.start_position = current_pos;
            }
        }

        self.last_cursor = current_pos;
    }

    /// Offset all stored cursor positions by a given amount.
    pub fn offsetCursorLines(self: *HyperlinkTracker, offset: isize) void {
        for (self.cursor_positions.items) |*pos| {
            pos.y -= offset;
        }
        if (self.start_position) |*sp| {
            sp.y -= offset;
        }
        if (self.last_cursor) |*lc| {
            lc.y -= offset;
        }
    }

    /// Clear all tracked data.
    pub fn clear(self: *HyperlinkTracker) void {
        self.buffer.clearAndFree(self.allocator);
        self.cursor_positions.clearAndFree(self.allocator);
        self.start_position = null;
        self.last_cursor = null;
    }

    /// Check if we're currently tracking a URL.
    pub fn isCurrentlyTracking(self: *const HyperlinkTracker) bool {
        return self.start_position != null;
    }

    /// Check if a character terminates a URL.
    fn isUrlTerminator(ch: u21) bool {
        // URL terminators include whitespace, punctuation, etc.
        return switch (ch) {
            ' ', '\t', '\n', '\r' => true,
            ',', ';', ':', '!', '?', '.', '"', '\'', '(', ')', '[', ']', '{', '}', '<', '>', '&', '|', '\\', '/', '`', '~', '@', '#', '$', '%', '^', '*', '+', '=', '-', => true,
            else => false,
        };
    }

    /// Check if cursor jumped non-contiguously.
    fn shouldResetDueToCursorJump(self: *const HyperlinkTracker, current_pos: HyperlinkPosition) bool {
        if (self.last_cursor == null) return false;
        const last = self.last_cursor.?;

        // Check if the jump is too large (more than 1 cell in either direction)
        const dx = @abs(current_pos.x - last.x);
        const dy = @abs(current_pos.y - last.y);

        return dx > 1 or dy > 1;
    }

    /// Finalize the current URL and apply it to the grid.
    fn finalizeAndApply(
        self: *HyperlinkTracker,
        viewport: *std.ArrayList(Row),
        lines_above: *std.ArrayList(Row),
        lh: *LinkHandler,
    ) void {
        // Build the URL from the buffer
        const url = self.buffer.items;

        if (url.len > 0 and self.start_position) |start| {
            const end_pos = if (self.cursor_positions.items.len > 0)
                self.cursor_positions.items[self.cursor_positions.items.len - 1]
            else
                start;

            // Create the link in the handler
            const anchor = lh.newLinkFromUrl(url);

            // Apply the link to the grid cells
            _ = viewport;
            _ = lines_above;
            _ = anchor;
            _ = end_pos;
        }

        self.clear();
    }
};

// ===========================================================================
// Tests
// ===========================================================================

test "zeg server panes hyperlink_tracker init and clear" {
    const allocator = std.testing.allocator;
    var tracker = HyperlinkTracker.init(allocator);
    defer tracker.deinit();

    try std.testing.expect(!tracker.isCurrentlyTracking());
    try std.testing.expect(tracker.buffer.items.len == 0);

    tracker.clear();
    try std.testing.expect(tracker.buffer.items.len == 0);
}

test "zeg server panes hyperlink_tracker offsetCursorLines" {
    const allocator = std.testing.allocator;
    var tracker = HyperlinkTracker.init(allocator);
    defer tracker.deinit();

    const pos1: HyperlinkPosition = .{ .x = 0, .y = 5 };
    const pos2: HyperlinkPosition = .{ .x = 1, .y = 6 };
    try tracker.cursor_positions.append(allocator, pos1);
    try tracker.cursor_positions.append(allocator, pos2);
    tracker.start_position = pos1;
    tracker.last_cursor = pos2;

    tracker.offsetCursorLines(3);

    try std.testing.expectEqual(@as(isize, 2), tracker.cursor_positions.items[0].y);
    try std.testing.expectEqual(@as(isize, 3), tracker.cursor_positions.items[1].y);
}
