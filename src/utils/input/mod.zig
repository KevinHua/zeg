/// Input module — actions, keybinds, commands, config, layout, and related types.

pub const actions = @import("actions.zig");
pub const cli_assets = @import("cli_assets.zig");
pub const command = @import("command.zig");
pub const config = @import("config.zig");
pub const keybinds = @import("keybinds.zig");
pub const layout = @import("layout.zig");
pub const mouse = @import("mouse.zig");
pub const options = @import("options.zig");
pub const permission = @import("permission.zig");
pub const plugins = @import("plugins.zig");
pub const theme = @import("theme.zig");
pub const web_client = @import("web_client.zig");

pub const Action = actions.Action;
pub const Keybinds = keybinds.Keybinds;
pub const Config = config.Config;
pub const Layout = layout.Layout;
pub const Options = options.Options;
pub const MouseEvent = mouse.MouseEvent;
pub const RunCommandAction = command.RunCommandAction;
pub const OpenFilePayload = command.OpenFilePayload;

// Force test block inclusion from all imported modules (Zig 0.17 requirement)
comptime {
    _ = @import("actions.zig");
    _ = @import("cli_assets.zig");
    _ = @import("command.zig");
    _ = @import("config.zig");
    _ = @import("keybinds.zig");
    _ = @import("layout.zig");
    _ = @import("mouse.zig");
    _ = @import("options.zig");
    _ = @import("permission.zig");
    _ = @import("plugins.zig");
    _ = @import("theme.zig");
    _ = @import("web_client.zig");
}
