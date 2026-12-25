const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const server_root = @import("server");
const client_root = @import("client");
const utils = @import("utils");
const file_tree = @import("file_tree");

const cli_posix = @import("cli_posix.zig");
const cli_types = @import("cli_types.zig");
const DEFAULT_SOCKET = cli_types.DEFAULT_SOCKET;
const DEFAULT_WEB_GATEWAY_PORT = cli_types.DEFAULT_WEB_GATEWAY_PORT;
const cli_output = @import("cli_output.zig");
const cli_runtime = @import("cli_runtime.zig");
const help_mod = @import("help.zig");
const web_cli = @import("web_cli.zig");
const session_cli = @import("session_cli.zig");
const C = cli_posix.C;
const AF_INET = cli_posix.AF_INET;
const SOCK_STREAM = cli_posix.SOCK_STREAM;
const SIGTERM = cli_posix.SIGTERM;
const SIGKILL = cli_posix.SIGKILL;
const CliSubArgs = cli_types.CliSubArgs;
const CliOptions = cli_types.CliOptions;
const formatDuration = cli_output.formatDuration;
const stdoutPrint = cli_output.stdoutPrint;
const HELP_HEADING = help_mod.HELP_HEADING;
const HELP_OPTION = help_mod.HELP_OPTION;
const HELP_PLACEHOLDER = help_mod.HELP_PLACEHOLDER;
const HELP_RESET = help_mod.HELP_RESET;
const colorizeHelpAlloc = help_mod.colorizeHelpAlloc;
const canonicalCommand = help_mod.canonicalCommand;
const isKnownCommand = help_mod.isKnownCommand;
const printCommandHelp = help_mod.printCommandHelp;
const printHelp = help_mod.printHelp;
const canConnectToServer = cli_runtime.canConnectToServer;
const spawnServer = cli_runtime.spawnServer;
const daemonize = cli_runtime.daemonize;
const LiveWebSession = web_cli.LiveWebSession;
const readWebToken = web_cli.readWebToken;
const cmdListWebTokens = web_cli.cmdListWebTokens;
const runUpload = web_cli.runUpload;
const runWebSessionChannel = web_cli.runWebSessionChannel;
const cmdCreateWebToken = web_cli.cmdCreateWebToken;
const cmdRevokeWebToken = web_cli.cmdRevokeWebToken;
const cmdRevokeAllWebTokens = web_cli.cmdRevokeAllWebTokens;
const parseWebPort = web_cli.parseWebPort;
const resolveWebGatewayDefaults = web_cli.resolveWebGatewayDefaults;
const resolveConfigPath = web_cli.resolveConfigPath;
const checkSecretFileMode = web_cli.checkSecretFileMode;
const isLoopbackBind = web_cli.isLoopbackBind;
const heartbeatBody = web_cli.heartbeatBody;
const cmdlineHasArg = web_cli.cmdlineHasArg;
const cmdlineFrpcConfig = web_cli.cmdlineFrpcConfig;
const envFrpDirAlloc = web_cli.envFrpDirAlloc;
const runWebLogout = web_cli.runWebLogout;
const DesiredFrp = web_cli.DesiredFrp;
const HeartbeatReply = web_cli.HeartbeatReply;
const frpSignature = web_cli.frpSignature;
const tunnelConnected = web_cli.tunnelConnected;
const localBase = web_cli.localBase;
const heartbeat = web_cli.heartbeat;
const runWebLogin = web_cli.runWebLogin;
const runWebInstall = web_cli.runWebInstall;
const SessionStatus = session_cli.SessionStatus;
const querySessionStatus = session_cli.querySessionStatus;
const LiveSession = session_cli.LiveSession;
const decideBareAction = session_cli.decideBareAction;
const listLiveSessions = session_cli.listLiveSessions;
const liveSessionNewerFirst = session_cli.liveSessionNewerFirst;
const movePickerSelection = session_cli.movePickerSelection;
const ActionSession = session_cli.ActionSession;
const actionSessionNewerFirst = session_cli.actionSessionNewerFirst;
const promptSessionAction = session_cli.promptSessionAction;
const chooseBareSession = session_cli.chooseBareSession;
const killOneServer = session_cli.killOneServer;
const sendNamedKillSession = session_cli.sendNamedKillSession;

/// Allocator for the host process.
///
/// `zeg` is the *native* host that loads/embeds a WASM interpreter (`wasmz`)
/// for plugins; the host itself is not compiled to WASM, so the natural choice
/// is libc's `c_allocator`. The target is still checked explicitly so that a
/// future wasm/freestanding build cannot silently use the wrong backend:
///
///   - libc (`macOS`, `Linux`, `wasm32-wasi`, ...): `c_allocator`
///   - freestanding WASM: `std.heap.wasm_allocator`
///   - anything else: `page_allocator`
///
/// This matters most for `DebugAllocator`, whose *default* backing allocator is
/// `std.heap.page_allocator` — on WASM that means one `memory.grow`-backed
/// allocation per request plus the debug metadata, which is neither fast nor
/// what the environment expects. `DebugAllocator` below therefore always sets
/// `.backing_allocator` explicitly, and Release builds use this allocator
/// directly.
const host_allocator: std.mem.Allocator = if (builtin.link_libc)
    std.heap.c_allocator
else if (builtin.target.cpu.arch.isWasm())
    std.heap.wasm_allocator
else
    std.heap.page_allocator;

const VERSION = utils.consts.VERSION;

/// Terminal termios struct matching the target libc layout. glibc's
/// `struct termios` uses `c_cc[NCCS=32]` while the Linux kernel uses 19;
/// `std.posix.termios` models the kernel layout and would overflow when passed
/// to libc tcgetattr/tcsetattr, crashing optimized builds.
fn sessionNameFromSocket(socket_path: []const u8) []const u8 {
    const base = std.fs.path.basename(socket_path);
    return if (std.mem.endsWith(u8, base, ".sock")) base[0 .. base.len - ".sock".len] else base;
}

// ---------------------------------------------------------------------------
// Layout resolution (`-l/--layout`)
// ---------------------------------------------------------------------------

const LayoutResolveError = error{ LayoutNotFound, OutOfMemory };

const LayoutFs = struct {
    extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
    extern "c" fn realpath(path: [*:0]const u8, resolved: [*]u8) ?[*:0]u8;

    /// Canonicalize `path` if it exists and is readable; returns owned memory.
    fn canonical(allocator: std.mem.Allocator, path: []const u8) ?[]u8 {
        const z = allocator.dupeSentinel(u8, path, 0) catch return null;
        defer allocator.free(z);
        if (access(z.ptr, 4) != 0) return null; // R_OK
        var buf: [4096]u8 = undefined;
        if (realpath(z.ptr, &buf)) |rp| {
            return allocator.dupe(u8, std.mem.span(rp)) catch null;
        }
        return allocator.dupe(u8, path) catch null;
    }
};

/// Where a `-l/--layout` value resolved to.
const LayoutSource = union(enum) {
    /// Built-in default layout (no KDL): a single full-area shell.
    default,
    /// Built-in preset name (static string from the presets table).
    builtin: []const u8,
    /// Resolved absolute `.kdl` path (owned memory).
    file: []u8,
};

/// Resolve `-l/--layout`.
///
/// - `default` selects the built-in single-pane layout.
/// - Plain names matching a built-in preset (`ide`, `quad`, ...) select it.
/// - Values containing `/` or ending in `.kdl` are always treated as files.
/// - Otherwise the value is looked up as `<dir>/layouts/<value>[.kdl]`, first
///   in `--config-dir`, then in the default config directory.
fn resolveLayoutSource(
    allocator: std.mem.Allocator,
    spec: []const u8,
    config_dir: ?[]const u8,
) LayoutResolveError!LayoutSource {
    if (spec.len == 0) return LayoutResolveError.LayoutNotFound;
    if (std.ascii.eqlIgnoreCase(spec, "default")) return .default;

    const looks_like_file = std.mem.indexOfScalar(u8, spec, '/') != null or
        std.mem.endsWith(u8, spec, ".kdl");
    if (!looks_like_file) {
        if (utils.layout_presets.find(spec)) |preset| {
            return .{ .builtin = preset.name };
        }
    }

    if (LayoutFs.canonical(allocator, spec)) |p| return .{ .file = p };

    if (config_dir) |dir| {
        if (try layoutFromDir(allocator, dir, spec)) |p| return .{ .file = p };
    }
    if (utils.home.findDefaultConfigDir(allocator)) |dir| {
        defer allocator.free(dir);
        if (try layoutFromDir(allocator, dir, spec)) |p| return .{ .file = p };
    }
    return LayoutResolveError.LayoutNotFound;
}

/// Try `<dir>/layouts/<spec>` and (unless it already has the extension)
/// `<dir>/layouts/<spec>.kdl`. Returns an owned absolute path or null.
fn layoutFromDir(
    allocator: std.mem.Allocator,
    dir: []const u8,
    spec: []const u8,
) LayoutResolveError!?[]u8 {
    var candidates: [2]?[]u8 = .{ null, null };
    defer {
        for (candidates) |c| {
            if (c) |p| allocator.free(p);
        }
    }
    candidates[0] = std.fmt.allocPrint(allocator, "{s}/layouts/{s}", .{ dir, spec }) catch
        return LayoutResolveError.OutOfMemory;
    if (!std.mem.endsWith(u8, spec, ".kdl")) {
        candidates[1] = std.fmt.allocPrint(allocator, "{s}/layouts/{s}.kdl", .{ dir, spec }) catch
            return LayoutResolveError.OutOfMemory;
    }
    for (candidates) |c| {
        const path = c orelse continue;
        if (LayoutFs.canonical(allocator, path)) |p| return p;
    }
    return null;
}


/// Read the `mouse_mode` option for the client's host terminal (default true).
/// `--clean` ignores the user config.
fn resolveMouseMode(allocator: std.mem.Allocator, opts: CliOptions) bool {
    if (opts.clean) return true;
    const path = resolveConfigPath(allocator, opts) orelse return true;
    defer allocator.free(path);
    var rt = utils.input.config.loadRuntimeConfigFromPath(allocator, path) orelse return true;
    defer rt.deinit();
    return rt.mouse_mode orelse true;
}



/// Return the client's current working directory (or null when unavailable).
fn currentDirAlloc(allocator: std.mem.Allocator) ?[]const u8 {
    const Cwd = struct {
        extern "c" fn getcwd(buf: [*]u8, size: usize) ?[*:0]u8;
    };
    var buf: [4096]u8 = undefined;
    const p = Cwd.getcwd(&buf, buf.len) orelse return null;
    return allocator.dupe(u8, std.mem.span(p)) catch null;
}

/// Parse a `--direction` value into the IPC direction enum.
fn parseIpcDirection(value: ?[]const u8) !?utils.ipc.common.Direction {
    const v = value orelse return null;
    if (std.mem.eql(u8, v, "left")) return .left;
    if (std.mem.eql(u8, v, "right")) return .right;
    if (std.mem.eql(u8, v, "up")) return .up;
    if (std.mem.eql(u8, v, "down")) return .down;
    return error.InvalidDirection;
}

/// Parse a floating-pane coordinate: a bare integer (`1`) or a percentage
/// string (`10%`).
fn parseFloatingCoordinate(value: []const u8) !utils.ipc.common.FloatingCoordinate {
    if (std.mem.endsWith(u8, value, "%")) {
        const pct = try std.fmt.parseFloat(f32, value[0 .. value.len - 1]);
        if (pct < 0) return error.InvalidCoordinate;
        return .{ .percent = pct };
    }
    const n = try std.fmt.parseInt(u32, value, 10);
    return .{ .fixed = n };
}

/// Parse a boolean CLI value (`true`/`false`, `1`/`0`, `yes`/`no`).
fn parseBoolValue(v: []const u8) ?bool {
    if (std.mem.eql(u8, v, "true") or std.mem.eql(u8, v, "1") or
        std.mem.eql(u8, v, "yes") or std.mem.eql(u8, v, "on")) return true;
    if (std.mem.eql(u8, v, "false") or std.mem.eql(u8, v, "0") or
        std.mem.eql(u8, v, "no") or std.mem.eql(u8, v, "off")) return false;
    return null;
}

/// Normalize a runtime option key (`copy-clipboard` → `copy_clipboard`).
fn normalizeRuntimeOptionKey(buf: []u8, key: []const u8) ?[]const u8 {
    if (key.len == 0 or key.len > buf.len) return null;
    for (key, 0..) |c, i| buf[i] = if (c == '-') '_' else c;
    return buf[0..key.len];
}

/// Validate/canonicalize a value for `zeg options`.
fn canonicalRuntimeOptionValue(key: []const u8, value: []const u8) ![]const u8 {
    const bool_keys = [_][]const u8{ "mouse_mode", "pane_frames", "copy_on_select" };
    for (bool_keys) |k| {
        if (std.mem.eql(u8, key, k)) {
            const b = parseBoolValue(value) orelse return error.InvalidOptionValue;
            return if (b) "true" else "false";
        }
    }
    if (std.mem.eql(u8, key, "copy_clipboard")) {
        if (std.mem.eql(u8, value, "system") or std.mem.eql(u8, value, "primary")) return value;
        return error.InvalidOptionValue;
    }
    if (std.mem.eql(u8, key, "theme")) {
        if (server_root.ui.components.themes.indexOfName(value) == null) return error.InvalidOptionValue;
        return value;
    }
    if (std.mem.eql(u8, key, "copy_command")) {
        // Empty string clears the external command and restores the
        // platform default (macOS: pbcopy).
        return value;
    }
    if (std.mem.eql(u8, key, "default_shell") or std.mem.eql(u8, key, "default_cwd")) {
        if (value.len == 0) return error.InvalidOptionValue;
        return value;
    }
    return error.UnsupportedOption;
}

/// Print the runtime options supported by `zeg options`, including the
/// available built-in theme names.
fn printSupportedRuntimeOptions() void {
    stdoutPrint("Supported runtime options (temporary; never written to config.kdl):\n", .{});
    stdoutPrint("  theme <name>          built-in UI theme\n", .{});
    stdoutPrint("  mouse_mode BOOL       enable/disable mouse reporting\n", .{});
    stdoutPrint("  pane_frames BOOL      show/hide pane frames\n", .{});
    stdoutPrint("  copy_on_select BOOL   copy mouse selection on release (default true)\n", .{});
    stdoutPrint("  copy_clipboard MODE   system|primary\n", .{});
    stdoutPrint("  copy_command CMD      external clipboard command (empty: default)\n", .{});
    stdoutPrint("  default_shell SHELL   shell for new panes\n", .{});
    stdoutPrint("  default_cwd DIR       cwd for new panes\n", .{});
    stdoutPrint("  (BOOL: true|false|1|0|yes|no|on|off)\n", .{});
    stdoutPrint("Built-in themes: ", .{});
    const themes = server_root.ui.components.themes.builtin;
    for (themes, 0..) |t, i| {
        stdoutPrint("{s}{s}", .{ if (i == 0) "" else ", ", t.name });
    }
    stdoutPrint("\n", .{});
}

/// Small `--flag[=value] value` helper used by the run/edit parsers.
const FlagValue = struct {
    args: []const []const u8,
    i: *usize,
    inline_val: ?[]const u8,

    /// Return the flag value, consuming the next token when the value was not
    /// given inline (`--flag=value`).
    fn take(self: FlagValue) ?[]const u8 {
        if (self.inline_val) |v| return v;
        if (self.i.* + 1 < self.args.len) {
            self.i.* += 1;
            return self.args[self.i.*];
        }
        return null;
    }
};

/// Parse the pane flags shared by `zeg run` and `zeg edit`
/// (placement, coordinates, blocking and tab targeting).
///
/// Flags are recognized until the first positional argument (the command for
/// `run`, the file for `edit`) or an explicit `--`; everything after that is
/// appended to `positional` verbatim.
fn parsePaneFlags(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    cargs: *CliSubArgs,
    positional: *std.ArrayList([]const u8),
    for_edit: bool,
) !void {
    var i: usize = 0;
    var rest_are_positional = false;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!rest_are_positional and std.mem.eql(u8, arg, "--")) {
            rest_are_positional = true;
            continue;
        }
        if (rest_are_positional or !std.mem.startsWith(u8, arg, "-") or std.mem.eql(u8, arg, "-")) {
            positional.append(allocator, arg) catch {};
            // For `run`/`edit` the first positional ends flag parsing: the
            // remaining tokens belong to the command / are extra args.
            rest_are_positional = true;
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, arg, '=');
        const name = if (eq) |e| arg[0..e] else arg;
        const inline_val: ?[]const u8 = if (eq) |e| arg[e + 1 ..] else null;
        const val = FlagValue{ .args = args, .i = &i, .inline_val = inline_val };

        if (std.mem.eql(u8, name, "--direction") or std.mem.eql(u8, name, "-d")) {
            cargs.direction = val.take() orelse {
                std.debug.print("zeg: {s} requires a value (left|right|up|down)\n", .{name});
                return error.MissingFlagValue;
            };
        } else if (std.mem.eql(u8, name, "--cwd")) {
            cargs.cwd = val.take() orelse {
                std.debug.print("zeg: {s} requires a directory\n", .{name});
                return error.MissingFlagValue;
            };
        } else if (std.mem.eql(u8, name, "--floating") or std.mem.eql(u8, name, "-f")) {
            cargs.floating = true;
        } else if (std.mem.eql(u8, name, "--in-place") or std.mem.eql(u8, name, "-i")) {
            cargs.in_place = true;
        } else if (std.mem.eql(u8, name, "--close-replaced-pane")) {
            cargs.close_replaced_pane = true;
        } else if (std.mem.eql(u8, name, "--name") or std.mem.eql(u8, name, "-n")) {
            if (for_edit) {
                // `zeg edit` derives the title from the editor program and
                // file name (zeg's `edit` action has no --name either).
                std.debug.print("zeg edit: unknown option: {s}\n", .{name});
                return error.UnknownOption;
            }
            cargs.name = val.take() orelse {
                std.debug.print("zeg: {s} requires a pane name\n", .{name});
                return error.MissingFlagValue;
            };
        } else if (std.mem.eql(u8, name, "--line-number") or std.mem.eql(u8, name, "-l")) {
            if (!for_edit) {
                std.debug.print("zeg run: unknown option: {s}\n", .{name});
                return error.UnknownOption;
            }
            const v = val.take() orelse {
                std.debug.print("zeg: --line-number requires a number\n", .{});
                return error.MissingFlagValue;
            };
            cargs.line_number = std.fmt.parseInt(usize, v, 10) catch {
                std.debug.print("zeg edit: invalid --line-number '{s}'\n", .{v});
                return error.InvalidLineNumber;
            };
        } else if (std.mem.eql(u8, name, "--close-on-exit") or std.mem.eql(u8, name, "-c")) {
            if (for_edit) {
                std.debug.print("zeg edit: unknown option: {s}\n", .{name});
                return error.UnknownOption;
            }
            cargs.close_on_exit = true;
        } else if (std.mem.eql(u8, name, "--start-suspended") or std.mem.eql(u8, name, "-s")) {
            cargs.start_suspended = true;
        } else if (std.mem.eql(u8, name, "--blocking") or std.mem.eql(u8, name, "--block-until-closes")) {
            if (for_edit) {
                std.debug.print("zeg edit: unknown option: {s}\n", .{name});
                return error.UnknownOption;
            }
            cargs.block_until_closes = true;
        } else if (std.mem.eql(u8, name, "--block-until-exit-success")) {
            if (for_edit) {
                std.debug.print("zeg edit: unknown option: {s}\n", .{name});
                return error.UnknownOption;
            }
            cargs.block_until_exit_success = true;
        } else if (std.mem.eql(u8, name, "--block-until-exit-failure")) {
            if (for_edit) {
                std.debug.print("zeg edit: unknown option: {s}\n", .{name});
                return error.UnknownOption;
            }
            cargs.block_until_exit_failure = true;
        } else if (std.mem.eql(u8, name, "--block-until-exit")) {
            if (for_edit) {
                std.debug.print("zeg edit: unknown option: {s}\n", .{name});
                return error.UnknownOption;
            }
            cargs.block_until_exit = true;
        } else if (std.mem.eql(u8, name, "--near-current-pane")) {
            cargs.near_current_pane = true;
        } else if (std.mem.eql(u8, name, "--stacked")) {
            cargs.stacked = true;
        } else if (std.mem.eql(u8, name, "--target-role")) {
            if (!for_edit) {
                std.debug.print("zeg run: unknown option: {s}\n", .{name});
                return error.UnknownOption;
            }
            cargs.target_role = val.take() orelse {
                std.debug.print("zeg edit: {s} requires a role name\n", .{name});
                return error.MissingFlagValue;
            };
        } else if (std.mem.eql(u8, name, "--x") or std.mem.eql(u8, name, "-x")) {
            cargs.x = val.take();
        } else if (std.mem.eql(u8, name, "--y") or std.mem.eql(u8, name, "-y")) {
            cargs.y = val.take();
        } else if (std.mem.eql(u8, name, "--width")) {
            cargs.width = val.take();
        } else if (std.mem.eql(u8, name, "--height")) {
            cargs.height = val.take();
        } else if (std.mem.eql(u8, name, "--pinned")) {
            // `--pinned` alone means true; `--pinned false` is accepted too.
            if (inline_val) |v| {
                cargs.pinned_value = parseBoolValue(v) orelse true;
            } else if (i + 1 < args.len) {
                if (parseBoolValue(args[i + 1])) |b| {
                    cargs.pinned_value = b;
                    i += 1;
                } else cargs.pinned_value = true;
            } else cargs.pinned_value = true;
        } else if (std.mem.eql(u8, name, "--borderless") or std.mem.eql(u8, name, "-b")) {
            if (inline_val) |v| {
                cargs.borderless = parseBoolValue(v) orelse true;
            } else if (i + 1 < args.len) {
                if (parseBoolValue(args[i + 1])) |b| {
                    cargs.borderless = b;
                    i += 1;
                } else cargs.borderless = true;
            } else cargs.borderless = true;
        } else if (std.mem.eql(u8, name, "--tab-id")) {
            const v = val.take() orelse {
                std.debug.print("zeg: --tab-id requires a number\n", .{});
                return error.MissingFlagValue;
            };
            cargs.tab_id = std.fmt.parseInt(usize, v, 10) catch {
                std.debug.print("zeg: invalid --tab-id '{s}'\n", .{v});
                return error.InvalidTabId;
            };
        } else {
            std.debug.print("zeg: unknown option: {s}\n", .{name});
            std.debug.print("Try 'zeg help action' or 'zeg help run' for usage.\n", .{});
            return error.UnknownOption;
        }
    }
}

/// Parse `zeg run` arguments: shared pane flags plus the command (first
/// positional) and its arguments.
fn parseRunLikeArgs(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    cargs: *CliSubArgs,
    cmd_args: *std.ArrayList([]const u8),
) !void {
    try parsePaneFlags(allocator, args, cargs, cmd_args, false);
}

/// Does this positional argument look like a shared session URL (rather than
/// a session name)? Accepts http(s):// and ws(s):// only.
fn isRemoteUrlArg(arg: []const u8) bool {
    const prefixes = [_][]const u8{ "http://", "https://", "ws://", "wss://" };
    for (prefixes) |p| {
        if (arg.len > p.len and std.ascii.startsWithIgnoreCase(arg, p)) return true;
    }
    return false;
}

fn parseArgs(allocator: std.mem.Allocator, args_iter: *std.process.Args.Iterator) !CliOptions {
    var opts = CliOptions{};

    while (args_iter.next()) |arg| {
        // -- help/version short-circuit
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            opts.mode = .help;
            return opts;
        }
        if (std.mem.eql(u8, arg, "-V") or std.mem.eql(u8, arg, "--version")) {
            opts.mode = .version;
            return opts;
        }

        // -- global flags (work before or after subcommand) --
        if (std.mem.eql(u8, arg, "--socket")) {
            opts.socket_path = args_iter.next() orelse return error.MissingSocketPath;
            opts.socket_explicit = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "-d") or std.mem.eql(u8, arg, "--debug")) {
            opts.debug = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--no-daemon")) {
            opts.no_daemon = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--clean")) {
            opts.clean = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "--config")) {
            opts.config = args_iter.next() orelse return error.MissingConfigPath;
            continue;
        }
        if (std.mem.eql(u8, arg, "--config-dir")) {
            opts.config_dir = args_iter.next() orelse return error.MissingConfigDir;
            continue;
        }
        if (std.mem.eql(u8, arg, "--data-dir")) {
            opts.data_dir = args_iter.next() orelse return error.MissingDataDir;
            continue;
        }
        if (std.mem.eql(u8, arg, "-s") or std.mem.eql(u8, arg, "-n") or std.mem.eql(u8, arg, "--session")) {
            const name = args_iter.next() orelse return error.MissingSessionName;
            opts.session_name = name;
            // Don't set mode yet — follows arg determines whether this is
            // a standalone session attach or a session-targeted command.
            continue;
        }
        if (std.mem.eql(u8, arg, "-l") or std.mem.eql(u8, arg, "--layout")) {
            // Apply the layout to the content area of a session this command
            // creates.
            opts.layout = args_iter.next() orelse return error.MissingLayoutPath;
            continue;
        }
        // -- subcommands --
        if (std.mem.eql(u8, arg, "server") or std.mem.eql(u8, arg, "serve")) {
            opts.mode = .server;
            while (args_iter.next()) |sub| {
                if (std.mem.eql(u8, sub, "--no-daemon")) {
                    opts.no_daemon = true;
                } else if (std.mem.eql(u8, sub, "--socket")) {
                    opts.socket_path = args_iter.next() orelse return error.MissingSocketPath;
                    opts.socket_explicit = true;
                } else if (std.mem.eql(u8, sub, "-s") or std.mem.eql(u8, sub, "-n") or std.mem.eql(u8, sub, "--session")) {
                    // `zeg server -s NAME` targets <socket-dir>/<NAME>.sock.
                    opts.session_name = args_iter.next() orelse return error.MissingSessionName;
                } else if (std.mem.eql(u8, sub, "-l") or std.mem.eql(u8, sub, "--layout")) {
                    opts.layout = args_iter.next() orelse return error.MissingLayoutPath;
                }
            }
        } else if (std.mem.eql(u8, arg, "help") or std.mem.eql(u8, arg, "h")) {
            // `zeg help [SUBCOMMAND]` (alias: `zeg h`) — no argument prints
            // the general help.
            if (args_iter.next()) |cmd| {
                opts.mode = .{ .help_command = cmd };
            } else {
                opts.mode = .help;
            }
            return opts;
        } else if (std.mem.eql(u8, arg, "setup")) {
            var setup = utils.setup.Setup{};
            // Buffer the remaining sub-arguments so `--dump-plugins` can take an
            // optional DIR argument without needing iterator lookahead.
            var setup_args: std.ArrayList([]const u8) = .empty;
            defer setup_args.deinit(allocator);
            while (args_iter.next()) |sub| setup_args.append(allocator, sub) catch {};

            var i: usize = 0;
            while (i < setup_args.items.len) : (i += 1) {
                const sub_arg = setup_args.items[i];
                if (std.mem.eql(u8, sub_arg, "--dump-config")) {
                    setup.dump_config = true;
                } else if (std.mem.eql(u8, sub_arg, "--check")) {
                    setup.check = true;
                } else if (std.mem.eql(u8, sub_arg, "--clean")) {
                    setup.clean = true;
                } else if (std.mem.eql(u8, sub_arg, "--no-create")) {
                    setup.no_create = true;
                } else if (std.mem.eql(u8, sub_arg, "--dump-layout") or std.mem.eql(u8, sub_arg, "--dump-swap-layout")) {
                    // Layouts are no longer user-selectable (zeg always uses its
                    // single built-in default layout), so dumping them was removed.
                    std.debug.print("zeg: {s} was removed; zeg always uses its single default layout\n", .{sub_arg});
                    std.process.exit(2);
                } else if (std.mem.eql(u8, sub_arg, "--generate-completion")) {
                    if (i + 1 < setup_args.items.len) {
                        i += 1;
                        setup.generate_completion = setup_args.items[i];
                    }
                } else if (std.mem.eql(u8, sub_arg, "--generate-auto-start")) {
                    if (i + 1 < setup_args.items.len) {
                        i += 1;
                        setup.generate_auto_start = setup_args.items[i];
                    }
                } else if (std.mem.eql(u8, sub_arg, "--dump-plugins")) {
                    setup.dump_plugins = true;
                    // Optional DIR: consume the next token unless it is another flag.
                    if (i + 1 < setup_args.items.len and !std.mem.startsWith(u8, setup_args.items[i + 1], "-")) {
                        i += 1;
                        setup.dump_plugins_dir = setup_args.items[i];
                    }
                } else if (std.mem.startsWith(u8, sub_arg, "--dump-plugins=")) {
                    setup.dump_plugins = true;
                    setup.dump_plugins_dir = sub_arg["--dump-plugins=".len..];
                } else {
                    std.debug.print("zeg setup: unknown option: {s}\n", .{sub_arg});
                    std.debug.print("Try 'zeg --help' for usage.\n", .{});
                    return error.UnknownOption;
                }
            }
            if (setup.clean) {
                // `zeg setup --clean` launches a session with the built-in
                // defaults, ignoring the user config (mirrors zeg, where
                // --clean makes Config::try_from return default assets and the
                // command falls through to starting a client).
                opts.clean = true;
                opts.mode = .{ .client = .{ .session = "" } };
            } else {
                opts.mode = .{ .setup = setup };
            }
        } else if (std.mem.eql(u8, arg, "attach") or std.mem.eql(u8, arg, "a")) {
            var session: ?[]const u8 = null;
            var create = false;
            var remote_url: ?[]const u8 = null;
            var remote_token: ?[]const u8 = null;
            var ca_cert: ?[]const u8 = null;
            var insecure = false;
            var trust_remote = false;
            while (args_iter.next()) |sub| {
                if (std.mem.eql(u8, sub, "--socket")) {
                    opts.socket_path = args_iter.next() orelse return error.MissingSocketPath;
                    opts.socket_explicit = true;
                } else if (std.mem.eql(u8, sub, "--create") or std.mem.eql(u8, sub, "-c")) {
                    create = true;
                } else if (std.mem.eql(u8, sub, "--force-run-commands") or std.mem.eql(u8, sub, "--remember") or std.mem.eql(u8, sub, "--forget")) {
                    // accepted but not yet implemented
                } else if (std.mem.eql(u8, sub, "-l") or std.mem.eql(u8, sub, "--layout")) {
                    opts.layout = args_iter.next() orelse return error.MissingLayoutPath;
                } else if (std.mem.eql(u8, sub, "--index") or std.mem.eql(u8, sub, "-i")) {
                    _ = args_iter.next(); // skip index value
                } else if (std.mem.eql(u8, sub, "--background")) {
                    // accepted but not yet implemented
                } else if (std.mem.eql(u8, sub, "--insecure")) {
                    insecure = true;
                } else if (std.mem.eql(u8, sub, "--trust-remote") or std.mem.eql(u8, sub, "--no-filter")) {
                    trust_remote = true;
                } else if (std.mem.eql(u8, sub, "--url")) {
                    remote_url = args_iter.next() orelse return error.MissingUrl;
                } else if (std.mem.eql(u8, sub, "--token")) {
                    remote_token = args_iter.next() orelse return error.MissingToken;
                } else if (std.mem.eql(u8, sub, "--ca-cert")) {
                    ca_cert = args_iter.next() orelse return error.MissingCaCert;
                } else if (!std.mem.startsWith(u8, sub, "-")) {
                    if (isRemoteUrlArg(sub)) {
                        remote_url = sub;
                    } else {
                        session = sub;
                    }
                }
            }
            opts.mode = .{ .attach = .{
                .session = session,
                .create = create,
                .url = remote_url,
                .token = remote_token,
                .ca_cert = ca_cert,
                .insecure = insecure,
                .trust_remote = trust_remote,
            } };
        } else if (std.mem.eql(u8, arg, "list-sessions") or
            std.mem.eql(u8, arg, "ls") or std.mem.eql(u8, arg, "l"))
        {
            var ls = CliOptions.ListSessionsArgs{};
            while (args_iter.next()) |sub| {
                if (std.mem.eql(u8, sub, "--no-formatting") or std.mem.eql(u8, sub, "-n")) {
                    ls.no_formatting = true;
                } else if (std.mem.eql(u8, sub, "--short") or std.mem.eql(u8, sub, "-s")) {
                    ls.short = true;
                } else if (std.mem.eql(u8, sub, "--reverse") or std.mem.eql(u8, sub, "-r")) {
                    ls.reverse = true;
                }
            }
            opts.mode = .{ .list_sessions = ls };
        } else if (std.mem.eql(u8, arg, "kill-session") or std.mem.eql(u8, arg, "k")) {
            var target: ?[]const u8 = null;
            while (args_iter.next()) |sub| {
                if (std.mem.eql(u8, sub, "--socket")) {
                    opts.socket_path = args_iter.next() orelse return error.MissingSocketPath;
                    opts.socket_explicit = true;
                } else if (std.mem.eql(u8, sub, "-s") or std.mem.eql(u8, sub, "-n") or std.mem.eql(u8, sub, "--session")) {
                    opts.session_name = args_iter.next() orelse return error.MissingSessionName;
                } else if (std.mem.eql(u8, sub, "--")) {
                    // `--` ends option parsing: the next token is the name.
                    if (args_iter.next()) |name| target = name;
                } else if (!std.mem.startsWith(u8, sub, "-")) {
                    target = sub;
                }
            }
            if (target) |name| try requireValidSessionName(name);
            opts.mode = .{ .kill_session = target };
        } else if (std.mem.eql(u8, arg, "delete-session") or std.mem.eql(u8, arg, "d")) {
            var target: ?[]const u8 = null;
            var force = false;
            while (args_iter.next()) |sub| {
                if (std.mem.eql(u8, sub, "--force") or std.mem.eql(u8, sub, "-f")) {
                    force = true;
                } else if (std.mem.eql(u8, sub, "--socket")) {
                    opts.socket_path = args_iter.next() orelse return error.MissingSocketPath;
                    opts.socket_explicit = true;
                } else if (std.mem.eql(u8, sub, "-s") or std.mem.eql(u8, sub, "-n") or std.mem.eql(u8, sub, "--session")) {
                    opts.session_name = args_iter.next() orelse return error.MissingSessionName;
                } else if (std.mem.eql(u8, sub, "--")) {
                    if (args_iter.next()) |name| target = name;
                } else if (!std.mem.startsWith(u8, sub, "-")) {
                    target = sub;
                }
            }
            if (target) |name| try requireValidSessionName(name);
            opts.mode = .{ .delete_session = .{ .target = target, .force = force } };
        } else if (std.mem.eql(u8, arg, "kill-all-sessions") or std.mem.eql(u8, arg, "ka")) {
            var yes = false;
            while (args_iter.next()) |sub| {
                if (std.mem.eql(u8, sub, "--yes") or std.mem.eql(u8, sub, "-y")) {
                    yes = true;
                }
            }
            opts.mode = .{ .kill_all_sessions = yes };
        } else if (std.mem.eql(u8, arg, "delete-all-sessions") or std.mem.eql(u8, arg, "da")) {
            var yes = false;
            var force = false;
            while (args_iter.next()) |sub| {
                if (std.mem.eql(u8, sub, "--yes") or std.mem.eql(u8, sub, "-y")) {
                    yes = true;
                } else if (std.mem.eql(u8, sub, "--force") or std.mem.eql(u8, sub, "-f")) {
                    force = true;
                }
            }
            opts.mode = .{ .delete_all_sessions = .{ .yes = yes, .force = force } };
        } else if (std.mem.eql(u8, arg, "action") or std.mem.eql(u8, arg, "ac")) {
            var ca = CliOptions.CliActionOptions{};
            var aargs: std.ArrayList([]const u8) = .empty;
            while (args_iter.next()) |sub| aargs.append(allocator, sub) catch {};
            if (aargs.items.len > 0) ca.action = aargs.items[0];
            ca.args = aargs.toOwnedSlice(allocator) catch &.{};
            opts.mode = .{ .cli_action = ca };
        } else if (std.mem.eql(u8, arg, "run") or std.mem.eql(u8, arg, "r")) {
            var cargs = CliSubArgs{};
            var cmd_args: std.ArrayList([]const u8) = .empty;
            var rargs: std.ArrayList([]const u8) = .empty;
            defer rargs.deinit(allocator);
            while (args_iter.next()) |sub| rargs.append(allocator, sub) catch {};
            try parseRunLikeArgs(allocator, rargs.items, &cargs, &cmd_args);
            opts.mode = .{ .cli_run = .{
                .args = cargs,
                .command = if (cmd_args.items.len > 0) cmd_args.items[0] else "",
                .cmd_args = if (cmd_args.items.len > 1) try allocator.dupe([]const u8, cmd_args.items[1..]) else &.{},
            } };
            cmd_args.deinit(allocator);
        } else if (std.mem.eql(u8, arg, "edit") or std.mem.eql(u8, arg, "e")) {
            var cargs = CliSubArgs{};
            var eargs: std.ArrayList([]const u8) = .empty;
            defer eargs.deinit(allocator);
            while (args_iter.next()) |sub| eargs.append(allocator, sub) catch {};
            var positional: std.ArrayList([]const u8) = .empty;
            try parsePaneFlags(allocator, eargs.items, &cargs, &positional, true);
            defer positional.deinit(allocator);
            opts.mode = .{ .cli_edit = .{
                .args = cargs,
                .file = if (positional.items.len > 0) positional.items[0] else "",
            } };
        } else if (std.mem.eql(u8, arg, "file-tree") or std.mem.eql(u8, arg, "ft")) {
            var root: []const u8 = ".";
            var target_role: []const u8 = "editor";
            var no_quit = false;
            while (args_iter.next()) |sub| {
                if (std.mem.eql(u8, sub, "--root") or std.mem.eql(u8, sub, "-C")) {
                    root = args_iter.next() orelse {
                        std.debug.print("zeg file-tree: {s} requires a directory\n", .{sub});
                        return error.MissingFlagValue;
                    };
                } else if (std.mem.eql(u8, sub, "--target-role")) {
                    target_role = args_iter.next() orelse {
                        std.debug.print("zeg file-tree: --target-role requires a role name\n", .{});
                        return error.MissingFlagValue;
                    };
                } else if (std.mem.eql(u8, sub, "--no-quit")) {
                    no_quit = true;
                } else if (std.mem.eql(u8, sub, "-s") or
                    std.mem.eql(u8, sub, "-n") or
                    std.mem.eql(u8, sub, "--session") or
                    std.mem.eql(u8, sub, "--socket"))
                {
                    std.debug.print(
                        "zeg file-tree: cannot target a session ({s}); run it inside a zeg pane\n",
                        .{sub},
                    );
                    return error.FileTreeSessionTarget;
                } else if (!std.mem.startsWith(u8, sub, "-")) {
                    root = sub;
                } else {
                    std.debug.print("zeg file-tree: unknown option: {s}\n", .{sub});
                    return error.UnknownOption;
                }
            }
            opts.mode = .{ .cli_file_tree = .{ .root = root, .target_role = target_role, .no_quit = no_quit } };
        } else if (std.mem.eql(u8, arg, "plugin") or std.mem.eql(u8, arg, "p")) {
            var cargs = CliSubArgs{};
            while (args_iter.next()) |sub| {
                if (std.mem.eql(u8, sub, "--configuration")) {
                    cargs.configuration = args_iter.next();
                } else if (std.mem.eql(u8, sub, "--floating")) {
                    cargs.floating = true;
                } else if (std.mem.eql(u8, sub, "--skip-cache")) {
                    cargs.skip_cache = true;
                } else if (std.mem.eql(u8, sub, "--cwd")) {
                    cargs.cwd = args_iter.next();
                } else if (std.mem.eql(u8, sub, "--in-place")) {
                    cargs.in_place = true;
                } else if (!std.mem.startsWith(u8, sub, "-")) {
                    cargs.plugin = sub;
                }
            }
            opts.mode = .{ .cli_plugin = cargs };
        } else if (std.mem.eql(u8, arg, "pipe")) {
            var cargs = CliSubArgs{};
            while (args_iter.next()) |sub| {
                if (std.mem.eql(u8, sub, "--pipe-id") or std.mem.eql(u8, sub, "-p")) {
                    cargs.pipe_id = args_iter.next();
                } else if (std.mem.eql(u8, sub, "--plugin")) {
                    cargs.plugin = args_iter.next();
                } else if (std.mem.eql(u8, sub, "--payload")) {
                    cargs.payload = args_iter.next();
                } else if (std.mem.eql(u8, sub, "--args")) {
                    cargs.pipe_args = args_iter.next();
                } else if (std.mem.eql(u8, sub, "--configuration")) {
                    cargs.configuration = args_iter.next();
                } else if (std.mem.eql(u8, sub, "--floating")) {
                    cargs.floating = true;
                } else if (std.mem.eql(u8, sub, "--in-place")) {
                    cargs.in_place = true;
                } else if (std.mem.eql(u8, sub, "--cwd")) {
                    cargs.cwd = args_iter.next();
                } else if (std.mem.eql(u8, sub, "--name")) {
                    cargs.name = args_iter.next();
                }
            }
            opts.mode = .{ .cli_pipe = cargs };
        } else if (std.mem.eql(u8, arg, "subscribe") or std.mem.eql(u8, arg, "sub")) {
            var cargs = CliSubArgs{};
            var pane_ids_list: std.ArrayList([]const u8) = .empty;
            var sub_args: std.ArrayList([]const u8) = .empty;
            defer sub_args.deinit(allocator);
            while (args_iter.next()) |sub| sub_args.append(allocator, sub) catch {};
            var si: usize = 0;
            while (si < sub_args.items.len) : (si += 1) {
                const sub = sub_args.items[si];
                if (std.mem.eql(u8, sub, "--pane-id") or std.mem.eql(u8, sub, "-p")) {
                    si += 1;
                    if (si < sub_args.items.len) pane_ids_list.append(allocator, sub_args.items[si]) catch {};
                } else if (std.mem.eql(u8, sub, "--scrollback") or std.mem.eql(u8, sub, "-s")) {
                    // Optional value: bare flag = all scrollback (0),
                    // `--scrollback N` = last N lines (mirrors zeg).
                    cargs.scrollback = 0;
                    if (si + 1 < sub_args.items.len) {
                        const next = sub_args.items[si + 1];
                        if (next.len > 0 and !std.mem.startsWith(u8, next, "-")) {
                            if (std.fmt.parseInt(u32, next, 10)) |n| {
                                cargs.scrollback = n;
                                si += 1;
                            } else |_| {}
                        }
                    }
                } else if (std.mem.startsWith(u8, sub, "--scrollback=")) {
                    cargs.scrollback = std.fmt.parseInt(u32, sub["--scrollback=".len..], 10) catch 0;
                } else if (std.mem.eql(u8, sub, "--ansi")) {
                    cargs.ansi = true;
                } else if (std.mem.eql(u8, sub, "--format") or std.mem.eql(u8, sub, "-f")) {
                    si += 1;
                    if (si < sub_args.items.len) cargs.format_str = sub_args.items[si];
                } else if (std.mem.startsWith(u8, sub, "--format=")) {
                    cargs.format_str = sub["--format=".len..];
                } else if (!std.mem.startsWith(u8, sub, "-")) {
                    pane_ids_list.append(allocator, sub) catch {};
                }
            }
            cargs.pane_ids = pane_ids_list.toOwnedSlice(allocator) catch &.{};
            opts.mode = .{ .cli_subscribe = cargs };
        } else if (std.mem.eql(u8, arg, "watch") or std.mem.eql(u8, arg, "w")) {
            const session = args_iter.next();
            opts.mode = .{ .cli_watch = session };
            while (args_iter.next()) |_| {}
        } else if (std.mem.eql(u8, arg, "upload")) {
            var file: ?[]const u8 = null;
            var url: ?[]const u8 = null;
            var token: ?[]const u8 = null;
            var ca_cert: ?[]const u8 = null;
            var insecure = false;
            while (args_iter.next()) |sub| {
                if (std.mem.eql(u8, sub, "--url")) {
                    url = args_iter.next() orelse {
                        std.debug.print("zeg upload: --url requires a share URL\n", .{});
                        return error.MissingValue;
                    };
                } else if (std.mem.eql(u8, sub, "--token")) {
                    token = args_iter.next() orelse {
                        std.debug.print("zeg upload: --token requires a value\n", .{});
                        return error.MissingValue;
                    };
                } else if (std.mem.eql(u8, sub, "--ca-cert")) {
                    ca_cert = args_iter.next() orelse {
                        std.debug.print("zeg upload: --ca-cert requires a path\n", .{});
                        return error.MissingValue;
                    };
                } else if (std.mem.eql(u8, sub, "--insecure")) {
                    insecure = true;
                } else if (std.mem.eql(u8, sub, "--session") or std.mem.eql(u8, sub, "-s")) {
                    opts.session_name = args_iter.next() orelse {
                        std.debug.print("zeg upload: {s} requires a session name\n", .{sub});
                        return error.MissingValue;
                    };
                } else if (std.mem.startsWith(u8, sub, "-")) {
                    std.debug.print("zeg upload: unknown option: {s}\n", .{sub});
                    return error.UnknownOption;
                } else if (file == null) {
                    file = sub;
                } else if (url == null) {
                    url = sub;
                } else {
                    std.debug.print("zeg upload: unexpected argument: {s}\n", .{sub});
                    return error.UnexpectedArgument;
                }
            }
            const file_arg = file orelse {
                std.debug.print(
                    "zeg upload: missing FILE\n" ++
                        "  usage: zeg upload <FILE> [<SHARE-URL>] [--token TOKEN] [--ca-cert FILE] [--insecure]\n",
                    .{},
                );
                return error.MissingArgument;
            };
            opts.mode = .{ .upload = .{
                .file = file_arg,
                .url = url,
                .token = token,
                .ca_cert = ca_cert,
                .insecure = insecure,
            } };
        } else if (std.mem.eql(u8, arg, "web")) {
            var cargs = CliSubArgs{};
            while (args_iter.next()) |sub| {
                if (std.mem.eql(u8, sub, "--status")) {
                    cargs.web_status = true;
                } else if (std.mem.eql(u8, sub, "--session") or std.mem.eql(u8, sub, "-s")) {
                    // Allow `zeg web --session NAME --status` in addition to
                    // the global `zeg --session NAME web --status`.
                    opts.session_name = args_iter.next();
                } else if (std.mem.eql(u8, sub, "--serve") or std.mem.eql(u8, sub, "--gateway")) {
                    cargs.web_serve = true;
                } else if (std.mem.eql(u8, sub, "--daemonize")) {
                    std.debug.print(
                        "zeg web: --serve and --login daemonize by default now; pass --no-daemonize to stay in the foreground\n",
                        .{},
                    );
                    return error.UnknownOption;
                } else if (std.mem.eql(u8, sub, "--no-daemonize") or
                    std.mem.eql(u8, sub, "--foreground"))
                {
                    cargs.web_foreground = true;
                } else if (std.mem.eql(u8, sub, "--port")) {
                    const value = args_iter.next() orelse {
                        std.debug.print("zeg web: --port requires a value\n", .{});
                        return error.MissingValue;
                    };
                    const port = std.fmt.parseInt(u16, value, 10) catch {
                        std.debug.print("zeg web: invalid --port '{s}' (expected 1-65535)\n", .{value});
                        return error.InvalidPort;
                    };
                    if (port == 0) {
                        std.debug.print("zeg web: invalid --port '0' (expected 1-65535)\n", .{});
                        return error.InvalidPort;
                    }
                    cargs.web_port = port;
                } else if (std.mem.eql(u8, sub, "--ip")) {
                    cargs.web_ip = args_iter.next();
                } else if (std.mem.eql(u8, sub, "--install")) {
                    cargs.web_install = true;
                } else if (std.mem.eql(u8, sub, "--frp-server")) {
                    cargs.frp_server = args_iter.next() orelse {
                        std.debug.print("zeg web: --frp-server requires a host (the frps address)\n", .{});
                        return error.MissingValue;
                    };
                } else if (std.mem.eql(u8, sub, "--frp-port")) {
                    cargs.frp_port = try parseWebPort("--frp-port", args_iter.next());
                } else if (std.mem.eql(u8, sub, "--frp-remote-port")) {
                    cargs.frp_remote_port = try parseWebPort("--frp-remote-port", args_iter.next());
                } else if (std.mem.eql(u8, sub, "--frp-token")) {
                    cargs.frp_token = args_iter.next() orelse {
                        std.debug.print("zeg web: --frp-token requires a value (prefer $ZEG_FRP_TOKEN)\n", .{});
                        return error.MissingValue;
                    };
                } else if (std.mem.eql(u8, sub, "--frp-version")) {
                    const version = args_iter.next() orelse {
                        std.debug.print("zeg web: --frp-version requires a value (e.g. 0.72.0)\n", .{});
                        return error.MissingValue;
                    };
                    if (std.mem.trim(u8, version, " \t").len == 0) {
                        std.debug.print("zeg web: --frp-version needs a version (e.g. 0.72.0), got an empty value\n", .{});
                        return error.MissingValue;
                    }
                    cargs.frp_version = version;
                } else if (std.mem.eql(u8, sub, "--frp-from")) {
                    cargs.frp_from = args_iter.next() orelse {
                        std.debug.print("zeg web: --frp-from requires a directory or URL\n", .{});
                        return error.MissingValue;
                    };
                } else if (std.mem.eql(u8, sub, "--frp-bin")) {
                    cargs.frp_bin = args_iter.next() orelse {
                        std.debug.print("zeg web: --frp-bin requires a path\n", .{});
                        return error.MissingValue;
                    };
                } else if (std.mem.eql(u8, sub, "--frp-config")) {
                    cargs.frp_config = args_iter.next() orelse {
                        std.debug.print("zeg web: --frp-config requires a path\n", .{});
                        return error.MissingValue;
                    };
                } else if (std.mem.eql(u8, sub, "--login")) {
                    cargs.web_login = true;
                } else if (!std.mem.startsWith(u8, sub, "-") and cargs.web_login and cargs.login_user == null) {
                    // `zeg web --login huahl` — positional user name.
                    cargs.login_user = sub;
                } else if (std.mem.eql(u8, sub, "--user")) {
                    cargs.login_user = args_iter.next() orelse {
                        std.debug.print("zeg web: --user requires a portal user name\n", .{});
                        return error.MissingValue;
                    };
                } else if (std.mem.eql(u8, sub, "--token")) {
                    cargs.login_token = args_iter.next() orelse {
                        std.debug.print("zeg web: --token requires a value (prefer $ZEG_TOKEN)\n", .{});
                        return error.MissingValue;
                    };
                } else if (std.mem.eql(u8, sub, "--portal")) {
                    cargs.login_portal = args_iter.next() orelse {
                        std.debug.print("zeg web: --portal requires a URL (e.g. https://zeg.joey.net.cn)\n", .{});
                        return error.MissingValue;
                    };
                } else if (std.mem.eql(u8, sub, "--logout")) {
                    cargs.web_logout = true;
                } else if (std.mem.eql(u8, sub, "--forget")) {
                    cargs.logout_forget = true;
                } else if (std.mem.eql(u8, sub, "--up")) {
                    cargs.web_up = true;
                } else if (std.mem.eql(u8, sub, "--down")) {
                    cargs.web_down = true;
                } else if (std.mem.eql(u8, sub, "--interval")) {
                    const value = args_iter.next() orelse {
                        std.debug.print("zeg web: --interval requires seconds\n", .{});
                        return error.MissingValue;
                    };
                    cargs.login_interval = std.fmt.parseInt(u16, value, 10) catch {
                        std.debug.print("zeg web: invalid --interval '{s}'\n", .{value});
                        return error.InvalidValue;
                    };
                } else if (std.mem.eql(u8, sub, "--once")) {
                    cargs.login_once = true;
                } else if (std.mem.eql(u8, sub, "--credential")) {
                    cargs.credential_path = args_iter.next() orelse {
                        std.debug.print("zeg web: --credential requires a path\n", .{});
                        return error.MissingValue;
                    };
                } else if (std.mem.eql(u8, sub, "--no-gateway")) {
                    cargs.login_no_gateway = true;
                } else if (std.mem.eql(u8, sub, "--no-frpc")) {
                    cargs.login_no_frpc = true;
                } else if (std.mem.eql(u8, sub, "--frp-mode")) {
                    const value = args_iter.next() orelse {
                        std.debug.print("zeg web: --frp-mode requires tcp or http\n", .{});
                        return error.MissingValue;
                    };
                    if (!std.mem.eql(u8, value, "tcp") and !std.mem.eql(u8, value, "http")) {
                        std.debug.print("zeg web: --frp-mode must be 'tcp' or 'http', got '{s}'\n", .{value});
                        return error.InvalidValue;
                    }
                    cargs.frp_mode = value;
                } else if (std.mem.eql(u8, sub, "--frp-domain")) {
                    cargs.frp_domain = args_iter.next() orelse {
                        std.debug.print("zeg web: --frp-domain requires a host (e.g. zeg.joey.net.cn)\n", .{});
                        return error.MissingValue;
                    };
                } else if (std.mem.eql(u8, sub, "--frp-path")) {
                    cargs.frp_path = args_iter.next() orelse {
                        std.debug.print("zeg web: --frp-path requires a path prefix (e.g. /user/alice/)\n", .{});
                        return error.MissingValue;
                    };
                } else if (std.mem.eql(u8, sub, "--frp-user")) {
                    cargs.frp_user = args_iter.next() orelse {
                        std.debug.print("zeg web: --frp-user requires a user name\n", .{});
                        return error.MissingValue;
                    };
                } else if (std.mem.eql(u8, sub, "--frp-user-token")) {
                    cargs.frp_user_token = args_iter.next() orelse {
                        std.debug.print("zeg web: --frp-user-token requires a value\n", .{});
                        return error.MissingValue;
                    };
                } else if (std.mem.eql(u8, sub, "--frp-force") or std.mem.eql(u8, sub, "--force")) {
                    cargs.frp_force = true;
                } else if (std.mem.eql(u8, sub, "--key-file")) {
                    cargs.key_file = args_iter.next() orelse {
                        std.debug.print("zeg web: --key-file requires a path\n", .{});
                        return error.MissingValue;
                    };
                } else if (std.mem.eql(u8, sub, "--frp-no-brew")) {
                    cargs.frp_no_brew = true;
                } else if (std.mem.eql(u8, sub, "--dry-run")) {
                    cargs.dry_run = true;
                } else if (std.mem.eql(u8, sub, "--base-path")) {
                    cargs.web_base_path = args_iter.next() orelse {
                        std.debug.print("zeg web: --base-path requires a path prefix (e.g. /user/alice)\n", .{});
                        return error.MissingValue;
                    };
                } else if (std.mem.eql(u8, sub, "--auth-key-file")) {
                    cargs.auth_key_file = args_iter.next() orelse {
                        std.debug.print("zeg web: --auth-key-file requires a path\n", .{});
                        return error.MissingValue;
                    };
                } else if (std.mem.eql(u8, sub, "--require-signed-auth")) {
                    cargs.require_signed_auth = true;
                } else if (std.mem.eql(u8, sub, "--no-require-signed-auth")) {
                    cargs.no_require_signed_auth = true;
                } else if (std.mem.eql(u8, sub, "--max-connections")) {
                    const raw = args_iter.next() orelse {
                        std.debug.print("zeg web: --max-connections requires a number\n", .{});
                        return error.MissingValue;
                    };
                    cargs.max_connections = std.fmt.parseInt(u32, raw, 10) catch {
                        std.debug.print("zeg web: invalid --max-connections '{s}'\n", .{raw});
                        return error.InvalidValue;
                    };
                } else if (std.mem.eql(u8, sub, "--trusted-proxy-cidr")) {
                    cargs.trusted_proxy_cidrs = args_iter.next() orelse {
                        std.debug.print("zeg web: --trusted-proxy-cidr requires an IPv4 CIDR list\n", .{});
                        return error.MissingValue;
                    };
                } else if (std.mem.eql(u8, sub, "--public-url") or std.mem.eql(u8, sub, "--host")) {
                    cargs.web_public_url = args_iter.next() orelse {
                        std.debug.print("zeg web: {s} requires a value (host[:port] or http(s)://host[:port][/prefix])\n", .{sub});
                        return error.MissingValue;
                    };
                } else if (std.mem.eql(u8, sub, "--timeout")) {
                    // Accepted for zeg compatibility; requires --status (the
                    // status probe itself is a plain token lookup).
                    _ = args_iter.next() orelse {
                        std.debug.print("zeg web: --timeout requires a value\n", .{});
                        return error.MissingValue;
                    };
                    cargs.web_timeout_set = true;
                } else if (std.mem.eql(u8, sub, "--create-token")) {
                    cargs.web_create_token = true;
                } else if (std.mem.eql(u8, sub, "--create-read-only-token")) {
                    cargs.web_create_read_only_token = true;
                } else if (std.mem.eql(u8, sub, "--token-name")) {
                    cargs.web_token_name = args_iter.next() orelse {
                        std.debug.print("zeg web: --token-name requires a value\n", .{});
                        return error.MissingValue;
                    };
                } else if (std.mem.eql(u8, sub, "--revoke-token")) {
                    cargs.web_revoke_token = args_iter.next() orelse {
                        std.debug.print("zeg web: --revoke-token requires a value\n", .{});
                        return error.MissingValue;
                    };
                } else if (std.mem.eql(u8, sub, "--revoke-all-tokens")) {
                    cargs.web_revoke_all_tokens = true;
                } else if (std.mem.eql(u8, sub, "--list-tokens")) {
                    cargs.web_list_tokens = true;
                } else if (std.mem.eql(u8, sub, "--server-startup-timeout")) {
                    // Accepted for zeg compatibility; only relevant to a
                    // daemonized web server on Windows, which zeg does not support.
                    _ = args_iter.next();
                } else if (std.mem.eql(u8, sub, "--cert") or std.mem.eql(u8, sub, "--key")) {
                    // zeg expects TLS to be terminated by a reverse proxy; fail
                    // loudly instead of silently serving cleartext.
                    std.debug.print("zeg web: {s} is not implemented yet; terminate TLS in a reverse proxy (see share/zeg/nginx/zeg-web.conf.example)\n", .{sub});
                    return error.UnsupportedWebOption;
                } else if (std.mem.startsWith(u8, sub, "-")) {
                    std.debug.print("zeg web: unknown option: {s}\n", .{sub});
                    return error.UnknownOption;
                }
            }
            const token_action_count = @as(u8, @intFromBool(cargs.web_create_token)) +
                @as(u8, @intFromBool(cargs.web_create_read_only_token)) +
                @as(u8, @intFromBool(cargs.web_revoke_token != null)) +
                @as(u8, @intFromBool(cargs.web_revoke_all_tokens)) +
                @as(u8, @intFromBool(cargs.web_list_tokens));
            const has_token_action = token_action_count > 0;

            if (cargs.web_install) {
                // `--install` bootstraps frpc + its tunnel config and enables
                // the gateway defaults; it is a one-shot setup command, not a
                // server, so nothing else may be requested in the same run.
                if (cargs.web_serve or cargs.web_status or has_token_action) {
                    std.debug.print(
                        "zeg web: --install cannot be combined with --serve, --status or token commands\n",
                        .{},
                    );
                    return error.ConflictingFlags;
                }
                if (cargs.web_foreground) {
                    std.debug.print("zeg web: --no-daemonize only applies to --serve and --login\n", .{});
                    return error.ConflictingFlags;
                }
                if (cargs.web_timeout_set or cargs.web_token_name != null) {
                    std.debug.print("zeg web: --timeout/--token-name do not apply to --install\n", .{});
                    return error.ConflictingFlags;
                }
                if (cargs.key_file != null) {
                    std.debug.print(
                        "zeg web: --key-file applies to --login only " ++
                            "(`--install` keeps frpc.toml plaintext)\n",
                        .{},
                    );
                    return error.ConflictingFlags;
                }
                opts.mode = .{ .cli_web_install = cargs };
            } else if (!cargs.web_login and !cargs.web_logout and !cargs.web_up and !cargs.web_down and
                (cargs.frp_server != null or cargs.frp_port != null or cargs.frp_token != null or
                    cargs.frp_remote_port != null or cargs.frp_version != null or cargs.frp_from != null or
                    cargs.frp_bin != null or cargs.frp_config != null or cargs.frp_force or
                    cargs.frp_no_brew or cargs.dry_run or cargs.key_file != null))
            {
                std.debug.print(
                    "zeg web: --frp-* flags and --dry-run/--force require --install (or --login)\n",
                    .{},
                );
                return error.ConflictingFlags;
            } else if (cargs.web_up or cargs.web_down) {
                if (cargs.web_up and cargs.web_down) {
                    std.debug.print("zeg web: --up and --down are mutually exclusive\n", .{});
                    return error.ConflictingFlags;
                }
                if (cargs.web_serve or cargs.web_status or cargs.web_login or cargs.web_install or
                    cargs.web_logout or has_token_action)
                {
                    std.debug.print(
                        "zeg web: --up/--down act on one session and cannot be combined with other web actions\n",
                        .{},
                    );
                    return error.ConflictingFlags;
                }
                if (cargs.web_base_path != null) {
                    std.debug.print("zeg web: --base-path requires --serve\n", .{});
                    return error.ConflictingFlags;
                }
                opts.mode = .{ .cli_web_session = cargs };
            } else if (cargs.web_logout) {
                if (cargs.web_serve or cargs.web_status or cargs.web_login or cargs.web_install or
                    has_token_action)
                {
                    std.debug.print("zeg web: --logout cannot be combined with other web actions\n", .{});
                    return error.ConflictingFlags;
                }
                if (cargs.web_public_url != null or cargs.web_base_path != null) {
                    std.debug.print("zeg web: --logout does not take --public-url/--base-path\n", .{});
                    return error.ConflictingFlags;
                }
                opts.mode = .{ .cli_web_logout = cargs };
            } else if (cargs.web_login) {
                if (cargs.web_serve or cargs.web_status or has_token_action) {
                    std.debug.print("zeg web: --login cannot be combined with --serve, --status or token commands\n", .{});
                    return error.ConflictingFlags;
                }
                if (cargs.web_public_url != null or cargs.web_base_path != null) {
                    std.debug.print("zeg web: --login takes the public URL from the portal; drop --public-url/--base-path\n", .{});
                    return error.ConflictingFlags;
                }
                opts.mode = .{ .cli_web_login = cargs };
            } else if (cargs.login_interval != null or cargs.login_once or
                cargs.login_no_gateway or cargs.login_no_frpc)
            {
                std.debug.print(
                    "zeg web: --interval/--once/--no-gateway/--no-frpc belong to --login\n",
                    .{},
                );
                return error.ConflictingFlags;
            } else if (cargs.web_serve) {
                // The gateway is a standalone process: it must not spawn or
                // attach to a session server.
                if (cargs.web_status) {
                    std.debug.print("zeg web: --serve cannot be combined with --status\n", .{});
                    return error.ConflictingFlags;
                }
                if (has_token_action) {
                    std.debug.print("zeg web: --serve cannot be combined with token commands\n", .{});
                    return error.ConflictingFlags;
                }
                opts.mode = .{ .web_gateway = .{
                    .ip = cargs.web_ip,
                    .port = cargs.web_port,
                    .foreground = cargs.web_foreground,
                    .public_url = cargs.web_public_url,
                    .base_path = cargs.web_base_path,
                    .auth_key_file = cargs.auth_key_file,
                    .require_signed_auth = if (cargs.no_require_signed_auth)
                        false
                    else if (cargs.require_signed_auth)
                        true
                    else
                        null,
                    .trusted_proxy_cidrs = cargs.trusted_proxy_cidrs,
                    .max_connections = cargs.max_connections,
                } };
            } else if (has_token_action) {
                if (token_action_count > 1) {
                    std.debug.print(
                        "zeg web: only one of --create-token, --create-read-only-token, --revoke-token, --revoke-all-tokens, --list-tokens may be used\n",
                        .{},
                    );
                    return error.ConflictingFlags;
                }
                if (cargs.web_status) {
                    std.debug.print("zeg web: --status cannot be combined with token commands\n", .{});
                    return error.ConflictingFlags;
                }
                if (cargs.web_foreground) {
                    std.debug.print("zeg web: --no-daemonize only applies to --serve and --login\n", .{});
                    return error.ConflictingFlags;
                }
                if (cargs.web_ip != null or cargs.web_port != null) {
                    std.debug.print("zeg web: --ip/--port only apply to --serve and --status\n", .{});
                    return error.ConflictingFlags;
                }
                if (cargs.web_base_path != null) {
                    std.debug.print("zeg web: --base-path only applies to --serve\n", .{});
                    return error.ConflictingFlags;
                }
                if (cargs.web_public_url != null and
                    !(cargs.web_create_token or cargs.web_create_read_only_token))
                {
                    std.debug.print(
                        "zeg web: --public-url only applies to --serve, --status, --create-token and --create-read-only-token\n",
                        .{},
                    );
                    return error.ConflictingFlags;
                }
                if (cargs.web_timeout_set) {
                    std.debug.print("zeg web: --timeout requires --status\n", .{});
                    return error.ConflictingFlags;
                }
                if (cargs.web_token_name != null and
                    !(cargs.web_create_token or cargs.web_create_read_only_token))
                {
                    std.debug.print("zeg web: --token-name requires --create-token or --create-read-only-token\n", .{});
                    return error.ConflictingFlags;
                }
                opts.mode = .{ .cli_web_tokens = cargs };
            } else {
                if (cargs.web_token_name != null) {
                    std.debug.print("zeg web: --token-name requires --create-token or --create-read-only-token\n", .{});
                    return error.ConflictingFlags;
                }
                if (cargs.web_foreground) {
                    std.debug.print("zeg web: --no-daemonize only applies to --serve and --login\n", .{});
                    return error.ConflictingFlags;
                }
                // `zeg web` without an action is a usage query; --status is
                // the only per-command mode left (there is no --start/--stop).
                if (cargs.web_status) {
                    opts.mode = .{ .cli_web = cargs };
                } else {
                    if (cargs.web_timeout_set) {
                        std.debug.print("zeg web: --timeout requires --status\n", .{});
                        return error.ConflictingFlags;
                    }
                    if (cargs.web_public_url != null) {
                        std.debug.print("zeg web: --public-url requires --serve or --status\n", .{});
                        return error.ConflictingFlags;
                    }
                    if (cargs.web_base_path != null) {
                        std.debug.print("zeg web: --base-path requires --serve\n", .{});
                        return error.ConflictingFlags;
                    }
                    opts.mode = .{ .help_command = "web" };
                }
            }
        } else if (std.mem.eql(u8, arg, "update") or std.mem.eql(u8, arg, "upgrade")) {
            // `zeg update [--check] [--force] [--version <V>] [--from <url|dir>]`
            // (`upgrade` is the historical alias and parses identically).
            var update: utils.upgrade.Options = .{};
            while (args_iter.next()) |sub| {
                if (std.mem.eql(u8, sub, "--check") or std.mem.eql(u8, sub, "-c")) {
                    update.check = true;
                } else if (std.mem.eql(u8, sub, "--force") or std.mem.eql(u8, sub, "-f")) {
                    update.force = true;
                } else if (std.mem.eql(u8, sub, "--version") or std.mem.eql(u8, sub, "-V") or std.mem.eql(u8, sub, "--to")) {
                    update.version = args_iter.next() orelse {
                        std.debug.print("zeg update: {s} requires a version\n", .{sub});
                        return error.MissingValue;
                    };
                } else if (std.mem.eql(u8, sub, "--from") or std.mem.eql(u8, sub, "--base") or std.mem.eql(u8, sub, "--base-url")) {
                    update.base = args_iter.next() orelse {
                        std.debug.print("zeg update: {s} requires a URL or directory\n", .{sub});
                        return error.MissingValue;
                    };
                } else if (std.mem.eql(u8, sub, "--help") or std.mem.eql(u8, sub, "-h")) {
                    opts.mode = .{ .help_command = "update" };
                    return opts;
                } else if (!std.mem.startsWith(u8, sub, "-")) {
                    // `zeg update 0.1.1`
                    if (update.version != null) {
                        std.debug.print("zeg update: unexpected argument: {s}\n", .{sub});
                        return error.UnexpectedArgument;
                    }
                    update.version = sub;
                } else {
                    std.debug.print("zeg update: unknown option: {s}\n", .{sub});
                    return error.UnknownOption;
                }
            }
            opts.mode = .{ .update = update };
        } else if (std.mem.eql(u8, arg, "list-aliases") or std.mem.eql(u8, arg, "la")) {
            opts.mode = .list_aliases;
            while (args_iter.next()) |_| {}
        } else if (std.mem.eql(u8, arg, "options")) {
            var cargs = CliSubArgs{};
            while (args_iter.next()) |sub| {
                if (std.mem.eql(u8, sub, "--key")) {
                    cargs.option_key = args_iter.next();
                } else if (std.mem.eql(u8, sub, "--value")) {
                    cargs.option_value = args_iter.next();
                } else if (std.mem.eql(u8, sub, "--session") or
                    std.mem.eql(u8, sub, "-s") or
                    std.mem.eql(u8, sub, "--socket"))
                {
                    // `zeg options --session NAME <KEY> <VALUE>` (also
                    // `-s`/`--socket`), as shown by `zeg help options`.
                    const next_arg = args_iter.next() orelse break;
                    if (std.mem.eql(u8, sub, "--socket")) {
                        opts.socket_path = next_arg;
                        opts.socket_explicit = true;
                    } else {
                        opts.session_name = next_arg;
                    }
                } else if (std.mem.startsWith(u8, sub, "-")) {
                    // unknown flag, ignore
                } else if (cargs.option_key == null) {
                    cargs.option_key = sub;
                } else if (cargs.option_value == null) {
                    cargs.option_value = sub;
                }
            }
            opts.mode = .{ .cli_options = cargs };
        }
        // -- positional argument (session name for default attach mode) --
        else if (!std.mem.startsWith(u8, arg, "-")) {
            if (opts.session_name != null) {
                std.debug.print("zeg: unexpected argument after --session: '{s}'\n", .{arg});
                std.debug.print("  Supported subcommands:\n", .{});
                std.debug.print("  action (ac)   run (r)   edit (e)   plugin (p)\n", .{});
                std.debug.print("  pipe          subscribe (sub)   watch (w)   web   options\n", .{});
                return error.UnknownOption;
            }
            if (isRemoteUrlArg(arg)) {
                opts.mode = .{ .attach = .{ .session = null, .create = false, .url = arg } };
                continue;
            }
            try requireValidSessionName(arg);
            opts.mode = .{ .client = .{ .session = arg } };
        } else {
            std.debug.print("zeg: unknown option: {s}\n", .{arg});
            std.debug.print("Try 'zeg --help' for usage.\n", .{});
            return error.UnknownOption;
        }
    }

    // A session name becomes `<cli_types.socket_dir>/<name>.sock` and
    // `<sessions_dir>/<name>/session.json` (recursively deletable), so reject
    // separators and `..` before anything builds a path from it.
    if (opts.session_name) |name| try requireValidSessionName(name);

    // If --session was given without a subcommand, set up attach/create mode.
    if (opts.session_name) |name| {
        const is_default_mode = switch (opts.mode) {
            .client => |c| c.session.len == 0,
            else => false,
        };
        if (is_default_mode) {
            opts.mode = .{ .client = .{ .session = name } };
        }
    }

    return opts;
}

/// Reject a session name that would escape `<cli_types.socket_dir>` or `<sessions_dir>`
/// when used as a path component. Every user-visible place that accepts a
/// session name goes through here before a path is built from it.
fn requireValidSessionName(name: []const u8) !void {
    if (utils.sessions.isValidSessionName(name)) return;
    std.debug.print(
        "zeg: invalid session name '{s}' (letters, digits, '-', '_', '.', '@', '+' only)\n",
        .{name},
    );
    return error.InvalidSessionName;
}

/// Dummy IPC action referenced by skip_confirm CLI parsing (payload is ignored
/// server-side — skip_confirm is treated as deny). Process-static, no leak.
var skip_confirm_dummy: utils.ipc.Action = .no_op;

/// Parse a CLI action string into an Action union.
/// Supports simple names ("quit", "detach") and parameterized forms ("write_chars:hello", "go_to_tab:3").
fn parseCliAction(raw_action_str: []const u8) utils.ipc.Action {
    // Normalize hyphens to underscores so `list-panes` == `list_panes`.
    var normalized_buf: [256]u8 = undefined;
    const action_str: []const u8 = if (std.mem.indexOfScalar(u8, raw_action_str, '-') != null and raw_action_str.len < normalized_buf.len) blk: {
        @memcpy(normalized_buf[0..raw_action_str.len], raw_action_str);
        for (normalized_buf[0..raw_action_str.len]) |*c| {
            if (c.* == '-') c.* = '_';
        }
        break :blk normalized_buf[0..raw_action_str.len];
    } else raw_action_str;

    // Parse a direction token ("left"/"right"/"up"/"down") into the IPC Direction.
    const parseDirection = struct {
        fn parse(value: []const u8) utils.ipc.common.Direction {
            if (std.mem.eql(u8, value, "left")) return .left;
            if (std.mem.eql(u8, value, "right")) return .right;
            if (std.mem.eql(u8, value, "up")) return .up;
            if (std.mem.eql(u8, value, "down")) return .down;
            return .left;
        }
    }.parse;

    // Parse a pane id token ("3" → terminal 3, "plugin:5" → plugin 5).
    const parsePaneId = struct {
        fn parse(value: []const u8) ?utils.ipc.common.PaneId {
            if (std.mem.startsWith(u8, value, "plugin:")) {
                const num = value["plugin:".len..];
                return if (std.fmt.parseInt(u32, num, 10)) |id|
                    .{ .plugin = id }
                else |_|
                    null;
            }
            return if (std.fmt.parseInt(u32, value, 10)) |id|
                .{ .terminal = id }
            else |_|
                null;
        }
    }.parse;

    // Check for parameterized actions (name:value format)
    if (std.mem.indexOfScalar(u8, raw_action_str, ':')) |colon_pos| {
        const name = action_str[0..colon_pos];
        // Slice the value from the caller's string, never from `action_str`:
        // that may alias the small stack `normalized_buf`, so a slice taken
        // from it would dangle once this function returns.
        const value = raw_action_str[colon_pos + 1 ..];

        if (std.mem.eql(u8, name, "write_chars")) {
            return .{ .write_chars = .{ .chars = value } };
        } else if (std.mem.eql(u8, name, "write")) {
            return .{ .write = .{ .key_with_modifier = null, .bytes = value, .is_kitty_keyboard_protocol = false } };
        } else if (std.mem.eql(u8, name, "switch_to_mode")) {
            const mode: utils.ipc.common.InputMode = if (std.mem.eql(u8, value, "normal")) .normal else if (std.mem.eql(u8, value, "locked")) .locked else if (std.mem.eql(u8, value, "resize")) .resize else if (std.mem.eql(u8, value, "pane")) .pane else if (std.mem.eql(u8, value, "tab")) .tab else if (std.mem.eql(u8, value, "scroll")) .scroll else if (std.mem.eql(u8, value, "enter_search")) .enter_search else if (std.mem.eql(u8, value, "search")) .search else if (std.mem.eql(u8, value, "rename_tab")) .rename_tab else if (std.mem.eql(u8, value, "rename_pane")) .rename_pane else if (std.mem.eql(u8, value, "session")) .session else if (std.mem.eql(u8, value, "move")) .move else if (std.mem.eql(u8, value, "prompt")) .prompt else if (std.mem.eql(u8, value, "tmux")) .tmux else .normal;
            return .{ .switch_to_mode = .{ .input_mode = mode } };
        } else if (std.mem.eql(u8, name, "go_to_tab")) {
            if (std.fmt.parseInt(u32, value, 10)) |idx| {
                return .{ .go_to_tab = .{ .index = idx } };
            } else |_| {}
        } else if (std.mem.eql(u8, name, "new_pane")) {
            const dir: ?utils.ipc.common.Direction = if (std.mem.eql(u8, value, "left")) .left else if (std.mem.eql(u8, value, "right")) .right else if (std.mem.eql(u8, value, "up")) .up else if (std.mem.eql(u8, value, "down")) .down else null;
            return .{ .new_pane = .{ .direction = dir, .pane_name = null, .start_suppressed = false } };
        } else if (std.mem.eql(u8, name, "move_focus")) {
            const dir: utils.ipc.common.Direction = if (std.mem.eql(u8, value, "left")) .left else if (std.mem.eql(u8, value, "right")) .right else if (std.mem.eql(u8, value, "up")) .up else if (std.mem.eql(u8, value, "down")) .down else .left;
            return .{ .move_focus = .{ .direction = dir } };
        } else if (std.mem.eql(u8, name, "resize")) {
            const dir: utils.ipc.common.Direction = if (std.mem.eql(u8, value, "left")) .left else if (std.mem.eql(u8, value, "right")) .right else if (std.mem.eql(u8, value, "up")) .up else if (std.mem.eql(u8, value, "down")) .down else .left;
            return .{ .resize = .{ .resize = .increase, .direction = dir } };
        } else if (std.mem.eql(u8, name, "close_terminal_pane")) {
            if (std.fmt.parseInt(u32, value, 10)) |id| {
                return .{ .close_terminal_pane = .{ .pane_id = id } };
            } else |_| {}
        } else if (std.mem.eql(u8, name, "close_plugin_pane")) {
            if (std.fmt.parseInt(u32, value, 10)) |id| {
                return .{ .close_plugin_pane = .{ .pane_id = id } };
            } else |_| {}
        } else if (std.mem.eql(u8, name, "focus_terminal_pane_with_id")) {
            if (std.fmt.parseInt(u32, value, 10)) |id| {
                return .{ .focus_terminal_pane_with_id = .{ .pane_id = id, .should_float_if_hidden = false, .should_be_in_place_if_hidden = false } };
            } else |_| {}
        } else if (std.mem.eql(u8, name, "focus_plugin_pane_with_id")) {
            if (std.fmt.parseInt(u32, value, 10)) |id| {
                return .{ .focus_plugin_pane_with_id = .{ .pane_id = id, .should_float_if_hidden = false, .should_be_in_place_if_hidden = false } };
            } else |_| {}
        } else if (std.mem.eql(u8, name, "rename_session")) {
            return .{ .rename_session = .{ .name = value } };
        } else if (std.mem.eql(u8, name, "search")) {
            return .{ .search = .{ .direction = .down } };
        } else if (std.mem.eql(u8, name, "search_input")) {
            return .{ .search_input = .{ .input = value } };
        } else if (std.mem.eql(u8, name, "scroll_up_at")) {
            if (std.fmt.parseInt(i32, value, 10)) |pos| {
                return .{ .scroll_up_at = .{ .position = .{ .line = pos, .column = 0 } } };
            } else |_| {}
        } else if (std.mem.eql(u8, name, "scroll_down_at")) {
            if (std.fmt.parseInt(i32, value, 10)) |pos| {
                return .{ .scroll_down_at = .{ .position = .{ .line = pos, .column = 0 } } };
            } else |_| {}
        } else if (std.mem.eql(u8, name, "move_tab")) {
            const dir: utils.ipc.common.Direction = if (std.mem.eql(u8, value, "left")) .left else if (std.mem.eql(u8, value, "right")) .right else .left;
            return .{ .move_tab = .{ .direction = dir } };
        } else if (std.mem.eql(u8, name, "run")) {
            return .{ .run = .{ .command = .{ .command = value }, .near_current_pane = false } };
        } else if (std.mem.eql(u8, name, "new_tab")) {
            return .{ .new_tab = .{ .tab_name = if (value.len > 0) value else null, .tiled_layout = null, .floating_layouts = &.{}, .swap_tiled_layouts = &.{}, .swap_floating_layouts = &.{}, .should_change_focus_to_new_tab = true, .cwd = null, .initial_panes = &.{}, .first_pane_unblock_condition = null } };
        } else if (std.mem.eql(u8, name, "go_to_tab_name")) {
            return .{ .go_to_tab_name = .{ .name = value, .create = false } };
        } else if (std.mem.eql(u8, name, "rename_pane_by_pane_id")) {
            // rename_pane_by_pane_id:<pane_id>:<new-name> — split on the second ':'
            const pid_str = value;
            const name_str: []const u8 = if (std.mem.indexOfScalar(u8, pid_str, ':')) |c|
                pid_str[c + 1 ..]
            else
                "";
            const pid_part = if (std.mem.indexOfScalar(u8, pid_str, ':')) |c| pid_str[0..c] else pid_str;
            if (parsePaneId(pid_part)) |pid| {
                return .{ .rename_pane_by_pane_id = .{ .pane_id = pid, .name = name_str } };
            }
        } else if (std.mem.eql(u8, name, "resize_by_pane_id")) {
            // resize_by_pane_id:<pane_id>[:<direction>]
            const pid_part = value;
            const dir_part: ?[]const u8 = if (std.mem.indexOfScalar(u8, pid_part, ':')) |c|
                pid_part[c + 1 ..]
            else
                null;
            const pid_tok = if (std.mem.indexOfScalar(u8, pid_part, ':')) |c| pid_part[0..c] else pid_part;
            if (parsePaneId(pid_tok)) |pid| {
                return .{ .resize_by_pane_id = .{
                    .pane_id = pid,
                    .resize = .increase,
                    .direction = if (dir_part) |d| parseDirection(d) else null,
                } };
            }
        } else if (std.mem.eql(u8, name, "move_pane_by_pane_id")) {
            const pid_part = value;
            const dir_part: ?[]const u8 = if (std.mem.indexOfScalar(u8, pid_part, ':')) |c|
                pid_part[c + 1 ..]
            else
                null;
            const pid_tok = if (std.mem.indexOfScalar(u8, pid_part, ':')) |c| pid_part[0..c] else pid_part;
            if (parsePaneId(pid_tok)) |pid| {
                return .{ .move_pane_by_pane_id = .{
                    .pane_id = pid,
                    .direction = if (dir_part) |d| parseDirection(d) else null,
                } };
            }
        } else if (std.mem.eql(u8, name, "move_tab_by_tab_id")) {
            const pid_part = value;
            const dir_part: ?[]const u8 = if (std.mem.indexOfScalar(u8, pid_part, ':')) |c|
                pid_part[c + 1 ..]
            else
                null;
            const pid_tok = if (std.mem.indexOfScalar(u8, pid_part, ':')) |c| pid_part[0..c] else pid_part;
            if (std.fmt.parseInt(u64, pid_tok, 10)) |id| {
                return .{ .move_tab_by_tab_id = .{
                    .id = id,
                    .direction = if (dir_part) |d| parseDirection(d) else .right,
                } };
            } else |_| {}
        } else if (std.mem.eql(u8, name, "close_focus_by_pane_id") or
            std.mem.eql(u8, name, "focus_pane_by_pane_id") or
            std.mem.eql(u8, name, "clear_screen_by_pane_id") or
            std.mem.eql(u8, name, "undo_rename_pane_by_pane_id") or
            std.mem.eql(u8, name, "toggle_pane_pinned_by_pane_id") or
            std.mem.eql(u8, name, "toggle_focus_fullscreen_by_pane_id") or
            std.mem.eql(u8, name, "toggle_pane_embed_or_floating_by_pane_id") or
            std.mem.eql(u8, name, "scroll_up_by_pane_id") or
            std.mem.eql(u8, name, "scroll_down_by_pane_id") or
            std.mem.eql(u8, name, "scroll_to_top_by_pane_id") or
            std.mem.eql(u8, name, "scroll_to_bottom_by_pane_id") or
            std.mem.eql(u8, name, "page_scroll_up_by_pane_id") or
            std.mem.eql(u8, name, "page_scroll_down_by_pane_id") or
            std.mem.eql(u8, name, "half_page_scroll_up_by_pane_id") or
            std.mem.eql(u8, name, "half_page_scroll_down_by_pane_id") or
            std.mem.eql(u8, name, "move_pane_backwards_by_pane_id") or
            std.mem.eql(u8, name, "undo_rename_tab_by_tab_id") or
            std.mem.eql(u8, name, "toggle_active_sync_tab_by_tab_id") or
            std.mem.eql(u8, name, "toggle_floating_panes_by_tab_id") or
            std.mem.eql(u8, name, "previous_swap_layout_by_tab_id") or
            std.mem.eql(u8, name, "next_swap_layout_by_tab_id"))
        {
            // All single-id targeted actions share the `name:<id>` form.
            if (parsePaneId(value)) |pid| {
                const by_pane = std.mem.endsWith(u8, name, "by_pane_id");
                const by_tab = std.mem.endsWith(u8, name, "by_tab_id");
                if (by_pane) {
                    const id_u32: u32 = switch (pid) {
                        .terminal => |id| id,
                        .plugin => |id| id,
                    };
                    if (std.mem.eql(u8, name, "scroll_up_by_pane_id")) return .{ .scroll_up_by_pane_id = .{ .pane_id = pid } };
                    if (std.mem.eql(u8, name, "scroll_down_by_pane_id")) return .{ .scroll_down_by_pane_id = .{ .pane_id = pid } };
                    if (std.mem.eql(u8, name, "scroll_to_top_by_pane_id")) return .{ .scroll_to_top_by_pane_id = .{ .pane_id = pid } };
                    if (std.mem.eql(u8, name, "scroll_to_bottom_by_pane_id")) return .{ .scroll_to_bottom_by_pane_id = .{ .pane_id = pid } };
                    if (std.mem.eql(u8, name, "page_scroll_up_by_pane_id")) return .{ .page_scroll_up_by_pane_id = .{ .pane_id = pid } };

                    if (std.mem.eql(u8, name, "page_scroll_down_by_pane_id")) return .{ .page_scroll_down_by_pane_id = .{ .pane_id = pid } };
                    if (std.mem.eql(u8, name, "half_page_scroll_up_by_pane_id")) return .{ .half_page_scroll_up_by_pane_id = .{ .pane_id = pid } };
                    if (std.mem.eql(u8, name, "half_page_scroll_down_by_pane_id")) return .{ .half_page_scroll_down_by_pane_id = .{ .pane_id = pid } };
                    if (std.mem.eql(u8, name, "close_focus_by_pane_id")) return .{ .close_focus_by_pane_id = .{ .pane_id = pid } };
                    if (std.mem.eql(u8, name, "focus_pane_by_pane_id")) return .{ .focus_pane_by_pane_id = .{ .pane_id = pid } };
                    if (std.mem.eql(u8, name, "clear_screen_by_pane_id")) return .{ .clear_screen_by_pane_id = .{ .pane_id = pid } };
                    if (std.mem.eql(u8, name, "undo_rename_pane_by_pane_id")) return .{ .undo_rename_pane_by_pane_id = .{ .pane_id = pid } };
                    if (std.mem.eql(u8, name, "toggle_pane_pinned_by_pane_id")) return .{ .toggle_pane_pinned_by_pane_id = .{ .pane_id = pid } };
                    if (std.mem.eql(u8, name, "toggle_focus_fullscreen_by_pane_id")) return .{ .toggle_fullscreen_by_pane_id = .{ .pane_id = pid } };
                    if (std.mem.eql(u8, name, "toggle_pane_embed_or_floating_by_pane_id")) return .{ .toggle_pane_embed_or_floating_by_pane_id = .{ .pane_id = pid } };
                    if (std.mem.eql(u8, name, "move_pane_backwards_by_pane_id")) return .{ .move_pane_backwards_by_pane_id = .{ .pane_id = pid } };
                    _ = id_u32;
                } else if (by_tab) {
                    const id_u64 = std.fmt.parseInt(u64, value, 10) catch return .no_op;
                    if (std.mem.eql(u8, name, "undo_rename_tab_by_tab_id")) return .{ .undo_rename_tab_by_tab_id = .{ .id = id_u64 } };
                    if (std.mem.eql(u8, name, "toggle_active_sync_tab_by_tab_id")) return .{ .toggle_active_sync_tab_by_tab_id = .{ .id = id_u64 } };
                    if (std.mem.eql(u8, name, "toggle_floating_panes_by_tab_id")) return .{ .toggle_floating_panes_by_tab_id = .{ .id = id_u64 } };
                    if (std.mem.eql(u8, name, "previous_swap_layout_by_tab_id")) return .{ .previous_swap_layout_by_tab_id = .{ .id = id_u64 } };
                    if (std.mem.eql(u8, name, "next_swap_layout_by_tab_id")) return .{ .next_swap_layout_by_tab_id = .{ .id = id_u64 } };
                }
            }
        }

        if (std.mem.eql(u8, name, "move_pane")) {
            const dir: ?utils.ipc.common.Direction = if (std.mem.eql(u8, value, "left")) .left else if (std.mem.eql(u8, value, "right")) .right else if (std.mem.eql(u8, value, "up")) .up else if (std.mem.eql(u8, value, "down")) .down else null;
            return .{ .move_pane = .{ .direction = dir } };
        } else if (std.mem.eql(u8, name, "write_to_pane_id") or std.mem.eql(u8, name, "write_chars_to_pane_id")) {
            // write_to_pane_id:<pane_id>:<bytes>
            const pid_str = value;
            const payload: []const u8 = if (std.mem.indexOfScalar(u8, pid_str, ':')) |c| pid_str[c + 1 ..] else "";
            const pid_tok = if (std.mem.indexOfScalar(u8, pid_str, ':')) |c| pid_str[0..c] else pid_str;
            if (parsePaneId(pid_tok)) |pid| {
                if (std.mem.eql(u8, name, "write_to_pane_id")) {
                    return .{ .write_to_pane_id = .{ .pane_id = pid, .bytes = payload } };
                }
                return .{ .write_chars_to_pane_id = .{ .pane_id = pid, .chars = payload } };
            }
        } else if (std.mem.eql(u8, name, "rename_terminal_pane") or std.mem.eql(u8, name, "rename_plugin_pane")) {
            // rename_terminal_pane:<pane_id>:<name>
            const pid_str = value;
            const name_str: []const u8 = if (std.mem.indexOfScalar(u8, pid_str, ':')) |c| pid_str[c + 1 ..] else "";
            const pid_tok = if (std.mem.indexOfScalar(u8, pid_str, ':')) |c| pid_str[0..c] else pid_str;
            if (parsePaneId(pid_tok)) |pid| {
                const pid_u32: u32 = switch (pid) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (std.mem.eql(u8, name, "rename_terminal_pane")) {
                    return .{ .rename_terminal_pane = .{ .pane_id = pid_u32, .name = name_str } };
                }
                return .{ .rename_plugin_pane = .{ .pane_id = pid_u32, .name = name_str } };
            }
        } else if (std.mem.eql(u8, name, "rename_tab")) {
            // rename_tab:<index>:<name>
            const idx_str = value;
            const name_str: []const u8 = if (std.mem.indexOfScalar(u8, idx_str, ':')) |c| idx_str[c + 1 ..] else "";
            const idx_tok = if (std.mem.indexOfScalar(u8, idx_str, ':')) |c| idx_str[0..c] else idx_str;
            if (std.fmt.parseInt(u32, idx_tok, 10)) |idx| {
                return .{ .rename_tab = .{ .tab_index = idx, .name = name_str } };
            } else |_| {}
        } else if (std.mem.eql(u8, name, "rename_tab_by_id")) {
            const id_str = value;
            const name_str: []const u8 = if (std.mem.indexOfScalar(u8, id_str, ':')) |c| id_str[c + 1 ..] else "";
            const id_tok = if (std.mem.indexOfScalar(u8, id_str, ':')) |c| id_str[0..c] else id_str;
            if (std.fmt.parseInt(u64, id_tok, 10)) |id| {
                return .{ .rename_tab_by_id = .{ .id = id, .name = name_str } };
            } else |_| {}
        } else if (std.mem.eql(u8, name, "toggle_pane_borderless") or std.mem.eql(u8, name, "undo_rename_pane")) {
            if (parsePaneId(value)) |pid| {
                if (std.mem.eql(u8, name, "toggle_pane_borderless")) {
                    return .{ .toggle_pane_borderless = .{ .pane_id = pid } };
                }
            }
        } else if (std.mem.eql(u8, name, "set_pane_borderless")) {
            // set_pane_borderless:<pane_id>:<true|false>
            const pid_str = value;
            const val_str: []const u8 = if (std.mem.indexOfScalar(u8, pid_str, ':')) |c| pid_str[c + 1 ..] else "true";
            const pid_tok = if (std.mem.indexOfScalar(u8, pid_str, ':')) |c| pid_str[0..c] else pid_str;
            if (parsePaneId(pid_tok)) |pid| {
                return .{ .set_pane_borderless = .{ .pane_id = pid, .borderless = std.mem.eql(u8, val_str, "true") } };
            }
        } else if (std.mem.eql(u8, name, "set_pane_color")) {
            // set_pane_color:<pane_id>:<fg>:<bg>
            var parts = std.mem.splitScalar(u8, value, ':');
            const pid_tok = parts.next() orelse "";
            const fg = parts.next();
            const bg = parts.next();
            if (parsePaneId(pid_tok)) |pid| {
                return .{ .set_pane_color = .{ .pane_id = pid, .fg = fg, .bg = bg } };
            }
        } else if (std.mem.eql(u8, name, "edit_file")) {
            return .{ .edit_file = .{
                .payload = .{ .file_to_open = value, .line_number = null, .cwd = null },
                .direction = null,
                .floating = false,
                .in_place = false,
                .close_replaced_pane = false,
                .start_suppressed = false,
                .coordinates = null,
                .near_current_pane = false,
                .tab_id = null,
            } };
        } else if (std.mem.eql(u8, name, "search_toggle_option")) {
            const opt: utils.ipc.common.SearchOption = if (std.mem.eql(u8, value, "case_sensitivity")) .case_sensitivity else if (std.mem.eql(u8, value, "whole_word")) .whole_word else if (std.mem.eql(u8, value, "regex")) .regex else .case_sensitivity;
            return .{ .search_toggle_option = .{ .option = opt } };
        } else if (std.mem.eql(u8, name, "switch_mode_for_all_clients")) {
            const mode: utils.ipc.common.InputMode = if (std.mem.eql(u8, value, "normal")) .normal else if (std.mem.eql(u8, value, "locked")) .locked else if (std.mem.eql(u8, value, "resize")) .resize else if (std.mem.eql(u8, value, "pane")) .pane else if (std.mem.eql(u8, value, "tab")) .tab else if (std.mem.eql(u8, value, "scroll")) .scroll else .normal;
            return .{ .switch_mode_for_all_clients = .{ .input_mode = mode } };
        } else if (std.mem.eql(u8, name, "switch_session")) {
            return .{ .switch_session = .{ .name = value, .tab_position = null, .pane_id = null, .layout = null, .cwd = null } };
        } else if (std.mem.eql(u8, name, "go_to_tab_by_id") or std.mem.eql(u8, name, "close_tab_by_id")) {
            if (std.fmt.parseInt(u64, value, 10)) |id| {
                if (std.mem.eql(u8, name, "go_to_tab_by_id")) return .{ .go_to_tab_by_id = .{ .id = id } };
                return .{ .close_tab_by_id = .{ .id = id } };
            } else |_| {}
        } else if (std.mem.eql(u8, name, "paste")) {
            return .{ .paste = .{ .chars = value, .pane_id = null } };
        } else if (std.mem.eql(u8, name, "show_floating_panes") or std.mem.eql(u8, name, "hide_floating_panes") or
            std.mem.eql(u8, name, "are_floating_panes_visible"))
        {
            const tab_id: ?usize = std.fmt.parseInt(usize, value, 10) catch null;
            if (std.mem.eql(u8, name, "show_floating_panes")) return .{ .show_floating_panes = .{ .tab_id = tab_id } };
            if (std.mem.eql(u8, name, "hide_floating_panes")) return .{ .hide_floating_panes = .{ .tab_id = tab_id } };
            return .{ .are_floating_panes_visible = .{ .tab_id = tab_id } };
        }

        // Unknown parameterized action
        std.debug.print("zeg: unknown action '{s}:{s}', sending as no_op\n", .{ name, value });
        return .no_op;
    }

    // Simple no-arg actions
    if (std.mem.eql(u8, action_str, "quit")) return .quit;
    if (std.mem.eql(u8, action_str, "detach")) return .detach;
    if (std.mem.eql(u8, action_str, "toggle_theme")) return .toggle_theme;
    if (std.mem.eql(u8, action_str, "set_dark_theme")) return .set_dark_theme;
    if (std.mem.eql(u8, action_str, "set_light_theme")) return .set_light_theme;
    if (std.mem.eql(u8, action_str, "focus_next_pane")) return .focus_next_pane;
    if (std.mem.eql(u8, action_str, "focus_previous_pane")) return .focus_previous_pane;
    if (std.mem.eql(u8, action_str, "switch_focus")) return .switch_focus;
    if (std.mem.eql(u8, action_str, "move_pane_backwards")) return .move_pane_backwards;
    if (std.mem.eql(u8, action_str, "clear_screen")) return .clear_screen;
    if (std.mem.eql(u8, action_str, "dump_layout")) return .dump_layout;
    if (std.mem.eql(u8, action_str, "dump_screen")) return .{ .dump_screen = .{ .file_path = null, .include_scrollback = false, .pane_id = null, .ansi = false } };
    if (std.mem.eql(u8, action_str, "save_session")) return .save_session;
    if (std.mem.eql(u8, action_str, "scroll_up")) return .scroll_up;
    if (std.mem.eql(u8, action_str, "scroll_down")) return .scroll_down;
    if (std.mem.eql(u8, action_str, "scroll_to_bottom")) return .scroll_to_bottom;
    if (std.mem.eql(u8, action_str, "scroll_to_top")) return .scroll_to_top;
    if (std.mem.eql(u8, action_str, "page_scroll_up")) return .page_scroll_up;
    if (std.mem.eql(u8, action_str, "page_scroll_down")) return .page_scroll_down;
    if (std.mem.eql(u8, action_str, "half_page_scroll_up")) return .half_page_scroll_up;
    if (std.mem.eql(u8, action_str, "half_page_scroll_down")) return .half_page_scroll_down;
    if (std.mem.eql(u8, action_str, "toggle_focus_fullscreen")) return .toggle_focus_fullscreen;
    if (std.mem.eql(u8, action_str, "toggle_pane_frames")) return .toggle_pane_frames;
    if (std.mem.eql(u8, action_str, "toggle_active_sync_tab")) return .toggle_active_sync_tab;
    if (std.mem.eql(u8, action_str, "toggle_explorer")) return .toggle_explorer;
    if (std.mem.eql(u8, action_str, "toggle_pane_embed_or_floating")) return .toggle_pane_embed_or_floating;
    if (std.mem.eql(u8, action_str, "toggle_floating_panes")) return .toggle_floating_panes;
    if (std.mem.eql(u8, action_str, "toggle_floating_panes_visibility")) return .toggle_floating_panes_visibility;
    if (std.mem.eql(u8, action_str, "toggle_floating_tile")) return .toggle_floating_tile;
    if (std.mem.eql(u8, action_str, "close_focus")) return .close_focus;
    if (std.mem.eql(u8, action_str, "undo_rename_pane")) return .undo_rename_pane;
    if (std.mem.eql(u8, action_str, "no_op")) return .no_op;
    if (std.mem.eql(u8, action_str, "go_to_next_tab")) return .go_to_next_tab;
    if (std.mem.eql(u8, action_str, "go_to_previous_tab")) return .go_to_previous_tab;
    if (std.mem.eql(u8, action_str, "close_tab")) return .close_tab;
    if (std.mem.eql(u8, action_str, "toggle_tab")) return .toggle_tab;
    if (std.mem.eql(u8, action_str, "undo_rename_tab")) return .undo_rename_tab;
    if (std.mem.eql(u8, action_str, "copy")) return .copy;
    if (std.mem.eql(u8, action_str, "confirm")) return .confirm;
    if (std.mem.eql(u8, action_str, "deny")) return .deny;
    if (std.mem.eql(u8, action_str, "toggle_mouse_mode")) return .toggle_mouse_mode;
    if (std.mem.eql(u8, action_str, "previous_swap_layout")) return .previous_swap_layout;
    if (std.mem.eql(u8, action_str, "next_swap_layout")) return .next_swap_layout;
    if (std.mem.eql(u8, action_str, "query_tab_names")) return .query_tab_names;
    if (std.mem.eql(u8, action_str, "break_pane")) return .break_pane;
    if (std.mem.eql(u8, action_str, "break_pane_right")) return .break_pane_right;
    if (std.mem.eql(u8, action_str, "break_pane_left")) return .break_pane_left;
    if (std.mem.eql(u8, action_str, "list_clients")) return .list_clients;
    if (std.mem.eql(u8, action_str, "list_panes")) return .{ .list_panes = .{} };
    if (std.mem.eql(u8, action_str, "list_tabs")) return .{ .list_tabs = .{} };
    if (std.mem.eql(u8, action_str, "current_tab_info")) return .{ .current_tab_info = .{} };
    if (std.mem.eql(u8, action_str, "toggle_pane_pinned")) return .toggle_pane_pinned;

    // ---- Simple no-arg actions (mirror the internal Action union) ----
    if (std.mem.eql(u8, action_str, "skip_confirm")) return .{ .skip_confirm = .{ .action = &skip_confirm_dummy } };
    if (std.mem.eql(u8, action_str, "toggle_group_marking")) return .toggle_group_marking;
    if (std.mem.eql(u8, action_str, "toggle_pane_in_group")) return .toggle_pane_in_group;
    if (std.mem.eql(u8, action_str, "show_floating_panes")) return .{ .show_floating_panes = .{ .tab_id = null } };
    if (std.mem.eql(u8, action_str, "hide_floating_panes")) return .{ .hide_floating_panes = .{ .tab_id = null } };
    if (std.mem.eql(u8, action_str, "are_floating_panes_visible")) return .{ .are_floating_panes_visible = .{ .tab_id = null } };

    // Simple pane-creation actions (no command; use `zeg run` for commands)
    if (std.mem.eql(u8, action_str, "new_tab")) return .{ .new_tab = .{ .tab_name = null, .tiled_layout = null, .floating_layouts = &.{}, .swap_tiled_layouts = &.{}, .swap_floating_layouts = &.{}, .should_change_focus_to_new_tab = true, .cwd = null, .initial_panes = &.{}, .first_pane_unblock_condition = null } };
    if (std.mem.eql(u8, action_str, "new_floating_pane")) return .{ .new_floating_pane = .{ .command = null, .pane_name = null, .coordinates = null, .near_current_pane = false, .tab_id = null } };
    if (std.mem.eql(u8, action_str, "new_stacked_pane")) return .{ .new_stacked_pane = .{ .command = null, .pane_name = null, .near_current_pane = false, .tab_id = null } };
    if (std.mem.eql(u8, action_str, "new_tiled_pane")) return .{ .new_tiled_pane = .{ .direction = null, .command = null, .pane_name = null, .near_current_pane = false, .borderless = null, .tab_id = null } };
    if (std.mem.eql(u8, action_str, "new_in_place_pane")) return .{ .new_in_place_pane = .{ .command = null, .pane_name = null, .near_current_pane = false, .pane_id_to_replace = null, .close_replaced_pane = false, .tab_id = null } };

    std.debug.print("zeg: unknown action '{s}', sending as no_op\n", .{action_str});
    return .no_op;
}

/// Parse a plugin configuration JSON string ({"key":"value",...}) into
/// StringMapEntry array. Returns an empty config on parse failure.
fn parsePluginConfiguration(allocator: std.mem.Allocator, json_str: ?[]const u8) utils.ipc.common.PluginUserConfiguration {
    const js = json_str orelse return .{};
    if (js.len == 0) return .{};

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, js, .{}) catch return .{};
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) return .{};

    var entries: std.ArrayList(utils.ipc.common.StringMapEntry) = .empty;
    var it = root.object.iterator();
    while (it.next()) |kv| {
        const key = allocator.dupe(u8, kv.key_ptr.*) catch continue;
        const value: []const u8 = switch (kv.value_ptr.*) {
            .string => |s| allocator.dupe(u8, s) catch continue,
            .integer => |n| std.fmt.allocPrint(allocator, "{d}", .{n}) catch continue,
            .float => |f| std.fmt.allocPrint(allocator, "{d}", .{f}) catch continue,
            .bool => |b| allocator.dupe(u8, if (b) "true" else "false") catch continue,
            else => allocator.dupe(u8, "") catch continue,
        };
        entries.append(allocator, .{ .key = key, .value = value }) catch {
            allocator.free(key);
            allocator.free(value);
            continue;
        };
    }
    return .{ .configuration = entries.toOwnedSlice(allocator) catch &.{} };
}

/// Ensure the server is running, spawning it if needed.
fn ensureServerRunning(allocator: std.mem.Allocator, exe_name: []const u8, opts: CliOptions) !void {
    if (canConnectToServer(opts.socket_path)) return;

    const socket_path_with_nul = try std.fmt.allocPrint(allocator, "{s}\x00", .{opts.socket_path});
    defer allocator.free(socket_path_with_nul);
    const socket = socket_path_with_nul[0 .. socket_path_with_nul.len - 1];

    const path_z: [*:0]const u8 = @ptrCast(socket_path_with_nul);
    _ = C.unlink(path_z);
    try spawnServer(allocator, exe_name, socket, opts);
    var retries: usize = 0;
    while (retries < 100) : (retries += 1) {
        if (canConnectToServer(socket)) {
            std.debug.print("zeg: started session '{s}'\n", .{sessionNameFromSocket(socket)});
            return;
        }
        _ = C.usleep(10000);
    }
    std.debug.print("zeg: server failed to start on socket {s}\n", .{socket});
    return error.ServerStartFailed;
}

/// Require an already-running session server (no implicit creation).
fn requireServerRunning(opts: CliOptions) !void {
    if (canConnectToServer(opts.socket_path)) return;
    const name = sessionNameFromSocket(opts.socket_path);
    std.debug.print("zeg: session '{s}' is not running\n", .{name});
    std.debug.print("  start/attach it first: zeg --session {s}\n", .{name});
    return error.NoActiveSession;
}


/// Probe an IPv4 TCP endpoint (used to verify a recorded gateway/port before
/// printing its URL).
fn canConnectTcp(ip: []const u8, port: u16) bool {
    const fd = C.socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return false;
    defer _ = C.close(fd);

    const SockAddrIn = extern struct {
        family: u16,
        port: u16,
        addr: u32,
        zero: [8]u8 = @splat(0),
    };
    const z_ip = std.heap.page_allocator.dupeSentinel(u8, ip, 0) catch return false;
    defer std.heap.page_allocator.free(z_ip);
    const net_addr = C.inet_addr(z_ip.ptr);
    if (net_addr == 0xFFFFFFFF) return false;
    const addr = SockAddrIn{
        .family = AF_INET,
        .port = std.mem.nativeToBig(u16, port),
        .addr = net_addr,
    };
    return C.connect(fd, &addr, @sizeOf(SockAddrIn)) == 0;
}


/// Kill ALL active zeg servers: scan the session socket directory (respecting
/// ZEG_SOCKET_DIR, default /tmp/zeg/) for *.sock files plus the legacy flat
/// socket path (/tmp/zeg.sock), then sweep remaining zeg processes.
/// Returns the number of servers actually killed.
fn killAllServers(allocator: std.mem.Allocator) usize {
    var killed: usize = 0;

    // Helper: scan a directory for socket files matching a predicate
    const scanDir = struct {
        fn scan(dir_path: []const u8, alloc: std.mem.Allocator, predicate: *const fn (name: []const u8) bool, killed_count: *usize) void {
            const z_dir = alloc.dupeSentinel(u8, dir_path, 0) catch return;
            defer alloc.free(z_dir);
            const dir = std.c.opendir(z_dir.ptr) orelse return;
            defer _ = std.c.closedir(dir);

            while (std.c.readdir(dir)) |entry| {
                const name_ptr: [*:0]const u8 = @ptrCast(&entry.name);
                const name = std.mem.sliceTo(name_ptr, 0);
                if (!predicate(name)) continue;
                const full_path = std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir_path, name }) catch continue;
                defer alloc.free(full_path);
                if (killOneServer(full_path)) {
                    killed_count.* += 1;
                }
            }
        }
    }.scan;

    // Primary: session socket directory (default /tmp/zeg/, override via ZEG_SOCKET_DIR).
    // Sockets are created under /tmp/zeg/ by main.zig, so that default dir is
    // always scanned; the env-configured dir is scanned too when different.
    if (utils.sessions.getSocketDir(allocator)) |sock_dir| {
        defer allocator.free(sock_dir);
        scanDir(sock_dir, allocator, &struct {
            fn p(name: []const u8) bool {
                return std.mem.endsWith(u8, name, ".sock");
            }
        }.p, &killed);
        if (!std.mem.eql(u8, sock_dir, "/tmp/zeg/")) {
            scanDir("/tmp/zeg", allocator, &struct {
                fn p(name: []const u8) bool {
                    return std.mem.endsWith(u8, name, ".sock");
                }
            }.p, &killed);
        }
    } else |_| {
        scanDir("/tmp/zeg", allocator, &struct {
            fn p(name: []const u8) bool {
                return std.mem.endsWith(u8, name, ".sock");
            }
        }.p, &killed);
    }

    // Legacy flat socket path (default /tmp/zeg.sock) — scan /tmp for zeg*.sock
    scanDir("/tmp", allocator, &struct {
        fn p(name: []const u8) bool {
            return std.mem.startsWith(u8, name, "zeg") and std.mem.endsWith(u8, name, ".sock");
        }
    }.p, &killed);

    // Sweep any remaining zeg server processes that may not have socket files.
    // Count them too so the caller never reports "no active sessions" after
    // having terminated a server whose socket could not be found.
    killed += killZegProcesses(allocator);

    return killed;
}

/// Delete ALL sessions: remove saved (resurrectable) session data from disk.
/// When `force` is true, running sessions are killed first (matching zeg's
/// `delete_all_sessions`, where `--force` kills live sessions before deleting).
/// Without force, saved sessions that are still running are left untouched.
/// Returns the number of sessions deleted (unique names, killed or data removed).
fn deleteAllSessions(allocator: std.mem.Allocator, force: bool) !usize {
    // Active sessions (live sockets)
    var active = try utils.sessions.getSessions(allocator);
    defer {
        for (active.items) |s| allocator.free(s.name);
        active.deinit(allocator);
    }

    // Resurrectable sessions (saved session data)
    var resurrectable = try utils.sessions.getResurrectableSessions(allocator);
    defer {
        for (resurrectable.items) |s| allocator.free(s.name);
        resurrectable.deinit(allocator);
    }

    const sock_dir = try utils.sessions.getSocketDir(allocator);
    defer allocator.free(sock_dir);

    // Track unique session names affected (killed or data removed).
    var affected = std.StringHashMap(void).init(allocator);
    defer affected.deinit();

    // With force: kill every running session first.
    if (force) {
        for (active.items) |as| {
            const socket_path = std.fmt.allocPrint(allocator, "{s}{s}.sock", .{ sock_dir, as.name }) catch continue;
            defer allocator.free(socket_path);
            if (killOneServer(socket_path)) {
                affected.put(as.name, {}) catch {};
            }
        }
    }

    // Remove saved data for resurrectable sessions (all if force, else only dead ones).
    for (resurrectable.items) |rs| {
        const is_active = for (active.items) |as| {
            if (std.mem.eql(u8, rs.name, as.name)) break true;
        } else false;
        if (!force and is_active) continue;
        utils.sessions.removeSessionData(rs.name);
        affected.put(rs.name, {}) catch {};
    }

    return affected.count();
}

/// Kill any remaining zeg **server** processes by scanning the process table.
///
/// Only true servers are matched (command contains `zeg` and the `server`
/// subcommand) — a broad match on `comm` used to also terminate clients and
/// even unrelated executables whose name happened to contain "zeg".
///
/// Returns the number of processes targeted, so callers that report a kill
/// count do not claim "no active sessions" after having killed one.
fn killZegProcesses(allocator: std.mem.Allocator) usize {
    const my_pid = C.getpid();

    // BusyBox `ps` (Alpine's default) has no `command` field and rejects the
    // whole command; `args` is accepted by both BusyBox and procps, and is
    // also the portable spelling on macOS.
    const stream = C.popen(@ptrCast("ps -eo pid,args\x00"), @ptrCast("r\x00")) orelse return 0;
    defer _ = C.pclose(stream);

    var pids = std.ArrayList(i32).empty;
    defer pids.deinit(allocator);

    var buf: [512]u8 = undefined;
    while (C.fgets(&buf, @intCast(buf.len), stream)) |_| {
        const line = std.mem.sliceTo(&buf, 0);
        if (line.len == 0 or line[0] == '\n') continue;
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) continue;
        // Parse "PID ARGS" — PID is first whitespace-delimited field
        var parts = std.mem.splitScalar(u8, trimmed, ' ');
        const pid_str = parts.first();
        const pid = std.fmt.parseInt(i32, pid_str, 10) catch continue;
        if (pid == my_pid) continue;
        const rest = parts.rest();
        if (std.mem.indexOf(u8, rest, "zeg") == null) continue;
        // Require the `server` subcommand so clients are left alone.
        if (std.mem.indexOf(u8, rest, " server") == null and !std.mem.endsWith(u8, rest, " server")) continue;
        pids.append(allocator, pid) catch continue;
    }

    for (pids.items) |pid| {
        _ = C.kill(pid, SIGTERM);
    }
    if (pids.items.len > 0) {
        _ = C.usleep(200000); // 200ms grace
    }
    for (pids.items) |pid| {
        if (C.kill(pid, 0) == 0) {
            _ = C.kill(pid, SIGKILL);
        }
    }
    return pids.items.len;
}


/// Capture the directory zeg was launched from. The server process inherits
/// the client's cwd, but `daemonize()` then chdir()s to `/`; panes must fall
/// back to this value so new shells do not start in the root directory.
/// Falls back to `$HOME` when `getcwd` fails.
fn captureInitialCwd(allocator: std.mem.Allocator) ?[]u8 {
    var buf: [4096]u8 = undefined;
    const p = C.getcwd(&buf, buf.len) orelse {
        if (std.c.getenv("HOME")) |h| return allocator.dupe(u8, std.mem.span(h)) catch null;
        return null;
    };
    const s = std.mem.span(p);
    // Never fall back to the root directory: an unavailable/launch-from-`/`
    // cwd is better served by the user's home directory.
    if (s.len == 0 or std.mem.eql(u8, s, "/")) {
        if (std.c.getenv("HOME")) |h| return allocator.dupe(u8, std.mem.span(h)) catch null;
        return null;
    }
    return allocator.dupe(u8, s) catch null;
}


pub fn main(minimal: std.process.Init.Minimal) !void {
    // Ignore SIGPIPE process-wide, matching the Rust runtime that zeg is
    // built on. Without this, a CLI client whose request races with server
    // shutdown (e.g. `zeg action quit`) is killed by signal 13 and exits 141.
    // PTY children reset the disposition to SIG_DFL before exec (pty.zig) so
    // shell pipelines keep normal SIGPIPE semantics.
    {
        const SIGPIPE: i32 = 13;
        const SIG_IGN: usize = 1;
        _ = C.signal(SIGPIPE, SIG_IGN);
    }

    if (builtin.mode == .debug) {
        // NOTE: `never_unmap` deliberately left off. The server is a
        // long-running process; keeping every freed page mapped makes RSS
        // grow without bound as allocations churn, which looks like a leak.
        // Leak detection at exit still works without it.
        //
        // `.backing_allocator` is mandatory here: DebugAllocator would
        // otherwise default to `std.heap.page_allocator`, which is the wrong
        // choice for WASM (and slower than malloc on native). `host_allocator`
        // resolves to `c_allocator` when libc is linked, `wasm_allocator` for
        // freestanding WASM, and page_allocator only as a last resort.
        // `thread_safe` is written out explicitly because `Server.allocator`
        // (this DebugAllocator) is shared by every worker thread.
        var da: std.heap.DebugAllocator(.{
            .never_unmap = false,
            .retain_metadata = false,
            .stack_trace_frames = 32,
            .thread_safe = true,
        }) = .{
            .backing_allocator = host_allocator,
        };
        const alloc = da.allocator();
        defer {
            const leaked = da.detectLeaks();
            _ = da.deinit();
            if (leaked > 0) {
                std.debug.print("[zeg] DebugAllocator: {d} memory leak(s) detected\n", .{leaked});
            }
        }
        return mainInner(alloc, minimal);
    } else {
        // Release builds must not dump a Zig stack trace for user-facing
        // argument/validation errors. Most paths already printed a helpful
        // message; keep a one-line fallback for errors that did not.
        mainInner(host_allocator, minimal) catch |err| {
            std.debug.print("zeg: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
    }
}

/// Free option slices that parseArgs allocated, used when an early error
/// prevents dispatch from taking ownership.
fn freeOptionSlices(allocator: std.mem.Allocator, opts: CliOptions) void {
    switch (opts.mode) {
        .cli_action => |ca| if (ca.args.len > 0) allocator.free(ca.args),
        .cli_run => |r| if (r.cmd_args.len > 0) allocator.free(r.cmd_args),
        .cli_subscribe => |a| if (a.pane_ids.len > 0) allocator.free(a.pane_ids),
        else => {},
    }
}

/// Pick a session name from the built-in name pool that is not used by any
/// live or saved session. Returns owned memory.
fn pickUnusedSessionName(allocator: std.mem.Allocator) ![]u8 {
    var used = std.StringHashMap(void).init(allocator);
    defer used.deinit();
    if (utils.sessions.listSessions(allocator)) |list_const| {
        var list = list_const;
        defer {
            for (list.items) |entry| allocator.free(entry.name);
            list.deinit(allocator);
        }
        for (list.items) |entry| used.put(entry.name, {}) catch {};
    } else |_| {}

    var seed_dummy: u8 = 0;
    const seed = (@as(u64, @intCast(@max(0, C.time(null)))) << 32) ^
        @as(u64, @intCast(C.getpid())) ^
        @as(u64, @intFromPtr(&seed_dummy));
    var prng = std.Random.DefaultPrng.init(seed);
    const start = prng.random().intRangeLessThan(usize, 0, utils.session_names.count);
    var i: usize = 0;
    while (i < utils.session_names.count) : (i += 1) {
        const name = utils.session_names.getName((start + i) % utils.session_names.count);
        if (!used.contains(name)) return allocator.dupe(u8, name);
    }
    return std.fmt.allocPrint(allocator, "{s}-{d}", .{
        utils.session_names.getName(start),
        C.getpid(),
    });
}

/// Resolve the target session for a CLI command that was invoked without
/// `--session`/`--socket`:
///   1. `ZEG_SESSION_NAME` (inside a pane shell);
///   2. the only live session, if exactly one is running;
///   3. a fresh name drawn from the built-in name pool (never "default").
/// Multiple live sessions require an explicit `--session`.
fn resolveImplicitSession(
    allocator: std.mem.Allocator,
    opts: *CliOptions,
    socket_buf: []u8,
    allow_create: bool,
) !void {
    if (opts.session_name != null or opts.socket_explicit) return;

    const env_name: ?[]const u8 = blk: {
        if (std.c.getenv("ZEG_SESSION_NAME")) |v| {
            const n = std.mem.span(v);
            if (n.len > 0) break :blk n;
        }
        break :blk null;
    };
    if (env_name) |name| {
        // The env string is process-stable; keep it in opts for messages.
        opts.session_name = name;
        opts.socket_path = std.fmt.bufPrint(socket_buf, "{s}{s}.sock", .{ cli_types.socket_dir, name }) catch opts.socket_path;
        return;
    }

    const sessions = listLiveSessions(allocator) catch |err| {
        std.debug.print("zeg: could not list sessions: {s}\n", .{@errorName(err)});
        return err;
    };
    defer {
        for (sessions) |s| {
            allocator.free(s.name);
            allocator.free(s.socket_path);
            if (s.title.len > 0) allocator.free(s.title);
        }
        allocator.free(sessions);
    }

    if (sessions.len == 1) {
        const path = sessions[0].socket_path;
        if (path.len > socket_buf.len) return error.SocketPathTooLong;
        @memcpy(socket_buf[0..path.len], path);
        opts.socket_path = socket_buf[0..path.len];
        return;
    }
    if (sessions.len > 1) {
        std.debug.print("zeg: multiple sessions are running; select one with -s/--session:\n", .{});
        for (sessions) |s| {
            std.debug.print("  {s} ({s})\n", .{ s.name, if (s.client_count == 0) "detached" else "attached" });
        }
        return error.SessionNameRequired;
    }

    if (!allow_create) {
        // zeg's action/run/edit/plugin/pipe/subscribe/watch require an
        // existing session; they do not create one implicitly.
        std.debug.print("zeg: no active sessions. Start/attach one first:\n", .{});
        std.debug.print("  zeg --session <name>\n", .{});
        return error.NoActiveSession;
    }

    const name = try pickUnusedSessionName(allocator);
    defer allocator.free(name);
    opts.socket_path = std.fmt.bufPrint(socket_buf, "{s}{s}.sock", .{ cli_types.socket_dir, name }) catch {
        return error.SocketPathTooLong;
    };
}

fn mainInner(alloc: std.mem.Allocator, minimal: std.process.Init.Minimal) !void {
    // Configure file logging before any diagnostics run. Honours
    // `ZEG_LOG_LEVEL` (trace|debug|info|warn|error|off) and `ZEG_LOG_STDERR`.
    utils.logging.init();

    var args_iter = std.process.Args.Iterator.init(minimal.args);
    defer args_iter.deinit();

    // Save executable name for potential server spawning
    const exe_name = args_iter.next() orelse "zeg";

    // `zeg <SUBCOMMAND> --help` — the subcommand parsers do not inspect
    // `--help`, so handle it centrally here.
    {
        var scan = std.process.Args.Iterator.init(minimal.args);
        _ = scan.next(); // argv[0]
        var want_help = false;
        var help_cmd: ?[]const u8 = null;
        while (scan.next()) |arg| {
            // Everything after `--` belongs to a spawned command; never treat
            // its arguments as our own flags.
            if (std.mem.eql(u8, arg, "--")) break;
            if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
                want_help = true;
                continue;
            }
            if (help_cmd == null and isKnownCommand(arg)) help_cmd = arg;
        }
        // `zeg help ...` is already handled by parseArgs; only short-circuit
        // when `-h/--help` appears somewhere in the command line.
        if (want_help) {
            if (help_cmd) |c| {
                if (!printCommandHelp(c)) printHelp();
            } else {
                printHelp();
            }
            return;
        }
    }

    var opts = parseArgs(alloc, &args_iter) catch |err| {
        if (err == error.MissingSocketPath) {
            std.debug.print("zeg: --socket requires a path argument\n", .{});
        } else if (err == error.MissingSessionName) {
            std.debug.print("zeg: -n/-s/--session requires a name argument\n", .{});
        } else if (err == error.MissingConfigPath) {
            std.debug.print("zeg: -c/--config requires a path argument\n", .{});
        } else if (err == error.MissingConfigDir) {
            std.debug.print("zeg: --config-dir requires a path argument\n", .{});
        } else if (err == error.MissingDataDir) {
            std.debug.print("zeg: --data-dir requires a path argument\n", .{});
        } else if (err == error.MissingUrl) {
            std.debug.print("zeg: --url requires a share URL argument (or - for stdin)\n", .{});
        } else if (err == error.MissingToken) {
            std.debug.print("zeg: --token requires a token argument\n", .{});
        } else if (err == error.MissingCaCert) {
            std.debug.print("zeg: --ca-cert requires a file path\n", .{});
        } else if (err == error.MissingLayoutPath) {
            std.debug.print("zeg: -l/--layout requires a layout name or .kdl file\n", .{});
        }
        // CLI usage errors: the parser already printed a specific message, so
        // exit 2 (like clap/zeg) instead of dumping an error + stack trace.
        switch (err) {
            error.MissingValue,
            error.MissingArgument,
            error.ConflictingFlags,
            error.UnknownOption,
            error.InvalidPort,
            error.UnsupportedWebOption,
            error.FileTreeSessionTarget,
            => std.process.exit(2),
            else => {},
        }
        return err;
    };

    // `-l/--layout` selects the KDL layout for the content area of a session
    // this command creates.
    // Resolve to an absolute path here because spawned servers daemonize and
    // chdir to `/`; existing sessions simply ignore the flag.
    var layout_path_owned: ?[]u8 = null;
    defer if (layout_path_owned) |p| alloc.free(p);
    if (opts.layout) |spec| {
        const may_create_session = switch (opts.mode) {
            .client, .attach, .server, .cli_options => true,
            else => false,
        };
        if (may_create_session) {
            const source = resolveLayoutSource(alloc, spec, opts.config_dir) catch |err| switch (err) {
                error.LayoutNotFound => {
                    std.debug.print(
                        "zeg: layout '{s}' not found (use a built-in name, an existing .kdl file, or a name under <config-dir>/layouts/)\n",
                        .{spec},
                    );
                    return err;
                },
                else => return err,
            };
            switch (source) {
                .default => {},
                .builtin => |name| opts.layout_preset = name,
                .file => |path| {
                    layout_path_owned = path;
                    opts.layout_path = path;
                },
            }
        }
    }

    // `--debug` raises the log level for this process (and, for a
    // client-spawned server, is forwarded to it).
    if (opts.debug) utils.logging.setLevel(.debug);

    // Per-user socket directory: sessions are isolated between system users
    // (another account cannot list or connect to this user's sessions).
    cli_types.socket_dir = utils.sessions.getSocketDir(std.heap.c_allocator) catch "/tmp/zeg/";

    // Resolve the effective socket when `--socket` was not given: the
    // session-specific socket for `-s/--session NAME`, else the per-user
    // default socket (used by CLI commands).
    var default_socket_buf: [256]u8 = undefined;
    var session_socket_buf: [256]u8 = undefined;
    if (!opts.socket_explicit) {
        if (opts.session_name) |sname| {
            opts.socket_path = std.fmt.bufPrint(&session_socket_buf, "{s}{s}.sock", .{ cli_types.socket_dir, sname }) catch DEFAULT_SOCKET;
        } else if (opts.mode == .server) {
            // A server hosts exactly one session, whose name is derived from
            // its socket path. Picking a name here would make `zeg server`
            // implicitly create a session, so require an explicit target and
            // let the client (attach/run/...) create the session instead.
            std.debug.print("zeg: server requires --socket <PATH> (or -s/--session <NAME>)\n", .{});
            std.process.exit(2);
        } else {
            opts.socket_path = std.fmt.bufPrint(&default_socket_buf, "{s}default.sock", .{cli_types.socket_dir}) catch DEFAULT_SOCKET;
        }
    }

    // CLI control commands need a target session. Without --session/--socket,
    // prefer the current pane's session, then the only live session, then a
    // fresh name from the built-in name pool. Never spawn "default".
    var implicit_socket_buf: [256]u8 = undefined;
    {
        const needs_session = switch (opts.mode) {
            .cli_subscribe, .cli_pipe, .cli_action, .cli_run, .cli_edit, .cli_plugin, .cli_options, .cli_watch => true,
            else => false,
        };
        if (needs_session) {
            // `options` falls through to client creation in zeg; all other
            // control commands require an existing session.
            const allow_create = opts.mode == .cli_options;
            resolveImplicitSession(alloc, &opts, &implicit_socket_buf, allow_create) catch |err| {
                freeOptionSlices(alloc, opts);
                return err;
            };
        }
    }

    // Refuse nested sessions: panes launched by a zeg session export `ZEG=0`,
    // so starting/attaching a session from inside one would nest multiplexers.
    // CLI control commands (action/run/ls/...) remain available.
    if (std.c.getenv("ZEG") != null) {
        switch (opts.mode) {
            .client, .attach => {
                std.debug.print("zeg: already inside a zeg session; refusing to start a nested one.\n", .{});
                std.debug.print("     Detach with Ctrl+q twice (or Ctrl+o then d), or run a CLI command such as `zeg action ...`.\n", .{});
                std.process.exit(1);
            },
            else => {},
        }
    }

    switch (opts.mode) {
        .help => {
            printHelp();
        },
        .help_command => |name| {
            if (!printCommandHelp(name)) printHelp();
        },
        .version => {
            stdoutPrint("zeg {s}\n", .{VERSION});
        },
        .update => |update_opts| {
            utils.upgrade.run(alloc, update_opts) catch |err| {
                std.debug.print("zeg update: error: {}\n", .{err});
                return err;
            };
        },
        .setup => |setup_cmd| {
            const setup_ctx: utils.setup.SetupContext = .{
                .allocator = alloc,
                .config_dir = opts.config_dir,
                .config_file = opts.config,
                .data_dir = opts.data_dir,
            };
            // Bootstrap `~/.config/zeg/config.kdl` (or the --config/--config-dir
            // path) before every setup action, so the command that exists to
            // tell users about their config also creates it. Never overwrites.
            setup_cmd.ensureConfig(setup_ctx);
            setup_cmd.fromCli() catch |err| {
                std.debug.print("zeg setup: error: {}\n", .{err});
                return err;
            };
            setup_cmd.fromCliWithOptions(setup_ctx) catch |err| {
                std.debug.print("zeg setup: error: {}\n", .{err});
                return err;
            };
        },
        .list_sessions => |ls| {
            var sessions_list = utils.sessions.listSessions(alloc) catch {
                std.debug.print("No sessions found.\n", .{});
                return;
            };
            defer {
                for (sessions_list.items) |s| alloc.free(s.name);
                sessions_list.deinit(alloc);
            }

            if (sessions_list.items.len == 0) {
                std.debug.print("No active zeg sessions found.\n", .{});
                return;
            }

            // Sort by age: newest first by default, oldest first with --reverse.
            std.mem.sortUnstable(utils.sessions.SessionEntry, sessions_list.items, ls.reverse, struct {
                fn lessThan(reverse: bool, a: utils.sessions.SessionEntry, b: utils.sessions.SessionEntry) bool {
                    if (a.is_dead != b.is_dead) return a.is_dead;
                    if (reverse) return a.age_seconds > b.age_seconds;
                    return a.age_seconds < b.age_seconds;
                }
            }.lessThan);

            const current: []const u8 = blk: {
                if (std.c.getenv("ZEG_SESSION_NAME")) |v| break :blk std.mem.span(v);
                break :blk "";
            };

            for (sessions_list.items) |s| {
                if (ls.short) {
                    stdoutPrint("{s}\n", .{s.name});
                    continue;
                }

                // For a live session ask its server how many *other* clients
                // are attached (so `zeg ls` can show attached vs detached) and
                // what its cosmetic title is (shown as `name: title`).
                var state: []const u8 = "";
                var title: []const u8 = "";
                var status_owned: ?SessionStatus = null;
                defer if (status_owned) |st| st.deinit(alloc);
                if (!s.is_dead) {
                    var sock_buf: [256]u8 = undefined;
                    const sock = std.fmt.bufPrint(&sock_buf, "{s}{s}.sock", .{ cli_types.socket_dir, s.name }) catch null;
                    if (sock) |sp| {
                        status_owned = querySessionStatus(alloc, sp);
                        if (status_owned) |st| {
                            state = if (st.client_count == 0) "detached" else "attached";
                            title = st.title;
                        } else {
                            state = "detached";
                        }
                    }
                }

                var label_buf: [256]u8 = undefined;
                const label: []const u8 = if (title.len > 0)
                    (std.fmt.bufPrint(&label_buf, "{s}: {s}", .{ s.name, title }) catch s.name)
                else
                    s.name;

                const is_current = current.len > 0 and std.mem.eql(u8, s.name, current);
                var age_buf: [32]u8 = undefined;
                const age_str = formatDuration(s.age_seconds, &age_buf);

                if (ls.no_formatting) {
                    if (s.is_dead) {
                        stdoutPrint("{s} [Created {s} ago] (EXITED - attach to resurrect)\n", .{ label, age_str });
                    } else {
                        stdoutPrint("{s} [Created {s} ago] ({s}){s}\n", .{
                            label,
                            age_str,
                            state,
                            if (is_current) " (current)" else "",
                        });
                    }
                } else if (s.is_dead) {
                    stdoutPrint("\x1b[32;1m{s}\x1b[m [Created \x1b[35;1m{s}\x1b[m ago] (\x1b[31;1mEXITED\x1b[m - attach to resurrect)\n", .{ label, age_str });
                } else {
                    const state_color: []const u8 = if (std.mem.eql(u8, state, "attached")) "\x1b[33;1m" else "\x1b[32;1m";
                    stdoutPrint("\x1b[32;1m{s}\x1b[m [Created \x1b[35;1m{s}\x1b[m ago] ({s}{s}\x1b[m){s}\n", .{
                        label,
                        age_str,
                        state_color,
                        state,
                        if (is_current) " (current)" else "",
                    });
                }
            }
        },
        .kill_session => |target| {
            if (target) |name| {
                stdoutPrint("Killing session '{s}'...\n", .{name});
                // Construct socket path: use custom --socket if set, otherwise <cli_types.socket_dir>/<name>.sock
                var socket_buf: [256]u8 = undefined;
                const socket = if (opts.socket_explicit)
                    opts.socket_path
                else
                    std.fmt.bufPrint(&socket_buf, "{s}{s}.sock", .{ cli_types.socket_dir, name }) catch opts.socket_path;
                _ = sendNamedKillSession(socket, name, true);
            } else if (opts.session_name != null or opts.socket_explicit) {
                stdoutPrint("Killing current session...\n", .{});
                _ = killOneServer(opts.socket_path);
            } else {
                // No NAME and no explicit target: list sessions and act on the
                // focused row (d/k), like the bare-`zeg` picker.
                promptSessionAction(alloc, .kill);
            }
        },
        .delete_session => |ds| {
            if (ds.target) |name| {
                stdoutPrint("Deleting session '{s}'...\n", .{name});
                // Kill the server if running
                var socket_buf: [256]u8 = undefined;
                const socket = std.fmt.bufPrint(&socket_buf, "{s}{s}.sock", .{ cli_types.socket_dir, name }) catch opts.socket_path;
                if (canConnectToServer(socket)) {
                    _ = killOneServer(socket);
                }
                // Clean up saved session data
                utils.sessions.removeSessionData(name);
                stdoutPrint("Session '{s}' deleted.\n", .{name});
            } else if (opts.session_name == null and !opts.socket_explicit) {
                // No NAME and no explicit target: list live and EXITED
                // sessions and act on the focused row (d/k).
                promptSessionAction(alloc, .delete);
            } else {
                if (!ds.force) {
                    stdoutPrint("Are you sure you want to delete the current session? Use --force to confirm.\n", .{});
                    return;
                }
                stdoutPrint("Deleting current session...\n", .{});
                _ = killOneServer(opts.socket_path);
                // Best-effort: extract session name from default socket path
                if (std.mem.startsWith(u8, opts.socket_path, cli_types.socket_dir) and
                    std.mem.endsWith(u8, opts.socket_path, ".sock"))
                {
                    const name = opts.socket_path[cli_types.socket_dir.len .. opts.socket_path.len - ".sock".len];
                    if (name.len > 0) utils.sessions.removeSessionData(name);
                }
                stdoutPrint("Session deleted.\n", .{});
            }
        },
        .kill_all_sessions => |yes| {
            if (!yes) {
                stdoutPrint("Are you sure you want to kill ALL sessions? Use --yes/-y to confirm.\n", .{});
                std.process.exit(1);
            }
            const killed = killAllServers(alloc);
            if (killed == 0) {
                std.debug.print("No active zeg sessions found.\n", .{});
                std.process.exit(1);
            }
            stdoutPrint("Killed {d} session(s).\n", .{killed});
        },
        .delete_all_sessions => |das| {
            if (!das.yes) {
                stdoutPrint("Are you sure you want to delete ALL sessions? Use --yes/-y to confirm.\n", .{});
                std.process.exit(1);
            }
            const deleted = deleteAllSessions(alloc, das.force) catch |err| {
                std.debug.print("zeg: error deleting sessions: {}\n", .{err});
                std.process.exit(1);
            };
            if (deleted == 0) {
                stdoutPrint("No sessions to delete.\n", .{});
            } else {
                stdoutPrint("Deleted {d} session(s).\n", .{deleted});
            }
        },
        .attach => |a| {
            if (a.url) |remote_url| {
                const mouse_mode = resolveMouseMode(alloc, opts);
                client_root.remote.attachRemote(alloc, .{
                    .url = remote_url,
                    .token = a.token,
                    .ca_cert = a.ca_cert,
                    .insecure = a.insecure,
                    .trust_remote = a.trust_remote,
                }, mouse_mode) catch |err| {
                    switch (err) {
                        error.InvalidShareUrl, error.UnsupportedUrlScheme, error.MissingSessionInUrl, error.InvalidSessionName, error.MissingShareToken => {
                            std.debug.print("zeg: invalid share URL or missing token ({s})\n", .{@errorName(err)});
                            std.debug.print("  usage: zeg attach '<share-url>'   (the URL must include ?session=NAME#token=TOKEN)\n", .{});
                        },
                        error.CaCertOpenFailed => std.debug.print("zeg: could not open --ca-cert file\n", .{}),
                        error.CaCertInvalid => std.debug.print("zeg: --ca-cert file contains no valid certificates\n", .{}),
                        error.CaBundleFailed => std.debug.print("zeg: could not load the system CA bundle\n", .{}),
                        error.HandshakeRejected => std.debug.print("zeg: remote gateway rejected the WebSocket upgrade (check the URL/token)\n", .{}),
                        error.HandshakeWriteFailed, error.HandshakeReadFailed => std.debug.print("zeg: could not complete the WebSocket handshake\n", .{}),
                        error.ConnectFailed => std.debug.print(
                            "zeg: cannot connect to the remote gateway (connection refused or unreachable)\n" ++
                                "  check the URL host/port and that `zeg web --serve` (or `zeg web --login`) is running there\n",
                            .{},
                        ),
                        else => std.debug.print("zeg: remote attach failed: {s}\n", .{@errorName(err)}),
                    }
                    std.process.exit(1);
                };
                return;
            }
            // Find the socket to connect to:
            //   (1) If a session name was given, use <cli_types.socket_dir>/<name>.sock
            //   (2) Otherwise every live session (attached or detached, one
            //       or many) is listed and the user picks one; the last entry
            //       creates a new session.
            //   (3) If no running session exists, fall back to spawning a
            //       new server with a random session name.
            var socket_buf: [256]u8 = undefined;
            var session_name: ?[]const u8 = null;
            var new_name_owned: ?[]u8 = null;
            defer if (new_name_owned) |n| alloc.free(n);
            const socket: []const u8 = blk: {
                // An explicit --socket always wins: attach to that server
                // instead of scanning the socket dir or creating a random session.
                if (opts.socket_explicit) {
                    session_name = if (a.session) |n| n else opts.session_name;
                    break :blk opts.socket_path;
                }
                if (a.session) |name| {
                    session_name = name;
                    break :blk std.fmt.bufPrint(&socket_buf, "{s}{s}.sock", .{ cli_types.socket_dir, name }) catch opts.socket_path;
                }
                if (opts.session_name) |name| {
                    // `-s NAME` was resolved to a socket path at startup.
                    session_name = name;
                    break :blk opts.socket_path;
                }
                // A layout only applies to a new session: skip the session
                // picker and create one directly.
                if (opts.layout_preset != null or opts.layout_path != null) {
                    new_name_owned = try pickUnusedSessionName(alloc);
                    session_name = new_name_owned.?;
                    break :blk std.fmt.bufPrint(&socket_buf, "{s}{s}.sock", .{ cli_types.socket_dir, new_name_owned.? }) catch opts.socket_path;
                }
                if (chooseBareSession(alloc, &socket_buf)) |s| {
                    session_name = null; // no switch_session — reattach to active session
                    break :blk s;
                }
                // No running session found — draw an unused name from the
                // built-in pool (never "default"). runClient will send
                // switch_session with this name.
                new_name_owned = try pickUnusedSessionName(alloc);
                session_name = new_name_owned.?;
                break :blk std.fmt.bufPrint(&socket_buf, "{s}{s}.sock", .{ cli_types.socket_dir, new_name_owned.? }) catch opts.socket_path;
            };

            if (!canConnectToServer(socket)) {
                const path_z: [*:0]const u8 = @ptrCast(try alloc.dupeSentinel(u8, socket, 0));
                defer alloc.free(path_z[0 .. socket.len + 1]);
                _ = C.unlink(path_z);
                spawnServer(alloc, exe_name, socket, opts) catch |err| {
                    std.debug.print("zeg: failed to start server: {}\n", .{err});
                    return err;
                };
                var retries: usize = 0;
                while (retries < 100) : (retries += 1) {
                    if (canConnectToServer(socket)) break;
                    _ = C.usleep(10000);
                }
                if (!canConnectToServer(socket)) {
                    std.debug.print("zeg: server failed to start on socket {s}\n", .{socket});
                    return error.ServerStartFailed;
                }
            } else if (opts.layout_preset != null or opts.layout_path != null) {
                std.debug.print("zeg: --layout applies only when creating a new session; attaching to the existing one\n", .{});
            }
            client_root.runClient(alloc, socket, session_name, resolveMouseMode(alloc, opts)) catch |err| {
                std.debug.print("zeg: client error: {}\n", .{err});
                std.debug.print("Tip: List live sessions with 'zeg ls', then attach with 'zeg attach <name>'\n", .{});
                return err;
            };
        },
        .cli_subscribe => |args| {
            try requireServerRunning(opts);
            var pane_ids: std.ArrayList([]const u8) = .empty;
            defer pane_ids.deinit(alloc);
            for (args.pane_ids) |pid| try pane_ids.append(alloc, pid);
            const format: client_root.SubscribeFormat = if (args.format_str) |f| blk: {
                if (std.mem.eql(u8, f, "json")) break :blk .json;
                if (std.mem.eql(u8, f, "raw")) break :blk .raw;
                std.debug.print("zeg subscribe: invalid --format '{s}' (expected raw or json)\n", .{f});
                return error.InvalidFormat;
            } else .raw;
            try client_root.startSubscribeClient(alloc, opts.socket_path, .{
                .pane_id = pane_ids.items,
                .scrollback = args.scrollback,
                .ansi = args.ansi,
                .format = format,
            });
            // args.pane_ids is an owned slice from parseArgs — free after use.
            alloc.free(args.pane_ids);
        },
        .cli_pipe => |a| {
            if (a.pipe_id == null and a.plugin == null) {
                std.debug.print("zeg pipe: requires --pipe-id or --plugin\n", .{});
                return error.MissingPipeTarget;
            }
            try requireServerRunning(opts);
            const action = utils.ipc.Action{ .cli_pipe = .{
                .pipe_id = a.pipe_id orelse "",
                .name = a.name,
                .payload = a.payload,
                .args = parsePluginConfiguration(alloc, a.pipe_args).configuration,
                .plugin = a.plugin,
                .configuration = parsePluginConfiguration(alloc, a.configuration).configuration,
                .launch_new = false,
                .skip_cache = false,
                .floating = if (a.floating) true else null,
                .in_place = if (a.in_place) true else null,
                .cwd = a.cwd,
                .pane_title = a.name,
            } };
            try client_root.pipeClient(alloc, opts.socket_path, action);
        },
        .cli_action => |ca_const| {
            var ca = ca_const;
            defer alloc.free(ca.args);
            if (ca.args.len == 0) {
                std.debug.print("zeg action: requires an action name\n", .{});
                std.debug.print("Usage: zeg action <ACTION> [FLAGS] (see 'zeg help action')\n", .{});
                return error.MissingAction;
            }
            try requireServerRunning(opts);
            // Preferred (zeg-compatible) syntax:
            //   zeg action new-pane --name build -- cargo build
            //   zeg action go-to-tab 2
            // Parser allocations (key bytes, config maps, layouts) live in an
            // arena that is released once the message has been sent.
            var action_arena = std.heap.ArenaAllocator.init(alloc);
            defer action_arena.deinit();
            const clap_action: ?utils.ipc.Action = utils.cli_action.parse(action_arena.allocator(), ca.args) catch |err| {
                const msg: []const u8 = switch (err) {
                    error.UnknownOption => "unknown option (see 'zeg help action')",
                    error.MissingArgument => "missing required argument (see 'zeg help action')",
                    error.InvalidArgument => "invalid argument value (see 'zeg help action')",
                    error.UnsupportedAction => "this action is not implemented yet (see 'zeg help action')",
                    else => @errorName(err),
                };
                std.debug.print("zeg action {s}: {s}\n", .{ ca.action, msg });
                return err;
            };
            if (clap_action) |action| {
                try client_root.individualMessagesClient(alloc, opts.socket_path, action);
                return;
            }
            // Legacy/internal colon syntax: `zeg action write_chars:hello`.
            var action = parseCliAction(ca.action);
            if (action == .no_op and !std.mem.eql(u8, ca.action, "no_op")) {
                std.debug.print("zeg action: unknown action '{s}'\n", .{ca.action});
                std.debug.print("Try 'zeg help action' for the list of actions.\n", .{});
                return error.UnknownAction;
            }
            // Apply query flags so `zeg action list-panes --json --all` works.
            for (ca.args[1..]) |flag| {
                if (std.mem.eql(u8, flag, "--json")) {
                    ca.output_json = true;
                } else if (std.mem.eql(u8, flag, "--tab") or std.mem.eql(u8, flag, "-t")) {
                    ca.show_tab = true;
                } else if (std.mem.eql(u8, flag, "--command") or std.mem.eql(u8, flag, "-c")) {
                    ca.show_command = true;
                } else if (std.mem.eql(u8, flag, "--state") or std.mem.eql(u8, flag, "-s")) {
                    ca.show_state = true;
                } else if (std.mem.eql(u8, flag, "--geometry") or std.mem.eql(u8, flag, "-g")) {
                    ca.show_geometry = true;
                } else if (std.mem.eql(u8, flag, "--dimensions") or std.mem.eql(u8, flag, "-d")) {
                    ca.show_dimensions = true;
                } else if (std.mem.eql(u8, flag, "--panes") or std.mem.eql(u8, flag, "-p")) {
                    ca.show_panes = true;
                } else if (std.mem.eql(u8, flag, "--layout") or std.mem.eql(u8, flag, "-l")) {
                    ca.show_layout = true;
                } else if (std.mem.eql(u8, flag, "--all") or std.mem.eql(u8, flag, "-a")) {
                    ca.show_all = true;
                }
            }
            switch (action) {
                .list_panes => action = .{ .list_panes = .{
                    .show_tab = ca.show_tab,
                    .show_command = ca.show_command,
                    .show_state = ca.show_state,
                    .show_geometry = ca.show_geometry,
                    .show_all = ca.show_all,
                    .output_json = ca.output_json,
                } },
                .list_tabs => action = .{ .list_tabs = .{
                    .show_state = ca.show_state,
                    .show_dimensions = ca.show_dimensions,
                    .show_panes = ca.show_panes,
                    .show_layout = ca.show_layout,
                    .show_all = ca.show_all,
                    .output_json = ca.output_json,
                } },
                .current_tab_info => action = .{ .current_tab_info = .{ .output_json = ca.output_json } },
                else => {},
            }
            try client_root.individualMessagesClient(alloc, opts.socket_path, action);
        },
        .cli_run => |r| {
            if (r.command.len == 0) {
                std.debug.print("zeg run: requires a command to run\n", .{});
                std.debug.print("Usage: zeg run [OPTIONS] -- <COMMAND> [ARGS...]\n", .{});
                return error.MissingCommand;
            }
            try requireServerRunning(opts);
            if (r.args.floating and r.args.in_place) {
                std.debug.print("zeg run: --floating conflicts with --in-place\n", .{});
                return error.ConflictingFlags;
            }
            if (r.args.in_place or r.args.stacked) {
                if (r.args.direction != null) {
                    std.debug.print("zeg run: --direction cannot be combined with --in-place/--stacked\n", .{});
                    return error.ConflictingFlags;
                }
            }
            if (r.args.in_place and r.args.close_replaced_pane) {
                // Supported: closes the replaced pane once the new one exits.
            } else if (r.args.close_replaced_pane) {
                std.debug.print("zeg run: --close-replaced-pane requires --in-place\n", .{});
                return error.ConflictingFlags;
            }
            const dir = parseIpcDirection(r.args.direction) catch {
                std.debug.print("zeg run: invalid --direction '{s}' (expected left|right|up|down)\n", .{r.args.direction.?});
                return error.InvalidDirection;
            };
            // Rust resolves a relative/absent --cwd against the client's cwd.
            const cwd_alloc: ?[]const u8 = if (r.args.cwd) |c| try alloc.dupe(u8, c) else currentDirAlloc(alloc);
            defer if (cwd_alloc) |c| alloc.free(c);
            var coords: ?utils.ipc.common.FloatingPaneCoordinates = null;
            if (r.args.x != null or r.args.y != null or r.args.width != null or r.args.height != null or
                r.args.pinned_value != null or r.args.borderless != null)
            {
                coords = .{
                    .x = if (r.args.x) |v| parseFloatingCoordinate(v) catch {
                        std.debug.print("zeg run: invalid --x '{s}' (expected an integer or percent)\n", .{v});
                        return error.InvalidCoordinate;
                    } else null,
                    .y = if (r.args.y) |v| parseFloatingCoordinate(v) catch {
                        std.debug.print("zeg run: invalid --y '{s}' (expected an integer or percent)\n", .{v});
                        return error.InvalidCoordinate;
                    } else null,
                    .width = if (r.args.width) |v| parseFloatingCoordinate(v) catch {
                        std.debug.print("zeg run: invalid --width '{s}' (expected an integer or percent)\n", .{v});
                        return error.InvalidCoordinate;
                    } else null,
                    .height = if (r.args.height) |v| parseFloatingCoordinate(v) catch {
                        std.debug.print("zeg run: invalid --height '{s}' (expected an integer or percent)\n", .{v});
                        return error.InvalidCoordinate;
                    } else null,
                    .pinned = r.args.pinned_value,
                    .borderless = r.args.borderless,
                };
                if (!r.args.floating and
                    (r.args.x != null or r.args.y != null or r.args.width != null or
                        r.args.height != null or r.args.pinned_value != null))
                {
                    std.debug.print("zeg run: --x/--y/--width/--height/--pinned require --floating\n", .{});
                    return error.ConflictingFlags;
                }
            }
            const run_cmd: utils.ipc.common.RunCommandAction = .{
                .command = r.command,
                .args = r.cmd_args,
                .cwd = cwd_alloc,
                .direction = dir,
                // Zig names this field after zeg's "hold the pane open on
                // close"; `--close-on-exit` means the opposite.
                .hold_on_close = !r.args.close_on_exit,
                .hold_on_start = r.args.start_suspended,
            };
            const blocking = r.args.block_until_closes or r.args.block_until_exit_success or
                r.args.block_until_exit_failure or r.args.block_until_exit;
            const action: utils.ipc.Action = if (blocking)
                .{ .new_blocking_pane = .{
                    .placement = if (r.args.floating)
                        .{ .floating = coords orelse .{} }
                    else if (r.args.in_place)
                        .{ .in_place = .{
                            .pane_id_to_replace = null,
                            .close_replaced_pane = r.args.close_replaced_pane,
                            .borderless = r.args.borderless,
                        } }
                    else if (r.args.stacked)
                        .{ .stacked_with_options = .{ .pane_id_to_stack_under = null, .borderless = r.args.borderless } }
                    else
                        .{ .tiled_with_options = .{ .direction = dir, .borderless = r.args.borderless } },
                    .pane_name = r.args.name,
                    .command = run_cmd,
                    .unblock_condition = if (r.args.block_until_exit_success) .on_exit_success else if (r.args.block_until_exit_failure) .on_exit_failure else .on_any_exit,
                    .near_current_pane = r.args.near_current_pane,
                    .tab_id = r.args.tab_id,
                } }
            else if (r.args.floating)
                .{ .new_floating_pane = .{
                    .command = run_cmd,
                    .pane_name = r.args.name,
                    .coordinates = coords,
                    .near_current_pane = r.args.near_current_pane,
                    .tab_id = r.args.tab_id,
                } }
            else if (r.args.in_place)
                .{ .new_in_place_pane = .{
                    .command = run_cmd,
                    .pane_name = r.args.name,
                    .near_current_pane = r.args.near_current_pane,
                    .pane_id_to_replace = null,
                    .close_replaced_pane = r.args.close_replaced_pane,
                    .tab_id = r.args.tab_id,
                } }
            else if (r.args.stacked)
                .{ .new_stacked_pane = .{
                    .command = run_cmd,
                    .pane_name = r.args.name,
                    .near_current_pane = r.args.near_current_pane,
                    .tab_id = r.args.tab_id,
                } }
            else
                .{ .new_tiled_pane = .{
                    .direction = dir,
                    .command = run_cmd,
                    .pane_name = r.args.name,
                    .near_current_pane = r.args.near_current_pane,
                    .borderless = r.args.borderless,
                    .tab_id = r.args.tab_id,
                } };
            if (r.args.start_suspended) {
                std.debug.print("zeg run: --start-suspended is not implemented yet; starting immediately\n", .{});
            }
            try client_root.individualMessagesClient(alloc, opts.socket_path, action);
            // cmd_args was allocated in parseArgs — free after the action is sent.
            alloc.free(r.cmd_args);
        },
        .cli_edit => |e| {
            if (e.file.len == 0) {
                std.debug.print("zeg edit: requires a file path\n", .{});
                std.debug.print("Usage: zeg edit [OPTIONS] <FILE>\n", .{});
                return error.MissingFile;
            }
            try requireServerRunning(opts);
            // Pane that launched this edit (shell or file-tree); the screen
            // thread stacks beside it when the target role is missing.
            const source_pane: ?u32 = if (std.c.getenv("ZEG_PANE_ID")) |value| blk: {
                const pane = utils.cli_action.parsePaneId(std.mem.span(value)) orelse break :blk null;
                break :blk switch (pane) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
            } else null;
            const stacked = e.args.in_place or e.args.stacked or e.args.target_role != null;
            if (e.args.floating and stacked) {
                std.debug.print("zeg edit: --floating conflicts with --in-place/--stacked/--target-role\n", .{});
                return error.ConflictingFlags;
            }
            if (stacked and e.args.direction != null) {
                std.debug.print("zeg edit: --direction cannot be combined with --in-place/--stacked/--target-role\n", .{});
                return error.ConflictingFlags;
            }
            const dir = parseIpcDirection(e.args.direction) catch {
                std.debug.print("zeg edit: invalid --direction '{s}' (expected left|right|up|down)\n", .{e.args.direction.?});
                return error.InvalidDirection;
            };
            const cwd_alloc: ?[]const u8 = if (e.args.cwd) |c| try alloc.dupe(u8, c) else null;
            defer if (cwd_alloc) |c| alloc.free(c);
            var coords: ?utils.ipc.common.FloatingPaneCoordinates = null;
            if (e.args.x != null or e.args.y != null or e.args.width != null or e.args.height != null or
                e.args.pinned_value != null or e.args.borderless != null)
            {
                coords = .{
                    .x = if (e.args.x) |v| parseFloatingCoordinate(v) catch {
                        std.debug.print("zeg edit: invalid --x '{s}'\n", .{v});
                        return error.InvalidCoordinate;
                    } else null,
                    .y = if (e.args.y) |v| parseFloatingCoordinate(v) catch {
                        std.debug.print("zeg edit: invalid --y '{s}'\n", .{v});
                        return error.InvalidCoordinate;
                    } else null,
                    .width = if (e.args.width) |v| parseFloatingCoordinate(v) catch {
                        std.debug.print("zeg edit: invalid --width '{s}'\n", .{v});
                        return error.InvalidCoordinate;
                    } else null,
                    .height = if (e.args.height) |v| parseFloatingCoordinate(v) catch {
                        std.debug.print("zeg edit: invalid --height '{s}'\n", .{v});
                        return error.InvalidCoordinate;
                    } else null,
                    .pinned = e.args.pinned_value,
                    .borderless = e.args.borderless,
                };
                if (!e.args.floating and
                    (e.args.x != null or e.args.y != null or e.args.width != null or
                        e.args.height != null or e.args.pinned_value != null))
                {
                    std.debug.print("zeg edit: --x/--y/--width/--height/--pinned require --floating\n", .{});
                    return error.ConflictingFlags;
                }
            }
            const payload: utils.ipc.common.OpenFilePayload = .{
                .file_to_open = e.file,
                .line_number = if (e.args.line_number) |n| @as(?u32, @intCast(n)) else null,
                .cwd = cwd_alloc,
            };
            const action = utils.ipc.Action{ .edit_file = .{
                .payload = payload,
                .direction = dir,
                .floating = e.args.floating,
                .in_place = stacked,
                .close_replaced_pane = e.args.close_replaced_pane,
                .start_suppressed = e.args.start_suspended,
                .coordinates = coords,
                .near_current_pane = e.args.near_current_pane,
                .tab_id = e.args.tab_id,
                .target_role = e.args.target_role,
                .source_pane = source_pane,
            } };
            try client_root.individualMessagesClient(alloc, opts.socket_path, action);
        },
        .cli_file_tree => |ft| {
            if (opts.session_name != null or opts.socket_explicit) {
                std.debug.print(
                    "zeg file-tree: cannot target a session (-s/--session or --socket); run it inside a zeg pane\n",
                    .{},
                );
                std.process.exit(2);
            }
            file_tree.run(alloc, .{
                .root = ft.root,
                .target_role = ft.target_role,
                .quit_enabled = !ft.no_quit,
            }) catch |err| switch (err) {
                error.NotInsideZegPane => std.process.exit(2),
                else => return err,
            };
        },
        .cli_plugin => |args| {
            const raw_plugin = args.plugin orelse {
                std.debug.print("zeg plugin: requires a plugin name or URL\n", .{});
                return error.MissingPlugin;
            };
            try requireServerRunning(opts);
            // Resolve plugin aliases from the config file: `plugins { alias
            // location="..." }` lets `zeg plugin <alias>` map to a built-in
            // tag, a local file or a remote URL.
            var runtime_opt: ?utils.input.config.RuntimeConfig = null;
            defer if (runtime_opt) |*rt| rt.deinit();
            var plugin_name: []const u8 = raw_plugin;
            if (!std.mem.startsWith(u8, raw_plugin, "http://") and
                !std.mem.startsWith(u8, raw_plugin, "https://") and
                !std.mem.startsWith(u8, raw_plugin, "file:"))
            {
                if (resolveConfigPath(alloc, opts)) |cfg_path| {
                    defer alloc.free(cfg_path);
                    runtime_opt = utils.input.config.loadRuntimeConfigFromPath(alloc, cfg_path);
                }
                if (runtime_opt) |*rt| {
                    if (rt.pluginAlias(raw_plugin)) |loc| {
                        plugin_name = utils.input.plugins.stripBuiltinScheme(loc);
                    }
                }
            }
            const is_http = std.mem.startsWith(u8, plugin_name, "https://") or std.mem.startsWith(u8, plugin_name, "http://");
            const is_file = std.mem.startsWith(u8, plugin_name, "file:");
            // Built-in tags ("tab-bar", "status-bar", ...) resolve to a .wasm
            // path next to the executable or in the plugin data dir. Resolve
            // here so the CLI works even without a running server-side resolver.
            var resolved_tag_path: ?[]const u8 = null;
            defer if (resolved_tag_path) |p| alloc.free(p);
            if (!is_http and !is_file) {
                const exe_dir: ?[]const u8 = blk: {
                    if (std.fs.path.dirname(exe_name)) |d| {
                        const Realpath = struct {
                            extern "c" fn realpath(path: [*:0]const u8, resolved: [*]u8) ?[*:0]u8;
                        };
                        const d_z = alloc.dupeSentinel(u8, d, 0) catch break :blk alloc.dupe(u8, d) catch null;
                        defer alloc.free(d_z);
                        var rbuf: [4096]u8 = undefined;
                        if (Realpath.realpath(d_z.ptr, &rbuf)) |rp| {
                            break :blk alloc.dupe(u8, std.mem.span(rp)) catch null;
                        }
                        break :blk alloc.dupe(u8, d) catch null;
                    }
                    break :blk null;
                };
                defer if (exe_dir) |d| alloc.free(d);
                resolved_tag_path = utils.input.plugins.resolvePluginTag(alloc, plugin_name, exe_dir);
            }
            const plugin_location = utils.ipc.common.RunPluginLocationData{
                .location_type = if (is_http)
                    .remote
                else if (is_file or resolved_tag_path != null)
                    .file
                else
                    .zeg,
                .file_path = if (is_file) plugin_name["file:".len..] else resolved_tag_path,
                .zeg_tag = if (!is_http and !is_file and resolved_tag_path == null)
                    .{ .tag = plugin_name }
                else
                    null,
                .remote_url = if (is_http) plugin_name else null,
            };
            const run_plugin = utils.ipc.common.RunPlugin{
                .location = plugin_location,
                .configuration = parsePluginConfiguration(alloc, args.configuration),
                .initial_cwd = args.cwd,
            };
            const plugin_ref = utils.ipc.common.RunPluginOrAlias{ .plugin = run_plugin };
            const action = utils.ipc.Action{ .launch_or_focus_plugin = .{
                .plugin = plugin_ref,
                .should_float = args.floating,
                .move_to_focused_tab = false,
                .should_open_in_place = args.in_place,
                .close_replaced_pane = false,
                .skip_cache = args.skip_cache,
                .tab_id = null,
            } };
            try client_root.individualMessagesClient(alloc, opts.socket_path, action);
        },
        .cli_watch => |session| {
            // Resolve `<NAME>` to <cli_types.socket_dir>/<NAME>.sock (unless --socket was
            // given explicitly), so `zeg watch <name>` targets that session.
            var socket_buf: [256]u8 = undefined;
            var watch_opts = opts;
            if (session) |name| {
                if (!opts.socket_explicit) {
                    watch_opts.socket_path = std.fmt.bufPrint(&socket_buf, "{s}{s}.sock", .{ cli_types.socket_dir, name }) catch opts.socket_path;
                }
            }
            try requireServerRunning(watch_opts);
            // No progress banner: like zeg's `watch`, the client's output is
            // the streamed pane contents and belongs on stdout (handled by the
            // CLI client), with nothing interleaved on stderr.
            const msg: utils.ipc.ClientToServerMsg = .{ .attach_watcher_client = .{
                .terminal_size = .{ .cols = 80, .rows = 24 },
                .is_web_client = false,
            } };
            try client_root.startCliClient(alloc, watch_opts.socket_path, msg, true);
        },
        .web_gateway => |g| {
            // Standalone multi-session gateway: one port, session picked by
            // the URL (`/ws/<session>` or `/ws?session=...`).
            // No session server is started here; the gateway connects to the
            // target session's existing Unix socket.
            // Precedence: CLI flag > config.kdl > built-in default.
            var cfg = resolveWebGatewayDefaults(alloc, opts);
            defer cfg.deinit(alloc);
            // Advertised address (nginx/frp front end). Display only: binding
            // still uses --ip/--port.
            var public_owned: ?[]u8 = null;
            defer if (public_owned) |p| alloc.free(p);
            if (g.public_url orelse cfg.public_url) |raw| {
                public_owned = utils.web_url.normalizeBase(alloc, raw) catch {
                    std.debug.print(
                        "zeg web: invalid public address '{s}' (expected host[:port] or http(s)://host[:port][/prefix])\n",
                        .{raw},
                    );
                    std.process.exit(2);
                };
            }
            // Path prefix the reverse proxy keeps in the URL (`/user/<uid>`).
            // Explicit --base-path wins; otherwise the path part of the public
            // URL doubles as the prefix, so one setting advertises and serves
            // the same address. Empty = served at the root.
            var base_owned: ?[]u8 = null;
            defer if (base_owned) |b| alloc.free(b);
            const raw_base: []const u8 = g.base_path orelse
                (if (public_owned) |b| utils.web_url.basePathOf(b) else "");
            base_owned = utils.web_url.normalizeBasePath(alloc, raw_base) catch {
                std.debug.print(
                    "zeg web: invalid --base-path '{s}' (expected a path prefix such as /user/alice)\n",
                    .{raw_base},
                );
                std.process.exit(2);
            };

            const resolved_ip: []const u8 = g.ip orelse cfg.ip orelse "127.0.0.1";
            const resolved_port: u16 = g.port orelse cfg.port orelse DEFAULT_WEB_GATEWAY_PORT;

            // Per-tenant signed portal auth (P1). `--login` writes the default
            // key file; a missing file keeps the legacy mode only on loopback.
            var default_auth_path: ?[]u8 = null;
            defer if (default_auth_path) |p| alloc.free(p);
            const auth_path: []const u8 = g.auth_key_file orelse cfg.auth_key_file orelse blk: {
                default_auth_path = server_root.web.defaultGatewayAuthPath(alloc) catch null;
                break :blk default_auth_path orelse "";
            };
            // The key set is a secret: refuse a group/world-readable file
            // instead of quietly trusting it (see docs/frp-security.md).
            const serve_io = std.Io.Threaded.global_single_threaded.io();
            const auth_keys_owned: ?[]u8 = if (auth_path.len > 0 and
                (Io.Dir.accessAbsolute(serve_io, auth_path, .{}) catch null) != null)
            blk: {
                checkSecretFileMode(serve_io, auth_path) catch |err| {
                    std.debug.print(
                        "zeg web: gateway did not start — {s} must be readable by you only ({s})\n" ++
                            "  fix it with: chmod 600 {s}\n",
                        .{ auth_path, @errorName(err), auth_path },
                    );
                    std.process.exit(2);
                };
                break :blk Io.Dir.cwd().readFileAlloc(
                    serve_io,
                    auth_path,
                    alloc,
                    .limited(1 << 20),
                ) catch null;
            } else null;
            defer if (auth_keys_owned) |k| alloc.free(k);
            // Signed portal auth follows the deployment: a machine that ran
            // `zeg web --login` has a `gateway-auth.key` and its traffic comes
            // through frp, so the MAC is mandatory; a self-hosted / LAN
            // gateway without a key keeps working with session tokens alone.
            //   1. explicit CLI flag (either direction) wins,
            //   2. then `web_auth_require_signed` in config.kdl,
            //   3. else: required iff a key file exists.
            // Binding a non-loopback address without it prints the warning
            // below; use `--require-signed-auth` to force it on a LAN host.
            const require_signed = g.require_signed_auth orelse
                (cfg.require_signed_auth orelse (auth_keys_owned != null));
            const trusted_proxy_cidrs = g.trusted_proxy_cidrs orelse cfg.trusted_proxy_cidrs;
            if (require_signed and auth_keys_owned == null) {
                std.debug.print(
                    "zeg web: --require-signed-auth (or web_auth_require_signed true) needs a\n" ++
                        "  readable key file, but {s} is missing;\n" ++
                        "  run `zeg web --login` again, pass --auth-key-file <PATH>, or drop the\n" ++
                        "  requirement for a token-only gateway\n",
                    .{auth_path},
                );
                std.process.exit(2);
            }
            if (!isLoopbackBind(resolved_ip) and (auth_keys_owned == null or !require_signed)) {
                // The gateway still starts, but it disables POST /sessions and
                // the token-less portal path. The browser demo binds 0.0.0.0
                // and relies on its fixed session token, so refusing to start
                // here would break it.
                std.debug.print(
                    "zeg web: warning: binding {s} without signed portal auth;\n" ++
                        "  POST /sessions and the token-less portal path will be disabled\n",
                    .{resolved_ip},
                );
            }
            if (!g.foreground) {
                // Daemonizing is the default: say what happened before the
                // child takes over (its own banner goes to /dev/null).
                std.debug.print(
                    "zeg web: gateway started in the background on {s}:{d}\n" ++
                        "  `zeg web --status` prints its URLs, `zeg web --logout` stops it\n" ++
                        "  `zeg web --serve --no-daemonize` keeps it in the foreground\n",
                    .{ resolved_ip, resolved_port },
                );
                daemonize();
            }
            // Terminal cap: CLI > config.kdl (`web_max_connections`, written
            // by `--login` from the portal plan) > unlimited. The gateway
            // enforces it precisely; the portal no longer guesses from frps
            // connection counts.
            const max_connections: u32 = g.max_connections orelse cfg.max_connections orelse 0;
            const gw_opts: server_root.web.GatewayOptions = .{
                .ip = resolved_ip,
                .port = resolved_port,
                .socket_dir = cli_types.socket_dir,
                .public_url = public_owned,
                .base_path = base_owned orelse "",
                // `POST /sessions` spawns `<exe> web --session <name> --up`
                // with this path, so a gateway started as `/opt/zeg` or via a
                // symlink creates sessions with the same binary.
                .exe_path = exe_name,
                .auth_keys = auth_keys_owned,
                .require_signed_auth = require_signed,
                .trusted_proxy_cidrs = trusted_proxy_cidrs,
                .max_connections = max_connections,
            };
            server_root.web.runGateway(alloc, gw_opts) catch |err| {
                // The library already logged the reason (ABI mismatch, bad key
                // set, missing key, bind failure). Print one line instead of a
                // stack trace for a configuration error.
                std.debug.print("zeg web: gateway did not start: {s}\n", .{@errorName(err)});
                std.process.exit(1);
            };
        },
        .cli_web_install => |a| {
            try runWebInstall(alloc, opts, a);
        },
        .cli_web_login => |a| {
            try runWebLogin(alloc, opts, a);
        },
        .cli_web_logout => |a| {
            try runWebLogout(alloc, opts, a);
        },
        .cli_web_session => |a| {
            try runWebSessionChannel(alloc, exe_name, opts, a);
        },
        .upload => |up| {
            runUpload(alloc, opts, up);
        },
        .cli_web => |a| {
            // `zeg web --status`: **read-only**. It reports the gateway address
            // and, for every live (active or detached) session, whether that
            // session's web channel is on — with the page/ws URLs — or off,
            // with the command that enables it. It never creates a token, never
            // starts a channel and does not require a running gateway; EXITED
            // sessions are not listed.
            var cfg = resolveWebGatewayDefaults(alloc, opts);
            defer cfg.deinit(alloc);
            const fallback_ip: []const u8 = cfg.ip orelse "127.0.0.1";
            const fallback_port: u16 = cfg.port orelse DEFAULT_WEB_GATEWAY_PORT;

            // The recorded `gateway.state` knows the real bind address, the
            // public URL and whether a gateway is up; `--ip/--port` override the
            // probe target, `--public-url` the advertised base.
            var gw_ip_owned: ?[]u8 = null;
            defer if (gw_ip_owned) |ip| alloc.free(ip);
            var gw_public_owned: ?[]u8 = null;
            defer if (gw_public_owned) |u| alloc.free(u);
            var gw_ip: []const u8 = fallback_ip;
            var gw_port: u16 = fallback_port;

            if (server_root.web.readGatewayState(alloc)) |gw| {
                gw_ip_owned = gw.ip;
                gw_port = gw.port;
                gw_public_owned = gw.public_url;
            }
            if (gw_ip_owned) |ip| {
                gw_ip = if (std.mem.eql(u8, ip, "0.0.0.0") or std.mem.eql(u8, ip, "::"))
                    "127.0.0.1"
                else
                    ip;
            }
            if (a.web_ip) |ip| gw_ip = ip;
            if (a.web_port) |port| gw_port = port;

            var gateway_ok = canConnectTcp(gw_ip, gw_port);
            if (!gateway_ok and canConnectTcp(fallback_ip, fallback_port)) {
                // State file missing/stale (e.g. gateway started before this
                // version): fall back to the configured/default address.
                gw_ip = fallback_ip;
                gw_port = fallback_port;
                gateway_ok = true;
            }

            // Advertised base URL: CLI > the running gateway's recorded value >
            // config. A `web_public_url` derived from the kept credential is
            // only valid while the tunnel is up; after `--logout` status falls
            // back to the loopback address just like `zeg web --up` does.
            const tunnel_live = tunnelConnected(alloc, opts, a);
            const cred_public = server_root.web.credentialPublicUrl(alloc, null);
            defer if (cred_public) |p| alloc.free(p);
            const cfg_public_derived = cfg.public_from_credential or blk: {
                const configured = cfg.public_url orelse break :blk false;
                const cred = cred_public orelse break :blk false;
                break :blk std.mem.eql(
                    u8,
                    std.mem.trimEnd(u8, configured, "/"),
                    std.mem.trimEnd(u8, cred, "/"),
                );
            };
            const cfg_public_ok = cfg.public_url != null and
                (!cfg_public_derived or tunnel_live);
            var page_base_owned: ?[]u8 = null;
            defer if (page_base_owned) |p| alloc.free(p);
            const public_raw: ?[]const u8 = a.web_public_url orelse gw_public_owned orelse
                (if (cfg_public_ok) cfg.public_url else null);
            if (public_raw) |raw| {
                page_base_owned = utils.web_url.normalizeBase(alloc, raw) catch {
                    std.debug.print(
                        "zeg web: invalid public address '{s}' (expected host[:port] or http(s)://host[:port][/prefix])\n",
                        .{raw},
                    );
                    std.process.exit(2);
                };
            }
            var page_base_buf: [512]u8 = undefined;
            const page_base: []const u8 = page_base_owned orelse
                (std.fmt.bufPrint(&page_base_buf, "http://{s}:{d}", .{ gw_ip, gw_port }) catch "http://127.0.0.1:2010");

            if (gateway_ok) {
                stdoutPrint("zeg web: gateway {s}/\n", .{page_base});
            } else {
                stdoutPrint("zeg web: gateway {s}/ (not reachable)\n", .{page_base});
                stdoutPrint("  start it with: zeg web --serve --ip {s} --port {d}\n", .{ fallback_ip, fallback_port });
            }

            var matched = false;
            if (utils.sessions.getSessions(alloc)) |sessions_const| {
                var sessions = sessions_const;
                defer {
                    for (sessions.items) |si| alloc.free(si.name);
                    sessions.deinit(alloc);
                }

                if (opts.session_name) |want| {
                    var exists = false;
                    for (sessions.items) |si| {
                        if (std.mem.eql(u8, si.name, want)) {
                            exists = true;
                            break;
                        }
                    }
                    if (!exists) {
                        stdoutPrint("zeg web: session '{s}' is not running (EXITED sessions are not listed)\n", .{want});
                        std.process.exit(1);
                    }
                }

                for (sessions.items) |si| {
                    if (opts.session_name) |want| {
                        if (!std.mem.eql(u8, si.name, want)) continue;
                    }
                    matched = true;
                    stdoutPrint("  {s}\n", .{si.name});
                    if (readWebToken(alloc, si.name)) |tok| {
                        defer alloc.free(tok);
                        stdoutPrint("    web: on\n", .{});
                        const page_url: ?[]u8 = utils.web_url.pageUrl(alloc, page_base, si.name, tok) catch null;
                        defer if (page_url) |u| alloc.free(u);
                        const ws_url: ?[]u8 = utils.web_url.wsUrl(alloc, page_base, si.name, tok) catch null;
                        defer if (ws_url) |u| alloc.free(u);
                        if (page_url) |u| stdoutPrint("      page: {s}\n", .{u});
                        if (ws_url) |u| stdoutPrint("      ws:   {s}\n", .{u});
                    } else {
                        stdoutPrint("    web: off  (enable: zeg web --session {s} --up)\n", .{si.name});
                    }
                }
            } else |_| {
                stdoutPrint("  (could not list sessions)\n", .{});
            }

            if (!matched) {
                stdoutPrint("  (no active/detached sessions)\n", .{});
                stdoutPrint("  start/attach one first: zeg --session <name>\n", .{});
            }
        },
        .cli_web_tokens => |a| {
            // Login-token management. These commands are local file operations:
            // they never start or contact a web server. Tokens work with
            // `zeg web --serve` and (read-only ones) only allow watching.
            if (a.web_create_token or a.web_create_read_only_token) {
                cmdCreateWebToken(alloc, opts, a.web_token_name, a.web_create_read_only_token, a.web_public_url);
            } else if (a.web_revoke_token) |name| {
                cmdRevokeWebToken(name);
            } else if (a.web_revoke_all_tokens) {
                cmdRevokeAllWebTokens(alloc);
            } else if (a.web_list_tokens) {
                cmdListWebTokens(alloc);
            }
        },
        .list_aliases => {
            const allocator = alloc;
            // Resolve the config file path: --config, else --config-dir, else
            // the default config directory.
            const cfg_path_owned: ?[]u8 = blk: {
                if (opts.config) |cf| break :blk allocator.dupe(u8, cf) catch null;
                if (opts.config_dir) |cd| break :blk std.fmt.allocPrint(allocator, "{s}/config.kdl", .{cd}) catch null;
                const cd = utils.home.findDefaultConfigDir(allocator) orelse {
                    std.debug.print("Could not determine config directory.\n", .{});
                    return;
                };
                defer allocator.free(cd);
                break :blk std.fmt.allocPrint(allocator, "{s}/config.kdl", .{cd}) catch null;
            };
            if (cfg_path_owned == null) {
                std.debug.print("Could not determine config directory.\n", .{});
                return;
            }
            const cp = cfg_path_owned.?;
            defer allocator.free(cp);
            // Read config file (Zig 0.17: use C POSIX)
            const kdl_str = blk: {
                const z_path = allocator.dupeSentinel(u8, cp, 0) catch break :blk null;
                defer allocator.free(z_path);
                const fd = C.open(z_path, 0, 0); // O_RDONLY
                if (fd < 0) break :blk null;
                defer _ = C.close(fd);
                // Get file size
                const off = C.lseek(fd, 0, 2); // SEEK_END
                if (off < 0) break :blk null;
                _ = C.lseek(fd, 0, 0); // SEEK_SET
                const buf = allocator.alloc(u8, @as(usize, @intCast(off))) catch break :blk null;
                var total: usize = 0;
                while (total < buf.len) {
                    const n = C.read(fd, buf.ptr + total, buf.len - total);
                    if (n <= 0) break;
                    total += @as(usize, @intCast(n));
                }
                if (total < buf.len) {
                    allocator.free(buf);
                    break :blk null;
                }
                break :blk buf;
            };
            if (kdl_str == null) {
                std.debug.print("No config file found at {s}\n", .{cp});
                std.debug.print("  Create one and add a 'plugins' block to define aliases.\n", .{});
                return;
            }
            const kdl_content = kdl_str.?;
            defer allocator.free(kdl_content);
            // Parse the config and print the alias names of the `plugins`
            // block, one per line (matches zeg's `config.plugins.list()`,
            // which is what `__fish_complete_aliases` consumes).
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const nodes = utils.kdl.parse(arena.allocator(), kdl_content) catch {
                std.debug.print("No plugin aliases configured.\n", .{});
                return;
            };
            var found = false;
            for (nodes) |node| {
                if (!std.mem.eql(u8, node.name, "plugins")) continue;
                for (node.children) |plugin_node| {
                    stdoutPrint("{s}\n", .{plugin_node.name});
                    found = true;
                }
            }
            if (!found) {
                std.debug.print("No plugin aliases configured.\n", .{});
                std.debug.print("  Add a 'plugins {{ ... }}' block to your config.kdl to define aliases.\n", .{});
            }
        },
        .cli_options => |a| {
            if (a.option_key) |raw_key| {
                var key_buf: [64]u8 = undefined;
                const key = normalizeRuntimeOptionKey(&key_buf, raw_key) orelse {
                    std.debug.print("zeg options: invalid option name '{s}'\n", .{raw_key});
                    printSupportedRuntimeOptions();
                    return error.InvalidOption;
                };
                const raw_value = a.option_value orelse "";
                const value = canonicalRuntimeOptionValue(key, raw_value) catch |err| {
                    switch (err) {
                        error.UnsupportedOption => std.debug.print("zeg options: unsupported option '{s}'\n", .{key}),
                        error.InvalidOptionValue => std.debug.print("zeg options: invalid value for {s}: '{s}'\n", .{ key, raw_value }),
                    }
                    printSupportedRuntimeOptions();
                    return error.InvalidOption;
                };

                try ensureServerRunning(alloc, exe_name, opts);
                const msg: utils.ipc.ClientToServerMsg = .{ .set_config_option = .{
                    .key = key,
                    .value = value,
                } };
                try client_root.startCliClient(alloc, opts.socket_path, msg, false);
            } else {
                stdoutPrint("zeg options: runtime-only option setter (not written to config).\n", .{});
                printSupportedRuntimeOptions();
            }
        },
        .server => {
            // Capture the launch directory before daemonize() chdir()s to "/".
            const initial_cwd = captureInitialCwd(alloc);
            defer if (initial_cwd) |c| alloc.free(c);
            // Export our own executable directory so route threads can resolve
            // built-in plugin tags (e.g. `zeg plugin tab-bar`) even though they
            // don't see the main thread's argv.
            if (std.fs.path.dirname(exe_name)) |d| {
                const Realpath = struct {
                    extern "c" fn realpath(path: [*:0]const u8, resolved: [*]u8) ?[*:0]u8;
                };
                const d_z = alloc.dupeSentinel(u8, d, 0) catch null;
                defer if (d_z) |dz| alloc.free(dz);
                const abs: ?[]const u8 = if (d_z) |dz| blk: {
                    var rbuf: [4096]u8 = undefined;
                    if (Realpath.realpath(dz.ptr, &rbuf)) |rp| break :blk std.mem.span(rp);
                    break :blk d;
                } else null;
                if (abs) |a| {
                    const z = alloc.dupeSentinel(u8, a, 0) catch null;
                    if (z) |zp| {
                        defer alloc.free(zp);
                        const Setenv = struct {
                            extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: i32) i32;
                        };
                        _ = Setenv.setenv("ZEG_EXE_PATH", zp, 1);
                    }
                }
            }
            // Route this server's diagnostics to its own log files
            // (zeg-<session>.log / .stderr.log) so concurrent servers don't
            // interleave. Must run before daemonize() redirects stderr.
            if (std.mem.endsWith(u8, opts.socket_path, ".sock")) {
                const base = std.fs.path.basename(opts.socket_path);
                utils.logging.setSession(base[0 .. base.len - ".sock".len]);
            }
            if (!opts.no_daemon) {
                daemonize();
            }
            const server_config: server_root.server.ServerConfig = .{
                .config_dir = opts.config_dir,
                .config_file = opts.config,
                .data_dir = opts.data_dir,
                .clean = opts.clean,
                .initial_cwd = initial_cwd,
                .layout_name = opts.layout_preset,
                .layout_path = opts.layout_path,
            };
            var server = try server_root.server.Server.initWithLayout(alloc, opts.socket_path, server_config);
            defer server.deinit();
            try server.run();
        },
        .client => |c| {
            // Resolve the target session:
            //   (1) explicit `-s NAME` / `--socket PATH` → use it;
            //   (2) otherwise list every live session (attached or detached,
            //       one or many) and let the user pick one; the last entry
            //       creates a new session;
            //   (3) only create a new random session if none is running.
            var socket_buf: [256]u8 = undefined;
            var session_name: ?[]const u8 = null;
            var new_name_owned: ?[]u8 = null;
            defer if (new_name_owned) |n| alloc.free(n);
            const socket: []const u8 = blk: {
                if (opts.socket_explicit) {
                    session_name = if (c.session.len > 0) c.session else null;
                    break :blk opts.socket_path;
                }
                if (c.session.len > 0) {
                    session_name = c.session;
                    break :blk std.fmt.bufPrint(&socket_buf, "{s}{s}.sock", .{ cli_types.socket_dir, c.session }) catch opts.socket_path;
                }
                // A layout only applies to a new session: skip the session
                // picker and create one directly.
                if (opts.layout_preset != null or opts.layout_path != null) {
                    new_name_owned = try pickUnusedSessionName(alloc);
                    session_name = new_name_owned.?;
                    break :blk std.fmt.bufPrint(&socket_buf, "{s}{s}.sock", .{ cli_types.socket_dir, new_name_owned.? }) catch opts.socket_path;
                }
                if (chooseBareSession(alloc, &socket_buf)) |s| {
                    // Reattach without switch_session so the running PTYs and
                    // their scrollback are preserved.
                    session_name = null;
                    break :blk s;
                }
                new_name_owned = try pickUnusedSessionName(alloc);
                session_name = new_name_owned.?;
                break :blk std.fmt.bufPrint(&socket_buf, "{s}{s}.sock", .{ cli_types.socket_dir, new_name_owned.? }) catch opts.socket_path;
            };

            if (!canConnectToServer(socket)) {
                const path_z: [*:0]const u8 = @ptrCast(try alloc.dupeSentinel(u8, socket, 0));
                defer alloc.free(path_z[0 .. socket.len + 1]);
                _ = C.unlink(path_z);
                try spawnServer(alloc, exe_name, socket, opts);
                var retries: usize = 0;
                while (retries < 100) : (retries += 1) {
                    if (canConnectToServer(socket)) break;
                    _ = C.usleep(10000);
                }
                if (!canConnectToServer(socket)) {
                    std.debug.print("zeg: server failed to start on socket {s}\n", .{socket});
                    return error.ServerStartFailed;
                }
            } else if (opts.layout_preset != null or opts.layout_path != null) {
                std.debug.print("zeg: --layout applies only when creating a new session; attaching to the existing one\n", .{});
            }
            try client_root.runClient(alloc, socket, session_name, resolveMouseMode(alloc, opts));
        },
    }
}

// ===========================================================================
// Tests
// ===========================================================================

test "zeg main resolveLayoutSource 内置名称与缺失" {
    const alloc = std.testing.allocator;
    // `default` (any case) selects the built-in single-pane layout.
    try std.testing.expect(try resolveLayoutSource(alloc, "default", null) == .default);
    try std.testing.expect(try resolveLayoutSource(alloc, "DeFaUlT", null) == .default);
    // Built-in preset names are case-insensitive.
    const ide = try resolveLayoutSource(alloc, "IDE", null);
    try std.testing.expect(ide == .builtin);
    try std.testing.expectEqualStrings("ide", ide.builtin);
    const quad = try resolveLayoutSource(alloc, "Quad", null);
    try std.testing.expect(quad == .builtin);
    try std.testing.expectEqualStrings("quad", quad.builtin);
    // Unknown names fall through to files and fail.
    try std.testing.expectError(
        error.LayoutNotFound,
        resolveLayoutSource(alloc, "zeg-test-missing-layout-93f7c1", null),
    );
}

test "zeg main parseCliAction list-panes 连字符归一化" {
    const a = parseCliAction("list-panes");
    try std.testing.expect(a == .list_panes);
    const b = parseCliAction("list_panes");
    try std.testing.expect(b == .list_panes);
}

test "zeg main parseCliAction list-tabs current-tab-info" {
    try std.testing.expect(parseCliAction("list-tabs") == .list_tabs);
    try std.testing.expect(parseCliAction("current-tab-info") == .current_tab_info);
    try std.testing.expect(parseCliAction("list-clients") == .list_clients);
}

test "zeg main parseCliAction new-tab 可选名称" {
    const bare = parseCliAction("new-tab");
    try std.testing.expect(bare == .new_tab);
    try std.testing.expect(bare.new_tab.tab_name == null);

    const named = parseCliAction("new-tab:work");
    try std.testing.expect(named == .new_tab);
    try std.testing.expectEqualStrings("work", named.new_tab.tab_name.?);
}

test "zeg main parseCliAction 参数化 write_chars" {
    const a = parseCliAction("write_chars:hello");
    try std.testing.expect(a == .write_chars);
    try std.testing.expectEqualStrings("hello", a.write_chars.chars);
}

test "zeg main parseCliAction 未知动作 no_op" {
    try std.testing.expect(parseCliAction("definitely-not-an-action") == .no_op);
}

test "zeg main parseCliAction by_pane_id 定位变体" {
    const a = parseCliAction("focus_pane_by_pane_id:3");
    try std.testing.expect(a == .focus_pane_by_pane_id);
    try std.testing.expectEqual(@as(u32, 3), a.focus_pane_by_pane_id.pane_id.terminal);

    const b = parseCliAction("scroll_up_by_pane_id:2");
    try std.testing.expect(b == .scroll_up_by_pane_id);
    try std.testing.expectEqual(@as(u32, 2), b.scroll_up_by_pane_id.pane_id.terminal);

    const c = parseCliAction("close_focus_by_pane_id:5");
    try std.testing.expect(c == .close_focus_by_pane_id);
}

test "zeg main parseCliAction by_pane_id 带方向" {
    const a = parseCliAction("move_pane_by_pane_id:3:left");
    try std.testing.expect(a == .move_pane_by_pane_id);
    try std.testing.expect(a.move_pane_by_pane_id.direction == .left);

    const b = parseCliAction("resize_by_pane_id:3:right");
    try std.testing.expect(b == .resize_by_pane_id);
    try std.testing.expect(b.resize_by_pane_id.direction == .right);

    const c = parseCliAction("move_tab_by_tab_id:1:right");
    try std.testing.expect(c == .move_tab_by_tab_id);
    try std.testing.expectEqual(@as(u64, 1), c.move_tab_by_tab_id.id);
}

test "zeg main parseCliAction rename_pane_by_pane_id 两参数" {
    const a = parseCliAction("rename_pane_by_pane_id:3:my-pane");
    try std.testing.expect(a == .rename_pane_by_pane_id);
    try std.testing.expectEqualStrings("my-pane", a.rename_pane_by_pane_id.name);
    try std.testing.expectEqual(@as(u32, 3), a.rename_pane_by_pane_id.pane_id.terminal);
}

test "zeg main parseArgs l 等同 ls" {
    const alloc = std.testing.allocator;

    // `l` canonicalises to list-sessions so `--help` lookup works too.
    try std.testing.expectEqualStrings("list-sessions", canonicalCommand("l").?);

    {
        const argv = [_][*:0]const u8{ "zeg", "l" };
        var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
        defer iter.deinit();
        _ = iter.next(); // argv[0]
        const opts = try parseArgs(alloc, &iter);
        try std.testing.expect(opts.mode == .list_sessions);
    }

    {
        const argv = [_][*:0]const u8{ "zeg", "l", "--short" };
        var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
        defer iter.deinit();
        _ = iter.next(); // argv[0]
        const opts = try parseArgs(alloc, &iter);
        try std.testing.expect(opts.mode == .list_sessions);
        try std.testing.expect(opts.mode.list_sessions.short);
    }
}

test "zeg main parseArgs run --stacked 不吞掉命令" {
    const alloc = std.testing.allocator;
    const argv = [_][*:0]const u8{ "zeg", "run", "--stacked", "--name", "p", "--", "echo", "-n", "hi" };
    var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
    defer iter.deinit();
    _ = iter.next();
    const opts = try parseArgs(alloc, &iter);
    defer alloc.free(opts.mode.cli_run.cmd_args);
    try std.testing.expect(opts.mode == .cli_run);
    try std.testing.expect(opts.mode.cli_run.args.stacked);
    try std.testing.expectEqualStrings("p", opts.mode.cli_run.args.name.?);
    try std.testing.expectEqualStrings("echo", opts.mode.cli_run.command);
    try std.testing.expectEqual(@as(usize, 2), opts.mode.cli_run.cmd_args.len);
    try std.testing.expectEqualStrings("-n", opts.mode.cli_run.cmd_args[0]);
}

test "zeg main parseArgs run 浮窗坐标与阻塞标志" {
    const alloc = std.testing.allocator;
    const argv = [_][*:0]const u8{ "zeg", "run", "--floating", "--width", "50%", "--height=10", "--block-until-exit-success", "--", "true" };
    var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
    defer iter.deinit();
    _ = iter.next();
    const opts = try parseArgs(alloc, &iter);
    defer alloc.free(opts.mode.cli_run.cmd_args);
    try std.testing.expect(opts.mode.cli_run.args.floating);
    try std.testing.expectEqualStrings("50%", opts.mode.cli_run.args.width.?);
    try std.testing.expectEqualStrings("10", opts.mode.cli_run.args.height.?);
    try std.testing.expect(opts.mode.cli_run.args.block_until_exit_success);
    try std.testing.expectEqualStrings("true", opts.mode.cli_run.command);
}

test "zeg main parseArgs edit 行号与浮窗" {
    const alloc = std.testing.allocator;
    const argv = [_][*:0]const u8{ "zeg", "edit", "--line-number", "42", "--floating", "src/x.zig" };
    var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
    defer iter.deinit();
    _ = iter.next();
    const opts = try parseArgs(alloc, &iter);
    try std.testing.expect(opts.mode == .cli_edit);
    try std.testing.expectEqualStrings("src/x.zig", opts.mode.cli_edit.file);
    try std.testing.expectEqual(@as(?usize, 42), opts.mode.cli_edit.args.line_number);
    try std.testing.expect(opts.mode.cli_edit.args.floating);
}

test "zeg main parseArgs edit stacked 与 target-role" {
    const alloc = std.testing.allocator;
    const argv = [_][*:0]const u8{ "zeg", "edit", "--stacked", "--target-role", "editor", "src/x.zig" };
    var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
    defer iter.deinit();
    _ = iter.next();
    const opts = try parseArgs(alloc, &iter);
    try std.testing.expect(opts.mode == .cli_edit);
    try std.testing.expect(opts.mode.cli_edit.args.stacked);
    try std.testing.expectEqualStrings("editor", opts.mode.cli_edit.args.target_role.?);
}

test "zeg main parseArgs file-tree" {
    const alloc = std.testing.allocator;
    const argv = [_][*:0]const u8{ "zeg", "file-tree", "--root", "/tmp", "--target-role", "editor" };
    var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
    defer iter.deinit();
    _ = iter.next();
    const opts = try parseArgs(alloc, &iter);
    try std.testing.expect(opts.mode == .cli_file_tree);
    try std.testing.expectEqualStrings("/tmp", opts.mode.cli_file_tree.root);
    try std.testing.expectEqualStrings("editor", opts.mode.cli_file_tree.target_role);
    try std.testing.expect(!opts.mode.cli_file_tree.no_quit);
}

test "zeg main parseArgs file-tree --no-quit" {
    const alloc = std.testing.allocator;
    const argv = [_][*:0]const u8{ "zeg", "ft", "--no-quit", "--root", "/tmp" };
    var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
    defer iter.deinit();
    _ = iter.next();
    const opts = try parseArgs(alloc, &iter);
    try std.testing.expect(opts.mode == .cli_file_tree);
    try std.testing.expect(opts.mode.cli_file_tree.no_quit);
    try std.testing.expectEqualStrings("/tmp", opts.mode.cli_file_tree.root);
}

test "zeg main parseArgs file-tree 拒绝指定 session" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{ "-s", "-n", "--session", "--socket" };
    for (cases) |flag| {
        const flag_z = try alloc.dupeSentinel(u8, flag, 0);
        defer alloc.free(flag_z);
        const argv = [_][*:0]const u8{ "zeg", "file-tree", flag_z, "demo" };
        var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
        defer iter.deinit();
        _ = iter.next();
        try std.testing.expectError(error.FileTreeSessionTarget, parseArgs(alloc, &iter));
    }
}

test "zeg main parseArgs edit 未知选项报错" {
    const alloc = std.testing.allocator;
    const argv = [_][*:0]const u8{ "zeg", "edit", "--nope", "x" };
    var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
    defer iter.deinit();
    _ = iter.next();
    try std.testing.expectError(error.UnknownOption, parseArgs(alloc, &iter));
}

test "zeg main parseArgs subscribe 滚动缓冲与 pane id" {
    const alloc = std.testing.allocator;
    const argv = [_][*:0]const u8{ "zeg", "subscribe", "--pane-id", "terminal_1", "-p", "2", "--scrollback", "5", "--ansi", "--format", "json" };
    var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
    defer iter.deinit();
    _ = iter.next();
    const opts = try parseArgs(alloc, &iter);
    defer alloc.free(opts.mode.cli_subscribe.pane_ids);
    try std.testing.expect(opts.mode == .cli_subscribe);
    try std.testing.expectEqual(@as(?u32, 5), opts.mode.cli_subscribe.scrollback);
    try std.testing.expect(opts.mode.cli_subscribe.ansi);
    try std.testing.expectEqualStrings("json", opts.mode.cli_subscribe.format_str.?);
    try std.testing.expectEqual(@as(usize, 2), opts.mode.cli_subscribe.pane_ids.len);
    try std.testing.expectEqualStrings("terminal_1", opts.mode.cli_subscribe.pane_ids[0]);
    try std.testing.expectEqualStrings("2", opts.mode.cli_subscribe.pane_ids[1]);
}

test "zeg main parseArgs subscribe 裸 --scrollback 表示全部" {
    const alloc = std.testing.allocator;
    const argv = [_][*:0]const u8{ "zeg", "subscribe", "1", "--scrollback", "--ansi" };
    var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
    defer iter.deinit();
    _ = iter.next();
    const opts = try parseArgs(alloc, &iter);
    defer alloc.free(opts.mode.cli_subscribe.pane_ids);
    try std.testing.expectEqual(@as(?u32, 0), opts.mode.cli_subscribe.scrollback);
    try std.testing.expect(opts.mode.cli_subscribe.ansi);
}

test "zeg main options 键归一化与值校验" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("copy_clipboard", normalizeRuntimeOptionKey(&buf, "copy-clipboard").?);
    try std.testing.expectEqualStrings("mouse_mode", normalizeRuntimeOptionKey(&buf, "mouse_mode").?);

    try std.testing.expectEqualStrings("true", try canonicalRuntimeOptionValue("mouse_mode", "yes"));
    try std.testing.expectEqualStrings("false", try canonicalRuntimeOptionValue("pane_frames", "0"));
    try std.testing.expectEqualStrings("primary", try canonicalRuntimeOptionValue("copy_clipboard", "primary"));
    try std.testing.expectEqualStrings("Dracula", try canonicalRuntimeOptionValue("theme", "Dracula"));
    try std.testing.expectEqualStrings("", try canonicalRuntimeOptionValue("copy_command", ""));
    try std.testing.expectEqualStrings("/bin/sh", try canonicalRuntimeOptionValue("default_shell", "/bin/sh"));

    try std.testing.expectError(error.InvalidOptionValue, canonicalRuntimeOptionValue("theme", "Nope"));
    try std.testing.expectError(error.InvalidOptionValue, canonicalRuntimeOptionValue("mouse_mode", "maybe"));
    try std.testing.expectError(error.InvalidOptionValue, canonicalRuntimeOptionValue("copy_clipboard", "both"));
    try std.testing.expectError(error.InvalidOptionValue, canonicalRuntimeOptionValue("default_cwd", ""));
    try std.testing.expectError(error.UnsupportedOption, canonicalRuntimeOptionValue("web_server", "true"));
}

test "zeg main options 子命令解析" {
    const alloc = std.testing.allocator;
    const argv = [_][*:0]const u8{ "zeg", "options", "mouse_mode", "false" };
    var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
    defer iter.deinit();
    _ = iter.next();
    const opts = try parseArgs(alloc, &iter);
    try std.testing.expect(opts.mode == .cli_options);
    try std.testing.expectEqualStrings("mouse_mode", opts.mode.cli_options.option_key.?);
    try std.testing.expectEqualStrings("false", opts.mode.cli_options.option_value.?);
    try std.testing.expect(opts.session_name == null);

    // Documented form: `zeg options --session NAME KEY VALUE`.
    const argv_s = [_][*:0]const u8{ "zeg", "options", "--session", "work", "mouse_mode", "false" };
    var iter_s = std.process.Args.Iterator.init(.{ .vector = &argv_s });
    defer iter_s.deinit();
    _ = iter_s.next();
    const opts_s = try parseArgs(alloc, &iter_s);
    try std.testing.expect(opts_s.mode == .cli_options);
    try std.testing.expectEqualStrings("work", opts_s.session_name.?);
    try std.testing.expectEqualStrings("mouse_mode", opts_s.mode.cli_options.option_key.?);
    try std.testing.expectEqualStrings("false", opts_s.mode.cli_options.option_value.?);

    // `-s` after the subcommand works the same way.
    const argv_short = [_][*:0]const u8{ "zeg", "options", "-s", "work", "copy_on_select", "no" };
    var iter_short = std.process.Args.Iterator.init(.{ .vector = &argv_short });
    defer iter_short.deinit();
    _ = iter_short.next();
    const opts_short = try parseArgs(alloc, &iter_short);
    try std.testing.expectEqualStrings("work", opts_short.session_name.?);
    // `zeg options` forwards the raw value; the server canonicalizes it.
    try std.testing.expectEqualStrings("no", opts_short.mode.cli_options.option_value.?);
}

test "zeg main parseArgs upload 位置/选项参数" {
    const alloc = std.testing.allocator;
    const argv = [_][*:0]const u8{ "zeg", "upload", "report.log", "https://zeg.example.com/user/alice/?session=dev#token=tok" };
    var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
    defer iter.deinit();
    _ = iter.next();
    const opts = try parseArgs(alloc, &iter);
    try std.testing.expect(opts.mode == .upload);
    try std.testing.expectEqualStrings("report.log", opts.mode.upload.file);
    try std.testing.expectEqualStrings("https://zeg.example.com/user/alice/?session=dev#token=tok", opts.mode.upload.url.?);

    const argv_no_url = [_][*:0]const u8{ "zeg", "upload", "--session", "work", "file.txt" };
    var iter_no_url = std.process.Args.Iterator.init(.{ .vector = &argv_no_url });
    defer iter_no_url.deinit();
    _ = iter_no_url.next();
    const opts_no_url = try parseArgs(alloc, &iter_no_url);
    try std.testing.expect(opts_no_url.mode == .upload);
    try std.testing.expectEqualStrings("file.txt", opts_no_url.mode.upload.file);
    try std.testing.expect(opts_no_url.mode.upload.url == null);
    try std.testing.expectEqualStrings("work", opts_no_url.session_name.?);
}

test "zeg main parseArgs web 无动作打印帮助" {
    const alloc = std.testing.allocator;
    const argv = [_][*:0]const u8{ "zeg", "web" };
    var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
    defer iter.deinit();
    _ = iter.next();
    const opts = try parseArgs(alloc, &iter);
    try std.testing.expect(opts.mode == .help_command);
    try std.testing.expectEqualStrings("web", opts.mode.help_command);
}

test "zeg main parseArgs web --status 进入 cli_web" {
    const alloc = std.testing.allocator;
    const argv = [_][*:0]const u8{ "zeg", "web", "--status" };
    var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
    defer iter.deinit();
    _ = iter.next();
    const opts = try parseArgs(alloc, &iter);
    try std.testing.expect(opts.mode == .cli_web);
    try std.testing.expect(opts.mode.cli_web.web_status);
    // `--status` is a read-only query: it must never select the gateway mode
    // (which would bind a listening socket).
    try std.testing.expect(!opts.mode.cli_web.web_serve);
    try std.testing.expect(opts.mode != .web_gateway);
}

test "zeg main parseArgs web --serve 与 --status 不能组合" {
    const alloc = std.testing.allocator;
    const argv = [_][*:0]const u8{ "zeg", "web", "--serve", "--status" };
    var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
    defer iter.deinit();
    _ = iter.next();
    try std.testing.expectError(error.ConflictingFlags, parseArgs(alloc, &iter));
}

test "zeg main parseArgs web --create-token 进入 cli_web_tokens" {
    const alloc = std.testing.allocator;
    const argv = [_][*:0]const u8{ "zeg", "web", "--create-token", "--token-name", "ci" };
    var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
    defer iter.deinit();
    _ = iter.next();
    const opts = try parseArgs(alloc, &iter);
    try std.testing.expect(opts.mode == .cli_web_tokens);
    try std.testing.expect(opts.mode.cli_web_tokens.web_create_token);
    try std.testing.expect(!opts.mode.cli_web_tokens.web_create_read_only_token);
    try std.testing.expectEqualStrings("ci", opts.mode.cli_web_tokens.web_token_name.?);
}

test "zeg main parseArgs web --create-read-only-token" {
    const alloc = std.testing.allocator;
    const argv = [_][*:0]const u8{ "zeg", "web", "--create-read-only-token" };
    var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
    defer iter.deinit();
    _ = iter.next();
    const opts = try parseArgs(alloc, &iter);
    try std.testing.expect(opts.mode == .cli_web_tokens);
    try std.testing.expect(opts.mode.cli_web_tokens.web_create_read_only_token);
    try std.testing.expect(!opts.mode.cli_web_tokens.web_create_token);
}

test "zeg main parseArgs web --list-tokens 与 --revoke-token" {
    const alloc = std.testing.allocator;

    const argv_list = [_][*:0]const u8{ "zeg", "web", "--list-tokens" };
    var iter_list = std.process.Args.Iterator.init(.{ .vector = &argv_list });
    defer iter_list.deinit();
    _ = iter_list.next();
    const opts_list = try parseArgs(alloc, &iter_list);
    try std.testing.expect(opts_list.mode == .cli_web_tokens);
    try std.testing.expect(opts_list.mode.cli_web_tokens.web_list_tokens);

    const argv_revoke = [_][*:0]const u8{ "zeg", "web", "--revoke-token", "ci" };
    var iter_revoke = std.process.Args.Iterator.init(.{ .vector = &argv_revoke });
    defer iter_revoke.deinit();
    _ = iter_revoke.next();
    const opts_revoke = try parseArgs(alloc, &iter_revoke);
    try std.testing.expect(opts_revoke.mode == .cli_web_tokens);
    try std.testing.expectEqualStrings("ci", opts_revoke.mode.cli_web_tokens.web_revoke_token.?);

    const argv_all = [_][*:0]const u8{ "zeg", "web", "--revoke-all-tokens" };
    var iter_all = std.process.Args.Iterator.init(.{ .vector = &argv_all });
    defer iter_all.deinit();
    _ = iter_all.next();
    const opts_all = try parseArgs(alloc, &iter_all);
    try std.testing.expect(opts_all.mode == .cli_web_tokens);
    try std.testing.expect(opts_all.mode.cli_web_tokens.web_revoke_all_tokens);
}

test "zeg main parseArgs web token 参数冲突" {
    const alloc = std.testing.allocator;

    // Only one token command at a time.
    const argv_two = [_][*:0]const u8{ "zeg", "web", "--create-token", "--list-tokens" };
    var iter_two = std.process.Args.Iterator.init(.{ .vector = &argv_two });
    defer iter_two.deinit();
    _ = iter_two.next();
    try std.testing.expectError(error.ConflictingFlags, parseArgs(alloc, &iter_two));

    const argv_status = [_][*:0]const u8{ "zeg", "web", "--status", "--create-token" };
    var iter_status = std.process.Args.Iterator.init(.{ .vector = &argv_status });
    defer iter_status.deinit();
    _ = iter_status.next();
    try std.testing.expectError(error.ConflictingFlags, parseArgs(alloc, &iter_status));

    // --token-name only makes sense when creating a token.
    const argv_name = [_][*:0]const u8{ "zeg", "web", "--token-name", "x" };
    var iter_name = std.process.Args.Iterator.init(.{ .vector = &argv_name });
    defer iter_name.deinit();
    _ = iter_name.next();
    try std.testing.expectError(error.ConflictingFlags, parseArgs(alloc, &iter_name));

    // --timeout requires --status.
    const argv_timeout = [_][*:0]const u8{ "zeg", "web", "--timeout", "5" };
    var iter_timeout = std.process.Args.Iterator.init(.{ .vector = &argv_timeout });
    defer iter_timeout.deinit();
    _ = iter_timeout.next();
    try std.testing.expectError(error.ConflictingFlags, parseArgs(alloc, &iter_timeout));

    // --ip/--port do not apply to token commands.
    const argv_ip = [_][*:0]const u8{ "zeg", "web", "--list-tokens", "--port", "2010" };
    var iter_ip = std.process.Args.Iterator.init(.{ .vector = &argv_ip });
    defer iter_ip.deinit();
    _ = iter_ip.next();
    try std.testing.expectError(error.ConflictingFlags, parseArgs(alloc, &iter_ip));
}

test "zeg main parseArgs web --public-url / --host" {
    const alloc = std.testing.allocator;

    const argv_serve = [_][*:0]const u8{ "zeg", "web", "--serve", "--public-url", "https://zeg.example.com" };
    var iter_serve = std.process.Args.Iterator.init(.{ .vector = &argv_serve });
    defer iter_serve.deinit();
    _ = iter_serve.next();
    const opts_serve = try parseArgs(alloc, &iter_serve);
    try std.testing.expect(opts_serve.mode == .web_gateway);
    try std.testing.expectEqualStrings("https://zeg.example.com", opts_serve.mode.web_gateway.public_url.?);

    // `--host` is an alias; status accepts it for the advertised URLs.
    const argv_status = [_][*:0]const u8{ "zeg", "web", "--status", "--host", "example.com:8443" };
    var iter_status = std.process.Args.Iterator.init(.{ .vector = &argv_status });
    defer iter_status.deinit();
    _ = iter_status.next();
    const opts_status = try parseArgs(alloc, &iter_status);
    try std.testing.expect(opts_status.mode == .cli_web);
    try std.testing.expectEqualStrings("example.com:8443", opts_status.mode.cli_web.web_public_url.?);

    // Creating tokens prints URLs, so --public-url is accepted there.
    const argv_create = [_][*:0]const u8{ "zeg", "web", "--create-token", "--public-url", "https://x" };
    var iter_create = std.process.Args.Iterator.init(.{ .vector = &argv_create });
    defer iter_create.deinit();
    _ = iter_create.next();
    const opts_create = try parseArgs(alloc, &iter_create);
    try std.testing.expect(opts_create.mode == .cli_web_tokens);
    try std.testing.expect(opts_create.mode.cli_web_tokens.web_create_token);
    try std.testing.expectEqualStrings("https://x", opts_create.mode.cli_web_tokens.web_public_url.?);

    // Other token commands do not print URLs, so they reject it.
    const argv_list = [_][*:0]const u8{ "zeg", "web", "--list-tokens", "--public-url", "https://x" };
    var iter_list = std.process.Args.Iterator.init(.{ .vector = &argv_list });
    defer iter_list.deinit();
    _ = iter_list.next();
    try std.testing.expectError(error.ConflictingFlags, parseArgs(alloc, &iter_list));

    // `zeg web --public-url X` without an action is ambiguous.
    const argv_bare = [_][*:0]const u8{ "zeg", "web", "--public-url", "https://x" };
    var iter_bare = std.process.Args.Iterator.init(.{ .vector = &argv_bare });
    defer iter_bare.deinit();
    _ = iter_bare.next();
    try std.testing.expectError(error.ConflictingFlags, parseArgs(alloc, &iter_bare));
}

test "zeg main parseArgs web --session --up/--down（每会话 web 通道）" {
    const alloc = std.testing.allocator;

    {
        const argv = [_][*:0]const u8{ "zeg", "web", "--session", "work", "--up" };
        var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
        defer iter.deinit();
        _ = iter.next();
        const opts = try parseArgs(alloc, &iter);
        try std.testing.expect(opts.mode == .cli_web_session);
        try std.testing.expect(opts.mode.cli_web_session.web_up);
        try std.testing.expect(!opts.mode.cli_web_session.web_down);
        try std.testing.expectEqualStrings("work", opts.session_name.?);
    }
    {
        // Inside a pane the session name comes from the environment: no
        // --session, so the parsed options carry none and the runner resolves
        // $ZEG_SESSION_NAME itself.
        const argv = [_][*:0]const u8{ "zeg", "web", "--down" };
        var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
        defer iter.deinit();
        _ = iter.next();
        const opts = try parseArgs(alloc, &iter);
        try std.testing.expect(opts.mode == .cli_web_session);
        try std.testing.expect(opts.mode.cli_web_session.web_down);
    }
    {
        // --up and --down are mutually exclusive.
        const argv = [_][*:0]const u8{ "zeg", "web", "--up", "--down" };
        var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
        defer iter.deinit();
        _ = iter.next();
        try std.testing.expectError(error.ConflictingFlags, parseArgs(alloc, &iter));
    }
    {
        // It acts on one session; mixing it with a gateway action is refused.
        const argv = [_][*:0]const u8{ "zeg", "web", "--up", "--serve" };
        var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
        defer iter.deinit();
        _ = iter.next();
        try std.testing.expectError(error.ConflictingFlags, parseArgs(alloc, &iter));
    }
}

test "zeg main parseArgs web --login 运行参数（--interval/--once/--no-frpc）" {
    const alloc = std.testing.allocator;
    const argv = [_][*:0]const u8{
        "zeg",          "web",            "--login", "--interval", "30", "--once", "--no-frpc", "--no-gateway",
        "--credential", "/tmp/cred.json",
    };
    var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
    defer iter.deinit();
    _ = iter.next();
    const opts = try parseArgs(alloc, &iter);
    try std.testing.expect(opts.mode == .cli_web_login);
    try std.testing.expectEqual(@as(u16, 30), opts.mode.cli_web_login.login_interval.?);
    try std.testing.expect(opts.mode.cli_web_login.login_once);
    try std.testing.expect(opts.mode.cli_web_login.login_no_frpc);
    try std.testing.expect(opts.mode.cli_web_login.login_no_gateway);
    try std.testing.expectEqualStrings("/tmp/cred.json", opts.mode.cli_web_login.credential_path.?);
}

test "zeg main parseArgs web --agent 已移除" {
    const alloc = std.testing.allocator;
    const argv = [_][*:0]const u8{ "zeg", "web", "--agent" };
    var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
    defer iter.deinit();
    _ = iter.next();
    try std.testing.expectError(error.UnknownOption, parseArgs(alloc, &iter));
}

test "zeg main parseArgs web --interval 需要 --login" {
    const alloc = std.testing.allocator;
    const argv = [_][*:0]const u8{ "zeg", "web", "--serve", "--interval", "30" };
    var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
    defer iter.deinit();
    _ = iter.next();
    try std.testing.expectError(error.ConflictingFlags, parseArgs(alloc, &iter));
}

test "zeg main parseArgs web --login 进入 cli_web_login" {
    const alloc = std.testing.allocator;
    const argv = [_][*:0]const u8{
        "zeg",      "web",                     "--login", "--user", "alice", "--token", "aa11bb22cc33dd44ee55ff66aa77bb88",
        "--portal", "https://zeg.joey.net.cn",
    };
    var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
    defer iter.deinit();
    _ = iter.next();
    const opts = try parseArgs(alloc, &iter);
    try std.testing.expect(opts.mode == .cli_web_login);
    try std.testing.expectEqualStrings("alice", opts.mode.cli_web_login.login_user.?);
    try std.testing.expectEqualStrings("https://zeg.joey.net.cn", opts.mode.cli_web_login.login_portal.?);
}

test "zeg main parseArgs web --login 与 --serve 冲突" {
    const alloc = std.testing.allocator;
    const argv = [_][*:0]const u8{ "zeg", "web", "--login", "--serve" };
    var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
    defer iter.deinit();
    _ = iter.next();
    try std.testing.expectError(error.ConflictingFlags, parseArgs(alloc, &iter));
}

test "zeg main parseArgs web --login 允许 --dry-run 与 frp 路径" {
    const alloc = std.testing.allocator;
    const argv = [_][*:0]const u8{
        "zeg",          "web",            "--login",   "--user",    "alice",     "--token", "aa11bb22cc33dd44ee55ff66aa77bb88",
        "--frp-config", "/tmp/frpc.toml", "--frp-bin", "/tmp/frpc", "--dry-run",
    };
    var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
    defer iter.deinit();
    _ = iter.next();
    const opts = try parseArgs(alloc, &iter);
    try std.testing.expect(opts.mode == .cli_web_login);
    try std.testing.expect(opts.mode.cli_web_login.dry_run);
    try std.testing.expectEqualStrings("/tmp/frpc.toml", opts.mode.cli_web_login.frp_config.?);
}

test "zeg main parseArgs web --login 加密密钥参数" {
    const alloc = std.testing.allocator;
    const argv = [_][*:0]const u8{
        "zeg",          "web",            "--login", "--key-file", "/tmp/config.key",
        "--frp-config", "/tmp/frpc.toml",
    };
    var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
    defer iter.deinit();
    _ = iter.next();
    const opts = try parseArgs(alloc, &iter);
    try std.testing.expect(opts.mode == .cli_web_login);
    try std.testing.expectEqualStrings("/tmp/config.key", opts.mode.cli_web_login.key_file.?);

    // Encryption is the default; the old opt-in flag is gone.
    const old_argv = [_][*:0]const u8{ "zeg", "web", "--login", "--encrypt-config" };
    var old_iter = std.process.Args.Iterator.init(.{ .vector = &old_argv });
    defer old_iter.deinit();
    _ = old_iter.next();
    try std.testing.expectError(error.UnknownOption, parseArgs(alloc, &old_iter));

    // `--install` deliberately stays plaintext-only.
    const install_argv = [_][*:0]const u8{ "zeg", "web", "--install", "--key-file", "/tmp/config.key" };
    var install_iter = std.process.Args.Iterator.init(.{ .vector = &install_argv });
    defer install_iter.deinit();
    _ = install_iter.next();
    try std.testing.expectError(error.ConflictingFlags, parseArgs(alloc, &install_iter));
}

test "zeg main parseArgs web --serve 签名认证参数" {
    const alloc = std.testing.allocator;
    const argv = [_][*:0]const u8{
        "zeg",                   "web",                  "--serve",      "--auth-key-file", "/tmp/gateway-auth.key",
        "--require-signed-auth", "--trusted-proxy-cidr", "127.0.0.1/32",
    };
    var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
    defer iter.deinit();
    _ = iter.next();
    const opts = try parseArgs(alloc, &iter);
    try std.testing.expect(opts.mode == .web_gateway);
    try std.testing.expectEqualStrings("/tmp/gateway-auth.key", opts.mode.web_gateway.auth_key_file.?);
    try std.testing.expectEqual(true, opts.mode.web_gateway.require_signed_auth.?);
    try std.testing.expectEqualStrings("127.0.0.1/32", opts.mode.web_gateway.trusted_proxy_cidrs.?);
}

test "zeg main parseArgs web --serve 签名认证默认开启/可显式关闭" {
    const alloc = std.testing.allocator;

    // No flag: null means "default", which is now "required".
    const plain = [_][*:0]const u8{ "zeg", "web", "--serve" };
    var plain_iter = std.process.Args.Iterator.init(.{ .vector = &plain });
    defer plain_iter.deinit();
    _ = plain_iter.next();
    const defaults = try parseArgs(alloc, &plain_iter);
    try std.testing.expectEqual(null, defaults.mode.web_gateway.require_signed_auth);

    // `--no-require-signed-auth` is the explicit opt-out (token-only demos).
    const opt_out = [_][*:0]const u8{ "zeg", "web", "--serve", "--no-require-signed-auth" };
    var opt_out_iter = std.process.Args.Iterator.init(.{ .vector = &opt_out });
    defer opt_out_iter.deinit();
    _ = opt_out_iter.next();
    const disabled = try parseArgs(alloc, &opt_out_iter);
    try std.testing.expectEqual(false, disabled.mode.web_gateway.require_signed_auth.?);
}

test "zeg main parseArgs web --serve 端口与 IP" {
    const alloc = std.testing.allocator;

    // Unset flags stay null so config.kdl/defaults can apply later.
    const argv = [_][*:0]const u8{ "zeg", "web", "--serve" };
    var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
    defer iter.deinit();
    _ = iter.next();
    const opts = try parseArgs(alloc, &iter);
    try std.testing.expect(opts.mode == .web_gateway);
    try std.testing.expect(opts.mode.web_gateway.port == null);
    try std.testing.expect(opts.mode.web_gateway.ip == null);

    // Explicit flags take precedence (resolved at dispatch time). `--serve`
    // daemonizes by default; `--no-daemonize` keeps it in the foreground.
    const argv2 = [_][*:0]const u8{ "zeg", "web", "--serve", "--ip", "0.0.0.0", "--port", "9555", "--no-daemonize" };
    var iter2 = std.process.Args.Iterator.init(.{ .vector = &argv2 });
    defer iter2.deinit();
    _ = iter2.next();
    const opts2 = try parseArgs(alloc, &iter2);
    try std.testing.expect(opts2.mode == .web_gateway);
    try std.testing.expectEqualStrings("0.0.0.0", opts2.mode.web_gateway.ip.?);
    try std.testing.expectEqual(@as(?u16, 9555), opts2.mode.web_gateway.port);
    try std.testing.expect(opts2.mode.web_gateway.foreground);

    // Daemonizing is the default now; `--daemonize` is rejected with a hint.
    const argv3 = [_][*:0]const u8{ "zeg", "web", "--serve", "--daemonize" };
    var iter3 = std.process.Args.Iterator.init(.{ .vector = &argv3 });
    defer iter3.deinit();
    _ = iter3.next();
    try std.testing.expectError(error.UnknownOption, parseArgs(alloc, &iter3));
}

test "zeg main parseArgs update 与 upgrade 等价（update 优先）" {
    const alloc = std.testing.allocator;

    const argv = [_][*:0]const u8{ "zeg", "update", "--check", "--from", "/srv/zeg" };
    var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
    defer iter.deinit();
    _ = iter.next();
    const opts = try parseArgs(alloc, &iter);
    try std.testing.expect(opts.mode == .update);
    try std.testing.expect(opts.mode.update.check);
    try std.testing.expectEqualStrings("/srv/zeg", opts.mode.update.base.?);
    try std.testing.expect(opts.mode.update.version == null);

    // `upgrade` is the historical alias and parses the same options.
    const argv2 = [_][*:0]const u8{ "zeg", "upgrade", "--force", "0.2.0" };
    var iter2 = std.process.Args.Iterator.init(.{ .vector = &argv2 });
    defer iter2.deinit();
    _ = iter2.next();
    const opts2 = try parseArgs(alloc, &iter2);
    try std.testing.expect(opts2.mode == .update);
    try std.testing.expect(opts2.mode.update.force);
    try std.testing.expectEqualStrings("0.2.0", opts2.mode.update.version.?);

    // `zeg help upgrade` resolves to the same help page as `zeg help update`.
    try std.testing.expectEqualStrings("update", canonicalCommand("upgrade").?);
    try std.testing.expectEqualStrings("update", canonicalCommand("update").?);
}

test "zeg main parseArgs action 保留原始参数" {
    const alloc = std.testing.allocator;
    const argv = [_][*:0]const u8{ "zeg", "action", "new-pane", "--name", "x", "--", "echo", "hi" };
    var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
    defer iter.deinit();
    _ = iter.next();
    const opts = try parseArgs(alloc, &iter);
    defer alloc.free(opts.mode.cli_action.args);
    try std.testing.expect(opts.mode == .cli_action);
    try std.testing.expectEqual(@as(usize, 6), opts.mode.cli_action.args.len);
    try std.testing.expectEqualStrings("new-pane", opts.mode.cli_action.args[0]);
    try std.testing.expectEqualStrings("hi", opts.mode.cli_action.args[5]);
}

test "zeg main decideBareAction 无会话新建" {
    const sessions = [_]LiveSession{};
    try std.testing.expect(decideBareAction(&sessions) == .new);
}

test "zeg main decideBareAction 单个 detached 会话也弹出列表" {
    const sessions = [_]LiveSession{
        .{ .name = "only", .socket_path = "/tmp/zeg/only.sock", .client_count = 0 },
    };
    try std.testing.expect(decideBareAction(&sessions) == .pick);
}

test "zeg main decideBareAction 单个 attached 会话也弹出列表" {
    const sessions = [_]LiveSession{
        .{ .name = "busy", .socket_path = "/tmp/zeg/busy.sock", .client_count = 1 },
    };
    try std.testing.expect(decideBareAction(&sessions) == .pick);
}

test "zeg main decideBareAction 多个 attached 会话也弹出列表" {
    const two = [_]LiveSession{
        .{ .name = "a", .socket_path = "/tmp/zeg/a.sock", .client_count = 1 },
        .{ .name = "b", .socket_path = "/tmp/zeg/b.sock", .client_count = 2 },
    };
    try std.testing.expect(decideBareAction(&two) == .pick);
}

test "zeg main decideBareAction detached 与 attached 混合也弹出列表" {
    const sessions = [_]LiveSession{
        .{ .name = "alpha", .socket_path = "/tmp/zeg/alpha.sock", .client_count = 0 },
        .{ .name = "beta", .socket_path = "/tmp/zeg/beta.sock", .client_count = 1 },
    };
    try std.testing.expect(decideBareAction(&sessions) == .pick);
}

test "zeg main decideBareAction 多个 detached 弹出列表" {
    const sessions = [_]LiveSession{
        .{ .name = "alpha", .socket_path = "/tmp/zeg/alpha.sock", .client_count = 0 },
        .{ .name = "beta", .socket_path = "/tmp/zeg/beta.sock", .client_count = 0 },
        .{ .name = "gamma", .socket_path = "/tmp/zeg/gamma.sock", .client_count = 1 },
    };
    try std.testing.expect(decideBareAction(&sessions) == .pick);
}

test "zeg main movePickerSelection 上下移动并在首尾环绕" {
    const count = 3;
    try std.testing.expectEqual(@as(usize, 1), movePickerSelection(0, count, true));
    try std.testing.expectEqual(@as(usize, 2), movePickerSelection(1, count, true));
    try std.testing.expectEqual(@as(usize, 0), movePickerSelection(2, count, true)); // wrap down
    try std.testing.expectEqual(@as(usize, 2), movePickerSelection(0, count, false)); // wrap up
    try std.testing.expectEqual(@as(usize, 1), movePickerSelection(2, count, false));
    try std.testing.expectEqual(@as(usize, 0), movePickerSelection(0, 0, true));
}

test "zeg main parseArgs kill-session 无名字进入交互选择" {
    const alloc = std.testing.allocator;
    {
        const argv = [_][*:0]const u8{ "zeg", "k" };
        var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
        defer iter.deinit();
        _ = iter.next();
        const opts = try parseArgs(alloc, &iter);
        try std.testing.expect(opts.mode == .kill_session);
        try std.testing.expect(opts.mode.kill_session == null);
    }
    {
        const argv = [_][*:0]const u8{ "zeg", "k", "work" };
        var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
        defer iter.deinit();
        _ = iter.next();
        const opts = try parseArgs(alloc, &iter);
        try std.testing.expect(opts.mode == .kill_session);
        try std.testing.expectEqualStrings("work", opts.mode.kill_session.?);
    }
}

test "zeg main parseArgs delete-session 无名字进入交互选择" {
    const alloc = std.testing.allocator;
    {
        const argv = [_][*:0]const u8{ "zeg", "d" };
        var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
        defer iter.deinit();
        _ = iter.next();
        const opts = try parseArgs(alloc, &iter);
        try std.testing.expect(opts.mode == .delete_session);
        try std.testing.expect(opts.mode.delete_session.target == null);
        try std.testing.expect(!opts.mode.delete_session.force);
    }
    {
        const argv = [_][*:0]const u8{ "zeg", "d", "--force" };
        var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
        defer iter.deinit();
        _ = iter.next();
        const opts = try parseArgs(alloc, &iter);
        try std.testing.expect(opts.mode == .delete_session);
        try std.testing.expect(opts.mode.delete_session.target == null);
        try std.testing.expect(opts.mode.delete_session.force);
    }
}

test "zeg main actionSessionNewerFirst live 优先且新的在前" {
    var sessions = [_]ActionSession{
        .{ .name = "dead-old", .age_seconds = 10, .is_dead = true },
        .{ .name = "live-old", .age_seconds = 20 },
        .{ .name = "live-new", .age_seconds = 5 },
        .{ .name = "dead-new", .age_seconds = 1, .is_dead = true },
    };
    std.mem.sortUnstable(ActionSession, &sessions, {}, actionSessionNewerFirst);
    try std.testing.expectEqualStrings("live-new", sessions[0].name);
    try std.testing.expectEqualStrings("live-old", sessions[1].name);
    try std.testing.expectEqualStrings("dead-new", sessions[2].name);
    try std.testing.expectEqualStrings("dead-old", sessions[3].name);
}

test "zeg main liveSessionNewerFirst 按最后退出时间倒序" {
    var sessions = [_]LiveSession{
        .{ .name = "old", .socket_path = "/tmp/zeg/old.sock", .client_count = 0, .last_seconds = 100 },
        .{ .name = "new", .socket_path = "/tmp/zeg/new.sock", .client_count = 0, .last_seconds = 300 },
        .{ .name = "mid", .socket_path = "/tmp/zeg/mid.sock", .client_count = 0, .last_seconds = 200 },
    };
    std.mem.sortUnstable(LiveSession, &sessions, {}, liveSessionNewerFirst);
    try std.testing.expectEqualStrings("new", sessions[0].name);
    try std.testing.expectEqualStrings("mid", sessions[1].name);
    try std.testing.expectEqualStrings("old", sessions[2].name);

    // Equal timestamps fall back to name order.
    var tied = [_]LiveSession{
        .{ .name = "bravo", .socket_path = "/tmp/zeg/b.sock", .client_count = 0, .last_seconds = 50 },
        .{ .name = "alpha", .socket_path = "/tmp/zeg/a.sock", .client_count = 0, .last_seconds = 50 },
    };
    std.mem.sortUnstable(LiveSession, &tied, {}, liveSessionNewerFirst);
    try std.testing.expectEqualStrings("alpha", tied[0].name);
    try std.testing.expectEqualStrings("bravo", tied[1].name);
}

test "zeg main colorizeHelpAlloc 标题与参数着色" {
    const sample =
        \\USAGE:
        \\  zeg [OPTIONS] <FILE>
        \\  -h, --help                       Print help
        \\
    ;
    const plain = try colorizeHelpAlloc(std.testing.allocator, sample, false);
    defer std.testing.allocator.free(plain);
    try std.testing.expectEqualStrings(sample, plain);

    const colored = try colorizeHelpAlloc(std.testing.allocator, sample, true);
    defer std.testing.allocator.free(colored);
    const heading = HELP_HEADING ++ "USAGE:" ++ HELP_RESET;
    const option = HELP_OPTION ++ "--help" ++ HELP_RESET;
    const placeholder = HELP_PLACEHOLDER ++ "<FILE>" ++ HELP_RESET;
    try std.testing.expect(std.mem.indexOf(u8, colored, heading) != null);
    try std.testing.expect(std.mem.indexOf(u8, colored, option) != null);
    try std.testing.expect(std.mem.indexOf(u8, colored, placeholder) != null);
    try std.testing.expect(std.mem.indexOf(u8, colored, "\x1b[1;36mzeg") == null);
}

test "zeg main heartbeat 请求体是合法 JSON 且包含 live 计数" {
    var live = [_]LiveWebSession{
        .{ .name = @constCast("work"), .count = 1 },
        .{ .name = @constCast("dev"), .count = 2 },
    };
    const body = try heartbeatBody(
        std.testing.allocator,
        true,
        &.{ "work", "dev", "idle" },
        &.{ "work", "dev" },
        &live,
    );
    defer std.testing.allocator.free(body);

    // A missing brace here is not a compile error: the portal answered 400 to
    // every heartbeat and the UI showed no sessions at all.
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expect(root.get("gateway_running").?.bool);
    try std.testing.expectEqual(@as(usize, 3), root.get("sessions").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 2), root.get("web_sessions").?.array.items.len);
    const liveObj = root.get("live").?.object;
    try std.testing.expectEqual(@as(i64, 1), liveObj.get("work").?.integer);
    try std.testing.expectEqual(@as(i64, 2), liveObj.get("dev").?.integer);

    // No heartbeats at all: empty arrays/map, still valid JSON.
    const empty = try heartbeatBody(std.testing.allocator, false, &.{}, &.{}, &.{});
    defer std.testing.allocator.free(empty);
    const parsedEmpty = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, empty, .{});
    defer parsedEmpty.deinit();
    try std.testing.expectEqual(@as(usize, 0), parsedEmpty.value.object.get("live").?.object.count());
}

test "heartbeat reply carries the portal's frp shard parameters" {
    const alloc = std.testing.allocator;
    // Exactly what zeg-portal-api's agentState() returns (abridged).
    const payload =
        \\{"user_id":"natalie","path":"/user/natalie/","desired":{"tunnel":true},
        \\ "frp":{"server":"zeg.joey.net.cn","server_port":7001,
        \\        "domain":"zeg.joey.net.cn","location":"/user/natalie/",
        \\        "bootstrap_token":"boot"}}
    ;
    const reply = try std.json.parseFromSlice(HeartbeatReply, alloc, payload, .{ .ignore_unknown_fields = true });
    defer reply.deinit();
    const frp = reply.value.frp orelse return error.TestExpectedFrp;
    try std.testing.expectEqual(@as(u16, 7001), frp.server_port);
    try std.testing.expectEqualStrings("zeg.joey.net.cn", frp.server);
}

test "a portal without frp in the reply leaves the tunnel alone" {
    const alloc = std.testing.allocator;
    const reply = try std.json.parseFromSlice(HeartbeatReply, alloc,
        \\{"desired":{"tunnel":true},"user_id":"alice"}
    , .{ .ignore_unknown_fields = true });
    defer reply.deinit();
    try std.testing.expect(reply.value.frp == null);
    try std.testing.expect(reply.value.desired.tunnel);
}

test "re-bucketing changes the signature, reconnecting frpc" {
    const alloc = std.testing.allocator;
    const shard0: DesiredFrp = .{
        .server = @constCast("zeg.joey.net.cn"),
        .domain = @constCast("zeg.joey.net.cn"),
        .location = @constCast("/user/natalie/"),
        .bootstrap_token = @constCast("boot"),
        .server_port = 7000,
    };
    var shard1 = shard0;
    shard1.server_port = 7001;

    const a = try frpSignature(alloc, &shard0, "tenant-token");
    defer alloc.free(a);
    const b = try frpSignature(alloc, &shard0, "tenant-token");
    defer alloc.free(b);
    const c = try frpSignature(alloc, &shard1, "tenant-token");
    defer alloc.free(c);

    // Same config -> same signature, so the supervisor does not rewrite or
    // reconnect on every heartbeat.
    try std.testing.expectEqualStrings(a, b);
    // New shard -> new signature, which is what triggers the rewrite.
    try std.testing.expect(!std.mem.eql(u8, a, c));

    // A rotated tenant token also changes the file (user_token is in frpc.toml).
    const d = try frpSignature(alloc, &shard0, "rotated-token");
    defer alloc.free(d);
    try std.testing.expect(!std.mem.eql(u8, a, d));
}

test "localBase points at the loopback gateway, never at the portal" {
    const alloc = std.testing.allocator;
    const empty = CliSubArgs{};
    const base = localBase(alloc, .{}, empty) orelse return error.TestUnexpectedResult;
    defer alloc.free(base);
    try std.testing.expect(std.mem.startsWith(u8, base, "http://127.0.0.1:"));
    try std.testing.expect(std.mem.indexOf(u8, base, "zeg.joey.net.cn") == null);

    // `--port` wins over the config/bind default.
    const with_port = CliSubArgs{ .web_port = 4321 };
    const custom = localBase(alloc, .{}, with_port) orelse return error.TestUnexpectedResult;
    defer alloc.free(custom);
    try std.testing.expectEqualStrings("http://127.0.0.1:4321", custom);
}

test "web process matching recognizes login/gateway/frpc command lines" {
    const alloc = std.testing.allocator;
    try std.testing.expect(cmdlineHasArg("zeg\x00web\x00--login\x00", "--login"));
    try std.testing.expect(cmdlineHasArg("zeg\x00web\x00--serve\x00--no-daemonize\x00", "--serve"));
    try std.testing.expect(!cmdlineHasArg("zeg\x00web\x00--logout\x00", "--login"));
    const cfg = cmdlineFrpcConfig("frpc\x00-c\x00/proc/self/fd/7\x00") orelse return error.TestExpectedConfig;
    try std.testing.expectEqualStrings("/proc/self/fd/7", cfg);

    const with_xdg = "HOME=/home/alice\x00XDG_DATA_HOME=/data/xdg\x00";
    const dir1 = envFrpDirAlloc(alloc, with_xdg) orelse return error.TestExpectedDir;
    defer alloc.free(dir1);
    try std.testing.expectEqualStrings("/data/xdg/zeg/frp", dir1);
    const home_only = "HOME=/home/alice\x00";
    const dir2 = envFrpDirAlloc(alloc, home_only) orelse return error.TestExpectedDir;
    defer alloc.free(dir2);
    try std.testing.expectEqualStrings("/home/alice/.local/share/zeg/frp", dir2);
}

test "zeg main parseArgs attach URL 形式" {
    const alloc = std.testing.allocator;
    const argv = [_][*:0]const u8{
        "zeg", "attach", "https://zeg.example.com/user/alice/?session=dev#token=abc",
    };
    var iter = std.process.Args.Iterator.init(.{ .vector = &argv });
    defer iter.deinit();
    _ = iter.next();
    const opts = try parseArgs(alloc, &iter);
    try std.testing.expect(opts.mode == .attach);
    try std.testing.expectEqualStrings("https://zeg.example.com/user/alice/?session=dev#token=abc", opts.mode.attach.url.?);
    try std.testing.expect(opts.mode.attach.session == null);

    const argv2 = [_][*:0]const u8{
        "zeg",
        "wss://host/ws/dev?token=t",
    };
    var iter2 = std.process.Args.Iterator.init(.{ .vector = &argv2 });
    defer iter2.deinit();
    _ = iter2.next();
    const opts2 = try parseArgs(alloc, &iter2);
    try std.testing.expect(opts2.mode == .attach);
    try std.testing.expectEqualStrings("wss://host/ws/dev?token=t", opts2.mode.attach.url.?);

    const argv3 = [_][*:0]const u8{ "zeg", "attach", "--url", "http://127.0.0.1:2010/?session=s", "--token", "tok", "--insecure", "--trust-remote", "--ca-cert", "/tmp/ca.pem" };
    var iter3 = std.process.Args.Iterator.init(.{ .vector = &argv3 });
    defer iter3.deinit();
    _ = iter3.next();
    const opts3 = try parseArgs(alloc, &iter3);
    try std.testing.expectEqualStrings("http://127.0.0.1:2010/?session=s", opts3.mode.attach.url.?);
    try std.testing.expectEqualStrings("tok", opts3.mode.attach.token.?);
    try std.testing.expect(opts3.mode.attach.insecure);
    try std.testing.expect(opts3.mode.attach.trust_remote);
    try std.testing.expectEqualStrings("/tmp/ca.pem", opts3.mode.attach.ca_cert.?);
}
