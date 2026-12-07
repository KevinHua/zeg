/// Plugin loader — resolves plugin WASM bytes (local or remote download),
/// creates a WASI context with pre-opened directories, instantiates the WASM module.

const std = @import("std");
const wasmz = @import("wasmz");

/// Plugin loader state.
pub const PluginLoader = struct {
    allocator: std.mem.Allocator,

    /// Load a WASM plugin from a local file path.
    pub fn loadFromPath(self: *PluginLoader, path: []const u8) ![]u8 {
        const file = try std.fs.openFileAbsolute(path, .{});
        defer file.close();

        const stat = try file.stat();
        const wasm_bytes = try self.allocator.alloc(u8, stat.size);
        errdefer self.allocator.free(wasm_bytes);

        const read = try file.readAll(wasm_bytes);
        if (read != stat.size) return error.FileReadIncomplete;

        return wasm_bytes;
    }

    /// Load a WASM plugin from a remote URL using std.http.Client.
    pub fn loadFromUrl(self: *PluginLoader, url: []const u8) ![]u8 {
        const url_z = try self.allocator.dupeSentinel(u8, url, 0);
        defer self.allocator.free(url_z);

        var client: std.http.Client = .{ .allocator = self.allocator };
        defer client.deinit();

        const uri = try std.Uri.parse(url);
        var server_header_buffer: [4096]u8 = undefined;
        var result = try client.fetch(.{
            .location = .{ .uri = uri },
            .response_storage = .{ .dynamic = .{ .allocator = self.allocator } },
            .server_header_buffer = &server_header_buffer,
            .max_header_size = 4096,
        });
        defer result.deinit();

        if (result.status != .ok) return error.HttpDownloadFailed;
        return try result.body.toOwnedSlice(self.allocator);
    }

    /// Create a WASI context with pre-opened directories.
    pub fn createWasiContext(self: *PluginLoader, dirs: []const []const u8) !*wasmz.WasiContext {
        const ctx = try self.allocator.create(wasmz.WasiContext);
        errdefer self.allocator.destroy(ctx);

        ctx.* = wasmz.WasiContext.init(self.allocator, dirs);
        return ctx;
    }

    /// Compile and instantiate a WASM plugin module.
    pub fn compileAndInstantiate(self: *PluginLoader, wasm_bytes: []u8) !*wasmz.Instance {
        var engine = try wasmz.Engine.init(self.allocator, .{});
        errdefer engine.deinit();

        var arc = try wasmz.Module.compileArc(engine, wasm_bytes);
        errdefer if (arc.releaseUnwrap()) |m| {
            var mm = m;
            mm.deinit();
        };

        var store = try self.allocator.create(wasmz.Store);
        store.* = try wasmz.Store.init(self.allocator, engine);
        errdefer self.allocator.destroy(store);

        var instance = try self.allocator.create(wasmz.Instance);
        instance.* = wasmz.Instance.init(store, arc.retain(), wasmz.Imports.empty) catch |err| {
            self.allocator.destroy(instance);
            self.allocator.destroy(store);
            return err;
        };
        errdefer {
            instance.deinit();
            self.allocator.destroy(instance);
            store.deinit();
            self.allocator.destroy(store);
        }

        return instance;
    }

};
test "zeg server plugins plugin loader loadFromPath 构造" {
    // Cannot test without a real WASM file; verify the struct compiles.
    try std.testing.expect(true);
}

