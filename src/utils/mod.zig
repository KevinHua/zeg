const std = @import("std");
const builtin = @import("builtin");

pub const testing = std.testing;

pub const kdl = @import("kdl.zig");
pub const consts = @import("consts.zig");
pub const errors = @import("errors.zig");
pub const data = @import("data.zig");
pub const ipc = @import("ipc/mod.zig");
pub const plugin_api = @import("plugin_api/mod.zig");
pub const position = @import("position.zig");
pub const pane_size = @import("pane_size.zig");
pub const input = @import("input/mod.zig");
pub const cli = @import("cli.zig");
pub const cli_action = @import("cli_action.zig");
pub const setup = @import("setup.zig");
pub const embedded_plugins = @import("embedded_plugins.zig");
pub const home = @import("home.zig");
pub const envs = @import("envs.zig");
pub const channels = @import("channels.zig");
pub const shared = @import("shared.zig");
pub const logging = @import("logging.zig");
pub const sessions = @import("sessions.zig");
pub const web_authentication_tokens = @import("web_authentication_tokens.zig");
pub const web_url = @import("web_url.zig");
pub const session_serialization = @import("session_serialization.zig");
pub const session_names = @import("session_names.zig");
pub const layout_presets = @import("layout_presets.zig");
pub const wsl = @import("wsl.zig");

// HTTP downloader — downloads with resume support, `std.http` only (no zio).
pub const downloader = @import("downloader.zig");

// Self-update (`zeg upgrade`): release feed, checksums, tar.gz extraction.
pub const upgrade = @import("upgrade.zig");

// frpc bootstrap for `zeg web --install` (release archive / Homebrew, tunnel
// config, and enabling the gateway defaults in config.kdl).
pub const frp = @import("frp.zig");

// Local config encryption (`frpc.toml`): ZEGS1 envelope + raw key file.

// Windows-specific home directory resolution.

// Vendored termwiz library — terminal input parsing stubs.
pub const vendored = @import("vendored/mod.zig");

// Force test block inclusion from all imported modules (Zig 0.17 requirement)
comptime {
    _ = @import("consts.zig");
    _ = @import("errors.zig");
    _ = @import("data.zig");
    _ = @import("ipc/mod.zig");
    _ = @import("plugin_api/mod.zig");
    _ = @import("position.zig");
    _ = @import("pane_size.zig");
    _ = @import("input/mod.zig");
    _ = @import("cli.zig");
    _ = @import("cli_action.zig");
    _ = @import("setup.zig");
    _ = @import("embedded_plugins.zig");
    _ = @import("home.zig");
    _ = @import("envs.zig");
    _ = @import("channels.zig");
    _ = @import("shared.zig");
    _ = @import("logging.zig");
    _ = @import("sessions.zig");
    _ = @import("web_authentication_tokens.zig");
    _ = @import("web_url.zig");
    _ = @import("session_serialization.zig");
    _ = @import("session_names.zig");
    _ = @import("layout_presets.zig");
    _ = @import("wsl.zig");
    _ = @import("downloader.zig");
    _ = @import("upgrade.zig");
    _ = @import("frp.zig");
}
