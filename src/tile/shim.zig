/// Tile SDK WASM shim — provides the standard plugin lifecycle exports.

const std = @import("std");
const tile = @import("tile");

/// Plugin shim — provides the standard WASM lifecycle.
///
/// DEPRECATED: Zig 0.17 WASM backend strips export fn inside returned struct
/// types. Use tile.PluginRuntime + module-level exports instead.
pub fn makeShim(comptime PluginType: type) type {
    if (@import("builtin").cpu.arch != .wasm32) return struct {};

    return struct {
        var plugin_instance: PluginType = .{};

        pub fn getPlugin() *PluginType {
            return &plugin_instance;
        }
    };
}
