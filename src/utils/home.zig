/// Home/config directory path resolution.

const std = @import("std");
const builtin = @import("builtin");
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

fn nonEmptyEnv(name: [*:0]const u8) ?[]const u8 {
    const raw = std.c.getenv(name) orelse return null;
    const s = std.mem.span(raw);
    return if (s.len == 0) null else s;
}

fn joinPathParts(allocator: std.mem.Allocator, parts: []const []const u8) ?[]u8 {
    return std.fs.path.join(allocator, parts) catch null;
}

/// Expand `$HOME`, `${HOME}` and a leading `~` in an XDG user-dirs value.
/// Relative or empty values are rejected (the spec requires an absolute path).
fn expandXdgValue(allocator: std.mem.Allocator, value: []const u8, home_dir: []const u8) ?[]u8 {
    if (value.len == 0) return null;
    if (std.mem.startsWith(u8, value, "$HOME")) {
        const rest = value["$HOME".len..];
        if (rest.len == 0) return allocator.dupe(u8, home_dir) catch null;
        if (rest[0] == '/' or rest[0] == '\\') {
            return joinPathParts(allocator, &.{ home_dir, rest[1..] });
        }
        return null;
    }
    if (std.mem.startsWith(u8, value, "${HOME}")) {
        const rest = value["${HOME}".len..];
        if (rest.len == 0) return allocator.dupe(u8, home_dir) catch null;
        if (rest[0] == '/' or rest[0] == '\\') {
            return joinPathParts(allocator, &.{ home_dir, rest[1..] });
        }
        return null;
    }
    if (value[0] == '~') {
        if (value.len == 1) return allocator.dupe(u8, home_dir) catch null;
        if (value[1] == '/' or value[1] == '\\') {
            return joinPathParts(allocator, &.{ home_dir, value[2..] });
        }
        return null;
    }
    if (!std.fs.path.isAbsolute(value)) return null;
    return allocator.dupe(u8, value) catch null;
}

/// Parse the `XDG_DOWNLOAD_DIR=...` entry out of `user-dirs.dirs`.
/// Returns the user's Downloads directory (without `/zeg`).
fn parseXdgDownloadDir(allocator: std.mem.Allocator, content: []const u8, home_dir: []const u8) ?[]u8 {
    const prefix = "XDG_DOWNLOAD_DIR=";
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        var value = std.mem.trim(u8, line[prefix.len..], " \t\r");
        if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') {
            value = value[1 .. value.len - 1];
        } else if (value.len >= 2 and value[0] == '\'' and value[value.len - 1] == '\'') {
            value = value[1 .. value.len - 1];
        }
        const trimmed = std.mem.trimEnd(u8, value, "/\\");
        if (trimmed.len > 0) value = trimmed;
        return expandXdgValue(allocator, value, home_dir);
    }
    return null;
}

fn readSmallFileAlloc(allocator: std.mem.Allocator, path: []const u8) ?[]u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024)) catch null;
}

fn userDownloadsDirAlloc(allocator: std.mem.Allocator) ?[]u8 {
    if (builtin.os.tag == .windows) {
        const profile = nonEmptyEnv("USERPROFILE") orelse nonEmptyEnv("HOME") orelse return null;
        return joinPathParts(allocator, &.{ profile, "Downloads" });
    }
    const home_dir = nonEmptyEnv("HOME") orelse return null;
    if (builtin.os.tag == .macos) {
        return joinPathParts(allocator, &.{ home_dir, "Downloads" });
    }

    // Linux and other Unix: follow the XDG user-dirs spec. The file uses shell
    // style `XDG_DOWNLOAD_DIR="$HOME/Downloads"`; a localized path is common.
    if (nonEmptyEnv("XDG_CONFIG_HOME")) |xdg_config| {
        const file_path = joinPathParts(allocator, &.{ xdg_config, "user-dirs.dirs" }) orelse return null;
        defer allocator.free(file_path);
        if (readSmallFileAlloc(allocator, file_path)) |content| {
            defer allocator.free(content);
            if (parseXdgDownloadDir(allocator, content, home_dir)) |dir| return dir;
        }
    } else {
        const config_dir = joinPathParts(allocator, &.{ home_dir, ".config" }) orelse return null;
        defer allocator.free(config_dir);
        const file_path = joinPathParts(allocator, &.{ config_dir, "user-dirs.dirs" }) orelse return null;
        defer allocator.free(file_path);
        if (readSmallFileAlloc(allocator, file_path)) |content| {
            defer allocator.free(content);
            if (parseXdgDownloadDir(allocator, content, home_dir)) |dir| return dir;
        }
    }
    return joinPathParts(allocator, &.{ home_dir, "Downloads" });
}

/// Find the app's default download directory: `<user Downloads>/zeg`.
/// Returns an owned absolute path, or null when no home directory is known.
pub fn findDefaultDownloadsDir(allocator: std.mem.Allocator) ?[]const u8 {
    const base = userDownloadsDirAlloc(allocator) orelse return null;
    defer allocator.free(base);
    // XDG marks a disabled directory as exactly `$HOME`; don't turn that into
    // `~/zeg`, fall back to the conventional `~/Downloads/zeg` instead.
    if (builtin.os.tag != .windows and builtin.os.tag != .macos) {
        if (nonEmptyEnv("HOME")) |home_s| {
            if (std.mem.eql(u8, base, home_s)) {
                const fallback = joinPathParts(allocator, &.{ home_s, "Downloads" }) orelse return null;
                defer allocator.free(fallback);
                return joinPathParts(allocator, &.{ fallback, "zeg" });
            }
        }
    }
    return joinPathParts(allocator, &.{ base, "zeg" });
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

test "zeg utils home 解析 XDG_DOWNLOAD_DIR" {
    const a = std.testing.allocator;
    const content = "# comment\nXDG_DESKTOP_DIR=\"$HOME/Desktop\"\nXDG_DOWNLOAD_DIR=\"$HOME/下载\"\n";
    const dir = parseXdgDownloadDir(a, content, "/home/alice") orelse return error.TestExpectedPath;
    defer a.free(dir);
    try std.testing.expectEqualStrings("/home/alice/下载", dir);

    const abs = parseXdgDownloadDir(a, "XDG_DOWNLOAD_DIR='/data/dl/'\n", "/home/alice") orelse return error.TestExpectedPath;
    defer a.free(abs);
    try std.testing.expectEqualStrings("/data/dl", abs);

    try std.testing.expect(parseXdgDownloadDir(a, "XDG_DOWNLOAD_DIR=\"relative\"\n", "/home/alice") == null);
}

test "zeg utils home findDefaultDownloadsDir 返回 zeg 目录" {
    const dir = findDefaultDownloadsDir(std.testing.allocator) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(dir);
    try std.testing.expect(std.fs.path.isAbsolute(dir));
    try std.testing.expect(std.mem.endsWith(u8, dir, "zeg"));
}

test "zeg utils home xdgConfigDir 存在" {
    _ = xdgConfigDir();
}

test "zeg utils home findDefaultCacheDir 返回路径" {
    const dir = findDefaultCacheDir(std.testing.allocator) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(dir);
    try std.testing.expect(dir.len > 0);
}
