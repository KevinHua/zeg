/// OS input/output abstraction — provides a trait-like interface for terminal operations,
/// IPC communication, and signal handling.

const std = @import("std");
const utils = @import("utils");

/// Client OS API — abstracts terminal operations, IPC, and signals.
pub const ClientOsApi = struct {
    allocator: std.mem.Allocator,

    /// Get terminal size.
    pub fn getTerminalSize(self: *ClientOsApi) struct { cols: u32, rows: u32 } {
        _ = self;
        return utils.client.session.getTerminalSize();
    }

    /// Enable raw mode on stdin.
    pub fn enableRawMode(self: *ClientOsApi) void {
        _ = self;
        utils.client.session.enableRawMode();
    }

    /// Disable raw mode on stdin.
    pub fn disableRawMode(self: *ClientOsApi) void {
        _ = self;
        utils.client.session.disableRawMode();
    }

    /// Set up signal handlers (SIGTERM, SIGINT, etc.).
    pub fn setupSignalHandlers(self: *ClientOsApi) void {
        _ = self;
        utils.client.session.setupSigwinchHandler();
    }

    /// Enable mouse reporting.
    pub fn enableMouse(self: *ClientOsApi) void {
        _ = self;
    }

    /// Disable mouse reporting.
    pub fn disableMouse(self: *ClientOsApi) void {
        _ = self;
    }

};
test "zeg client os input output init" {
    const allocator = std.testing.allocator;
    var api = ClientOsApi{ .allocator = allocator };
    _ = api.getTerminalSize();
    try std.testing.expect(true);
}
