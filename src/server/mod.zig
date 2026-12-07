const std = @import("std");
const builtin = @import("builtin");

pub const testing = std.testing;

// Core server modules
pub const background_jobs = @import("background_jobs.zig");
pub const os_input_output = @import("os_input_output.zig");
pub const output = @import("output/mod.zig");
pub const pane_groups = @import("pane_groups.zig");
pub const pipe_handler = @import("pipe_handler.zig");
pub const panes = @import("panes/mod.zig");
pub const plugins = @import("plugins/mod.zig");
pub const pty = @import("pty.zig");
pub const pty_writer = @import("pty_writer.zig");
pub const route = @import("route.zig");
pub const screen = @import("screen.zig");
pub const tab = @import("tab/mod.zig");
pub const terminal_bytes = @import("terminal_bytes.zig");
pub const thread_bus = @import("thread_bus.zig");
pub const ui = @import("ui/mod.zig");
pub const web = @import("web_link.zig");
pub const worker = @import("worker.zig");
pub const server = @import("server.zig");

// Force test block inclusion from all imported modules (Zig 0.17 requirement)
comptime {
    _ = @import("background_jobs.zig");
    _ = @import("os_input_output.zig");
    _ = @import("output/mod.zig");
    _ = @import("pane_groups.zig");
    _ = @import("pipe_handler.zig");
    _ = @import("panes/mod.zig");
    _ = @import("plugins/mod.zig");
    _ = @import("pty.zig");
    _ = @import("pty_writer.zig");
    _ = @import("route.zig");
    _ = @import("screen.zig");
    _ = @import("tab/mod.zig");
    _ = @import("tab/tab_manager.zig");
    _ = @import("terminal_bytes.zig");
    _ = @import("thread_bus.zig");
    _ = @import("ui/mod.zig");
    _ = @import("web_link.zig");
    _ = @import("server.zig");
    _ = @import("worker.zig");
}
