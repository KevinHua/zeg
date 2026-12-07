/// Plugin alias configuration types.

const std = @import("std");
const common = @import("../ipc/common_types.zig");
const embedded_plugins = @import("../embedded_plugins.zig");

pub const RunPluginOrAlias = common.RunPluginOrAlias;
pub const PluginAlias = common.PluginAlias;

/// Errors from plugin configuration.
pub const PluginsConfigError = error{
    circular_plugin_alias,
    could_not_find_plugin,
    invalid_alias_name,
};

/// Plugin aliases map: name → RunPluginOrAlias
pub const PluginAliases = std.StringHashMap(RunPluginOrAlias);

/// A parsed plugin tag — the raw string from the config.
pub const PluginTag = []const u8;

/// Strip the built-in plugin scheme prefix from a location string.
/// `zeg:<tag>` selects a plugin embedded in the binary. Returns `name`
/// unchanged when it has no known scheme (e.g. `file:`/`https:` or a bare
/// alias).
pub fn stripBuiltinScheme(name: []const u8) []const u8 {
    if (std.mem.startsWith(u8, name, "zeg:")) return name["zeg:".len..];
    return name;
}

/// Resolve a built-in plugin tag (e.g. "tab-bar") to a concrete .wasm file
/// path. Search order:
///   1. $ZEG_DATA_DIR/plugins/<tag>.wasm        and .../zeg-<tag>-plugin.wasm
///   2. ~/.local/share/zeg/plugins/<tag>.wasm   and .../zeg-<tag>-plugin.wasm
///   3. <exe_dir>/<tag>.wasm                    and <exe_dir>/zeg-<tag>-plugin.wasm
///   4. the image embedded in the binary — returned as a `<scheme>:<tag>`
///      pseudo path (`zeg:<tag>`), which the plugin thread loads from memory
///      (see `utils/embedded_plugins.zig`).
///
/// The first existing file wins, so a `.wasm` dropped into the data dir or next
/// to the executable still overrides the built-in image. Returns an allocated
/// path (caller owns it) or null when the tag cannot be resolved anywhere.
pub fn resolvePluginTag(allocator: std.mem.Allocator, raw_tag: []const u8, exe_dir: ?[]const u8) ?[]const u8 {
    const tag = stripBuiltinScheme(raw_tag);
    const C = struct {
        extern "c" fn access(path: [*:0]const u8, mode: i32) i32;
    };
    const R_OK: i32 = 4;

    // Collect candidate base directories (deduped by later existence check).
    // NOTE: all dirs are freed together at function exit — never use a
    // block-scoped `defer` here, or the slices stored in `dirs` would dangle
    // as soon as their defining `if` block ends.
    var dirs: std.ArrayList([]const u8) = .empty;
    defer {
        for (dirs.items) |d| allocator.free(d);
        dirs.deinit(allocator);
    }

    if (std.c.getenv("ZEG_DATA_DIR")) |dd| {
        const d = std.fmt.allocPrint(allocator, "{s}/plugins", .{std.mem.span(dd)}) catch return null;
        dirs.append(allocator, d) catch return null;
    }
    if (std.c.getenv("HOME")) |home| {
        const d = std.fmt.allocPrint(allocator, "{s}/.local/share/zeg/plugins", .{std.mem.span(home)}) catch return null;
        dirs.append(allocator, d) catch return null;
    }
    if (exe_dir) |d| {
        if (allocator.dupe(u8, d)) |dd| {
            dirs.append(allocator, dd) catch return null;
        } else |_| {}
    }

    // Try "<dir>/<tag>.wasm" then "<dir>/zeg-<tag>-plugin.wasm" in each dir.
    for (dirs.items) |dir| {
        blk: {
            const path = std.fmt.allocPrint(allocator, "{s}/{s}.wasm", .{ dir, tag }) catch break :blk;
            defer allocator.free(path);
            const z = allocator.dupeSentinel(u8, path, 0) catch break :blk;
            defer allocator.free(z);
            if (C.access(z.ptr, R_OK) == 0) {
                return allocator.dupe(u8, path) catch return null;
            }
        }
        blk: {
            const path = std.fmt.allocPrint(allocator, "{s}/zeg-{s}-plugin.wasm", .{ dir, tag }) catch break :blk;
            defer allocator.free(path);
            const z = allocator.dupeSentinel(u8, path, 0) catch break :blk;
            defer allocator.free(z);
            if (C.access(z.ptr, R_OK) == 0) {
                return allocator.dupe(u8, path) catch return null;
            }
        }
    }

    // 4. If no file exists, fall back to the image compiled into this binary.
    //    The pseudo path is handled entirely in memory by the plugin thread.
    if (embedded_plugins.isBuiltin(tag)) {
        return embedded_plugins.pseudoPath(allocator, tag) catch null;
    }
    return null;
}

test "zeg utils input plugins PluginAliases 构造" {
    var aliases = PluginAliases.init(std.testing.allocator);
    defer aliases.deinit();
    try std.testing.expectEqual(@as(usize, 0), aliases.count());
}

test "zeg utils input plugins stripBuiltinScheme" {
    try std.testing.expectEqualStrings("tab-bar", stripBuiltinScheme("zeg:tab-bar"));
    // Unknown / other schemes are returned unchanged.
    try std.testing.expectEqualStrings("file:/tmp/p.wasm", stripBuiltinScheme("file:/tmp/p.wasm"));
    try std.testing.expectEqualStrings("https://x/p.wasm", stripBuiltinScheme("https://x/p.wasm"));
    try std.testing.expectEqualStrings("tab-bar", stripBuiltinScheme("tab-bar"));
}

test "zeg utils input plugins resolvePluginTag 无文件时回退嵌入镜像" {
    // No plugin file anywhere → built-in tags resolve to a `zeg:<tag>` pseudo
    // path, which the plugin thread loads from the embedded image. HOME and
    // ZEG_DATA_DIR are pointed at a nonexistent dir so a developer machine's
    // installed plugins cannot change the outcome.
    const C = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
        extern "c" fn getenv(name: [*:0]const u8) ?[*:0]u8;
    };
    const Env = struct {
        fn save(allocator: std.mem.Allocator, name: []const u8) ?[]u8 {
            const z = allocator.dupeSentinel(u8, name, 0) catch return null;
            defer allocator.free(z);
            const value = C.getenv(z.ptr) orelse return null;
            return allocator.dupe(u8, std.mem.span(value)) catch null;
        }

        fn restore(allocator: std.mem.Allocator, name: []const u8, value: ?[]u8) void {
            const z = allocator.dupeSentinel(u8, name, 0) catch return;
            defer allocator.free(z);
            if (value) |v| {
                defer allocator.free(v);
                const zv = allocator.dupeSentinel(u8, v, 0) catch return;
                defer allocator.free(zv);
                _ = C.setenv(z.ptr, zv.ptr, 1);
            } else {
                _ = C.unsetenv(z.ptr);
            }
        }
    };

    const allocator = std.testing.allocator;
    var tmp_buf: [128]u8 = undefined;
    const tmp = std.fmt.bufPrint(&tmp_buf, "/tmp/zeg-no-plugins-{d}", .{std.c.getpid()}) catch unreachable;
    const tmp_z = try allocator.dupeSentinel(u8, tmp, 0);
    defer allocator.free(tmp_z);

    const saved_home = Env.save(allocator, "HOME");
    const saved_data = Env.save(allocator, "ZEG_DATA_DIR");
    defer {
        Env.restore(allocator, "HOME", saved_home);
        Env.restore(allocator, "ZEG_DATA_DIR", saved_data);
    }
    _ = C.setenv("HOME", tmp_z.ptr, 1);
    _ = C.setenv("ZEG_DATA_DIR", tmp_z.ptr, 1);

    const path = resolvePluginTag(allocator, "zeg:status-bar", null) orelse return error.TestUnexpectedResult;
    defer allocator.free(path);
    try std.testing.expectEqualStrings("zeg:status-bar", path);

    // Unknown tags still fail to resolve (the caller unblocks the client).
    try std.testing.expect(resolvePluginTag(allocator, "definitely-not-a-plugin", null) == null);
}
