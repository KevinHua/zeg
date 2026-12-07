/// Plugins — WASM plugin loading, execution, and management.
///
/// Uses the wasmz runtime (`github.com/KevinHua/wasmz`, package dependency) to
/// compile and execute WASM plugins.
/// The plugin lifecycle follows the plugin protocol:
///   1. Load WASM bytes, compile, instantiate
///   2. Call _plugin_init() once
///   3. On each event: write data to WASM memory, call _plugin_update(ptr, len)
///   4. On render: call _plugin_render(buf, max_len) -> rendered_len, read output
const std = @import("std");
const wasmz = @import("wasmz");
const wasi = @import("wasi");
const utils = @import("utils");
const thread_bus = @import("../thread_bus.zig");
const Bus = thread_bus.Bus;
const ScreenInstruction = thread_bus.ScreenInstruction;

pub const PluginId = u32;

// Plugin loader — resolves WASM bytes, creates WASI context.
pub const plugin_loader = @import("plugin_loader.zig");
pub const PluginLoader = plugin_loader.PluginLoader;

// Plugin worker — wraps WASM instance for worker export.
pub const plugin_worker = @import("plugin_worker.zig");
pub const MessageToWorker = plugin_worker.MessageToWorker;
pub const RunningWorker = plugin_worker.RunningWorker;

// WASM bridge — legacy reference (superseded by PluginThread/PluginInstance).
// Types from wasm_bridge.zig (PermissionCache, PendingPipes, WasmBridge) are
// not currently used — the active plugin system lives in this file.
pub const wasm_bridge = @import("wasm_bridge.zig");

// Pipes — pipe messaging infrastructure.
pub const pipes = @import("pipes.zig");
pub const PipeStateChange = pipes.PipeStateChange;
pub const PendingPipeInfo = pipes.PendingPipeInfo;

// Pinned executor — dynamic thread pool with plugin pinning.
pub const pinned_executor = @import("pinned_executor.zig");
pub const Job = pinned_executor.Job;
pub const ExecutionThread = pinned_executor.ExecutionThread;
pub const PinnedExecutor = pinned_executor.PinnedExecutor;

// Watch filesystem — monitors plugin directory for changes.
pub const watch_filesystem = @import("watch_filesystem.zig");
pub const FileSystemEvent = watch_filesystem.FileSystemEvent;
pub const FilesystemWatcher = watch_filesystem.FilesystemWatcher;

// Plugin map — plugin instance registry.
pub const plugin_map = @import("plugin_map.zig");
pub const PluginMap = plugin_map.PluginMap;
pub const RunningPlugin = plugin_map.RunningPlugin;
pub const Subscriptions = plugin_map.Subscriptions;
pub const PluginEnv = plugin_map.PluginEnv;

// Zeg exports — WASM host exports for plugins.
pub const zeg_exports = @import("zeg_exports.zig");

/// Plugin instruction variants for inter-thread communication.
pub const PluginInstruction = union(enum) {
    update: UpdatePayload,
    render: RenderPayload,
    load: LoadPluginPayload,
    query_response: QueryResponsePayload,
    exit,
};

pub const QueryResponsePayload = struct {
    plugin_id: PluginId,
    data: []const u8,
    should_free: bool = true,
};

pub const UpdatePayload = struct {
    plugin_id: PluginId,
    bytes: []const u8,
    /// If true, the plugin thread will free `bytes` after dispatching.
    should_free: bool = false,
};

pub const RenderPayload = struct {
    plugin_id: PluginId,
};

pub const LoadPluginPayload = struct {
    plugin_id: PluginId,
    file_path: []const u8,
    configuration: []const u8 = "",
    pane_id: ?u32 = null,
};

/// Fixed offset in the WASM linear memory for update data.
const UPDATE_DATA_OFFSET: u32 = 0x100000;
/// Fixed offset for render output buffer.
const RENDER_OUTPUT_OFFSET: u32 = 0x110000;
/// Maximum render output size.
const MAX_RENDER_OUTPUT: u32 = 4096;

/// A loaded plugin WASM instance.
pub const PluginInstance = struct {
    id: PluginId,
    allocator: std.mem.Allocator,
    engine: wasmz.Engine,
    arc: wasmz.ArcModule,
    store: *wasmz.Store,
    instance: *wasmz.Instance,
    /// Host data pointer for plugin host functions — freed in deinit.
    host_data_ptr: *zeg_exports.PluginHostData,
    /// WASI preview1 host (null if module doesn't use WASI).
    wasi_host: ?wasi.preview1.Host,
    /// File-backed WASM bytes, when this instance owns them.
    ///
    /// `wasmz.Module.compile` borrows function bodies from the input slice, so
    /// file-backed plugin buffers must outlive the compiled module; the plugin
    /// thread hands ownership over here and `deinit` frees it. Embedded images
    /// are static `.rodata` and leave this null.
    wasm_owned: ?[]u8 = null,

    /// Compile and instantiate a WASM plugin module.
    ///
    /// Creates a Linker with plugin host functions (get_plugin_ids, etc.)
    /// and registers them before instantiation so the plugin can resolve
    /// its `env` module imports.
    ///
    /// Parameters:
    ///   allocator  — Memory allocator for engine, store, and instance.
    ///   id         — Unique plugin ID.
    ///   wasm_bytes — Raw WASM bytecode.
    ///   senders    — Optional thread senders for routing host function
    ///                calls to the screen/pty threads (may be null in tests).
    ///   pane_id    — Optional pane_id for this plugin instance (used by
    ///                closeSelf, setSelectable, etc.).
    ///
    /// Returns a PluginInstance with _plugin_init already called (if exported).
    pub fn init(allocator: std.mem.Allocator, id: PluginId, wasm_bytes: []const u8, senders: ?*const thread_bus.ThreadSenders, pane_id: ?u32) !PluginInstance {
        var engine = try wasmz.Engine.init(allocator, .{});
        errdefer engine.deinit();

        var arc = try wasmz.Module.compileArc(engine, wasm_bytes);
        errdefer if (arc.releaseUnwrap()) |m| {
            var mm = m;
            mm.deinit();
        };

        var store = try allocator.create(wasmz.Store);
        store.* = try wasmz.Store.init(allocator, engine);
        errdefer {
            store.deinit();
            allocator.destroy(store);
        }

        // Host data passed to plugin host function callbacks
        const host_data_ptr = try allocator.create(zeg_exports.PluginHostData);
        host_data_ptr.* = .{ .allocator = allocator, .plugin_id = id, .pane_id = pane_id };
        if (senders) |s| {
            if (s.to_screen) |sender| {
                host_data_ptr.send_to_screen = sender;
            }
            if (s.to_server) |sender| {
                host_data_ptr.send_to_server = sender;
            }
            if (s.to_background_jobs) |sender| {
                host_data_ptr.send_to_background_jobs = sender;
            }
            if (s.to_plugin) |sender| {
                host_data_ptr.send_to_plugin = sender;
            }
            if (s.to_pty) |sender| {
                host_data_ptr.send_to_pty = sender;
            }
        }
        errdefer allocator.destroy(host_data_ptr);

        // Build linker with plugin env functions (get_plugin_ids, etc.)
        var linker = wasmz.Linker.empty;
        errdefer linker.deinit(allocator);
        try zeg_exports.registerHostExports(&linker, allocator, host_data_ptr);

        // Check if the module needs WASI and set up WASI host if so
        var wasi_host: ?wasi.preview1.Host = null;
        {
            const module = arc.value;
            var needs_wasi = false;
            for (module.imported_funcs) |def| {
                if (std.mem.eql(u8, def.module_name, "wasi_snapshot_preview1")) {
                    needs_wasi = true;
                    break;
                }
            }
            if (needs_wasi) {
                var host = wasi.preview1.Host.init(allocator);
                // Set stdout/stderr to host process output for plugin debug logging
                host.setStdout(.stdout());
                host.setStderr(.stderr());
                // Add WASI functions to linker under "wasi_snapshot_preview1" module
                host.addToLinker(&linker, allocator) catch |err| {
                    host.deinit();
                    return err;
                };
                wasi_host = host;
            }
        }

        var instance = try allocator.create(wasmz.Instance);
        instance.* = wasmz.Instance.init(store, arc.retain(), linker) catch |err| {
            if (wasi_host) |*h| h.deinit();
            allocator.destroy(instance);
            return err;
        };
        // Linker maps freed — HostFunc values were copied by Instance.init
        linker.deinit(allocator);

        // Call _plugin_init if the plugin exports it — it's optional.
        if (instance.call("_plugin_init", &.{})) |_| {} else |_| {}

        return PluginInstance{
            .id = id,
            .allocator = allocator,
            .engine = engine,
            .arc = arc,
            .store = store,
            .instance = instance,
            .host_data_ptr = host_data_ptr,
            .wasi_host = wasi_host,
        };
    }

    pub fn deinit(self: *PluginInstance) void {
        // Stop filesystem watcher thread if running
        if (self.host_data_ptr.watch_watcher) |*watcher| {
            watcher.deinit();
        }
        self.instance.deinit();
        self.allocator.destroy(self.instance);
        self.store.deinit();
        self.allocator.destroy(self.store);
        self.allocator.destroy(self.host_data_ptr);
        if (self.wasi_host) |*h| h.deinit();
        if (self.arc.releaseUnwrap()) |m| {
            var mm = m;
            mm.deinit();
        }
        self.engine.deinit();
        if (self.wasm_owned) |bytes| self.allocator.free(bytes);
    }

    /// Send event data to the plugin. Serializes `data` into the plugin's
    /// WASM linear memory at a fixed offset, then calls _plugin_update(ptr, len).
    pub fn update(self: *PluginInstance, data: []const u8) void {
        if (data.len == 0) {
            _ = self.instance.call("_plugin_update", &.{
                wasmz.RawVal.from(@as(i32, 0)),
                wasmz.RawVal.from(@as(i32, 0)),
            }) catch {};
            return;
        }

        const mem_bytes = self.instance.memory.bytes();
        const offset = @as(usize, UPDATE_DATA_OFFSET);
        if (offset + data.len > mem_bytes.len) return;

        @memcpy(mem_bytes[offset..][0..data.len], data);

        _ = self.instance.call("_plugin_update", &.{
            wasmz.RawVal.from(@as(i32, @intCast(offset))),
            wasmz.RawVal.from(@as(i32, @intCast(data.len))),
        }) catch {};
    }

    /// Render plugin output. Calls _plugin_render(buf, max_len) and returns
    /// the rendered bytes written by the plugin into its linear memory.
    /// Returns an empty slice if the plugin doesn't export _plugin_render
    /// or if rendering fails.
    pub fn render(self: *PluginInstance) ![]const u8 {
        const mem_bytes = self.instance.memory.bytes();
        const offset = @as(usize, RENDER_OUTPUT_OFFSET);
        const max_len = @min(MAX_RENDER_OUTPUT, @as(u32, @intCast(mem_bytes.len -| offset)));

        const result = self.instance.call("_plugin_render", &.{
            wasmz.RawVal.from(@as(i32, @intCast(offset))),
            wasmz.RawVal.from(@as(i32, @intCast(max_len))),
        }) catch |err| {
            if (err == error.ExportNotFound) return &.{};
            return err;
        };

        const rendered_len = switch (result) {
            .ok => |v| if (v) |rv| blk: {
                const raw = rv.readAs(i32);
                break :blk if (raw > 0) @as(u32, @intCast(raw)) else 0;
            } else 0,
            .trap => 0,
        };

        if (rendered_len > 0 and rendered_len <= max_len) {
            // The plugin wrote its output into WASM memory at offset.
            // We must copy it out before returning since the instance owns the memory.
            const output = try self.allocator.alloc(u8, rendered_len);
            @memcpy(output, mem_bytes[offset..][0..rendered_len]);
            return output;
        }
        return &.{};
    }
};

/// Plugin thread — event loop dispatching instructions to plugins.
pub const PluginThread = struct {
    allocator: std.mem.Allocator,
    bus: Bus(PluginInstruction),
    running: bool,
    plugins: std.AutoHashMap(PluginId, PluginInstance),
    /// Session environment variables as JSON string (e.g. {"ZEG_SESSION_NAME":"default"}).
    /// Set by the server before run() to provide session context to plugins.
    session_env_vars: []const u8 = "",

    pub fn init(allocator: std.mem.Allocator, bus: Bus(PluginInstruction)) PluginThread {
        return .{
            .allocator = allocator,
            .bus = bus,
            .running = false,
            .plugins = std.AutoHashMap(PluginId, PluginInstance).init(allocator),
            .session_env_vars = "{\"ZEG_SESSION_NAME\":\"zeg\"}",
        };
    }

    pub fn deinit(self: *PluginThread) void {
        var iter = self.plugins.valueIterator();
        while (iter.next()) |p| p.deinit();
        self.plugins.deinit();
    }

    pub fn run(self: *PluginThread) void {
        self.running = true;
        defer self.running = false;

        while (self.running) {
            const instr = self.bus.recv() orelse break;
            self.handle(instr);
        }
    }

    fn handle(self: *PluginThread, instr: PluginInstruction) void {
        switch (instr) {
            .update => |p| {
                if (self.plugins.getPtr(p.plugin_id)) |plugin| {
                    plugin.update(p.bytes);
                }
                if (p.should_free and p.bytes.len > 0) {
                    self.allocator.free(p.bytes);
                }
            },
            .render => |p| {
                if (self.plugins.getPtr(p.plugin_id)) |plugin| {
                    const output = if (plugin.render()) |result| result else |_| @as([]const u8, &.{});
                    if (output.len > 0) {
                        if (self.bus.senders.to_screen) |sender| {
                            sender.send(.{ .plugin_render_output = .{
                                .plugin_id = p.plugin_id,
                                .output = output,
                            } }) catch {
                                self.allocator.free(output);
                            };
                        } else {
                            self.allocator.free(output);
                        }
                    }
                }
            },
            .query_response => |qr| {
                // Cache the response in the plugin's host data for retrieval by the host function
                if (self.plugins.getPtr(qr.plugin_id)) |plugin| {
                    if (plugin.host_data_ptr.pending_focused_pane_info) |old| {
                        plugin.host_data_ptr.allocator.free(old);
                    }
                    plugin.host_data_ptr.pending_focused_pane_info = qr.data;
                } else if (qr.should_free) {
                    self.allocator.free(qr.data);
                }
            },
            .load => |p| {
                // file_path and configuration are owned by the screen thread — free after use.
                defer {
                    self.allocator.free(p.file_path);
                    if (p.configuration.len > 0) self.allocator.free(p.configuration);
                }
                // Check for duplicate load
                if (self.plugins.contains(p.plugin_id)) {
                    return;
                }
                // Built-in plugins may arrive as `zeg:<tag>` pseudo paths (see
                // `resolvePluginTag`): those are loaded straight from the image
                // embedded in this binary, without touching the filesystem.
                // Everything else is a real path and is read from disk.
                var owned_bytes: ?[]u8 = null;
                defer {
                    if (owned_bytes) |b| self.allocator.free(b);
                }
                const wasm_bytes: []const u8 = utils.embedded_plugins.bytesForPath(p.file_path) orelse blk: {
                    owned_bytes = readFileAlloc(self.allocator, p.file_path) catch {
                        return;
                    };
                    break :blk owned_bytes.?;
                };

                // Compile and instantiate (pass senders + pane_id for host function routing)
                var instance = PluginInstance.init(self.allocator, p.plugin_id, wasm_bytes, &self.bus.senders, p.pane_id) catch {
                    return;
                };
                errdefer instance.deinit();
                // File-backed bytes must live as long as the compiled module
                // (see `wasm_owned`); hand them over instead of freeing here.
                instance.wasm_owned = owned_bytes;
                owned_bytes = null;

                // Set session environment variables for host function queries
                instance.host_data_ptr.session_env_vars = self.session_env_vars;

                // Store in plugins map
                self.plugins.put(p.plugin_id, instance) catch {
                    return;
                };

                // Send initial configuration if provided
                if (p.configuration.len > 0) {
                    if (self.plugins.getPtr(p.plugin_id)) |plugin| {
                        plugin.update(p.configuration);
                    }
                }
            },
            .exit => {
                self.running = false;
            },
        }
    }
};

// ---------------------------------------------------------------------------
// POSIX-based file I/O helpers (Zig 0.17 removed std.fs.readFileAlloc)
// ---------------------------------------------------------------------------

fn readFileAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const Cio = struct {
        extern "c" fn open(path: [*:0]const u8, flags: i32, mode: u32) i32;
        extern "c" fn read(fd: i32, buf: [*]u8, count: usize) isize;
        extern "c" fn close(fd: i32) i32;
        extern "c" fn lseek(fd: i32, offset: i64, whence: i32) i64;
    };
    const O_RDONLY: i32 = 0;
    const SEEK_END: i32 = 2;
    const SEEK_SET: i32 = 0;

    const z_path = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(z_path);

    const fd = Cio.open(z_path, O_RDONLY, 0);
    if (fd < 0) return error.FileOpenFailed;
    defer _ = Cio.close(fd);

    const size = Cio.lseek(fd, 0, SEEK_END);
    if (size < 0) return error.FileSeekFailed;
    _ = Cio.lseek(fd, 0, SEEK_SET);

    const buf = try allocator.alloc(u8, @as(usize, @intCast(size)));
    const n = Cio.read(fd, buf.ptr, @as(usize, @intCast(size)));
    if (n < 0) {
        allocator.free(buf);
        return error.FileReadFailed;
    }
    return buf;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "zeg server plugins PluginInstruction 构造" {
    const instr: PluginInstruction = .exit;
    try std.testing.expect(instr == .exit);
}

test "zeg server plugins PluginInstance 构造 stub（需要 WASM 文件）" {
    // Full PluginInstance.init requires actual WASM bytes.
    // For unit-testing without an external .wasm file, this test
    // only checks that the type exists and that we can reference it.
    try std.testing.expect(@sizeOf(PluginInstance) > 0);
}

/// Build a minimal valid WASM module with the given exported function names.
/// Each export maps to an empty function that immediately returns.
fn buildTestWasm(allocator: std.mem.Allocator, exports: []const []const u8) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);

    // WASM header: magic + version 1
    try buf.appendSlice(allocator, "\x00asm\x01\x00\x00\x00");

    // Write a section: id, LEB128-encoded length, content
    const writeSection = struct {
        fn write(buf2: *std.ArrayList(u8), al: std.mem.Allocator, id: u8, data: []const u8) !void {
            try buf2.append(al, id);
            var len = data.len;
            while (len >= 0x80) {
                try buf2.append(al, @as(u8, @intCast(len | 0x80)));
                len >>= 7;
            }
            try buf2.append(al, @as(u8, @intCast(len)));
            try buf2.appendSlice(al, data);
        }
    }.write;

    // Type section: 1 type entry (func () -> ())
    try writeSection(&buf, allocator, 0x01, &[_]u8{ 0x01, 0x60, 0x00, 0x00 });

    // Function section: N functions, all using type 0
    {
        var fn_bytes = std.ArrayList(u8).empty;
        defer fn_bytes.deinit(allocator);
        try fn_bytes.append(allocator, @as(u8, @intCast(exports.len)));
        for (exports) |_| try fn_bytes.append(allocator, 0x00);
        try writeSection(&buf, allocator, 0x03, fn_bytes.items);
    }

    // Export section: map each export name to its function index
    if (exports.len > 0) {
        var exp_bytes = std.ArrayList(u8).empty;
        defer exp_bytes.deinit(allocator);
        try exp_bytes.append(allocator, @as(u8, @intCast(exports.len)));
        for (exports, 0..) |name, i| {
            try exp_bytes.append(allocator, @as(u8, @intCast(name.len)));
            try exp_bytes.appendSlice(allocator, name);
            try exp_bytes.append(allocator, 0x00); // kind: func
            try exp_bytes.append(allocator, @as(u8, @intCast(i))); // function index
        }
        try writeSection(&buf, allocator, 0x07, exp_bytes.items);
    }

    // Code section: N empty function bodies (each = 0 locals + end opcode)
    {
        var code_bytes = std.ArrayList(u8).empty;
        defer code_bytes.deinit(allocator);
        try code_bytes.append(allocator, @as(u8, @intCast(exports.len)));
        for (exports) |_| {
            try code_bytes.append(allocator, 0x02); // body size (LEB128 = 2)
            try code_bytes.append(allocator, 0x00); // 0 local declarations
            try code_bytes.append(allocator, 0x0B); // end opcode
        }
        try writeSection(&buf, allocator, 0x0A, code_bytes.items);
    }

    return try buf.toOwnedSlice(allocator);
}

test "zeg server plugins PluginInstance 最小 WASM 加载和执行" {
    const allocator = std.testing.allocator;
    const wasm = try buildTestWasm(allocator, &.{ "_plugin_init", "_plugin_update", "_plugin_render" });
    defer allocator.free(wasm);

    var instance = try PluginInstance.init(allocator, 42, wasm, null, null);
    defer instance.deinit();

    try std.testing.expectEqual(@as(PluginId, 42), instance.id);

    // Update with empty data should not crash
    instance.update(&.{});

    // Update with JSON data should not crash
    instance.update("{}");

    // Render should succeed and return empty output
    const output = try instance.render();
    defer if (output.len > 0) allocator.free(output);
    try std.testing.expectEqual(@as(usize, 0), output.len);
}

test "zeg server plugins PluginInstance 双实例独立管理" {
    const allocator = std.testing.allocator;
    const wasm = try buildTestWasm(allocator, &.{ "_plugin_init", "_plugin_update", "_plugin_render" });
    defer allocator.free(wasm);

    var inst1 = try PluginInstance.init(allocator, 1, wasm, null, null);
    defer inst1.deinit();
    var inst2 = try PluginInstance.init(allocator, 2, wasm, null, null);
    defer inst2.deinit();

    try std.testing.expectEqual(@as(PluginId, 1), inst1.id);
    try std.testing.expectEqual(@as(PluginId, 2), inst2.id);

    inst1.update("test");
    inst2.update("test");
    const out1 = try inst1.render();
    defer if (out1.len > 0) allocator.free(out1);
    const out2 = try inst2.render();
    defer if (out2.len > 0) allocator.free(out2);
}

test "zeg server plugins 内置插件从嵌入镜像实例化" {
    const allocator = std.testing.allocator;
    // The host binary carries the default plugins in its own .rodata (see
    // `utils/embedded_plugins.zig`). Loading one goes through wasmz exactly
    // like a file-backed plugin, but without touching the filesystem.
    const bytes = utils.embedded_plugins.find("status-bar") orelse return error.TestUnexpectedResult;
    var instance = try PluginInstance.init(allocator, 99, bytes, null, null);
    defer instance.deinit();
    try std.testing.expectEqual(@as(PluginId, 99), instance.id);

    // Instantiation ran `_plugin_init`; updating and rendering must not fail.
    instance.update("{}");
    const rendered = try instance.render();
    defer if (rendered.len > 0) allocator.free(rendered);
}

test "zeg server plugins 内置 link 插件实例化并注册" {
    const allocator = std.testing.allocator;
    const bytes = utils.embedded_plugins.find("link") orelse return error.TestUnexpectedResult;
    var instance = try PluginInstance.init(allocator, 100, bytes, null, null);
    defer instance.deinit();
    instance.update("{}");
    const rendered = try instance.render();
    defer if (rendered.len > 0) allocator.free(rendered);
}

test "zeg server plugins PluginThread 事件分发" {
    const tbus = @import("../thread_bus.zig");
    var ch = tbus.Channel(PluginInstruction).init(std.testing.allocator);
    defer ch.deinit();
    var pt = PluginThread.init(std.testing.allocator, Bus(PluginInstruction).init(&ch, .{}));
    defer pt.deinit();

    try std.testing.expect(!pt.running);
    try std.testing.expect(pt.plugins.count() == 0);
}
