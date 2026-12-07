/// Panes — terminal, plugin, tiled, floating, and stacked pane types.
const std = @import("std");

pub const pane_module = @import("pane.zig");
pub const PaneId = pane_module.PaneId;
pub const Pane = pane_module.Pane;

// Submodules
pub const terminal_character = @import("terminal_character.zig");
pub const terminal_pane = @import("terminal_pane.zig");
pub const plugin_pane = @import("plugin_pane.zig");
pub const grid = @import("grid.zig");
pub const tiled_panes = @import("tiled_panes/mod.zig");
pub const floating_panes = @import("floating_panes/mod.zig");
pub const search = @import("search.zig");
pub const selection = @import("selection.zig");

// Additional pane utilities
pub const alacritty_functions = @import("alacritty_functions.zig");
pub const active_panes = @import("active_panes.zig");
pub const link_handler = @import("link_handler.zig");
pub const hyperlink_tracker = @import("hyperlink_tracker.zig");
pub const link_detector = @import("link_detector.zig");
pub const sixel = @import("sixel.zig");

comptime {
    _ = @import("terminal_character.zig");
    _ = @import("terminal_pane.zig");
    _ = @import("plugin_pane.zig");
    _ = @import("grid.zig");
    _ = @import("tiled_panes/mod.zig");
    _ = @import("floating_panes/mod.zig");
    _ = @import("search.zig");
    _ = @import("selection.zig");
    _ = @import("alacritty_functions.zig");
    _ = @import("active_panes.zig");
    _ = @import("link_handler.zig");
    _ = @import("hyperlink_tracker.zig");
    _ = @import("link_detector.zig");
    _ = @import("sixel.zig");
}

test "zeg server panes PaneId 构造" {
    const pid: PaneId = .{ .terminal = 1 };
    try std.testing.expect(pid == .terminal);
}
