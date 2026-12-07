/// Layout types — layout parsing data structures.

const std = @import("std");
const common = @import("../ipc/common_types.zig");

pub const SplitDirection = common.SplitDirection;
pub const SplitSize = common.SplitSize;
pub const TiledPaneLayout = common.TiledPaneLayout;
pub const FloatingPaneLayout = common.FloatingPaneLayout;
pub const SwapTiledLayout = common.SwapTiledLayout;
pub const SwapFloatingLayout = common.SwapFloatingLayout;
pub const RunPluginOrAlias = common.RunPluginOrAlias;
pub const RunPlugin = common.RunPlugin;
pub const PluginAlias = common.PluginAlias;
pub const RunPluginLocation = common.RunPluginLocation;
pub const TabLayoutInfo = common.TabLayoutInfo;

/// A loaded layout — the full pane tree.
pub const Layout = struct {
    /// Root tiled pane layout.
    tiled: ?TiledPaneLayout = null,
    /// Floating pane layouts.
    floating: []const FloatingPaneLayout = &.{},
    /// Swap tiled layouts.
    swap_tiled: ?[]const SwapTiledLayout = null,
    /// Swap floating layouts.
    swap_floating: ?[]const SwapFloatingLayout = null,
    /// Tab name.
    name: ?[]const u8 = null,
    /// Whether to force start_suspended on all run commands.
    force_start_suspended: bool = false,
};

test "zeg utils input layout Layout 默认构造" {
    const l = Layout{};
    try std.testing.expect(l.tiled == null);
    try std.testing.expect(l.floating.len == 0);
}
