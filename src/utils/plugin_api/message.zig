/// Plugin API message — plugin messaging types.
///
/// Provides PluginMessage type for plugin-to-plugin messaging.

const std = @import("std");
const data = @import("../data.zig");

/// A message sent between plugins.
pub const PluginMessage = struct {
    /// The name of the message (e.g., "update", "render").
    name: []const u8,
    /// The payload data.
    payload: ?[]const u8,
    /// The name of the worker that sent this message.
    worker_name: ?[]const u8,

    pub fn init(name: []const u8) PluginMessage {
        return .{
            .name = name,
            .payload = null,
            .worker_name = null,
        };
    }

    pub fn withPayload(self: PluginMessage, payload: []const u8) PluginMessage {
        return .{
            .name = self.name,
            .payload = payload,
            .worker_name = self.worker_name,
        };
    }

    pub fn withWorker(self: PluginMessage, worker_name: []const u8) PluginMessage {
        return .{
            .name = self.name,
            .payload = self.payload,
            .worker_name = worker_name,
        };
    }

    /// Check if this message has a payload.
    pub fn hasPayload(self: PluginMessage) bool {
        return self.payload != null;
    }

    /// Check if this message is from a specific worker.
    pub fn isFromWorker(self: PluginMessage, worker_name: []const u8) bool {
        return self.worker_name != null and std.mem.eql(u8, self.worker_name.?, worker_name);
    }

    /// Get the payload.
    pub fn getPayload(self: PluginMessage) ?[]const u8 {
        return self.payload;
    }

    /// Get the worker name.
    pub fn getWorkerName(self: PluginMessage) ?[]const u8 {
        return self.worker_name;
    }

    /// Get the message name.
    pub fn getName(self: PluginMessage) []const u8 {
        return self.name;
    }

    /// Get a string representation.
    pub fn toString(self: PluginMessage) []u8 {
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(std.testing.allocator);

        try buf.appendSlice(std.testing.allocator, self.name);
        if (self.payload) |p| {
            try buf.appendSlice(std.testing.allocator, " [");
            try buf.appendSlice(std.testing.allocator, p);
            try buf.appendSlice(std.testing.allocator, "]");
        }
        if (self.worker_name) |w| {
            try buf.appendSlice(std.testing.allocator, " from ");
            try buf.appendSlice(std.testing.allocator, w);
        }

        return buf.toOwnedSlice();
    }
};

// ===========================================================================
// Tests
// ===========================================================================

test "zeg utils plugin_api message PluginMessage init" {
    var msg = PluginMessage.init("update");
    try std.testing.expect(!msg.hasPayload());
    try std.testing.expectEqualStrings("update", msg.getName());
}

test "zeg utils plugin_api message PluginMessage withPayload" {
    var msg = PluginMessage.init("render").withPayload("{\"x\":1}");
    try std.testing.expect(msg.hasPayload());
    try std.testing.expectEqualStrings("{\"x\":1}", msg.getPayload().?);
}

test "zeg utils plugin_api message PluginMessage isFromWorker" {
    var msg = PluginMessage.init("event").withWorker("status-bar");
    try std.testing.expect(msg.isFromWorker("status-bar"));
    try std.testing.expect(!msg.isFromWorker("tab-bar"));
}
