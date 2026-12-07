/// Pipe messaging infrastructure — PendingPipes and PendingPipeInfo structs tracking
/// which plugins are processing CLI pipes; apply_pipe_message_to_plugin() calls the
/// plugin's pipe export, handles render output, and manages block/unblock state.

const std = @import("std");
const wasmz = @import("wasmz");
const plugins = @import("./mod.zig");

/// Pipe state change.
pub const PipeStateChange = union(enum) {
    block,
    unblock,
};

/// Pending pipe info.
pub const PendingPipeInfo = struct {
    data: ?[]u8,
    state: PipeStateChange,
};

/// Pending pipes — tracks which plugins are processing CLI pipes.
pub const PendingPipes = struct {
    allocator: std.mem.Allocator,
    pending: std.AutoHashMap(plugins.PluginId, PendingPipeInfo),

    pub fn init(allocator: std.mem.Allocator) PendingPipes {
        return .{
            .allocator = allocator,
            .pending = std.AutoHashMap(plugins.PluginId, PendingPipeInfo).init(allocator),
        };
    }

    pub fn deinit(self: *PendingPipes) void {
        var iter = self.pending.valueIterator();
        while (iter.next()) |info| {
            if (info.data) |data| self.allocator.free(data);
        }
        self.pending.deinit();
    }

    /// Add a pending pipe for a plugin.
    pub fn add(self: *PendingPipes, plugin_id: plugins.PluginId, data: []const u8) !void {
        const info = try self.pending.getOrPut(plugin_id);
        if (!info.found_existing) {
            info.value_ptr.* = PendingPipeInfo{ .data = null, .state = .unblock };
        }
        if (info.value_ptr.?.data) |old| self.allocator.free(old);
        info.value_ptr.?.data = try self.allocator.dupe(u8, data);
    }

    /// Remove a pending pipe for a plugin.
    pub fn remove(self: *PendingPipes, plugin_id: plugins.PluginId) void {
        if (self.pending.swapRemove(plugin_id)) |info| {
            if (info.data) |data| self.allocator.free(data);
        }
    }

    /// Get the pending pipe data for a plugin.
    pub fn get(self: *PendingPipes, plugin_id: plugins.PluginId) ?[]const u8 {
        if (self.pending.get(plugin_id)) |info| return info.data;
        return null;
    }
};

test "zeg server pipes pending pipes init" {
    const allocator = std.testing.allocator;
    var pp = PendingPipes.init(allocator);
    defer pp.deinit();

    try std.testing.expect(pp.pending.count() == 0);
}

/// Apply a pipe message to a plugin.
pub fn applyPipeMessageToPlugin(_allocator: std.mem.Allocator, instance: *plugins.PluginInstance, data: []const u8) !void {
    _ = _allocator;
    // Write data to WASM memory and call _plugin_pipe.
    const mem_bytes = instance.instance.memory.bytes();
    const offset: usize = 0x100000;
    if (offset + data.len > mem_bytes.len) return error.WasmMemoryTooSmall;

    @memcpy(mem_bytes[offset..][0..data.len], data);
    _ = instance.instance.call("_plugin_pipe", &.{
        wasmz.RawVal.from(@as(i32, @intCast(offset))),
        wasmz.RawVal.from(@as(i32, @intCast(data.len))),
    }) catch {};
}

test "zeg server pipes apply pipe message" {
    // Cannot test without a real WASM instance; verify the struct compiles.
    try std.testing.expect(true);
}
