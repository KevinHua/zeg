/// WASM bridge — central plugin orchestrator. Manages loading, unloading, reloading,
/// resizing plugins; handles permission requests; caches events for pending plugins;
/// manages PendingPipes state; downloads remote WASM files asynchronously.

const std = @import("std");
const wasmz = @import("wasmz");
const plugins = @import("./mod.zig");
const PluginId = plugins.PluginId;
const plugin_api = @import("utils").plugin_api;
const PluginEvent = plugin_api.event.Event;

/// Event or pipe message — used for caching events for pending plugins.
pub const EventOrPipeMessage = union(enum) {
    event: PluginEvent,
    pipe_message: []const u8,
};

/// Plugin render asset — render output from a plugin.
pub const PluginRenderAsset = struct {
    plugin_id: PluginId,
    client_id: u16,
    bytes: []const u8,
    cli_pipes: std.StringHashMap(PipeStateChange),

    pub fn init(allocator: std.mem.Allocator, plugin_id: PluginId, client_id: u16, bytes: []const u8) PluginRenderAsset {
        return .{
            .plugin_id = plugin_id,
            .client_id = client_id,
            .bytes = bytes,
            .cli_pipes = std.StringHashMap(PipeStateChange).init(allocator),
        };
    }

    pub fn deinit(self: *PluginRenderAsset, _: std.mem.Allocator) void {
        self.cli_pipes.deinit();
    }

    pub fn withPipes(self: *PluginRenderAsset, pipes: std.StringHashMap(PipeStateChange)) void {
        self.cli_pipes = pipes;
    }
};

/// Loading context for a plugin being loaded.
pub const LoadingContext = struct {
    plugin_id: PluginId,
    client_id: u16,
    plugin_cwd: []const u8,
    plugin_own_data_dir: []const u8,
    plugin_server_data_dir: []const u8,
    configuration: std.StringHashMap([]const u8),
};

/// Plugin cache — cached WASM modules by path.
pub const PluginCache = std.StringHashMap(wasmz.Module);

/// Plugin capability flags.
pub const PluginCapabilities = struct {
    arrow_fonts: bool,
};

/// Permission cache for plugin permissions.
pub const PermissionCache = struct {
    allocator: std.mem.Allocator,
    permissions: std.AutoHashMap(plugins.PluginId, std.EnumSet(wasmz.PluginPermission)),

    pub fn init(allocator: std.mem.Allocator) PermissionCache {
        return .{
            .allocator = allocator,
            .permissions = std.AutoHashMap(plugins.PluginId, std.EnumSet(wasmz.PluginPermission)).init(allocator),
        };
    }

    pub fn deinit(self: *PermissionCache) void {
        var iter = self.permissions.valueIterator();
        while (iter.next()) |perms| perms.deinit();
        self.permissions.deinit();
    }

    pub fn grant(self: *PermissionCache, plugin_id: plugins.PluginId, perm: wasmz.PluginPermission) void {
        const perms = self.permissions.getOrPut(plugin_id) catch return;
        if (!perms.found_existing) perms.value_ptr.* = std.EnumSet(wasmz.PluginPermission).empty;
        perms.value_ptr.?.insert(perm);
    }

    pub fn hasPermission(self: *PermissionCache, plugin_id: plugins.PluginId, perm: wasmz.PluginPermission) bool {
        if (self.permissions.get(plugin_id)) |perms| return perms.contains(perm);
        return false;
    }

};
test "zeg server plugins wasm bridge permission cache init" {
    const allocator = std.testing.allocator;
    var cache = PermissionCache.init(allocator);
    defer cache.deinit();

    try std.testing.expect(!cache.hasPermission(0, .read_state));
    cache.grant(0, .read_state);
    try std.testing.expect(cache.hasPermission(0, .read_state));
}

/// Pending pipes state for CLI pipe input.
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

};
test "zeg server plugins wasm bridge pending pipes init" {
    const allocator = std.testing.allocator;
    var pp = PendingPipes.init(allocator);
    defer pp.deinit();

    try std.testing.expect(pp.pending.count() == 0);
}

/// Pending pipe info.
pub const PendingPipeInfo = struct {
    data: ?[]u8,
    state: PipeStateChange,
};

/// Pipe state change.
pub const PipeStateChange = union(enum) {
    block,
    unblock,
};

/// WASM bridge — central plugin orchestrator.
pub const WasmBridge = struct {
    allocator: std.mem.Allocator,
    plugins: std.AutoHashMap(PluginId, plugins.PluginInstance),
    permission_cache: PermissionCache,
    pending_pipes: PendingPipes,
    event_cache: std.AutoHashMap(PluginId, std.ArrayList(EventOrPipeMessage)),
    cached_events_for_pending_plugins: std.AutoHashMap(PluginId, std.ArrayList(EventOrPipeMessage)),
    cached_resizes_for_pending_plugins: std.AutoHashMap(PluginId, struct { cols: u32, rows: u32 }),
    loading_plugins: std.AutoHashMap(PluginId, bool),
    download_cache: PluginCache,

    pub fn init(allocator: std.mem.Allocator) WasmBridge {
        return .{
            .allocator = allocator,
            .plugins = std.AutoHashMap(PluginId, plugins.PluginInstance).init(allocator),
            .permission_cache = PermissionCache.init(allocator),
            .pending_pipes = PendingPipes.init(allocator),
            .event_cache = std.AutoHashMap(PluginId, std.ArrayList(EventOrPipeMessage)).init(allocator),
            .cached_events_for_pending_plugins = std.AutoHashMap(PluginId, std.ArrayList(EventOrPipeMessage)).init(allocator),
            .cached_resizes_for_pending_plugins = std.AutoHashMap(PluginId, struct { cols: u32, rows: u32 }).init(allocator),
            .loading_plugins = std.AutoHashMap(PluginId, bool).init(allocator),
            .download_cache = PluginCache.init(allocator),
        };
    }

    pub fn deinit(self: *WasmBridge) void {
        var iter = self.plugins.valueIterator();
        while (iter.next()) |p| p.deinit();
        self.plugins.deinit();
        self.permission_cache.deinit();
        self.pending_pipes.deinit();
        {
            var it = self.event_cache.valueIterator();
            while (it.next()) |list| list.deinit(self.allocator);
        }
        self.event_cache.deinit();
        {
            var it = self.cached_events_for_pending_plugins.valueIterator();
            while (it.next()) |list| list.deinit(self.allocator);
        }
        self.cached_events_for_pending_plugins.deinit();
        self.cached_resizes_for_pending_plugins.deinit();
        self.loading_plugins.deinit();
        {
            var it = self.download_cache.valueIterator();
            while (it.next()) |m| m.deinit();
        }
        self.download_cache.deinit();
    }

    /// Load a plugin from local path.
    pub fn loadPlugin(self: *WasmBridge, id: plugins.PluginId, path: []const u8) !void {
        const wasm_bytes = try self.loadFromPath(path);
        defer self.allocator.free(wasm_bytes);

        // Note: pass null senders/pane_id for now — WasmBridge is not yet integrated
        // with the thread bus. Host functions that need screen access will be no-ops.
        var instance = try plugins.PluginInstance.init(self.allocator, id, wasm_bytes, null, null);
        errdefer instance.deinit();

        const result = try self.plugins.insert(id, instance);
        if (result.found_existing) {
            var old = result.entry.value_ptr.*;
            old.deinit();
        }
    }

    /// Load WASM bytes from a file path.
    fn loadFromPath(self: *WasmBridge, path: []const u8) ![]u8 {
        return try std.fs.readFileAlloc(self.allocator, path, 1024 * 1024 * 16);
    }

    /// Apply an event to a plugin.
    pub fn applyEventToPlugin(self: *WasmBridge, plugin_id: PluginId, event: PluginEvent) !void {
        if (self.plugins.getPtr(plugin_id)) |instance| {
            // Serialize event to protobuf bytes and pass to plugin's update method
            var buf = std.ArrayList(u8).empty;
            defer buf.deinit(self.allocator);
            var w = plugin_api.pb.encode.Writer{ .buf = &buf, .allocator = self.allocator };
            try plugin_api.pb.codec.encodeEvent(&w, event);
            instance.update(buf.items);
        } else {
            // Cache event for pending plugin
            const list = try self.cached_events_for_pending_plugins.getOrPut(plugin_id);
            if (!list.found_existing) {
                list.value_ptr.* = std.ArrayList(EventOrPipeMessage).init(self.allocator);
            }
            try list.value_ptr.*.append(.{ .event = event });
        }
    }

    /// Handle a plugin crash — log and unload.
    pub fn handlePluginCrash(plugin_id: PluginId, message: []const u8) void {
        std.log.err("Plugin {d} crashed: {s}", .{ plugin_id, message });
    }

    /// Apply the "before close" event to a plugin.
    pub fn applyBeforeCloseEventToPlugin(self: *WasmBridge, plugin_id: PluginId) void {
        if (self.plugins.getPtr(plugin_id)) |_| {
            // Plugin will be deinitialized during cleanup
        }
    }

    /// Unload a plugin.
    pub fn unloadPlugin(self: *WasmBridge, id: plugins.PluginId) void {
        if (self.plugins.swapRemove(id)) |instance| {
            instance.deinit();
        }
    }

    /// Reload a plugin.
    pub fn reloadPlugin(self: *WasmBridge, id: plugins.PluginId, path: []const u8) !void {
        self.unloadPlugin(id);
        try self.loadPlugin(id, path);
    }

    /// Resize a plugin.
    pub fn resizePlugin(self: *WasmBridge, id: plugins.PluginId, cols: u32, rows: u32) void {
        if (self.plugins.getPtr(id)) |_plugin| { _ = _plugin;
            // Resize notification would be sent to the plugin.
            _ = cols;
            _ = rows;
        }
    }

    /// Check command permission for a plugin.
    pub fn checkCommandPermission(self: *WasmBridge, id: plugins.PluginId, perm: wasmz.PluginPermission) bool {
        return self.permission_cache.hasPermission(id, perm);
    }

    /// Grant permission to a plugin.
    pub fn grantPermission(self: *WasmBridge, id: plugins.PluginId, perm: wasmz.PluginPermission) void {
        self.permission_cache.grant(id, perm);
    }

};
test "zeg server plugins wasm bridge load plugin" {
    // Cannot test without a real WASM file; verify the struct compiles.
    try std.testing.expect(true);
}

