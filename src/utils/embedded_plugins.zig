/// Built-in plugin images embedded into the host binary at build time.
///
/// `build.zig` compiles the default plugins for `wasm32-wasi`, copies the
/// artefacts into a generated module (`@import("embedded_plugins")`, see the
/// "Embedded built-in plugins" section there) and this file wraps it with a
/// small, stable API:
///
///   * `find(tag)`          — bytes of a built-in tag ("status-bar", …)
///   * `isBuiltin(tag)`     — is this tag backed by an embedded image?
///   * `bytesForPath(path)` — bytes for a `zeg:<tag>` path
///
/// Disk copies still win over the embedded images: `resolvePluginTag` only
/// falls back to a `<scheme>:<tag>` pseudo path when no `.wasm` file exists in
/// the plugin data dir or next to the executable.
const std = @import("std");

/// Generated table: `pub const Builtin = struct { tag, bytes }` + `all`.
const impl = @import("embedded_plugins");

/// One embedded plugin image.
pub const Builtin = impl.Builtin;

/// Every embedded image, in build order.
pub const all: []const Builtin = &impl.all;

/// Look up an embedded image by plugin tag (without any scheme prefix).
pub fn find(tag: []const u8) ?[]const u8 {
    for (all) |p| {
        if (std.mem.eql(u8, p.tag, tag)) return p.bytes;
    }
    return null;
}

/// Whether `tag` is backed by an image embedded in this binary.
pub fn isBuiltin(tag: []const u8) bool {
    return find(tag) != null;
}

/// Whether `name` carries the built-in `zeg:` scheme.
pub fn hasScheme(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "zeg:");
}

/// Strip the built-in `zeg:` scheme prefix.
pub fn stripScheme(name: []const u8) []const u8 {
    if (std.mem.startsWith(u8, name, "zeg:")) return name["zeg:".len..];
    return name;
}

/// Bytes for a pseudo path (`zeg:<tag>`).
///
/// Returns null for real filesystem paths (anything without a built-in
/// scheme) and for tags that are not embedded.
pub fn bytesForPath(path: []const u8) ?[]const u8 {
    if (!hasScheme(path)) return null;
    return find(stripScheme(path));
}

/// Match an installed plugin file name against the embedded table.
///
/// Accepts the two names `resolvePluginTag` looks for:
/// `zeg-<tag>-plugin.wasm` and `<tag>.wasm`. Returns the tag, or null when the
/// file is not one of the built-in images (so callers can copy extras as-is).
pub fn tagForFileName(name: []const u8) ?[]const u8 {
    for (all) |p| {
        if (std.mem.endsWith(u8, name, ".wasm")) {
            const stem = name[0 .. name.len - ".wasm".len];
            if (std.mem.eql(u8, stem, p.tag)) return p.tag;
            if (std.mem.startsWith(u8, stem, "zeg-") and
                std.mem.endsWith(u8, stem, "-plugin") and
                std.mem.eql(u8, stem["zeg-".len .. stem.len - "-plugin".len], p.tag))
            {
                return p.tag;
            }
        }
    }
    return null;
}

/// The pseudo path used to refer to a built-in image (`zeg:<tag>`).
pub fn pseudoPath(allocator: std.mem.Allocator, tag: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "zeg:{s}", .{tag});
}

test "zeg utils embedded_plugins 内建镜像表非空且为 WASM" {
    try std.testing.expect(all.len > 0);
    for (all) |p| {
        try std.testing.expect(p.tag.len > 0);
        try std.testing.expect(p.bytes.len > 8);
        try std.testing.expectEqualSlices(u8, "\x00asm", p.bytes[0..4]);
        // Every image is reachable both by tag and by pseudo path.
        try std.testing.expect(find(p.tag) != null);
        const pseudo = try pseudoPath(std.testing.allocator, p.tag);
        defer std.testing.allocator.free(pseudo);
        try std.testing.expect(hasScheme(pseudo));
        try std.testing.expect(bytesForPath(pseudo) != null);
    }
}

test "zeg utils embedded_plugins 按 tag 与伪路径查找" {
    const bytes = find("status-bar") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualSlices(u8, "\x00asm", bytes[0..4]);

    // Real paths and unknown tags are not served from the embedded table.
    try std.testing.expect(bytesForPath("/usr/lib/zeg/zeg-status-bar-plugin.wasm") == null);
    try std.testing.expect(bytesForPath("zeg:no-such-plugin") == null);
    try std.testing.expect(find("no-such-plugin") == null);
    try std.testing.expect(!isBuiltin("no-such-plugin"));
}

test "zeg utils embedded_plugins stripScheme" {
    try std.testing.expectEqualStrings("status-bar", stripScheme("zeg:status-bar"));
    try std.testing.expectEqualStrings("status-bar", stripScheme("status-bar"));
    try std.testing.expectEqualStrings("file:/tmp/p.wasm", stripScheme("file:/tmp/p.wasm"));
}

test "zeg utils embedded_plugins 按安装文件名反查 tag" {
    for (all) |p| {
        const canonical = std.fmt.allocPrint(std.testing.allocator, "zeg-{s}-plugin.wasm", .{p.tag}) catch unreachable;
        defer std.testing.allocator.free(canonical);
        try std.testing.expectEqualStrings(p.tag, tagForFileName(canonical).?);

        const short = std.fmt.allocPrint(std.testing.allocator, "{s}.wasm", .{p.tag}) catch unreachable;
        defer std.testing.allocator.free(short);
        try std.testing.expectEqualStrings(p.tag, tagForFileName(short).?);
    }
    try std.testing.expect(tagForFileName("zeg-custom-plugin.wasm") == null);
    try std.testing.expect(tagForFileName("notes.txt") == null);
}
