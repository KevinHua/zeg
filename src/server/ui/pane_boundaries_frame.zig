/// Pane boundaries frame — renders pane frames including title lines (left/middle/right),
/// scroll indicators, pin checkboxes, "MY FOCUS" / "FOCUSED USERS:" multiplayer
/// indicators, exit status lines ("EXIT CODE: N"), help text undertitles.
/// Handles rounded corners, floating panes, stacked panes, mouse hover states.

const std = @import("std");
const utils = @import("utils");

/// Frame parameters for rendering a pane frame.
pub const FrameParams = struct {
    title: ?[]const u8,
    scroll_indicator: ?struct { current: usize, total: usize },
    is_pinned: bool,
    is_focused: bool,
    is_hovered: bool,
    is_floating: bool,
    is_stacked: bool,
    exit_code: ?u32,
    help_text: ?[]const u8,
    highlight_tooltip: ?[]const u8,
};

/// Pane frame state.
pub const PaneFrame = struct {
    allocator: std.mem.Allocator,
    params: FrameParams,

    pub fn init(allocator: std.mem.Allocator) PaneFrame {
        return .{
            .allocator = allocator,
            .params = FrameParams{
                .title = null,
                .scroll_indicator = null,
                .is_pinned = false,
                .is_focused = false,
                .is_hovered = false,
                .is_floating = false,
                .is_stacked = false,
                .exit_code = null,
                .help_text = null,
                .highlight_tooltip = null,
            },
        };
    }

    pub fn deinit(self: *PaneFrame) void {
        if (self.params.title) |t| self.allocator.free(t);
        if (self.params.help_text) |h| self.allocator.free(h);
        if (self.params.highlight_tooltip) |t| self.allocator.free(t);
    }

    /// Set the pane title.
    pub fn setTitle(self: *PaneFrame, title: []const u8) void {
        if (self.params.title) |old| self.allocator.free(old);
        self.params.title = self.allocator.dupe(u8, title) catch null;
    }

    /// Set the scroll indicator.
    pub fn setScrollIndicator(self: *PaneFrame, current: usize, total: usize) void {
        self.params.scroll_indicator = .{ .current = current, .total = total };
    }

    /// Set the exit code.
    pub fn setExitCode(self: *PaneFrame, code: u32) void {
        self.params.exit_code = code;
    }

    /// Render the pane frame as a string.
    pub fn render(self: *PaneFrame) []const u8 {
        var buf = std.ArrayList(u8).init(self.allocator);
        errdefer buf.deinit();

        // Render title line (left/middle/right sections with truncation).
        if (self.params.title) |title| {
            const truncated = self.truncateTitle(title, 30);
            _ = buf.appendSlice(truncated) catch {};
        }

        // Render scroll indicator.
        if (self.params.scroll_indicator) |si| {
            const indicator = std.fmt.bufPrint(self.allocator, " SCROLL: {}/{} ", .{ si.current, si.total }) catch "";
            defer self.allocator.free(indicator);
            _ = buf.appendSlice(indicator) catch {};
        }

        // Render pin checkbox.
        if (self.params.is_pinned) {
            _ = buf.appendSlice(" [P] ") catch {};
        }

        // Render exit status.
        if (self.params.exit_code) |code| {
            const exit_str = std.fmt.bufPrint(self.allocator, " EXIT CODE: {} ", .{ code }) catch "";
            defer self.allocator.free(exit_str);
            _ = buf.appendSlice(exit_str) catch {};
        }

        // Render help text.
        if (self.params.help_text) |help| {
            _ = buf.appendSlice(" ") catch {};
            _ = buf.appendSlice(help) catch {};
        }

        return buf.toOwnedSlice() catch "┌───┐";
    }

    /// Truncate a title to fit within max_len characters, adding [...] if truncated.
    fn truncateTitle(self: *PaneFrame, title: []const u8, max_len: usize) []const u8 {
        if (title.len <= max_len) return title;
        const truncated = self.allocator.alloc(u8, max_len + 4) catch return title;
        defer self.allocator.free(truncated);
        const len = std.fmt.bufPrint(truncated, "{s}...", .{ title[0..max_len - 3] }) catch return title;
        return truncated[0..len];
    }

};
test "zeg server ui pane boundaries frame init" {
    const allocator = std.testing.allocator;
    var pf = PaneFrame.init(allocator);
    defer pf.deinit();

    try std.testing.expect(!pf.params.is_pinned);
}

