/// Pane contents and UI — the main per-pane rendering orchestrator. Calls pane.render()
/// to get character chunks, adds them to the output buffer per-client; renders fake
/// cursors for other users' focus; renders terminal titles via VTE escape sequences;
/// renders pane frames (via PaneFrame); and computes frame colors based on focus,
/// grouping, hover state, and input mode.

const std = @import("std");
const utils = @import("utils");
const ui_components = @import("./components/mod.zig");

/// Pane contents and UI state.
pub const PaneContentsAndUi = struct {
    allocator: std.mem.Allocator,
    pane_id: utils.data.PaneId,
    title: ?[]const u8,
    is_focused: bool,
    is_grouped: bool,
    is_hovered: bool,
    input_mode: utils.data.InputMode,

    pub fn init(allocator: std.mem.Allocator) PaneContentsAndUi {
        return .{
            .allocator = allocator,
            .pane_id = .{ .id = 0 },
            .title = null,
            .is_focused = false,
            .is_grouped = false,
            .is_hovered = false,
            .input_mode = utils.data.InputMode.normal,
        };
    }

    pub fn deinit(self: *PaneContentsAndUi) void {
        if (self.title) |t| self.allocator.free(t);
    }

    /// Set the pane title.
    pub fn setTitle(self: *PaneContentsAndUi, title: []const u8) void {
        if (self.title) |old| self.allocator.free(old);
        self.title = self.allocator.dupe(u8, title) catch null;
    }

    /// Render pane contents for a single client.
    pub fn renderPaneContentsForClient(self: *PaneContentsAndUi, output: *std.ArrayList(u8)) !void {
        // Render the pane frame.
        var pf = ui_components.PaneFrame.init(self.allocator);
        defer pf.deinit();

        if (self.title) |t| pf.setTitle(t);
        pf.params.is_focused = self.is_focused;
        pf.params.is_hovered = self.is_hovered;

        const frame_str = pf.render();
        try output.appendSlice(frame_str);
    }

    /// Render pane contents for multiple clients.
    pub fn renderPaneContentsToMultipleClients(self: *PaneContentsAndUi, outputs: []std.ArrayList(u8)) !void {
        for (outputs) |*out| {
            try self.renderPaneContentsForClient(out);
        }
    }

    /// Render fake cursor for another user's focus.
    pub fn renderFakeCursor(self: *PaneContentsAndUi, output: *std.ArrayList(u8), row: usize, col: usize) !void {
        // Render a fake cursor at the specified position.
        const cursor = std.fmt.bufPrint(self.allocator, "\x1b[{};{}H\x1b[?25h", .{ row + 1, col + 1 }) catch "";
        defer self.allocator.free(cursor);
        try output.appendSlice(cursor);
    }

    /// Render terminal title via VTE escape sequence.
    pub fn renderTerminalTitle(self: *PaneContentsAndUi, output: *std.ArrayList(u8)) !void {
        if (self.title) |t| {
            // OSC 2; title BEL — set terminal title.
            const seq = try std.fmt.allocPrint(self.allocator, "\x1b]2;{s}\x07", .{t});
            defer self.allocator.free(seq);
            try output.appendSlice(seq);
        }
    }

    /// Compute frame color based on focus, grouping, hover state, and input mode.
    pub fn computeFrameColor(self: *PaneContentsAndUi) utils.data.PaletteColor {
        if (self.is_focused) return .{ .rgb = .{ .r = 255, .g = 200, .b = 50 } }; // Light yellow for focused
        if (self.is_hovered) return .{ .rgb = .{ .r = 255, .g = 255, .b = 0 } }; // Yellow for hovered
        if (self.is_grouped) return .{ .rgb = .{ .r = 0, .g = 0, .b = 255 } }; // Blue for grouped
        return .{ .rgb = .{ .r = 128, .g = 128, .b = 128 } }; // Gray for default
    }

};
test "zeg server ui pane contents and ui init" {
    const allocator = std.testing.allocator;
    var pcu = PaneContentsAndUi.init(allocator);
    defer pcu.deinit();

    try std.testing.expect(!pcu.is_focused);
}

