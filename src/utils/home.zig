/// Home/config directory path resolution.

const std = @import("std");
const wsl = @import("wsl.zig");

/// Build a path: parent_dir / sub_dir.
/// Caller owns the returned memory.
fn joinPath(allocator: std.mem.Allocator, parent: []const u8, sub: []const u8) ![]u8 {
    const needs_sep = parent.len > 0 and parent[parent.len - 1] != '/';
    const total = parent.len + @intFromBool(needs_sep) + sub.len;
    const buf = try allocator.alloc(u8, total);
    @memcpy(buf[0..parent.len], parent);
    if (needs_sep) buf[parent.len] = '/';
    @memcpy(buf[parent.len + @intFromBool(needs_sep) ..], sub);
    return buf;
}

/// Find the default configuration directory for Zeg.
/// Returns ~/.config/zeg or $XDG_CONFIG_HOME/zeg.
pub fn findDefaultConfigDir(allocator: std.mem.Allocator) ?[]const u8 {
    // Try XDG_CONFIG_HOME first
    if (std.c.getenv("XDG_CONFIG_HOME")) |xdg| {
        const dir = joinPath(allocator, std.mem.span(xdg), "zeg") catch return null;
        wsl.warnIfDrvfs(.config_dir, dir);
        return dir;
    }
    // Fall back to ~/.config/zeg
    if (std.c.getenv("HOME")) |home| {
        const dir = joinPath(allocator, std.mem.span(home), ".config/zeg") catch return null;
        wsl.warnIfDrvfs(.config_dir, dir);
        return dir;
    }
    return null;
}

pub fn getDefaultDataDir() []const u8 {
    return ".zeg";
}

/// Find the cache directory for zeg.
/// Order: $ZEG_CACHE_DIR, $XDG_CACHE_HOME/zeg, ~/.cache/zeg.
/// Returns an owned path.
pub fn findDefaultCacheDir(allocator: std.mem.Allocator) ?[]const u8 {
    if (std.c.getenv("ZEG_CACHE_DIR")) |dir| {
        const s = std.mem.span(dir);
        if (s.len > 0) {
            const owned = allocator.dupe(u8, s) catch null;
            if (owned) |d| wsl.warnIfDrvfs(.cache_dir, d);
            return owned;
        }
    }
    if (std.c.getenv("XDG_CACHE_HOME")) |xdg| {
        const s = std.mem.span(xdg);
        if (s.len > 0) {
            const owned = joinPath(allocator, s, "zeg") catch null;
            if (owned) |d| wsl.warnIfDrvfs(.cache_dir, d);
            return owned;
        }
    }
    if (std.c.getenv("HOME")) |h| {
        const s = std.mem.span(h);
        if (s.len > 0) {
            const owned = joinPath(allocator, s, ".cache/zeg") catch null;
            if (owned) |d| wsl.warnIfDrvfs(.cache_dir, d);
            return owned;
        }
    }
    return null;
}

/// Recursively create `path` (`mkdir -p`). Errors are ignored; callers report
/// the actual I/O failure when they use the directory.
pub fn ensureDirAll(allocator: std.mem.Allocator, path: []const u8) void {
    if (path.len == 0) return;
    var i: usize = if (path[0] == '/') 1 else 0;
    while (i <= path.len) : (i += 1) {
        if (i != path.len and path[i] != '/') continue;
        const prefix = path[0..i];
        const z = allocator.dupeSentinel(u8, prefix, 0) catch return;
        defer allocator.free(z);
        _ = std.c.mkdir(z.ptr, 0o755);
    }
}

pub fn xdgConfigDir() []const u8 {
    return ".config/zeg";
}

pub fn xdgDataDir() []const u8 {
    return ".local/share/zeg";
}

/// Warn (once) when `dir` is on a Windows drive inside WSL. Data/plugin dirs
/// are never rewritten: the user may have a reason, they just get slow I/O.
pub fn warnIfWslDrvfs(dir: []const u8) void {
    wsl.warnIfDrvfs(.data_dir, dir);
}

pub fn getLayoutDir(allocator: std.mem.Allocator, config_dir: ?[]const u8) ?[]const u8 {
    if (config_dir) |cd| {
        return joinPath(allocator, cd, "layouts") catch null;
    }
    return null;
}

pub fn defaultLayoutDir() ?[]const u8 {
    return null;
}

pub fn getThemeDir(allocator: std.mem.Allocator, config_dir: ?[]const u8) ?[]const u8 {
    if (config_dir) |cd| {
        return joinPath(allocator, cd, "themes") catch null;
    }
    return null;
}

pub fn defaultThemeDir() ?[]const u8 {
    return null;
}

test "zeg utils home findDefaultConfigDir 平台相关" {
    const dir = findDefaultConfigDir(std.testing.allocator);
    if (dir) |d| std.testing.allocator.free(d);
}

test "zeg utils home xdgConfigDir 存在" {
    _ = xdgConfigDir();
}

test "zeg utils home findDefaultCacheDir 返回路径" {
    const dir = findDefaultCacheDir(std.testing.allocator) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(dir);
    try std.testing.expect(dir.len > 0);
}
