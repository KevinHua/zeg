/// Setup — configuration dumping, checking, and generation.
const std = @import("std");
const builtin = @import("builtin");
const input = @import("input/mod.zig");
const home = @import("home.zig");
const wsl = @import("wsl.zig");
const consts = @import("consts.zig");
const embedded_plugins = @import("embedded_plugins.zig");

pub const Themes = input.theme.Themes;
pub const Config = input.config.Config;
pub const Layout = input.layout.Layout;
pub const Options = input.options.Options;

/// Program version, reported by `zeg setup --check` and `zeg --version`.
pub const VERSION: []const u8 = consts.VERSION;

// ---------------------------------------------------------------------------
// Embedded default assets (relative to this file: zeg/src/utils/)
// ---------------------------------------------------------------------------

pub const DEFAULT_CONFIG_CONTENT: []const u8 = @embedFile("assets/config/default.kdl");

const BASH_EXTRA_COMPLETION: []const u8 = @embedFile("assets/completions/comp.bash");
const FISH_EXTRA_COMPLETION: []const u8 = @embedFile("assets/completions/comp.fish");
const ZSH_EXTRA_COMPLETION: []const u8 = @embedFile("assets/completions/comp.zsh");

const BASH_AUTO_START_SCRIPT: []const u8 = @embedFile("assets/shell/auto-start.bash");
const FISH_AUTO_START_SCRIPT: []const u8 = @embedFile("assets/shell/auto-start.fish");
const ZSH_AUTO_START_SCRIPT: []const u8 = @embedFile("assets/shell/auto-start.zsh");

// ---------------------------------------------------------------------------
// Raw stdout write helper (Zig 0.17 has no std.io.getStdOut)
// ---------------------------------------------------------------------------

const C = struct {
    extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
    extern "c" fn open(path: [*:0]const u8, flags: i32, ...) i32;
    extern "c" fn read(fd: i32, buf: [*]u8, count: usize) isize;
    extern "c" fn lseek(fd: i32, offset: i64, whence: i32) i64;
    extern "c" fn close(fd: i32) i32;
    extern "c" fn mkdir(path: [*:0]const u8, mode: u16) i32;
    extern "c" fn chmod(path: [*:0]const u8, mode: u16) i32;
    extern "c" fn opendir(path: [*:0]const u8) ?*std.c.DIR;
    extern "c" fn closedir(dir: *std.c.DIR) i32;
};

/// `ENOENT` — the only errno that means "no config yet" (as opposed to "there
/// is one and we may not read it", which must never trigger a rewrite).
const ENOENT: i32 = 2;

/// Write `data` to the process' stdout.
///
/// These setup commands exist to be redirected
/// (`zeg setup --dump-config > ~/.config/zeg/config.kdl`), so normal builds
/// write to fd 1. Tests produce no output here: writing to stdout would corrupt
/// the `zig test --listen=-` protocol.
fn writeToStdout(data: []const u8) void {
    if (builtin.is_test) return;
    const fd: i32 = 1;
    var written: usize = 0;
    while (written < data.len) {
        const n = C.write(fd, data.ptr + written, data.len - written);
        if (n < 0) return;
        written += @as(usize, @intCast(n));
    }
}

/// Write an error message for the setup subcommand to stderr.
fn writeError(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("zeg setup: " ++ fmt ++ "\n", args);
}

/// Read an entire file using POSIX I/O (Zig 0.17 removed the old std.fs API).
/// Caller owns the returned slice.
fn readFileAlloc(allocator: std.mem.Allocator, path: []const u8, max_bytes: usize) ![]u8 {
    const z_path = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(z_path);

    const fd = C.open(z_path.ptr, 0, @as(u32, 0)); // O_RDONLY
    if (fd < 0) return error.FileNotFound;
    defer _ = C.close(fd);

    const file_size = C.lseek(fd, 0, 2); // SEEK_END
    if (file_size < 0) return error.ReadFailed;
    if (file_size > max_bytes) return error.FileTooLarge;
    _ = C.lseek(fd, 0, 0); // SEEK_SET

    const buf = try allocator.alloc(u8, @intCast(file_size));
    errdefer allocator.free(buf);

    var total: usize = 0;
    while (total < buf.len) {
        const n = C.read(fd, buf.ptr + total, buf.len - total);
        if (n <= 0) return error.ReadFailed;
        total += @as(usize, @intCast(n));
    }
    return buf;
}

/// Recursively create `path` ("mkdir -p" semantics). Existing components are
/// left untouched; errors other than EEXIST are ignored so a best-effort dump
/// can still proceed.
fn makePath(allocator: std.mem.Allocator, path: []const u8) void {
    if (path.len == 0) return;
    var i: usize = 1; // skip a leading '/' (or start at 0 for relative paths)
    if (path[0] != '/') i = 0;
    while (i <= path.len) : (i += 1) {
        if (i != path.len and path[i] != '/') continue;
        const prefix = path[0..i];
        const z = allocator.dupeSentinel(u8, prefix, 0) catch return;
        defer allocator.free(z);
        _ = C.mkdir(z.ptr, 0o755);
    }
}

/// Write `bytes` to `dst` (created/truncated). Used to dump embedded plugin
/// images, which have no source file on disk.
fn writeFileBytes(allocator: std.mem.Allocator, dst: []const u8, bytes: []const u8) !void {
    const z_dst = try allocator.dupeSentinel(u8, dst, 0);
    defer allocator.free(z_dst);

    const out = C.open(z_dst.ptr, @bitCast(std.posix.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }), @as(u32, 0o644));
    if (out < 0) return error.CreateFailed;
    defer _ = C.close(out);

    var written: usize = 0;
    while (written < bytes.len) {
        const w = C.write(out, bytes[written..].ptr, bytes.len - written);
        if (w <= 0) return error.WriteFailed;
        written += @as(usize, @intCast(w));
    }
    _ = C.chmod(z_dst.ptr, 0o644);
}

/// Copy a single file. Used to install the built-in `.wasm` plugins.
fn copyFile(allocator: std.mem.Allocator, src: []const u8, dst: []const u8) !void {
    const z_src = try allocator.dupeSentinel(u8, src, 0);
    defer allocator.free(z_src);
    const z_dst = try allocator.dupeSentinel(u8, dst, 0);
    defer allocator.free(z_dst);

    const in = C.open(z_src.ptr, 0, @as(u32, 0)); // O_RDONLY
    if (in < 0) return error.FileNotFound;
    defer _ = C.close(in);

    const out = C.open(z_dst.ptr, @bitCast(std.posix.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }), @as(u32, 0o644));
    if (out < 0) return error.CreateFailed;
    defer _ = C.close(out);

    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = C.read(in, &buf, buf.len);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        var written: usize = 0;
        const want: usize = @intCast(n);
        while (written < want) {
            const w = C.write(out, buf[written..].ptr, want - written);
            if (w <= 0) return error.WriteFailed;
            written += @as(usize, @intCast(w));
        }
    }
    _ = C.chmod(z_dst.ptr, 0o644);
}

// ---------------------------------------------------------------------------
// Dump functions
// ---------------------------------------------------------------------------

/// Write the default configuration to stdout.
pub fn dumpDefaultConfig() void {
    writeToStdout(DEFAULT_CONFIG_CONTENT);
}

/// Write the default configuration to a file path.
/// Creates parent directories as needed.
///
/// This **truncates** an existing file; use `ensureDefaultConfig` to create a
/// missing config without ever overwriting one.
pub fn writeDefaultConfigTo(allocator: std.mem.Allocator, path: []const u8) !void {
    // Create parent directory (ignore EEXIST errors)
    const parent_end = std.mem.lastIndexOfScalar(u8, path, '/') orelse return;
    makePath(allocator, path[0..parent_end]);

    // Write the default config file
    const z_path = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(z_path);
    const fd = C.open(z_path.ptr, @bitCast(std.posix.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }), @as(u32, 0o644));
    if (fd < 0) return error.FileNotFound;
    defer _ = C.close(fd);

    var written: usize = 0;
    while (written < DEFAULT_CONFIG_CONTENT.len) {
        const n = C.write(fd, DEFAULT_CONFIG_CONTENT.ptr + written, DEFAULT_CONFIG_CONTENT.len - written);
        if (n <= 0) return error.WriteFailed;
        written += @as(usize, @intCast(n));
    }

    // Ensure correct permissions (umask may have modified mode from open())
    _ = C.chmod(z_path.ptr, 0o644);
}

// ---------------------------------------------------------------------------
// Legacy config migration
// ---------------------------------------------------------------------------

/// True for the legacy auto-generated detach bindings, regardless of leading
/// indentation:
///
///     bind "Ctrl d" { Detach; }
///     bind "Ctrl e" { Detach; }
///     bind "Ctrl x" { Detach; }
///
/// Ctrl+d must reach the pane (shell EOF) and Ctrl+x must reach editors such
/// as nano, so the shipped default no longer contains any of them: detach is
/// the Ctrl+q double-tap gesture (or `x` in the SESSION menu).
fn isLegacyDetachBindingLine(line: []const u8) bool {
    var compact_buf: [48]u8 = undefined;
    var n: usize = 0;
    for (line) |c| {
        if (c == ' ' or c == '\t' or c == '\r') continue;
        if (n == compact_buf.len) return false;
        compact_buf[n] = c;
        n += 1;
    }
    const compact = compact_buf[0..n];
    return std.mem.eql(u8, compact, "bind\"Ctrld\"{Detach;}") or
        std.mem.eql(u8, compact, "bind\"Ctrle\"{Detach;}") or
        std.mem.eql(u8, compact, "bind\"Ctrlx\"{Detach;}");
}

/// Drop the comment line that is the last complete line of `out`.
fn dropTrailingComment(out: *std.ArrayList(u8)) void {
    const items = out.items;
    if (items.len == 0) return;
    // Find the start of the last line (the buffer ends with '\n').
    const end = if (items[items.len - 1] == '\n') items.len - 1 else items.len;
    const start = (std.mem.lastIndexOfScalar(u8, items[0..end], '\n') orelse 0) + 1;
    const line = std.mem.trim(u8, items[start..end], " \t\r");
    if (!std.mem.startsWith(u8, line, "//")) return;
    out.shrinkRetainingCapacity(start);
}

/// Return `content` with the legacy Ctrl+d / Ctrl+e / Ctrl+x `Detach`
/// bindings (and the comment line directly above them) removed, or null when
/// nothing matched. Caller owns the returned slice.
///
/// Only the exact auto-generated binding shape is removed; any other
/// keybinding the user wrote is preserved verbatim.
pub fn stripLegacyDetachBindings(allocator: std.mem.Allocator, content: []const u8) !?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var changed = false;
    var rest = content;
    while (rest.len > 0) {
        const nl = std.mem.indexOfScalar(u8, rest, '\n');
        const line = if (nl) |i| rest[0..i] else rest;
        const has_newline = nl != null;
        rest = if (nl) |i| rest[i + 1 ..] else "";
        if (isLegacyDetachBindingLine(line)) {
            changed = true;
            dropTrailingComment(&out);
            continue;
        }
        try out.appendSlice(allocator, line);
        if (has_newline) try out.append(allocator, '\n');
    }
    if (!changed) {
        out.deinit(allocator);
        return null;
    }
    return try out.toOwnedSlice(allocator);
}

/// Rewrite the auto-created default config file at `path` without the legacy
/// Ctrl+d / Ctrl+e / Ctrl+x `Detach` bindings so it stops advertising detach
/// keys that zeg no longer honors (they reach the pane). Returns true when the
/// file was modified. Best-effort: any I/O problem leaves the file untouched.
pub fn migrateLegacyDetachBindings(allocator: std.mem.Allocator, path: []const u8) bool {
    const content = readFileAlloc(allocator, path, 1024 * 1024) catch return false;
    defer allocator.free(content);
    const migrated = (stripLegacyDetachBindings(allocator, content) catch return false) orelse return false;
    defer allocator.free(migrated);
    writeFileBytes(allocator, path, migrated) catch return false;
    return true;
}

/// Copy the built-in plugin `.wasm` files into `dir` (created if necessary,
/// recursively). Returns the number of plugins written.
///
/// The canonical images are the ones compiled into this binary (see
/// `utils/embedded_plugins.zig`), so dumping works for a standalone executable
/// that ships no plugin files at all. Any *additional* `zeg-*.wasm` files that
/// happen to sit next to the executable are copied too, so custom builds keep
/// their extra plugins. Mirrors `dump_builtin_plugins` from the Rust original,
/// which wrote its embedded `ASSET_MAP`.
pub fn dumpBuiltinPlugins(allocator: std.mem.Allocator, dir: []const u8) !usize {
    makePath(allocator, dir);

    var count: usize = 0;

    // 1. The embedded images are authoritative and are always dumped, even
    //    when the binary was installed without its sibling `.wasm` files.
    for (embedded_plugins.all) |p| {
        const name = try std.fmt.allocPrint(allocator, "zeg-{s}-plugin.wasm", .{p.tag});
        defer allocator.free(name);
        const dst = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, name });
        defer allocator.free(dst);
        try writeFileBytes(allocator, dst, p.bytes);
        count += 1;
    }

    // 2. Copy any extra plugins shipped next to the executable that are not
    //    part of the embedded set.
    const io = std.Io.Threaded.global_single_threaded.io();
    const exe_dir = std.process.executableDirPathAlloc(io, allocator) catch return count;
    defer allocator.free(exe_dir);

    const z_exe_dir = try allocator.dupeSentinel(u8, exe_dir, 0);
    defer allocator.free(z_exe_dir);

    const handle = C.opendir(z_exe_dir.ptr) orelse return count;
    defer _ = C.closedir(handle);

    while (std.c.readdir(handle)) |entry| {
        const name = std.mem.sliceTo(&entry.name, 0);
        if (!std.mem.startsWith(u8, name, "zeg-")) continue;
        if (!std.mem.endsWith(u8, name, ".wasm")) continue;
        if (embedded_plugins.tagForFileName(name) != null) continue; // already written

        const src = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ exe_dir, name });
        defer allocator.free(src);
        const dst = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, name });
        defer allocator.free(dst);
        try copyFile(allocator, src, dst);
        count += 1;
    }
    return count;
}

/// Default directory used when `--dump-plugins` is given no DIR: the
/// `<data-dir>/plugins` location, matching the Rust original.
pub fn defaultPluginDumpDir(allocator: std.mem.Allocator, data_dir: ?[]const u8) ![]u8 {
    if (data_dir) |d| return std.fmt.allocPrint(allocator, "{s}/plugins", .{d});
    const h = homeDir() orelse return std.fmt.allocPrint(allocator, "/tmp/zeg/plugins", .{});
    return std.fmt.allocPrint(allocator, "{s}/.local/share/zeg/plugins", .{h});
}

fn homeDir() ?[]const u8 {
    const h = std.c.getenv("HOME") orelse return null;
    return std.mem.span(h);
}

fn defaultDataDirAlloc(allocator: std.mem.Allocator) ![]u8 {
    const h = homeDir() orelse return allocator.dupe(u8, "/tmp/zeg");
    return std.fmt.allocPrint(allocator, "{s}/.local/share/zeg", .{h});
}

fn defaultCacheDirAlloc(allocator: std.mem.Allocator) ![]u8 {
    // Use the same resolution as the runtime (`$ZEG_CACHE_DIR`,
    // `$XDG_CACHE_HOME/zeg`, `~/.cache/zeg`) so `--check` reports the directory
    // zeg actually uses — important when diagnosing WSL/DrvFs setups.
    if (home.findDefaultCacheDir(allocator)) |dir| {
        defer allocator.free(dir);
        return allocator.dupe(u8, dir);
    }
    return allocator.dupe(u8, "/tmp/zeg-cache");
}

// ---------------------------------------------------------------------------
// Layout lookup helpers
// ---------------------------------------------------------------------------

/// Generate shell completion script.
pub fn generateCompletion(shell: []const u8) void {
    if (std.mem.eql(u8, shell, "bash") or std.mem.eql(u8, shell, "Bash") or std.mem.eql(u8, shell, "BASH")) {
        writeToStdout(BASH_EXTRA_COMPLETION);
    } else if (std.mem.eql(u8, shell, "fish") or std.mem.eql(u8, shell, "Fish") or std.mem.eql(u8, shell, "FISH")) {
        writeToStdout(FISH_EXTRA_COMPLETION);
    } else if (std.mem.eql(u8, shell, "zsh") or std.mem.eql(u8, shell, "Zsh") or std.mem.eql(u8, shell, "ZSH")) {
        writeToStdout(ZSH_EXTRA_COMPLETION);
    } else {
        writeError("unknown shell for completion: {s} (expected bash, fish or zsh)", .{shell});
    }
}

/// Generate auto-start script.
pub fn generateAutoStart(shell: []const u8) void {
    if (std.mem.eql(u8, shell, "bash") or std.mem.eql(u8, shell, "Bash") or std.mem.eql(u8, shell, "BASH")) {
        writeToStdout(BASH_AUTO_START_SCRIPT);
    } else if (std.mem.eql(u8, shell, "fish") or std.mem.eql(u8, shell, "Fish") or std.mem.eql(u8, shell, "FISH")) {
        writeToStdout(FISH_AUTO_START_SCRIPT);
    } else if (std.mem.eql(u8, shell, "zsh") or std.mem.eql(u8, shell, "Zsh") or std.mem.eql(u8, shell, "ZSH")) {
        writeToStdout(ZSH_AUTO_START_SCRIPT);
    } else {
        writeError("unknown shell for auto-start: {s} (expected bash, fish or zsh)", .{shell});
    }
}

// ---------------------------------------------------------------------------
// Check/defaults diagnostic
// ---------------------------------------------------------------------------

const default_feature_flags: []const []const u8 = &.{
    "disable_automatic_asset_installation",
};

const appendHelper = struct {
    fn append(buf: *[8 * 1024]u8, p: *usize, s: []const u8) void {
        if (p.* + s.len > buf.len) return;
        @memcpy(buf[p.* .. p.* + s.len], s);
        p.* += s.len;
    }
    fn format(buf: *[8 * 1024]u8, p: *usize, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.allocPrint(std.heap.page_allocator, fmt, args) catch return;
        defer std.heap.page_allocator.free(s);
        append(buf, p, s);
    }
};

/// Everything `zeg setup` needs in order to resolve paths and validate files.
pub const SetupContext = struct {
    allocator: std.mem.Allocator,
    /// `--config-dir`, if given.
    config_dir: ?[]const u8 = null,
    /// `--config` (explicit config file path), if given.
    config_file: ?[]const u8 = null,
    /// `--data-dir`, if given.
    data_dir: ?[]const u8 = null,
};

/// The config file this invocation would use, in lookup order:
/// `-c/--config <FILE>` → `<config-dir>/config.kdl` →
/// `<default-config-dir>/config.kdl`. Returns null when no path can be
/// resolved (no `--config`/`--config-dir` and no `$HOME`/`$XDG_CONFIG_HOME`).
/// Caller frees.
pub fn resolveConfigPath(
    allocator: std.mem.Allocator,
    config_file: ?[]const u8,
    config_dir: ?[]const u8,
) ?[]u8 {
    if (config_file) |f| return allocator.dupe(u8, f) catch null;
    if (config_dir) |d| {
        return std.fmt.allocPrint(allocator, "{s}/config.kdl", .{d}) catch null;
    }
    const dir = home.findDefaultConfigDir(allocator) orelse return null;
    defer allocator.free(dir);
    return std.fmt.allocPrint(allocator, "{s}/config.kdl", .{dir}) catch null;
}

/// Outcome of `ensureDefaultConfig`.
pub const EnsureConfigResult = enum {
    /// A config file was already there; nothing was touched.
    exists,
    /// The shipped default config was written to a previously missing path.
    created,
    /// The file could not be created (unwritable directory, ...).
    failed,
};

/// Create `path` with the shipped default config, **only** when it does not
/// exist yet.
///
/// Uses `O_CREAT|O_EXCL` (never `O_TRUNC`), so an existing file — including an
/// empty one, one the user emptied on purpose, or one created concurrently by
/// a racing process — is always left untouched. Parent directories are created
/// as needed (`~/.config/zeg` usually does not exist on a fresh install).
pub fn ensureDefaultConfig(allocator: std.mem.Allocator, path: []const u8) EnsureConfigResult {
    const parent_end = std.mem.lastIndexOfScalar(u8, path, '/') orelse return .failed;
    makePath(allocator, path[0..parent_end]);

    const z_path = allocator.dupeSentinel(u8, path, 0) catch return .failed;
    defer allocator.free(z_path);

    const fd = C.open(
        z_path.ptr,
        @bitCast(std.posix.O{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }),
        @as(u32, 0o644),
    );
    if (fd < 0) {
        // `O_EXCL` fails with EEXIST when the file is already there; any other
        // failure (EACCES, EROFS) means a file we must not touch is in the way.
        // Only a missing parent directory (ENOENT) is a real failure here,
        // because makePath just ran.
        return if (std.c._errno().* == ENOENT) .failed else .exists;
    }
    defer _ = C.close(fd);

    var written: usize = 0;
    while (written < DEFAULT_CONFIG_CONTENT.len) {
        const n = C.write(fd, DEFAULT_CONFIG_CONTENT.ptr + written, DEFAULT_CONFIG_CONTENT.len - written);
        if (n <= 0) {
            // Do not leave a half-written file behind: a truncated config would
            // silently load a subset of the defaults on the next start.
            _ = C.close(fd);
            deleteFile(allocator, path);
            return .failed;
        }
        written += @as(usize, @intCast(n));
    }
    // `O_EXCL` already created it 0600-umasked; make the mode explicit and
    // world-readable like the auto-created-by-server case.
    _ = C.chmod(z_path.ptr, 0o644);
    return .created;
}

/// Create the config file this invocation resolves to when it is missing.
///
/// Returns the path that was created (caller frees) or null when nothing had
/// to be done. Errors (missing `$HOME`, unwritable directory) are not fatal:
/// `zeg setup` must never fail just because the config could not be
/// bootstrapped.
pub fn ensureUserConfig(
    allocator: std.mem.Allocator,
    config_file: ?[]const u8,
    config_dir: ?[]const u8,
) ?[]u8 {
    const path = resolveConfigPath(allocator, config_file, config_dir) orelse return null;
    return switch (ensureDefaultConfig(allocator, path)) {
        .created => path,
        else => blk: {
            allocator.free(path);
            break :blk null;
        },
    };
}

fn deleteFile(allocator: std.mem.Allocator, path: []const u8) void {
    const z = allocator.dupeSentinel(u8, path, 0) catch return;
    defer allocator.free(z);
    _ = std.c.unlink(z.ptr);
}

/// Print diagnostic information about the current installation: the resolved
/// config/data/cache/layout directories and whether the config file parses.
pub fn checkDefaultsConfig(ctx: SetupContext) void {
    const allocator = ctx.allocator;
    var buf: [8 * 1024]u8 = @splat(0);
    var pos: usize = 0;

    appendHelper.format(&buf, &pos, "[Version]: {s}\n", .{VERSION});

    // Config dir: honour --config-dir, else the default lookup.
    const cfg_dir_owned: ?[]const u8 = if (ctx.config_dir == null)
        home.findDefaultConfigDir(allocator)
    else
        null;
    defer if (cfg_dir_owned) |d| allocator.free(d);
    const config_dir: ?[]const u8 = ctx.config_dir orelse cfg_dir_owned;

    if (config_dir) |cd| {
        appendHelper.format(&buf, &pos, "[CONFIG DIR]: \"{s}\"\n", .{cd});
    } else {
        appendHelper.append(&buf, &pos, "[CONFIG DIR]: Not Found\n");
    }

    // Data / cache / plugin dirs: honour --data-dir, else the default.
    const data_dir_owned: ?[]const u8 = if (ctx.data_dir == null)
        defaultDataDirAlloc(allocator) catch null
    else
        null;
    defer if (data_dir_owned) |d| allocator.free(d);
    const data_dir: []const u8 = ctx.data_dir orelse data_dir_owned orelse "/tmp/zeg";

    const cache_dir_owned = defaultCacheDirAlloc(allocator) catch null;
    defer if (cache_dir_owned) |d| allocator.free(d);
    const cache_dir: []const u8 = cache_dir_owned orelse "/tmp/zeg-cache";

    appendHelper.format(&buf, &pos, "[DATA DIR]: \"{s}\"\n", .{data_dir});
    appendHelper.format(&buf, &pos, "[CACHE DIR]: \"{s}\"\n", .{cache_dir});
    appendHelper.format(&buf, &pos, "[PLUGIN DIR]: \"{s}/plugins\"\n", .{data_dir});

    // Config file: resolve then actually parse it (the old implementation just
    // printed "Not checked").
    var copy_on_select: ?bool = null;
    const cfg_file_owned: ?[]u8 = blk: {
        if (ctx.config_file) |f| break :blk allocator.dupe(u8, f) catch null;
        if (config_dir) |cd| break :blk std.fmt.allocPrint(allocator, "{s}/config.kdl", .{cd}) catch null;
        break :blk null;
    };
    defer if (cfg_file_owned) |f| allocator.free(f);

    if (cfg_file_owned) |cf| {
        appendHelper.format(&buf, &pos, "[LOOKING FOR CONFIG FILE FROM]: \"{s}\"\n", .{cf});
        if (readFileAlloc(allocator, cf, 1024 * 1024)) |content| {
            defer allocator.free(content);
            if (input.config.validateConfigSource(allocator, content)) |_| {
                appendHelper.append(&buf, &pos, "[CONFIG FILE]: Well defined.\n");
                var rt = input.config.loadRuntimeConfig(allocator, content);
                defer rt.deinit();
                copy_on_select = rt.copy_on_select;
            } else |err| {
                appendHelper.format(&buf, &pos, "[CONFIG ERROR]: {s}\n", .{@errorName(err)});
                appendHelper.append(&buf, &pos, " By default, zeg loads its built-in default configuration.\n");
            }
        } else |err| switch (err) {
            error.FileNotFound => appendHelper.append(&buf, &pos, "[CONFIG FILE]: Not Found\n"),
            error.FileTooLarge => appendHelper.append(&buf, &pos, "[CONFIG ERROR]: file too large\n"),
            else => appendHelper.format(&buf, &pos, "[CONFIG ERROR]: {s}\n", .{@errorName(err)}),
        }
    } else {
        appendHelper.append(&buf, &pos, "[CONFIG FILE]: Not Found\n");
    }

    appendHelper.append(&buf, &pos, "[FEATURES]: [");
    for (default_feature_flags, 0..) |flag, i| {
        if (i > 0) appendHelper.append(&buf, &pos, ", ");
        appendHelper.append(&buf, &pos, flag);
    }
    appendHelper.append(&buf, &pos, "]\n");

    // WSL: running the Linux build inside Windows Subsystem for Linux is
    // supported; the only real trap is keeping data/socket dirs on the Windows
    // filesystem (DrvFs: no Unix sockets, no inotify, slow).
    if (wsl.isWsl()) {
        if (wsl.distroName()) |name| {
            appendHelper.format(&buf, &pos, "[WSL]: yes ({s})\n", .{name});
        } else {
            appendHelper.append(&buf, &pos, "[WSL]: yes\n");
        }
        const drvfs_config = wsl.isDrvfsPath(config_dir orelse "");
        const drvfs_data = wsl.isDrvfsPath(data_dir);
        const drvfs_cache = wsl.isDrvfsPath(cache_dir);
        if (drvfs_config or drvfs_data or drvfs_cache) {
            appendHelper.append(&buf, &pos, "[WSL WARNING]: directory on the Windows filesystem (/mnt/...)\n");
            appendHelper.append(&buf, &pos, " Expect slow I/O and no filesystem notifications; keep zeg data on the WSL native filesystem.\n");
        }

        // Host terminal capabilities (Windows Terminal version, true color,
        // clipboard). The version probe shells out to powershell.exe (~1s), so
        // it can be skipped with ZEG_NO_WT_PROBE=1.
        const term = wsl.detectWindowsTerminal(allocator, true);
        if (term.detected) {
            if (term.version()) |v| {
                appendHelper.format(&buf, &pos, "[TERMINAL]: Windows Terminal {s}\n", .{v});
            } else switch (term.version_state) {
                .probe_failed => appendHelper.append(
                    &buf,
                    &pos,
                    "[TERMINAL]: Windows Terminal (version unknown: Get-AppxPackage returned nothing)\n",
                ),
                .probe_skipped_no_interop => appendHelper.append(
                    &buf,
                    &pos,
                    "[TERMINAL]: Windows Terminal (version unknown: powershell.exe not on PATH, interop disabled?)\n",
                ),
                .probe_skipped_disabled => appendHelper.append(
                    &buf,
                    &pos,
                    "[TERMINAL]: Windows Terminal (version unknown: ZEG_NO_WT_PROBE is set)\n",
                ),
                else => appendHelper.append(
                    &buf,
                    &pos,
                    "[TERMINAL]: Windows Terminal (version unknown)\n",
                ),
            }
        } else {
            appendHelper.append(&buf, &pos, "[TERMINAL]: not Windows Terminal (no WT_SESSION/TERM_PROGRAM)\n");
        }

        if (term.truecolor) {
            appendHelper.format(&buf, &pos, "[TRUECOLOR]: yes (COLORTERM={s})\n", .{term.colorterm orelse ""});
        } else {
            appendHelper.append(&buf, &pos, "[TRUECOLOR]: not advertised (COLORTERM unset; 256 colors assumed)\n");
        }

        if (term.detected) {
            appendHelper.append(&buf, &pos, "[CLIPBOARD]: OSC 52 copy is supported by Windows Terminal; paste uses the terminal's own paste key\n");
        } else {
            appendHelper.append(&buf, &pos, "[CLIPBOARD]: OSC 52 (works if the terminal supports it); paste uses the terminal's own paste key\n");
        }
        if (term.clip_exe) {
            appendHelper.append(&buf, &pos, " copy_command \"clip.exe\" is available for writes\n");
        }
        if (term.powershell) {
            appendHelper.append(&buf, &pos, " powershell.exe is available (\"Get-Clipboard\" reads the Windows clipboard)\n");
        }
    } else {
        appendHelper.append(&buf, &pos, "[WSL]: no\n");
        if (builtin.os.tag == .macos) {
            appendHelper.append(
                &buf,
                &pos,
                "[CLIPBOARD]: pbcopy is the default copy command (Terminal.app has no OSC 52); paste uses the terminal's paste key\n",
            );
        }
    }

    if (copy_on_select == false) {
        appendHelper.append(
            &buf,
            &pos,
            "[COPY ON SELECT]: disabled (copy_on_select false); releasing the mouse keeps the selection.\n" ++
                " Bind a Copy key or remove `copy_on_select false` to copy on release.\n",
        );
        if (builtin.os.tag == .macos) {
            appendHelper.append(
                &buf,
                &pos,
                " On macOS Terminal.app/Ghostty, Alt-based Copy keys need Option-as-Meta.\n",
            );
        }
    }

    const editor = std.c.getenv("EDITOR") orelse std.c.getenv("VISUAL") orelse "not set";
    appendHelper.format(&buf, &pos, "[DEFAULT EDITOR]: {s}\n", .{std.mem.span(editor)});

    appendHelper.append(&buf, &pos, "[ARROW SEPARATOR]: \x1b[38;5;196m\u{2329}\x1b[0m\n");
    appendHelper.append(&buf, &pos, " Is the arrow separator displayed correctly?\n");
    appendHelper.append(&buf, &pos, " If not, you may want to start with 'zeg options --simplified-ui true'\n");
    appendHelper.append(&buf, &pos, "[MOUSE INTERACTION]: Can be temporarily disabled through pressing [SHIFT].\n");

    writeToStdout(buf[0..pos]);
}

// ---------------------------------------------------------------------------
// Setup CLI subcommand
// ---------------------------------------------------------------------------

/// Setup CLI subcommand.
pub const Setup = struct {
    dump_config: bool = false,
    check: bool = false,
    /// `--clean`: launch a session with the built-in defaults, ignoring the
    /// user configuration entirely (handled by main, not `fromCli`).
    clean: bool = false,
    /// `--dump-plugins` was requested.
    dump_plugins: bool = false,
    /// Optional DIR for `--dump-plugins` (defaults to `<data-dir>/plugins`).
    dump_plugins_dir: ?[]const u8 = null,
    generate_completion: ?[]const u8 = null,
    generate_auto_start: ?[]const u8 = null,
    /// `--no-create`: never bootstrap a missing config file.
    no_create: bool = false,

    /// Create the user's config file when it does not exist yet, and report the
    /// path so the user can find (and edit) it.
    ///
    /// This runs for every `zeg setup` invocation, because "where is my
    /// config?" is exactly the question `zeg setup` is supposed to answer. It
    /// never overwrites an existing file (see `ensureDefaultConfig`); the
    /// notice goes to stderr so `zeg setup --dump-config > config.kdl` and
    /// `--generate-completion bash > comp.bash` keep producing clean stdout.
    pub fn ensureConfig(self: Setup, ctx: SetupContext) void {
        if (self.no_create) return;
        const created = ensureUserConfig(ctx.allocator, ctx.config_file, ctx.config_dir) orelse return;
        defer ctx.allocator.free(created);
        writeError("created default config: {s}", .{created});
    }

    /// Handle standalone setup commands (those that don't need config/options).
    /// These exit the process on success.
    pub fn fromCli(self: Setup) !void {
        if (self.dump_config) {
            dumpDefaultConfig();
            std.process.exit(0);
        }

        if (self.generate_completion) |shell| {
            generateCompletion(shell);
            std.process.exit(0);
        }

        if (self.generate_auto_start) |shell| {
            generateAutoStart(shell);
            std.process.exit(0);
        }
    }

    /// Handle setup commands that require config/options being loaded.
    pub fn fromCliWithOptions(self: Setup, ctx: SetupContext) !void {
        if (self.check) {
            checkDefaultsConfig(ctx);
            std.process.exit(0);
        }

        if (self.dump_plugins) {
            const dir = if (self.dump_plugins_dir) |d|
                try ctx.allocator.dupe(u8, d)
            else
                try defaultPluginDumpDir(ctx.allocator, ctx.data_dir);
            defer ctx.allocator.free(dir);

            const message = try std.fmt.allocPrint(ctx.allocator, "Dumping plugins to '{s}'\n", .{dir});
            defer ctx.allocator.free(message);
            writeToStdout(message);

            const count = dumpBuiltinPlugins(ctx.allocator, dir) catch |err| {
                writeError("failed to dump plugins to '{s}': {s}", .{ dir, @errorName(err) });
                return err;
            };
            if (count == 0) {
                writeError("no built-in plugins found next to the zeg executable", .{});
                std.process.exit(1);
            }
            std.process.exit(0);
        }
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "zeg utils setup Setup 默认值" {
    const s = Setup{};
    try std.testing.expect(!s.dump_config);
    try std.testing.expect(!s.dump_plugins);
    try std.testing.expect(!s.clean);
    try std.testing.expect(s.dump_plugins_dir == null);
}

test "zeg utils setup dumpDefaultConfig 输出" {
    dumpDefaultConfig();
}

test "zeg utils setup default.kdl 模版只用英文 ASCII" {
    // Users copy this template into `~/.config/zeg/config.kdl`, and the auto-
    // created / `--dump-config` output is the same bytes. Keep it English and
    // ASCII-only so no mixed-language comment (or non-ASCII punctuation) leaks
    // into user configs.
    for (DEFAULT_CONFIG_CONTENT, 0..) |c, i| {
        if (c >= 0x80) {
            std.debug.print("default.kdl: non-ASCII byte 0x{x} at offset {d}\n", .{ c, i });
            return error.TestUnexpectedResult;
        }
    }
}

test "zeg utils setup stripLegacyDetachBindings 删除旧版 Detach 绑定" {
    const allocator = std.testing.allocator;
    const src =
        \\keybinds {
        \\    normal {
        \\        bind "Ctrl y" { SwitchToMode "Theme"; }
        \\        // Detach: client exits, session keeps running in the background.
        \\        bind "Ctrl d" { Detach; }
        \\        bind "Ctrl e" { Detach; }
        \\        bind "Ctrl x" { Detach; }
        \\    }
        \\}
    ;
    const migrated = (try stripLegacyDetachBindings(allocator, src)) orelse
        return error.TestUnexpectedResult;
    defer allocator.free(migrated);
    try std.testing.expect(std.mem.indexOf(u8, migrated, "Ctrl d") == null);
    try std.testing.expect(std.mem.indexOf(u8, migrated, "Ctrl e") == null);
    try std.testing.expect(std.mem.indexOf(u8, migrated, "Ctrl x") == null);
    // The comment that described the removed bindings goes with them, while
    // all other lines survive.
    try std.testing.expect(std.mem.indexOf(u8, migrated, "session keeps running") == null);
    try std.testing.expect(std.mem.indexOf(u8, migrated, "\"Ctrl y\" { SwitchToMode") != null);

    // Nothing to migrate: no rewrite (null) so the file is left untouched.
    try std.testing.expect(try stripLegacyDetachBindings(allocator, "keybinds {\n}\n") == null);
}

test "zeg utils setup generateCompletion bash" {
    generateCompletion("bash");
}

test "zeg utils setup generateAutoStart bash" {
    generateAutoStart("bash");
}

test "zeg utils setup makePath 递归创建" {
    const allocator = std.testing.allocator;
    var buf: [128]u8 = undefined;
    const nested = try std.fmt.bufPrint(&buf, "/tmp/zeg-setup-makepath-{d}/a/b", .{std.c.getpid()});
    makePath(allocator, nested);
    // Verify the leaf directory exists by opening for reading.
    const z = try allocator.dupeSentinel(u8, nested, 0);
    defer allocator.free(z);
    const dfd = C.open(z.ptr, 0, @as(u32, 0)); // O_RDONLY
    try std.testing.expect(dfd >= 0);
    _ = C.close(dfd);

    // Cleanup
    const z_leaf_buf = try allocator.dupeSentinel(u8, nested, 0);
    defer allocator.free(z_leaf_buf);
    _ = std.c.rmdir(z_leaf_buf.ptr);
    const z_a_buf = try allocator.dupeSentinel(u8, nested[0 .. nested.len - 2], 0);
    defer allocator.free(z_a_buf);
    _ = std.c.rmdir(z_a_buf.ptr);
    const z_root_buf = try allocator.dupeSentinel(u8, nested[0 .. nested.len - 4], 0);
    defer allocator.free(z_root_buf);
    _ = std.c.rmdir(z_root_buf.ptr);
}

test "zeg utils setup resolveConfigPath 优先级" {
    const allocator = std.testing.allocator;

    const explicit = resolveConfigPath(allocator, "/etc/zeg/custom.kdl", "/ignored/dir").?;
    defer allocator.free(explicit);
    try std.testing.expectEqualStrings("/etc/zeg/custom.kdl", explicit);

    const dir_path = resolveConfigPath(allocator, null, "/tmp/zeg-cfgdir").?;
    defer allocator.free(dir_path);
    try std.testing.expectEqualStrings("/tmp/zeg-cfgdir/config.kdl", dir_path);
}

test "zeg utils setup ensureDefaultConfig 缺失时创建" {
    const allocator = std.testing.allocator;
    var buf: [160]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "/tmp/zeg-setup-ensure-{d}/config.kdl", .{std.c.getpid()});
    const parent = path[0 .. path.len - "config.kdl".len - 1];
    const z_path = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(z_path);
    const z_parent = try allocator.dupeSentinel(u8, parent, 0);
    defer allocator.free(z_parent);
    defer {
        _ = std.c.unlink(z_path.ptr);
        _ = std.c.rmdir(z_parent.ptr);
    }

    // Missing file → created with the shipped template, parent dir included.
    try std.testing.expectEqual(EnsureConfigResult.created, ensureDefaultConfig(allocator, path));
    const content = try readFileAlloc(allocator, path, 1024 * 1024);
    defer allocator.free(content);
    try std.testing.expectEqualStrings(DEFAULT_CONFIG_CONTENT, content);

    // A second call reports the existing file and changes nothing.
    try std.testing.expectEqual(EnsureConfigResult.exists, ensureDefaultConfig(allocator, path));
}

test "zeg utils setup ensureDefaultConfig 不覆盖已有配置" {
    const allocator = std.testing.allocator;
    var buf: [160]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "/tmp/zeg-setup-keep-{d}/config.kdl", .{std.c.getpid()});
    const parent = path[0 .. path.len - "config.kdl".len - 1];
    makePath(allocator, parent);
    const z_path = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(z_path);
    const z_parent = try allocator.dupeSentinel(u8, parent, 0);
    defer allocator.free(z_parent);
    defer {
        _ = std.c.unlink(z_path.ptr);
        _ = std.c.rmdir(z_parent.ptr);
    }

    const custom = "options {\n    simplified_ui true\n}\n";
    try writeFileBytes(allocator, path, custom);
    try std.testing.expectEqual(EnsureConfigResult.exists, ensureDefaultConfig(allocator, path));
    {
        const content = try readFileAlloc(allocator, path, 1024 * 1024);
        defer allocator.free(content);
        try std.testing.expectEqualStrings(custom, content);
    }

    // An empty file is a deliberate (if useless) config: still not replaced.
    _ = std.c.unlink(z_path.ptr);
    try writeFileBytes(allocator, path, "");
    try std.testing.expectEqual(EnsureConfigResult.exists, ensureDefaultConfig(allocator, path));
    const empty = try readFileAlloc(allocator, path, 1024 * 1024);
    defer allocator.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

test "zeg utils setup ensureUserConfig 返回创建的路径" {
    const allocator = std.testing.allocator;
    var buf: [160]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, "/tmp/zeg-setup-user-{d}", .{std.c.getpid()});

    const created = ensureUserConfig(allocator, null, dir);
    defer if (created) |p| allocator.free(p);
    try std.testing.expect(created != null);
    try std.testing.expect(std.mem.endsWith(u8, created.?, "config.kdl"));

    // Second call: nothing created, nothing returned.
    try std.testing.expect(ensureUserConfig(allocator, null, dir) == null);

    const z = try allocator.dupeSentinel(u8, created.?, 0);
    defer allocator.free(z);
    _ = std.c.unlink(z.ptr);
    const zd = try allocator.dupeSentinel(u8, dir, 0);
    defer allocator.free(zd);
    _ = std.c.rmdir(zd.ptr);
}

test "zeg utils setup dumpBuiltinPlugins 无插件目录不报错" {
    const allocator = std.testing.allocator;
    var buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, "/tmp/zeg-setup-plugins-{d}", .{std.c.getpid()});
    // The test binary has no .wasm siblings, so nothing is copied, but the
    // target directory must be created without error.
    _ = try dumpBuiltinPlugins(allocator, dir);
    const z_dir = try allocator.dupeSentinel(u8, dir, 0);
    defer allocator.free(z_dir);
    _ = std.c.rmdir(z_dir.ptr);
}

test "zeg utils setup checkDefaultsConfig 诊断" {
    // Point at non-existent dirs so the test never reads the developer's real
    // config or writes anything.
    var buf: [128]u8 = undefined;
    const cfg_dir = try std.fmt.bufPrint(&buf, "/tmp/zeg-setup-check-{d}", .{std.c.getpid()});
    checkDefaultsConfig(.{
        .allocator = std.testing.allocator,
        .config_dir = cfg_dir,
        .data_dir = "/tmp/zeg-setup-check-data",
    });
}
