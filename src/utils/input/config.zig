/// Configuration types — main Config struct and errors.
const std = @import("std");
const common = @import("../ipc/common_types.zig");
const keybinds = @import("keybinds.zig");
const options = @import("options.zig");
const plugins = @import("plugins.zig");
const theme = @import("theme.zig");
const web_client = @import("web_client.zig");
const kdl = @import("../kdl.zig");
const data = @import("../data.zig");
const home = @import("../home.zig");
const actions_mod = @import("actions.zig");
const Action = actions_mod.Action;
const logging = @import("../logging.zig");
const sessions = @import("../sessions.zig");
const web_url = @import("../web_url.zig");

pub const Keybinds = keybinds.Keybinds;
pub const Options = options.Options;
pub const PluginAliases = plugins.PluginAliases;
pub const RunPluginOrAlias = common.RunPluginOrAlias;
pub const Themes = theme.Themes;
pub const UiConfig = theme.UiConfig;
pub const WebClientConfig = web_client.WebClientConfig;

// ---------------------------------------------------------------------------
// KdlError
// ---------------------------------------------------------------------------

pub const KdlError = struct {
    error_message: []const u8,
    offset: ?usize = null,
    len: ?usize = null,
    help_message: ?[]const u8 = null,

    pub fn addSrc(self: KdlError, src_name: []const u8, src_input: []const u8) KdlError {
        _ = src_name;
        _ = src_input;
        return self;
    }
};

// ---------------------------------------------------------------------------
// ConfigError
// ---------------------------------------------------------------------------

pub const ConfigError = error{
    kdl_error,
    io,
    layout_not_found,
    no_config_file_found,
    config_can_not_be_empty,
    invalid_plugin_alias,
} || std.fs.File.OpenError;

// ---------------------------------------------------------------------------
// Config
// ---------------------------------------------------------------------------

/// Main Zeg configuration.
pub const Config = struct {
    allocator: std.mem.Allocator,
    keybinds: Keybinds,
    options: Options,
    themes: Themes,
    plugins: PluginAliases,
    ui: UiConfig,
    background_plugins: std.AutoHashMap(RunPluginOrAlias, void),
    web_client: WebClientConfig,

    pub fn init(allocator: std.mem.Allocator) Config {
        return .{
            .allocator = allocator,
            .keybinds = Keybinds.init(allocator),
            .options = .{},
            .themes = Themes.init(allocator),
            .plugins = PluginAliases.init(allocator),
            .ui = .{},
            .background_plugins = std.AutoHashMap(RunPluginOrAlias, void).init(allocator),
            .web_client = .{},
        };
    }

    pub fn deinit(self: *Config) void {
        self.keybinds.deinit();
        theme.deinitThemes(&self.themes, self.allocator);
        self.plugins.deinit();
        self.background_plugins.deinit();
    }

    /// Create default Config with hardcoded keybindings, empty themes/plugins.
    pub fn fromDefaultAssets(allocator: std.mem.Allocator) Config {
        var cfg = Config.init(allocator);
        cfg.keybinds.populateDefaults(allocator);
        return cfg;
    }

    /// Resolve theme styling from configured theme name.
    pub fn themeConfig(self: *const Config, theme_name: ?[]const u8) ?data.Styling {
        const name = theme_name orelse self.options.theme orelse return null;
        if (self.themes.get(name)) |theme_entry| {
            return theme_entry.styling;
        }
        return null;
    }

    /// Write config to disk.
    pub fn writeConfigToDisk(config: *const Config, path: []const u8) !void {
        _ = config;
        try std.fs.writeFileAbsolute(path, "// Zeg config\noptions {\n}\nkeybinds {\n}\nthemes {\n}\n");
    }

    /// Get config file path from options.
    pub fn configFilePath(opts: *const Options) ?[]const u8 {
        _ = opts;
        return null;
    }

    /// Default config file path — Zeg config directory.
    pub fn defaultConfigFilePath() ![]const u8 {
        if (std.os.getenv("HOME")) |home_dir| {
            return try std.fmt.allocPrint(std.heap.page_allocator, "{s}/.config/zeg/config.kdl", .{home_dir});
        }
        return error.NoConfigFound;
    }
};

/// Parse a KDL-formatted keybinds string and merge into an existing keybinds map.
/// Looks for `keybinds { ... }` sections in the KDL document.
pub const KeybindMergeOptions = struct {
    /// Ignore the legacy auto-generated `Ctrl d` / `Ctrl e` / `Ctrl x` →
    /// Detach bindings. Ctrl+d is reserved for the terminal (EOF) and detach is
    /// now the Ctrl+q double-tap / SESSION `x` gesture, so Ctrl+x must reach
    /// editors such as nano. Applied only when loading zeg's own auto-created
    /// default config, so the old bindings do not keep overriding the new
    /// default on upgraded installs.
    drop_legacy_detach_bindings: bool = false,
};

pub fn mergeKeybindsFromString(allocator: std.mem.Allocator, kb: *keybinds.Keybinds, kdl_str: []const u8) !void {
    try mergeKeybindsFromStringWithOptions(allocator, kb, kdl_str, .{});
}

pub fn mergeKeybindsFromStringWithOptions(
    allocator: std.mem.Allocator,
    kb: *keybinds.Keybinds,
    kdl_str: []const u8,
    merge_opts: KeybindMergeOptions,
) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const kdl_allocator = arena.allocator();

    const nodes = try kdl.parse(kdl_allocator, kdl_str);

    // Keys the config mentions (bound or unbound), so auto-derived pairings
    // never override or resurrect an explicit entry.
    var explicit = keybinds.Keybinds.ExplicitKeys.init(allocator);
    defer {
        var mode_it = explicit.valueIterator();
        while (mode_it.next()) |keys| keys.deinit();
        explicit.deinit();
    }

    for (nodes) |node| {
        if (std.mem.eql(u8, node.name, "keybinds")) {
            // Note: the old `clear-defaults=true` option is intentionally not
            // supported — the built-in keybindings always apply and config
            // entries only add/override individual keys.
            parseKeybindsNode(allocator, kb, node.children, merge_opts, &explicit);
        }
    }

    // A configured `Copy` key (the `copy_on_select false` workflow) always
    // comes with a matching paste key: Alt-v is bound to Paste in every mode
    // that binds Copy. Explicit Alt-v entries in the config take precedence.
    kb.autoPairCopyPaste(allocator, &explicit);
}

/// Read a KDL config file and merge its keybinds into an existing keybinds map.
/// File-based bindings override any matching defaults.
pub fn mergeKeybindsFromFile(allocator: std.mem.Allocator, kb: *keybinds.Keybinds, path: []const u8) !void {
    try mergeKeybindsFromFileWithOptions(allocator, kb, path, .{});
}

pub fn mergeKeybindsFromFileWithOptions(
    allocator: std.mem.Allocator,
    kb: *keybinds.Keybinds,
    path: []const u8,
    merge_opts: KeybindMergeOptions,
) !void {
    // Read file using POSIX C I/O
    const Cio = struct {
        extern "c" fn open(path: [*:0]const u8, flags: i32, mode: u32) i32;
        extern "c" fn read(fd: i32, buf: [*]u8, count: usize) isize;
        extern "c" fn lseek(fd: i32, offset: i64, whence: i32) i64;
        extern "c" fn close(fd: i32) i32;
    };
    const O_RDONLY: i32 = 0;
    const SEEK_END: i32 = 2;
    const SEEK_SET: i32 = 0;

    const z_path = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(z_path);

    const fd = Cio.open(z_path, O_RDONLY, 0);
    if (fd < 0) {
        // Only ENOENT means "there is no config yet" (the caller may create a
        // default). Anything else — EACCES, EISDIR, a non-existent parent —
        // means a config may exist that we must not clobber.
        const ENOENT: i32 = 2;
        return if (std.c._errno().* == ENOENT) error.FileNotFound else error.ConfigNotReadable;
    }
    defer _ = Cio.close(fd);

    const file_size = Cio.lseek(fd, 0, SEEK_END);
    if (file_size < 0) return error.ReadFailed;
    // An empty file is a valid (if useless) config: merge nothing. Treating it
    // as an error made the server replace it with the default template, which
    // silently undoes a user who emptied the file on purpose.
    if (file_size == 0) return;
    if (file_size >= 1024 * 1024) return error.FileTooLarge;
    _ = Cio.lseek(fd, 0, SEEK_SET);

    const content = try allocator.alloc(u8, @intCast(file_size));
    defer allocator.free(content);

    const n = Cio.read(fd, content.ptr, @intCast(file_size));
    if (n <= 0) return error.ReadFailed;

    try mergeKeybindsFromStringWithOptions(allocator, kb, content[0..@intCast(n)], merge_opts);
}

/// Load Config from a KDL file path.
/// Merges parsed keybinds on top of defaults.
pub fn fromPath(allocator: std.mem.Allocator, path: []const u8) !Config {
    var cfg = Config.fromDefaultAssets(allocator);
    errdefer cfg.deinit();
    try mergeKeybindsFromFile(allocator, &cfg.keybinds, path);
    return cfg;
}

pub const DEFAULT_CONFIG_FILE_NAME = "config.kdl";

// ---------------------------------------------------------------------------
// Runtime configuration (values the server actually applies)
// ---------------------------------------------------------------------------

/// The subset of the config file that the runtime applies, parsed once at
/// server startup and owned by the `Server`. Anything not represented here is
/// either handled separately (keybinds) or not applied yet.
///
/// Unlike `Config`, this owns its strings so it can outlive the KDL parse
/// arena.
pub const RuntimeConfig = struct {
    allocator: std.mem.Allocator,
    /// `default_shell` — shell used for panes started without an explicit command.
    default_shell: ?[]u8 = null,
    /// `default_cwd` — working directory for panes started without an explicit cwd.
    default_cwd: ?[]u8 = null,
    /// `pane_frames` — whether pane frames are drawn initially.
    pane_frames: ?bool = null,
    /// `mouse_mode` — whether the client enables mouse reporting on the host
    /// terminal (default true). When false the terminal keeps native
    /// selection/copy; zeg receives no mouse events.
    mouse_mode: ?bool = null,
    /// `default_mode` — input mode the screen starts in.
    default_mode: ?data.InputMode = null,
    /// `theme` — name of the selected theme.
    theme_name: ?[]u8 = null,
    /// `theme_dark` / `theme_light` — theme names for dark/light hosts.
    theme_dark_name: ?[]u8 = null,
    theme_light_name: ?[]u8 = null,
    /// `theme_dir` — directory searched for `*.kdl` theme files.
    theme_dir: ?[]u8 = null,
    /// `copy_command` — external command the selected text is piped to.
    copy_command: ?[]u8 = null,
    /// `copy_on_select` — whether a mouse selection is copied on release.
    copy_on_select: ?bool = null,
    /// `copy_clipboard "primary"` — use the primary selection instead of the
    /// system clipboard when forwarding a selection (x11/wayland).
    copy_clipboard_primary: bool = false,
    /// `exited_sessions_limit` — how many EXITED sessions to keep for
    /// resurrection (0-99, default 10). Older saved sessions are pruned.
    exited_sessions_limit: usize = sessions.DEFAULT_EXITED_SESSIONS_LIMIT,
    /// `quit_detach_when_shared` — what `q` in the SESSION menu does when other
    /// terminals are attached to the same session.
    ///
    /// Default (`false`): the quit is taken literally and the whole session is
    /// torn down, including the pane processes and every other attached
    /// terminal. Nobody is detached first, so a deliberate quit always wins.
    ///
    /// When `true` the older, more protective behaviour is restored: if other
    /// terminals are still attached, the requester only detaches and the
    /// session keeps running for them. Sessions shared with several people
    /// may want this; single-user setups want the default.
    quit_detach_when_shared: bool = false,
    /// `web_bind_ip` (alias: `web_gateway_ip`) — bind address used by
    /// `zeg web --serve` when `--ip` is not given. Default: 127.0.0.1.
    web_bind_ip: ?[]u8 = null,
    /// `web_bind_port` (alias: `web_gateway_port`) — bind port used by
    /// `zeg web --serve` when `--port` is not given. Default: 2010.
    web_bind_port: ?u16 = null,
    /// `web_public_url` (aliases: `web_gateway_public_url`, `web_host`) —
    /// address advertised by `zeg web --status`/`--serve`, e.g.
    /// `https://zeg.example.com` when running behind nginx/frp. Never used
    /// for binding. Default: the bind address (`127.0.0.1:2010`).
    web_public_url: ?[]u8 = null,
    /// `web_auth_key_file` — per-tenant `X-Zeg-Auth` key set (written by
    /// `zeg web --login`). Empty/unset = legacy unsigned mode.
    web_auth_key_file: ?[]u8 = null,
    /// `web_auth_require_signed` — require `X-Zeg-Auth` for portal shortcuts.
    /// Unset means "on when a key file is configured".
    web_auth_require_signed: ?bool = null,
    /// `web_auth_trusted_proxy_cidrs` — comma-separated IPv4 CIDRs allowed to
    /// use the portal shortcut (Traefik nodes / loopback).
    web_auth_trusted_proxy_cidrs: ?[]u8 = null,
    /// `web_max_connections` (alias: `web_gateway_max_connections`) — cap on
    /// live browser terminals served by `zeg web --serve`. Written by
    /// `zeg web --login` from the portal's per-account plan; 0/unset =
    /// unlimited (self-hosted).
    web_max_connections: ?u32 = null,
    /// Styling of the selected theme (`theme`), if a matching theme was found.
    theme: ?data.Styling = null,
    /// Styling for dark/light host terminals (`theme_dark`/`theme_light`).
    theme_dark: ?data.Styling = null,
    theme_light: ?data.Styling = null,
    /// `plugins` aliases: alias name -> location string (`zeg:tab-bar`,
    /// `zeg:tab-bar` for compatibility, `file:/path/x.wasm`, `https://...`).
    plugin_aliases: std.StringHashMap([]u8),

    pub fn init(allocator: std.mem.Allocator) RuntimeConfig {
        return .{
            .allocator = allocator,
            .plugin_aliases = std.StringHashMap([]u8).init(allocator),
        };
    }

    pub fn deinit(self: *RuntimeConfig) void {
        if (self.default_shell) |s| self.allocator.free(s);
        if (self.default_cwd) |s| self.allocator.free(s);
        if (self.theme_name) |s| self.allocator.free(s);
        if (self.theme_dark_name) |s| self.allocator.free(s);
        if (self.theme_light_name) |s| self.allocator.free(s);
        if (self.theme_dir) |s| self.allocator.free(s);
        if (self.copy_command) |s| self.allocator.free(s);
        if (self.web_bind_ip) |s| self.allocator.free(s);
        if (self.web_public_url) |s| self.allocator.free(s);
        if (self.web_auth_key_file) |s| self.allocator.free(s);
        if (self.web_auth_trusted_proxy_cidrs) |s| self.allocator.free(s);
        var it = self.plugin_aliases.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.plugin_aliases.deinit();
    }

    /// Resolve a plugin alias to its location string, if defined.
    pub fn pluginAlias(self: *const RuntimeConfig, name: []const u8) ?[]const u8 {
        return self.plugin_aliases.get(name);
    }

    /// Pick the styling for a host terminal hue: `theme_light` on light
    /// backgrounds, `theme_dark` on dark, falling back to `theme`.
    pub fn themeForHue(self: *const RuntimeConfig, hue: data.ThemeHue) ?data.Styling {
        return switch (hue) {
            .light => self.theme_light orelse self.theme,
            .dark => self.theme_dark orelse self.theme,
        };
    }
};

fn nodeStringArg(node: kdl.KdlNode) ?[]const u8 {
    if (node.arguments.len == 0) return null;
    return switch (node.arguments[0]) {
        .string => |s| s,
        else => null,
    };
}

fn nodeBoolArg(node: kdl.KdlNode) ?bool {
    if (node.arguments.len == 0) return null;
    return switch (node.arguments[0]) {
        .boolean => |b| b,
        else => null,
    };
}

fn nodeIntArg(node: kdl.KdlNode) ?i64 {
    if (node.arguments.len == 0) return null;
    return switch (node.arguments[0]) {
        .integer => |n| n,
        else => null,
    };
}

/// Parse a config document into the runtime-applied subset. Best effort: a KDL
/// error or unknown value leaves the corresponding field at its default, so a
/// bad config never prevents the server from starting (same leniency as the
/// keybind loader).
pub fn loadRuntimeConfig(allocator: std.mem.Allocator, source: []const u8) RuntimeConfig {
    var rt = RuntimeConfig.init(allocator);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const nodes = kdl.parse(a, source) catch return rt;

    for (nodes) |node| {
        if (std.mem.eql(u8, node.name, "default_shell")) {
            if (nodeStringArg(node)) |s| rt.default_shell = allocator.dupe(u8, s) catch null;
        } else if (std.mem.eql(u8, node.name, "default_cwd")) {
            if (nodeStringArg(node)) |s| rt.default_cwd = allocator.dupe(u8, s) catch null;
        } else if (std.mem.eql(u8, node.name, "pane_frames")) {
            rt.pane_frames = nodeBoolArg(node);
        } else if (std.mem.eql(u8, node.name, "mouse_mode")) {
            rt.mouse_mode = nodeBoolArg(node);
        } else if (std.mem.eql(u8, node.name, "default_mode")) {
            if (nodeStringArg(node)) |s| rt.default_mode = inputModeFromString(s);
        } else if (std.mem.eql(u8, node.name, "theme")) {
            if (nodeStringArg(node)) |s| rt.theme_name = allocator.dupe(u8, s) catch null;
        } else if (std.mem.eql(u8, node.name, "theme_dark")) {
            if (nodeStringArg(node)) |s| rt.theme_dark_name = allocator.dupe(u8, s) catch null;
        } else if (std.mem.eql(u8, node.name, "theme_light")) {
            if (nodeStringArg(node)) |s| rt.theme_light_name = allocator.dupe(u8, s) catch null;
        } else if (std.mem.eql(u8, node.name, "theme_dir")) {
            if (nodeStringArg(node)) |s| rt.theme_dir = allocator.dupe(u8, s) catch null;
        } else if (std.mem.eql(u8, node.name, "copy_command")) {
            if (nodeStringArg(node)) |s| rt.copy_command = allocator.dupe(u8, s) catch null;
        } else if (std.mem.eql(u8, node.name, "copy_on_select")) {
            rt.copy_on_select = nodeBoolArg(node);
        } else if (std.mem.eql(u8, node.name, "copy_clipboard")) {
            if (nodeStringArg(node)) |s| rt.copy_clipboard_primary = std.mem.eql(u8, s, "primary");
        } else if (std.mem.eql(u8, node.name, "exited_sessions_limit")) {
            if (nodeIntArg(node)) |n| {
                const clamped: i64 = std.math.clamp(n, 0, @as(i64, @intCast(sessions.MAX_EXITED_SESSIONS_LIMIT)));
                rt.exited_sessions_limit = @intCast(clamped);
            }
        } else if (std.mem.eql(u8, node.name, "quit_detach_when_shared")) {
            if (nodeBoolArg(node)) |b| rt.quit_detach_when_shared = b;
        } else if (std.mem.eql(u8, node.name, "web_bind_ip") or
            std.mem.eql(u8, node.name, "web_gateway_ip"))
        {
            if (nodeStringArg(node)) |s| {
                if (rt.web_bind_ip) |old| allocator.free(old);
                rt.web_bind_ip = allocator.dupe(u8, s) catch null;
            }
        } else if (std.mem.eql(u8, node.name, "web_bind_port") or
            std.mem.eql(u8, node.name, "web_gateway_port"))
        {
            if (nodeIntArg(node)) |n| {
                if (n >= 1 and n <= 65535) rt.web_bind_port = @intCast(n);
            }
        } else if (std.mem.eql(u8, node.name, "web_public_url") or
            std.mem.eql(u8, node.name, "web_gateway_public_url") or
            std.mem.eql(u8, node.name, "web_host"))
        {
            if (nodeStringArg(node)) |v| {
                if (rt.web_public_url) |old| allocator.free(old);
                rt.web_public_url = allocator.dupe(u8, v) catch null;
            }
        } else if (std.mem.eql(u8, node.name, "web_auth_key_file")) {
            if (nodeStringArg(node)) |v| {
                if (rt.web_auth_key_file) |old| allocator.free(old);
                rt.web_auth_key_file = allocator.dupe(u8, v) catch null;
            }
        } else if (std.mem.eql(u8, node.name, "web_auth_require_signed")) {
            rt.web_auth_require_signed = nodeBoolArg(node);
        } else if (std.mem.eql(u8, node.name, "web_auth_trusted_proxy_cidrs")) {
            if (nodeStringArg(node)) |v| {
                if (rt.web_auth_trusted_proxy_cidrs) |old| allocator.free(old);
                rt.web_auth_trusted_proxy_cidrs = allocator.dupe(u8, v) catch null;
            }
        } else if (std.mem.eql(u8, node.name, "web_max_connections") or
            std.mem.eql(u8, node.name, "web_gateway_max_connections"))
        {
            if (nodeIntArg(node)) |n| {
                if (n >= 1 and n <= 1024) rt.web_max_connections = @intCast(n);
            }
        } else if (std.mem.eql(u8, node.name, "plugins")) {
            for (node.children) |plugin_node| {
                const location = pluginLocation(plugin_node) orelse continue;
                const key = allocator.dupe(u8, plugin_node.name) catch continue;
                const val = allocator.dupe(u8, location) catch {
                    allocator.free(key);
                    continue;
                };
                if (rt.plugin_aliases.fetchRemove(key)) |old| {
                    allocator.free(old.key);
                    allocator.free(old.value);
                }
                rt.plugin_aliases.put(key, val) catch {
                    allocator.free(key);
                    allocator.free(val);
                };
            }
        }
    }

    // Second pass: resolve the selected theme(s) against external theme files
    // (`theme_dir` or the default themes dir) plus the inline `themes` blocks
    // (inline definitions win), copying the plain-data Styling values.
    if (rt.theme_name != null or rt.theme_dark_name != null or rt.theme_light_name != null) {
        var themes = theme.initThemes(allocator);
        defer theme.deinitThemes(&themes, allocator);

        const dir_owned: ?[]u8 = if (rt.theme_dir) |d|
            allocator.dupe(u8, d) catch null
        else
            defaultThemeDir(allocator);
        defer if (dir_owned) |d| allocator.free(d);
        if (dir_owned) |d| theme.loadThemesFromDir(allocator, d, &themes);

        var inline_themes = theme.parseThemesFromString(allocator, source);
        defer theme.deinitThemes(&inline_themes, allocator);
        theme.mergeThemes(allocator, &themes, &inline_themes);

        if (rt.theme_name) |name| rt.theme = themeOf(&themes, name);
        if (rt.theme_dark_name) |name| rt.theme_dark = themeOf(&themes, name);
        if (rt.theme_light_name) |name| rt.theme_light = themeOf(&themes, name);
    }

    return rt;
}

/// `~/.config/zeg/themes` (or `$XDG_CONFIG_HOME/zeg/themes`).
fn defaultThemeDir(allocator: std.mem.Allocator) ?[]u8 {
    const cd = home.findDefaultConfigDir(allocator) orelse return null;
    defer allocator.free(cd);
    return std.fmt.allocPrint(allocator, "{s}/themes", .{cd}) catch null;
}

/// Path of the persisted "last selected theme" file (`<config_dir>/theme`).
/// Caller owns the returned memory.
pub fn themeStatePath(allocator: std.mem.Allocator) ?[]u8 {
    const cd = home.findDefaultConfigDir(allocator) orelse return null;
    defer allocator.free(cd);
    return std.fmt.allocPrint(allocator, "{s}/theme", .{cd}) catch null;
}

/// Persist the theme chosen from the `Ctrl+y` picker so the next server start
/// reuses it. Best effort: any I/O error is ignored.
pub fn writeThemeState(allocator: std.mem.Allocator, name: []const u8) void {
    const cd = home.findDefaultConfigDir(allocator) orelse return;
    defer allocator.free(cd);
    const Cio = struct {
        extern "c" fn mkdir(path: [*:0]const u8, mode: u16) i32;
        extern "c" fn open(path: [*:0]const u8, flags: i32, ...) i32;
        extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
        extern "c" fn close(fd: i32) i32;
    };
    // Make sure the config directory exists (ignore EEXIST and other errors).
    const zdir = allocator.dupeSentinel(u8, cd, 0) catch return;
    defer allocator.free(zdir);
    _ = Cio.mkdir(zdir.ptr, 0o755);

    const path = std.fmt.allocPrint(allocator, "{s}/theme", .{cd}) catch return;
    defer allocator.free(path);
    const z = allocator.dupeSentinel(u8, path, 0) catch return;
    defer allocator.free(z);
    const fd = Cio.open(z.ptr, @bitCast(std.posix.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }), @as(u32, 0o644));
    if (fd < 0) return;
    defer _ = Cio.close(fd);
    _ = Cio.write(fd, name.ptr, name.len);
}

/// Read the persisted theme name. Returns null when no preference is stored.
/// Caller owns the returned memory.
pub fn readThemeState(allocator: std.mem.Allocator) ?[]u8 {
    const path = themeStatePath(allocator) orelse return null;
    defer allocator.free(path);
    const Cio = struct {
        extern "c" fn open(path: [*:0]const u8, flags: i32, ...) i32;
        extern "c" fn read(fd: i32, buf: [*]u8, count: usize) isize;
        extern "c" fn close(fd: i32) i32;
    };
    const z = allocator.dupeSentinel(u8, path, 0) catch return null;
    defer allocator.free(z);
    const fd = Cio.open(z.ptr, 0, @as(u32, 0)); // O_RDONLY
    if (fd < 0) return null;
    defer _ = Cio.close(fd);
    var buf: [128]u8 = undefined;
    const n = Cio.read(fd, &buf, buf.len);
    if (n <= 0) return null;
    var len: usize = @intCast(n);
    while (len > 0 and (buf[len - 1] == '\n' or buf[len - 1] == '\r' or buf[len - 1] == ' ' or buf[len - 1] == '\t')) len -= 1;
    if (len == 0) return null;
    return allocator.dupe(u8, buf[0..len]) catch null;
}

fn themeOf(themes: *const theme.Themes, name: []const u8) ?data.Styling {
    const entry = themes.get(name) orelse return null;
    return entry.styling;
}

/// Read a config file and parse the runtime-applied subset.
/// Returns null when the file cannot be read.
pub fn loadRuntimeConfigFromPath(allocator: std.mem.Allocator, path: []const u8) ?RuntimeConfig {
    const Cio = struct {
        extern "c" fn open(path: [*:0]const u8, flags: i32, ...) i32;
        extern "c" fn read(fd: i32, buf: [*]u8, count: usize) isize;
        extern "c" fn lseek(fd: i32, offset: i64, whence: i32) i64;
        extern "c" fn close(fd: i32) i32;
    };
    const max_bytes = 1024 * 1024;
    const z_path = allocator.dupeSentinel(u8, path, 0) catch return null;
    defer allocator.free(z_path);
    const fd = Cio.open(z_path.ptr, 0, @as(u32, 0)); // O_RDONLY
    if (fd < 0) return null;
    defer _ = Cio.close(fd);
    const size = Cio.lseek(fd, 0, 2); // SEEK_END
    if (size < 0 or size > max_bytes) return null;
    _ = Cio.lseek(fd, 0, 0); // SEEK_SET
    const buf = allocator.alloc(u8, @intCast(size)) catch return null;
    defer allocator.free(buf);
    var total: usize = 0;
    while (total < buf.len) {
        const n = Cio.read(fd, buf.ptr + total, buf.len - total);
        if (n <= 0) return null;
        total += @as(usize, @intCast(n));
    }
    return loadRuntimeConfig(allocator, buf);
}

/// Extract a plugin's location from a `plugins` entry: the `location` or
/// `path` property, or the first string argument.
fn pluginLocation(node: kdl.KdlNode) ?[]const u8 {
    for (node.properties) |prop| {
        if (std.mem.eql(u8, prop.name, "location") or std.mem.eql(u8, prop.name, "path")) {
            return switch (prop.value) {
                .string => |s| s,
                else => null,
            };
        }
    }
    return nodeStringArg(node);
}

// ---------------------------------------------------------------------------
// Config validation (`zeg setup --check`)
// ---------------------------------------------------------------------------

/// Errors reported by `validateConfigSource`. These cover semantic problems
/// beyond KDL syntax: unknown top-level nodes/options, wrong option value
/// types, malformed theme colors and plugin entries.
pub const ValidationError = error{
    KdlParseError,
    UnknownConfigNode,
    UnknownOption,
    InvalidOptionValue,
    InvalidThemeColor,
    InvalidPluginEntry,
};

const OptionKind = enum { boolean, string, integer };

const OptionSpec = struct { name: []const u8, kind: OptionKind };

/// Top-level option keys accepted in a config file. This is exactly the set
/// that `RuntimeConfig`/`loadRuntimeConfig` actually applies; any other key is
/// rejected by `validateConfigSource` so users are not surprised by settings
/// that would be silently ignored.
const option_specs: []const OptionSpec = &.{
    .{ .name = "default_shell", .kind = .string },
    .{ .name = "default_cwd", .kind = .string },
    .{ .name = "pane_frames", .kind = .boolean },
    .{ .name = "mouse_mode", .kind = .boolean },
    .{ .name = "default_mode", .kind = .string },
    .{ .name = "theme", .kind = .string },
    .{ .name = "theme_dark", .kind = .string },
    .{ .name = "theme_light", .kind = .string },
    .{ .name = "theme_dir", .kind = .string },
    .{ .name = "copy_command", .kind = .string },
    .{ .name = "copy_on_select", .kind = .boolean },
    .{ .name = "copy_clipboard", .kind = .string },
    .{ .name = "exited_sessions_limit", .kind = .integer },
    // `q` in the SESSION menu ends the session even when other terminals are
    // attached; set this to keep the older detach-first behaviour instead.
    .{ .name = "quit_detach_when_shared", .kind = .boolean },
    // `zeg web --serve` bind defaults. `web_bind_*` is canonical;
    // `web_gateway_*` (earlier zeg naming) remains as an alias.
    .{ .name = "web_bind_ip", .kind = .string },
    .{ .name = "web_bind_port", .kind = .integer },
    .{ .name = "web_gateway_ip", .kind = .string },
    .{ .name = "web_gateway_port", .kind = .integer },
    // Advertised base URL (public address behind nginx/frp). See
    // `utils/web_url.zig` for accepted forms.
    .{ .name = "web_public_url", .kind = .string },
    .{ .name = "web_gateway_public_url", .kind = .string },
    .{ .name = "web_host", .kind = .string },
    // P1 signed portal auth (see docs/frp-security.md).
    .{ .name = "web_auth_key_file", .kind = .string },
    .{ .name = "web_auth_require_signed", .kind = .boolean },
    .{ .name = "web_auth_trusted_proxy_cidrs", .kind = .string },
    // Per-account live-terminal cap written by `zeg web --login`.
    .{ .name = "web_max_connections", .kind = .integer },
    .{ .name = "web_gateway_max_connections", .kind = .integer },
};

fn optionKind(name: []const u8) ?OptionKind {
    for (option_specs) |spec| {
        if (std.mem.eql(u8, name, spec.name)) return spec.kind;
    }
    return null;
}

/// Top-level nodes that are sections rather than options. `themes` and
/// `plugins` are validated separately and do not reach here; `load_plugins`,
/// `env`, `ui` and `web_client` are not implemented and therefore rejected.
fn isSectionNode(name: []const u8) bool {
    return std.mem.eql(u8, name, "keybinds");
}

/// Validate a whole config document: KDL syntax, known top-level nodes,
/// option value types, theme colors and plugin entries. `keybinds` are left to
/// the lenient runtime parser (it skips actions it does not implement yet, so
/// a strict pass would reject valid zeg configs).
///
/// On failure a hint naming the offending node is written to stderr.
/// Caller owns nothing; `source` is read only.
pub fn validateConfigSource(allocator: std.mem.Allocator, source: []const u8) ValidationError!void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const nodes = kdl.parse(a, source) catch {
        logging.log(.warn, "config", "KDL syntax error", .{});
        return error.KdlParseError;
    };

    for (nodes) |node| {
        if (std.mem.eql(u8, node.name, "themes")) {
            try validateThemes(node);
        } else if (std.mem.eql(u8, node.name, "plugins")) {
            try validatePlugins(node);
        } else if (isSectionNode(node.name)) {
            continue;
        } else if (optionKind(node.name)) |kind| {
            try validateOptionValue(node, kind);
        } else {
            logging.log(.warn, "config", "unknown top-level node '{s}'", .{node.name});
            return error.UnknownConfigNode;
        }
    }
}

fn validateOptionValue(node: kdl.KdlNode, kind: OptionKind) ValidationError!void {
    if (node.children.len > 0) {
        logging.log(.warn, "config", "option '{s}' must not have child nodes", .{node.name});
        return error.InvalidOptionValue;
    }
    if (node.arguments.len == 0) {
        logging.log(.warn, "config", "option '{s}' is missing a value", .{node.name});
        return error.InvalidOptionValue;
    }
    const value = node.arguments[0];
    const ok = switch (kind) {
        .boolean => value == .boolean,
        .integer => value == .integer,
        .string => value == .string,
    };
    if (!ok) {
        logging.log(.warn, "config", "option '{s}' has the wrong value type", .{node.name});
        return error.InvalidOptionValue;
    }
    if (std.mem.eql(u8, node.name, "exited_sessions_limit")) {
        const n = value.integer;
        if (n < 0 or n > @as(i64, @intCast(sessions.MAX_EXITED_SESSIONS_LIMIT))) {
            logging.log(.warn, "config", "option '{s}' must be between 0 and {d}", .{ node.name, sessions.MAX_EXITED_SESSIONS_LIMIT });
            return error.InvalidOptionValue;
        }
    }
    if (std.mem.eql(u8, node.name, "web_bind_port") or
        std.mem.eql(u8, node.name, "web_gateway_port"))
    {
        const n = value.integer;
        if (n < 1 or n > 65535) {
            logging.log(.warn, "config", "option '{s}' must be between 1 and 65535", .{node.name});
            return error.InvalidOptionValue;
        }
    }
    if (std.mem.eql(u8, node.name, "web_auth_key_file") and value.string.len == 0) {
        logging.log(.warn, "config", "option '{s}' must not be empty", .{node.name});
        return error.InvalidOptionValue;
    }
    if (std.mem.eql(u8, node.name, "web_public_url") or
        std.mem.eql(u8, node.name, "web_gateway_public_url") or
        std.mem.eql(u8, node.name, "web_host"))
    {
        // Accept host[:port] or http(s)/ws(s) base URL; reject empty/garbage
        // early so a typo does not silently produce broken URLs.
        const normalized = web_url.normalizeBase(std.heap.page_allocator, value.string) catch {
            logging.log(.warn, "config", "option '{s}' is not a valid host or URL", .{node.name});
            return error.InvalidOptionValue;
        };
        std.heap.page_allocator.free(normalized);
    }
}

fn validateThemes(node: kdl.KdlNode) ValidationError!void {
    for (node.children) |theme_node| {
        for (theme_node.children) |color_node| {
            try validateThemeColor(theme_node.name, color_node);
        }
    }
}

fn validateThemeColor(theme_name: []const u8, node: kdl.KdlNode) ValidationError!void {
    // Colors may be grouped into sub-sections (e.g. `text_unselected { base ... }`).
    if (node.children.len > 0) {
        for (node.children) |child| try validateThemeColor(theme_name, child);
        return;
    }
    if (!isValidColorArgs(node.arguments)) {
        logging.log(.warn, "config", "theme '{s}': invalid color for '{s}'", .{ theme_name, node.name });
        return error.InvalidThemeColor;
    }
}

/// A color is valid if it is a single integer (ANSI index), an `#RRGGBB`
/// string, or three RGB integers — matching zeg's palette format.
fn isValidColorArgs(args: []const kdl.KdlValue) bool {
    if (args.len == 3) {
        for (args[0..3]) |arg| {
            if (arg != .integer) return false;
        }
        return true;
    }
    if (args.len == 1) {
        return switch (args[0]) {
            .integer => true,
            // `#RGB` or `#RRGGBB`
            .string => |s| s.len > 0 and s[0] == '#' and (s.len == 4 or s.len == 7),
            else => false,
        };
    }
    return false;
}

fn validatePlugins(node: kdl.KdlNode) ValidationError!void {
    for (node.children) |plugin_node| {
        var has_location = false;
        for (plugin_node.properties) |prop| {
            if (std.mem.eql(u8, prop.name, "location") or std.mem.eql(u8, prop.name, "path")) {
                has_location = true;
            }
        }
        if (plugin_node.arguments.len > 0 and plugin_node.arguments[0] == .string) {
            has_location = true;
        }
        if (!has_location) {
            logging.log(.warn, "config", "plugin '{s}' is missing a location", .{plugin_node.name});
            return error.InvalidPluginEntry;
        }
    }
}

// ---------------------------------------------------------------------------
// KDL config parsing helpers
// ---------------------------------------------------------------------------

/// Parse a `keybinds { ... }` section: mode nodes with `keys [...] { Action; }` children.
///
/// `explicit` accumulates every (mode, key) the config mentions, including
/// `Unbind` entries, so later passes can tell "config touched this key" from
/// "nobody bound it".
fn parseKeybindsNode(
    allocator: std.mem.Allocator,
    kb: *keybinds.Keybinds,
    mode_nodes: []const kdl.KdlNode,
    merge_opts: KeybindMergeOptions,
    explicit: ?*keybinds.Keybinds.ExplicitKeys,
) void {
    for (mode_nodes) |mode_node| {
        const mode = inputModeFromString(mode_node.name) orelse continue;
        for (mode_node.children) |keys_node| {
            if (!std.mem.eql(u8, keys_node.name, "keys") and !std.mem.eql(u8, keys_node.name, "bind")) continue;
            if (keys_node.arguments.len == 0) continue;
            const key_str = switch (keys_node.arguments[0]) {
                .string => |s| s,
                else => continue,
            };
            const key = keybinds.Keybinds.keyFromString(key_str);
            if (explicit) |ex| {
                const gop = ex.getOrPut(mode) catch null;
                if (gop) |entry| {
                    if (!entry.found_existing) {
                        entry.value_ptr.* = std.AutoHashMap(keybinds.KeyWithModifier, void).init(allocator);
                    }
                    entry.value_ptr.put(key, {}) catch {};
                }
            }
            for (keys_node.children) |action_node| {
                // zeg extension: `Unbind;` removes the built-in binding for
                // this key so the pane application can receive it again
                // (e.g. Ctrl+v / ^V for quoted-insert).
                if (std.mem.eql(u8, action_node.name, "Unbind")) {
                    kb.removeBinding(allocator, mode, key);
                    continue;
                }
                const action = actionFromNode(kb.actionAllocator(), &action_node) orelse continue;
                if (merge_opts.drop_legacy_detach_bindings and action == .detach and
                    (std.meta.eql(key, keybinds.Keybinds.keyFromString("Ctrl d")) or
                        std.meta.eql(key, keybinds.Keybinds.keyFromString("Ctrl e")) or
                        std.meta.eql(key, keybinds.Keybinds.keyFromString("Ctrl x"))))
                {
                    continue;
                }
                kb.addBinding(allocator, mode, key, action);
            }
        }
    }
}

/// Map a CamelCase action name + args to an Action.
fn actionFromNode(allocator: std.mem.Allocator, node: *const kdl.KdlNode) ?keybinds.Action {
    const name = node.name;

    // Simple void actions (no payload)
    if (std.mem.eql(u8, name, "Quit")) return .quit;
    if (std.mem.eql(u8, name, "CloseFocus")) return .close_focus;
    if (std.mem.eql(u8, name, "SwitchFocus")) return .switch_focus;
    if (std.mem.eql(u8, name, "FocusNextPane")) return .focus_next_pane;
    if (std.mem.eql(u8, name, "FocusPreviousPane")) return .focus_previous_pane;
    if (std.mem.eql(u8, name, "FocusNextInStack")) return .focus_next_in_stack;
    if (std.mem.eql(u8, name, "FocusPreviousInStack")) return .focus_previous_in_stack;
    if (std.mem.eql(u8, name, "MovePaneBackwards")) return .move_pane_backwards;
    if (std.mem.eql(u8, name, "ToggleFocusFullscreen")) return .toggle_focus_fullscreen;
    if (std.mem.eql(u8, name, "TogglePaneFrames")) return .toggle_pane_frames;
    if (std.mem.eql(u8, name, "ToggleActiveSyncTab")) return .toggle_active_sync_tab;
    if (std.mem.eql(u8, name, "ToggleFloatingPanes")) return .toggle_floating_panes;
    if (std.mem.eql(u8, name, "ScrollUp")) return .scroll_up;
    if (std.mem.eql(u8, name, "ScrollDown")) return .scroll_down;
    if (std.mem.eql(u8, name, "ScrollToTop")) return .scroll_to_top;
    if (std.mem.eql(u8, name, "ScrollToBottom")) return .scroll_to_bottom;
    if (std.mem.eql(u8, name, "PageScrollUp")) return .page_scroll_up;
    if (std.mem.eql(u8, name, "PageScrollDown")) return .page_scroll_down;
    if (std.mem.eql(u8, name, "HalfPageScrollUp")) return .half_page_scroll_up;
    if (std.mem.eql(u8, name, "HalfPageScrollDown")) return .half_page_scroll_down;
    if (std.mem.eql(u8, name, "ClearScreen")) return .clear_screen;
    if (std.mem.eql(u8, name, "Copy")) return .copy;
    // `Paste` without an argument pastes zeg's in-memory clipboard (Ctrl+v).
    // zellij's `Paste "text"` form always carries chars and is only used by the
    // CLI/plugin IPC path, never by keybindings.
    if (std.mem.eql(u8, name, "Paste") and node.arguments.len == 0) return .paste_clipboard;
    if (std.mem.eql(u8, name, "PasteClipboard")) return .paste_clipboard;
    if (std.mem.eql(u8, name, "Confirm")) return .confirm;
    if (std.mem.eql(u8, name, "Deny")) return .deny;
    if (std.mem.eql(u8, name, "Detach")) return .detach;
    if (std.mem.eql(u8, name, "GoToNextTab")) return .go_to_next_tab;
    if (std.mem.eql(u8, name, "GoToPreviousTab")) return .go_to_previous_tab;
    if (std.mem.eql(u8, name, "CloseTab")) return .close_tab;
    if (std.mem.eql(u8, name, "ToggleTab")) return .toggle_tab;
    if (std.mem.eql(u8, name, "DumpScreen")) return keybinds.Action{ .dump_screen = .{ .file_path = null, .include_scrollback = false, .pane_id = null, .ansi = false } };
    if (std.mem.eql(u8, name, "DumpLayout")) return .dump_layout;
    if (std.mem.eql(u8, name, "ToggleMouseMode")) return .toggle_mouse_mode;
    // Expand one side of the first status-bar line for a few seconds (the
    // built-in `Ctrl +` / `Alt +` bindings use these).
    if (std.mem.eql(u8, name, "ExpandStatusMain")) return .expand_status_main;
    if (std.mem.eql(u8, name, "ExpandStatusHints")) return .expand_status_hints;
    if (std.mem.eql(u8, name, "CycleStatusMenu")) return .cycle_status_menu;
    if (std.mem.eql(u8, name, "Help") or std.mem.eql(u8, name, "ShowHelp")) return .help;
    if (std.mem.eql(u8, name, "Escape")) return .escape;
    // Apply a built-in UI theme by its picker number (1-9); the default
    // Ctrl+1..9 shortcuts use the same mapping.
    if (std.mem.eql(u8, name, "SetUiTheme")) {
        const num: ?usize = if (node.arguments.len > 0) switch (node.arguments[0]) {
            .string => |s| std.fmt.parseInt(usize, s, 10) catch null,
            .integer => |n| if (n >= 1 and n <= 9) @intCast(n) else null,
            else => null,
        } else null;
        const n = num orelse return null;
        if (n < 1 or n > 9) return null;
        return keybinds.Action{ .set_ui_theme = .{ .index = n - 1 } };
    }
    if (std.mem.eql(u8, name, "PreviousSwapLayout")) return .previous_swap_layout;
    if (std.mem.eql(u8, name, "NextSwapLayout")) return .next_swap_layout;
    if (std.mem.eql(u8, name, "TogglePaneEmbedOrFloating")) return .toggle_pane_embed_or_floating;
    if (std.mem.eql(u8, name, "TogglePanePinned")) return .toggle_pane_pinned;
    if (std.mem.eql(u8, name, "ToggleGroupMarking")) return .toggle_group_marking;
    if (std.mem.eql(u8, name, "TogglePaneInGroup")) return .toggle_pane_in_group;
    if (std.mem.eql(u8, name, "QueryTabNames")) return .query_tab_names;
    if (std.mem.eql(u8, name, "ListClients")) return .list_clients;
    if (std.mem.eql(u8, name, "ListPanes")) return keybinds.Action{ .list_panes = .{ .show_tab = false, .show_command = false, .show_state = false, .show_geometry = false, .show_all = false, .output_json = false } };
    if (std.mem.eql(u8, name, "ListTabs")) return keybinds.Action{ .list_tabs = .{ .show_state = false, .show_dimensions = false, .show_panes = false, .show_layout = false, .show_all = false, .output_json = false } };
    if (std.mem.eql(u8, name, "UndoRenamePane")) return .undo_rename_pane;
    // Export the focused pane's content to a file (prompt in the status bar).
    if (std.mem.eql(u8, name, "ExportPane")) return .start_pane_export;
    // Show/focus/hide the built-in file-tree explorer pane (Ctrl+e).
    if (std.mem.eql(u8, name, "ToggleExplorer")) return .toggle_explorer;
    if (std.mem.eql(u8, name, "UndoRenameTab")) return .undo_rename_tab;
    if (std.mem.eql(u8, name, "RenameBackspace")) return .rename_backspace;
    if (std.mem.eql(u8, name, "BreakPane")) return .break_pane;
    if (std.mem.eql(u8, name, "BreakPaneRight")) return .break_pane_right;
    if (std.mem.eql(u8, name, "BreakPaneLeft")) return .break_pane_left;
    if (std.mem.eql(u8, name, "CopyModeMoveDown")) return .copy_mode_move_down;
    if (std.mem.eql(u8, name, "CopyModeMoveUp")) return .copy_mode_move_up;
    if (std.mem.eql(u8, name, "CopyModeMoveLeft")) return .copy_mode_move_left;
    if (std.mem.eql(u8, name, "CopyModeMoveRight")) return .copy_mode_move_right;
    if (std.mem.eql(u8, name, "CopyModeToggleSelect")) return .copy_mode_toggle_select;
    if (std.mem.eql(u8, name, "CopyModeYank")) return .copy_mode_yank;

    // SwitchToMode <mode>
    if (std.mem.eql(u8, name, "SwitchToMode")) {
        const mode = if (node.arguments.len > 0) switch (node.arguments[0]) {
            .string => |s| inputModeFromString(s),
            else => null,
        } else null;
        return keybinds.Action{ .switch_to_mode = .{ .input_mode = mode orelse .normal } };
    }

    // MoveFocus <direction>
    if (std.mem.eql(u8, name, "MoveFocus")) {
        return keybinds.Action{ .move_focus = .{ .direction = directionFromNode(node) orelse return null } };
    }
    if (std.mem.eql(u8, name, "MoveFocusOrTab")) {
        return keybinds.Action{ .move_focus_or_tab = .{ .direction = directionFromNode(node) orelse return null } };
    }
    if (std.mem.eql(u8, name, "MovePane")) {
        return keybinds.Action{ .move_pane = .{ .direction = directionFromNode(node) } };
    }
    if (std.mem.eql(u8, name, "MoveTab")) {
        return keybinds.Action{ .move_tab = .{ .direction = directionFromNode(node) orelse return null } };
    }

    // Resize <direction>
    if (std.mem.eql(u8, name, "Resize")) {
        var resize: data.Resize = .increase;
        var direction: ?data.Direction = null;

        if (node.arguments.len > 0) {
            if (node.arguments[0] == .string) {
                const arg = node.arguments[0].string;
                // Combined format: "Increase Left" / "Decrease Left"
                if (std.mem.startsWith(u8, arg, "Decrease ")) {
                    resize = .decrease;
                    direction = directionEnumFromString(arg["Decrease ".len..]);
                } else if (std.mem.startsWith(u8, arg, "Increase ")) {
                    resize = .increase;
                    direction = directionEnumFromString(arg["Increase ".len..]);
                } else if (std.mem.eql(u8, arg, "decrease")) {
                    resize = .decrease;
                } else if (std.mem.eql(u8, arg, "increase")) {
                    resize = .increase;
                } else {
                    // Bare direction: "Left", "Right", etc.
                    direction = directionEnumFromString(arg);
                }
            }
        } else if (getStringProp(node, "direction")) |d| {
            direction = directionEnumFromString(d);
        }

        return keybinds.Action{ .resize = .{ .resize = resize, .direction = direction } };
    }

    // NewPane [direction: <dir>]
    if (std.mem.eql(u8, name, "NewPane")) {
        const direction = getStringProp(node, "direction") orelse
            (if (node.arguments.len > 0) argAsString(node.arguments[0]) else null);
        return keybinds.Action{ .new_pane = .{
            .direction = if (direction) |d| directionEnumFromString(d) else null,
            .pane_name = null,
            .start_suppressed = false,
        } };
    }
    if (std.mem.eql(u8, name, "NewTiledPane")) {
        const direction = getStringProp(node, "direction");
        return keybinds.Action{ .new_tiled_pane = .{
            .direction = if (direction) |d| directionEnumFromString(d) else null,
            .command = null,
            .pane_name = null,
            .near_current_pane = false,
            .borderless = null,
            .tab_id = null,
        } };
    }
    if (std.mem.eql(u8, name, "NewFloatingPane")) {
        return keybinds.Action{ .new_floating_pane = .{
            .command = null,
            .pane_name = null,
            .coordinates = null,
            .near_current_pane = false,
            .tab_id = null,
        } };
    }

    // NewTab [name: <name>]
    if (std.mem.eql(u8, name, "NewTab")) {
        const cmd = getStringProp(node, "cwd");
        return keybinds.Action{ .new_tab = .{
            .tiled_layout = null,
            .floating_layouts = &.{},
            .swap_tiled_layouts = null,
            .swap_floating_layouts = null,
            .tab_name = getStringProp(node, "name"),
            .should_change_focus_to_new_tab = true,
            .cwd = if (cmd) |c| allocator.dupe(u8, c) catch null else null,
            .initial_panes = null,
            .first_pane_unblock_condition = null,
        } };
    }

    // GoToTab <index>
    if (std.mem.eql(u8, name, "GoToTab")) {
        const idx = if (node.arguments.len > 0) switch (node.arguments[0]) {
            .integer => |n| @as(u32, @intCast(n)),
            else => return null,
        } else return null;
        return keybinds.Action{ .go_to_tab = .{ .index = idx } };
    }

    // Write [char: <text>]
    if (std.mem.eql(u8, name, "Write")) {
        const bytes = getStringProp(node, "char") orelse
            getStringProp(node, "chars") orelse
            (if (node.arguments.len > 0) argAsString(node.arguments[0]) else null);
        return keybinds.Action{ .write = .{
            .key_with_modifier = null,
            .bytes = if (bytes) |b| allocator.dupe(u8, b) catch &.{} else &.{},
            .is_kitty_keyboard_protocol = false,
        } };
    }

    // WriteChars <text>
    if (std.mem.eql(u8, name, "WriteChars")) {
        const chars = if (node.arguments.len > 0) argAsString(node.arguments[0]) else null;
        return keybinds.Action{ .write_chars = .{
            .chars = if (chars) |c| allocator.dupe(u8, c) catch &.{} else &.{},
        } };
    }

    // TabNameInput / PaneNameInput / SearchInput <text>
    if (std.mem.eql(u8, name, "TabNameInput")) {
        const input = if (node.arguments.len > 0) argAsString(node.arguments[0]) else "";
        return keybinds.Action{ .tab_name_input = .{ .input = allocator.dupe(u8, input orelse "") catch &.{} } };
    }
    if (std.mem.eql(u8, name, "PaneNameInput")) {
        const input = if (node.arguments.len > 0) argAsString(node.arguments[0]) else "";
        return keybinds.Action{ .pane_name_input = .{ .input = allocator.dupe(u8, input orelse "") catch &.{} } };
    }
    if (std.mem.eql(u8, name, "SearchInput")) {
        const input = if (node.arguments.len > 0) argAsString(node.arguments[0]) else "";
        return keybinds.Action{ .search_input = .{ .input = allocator.dupe(u8, input orelse "") catch &.{} } };
    }

    // SearchToggleOption <CaseSensitivity|WholeWord|Regex>
    if (std.mem.eql(u8, name, "SearchToggleOption")) {
        const opt_str = if (node.arguments.len > 0) argAsString(node.arguments[0]) else "";
        const option: actions_mod.SearchOption = if (std.mem.eql(u8, opt_str orelse "", "CaseSensitivity"))
            .case_sensitivity
        else if (std.mem.eql(u8, opt_str orelse "", "WholeWord"))
            .whole_word
        else
            .regex;
        return keybinds.Action{ .search_toggle_option = .{ .option = option } };
    }

    // Search <direction>
    if (std.mem.eql(u8, name, "Search")) {
        const dir_str = if (node.arguments.len > 0) argAsString(node.arguments[0]) else "down";
        const dir: actions_mod.SearchDirection = if (std.mem.eql(u8, dir_str orelse "down", "up")) .up else .down;
        return keybinds.Action{ .search = .{ .direction = dir } };
    }

    // LaunchOrFocusPlugin / LaunchPlugin
    if (std.mem.eql(u8, name, "LaunchOrFocusPlugin")) {
        const plugin_str = getStringProp(node, "path") orelse
            (if (node.arguments.len > 0) argAsString(node.arguments[0]) else null);
        if (plugin_str == null) return null;
        const plugin_path = allocator.dupe(u8, plugin_str.?) catch return null;
        return keybinds.Action{ .launch_or_focus_plugin = .{
            .plugin = .{ .alias = .{
                .name = plugin_path,
                .configuration = null,
                .initial_cwd = null,
                .run_plugin = null,
            } },
            .should_float = getBoolProp(node, "floating", false),
            .move_to_focused_tab = getBoolProp(node, "move_to_focused_tab", true),
            .should_open_in_place = false,
            .close_replaced_pane = false,
            .skip_cache = false,
            .tab_id = null,
        } };
    }

    // Run <command>
    if (std.mem.eql(u8, name, "Run")) {
        const cmd = if (node.arguments.len > 0) argAsString(node.arguments[0]) else return null;
        if (cmd == null) return null;
        return keybinds.Action{ .run = .{
            .command = .{ .command = allocator.dupe(u8, cmd.?) catch return null },
            .near_current_pane = false,
        } };
    }

    // EditFile
    if (std.mem.eql(u8, name, "EditFile")) {
        const path_str = if (node.arguments.len > 0) argAsString(node.arguments[0]) else return null;
        if (path_str == null) return null;
        return keybinds.Action{ .edit_file = .{
            .payload = .{
                .path = allocator.dupe(u8, path_str.?) catch return null,
                .line_number = null,
                .cwd = null,
                .originating_plugin = null,
            },
            .direction = null,
            .floating = false,
            .in_place = false,
            .start_suppressed = false,
            .coordinates = null,
            .near_current_pane = false,
            .close_replaced_pane = false,
            .tab_id = null,
        } };
    }

    // Unknown action — return null (will be silently skipped)
    return null;
}

/// Get a string property from a KDL node.
fn getStringProp(node: *const kdl.KdlNode, name: []const u8) ?[]const u8 {
    for (node.properties) |prop| {
        if (std.mem.eql(u8, prop.name, name)) {
            switch (prop.value) {
                .string => |s| return s,
                else => {},
            }
        }
    }
    return null;
}

/// Get a boolean property from a KDL node with default.
fn getBoolProp(node: *const kdl.KdlNode, name: []const u8, default: bool) bool {
    for (node.properties) |prop| {
        if (std.mem.eql(u8, prop.name, name)) {
            switch (prop.value) {
                .boolean => |b| return b,
                .string => |s| {
                    if (std.mem.eql(u8, s, "true")) return true;
                    if (std.mem.eql(u8, s, "false")) return false;
                },
                else => {},
            }
        }
    }
    return default;
}

/// Extract a string value from a KdlValue argument.
fn argAsString(val: kdl.KdlValue) ?[]const u8 {
    return switch (val) {
        .string => |s| s,
        else => null,
    };
}

/// Parse a Direction from a KDL node's first argument or "direction" property.
fn directionFromNode(node: *const kdl.KdlNode) ?data.Direction {
    const s = getStringProp(node, "direction") orelse
        (if (node.arguments.len > 0) argAsString(node.arguments[0]) else null) orelse
        return null;
    return directionEnumFromString(s);
}

fn directionEnumFromString(s: []const u8) ?data.Direction {
    if (std.mem.eql(u8, s, "left") or std.mem.eql(u8, s, "Left")) return .left;
    if (std.mem.eql(u8, s, "right") or std.mem.eql(u8, s, "Right")) return .right;
    if (std.mem.eql(u8, s, "up") or std.mem.eql(u8, s, "Up")) return .up;
    if (std.mem.eql(u8, s, "down") or std.mem.eql(u8, s, "Down")) return .down;
    if (std.mem.eql(u8, s, "stacked") or std.mem.eql(u8, s, "Stacked")) return .stacked;
    return null;
}

/// Map a KDL mode name string to InputMode.
fn inputModeFromString(s: []const u8) ?data.InputMode {
    if (std.mem.eql(u8, s, "normal")) return .normal;
    if (std.mem.eql(u8, s, "locked")) return .locked;
    if (std.mem.eql(u8, s, "resize")) return .resize;
    if (std.mem.eql(u8, s, "pane")) return .pane;
    if (std.mem.eql(u8, s, "tab")) return .tab;
    if (std.mem.eql(u8, s, "move")) return .move;
    if (std.mem.eql(u8, s, "scroll")) return .scroll;
    if (std.mem.eql(u8, s, "search")) return .search;
    if (std.mem.eql(u8, s, "enter_search") or std.mem.eql(u8, s, "entersearch")) return .enter_search;
    if (std.mem.eql(u8, s, "rename_tab") or std.mem.eql(u8, s, "renametab")) return .rename_tab;
    if (std.mem.eql(u8, s, "rename_pane") or std.mem.eql(u8, s, "renamepane")) return .rename_pane;
    if (std.mem.eql(u8, s, "session")) return .session;
    if (std.mem.eql(u8, s, "tmux")) return .tmux;
    if (std.mem.eql(u8, s, "prompt")) return .prompt;
    if (std.mem.eql(u8, s, "copy")) return .copy;
    if (std.mem.eql(u8, s, "theme")) return .theme;
    return null;
}

test "zeg utils input config Config 默认构造" {
    const allocator = std.testing.allocator;
    var cfg = Config.init(allocator);
    defer cfg.deinit();
    try std.testing.expectEqual(@as(usize, 0), cfg.themes.count());
    try std.testing.expectEqual(@as(usize, 0), cfg.plugins.count());
}

test "zeg utils input config KdlError 构造" {
    const err = KdlError{ .error_message = "test error" };
    try std.testing.expectEqualStrings("test error", err.error_message);
}

test "zeg utils input config validateConfigSource 合法配置" {
    const src =
        \\pane_frames true
        \\quit_detach_when_shared true
        \\theme "catppuccin-mocha"
        \\default_shell "/bin/zsh"
        \\keybinds {
        \\    normal {
        \\        bind "Ctrl q" { Quit; }
        \\    }
        \\}
        \\themes {
        \\    custom {
        \\        fg 60 56 54
        \\        bg "#282828"
        \\        text_unselected {
        \\            base 204 202 194
        \\            background 0
        \\        }
        \\    }
        \\}
        \\plugins {
        \\    tab-bar location="zeg:tab-bar"
        \\}
    ;
    try validateConfigSource(std.testing.allocator, src);
}

test "zeg utils input config validateConfigSource 内置默认配置合法" {
    // The shipped default config is a copy of what the user gets on first run,
    // so it must always pass validation.
    try validateConfigSource(std.testing.allocator, @embedFile("../assets/config/default.kdl"));
}

test "zeg utils input config validateConfigSource 未知顶级节点" {
    try std.testing.expectError(
        error.UnknownConfigNode,
        validateConfigSource(std.testing.allocator, "not_an_option true"),
    );
}

test "zeg utils input config validateConfigSource 未知选项" {
    // `pane_frames` is known; a typo is not. Unsupported zeg options are
    // rejected too (no longer silently accepted).
    try std.testing.expectError(
        error.UnknownConfigNode,
        validateConfigSource(std.testing.allocator, "pane_framess true"),
    );
    try std.testing.expectError(
        error.UnknownConfigNode,
        validateConfigSource(std.testing.allocator, "simplified_ui true"),
    );
    try std.testing.expectError(
        error.UnknownConfigNode,
        validateConfigSource(std.testing.allocator, "default_layout \"compact\""),
    );
}

test "zeg utils input config validateConfigSource 选项类型错误" {
    try std.testing.expectError(
        error.InvalidOptionValue,
        validateConfigSource(std.testing.allocator, "pane_frames \"yes\""),
    );
    try std.testing.expectError(
        error.InvalidOptionValue,
        validateConfigSource(std.testing.allocator, "default_shell true"),
    );
    try std.testing.expectError(
        error.InvalidOptionValue,
        validateConfigSource(std.testing.allocator, "theme"),
    );
}

test "zeg utils input config validateConfigSource 主题颜色错误" {
    const src =
        \\themes {
        \\    bad {
        \\        fg not-a-color
        \\    }
        \\}
    ;
    try std.testing.expectError(
        error.InvalidThemeColor,
        validateConfigSource(std.testing.allocator, src),
    );
}

test "zeg utils input config validateConfigSource 插件缺少位置" {
    const src =
        \\plugins {
        \\    tab-bar
        \\}
    ;
    try std.testing.expectError(
        error.InvalidPluginEntry,
        validateConfigSource(std.testing.allocator, src),
    );
}

test "zeg utils input config loadRuntimeConfig 解析选项/主题/插件别名" {
    const src =
        \\default_shell "/bin/zsh"
        \\default_cwd "/tmp"
        \\pane_frames false
        \\default_mode "locked"
        \\theme "mytheme"
        \\themes {
        \\    mytheme {
        \\        fg 200 200 200
        \\        orange 214 93 14
        \\    }
        \\}
        \\plugins {
        \\    my-plugin location="file:/tmp/p.wasm"
        \\    tab-bar location="zeg:tab-bar"
        \\}
    ;
    var rt = loadRuntimeConfig(std.testing.allocator, src);
    defer rt.deinit();
    try std.testing.expectEqualStrings("/bin/zsh", rt.default_shell.?);
    try std.testing.expectEqualStrings("/tmp", rt.default_cwd.?);
    try std.testing.expect(rt.pane_frames.? == false);
    try std.testing.expect(rt.default_mode.? == .locked);
    try std.testing.expect(rt.theme != null);
    try std.testing.expectEqualStrings("file:/tmp/p.wasm", rt.pluginAlias("my-plugin").?);
    try std.testing.expectEqualStrings("zeg:tab-bar", rt.pluginAlias("tab-bar").?);
}

test "zeg utils input config loadRuntimeConfig copy_command/copy_on_select" {
    const src =
        \\copy_command "pbcopy"
        \\copy_on_select false
        \\copy_clipboard "primary"
    ;
    var rt = loadRuntimeConfig(std.testing.allocator, src);
    defer rt.deinit();
    try std.testing.expectEqualStrings("pbcopy", rt.copy_command.?);
    try std.testing.expect(rt.copy_on_select.? == false);
    try std.testing.expect(rt.copy_clipboard_primary);
}

test "zeg utils input config loadRuntimeConfig quit_detach_when_shared" {
    // Default: a quit is taken literally, no detach-first attempt.
    var rt_default = loadRuntimeConfig(std.testing.allocator, "pane_frames true");
    defer rt_default.deinit();
    try std.testing.expect(!rt_default.quit_detach_when_shared);

    // Opt-in: restore detach-first for shared sessions.
    var rt_on = loadRuntimeConfig(std.testing.allocator, "quit_detach_when_shared true");
    defer rt_on.deinit();
    try std.testing.expect(rt_on.quit_detach_when_shared);

    // Explicit false stays false, and the key is a known option (not rejected).
    var rt_off = loadRuntimeConfig(std.testing.allocator, "quit_detach_when_shared false");
    defer rt_off.deinit();
    try std.testing.expect(!rt_off.quit_detach_when_shared);
    try std.testing.expect(optionKind("quit_detach_when_shared") != null);
}

test "zeg utils input config loadRuntimeConfig web bind IP/端口" {
    // canonical names
    var rt = loadRuntimeConfig(std.testing.allocator, "web_bind_ip \"0.0.0.0\"\nweb_bind_port 9000");
    defer rt.deinit();
    try std.testing.expectEqualStrings("0.0.0.0", rt.web_bind_ip.?);
    try std.testing.expectEqual(@as(u16, 9000), rt.web_bind_port.?);

    // earlier zeg aliases still work
    var rt2 = loadRuntimeConfig(std.testing.allocator, "web_gateway_ip \"10.0.0.1\"\nweb_gateway_port 8080");
    defer rt2.deinit();
    try std.testing.expectEqualStrings("10.0.0.1", rt2.web_bind_ip.?);
    try std.testing.expectEqual(@as(u16, 8080), rt2.web_bind_port.?);

    // out-of-range ports are ignored (runtime loader stays lenient)
    var rt4 = loadRuntimeConfig(std.testing.allocator, "web_bind_port 0");
    defer rt4.deinit();
    try std.testing.expect(rt4.web_bind_port == null);
}

test "zeg utils input config validateConfigSource web 端口范围" {
    try validateConfigSource(std.testing.allocator, "web_bind_ip \"127.0.0.1\"");
    try validateConfigSource(std.testing.allocator, "web_bind_port 2010");
    try validateConfigSource(std.testing.allocator, "web_gateway_port 65535");
    try std.testing.expectError(
        error.InvalidOptionValue,
        validateConfigSource(std.testing.allocator, "web_bind_port 0"),
    );
    try std.testing.expectError(
        error.InvalidOptionValue,
        validateConfigSource(std.testing.allocator, "web_gateway_port 70000"),
    );
}

test "zeg utils input config web_auth_key_file 与签名开关" {
    var rt = loadRuntimeConfig(std.testing.allocator,
        \\web_auth_key_file "/tmp/gateway-auth.key"
        \\web_auth_require_signed true
        \\web_auth_trusted_proxy_cidrs "127.0.0.1/32,10.42.0.0/16"
    );
    defer rt.deinit();
    try std.testing.expectEqualStrings("/tmp/gateway-auth.key", rt.web_auth_key_file.?);
    try std.testing.expectEqual(true, rt.web_auth_require_signed.?);
    try std.testing.expectEqualStrings("127.0.0.1/32,10.42.0.0/16", rt.web_auth_trusted_proxy_cidrs.?);

    try validateConfigSource(std.testing.allocator, "web_auth_require_signed false");
    try std.testing.expectError(
        error.InvalidOptionValue,
        validateConfigSource(std.testing.allocator, "web_auth_key_file \"\""),
    );
}

test "zeg utils input config web_public_url 与别名" {
    var rt = loadRuntimeConfig(std.testing.allocator, "web_public_url \"https://zeg.example.com\"");
    defer rt.deinit();
    try std.testing.expectEqualStrings("https://zeg.example.com", rt.web_public_url.?);

    var rt2 = loadRuntimeConfig(std.testing.allocator, "web_host \"example.com:8443\"");
    defer rt2.deinit();
    try std.testing.expectEqualStrings("example.com:8443", rt2.web_public_url.?);

    var rt3 = loadRuntimeConfig(std.testing.allocator, "web_gateway_public_url \"wss://example.com/zeg\"");
    defer rt3.deinit();
    try std.testing.expectEqualStrings("wss://example.com/zeg", rt3.web_public_url.?);
}

test "zeg utils input config validateConfigSource web_public_url" {
    try validateConfigSource(std.testing.allocator, "web_public_url \"https://zeg.example.com\"");
    try validateConfigSource(std.testing.allocator, "web_host \"127.0.0.1:2010\"");
    try std.testing.expectError(
        error.InvalidOptionValue,
        validateConfigSource(std.testing.allocator, "web_public_url \"ftp://example.com\""),
    );
    try std.testing.expectError(
        error.InvalidOptionValue,
        validateConfigSource(std.testing.allocator, "web_public_url \"\""),
    );
}

test "zeg utils input config loadRuntimeConfig mouse_mode" {
    var rt = loadRuntimeConfig(std.testing.allocator, "mouse_mode false");
    defer rt.deinit();
    try std.testing.expect(rt.mouse_mode.? == false);
}

test "zeg utils input config loadRuntimeConfig theme_dark/light 选择" {
    const src =
        \\theme_dark "dark-theme"
        \\theme_light "light-theme"
        \\themes {
        \\    dark-theme {
        \\        frame_selected {
        \\            base 255 0 0
        \\        }
        \\    }
        \\    light-theme {
        \\        frame_selected {
        \\            base 0 0 255
        \\        }
        \\    }
        \\}
    ;
    var rt = loadRuntimeConfig(std.testing.allocator, src);
    defer rt.deinit();
    try std.testing.expect(rt.theme_dark != null);
    try std.testing.expect(rt.theme_light != null);
    try std.testing.expect(rt.theme == null);
    try std.testing.expectEqual(@as(u8, 255), rt.themeForHue(.dark).?.frame_selected.base.rgb.r);
    try std.testing.expectEqual(@as(u8, 255), rt.themeForHue(.light).?.frame_selected.base.rgb.b);
}

test "zeg utils input config loadRuntimeConfig 从 theme_dir 加载主题文件" {
    const alloc = std.testing.allocator;
    const Cio = struct {
        extern "c" fn mkdir(path: [*:0]const u8, mode: u16) i32;
        extern "c" fn open(path: [*:0]const u8, flags: i32, ...) i32;
        extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
        extern "c" fn close(fd: i32) i32;
        extern "c" fn rmdir(path: [*:0]const u8) i32;
        extern "c" fn unlink(path: [*:0]const u8) i32;
    };
    var dir_buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, "/tmp/zeg-theme-dir-{d}", .{std.c.getpid()});
    const z_dir = try alloc.dupeSentinel(u8, dir, 0);
    defer alloc.free(z_dir);
    _ = Cio.mkdir(z_dir.ptr, 0o755);

    const path = try std.fmt.allocPrint(alloc, "{s}/t.kdl", .{dir});
    defer alloc.free(path);
    const z_path = try alloc.dupeSentinel(u8, path, 0);
    defer alloc.free(z_path);
    const fd = Cio.open(z_path.ptr, @bitCast(std.posix.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }), @as(u32, 0o644));
    try std.testing.expect(fd >= 0);
    const content = "themes {\n  filed { frame_selected { base 9 8 7 } }\n}\n";
    _ = Cio.write(fd, content.ptr, content.len);
    _ = Cio.close(fd);

    const src = try std.fmt.allocPrint(alloc, "theme \"filed\"\ntheme_dir \"{s}\"\n", .{dir});
    defer alloc.free(src);
    var rt = loadRuntimeConfig(alloc, src);
    defer rt.deinit();
    try std.testing.expect(rt.theme != null);
    try std.testing.expectEqual(@as(u8, 9), rt.theme.?.frame_selected.base.rgb.r);
    try std.testing.expectEqual(@as(u8, 7), rt.theme.?.frame_selected.base.rgb.b);

    _ = Cio.unlink(z_path.ptr);
    _ = Cio.rmdir(z_dir.ptr);
}

test "zeg utils input config loadRuntimeConfig 默认配置无选项" {
    var rt = loadRuntimeConfig(std.testing.allocator, @embedFile("../assets/config/default.kdl"));
    defer rt.deinit();
    // The shipped default config defines plugin aliases but no options.
    try std.testing.expect(rt.default_shell == null);
    try std.testing.expect(rt.pane_frames == null);
    try std.testing.expect(rt.pluginAlias("tab-bar") != null);
}

test "zeg utils input config validateConfigSource 非法输入不崩溃" {
    // The vendored KDL parser is lenient: it logs warnings for invalid tokens
    // instead of failing, so a syntactically broken document may still parse.
    // Validation must never crash or leak regardless of what comes back.
    _ = validateConfigSource(std.testing.allocator, "keybinds {") catch {};
    _ = validateConfigSource(std.testing.allocator, "simplified_ui \"\\x\"") catch {};
    _ = validateConfigSource(std.testing.allocator, "}") catch {};
}

test "zeg utils input config 解析模板中新增的动作" {
    // Actions used by the shipped default config that used to be silently
    // ignored (keybinds.zig provides them, but config overrides must parse).
    const allocator = std.testing.allocator;
    var kb = keybinds.Keybinds.init(allocator);
    defer kb.deinit();

    const kdl_str =
        \\keybinds {
        \\    tab {
        \\        bind "b" { BreakPane; }
        \\        bind "[" { BreakPaneLeft; }
        \\        bind "]" { BreakPaneRight; }
        \\    }
        \\    copy {
        \\        bind "j" { CopyModeMoveDown; }
        \\        bind "y" { CopyModeYank; }
        \\        bind "v" { CopyModeToggleSelect; }
        \\    }
        \\    entersearch {
        \\        bind "Backspace" { RenameBackspace; }
        \\    }
        \\    normal {
        \\        bind "Alt i" { MoveTab "Left"; }
        \\    }
        \\}
    ;
    try mergeKeybindsFromString(allocator, &kb, kdl_str);

    const K = keybinds.Keybinds.keyFromString;
    const tab_b = kb.getActionsForKeyInMode(.tab, K("b")).?;
    try std.testing.expect(tab_b.len == 1 and tab_b[0] == .break_pane);
    const tab_l = kb.getActionsForKeyInMode(.tab, K("[")).?;
    try std.testing.expect(tab_l.len == 1 and tab_l[0] == .break_pane_left);
    const tab_r = kb.getActionsForKeyInMode(.tab, K("]")).?;
    try std.testing.expect(tab_r.len == 1 and tab_r[0] == .break_pane_right);

    const copy_j = kb.getActionsForKeyInMode(.copy, K("j")).?;
    try std.testing.expect(copy_j.len == 1 and copy_j[0] == .copy_mode_move_down);
    const copy_y = kb.getActionsForKeyInMode(.copy, K("y")).?;
    try std.testing.expect(copy_y.len == 1 and copy_y[0] == .copy_mode_yank);
    const copy_v = kb.getActionsForKeyInMode(.copy, K("v")).?;
    try std.testing.expect(copy_v.len == 1 and copy_v[0] == .copy_mode_toggle_select);

    const enter_bs = kb.getActionsForKeyInMode(.enter_search, K("Backspace")).?;
    try std.testing.expect(enter_bs.len == 1 and enter_bs[0] == .rename_backspace);

    const move_tab = kb.getActionsForKeyInMode(.normal, K("Alt i")).?;
    try std.testing.expect(move_tab.len == 1 and move_tab[0] == .move_tab);
    try std.testing.expect(move_tab[0].move_tab.direction == .left);
}

test "zeg utils input config ToggleExplorer 解析为新动作" {
    const allocator = std.testing.allocator;
    const src =
        \\keybinds {
        \\    normal {
        \\        bind "Ctrl e" { ToggleExplorer; }
        \\        bind "F2" { ToggleExplorer; }
        \\    }
        \\}
    ;
    var kb = keybinds.Keybinds.init(allocator);
    defer kb.deinit();
    try mergeKeybindsFromString(allocator, &kb, src);

    const K = keybinds.Keybinds.keyFromString;
    for ([_]keybinds.KeyWithModifier{ K("Ctrl e"), K("F2") }) |key| {
        const acts = kb.getActionsForKeyInMode(.normal, key) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(usize, 1), acts.len);
        try std.testing.expect(acts[0] == .toggle_explorer);
    }
}

test "zeg utils input config SetUiTheme 解析为按编号切换主题" {
    const allocator = std.testing.allocator;
    const src =
        \\keybinds {
        \\    normal {
        \\        bind "Alt 1" { SetUiTheme "1"; }
        \\        bind "Alt 9" { SetUiTheme 9; }
        \\        bind "Alt 0" { SetUiTheme "0"; }
        \\        bind "Alt x" { SetUiTheme "Crimson"; }
        \\    }
        \\}
    ;
    var kb = keybinds.Keybinds.init(allocator);
    defer kb.deinit();
    try mergeKeybindsFromString(allocator, &kb, src);

    const K = keybinds.Keybinds.keyFromString;
    const first = kb.getActionsForKeyInMode(.normal, K("Alt 1")) orelse return error.TestUnexpectedResult;
    try std.testing.expect(first.len == 1 and first[0] == .set_ui_theme);
    try std.testing.expectEqual(@as(usize, 0), first[0].set_ui_theme.index);

    // Numeric KDL values are accepted too (1-based, like the picker).
    const last = kb.getActionsForKeyInMode(.normal, K("Alt 9")) orelse return error.TestUnexpectedResult;
    try std.testing.expect(last.len == 1 and last[0] == .set_ui_theme);
    try std.testing.expectEqual(@as(usize, 8), last[0].set_ui_theme.index);

    // Out-of-range numbers and theme names are rejected instead of clamping.
    try std.testing.expect(kb.getActionsForKeyInMode(.normal, K("Alt 0")) == null);
    try std.testing.expect(kb.getActionsForKeyInMode(.normal, K("Alt x")) == null);
}

test "zeg utils input config 旧版 Ctrl d/Ctrl e/Ctrl x Detach 默认配置迁移" {
    const allocator = std.testing.allocator;
    const src =
        \\keybinds {
        \\    normal {
        \\        bind "Ctrl d" { Detach; }
        \\        bind "Ctrl e" { Detach; }
        \\        bind "Ctrl x" { Detach; }
        \\    }
        \\}
    ;
    const K = keybinds.Keybinds.keyFromString;

    // Default config path: the old auto-generated Ctrl+D / Ctrl+E / Ctrl+X
    // Detach bindings are ignored.
    var migrated = keybinds.Keybinds.init(allocator);
    defer migrated.deinit();
    try mergeKeybindsFromStringWithOptions(allocator, &migrated, src, .{
        .drop_legacy_detach_bindings = true,
    });
    try std.testing.expect(migrated.getActionsForKeyInMode(.normal, K("Ctrl d")) == null);
    try std.testing.expect(migrated.getActionsForKeyInMode(.normal, K("Ctrl e")) == null);
    try std.testing.expect(migrated.getActionsForKeyInMode(.normal, K("Ctrl x")) == null);

    // Explicit config files keep whatever the user wrote.
    var explicit = keybinds.Keybinds.init(allocator);
    defer explicit.deinit();
    try mergeKeybindsFromString(allocator, &explicit, src);
    const ctrl_d = explicit.getActionsForKeyInMode(.normal, K("Ctrl d")) orelse return error.TestUnexpectedResult;
    try std.testing.expect(ctrl_d.len == 1 and ctrl_d[0] == .detach);
    const ctrl_e = explicit.getActionsForKeyInMode(.normal, K("Ctrl e")) orelse return error.TestUnexpectedResult;
    try std.testing.expect(ctrl_e.len == 1 and ctrl_e[0] == .detach);
    const ctrl_x = explicit.getActionsForKeyInMode(.normal, K("Ctrl x")) orelse return error.TestUnexpectedResult;
    try std.testing.expect(ctrl_x.len == 1 and ctrl_x[0] == .detach);
}

test "zeg utils input config Paste 无参数解析为内存剪贴板粘贴" {
    const allocator = std.testing.allocator;
    const src =
        \\keybinds {
        \\    normal {
        \\        bind "Ctrl v" { Paste; }
        \\        bind "Alt v" { PasteClipboard; }
        \\    }
        \\}
    ;
    const K = keybinds.Keybinds.keyFromString;

    var kb = keybinds.Keybinds.init(allocator);
    defer kb.deinit();
    try mergeKeybindsFromString(allocator, &kb, src);

    const ctrl_v = kb.getActionsForKeyInMode(.normal, K("Ctrl v")) orelse return error.TestUnexpectedResult;
    try std.testing.expect(ctrl_v.len == 1 and ctrl_v[0] == .paste_clipboard);
    const alt_v = kb.getActionsForKeyInMode(.normal, K("Alt v")) orelse return error.TestUnexpectedResult;
    try std.testing.expect(alt_v.len == 1 and alt_v[0] == .paste_clipboard);
}

test "zeg utils input config 配置 Alt c Copy 自动配对 Alt v Paste" {
    const allocator = std.testing.allocator;
    const K = keybinds.Keybinds.keyFromString;

    var kb = keybinds.Keybinds.init(allocator);
    defer kb.deinit();
    kb.populateDefaults(allocator);

    try mergeKeybindsFromString(allocator, &kb,
        \\keybinds {
        \\    normal {
        \\        bind "Alt c" { Copy; }
        \\    }
        \\}
    );

    const alt_c = kb.getActionsForKeyInMode(.normal, K("Alt c")) orelse return error.TestUnexpectedResult;
    try std.testing.expect(alt_c.len == 1 and alt_c[0] == .copy);

    // Alt v comes along as the matching paste key …
    const alt_v = kb.getActionsForKeyInMode(.normal, K("Alt v")) orelse return error.TestUnexpectedResult;
    try std.testing.expect(alt_v.len == 1 and alt_v[0] == .paste_clipboard);

    // … while Alt p keeps its FocusNextPane default.
    const alt_p = kb.getActionsForKeyInMode(.normal, K("Alt p")) orelse return error.TestUnexpectedResult;
    try std.testing.expect(alt_p.len == 1 and alt_p[0] == .focus_next_pane);
}

test "zeg utils input config 显式 Alt v 配置不被 Copy 自动配对覆盖" {
    const allocator = std.testing.allocator;
    const K = keybinds.Keybinds.keyFromString;

    var kb = keybinds.Keybinds.init(allocator);
    defer kb.deinit();
    kb.populateDefaults(allocator);

    // The pane application needs the raw Alt+v, so the user unbinds it and
    // binds Copy elsewhere (still expecting the auto pairing to be skipped).
    try mergeKeybindsFromString(allocator, &kb,
        \\keybinds {
        \\    normal {
        \\        bind "Alt c" { Copy; }
        \\        bind "Alt v" { Unbind; }
        \\    }
        \\}
    );

    try std.testing.expect(kb.getActionsForKeyInMode(.normal, K("Alt v")) == null);
}

test "zeg utils input config Unbind 移除内置绑定" {
    const allocator = std.testing.allocator;
    const K = keybinds.Keybinds.keyFromString;

    var kb = keybinds.Keybinds.init(allocator);
    defer kb.deinit();
    kb.populateDefaults(allocator);
    try std.testing.expect(kb.getActionsForKeyInMode(.normal, K("Ctrl v")) != null);

    try mergeKeybindsFromString(allocator, &kb, "keybinds { normal { bind \"Ctrl v\" { Unbind; } } }");
    try std.testing.expect(kb.getActionsForKeyInMode(.normal, K("Ctrl v")) == null);
    // Other keys are untouched.
    try std.testing.expect(kb.getActionsForKeyInMode(.normal, K("Ctrl e")) != null);
}

test "zeg utils input config exited_sessions_limit 解析并限制在 0-99" {
    const a = std.testing.allocator;

    var rt = loadRuntimeConfig(a, "exited_sessions_limit 5");
    defer rt.deinit();
    try std.testing.expectEqual(@as(usize, 5), rt.exited_sessions_limit);

    var high = loadRuntimeConfig(a, "exited_sessions_limit 200");
    defer high.deinit();
    try std.testing.expectEqual(sessions.MAX_EXITED_SESSIONS_LIMIT, high.exited_sessions_limit);

    var low = loadRuntimeConfig(a, "exited_sessions_limit -2");
    defer low.deinit();
    try std.testing.expectEqual(@as(usize, 0), low.exited_sessions_limit);

    // Wrong value type keeps the default.
    var wrong = loadRuntimeConfig(a, "exited_sessions_limit \"10\"");
    defer wrong.deinit();
    try std.testing.expectEqual(sessions.DEFAULT_EXITED_SESSIONS_LIMIT, wrong.exited_sessions_limit);
}

test "zeg utils input config validateConfigSource exited_sessions_limit 范围" {
    const a = std.testing.allocator;
    try validateConfigSource(a, "exited_sessions_limit 0");
    try validateConfigSource(a, "exited_sessions_limit 10");
    try validateConfigSource(a, "exited_sessions_limit 99");
    try std.testing.expectError(
        error.InvalidOptionValue,
        validateConfigSource(a, "exited_sessions_limit 100"),
    );
    try std.testing.expectError(
        error.InvalidOptionValue,
        validateConfigSource(a, "exited_sessions_limit -1"),
    );
    try std.testing.expectError(
        error.InvalidOptionValue,
        validateConfigSource(a, "exited_sessions_limit \"10\""),
    );
}
