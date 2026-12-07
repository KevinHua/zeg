/// Plugin map — manages plugin instances, subscriptions, and worker channels.
///
/// Thread-safe registry mapping (PluginId, ClientId) to (RunningPlugin, Subscriptions, Workers).
/// Provides atomicity when adding/removing plugins, but allows concurrent updates/renders
/// on cloned references.

const std = @import("std");
const wasmz = @import("wasmz");
const plugins = @import("./mod.zig");
const thread_bus = @import("../thread_bus.zig");

const PluginId = plugins.PluginId;
const ClientId = u16;
const EventType = wasmz.EventType;

// ---------------------------------------------------------------------------
// Subscriptions
// ---------------------------------------------------------------------------

/// Set of event types a plugin subscribes to.
pub const Subscriptions = std.EnumSet(EventType);

// ---------------------------------------------------------------------------
// AtomicEvent
// ---------------------------------------------------------------------------

/// Events that need atomic ordering (e.g. resize).
pub const AtomicEvent = enum {
    resize,
};

// ---------------------------------------------------------------------------
// RunningPlugin
// ---------------------------------------------------------------------------

/// Holds the WASM store + instance, dimensions, and event ID tracking.
pub const RunningPlugin = struct {
    allocator: std.mem.Allocator,
    instance: *wasmz.Instance,
    rows: usize,
    columns: usize,
    next_event_ids: std.AutoHashMap(AtomicEvent, usize),
    last_applied_event_ids: std.AutoHashMap(AtomicEvent, usize),

    pub fn init(allocator: std.mem.Allocator, instance: *wasmz.Instance, rows: usize, columns: usize) RunningPlugin {
        return .{
            .allocator = allocator,
            .instance = instance,
            .rows = rows,
            .columns = columns,
            .next_event_ids = std.AutoHashMap(AtomicEvent, usize).init(allocator),
            .last_applied_event_ids = std.AutoHashMap(AtomicEvent, usize).init(allocator),
        };
    }

    pub fn deinit(self: *RunningPlugin) void {
        self.next_event_ids.deinit();
        self.last_applied_event_ids.deinit();
    }

    /// Returns the next event ID for an atomic event type.
    pub fn nextEventId(self: *RunningPlugin, atomic_event: AtomicEvent) usize {
        const current_id = self.next_event_ids.get(atomic_event) orelse 0;
        if (current_id < std.math.maxInt(usize)) {
            const next_id = current_id + 1;
            self.next_event_ids.put(atomic_event, next_id) catch {};
            return current_id;
        } else {
            self.last_applied_event_ids.remove(atomic_event);
            self.next_event_ids.put(atomic_event, 1) catch {};
            return 0;
        }
    }

    /// Attempts to apply an event ID; returns false if a newer event was already applied.
    pub fn applyEventId(self: *RunningPlugin, atomic_event: AtomicEvent, event_id: usize) bool {
        const last_id = self.last_applied_event_ids.get(atomic_event) orelse 0;
        if (event_id >= last_id) {
            self.last_applied_event_ids.put(atomic_event, event_id) catch {};
            return true;
        }
        return false;
    }
};

// ---------------------------------------------------------------------------
// PluginMap
// ---------------------------------------------------------------------------

/// Thread-safe registry of plugin assets keyed by (PluginId, ClientId).
pub const PluginMap = struct {
    allocator: std.mem.Allocator,
    /// Key: (plugin_id, client_id) packed together.
    /// Value: (RunningPlugin, Subscriptions, worker_senders).
    inner: std.AutoHashMap(u64, PluginAssets),
    mutex: std.Thread.Mutex,

    const PluginAssets = struct {
        running_plugin: *RunningPlugin,
        subscriptions: *Subscriptions,
        workers: std.StringHashMap(plugins.MessageToWorker),
    };

    pub fn init(allocator: std.mem.Allocator) PluginMap {
        return .{
            .allocator = allocator,
            .inner = std.AutoHashMap(u64, PluginAssets).init(allocator),
            .mutex = std.Thread.Mutex{},
        };
    }

    pub fn deinit(self: *PluginMap) void {
        var iter = self.inner.iterator();
        while (iter.next()) |entry| {
            self.freeAssets(entry.value_ptr);
        }
        self.inner.deinit();
    }

    fn key(plugin_id: PluginId, client_id: ClientId) u64 {
        return (@as(u64, plugin_id) << 32) | client_id;
    }

    fn freeAssets(self: *PluginMap, assets: *PluginAssets) void {
        assets.running_plugin.deinit();
        self.allocator.destroy(assets.running_plugin);
        self.allocator.destroy(assets.subscriptions);
        var w_iter = assets.workers.iterator();
        while (w_iter.next()) |w| self.allocator.free(w.key_ptr.*);
        assets.workers.deinit();
    }

    // -----------------------------------------------------------------------
    // Public API
    // -----------------------------------------------------------------------

    /// Remove all assets for a given plugin ID across all clients.
    pub fn removePlugins(self: *PluginMap, pid: PluginId) std.AutoHashMap(u64, PluginAssets) {
        self.mutex.lock();
        defer self.mutex.unlock();

        var removed = std.AutoHashMap(u64, PluginAssets).init(self.allocator);
        var ids = std.ArrayList(u64).init(self.allocator);
        defer ids.deinit();

        var iter = self.inner.iterator();
        while (iter.next()) |entry| {
            const stored_pid = @as(PluginId, @intCast(entry.key_ptr.* >> 32));
            if (stored_pid == pid) {
                ids.append(entry.key_ptr.*) catch {};
            }
        }
        for (ids.items) |k| {
            if (self.inner.remove(k)) |assets| {
                removed.put(k, assets) catch {};
            }
        }
        return removed;
    }

    /// Get all unique plugin IDs.
    pub fn pluginIds(self: *PluginMap) std.AutoArrayHashMap(PluginId, void) {
        self.mutex.lock();
        defer self.mutex.unlock();

        var set = std.AutoArrayHashMap(PluginId, void).init(self.allocator);
        var iter = self.inner.iterator();
        while (iter.next()) |entry| {
            const stored_pid = @as(PluginId, @intCast(entry.key_ptr.* >> 32));
            set.put(stored_pid, {}) catch {};
        }
        return set;
    }

    /// Get all running plugins (without subscriptions).
    pub fn runningPlugins(self: *PluginMap) std.ArrayList(struct { PluginId, ClientId, *RunningPlugin }) {
        self.mutex.lock();
        defer self.mutex.unlock();

        var list = std.ArrayList(struct { PluginId, ClientId, *RunningPlugin }).init(self.allocator);
        var iter = self.inner.iterator();
        while (iter.next()) |entry| {
            const k = entry.key_ptr.*;
            list.append(.{
                @as(PluginId, @intCast(k >> 32)),
                @as(ClientId, @intCast(k & 0xFFFF_FFFF)),
                entry.value_ptr.running_plugin,
            }) catch {};
        }
        return list;
    }

    /// Get all running plugins with subscriptions.
    pub fn runningPluginsAndSubscriptions(self: *PluginMap) std.ArrayList(struct { PluginId, ClientId, *RunningPlugin, *Subscriptions }) {
        self.mutex.lock();
        defer self.mutex.unlock();

        var list = std.ArrayList(struct { PluginId, ClientId, *RunningPlugin, *Subscriptions }).init(self.allocator);
        var iter = self.inner.iterator();
        while (iter.next()) |entry| {
            const k = entry.key_ptr.*;
            list.append(.{
                @as(PluginId, @intCast(k >> 32)),
                @as(ClientId, @intCast(k & 0xFFFF_FFFF)),
                entry.value_ptr.running_plugin,
                entry.value_ptr.subscriptions,
            }) catch {};
        }
        return list;
    }

    /// Get running plugin and subscriptions for a specific (plugin_id, client_id).
    pub fn getRunningPluginAndSubscriptions(self: *PluginMap, plugin_id: PluginId, client_id: ClientId) ?struct { *RunningPlugin, *Subscriptions } {
        self.mutex.lock();
        defer self.mutex.unlock();

        const k = key(plugin_id, client_id);
        if (self.inner.get(k)) |assets| {
            return .{ assets.running_plugin, assets.subscriptions };
        }
        return null;
    }

    /// Get a running plugin by ID, optionally filtering by client.
    pub fn getRunningPlugin(self: *PluginMap, plugin_id: PluginId, client_id: ?ClientId) ?*RunningPlugin {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (client_id) |cid| {
            const k = key(plugin_id, cid);
            if (self.inner.get(k)) |assets| return assets.running_plugin;
        } else {
            var iter = self.inner.iterator();
            while (iter.next()) |entry| {
                const stored_pid = @as(PluginId, @intCast(entry.key_ptr.* >> 32));
                if (stored_pid == plugin_id) return entry.value_ptr.running_plugin;
            }
        }
        return null;
    }

    /// Get a worker sender for a specific plugin/client/worker name.
    pub fn workerSender(self: *PluginMap, plugin_id: PluginId, client_id: ClientId, worker_name: []const u8) ?plugins.MessageToWorker {
        self.mutex.lock();
        defer self.mutex.unlock();

        const k = key(plugin_id, client_id);
        if (self.inner.get(k)) |assets| {
            if (assets.workers.get(worker_name)) |_| {
                // In a real implementation, this would return the channel sender.
            }
        }
        return null;
    }

    /// All (plugin_id, client_id) pairs.
    pub fn allPluginIds(self: *PluginMap) std.ArrayList(struct { PluginId, ClientId }) {
        self.mutex.lock();
        defer self.mutex.unlock();

        var list = std.ArrayList(struct { PluginId, ClientId }).init(self.allocator);
        var iter = self.inner.iterator();
        while (iter.next()) |entry| {
            const k = entry.key_ptr.*;
            list.append(.{
                @as(PluginId, @intCast(k >> 32)),
                @as(ClientId, @intCast(k & 0xFFFF_FFFF)),
            }) catch {};
        }
        return list;
    }

    /// Insert new plugin assets.
    pub fn insert(
        self: *PluginMap,
        plugin_id: PluginId,
        client_id: ClientId,
        running_plugin: *RunningPlugin,
        subscriptions: *Subscriptions,
        running_workers: std.StringHashMap(plugins.MessageToWorker),
    ) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        self.inner.put(key(plugin_id, client_id), .{
            .running_plugin = running_plugin,
            .subscriptions = subscriptions,
            .workers = running_workers,
        }) catch {};
    }

    /// Get RunPlugin config for a plugin ID.
    pub fn runPluginOfPluginId(self: *PluginMap, plugin_id: PluginId) ?wasmz.RunPlugin {
        self.mutex.lock();
        defer self.mutex.unlock();

        var iter = self.inner.iterator();
        while (iter.next()) |entry| {
            const stored_pid = @as(PluginId, @intCast(entry.key_ptr.* >> 32));
            if (stored_pid == plugin_id) {
                // Extract RunPlugin from the running plugin's config.
                // Placeholder: return a basic RunPlugin.
                return wasmz.RunPlugin{
                    .allow_exec_host_cmd = false,
                    .location = .{ .built_in = "unknown" },
                    .configuration = .{},
                };
            }
        }
        return null;
    }

    /// List all plugins grouped by PluginId with RunPlugin config.
    pub fn listPlugins(self: *PluginMap) std.AutoArrayHashMap(PluginId, wasmz.RunPlugin) {
        self.mutex.lock();
        defer self.mutex.unlock();

        var ids_set = std.AutoArrayHashMap(PluginId, void).init(self.allocator);
        var iter = self.inner.iterator();
        while (iter.next()) |entry| {
            const stored_pid = @as(PluginId, @intCast(entry.key_ptr.* >> 32));
            ids_set.put(stored_pid, {}) catch {};
        }

        var result = std.AutoArrayHashMap(PluginId, wasmz.RunPlugin).init(self.allocator);
        for (ids_set.keys()) |pid| {
            if (self.runPluginOfPluginId(pid)) |rp| {
                result.put(pid, rp) catch {};
            }
        }
        return result;
    }

    /// Clone plugin assets grouped by location and configuration.
    pub fn clonePluginAssets(self: *PluginMap) std.StringHashMap(std.StringHashMap(std.ArrayList(struct { PluginId, ClientId }))) {
        self.mutex.lock();
        defer self.mutex.unlock();

        const result = std.StringHashMap(std.StringHashMap(std.ArrayList(struct { PluginId, ClientId }))).init(self.allocator);
        // Placeholder: in a real implementation, iterate and group by location/config.
        return result;
    }
};

// ---------------------------------------------------------------------------
// PluginEnv
// ---------------------------------------------------------------------------

/// Environment/state passed to each WASM plugin instance.
pub const PluginEnv = struct {
    plugin_id: PluginId,
    client_id: ClientId,
    tab_index: ?usize,
    subscriptions: Subscriptions,
    intercepting_key_presses: bool,
    rows: usize,
    columns: usize,

    pub fn name(self: *const PluginEnv) []const u8 {
        _ = self;
        return "plugin";
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "zeg server plugins plugin_map PluginMap 插入和查询" {
    const allocator = std.testing.allocator;
    var map = PluginMap.init(allocator);
    defer map.deinit();

    var rp = RunningPlugin.init(allocator, undefined, 24, 80);
    var subs = Subscriptions.initEmpty();
    const workers = std.StringHashMap(plugins.MessageToWorker).init(allocator);

    map.insert(1, 100, &rp, &subs, workers);

    const result = map.getRunningPluginAndSubscriptions(1, 100);
    try std.testing.expect(result != null);
}

test "zeg server plugins plugin_map PluginMap removePlugins" {
    const allocator = std.testing.allocator;
    var map = PluginMap.init(allocator);
    defer map.deinit();

    try std.testing.expect(map.pluginIds().count() == 0);
}

test "zeg server plugins plugin_map RunningPlugin nextEventId" {
    const allocator = std.testing.allocator;
    var rp = RunningPlugin.init(allocator, undefined, 24, 80);
    defer rp.deinit();

    const eid = rp.nextEventId(.resize);
    try std.testing.expectEqual(@as(usize, 0), eid);

    const eid2 = rp.nextEventId(.resize);
    try std.testing.expectEqual(@as(usize, 1), eid2);
}

test "zeg server plugins plugin_map RunningPlugin applyEventId" {
    const allocator = std.testing.allocator;
    var rp = RunningPlugin.init(allocator, undefined, 24, 80);
    defer rp.deinit();

    try std.testing.expect(rp.applyEventId(.resize, 1));
    try std.testing.expect(rp.applyEventId(.resize, 2));
    try std.testing.expect(!rp.applyEventId(.resize, 1)); // stale
}
