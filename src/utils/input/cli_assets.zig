/// CLI assets — configuration and layout loading.

const std = @import("std");
const data = @import("../data.zig");
const options = @import("options.zig");
const pane_size = @import("../pane_size.zig");

pub const LayoutInfo = data.LayoutInfo;
pub const Size = pane_size.Size;
pub const Options = options.Options;

/// Assets gathered from CLI arguments and environment.
pub const CliAssets = struct {
    config_file_path: ?[]const u8 = null,
    config_dir: ?[]const u8 = null,
    should_ignore_config: bool = false,
    configuration_options: ?Options = null,
    layout: ?LayoutInfo = null,
    terminal_window_size: Size = .{},
    data_dir: ?[]const u8 = null,
    is_debug: bool = false,
    max_panes: ?usize = null,
    force_run_layout_commands: bool = false,
    cwd: ?[]const u8 = null,
};

test "zeg utils input cli_assets CliAssets 默认值" {
    const assets = CliAssets{};
    try std.testing.expect(assets.config_file_path == null);
    try std.testing.expect(!assets.should_ignore_config);
}
