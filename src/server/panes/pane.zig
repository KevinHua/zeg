/// Pane union — terminal and plugin pane variants for the BSP tree.
///
/// Both PaneNode (tiled panes) and FloatingPane (floating panes) hold
/// this union so a single BSP layout can contain both terminal and
/// WASM plugin panes.

const std = @import("std");
const terminal_pane = @import("terminal_pane.zig");
const plugin_pane = @import("plugin_pane.zig");
const TerminalPane = terminal_pane.TerminalPane;
const PluginPane = plugin_pane.PluginPane;

pub const PaneId = union(enum) {
    terminal: u32,
    plugin: u32,
};

/// Union of all pane types. Use this in the BSP tree (PaneNode) when both
/// terminal and plugin panes need to coexist in the layout.
pub const Pane = union(enum) {
    terminal: *TerminalPane,
    plugin: *PluginPane,

    /// Get the numeric pane ID regardless of type.
    pub fn id(self: Pane) u32 {
        return switch (self) {
            .terminal => |p| p.id,
            .plugin => |p| p.id(),
        };
    }

    /// Resize both pane types uniformly.
    pub fn resize(self: Pane, cols: usize, rows: usize) void {
        switch (self) {
            .terminal => |p| p.resize(cols, rows),
            .plugin => |p| p.resize(cols, rows),
        }
    }

    /// Deinit and free the inner pane pointer.
    pub fn deinit(self: *Pane, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .terminal => |p| {
                p.deinit();
                allocator.destroy(p);
            },
            .plugin => |p| {
                p.deinit();
                allocator.destroy(p);
            },
        }
    }
};

test "zeg server panes PaneId 构造" {
    const pid: PaneId = .{ .terminal = 1 };
    try std.testing.expect(pid == .terminal);
}

test "zeg server panes Pane 构造与 id" {
    const alloc = std.testing.allocator;
    var tp = try alloc.create(TerminalPane);
    tp.* = try TerminalPane.init(alloc, 42, 80, 24);
    defer {
        tp.deinit();
        alloc.destroy(tp);
    }
    const pane: Pane = .{ .terminal = tp };
    try std.testing.expectEqual(@as(u32, 42), pane.id());
}
