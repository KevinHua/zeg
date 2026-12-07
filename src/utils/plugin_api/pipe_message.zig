/// Plugin API pipe message — pipe messaging types for plugins.
///
/// Provides PipeMessage and PipeSource types for plugin pipe operations.

const std = @import("std");
const data = @import("../data.zig");

/// Source of a pipe message.
pub const PipeSource = union(enum) {
    cli: u32, // CLI pipe ID
    plugin: u32, // Plugin ID
    keybind, // From a keybinding
};

/// A message sent through a pipe.
pub const PipeMessage = struct {
    source: PipeSource,
    name: []const u8,
    payload: ?[]const u8,
    args: std.StringHashMap([]const u8),
    is_private: bool,

    pub fn init(source: PipeSource, name: []const u8) PipeMessage {
        return .{
            .source = source,
            .name = name,
            .payload = null,
            .args = std.StringHashMap([]const u8).init(std.testing.allocator),
            .is_private = false,
        };
    }

    pub fn deinit(self: *PipeMessage) void {
        self.args.deinit();
    }

    /// Set the payload.
    pub fn withPayload(self: PipeMessage, payload: []const u8) PipeMessage {
        return .{
            .source = self.source,
            .name = self.name,
            .payload = payload,
            .args = self.args,
            .is_private = self.is_private,
        };
    }

    /// Set an argument.
    pub fn withArg(self: PipeMessage, key: []const u8, value: []const u8) PipeMessage {
        var new_args = std.StringHashMap([]const u8).init(std.testing.allocator);
        var iter = self.args.iterator();
        while (iter.next()) |entry| {
            new_args.put(entry.key_ptr.*, entry.value_ptr.*) catch {};
        }
        new_args.put(key, value) catch {};
        return .{
            .source = self.source,
            .name = self.name,
            .payload = self.payload,
            .args = new_args,
            .is_private = self.is_private,
        };
    }

    /// Set the private flag.
    pub fn withPrivate(self: PipeMessage) PipeMessage {
        return .{
            .source = self.source,
            .name = self.name,
            .payload = self.payload,
            .args = self.args,
            .is_private = true,
        };
    }

    /// Check if this message is from a CLI source.
    pub fn isFromCli(self: PipeMessage) bool {
        return self.source == .cli;
    }

    /// Check if this message is from a plugin source.
    pub fn isFromPlugin(self: PipeMessage) bool {
        return self.source == .plugin;
    }

    /// Check if this message is from a keybinding.
    pub fn isFromKeybind(self: PipeMessage) bool {
        return self.source == .keybind;
    }

    /// Check if this message is private.
    pub fn isPrivate(self: PipeMessage) bool {
        return self.is_private;
    }

    /// Get the payload.
    pub fn getPayload(self: PipeMessage) ?[]const u8 {
        return self.payload;
    }

    /// Get an argument by key.
    pub fn getArg(self: PipeMessage, key: []const u8) ?[]const u8 {
        return self.args.get(key);
    }

    /// Get the source ID (CLI pipe ID or plugin ID).
    pub fn getSourceId(self: PipeMessage) ?u32 {
        return switch (self.source) {
            .cli => |id| id,
            .plugin => |id| id,
            .keybind => null,
        };
    }

    /// Get the source name.
    pub fn getSourceName(self: PipeMessage) []const u8 {
        return switch (self.source) {
            .cli => "CLI",
            .plugin => "Plugin",
            .keybind => "Keybind",
        };
    }

    /// Get a string representation.
    pub fn toString(self: PipeMessage) []u8 {
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(std.testing.allocator);

        const source_name = self.getSourceName();
        try buf.appendSlice(std.testing.allocator, source_name);
        try buf.appendSlice(std.testing.allocator, ": ");
        try buf.appendSlice(std.testing.allocator, self.name);

        if (self.payload) |p| {
            try buf.appendSlice(std.testing.allocator, " [");
            try buf.appendSlice(std.testing.allocator, p);
            try buf.appendSlice(std.testing.allocator, "]");
        }

        return buf.toOwnedSlice();
    }
};

// ===========================================================================
// Tests
// ===========================================================================

test "zeg utils plugin_api pipe_message PipeMessage init" {
    var msg = PipeMessage.init(@as(PipeSource, .{ .cli = 0 }), "test_pipe");
    defer msg.deinit();

    try std.testing.expect(msg.isFromCli());
    try std.testing.expect(!msg.isPrivate());
    try std.testing.expectEqualStrings("test_pipe", msg.name);
}

test "zeg utils plugin_api pipe_message PipeMessage withPayload" {
    var msg = PipeMessage.init(@as(PipeSource, .{ .plugin = 0 }), "my_pipe").withPayload("hello");
    defer msg.deinit();

    try std.testing.expectEqualStrings("hello", msg.getPayload().?);
}

test "zeg utils plugin_api pipe_message PipeMessage withArg" {
    var msg = PipeMessage.init(.keybind, "pipe_cmd").withArg("key", "value");
    defer msg.deinit();

    try std.testing.expectEqualStrings("value", msg.getArg("key").?);
}
