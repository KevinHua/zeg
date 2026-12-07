/// PluginPane — a WASM plugin instance running in the BSP layout.
///
/// Each plugin pane wraps a PluginId that the PluginThread dispatches
/// update/render instructions to. The pane's geometry is managed by
/// the BSP tree (PaneNode), not by this struct directly.

const std = @import("std");

pub const PluginPane = struct {
    /// Plugin/pane ID — matches the PluginId in plugins/mod.zig.
    pid: u32,

    /// Display title for this plugin pane.
    pane_title: []const u8,

    /// Plugin source URL/location (used to match `zeg pipe --plugin` targets).
    url: []const u8 = "",

    /// Current rendered size (used for resize dispatch).
    cols: usize = 0,
    rows: usize = 0,

    /// Cached render output from the last plugin_render call.
    render_cache: ?[]u8 = null,

    /// Allocator for title and render cache.
    allocator: std.mem.Allocator,

    pub fn init(pid: u32, title: []const u8, allocator: std.mem.Allocator) PluginPane {
        return .{
            .pid = pid,
            .pane_title = if (title.len > 0) (allocator.dupe(u8, title) catch "") else "",
            .cols = 0,
            .rows = 0,
            .render_cache = null,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *PluginPane) void {
        if (self.render_cache) |c| self.allocator.free(c);
        if (self.pane_title.len > 0) self.allocator.free(self.pane_title);
        if (self.url.len > 0) self.allocator.free(self.url);
    }

    /// Store rendered output bytes (takes ownership of `bytes`).
    pub fn setRenderOutput(self: *PluginPane, bytes: []const u8) void {
        if (self.render_cache) |old| self.allocator.free(old);
        self.render_cache = if (bytes.len > 0)
            self.allocator.dupe(u8, bytes) catch null
        else
            null;
    }

    /// Free the render cache.
    pub fn clearRenderOutput(self: *PluginPane) void {
        if (self.render_cache) |old| self.allocator.free(old);
        self.render_cache = null;
    }

    /// Update the pane size. The PluginThread will be notified
    /// on the next update cycle.
    pub fn resize(self: *PluginPane, cols: usize, rows: usize) void {
        self.cols = cols;
        self.rows = rows;
    }

    /// Get the plugin/pane ID.
    pub fn id(self: *const PluginPane) u32 {
        return self.pid;
    }
};

test "zeg server panes plugin_pane PluginPane 构造" {
    const alloc = std.testing.allocator;
    var pane = PluginPane.init(42, "test-plugin", alloc);
    defer pane.deinit();

    try std.testing.expectEqual(@as(u32, 42), pane.id());
    try std.testing.expectEqual(@as(usize, 0), pane.cols);
}

test "zeg server panes plugin_pane PluginPane resize" {
    var pane = PluginPane.init(1, "resize-test", std.testing.allocator);
    defer pane.deinit();

    pane.resize(80, 24);
    try std.testing.expectEqual(@as(usize, 80), pane.cols);
    try std.testing.expectEqual(@as(usize, 24), pane.rows);
}
