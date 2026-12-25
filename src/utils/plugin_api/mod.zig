/// Plugin API module — WASM plugin interface types.

pub const action = @import("action.zig");
pub const event = @import("event.zig");
pub const command = @import("command.zig");
pub const permission = @import("permission.zig");

// Additional plugin API types
pub const file = @import("file.zig");
pub const input_mode = @import("input_mode.zig");
pub const style = @import("style.zig");
pub const resize = @import("resize.zig");
pub const key = @import("key.zig");
pub const plugin_ids = @import("plugin_ids.zig");
pub const pipe_message = @import("pipe_message.zig");
pub const message = @import("message.zig");
pub const chrome = @import("chrome.zig");
pub const pb = @import("pb/mod.zig");

// Force test block inclusion from all imported modules (Zig 0.17 requirement)
comptime {
    _ = @import("action.zig");
    _ = @import("event.zig");
    _ = @import("command.zig");
    _ = @import("permission.zig");
    _ = @import("file.zig");
    _ = @import("input_mode.zig");
    _ = @import("style.zig");
    _ = @import("resize.zig");
    _ = @import("key.zig");
    _ = @import("plugin_ids.zig");
    _ = @import("pipe_message.zig");
    _ = @import("message.zig");
    _ = @import("chrome.zig");
    _ = @import("pb/mod.zig");
    _ = @import("pb/codec.zig");
}
