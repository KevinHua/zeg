const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const server_root = @import("server");
const client_root = @import("client");
const utils = @import("utils");
const file_tree = @import("file_tree");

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

/// Sentinel for "no explicit --socket given". Never used as a real path; the
/// effective default is resolved to the per-user socket directory at startup.
const DEFAULT_SOCKET = "/tmp/zeg.sock";
/// Default port for the standalone multi-session web gateway
/// (`zeg web --serve`). Overridable with `--port`, or by
/// `web_bind_port` (alias: `web_gateway_port`) in KDL.
const DEFAULT_WEB_GATEWAY_PORT: u16 = 2010;
/// Per-user session socket directory (ends with '/'), set once in `mainInner`.
var socket_dir: []const u8 = "/tmp/zeg/";
const VERSION = utils.consts.VERSION;

/// Terminal termios struct matching the target libc layout. glibc's
/// `struct termios` uses `c_cc[NCCS=32]` while the Linux kernel uses 19;
/// `std.posix.termios` models the kernel layout and would overflow when passed
/// to libc tcgetattr/tcsetattr, crashing optimized builds.
const Termios = switch (builtin.os.tag) {
    .linux => extern struct {
        c_iflag: u32,
        c_oflag: u32,
        c_cflag: u32,
        c_lflag: u32,
        c_line: u8,
        c_cc: [32]u8,
        c_ispeed: u32,
        c_ospeed: u32,
    },
    else => extern struct {
        c_iflag: u64,
        c_oflag: u64,
        c_cflag: u64,
        c_lflag: u64,
        c_cc: [20]u8,
        c_ispeed: u64,
        c_ospeed: u64,
    },
};

/// lflag bits cleared for the picker TUI (ECHO|ICANON|ISIG|IEXTEN).
const PICKER_LFLAG_MASK: u64 = switch (builtin.os.tag) {
    .linux => 8 | 2 | 1 | 0x8000,
    else => 8 | 0x100 | 0x80 | 0x400,
};
/// iflag bits cleared for the picker TUI (ICRNL|IXON).
const PICKER_IFLAG_MASK: u64 = switch (builtin.os.tag) {
    .linux => 0x100 | 0x400,
    else => 0x100 | 0x200,
};

// POSIX C externs — matching the codebase pattern
const C = struct {
    extern "c" fn tcgetattr(fd: i32, termios: *Termios) i32;
    extern "c" fn tcsetattr(fd: i32, opt: i32, termios: *const Termios) i32;
    extern "c" fn fork() i32;
    extern "c" fn setsid() i32;
    extern "c" fn _exit(status: i32) noreturn;
    extern "c" fn open(path: [*:0]const u8, flags: u32, mode: u32) i32;
    extern "c" fn dup2(old_fd: i32, new_fd: i32) i32;
    extern "c" fn close(fd: i32) i32;
    extern "c" fn chdir(path: [*:0]const u8) i32;
    extern "c" fn getcwd(buf: [*]u8, size: usize) ?[*:0]u8;
    extern "c" fn socket(domain: i32, type_: i32, protocol: i32) i32;
    extern "c" fn connect(fd: i32, addr: *const anyopaque, addrlen: u32) i32;
    extern "c" fn unlink(path: [*:0]const u8) i32;
    extern "c" fn bind(fd: i32, addr: *const anyopaque, addrlen: u32) i32;
    extern "c" fn listen(fd: i32, backlog: i32) i32;
    extern "c" fn accept(fd: i32, addr: ?*anyopaque, addrlen: ?*u32) i32;
    extern "c" fn execvp(file: [*:0]const u8, argv: [*]const ?[*:0]const u8) i32;
    extern "c" fn waitpid(pid: i32, status: *i32, options: i32) i32;
    extern "c" fn usleep(usec: u32) i32;
    extern "c" fn getsockopt(fd: i32, level: i32, optname: i32, optval: *anyopaque, optlen: *u32) i32;
    extern "c" fn kill(pid: i32, sig: i32) i32;
    extern "c" fn lseek(fd: i32, offset: i64, whence: i32) i64;
    extern "c" fn read(fd: i32, buf: [*]u8, count: usize) isize;
    extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
    extern "c" fn poll(fds: [*]PollFd, nfds: u64, timeout: i32) i32;
    extern "c" fn getpid() i32;
    extern "c" fn signal(sig: i32, handler: usize) usize;
    extern "c" fn popen(command: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
    extern "c" fn pclose(stream: *anyopaque) i32;
    extern "c" fn fgets(buf: [*]u8, n: i32, stream: *anyopaque) ?[*]u8;
    extern "c" fn isatty(fd: i32) i32;
    extern "c" fn inet_addr(cp: [*:0]const u8) u32;
    extern "c" fn time(t: ?*i64) i64;
};

const PollFd = extern struct { fd: i32, events: i16, revents: i16 };
const POLLIN: i16 = 0x0001;

// Directory scanning for session discovery goes through `std.c` instead of
// hand-declared `readdir`/`struct dirent` externs. On macOS x86_64 the C header
// aliases `readdir`/`stat` to `readdir$INODE64`/`stat$INODE64`; a plain
// `extern "c" fn readdir` links the legacy 32-bit-inode symbol, whose dirent
// layout does not match, so names came back shifted/garbage and the session
// picker saw no live sessions. `std.c` knows the platform suffix/layout.
// (`utils/sessions.zig` has the same `$INODE64` handling for `zeg ls`.)

const AF_UNIX: i32 = if (builtin.os.tag == .linux) 1 else 1;
const AF_INET: i32 = 2;
const SOCK_STREAM: i32 = 1;
const SOCKADDR_UN_LEN: u32 = if (builtin.os.tag == .linux) 110 else 106;

const SIGINT: i32 = 2;
const SIGTERM: i32 = 15;
const SIGKILL: i32 = 9;
/// "Report now" nudge for the `--login` supervisor (see nudgeTunnelSupervisor).
const SIGUSR1: i32 = @backingInt(std.posix.SIG.USR1);
// macOS: get peer PID via SOL_LOCAL / LOCAL_PEERPID
const SOL_LOCAL: i32 = 0;
const LOCAL_PEERPID: i32 = 2;
// Linux: get peer PID via SOL_SOCKET / SO_PEERCRED
const SOL_SOCKET: i32 = 1;
const SO_PEERCRED: i32 = 17;

const SockAddrUnix = extern struct {
    sun_family: u16 = AF_UNIX,
    sun_path: [if (builtin.os.tag == .linux) 108 else 104]u8 = @splat(0),
};

const CliSubArgs = struct {
    cwd: ?[]const u8 = null,
    floating: bool = false,
    in_place: bool = false,
    name: ?[]const u8 = null,
    close_on_exit: bool = false,
    start_suspended: bool = false,
    direction: ?[]const u8 = null,
    line_number: ?usize = null,
    plugin: ?[]const u8 = null,
    configuration: ?[]const u8 = null,
    skip_cache: bool = false,
    pipe_id: ?[]const u8 = null,
    payload: ?[]const u8 = null,
    pipe_args: ?[]const u8 = null,
    pane_ids: [][]const u8 = &.{},
    /// `null` = no scrollback, `0` = all scrollback, `N` = last N lines.
    scrollback: ?u32 = null,
    ansi: bool = false,
    format_str: ?[]const u8 = null,
    web_status: bool = false,
    /// `zeg web --serve`: standalone multi-session gateway.
    web_serve: bool = false,
    /// `--no-daemonize` / `--foreground`: stay in the foreground (both
    /// `--serve` and `--login` daemonize by default).
    web_foreground: bool = false,
    web_port: ?u16 = null,
    web_ip: ?[]const u8 = null,
    /// `zeg web --timeout <SEC>` (only valid with `--status`; accepted for
    /// zeg compatibility, the status probe itself does not need it).
    web_timeout_set: bool = false,
    // ---- login-token management (`zeg web --create-token` etc.) ----
    web_create_token: bool = false,
    web_create_read_only_token: bool = false,
    web_token_name: ?[]const u8 = null,
    web_revoke_token: ?[]const u8 = null,
    web_revoke_all_tokens: bool = false,
    web_list_tokens: bool = false,
    /// `--public-url` / `--host`: address advertised to users (e.g.
    /// `https://zeg.example.com` behind nginx/frp). Its path part (if any) is
    /// also the prefix the gateway serves under, e.g.
    /// `https://zeg.example.com/user/alice` -> `/user/alice`.
    web_public_url: ?[]const u8 = null,
    /// `--base-path <P>`: serve under this path prefix when a reverse proxy
    /// keeps it (frp `locations`, nginx `location /user/alice/`). Defaults to
    /// the path part of `--public-url`.
    web_base_path: ?[]const u8 = null,
    // ---- frpc bootstrap (`zeg web --install`) ----
    web_install: bool = false,
    // ---- portal login (`zeg web --login`) ----
    /// `--login`: fetch the tunnel config from the portal with a tenant token.
    web_login: bool = false,
    /// `--user <NAME>`: portal user id (also `$ZEG_USER`).
    login_user: ?[]const u8 = null,
    /// `--token <TOKEN>`: portal-issued tenant token (`$ZEG_TOKEN`, else stdin).
    login_token: ?[]const u8 = null,
    /// `--portal <URL>`: portal base URL (also `$ZEG_PORTAL`).
    login_portal: ?[]const u8 = null,
    // ---- `zeg web --login` runtime (it also starts the tunnel) ----
    /// `--interval <SEC>`: heartbeat interval while `--login` supervises
    /// frpc/the gateway (default 15).
    login_interval: ?u16 = null,
    /// `--once`: start the tunnel, report once, exit (cron/timer/tests).
    login_once: bool = false,
    /// `--credential <PATH>`: credential file written by `--login`.
    credential_path: ?[]const u8 = null,
    /// `--no-gateway`: `--login` manages frpc only (gateway runs elsewhere).
    login_no_gateway: bool = false,
    /// `--no-frpc`: `--login` manages the gateway only (frpc runs under
    /// systemd/launchd); revocation then takes effect on its next reconnect.
    login_no_frpc: bool = false,
    /// `--logout`: disconnect from the portal — stop the `--login` supervisor
    /// (with its frpc and gateway) and a standalone daemonized gateway — but
    /// keep the credential, so the next `--login` reuses the token instead of
    /// asking for it again.
    web_logout: bool = false,
    /// `--forget`: with `--logout`, also delete the credential and the
    /// generated `frpc.toml` (token rotated, machine handed over, …).
    logout_forget: bool = false,
    /// `--up`: enable the web channel of one session (`--session <NAME>`,
    /// `$ZEG_SESSION_NAME` inside a pane, or the only live session). A named
    /// session that is not running is started (detached) first.
    web_up: bool = false,
    /// `--down`: disable it again (removes the session's token file).
    web_down: bool = false,
    /// `--frp-server <HOST>`: `serverAddr` of the frps relay.
    frp_server: ?[]const u8 = null,
    /// `--frp-port <PORT>`: `serverPort` of the frps relay (default 7000).
    frp_port: ?u16 = null,
    /// `--frp-token <TOKEN>` / `$ZEG_FRP_TOKEN`: frps auth token.
    frp_token: ?[]const u8 = null,
    /// `--frp-remote-port <PORT>`: public port frps listens on (default: the
    /// gateway port).
    frp_remote_port: ?u16 = null,
    /// `--frp-version <V>`: pin the frpc release instead of "latest".
    frp_version: ?[]const u8 = null,
    /// `--frp-from <DIR|URL>`: release mirror holding the archive + checksums.
    frp_from: ?[]const u8 = null,
    /// `--frp-bin <PATH>`: install the `frpc` binary exactly there.
    frp_bin: ?[]const u8 = null,
    /// `--frp-config <PATH>`: `frpc.toml` to write.
    frp_config: ?[]const u8 = null,
    /// `--frp-mode tcp|http`: `tcp` (remotePort, default) or `http` (vhost +
    /// path prefix, for path-based multi-tenant deployments).
    frp_mode: ?[]const u8 = null,
    /// `--frp-domain <HOST>`: `type = "http"` only. Defaults to the host of
    /// `--public-url`.
    frp_domain: ?[]const u8 = null,
    /// `--frp-path <PREFIX>`: `type = "http"` only, must be lowercase and end
    /// with `/` (e.g. `/user/alice/`). Defaults to the path part of
    /// `--public-url` plus a trailing slash.
    frp_path: ?[]const u8 = null,
    /// `--frp-user <NAME>`: tenant key (`user` + `metadatas.user` in frpc.toml;
    /// frps uses it to prefix proxy names and the auth plugin reads it).
    frp_user: ?[]const u8 = null,
    /// `--frp-user-token <TOKEN>` / `$ZEG_FRP_USER_TOKEN`: per-tenant token
    /// written to `metadatas.token` (validated by the frps auth plugin).
    frp_user_token: ?[]const u8 = null,
    /// Do not reuse an existing `frpc.toml` / reinstall a present `frpc`.
    frp_force: bool = false,
    /// `--key-file <PATH>`: raw 32-byte key used by `--login`'s encrypted
    /// `frpc.toml` (and the supervisor). Defaults to
    /// `<data dir>/frp/config.key`.
    key_file: ?[]const u8 = null,
    /// `--auth-key-file <PATH>`: per-tenant `X-Zeg-Auth` key set for `--serve`
    /// (and where `--login` writes it). Defaults to
    /// `<data dir>/frp/gateway-auth.key`.
    auth_key_file: ?[]const u8 = null,
    /// `--require-signed-auth`: reject portal shortcuts without `X-Zeg-Auth`.
    require_signed_auth: bool = false,
    /// `--no-require-signed-auth`: opt out of the (now default) requirement
    /// for a signed portal identity. Only for throw-away/demo gateways that
    /// are reachable from the internet: they then trust the fixed session
    /// token alone.
    no_require_signed_auth: bool = false,
    /// `--trusted-proxy-cidr <CIDR[,CIDR]>`: peers allowed to use the portal
    /// shortcut (extra defence behind Traefik).
    trusted_proxy_cidrs: ?[]const u8 = null,
    /// `--max-connections <N>`: cap on live browser terminals served by
    /// `--serve` (0/unset = unlimited). `--login` writes the portal's plan
    /// value into config.kdl as `web_max_connections`.
    max_connections: ?u32 = null,
    /// `--frp-no-brew`: never use Homebrew, always the release archive.
    frp_no_brew: bool = false,
    /// `--dry-run`: report what would happen, change nothing.
    dry_run: bool = false,
    option_key: ?[]const u8 = null,
    option_value: ?[]const u8 = null,
    yes: bool = false,
    /// `--pinned [true|false]` (floating panes only); null = unset.
    pinned_value: ?bool = null,
    stacked: bool = false,
    close_replaced_pane: bool = false,
    near_current_pane: bool = false,
    /// `--borderless [true|false]`.
    borderless: ?bool = null,
    x: ?[]const u8 = null,
    y: ?[]const u8 = null,
    width: ?[]const u8 = null,
    height: ?[]const u8 = null,
    tab_id: ?usize = null,
    /// `zeg edit --target-role editor`: stack the editor on that layout role.
    target_role: ?[]const u8 = null,
    block_until_closes: bool = false,
    block_until_exit_success: bool = false,
    block_until_exit_failure: bool = false,
    block_until_exit: bool = false,
};

const CliOptions = struct {
    /// Query-action flags for `zeg action list-panes ...` etc.
    const CliActionOptions = struct {
        action: []const u8 = "",
        /// All tokens after `zeg action` (owned) — used by the clap-style
        /// `action <subcommand> [FLAGS]` parser, with `action` kept for the
        /// legacy `name:value` syntax.
        args: [][]const u8 = &.{},
        show_tab: bool = false,
        show_command: bool = false,
        show_state: bool = false,
        show_geometry: bool = false,
        show_all: bool = false,
        output_json: bool = false,
        show_dimensions: bool = false,
        show_panes: bool = false,
        show_layout: bool = false,
    };

    /// Flags for `zeg list-sessions` (mirrors zeg's ListSessions).
    const ListSessionsArgs = struct {
        no_formatting: bool = false,
        short: bool = false,
        reverse: bool = false,
    };

    mode: union(enum) {
        server,
        client: struct { session: []const u8 },
        setup: utils.setup.Setup,
        help,
        help_command: []const u8,
        version,
        list_sessions: ListSessionsArgs,
        attach: struct {
            session: ?[]const u8,
            create: bool,
            /// Remote share URL (`zeg attach <url>` / `--url`).
            url: ?[]const u8 = null,
            token: ?[]const u8 = null,
            ca_cert: ?[]const u8 = null,
            insecure: bool = false,
            trust_remote: bool = false,
        },
        /// `zeg upload <FILE> [<SHARE-URL>]`
        upload: struct {
            file: []const u8,
            url: ?[]const u8 = null,
            token: ?[]const u8 = null,
            ca_cert: ?[]const u8 = null,
            insecure: bool = false,
        },
        kill_session: ?[]const u8,
        delete_session: struct { target: ?[]const u8, force: bool },
        kill_all_sessions: bool,
        delete_all_sessions: struct { yes: bool, force: bool },
        // Implemented subcommands
        cli_subscribe: CliSubArgs,
        cli_pipe: CliSubArgs,
        cli_action: CliActionOptions,
        cli_run: struct { args: CliSubArgs, command: []const u8, cmd_args: [][]const u8 },
        cli_edit: struct { args: CliSubArgs, file: []const u8 },
        /// Built-in file-tree TUI (`zeg file-tree`).
        cli_file_tree: struct { root: []const u8, target_role: []const u8, no_quit: bool = false },
        cli_plugin: CliSubArgs,
        cli_watch: ?[]const u8,
        cli_web: CliSubArgs,
        /// `zeg web --create-token|--list-tokens|--revoke-token|...`
        cli_web_tokens: CliSubArgs,
        /// `zeg web --install`: install frpc, write its tunnel config, and
        /// enable the gateway defaults in config.kdl.
        cli_web_install: CliSubArgs,
        /// `zeg web --login`: fetch the tunnel config from the portal and write
        /// it (plus a 0600 credential file), then print the next steps.
        cli_web_login: CliSubArgs,
        /// `zeg web --logout`: disconnect (stop the tunnel + gateway) and, with
        /// `--forget`, delete the credential and the tunnel config.
        cli_web_logout: CliSubArgs,
        /// `zeg web --session <NAME> --up|--down`: turn one session's web
        /// channel on or off (the token file the gateway authenticates with).
        cli_web_session: CliSubArgs,
        /// Standalone multi-session web gateway (`zeg web --serve`).
        /// `null` fields fall back to config.kdl, then to the built-in default.
        web_gateway: struct {
            ip: ?[]const u8 = null,
            port: ?u16 = null,
            /// false = daemonize (default), true = foreground.
            foreground: bool = false,
            public_url: ?[]const u8 = null,
            /// Explicit prefix override; null = derive from `public_url`.
            base_path: ?[]const u8 = null,
            auth_key_file: ?[]const u8 = null,
            /// null = default (require signed auth), false = `--no-require-…`.
            require_signed_auth: ?bool = null,
            trusted_proxy_cidrs: ?[]const u8 = null,
            max_connections: ?u32 = null,
        },
        /// `zeg update [--check] [--force] [--version <V>] [--from <url|dir>]`
        /// (`upgrade` is accepted as an alias).
        update: utils.upgrade.Options,
        list_aliases,
        cli_options: CliSubArgs,
    } = .{ .client = .{ .session = "" } },
    session_name: ?[]const u8 = null,
    socket_path: []const u8 = DEFAULT_SOCKET,
    /// True when `--socket` was given explicitly; otherwise the per-user
    /// socket directory is used.
    socket_explicit: bool = false,
    config: ?[]const u8 = null,
    config_dir: ?[]const u8 = null,
    data_dir: ?[]const u8 = null,
    debug: bool = false,
    no_daemon: bool = false,
    /// `--clean` / `setup --clean`: ignore the user configuration and use the
    /// built-in defaults (matches `zeg setup --clean`).
    clean: bool = false,
    /// `-l/--layout`: layout for the content area of a *new* session. Raw
    /// argv value.
    layout: ?[]const u8 = null,
    /// Built-in layout preset name (`default`, `ide`, ...), if selected.
    layout_preset: ?[]const u8 = null,
    /// Resolved absolute layout path (null = built-in default layout).
    layout_path: ?[]const u8 = null,
};

/// Resolve the config file path for client-side plugin alias lookups.
/// Returns owned memory or null.
/// Session name derived from a socket path (`/tmp/zeg-x/name.sock` → `name`).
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

/// Read the per-session web auth token from
/// `$HOME/.local/share/zeg/remote_tokens/<session>.json`, if present.
/// Sessions with at least one browser attached right now, read from the mirror
/// `zeg web --serve` writes (`<cache>/live-<port>.state`). Empty when the
/// gateway is down or nothing is attached; unparsable lines are skipped so a
/// read that races a write cannot invent a session.
/// A session with at least one browser attached (from the gateway mirror).
const LiveWebSession = struct { name: []u8, count: u32 };

fn readLiveState(allocator: std.mem.Allocator, port: u16, out: *std.ArrayList(LiveWebSession)) void {
    const dir = utils.home.findDefaultCacheDir(allocator) orelse return;
    defer allocator.free(dir);
    const path = std.fmt.allocPrint(allocator, "{s}/live-{d}.state", .{ dir, port }) catch return;
    defer allocator.free(path);
    const z = allocator.dupeSentinel(u8, path, 0) catch return;
    defer allocator.free(z);
    const fd = C.open(z.ptr, 0, @as(u32, 0)); // O_RDONLY
    if (fd < 0) return;
    defer _ = C.close(fd);
    var buf: [4096]u8 = undefined;
    const n = C.read(fd, &buf, buf.len);
    if (n <= 0) return;
    var lines = std.mem.splitScalar(u8, buf[0..@intCast(n)], '\n');
    while (lines.next()) |line| {
        const sp = std.mem.lastIndexOfScalar(u8, line, ' ') orelse continue;
        const name = std.mem.trim(u8, line[0..sp], " \t");
        if (name.len == 0) continue;
        const count = std.fmt.parseInt(u32, std.mem.trim(u8, line[sp + 1 ..], " \t"), 10) catch continue;
        if (count == 0) continue;
        const dup = allocator.dupe(u8, name) catch continue;
        out.append(allocator, .{ .name = dup, .count = count }) catch allocator.free(dup);
    }
}

/// Canonical `name=count` string for the live map, so the supervisor can spot
/// an attach/detach without posting the whole state. Sorted, so file order does
/// not matter.
fn liveSignature(allocator: std.mem.Allocator, live: []const LiveWebSession) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(allocator);
    for (live) |e| names.append(allocator, e.name) catch {};
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    for (names.items) |name| {
        for (live) |e| {
            if (!std.mem.eql(u8, e.name, name)) continue;
            try out.print(allocator, "{s}={d};", .{ name, e.count });
        }
    }
    return out.toOwnedSlice(allocator);
}

fn readWebToken(allocator: std.mem.Allocator, session_name: []const u8) ?[]u8 {
    if (!utils.sessions.isValidSessionName(session_name)) return null;
    const home = std.mem.span(std.c.getenv("HOME") orelse "/tmp");
    const path = std.fmt.allocPrint(
        allocator,
        "{s}/.local/share/zeg/remote_tokens/{s}.json",
        .{ home, session_name },
    ) catch return null;
    defer allocator.free(path);
    const z = allocator.dupeSentinel(u8, path, 0) catch return null;
    defer allocator.free(z);
    const fd = C.open(z.ptr, 0, @as(u32, 0)); // O_RDONLY
    if (fd < 0) return null;
    defer _ = C.close(fd);
    var buf: [4096]u8 = undefined;
    const n = C.read(fd, &buf, buf.len);
    if (n <= 0) return null;
    const content = buf[0..@intCast(n)];
    const marker = "\"token\":\"";
    const idx = std.mem.indexOf(u8, content, marker) orelse return null;
    const after = content[idx + marker.len ..];
    const end = std.mem.indexOfScalar(u8, after, '"') orelse return null;
    return allocator.dupe(u8, after[0..end]) catch null;
}

/// Generate a 64-hex-character (256-bit) login token from the OS CSPRNG.
/// Mirrors the session tokens in `remote_tokens/<session>.json`.
fn generateWebToken() [64]u8 {
    var raw: [32]u8 = undefined;
    const io = std.Io.Threaded.global_single_threaded.io();
    io.randomSecure(&raw) catch io.random(&raw);
    return std.fmt.bytesToHex(raw, .lower);
}

/// First unused `token_<N>` name (upstream's default naming), or null
/// when no free slot exists.
fn autoWebTokenName(allocator: std.mem.Allocator, buf: *[32]u8) ?[]const u8 {
    var tokens = utils.web_authentication_tokens.listTokens(allocator) catch return null;
    defer {
        for (tokens.items) |t| {
            allocator.free(t.name);
            allocator.free(t.created_at);
        }
        tokens.deinit(allocator);
    }
    var i: usize = 1;
    while (i < 10_000) : (i += 1) {
        const candidate = std.fmt.bufPrint(buf, "token_{d}", .{i}) catch return null;
        var exists = false;
        for (tokens.items) |t| {
            if (std.mem.eql(u8, t.name, candidate)) {
                exists = true;
                break;
            }
        }
        if (!exists) return candidate;
    }
    return null;
}

/// Format a stored `created_at` (unix seconds) as UTC
/// `YYYY-MM-DD HH:MM:SS`. Returns the raw value for unparsable/out-of-range
/// input so the caller can always print something.
fn formatCreatedAtUTC(buf: []u8, raw: []const u8) []const u8 {
    const secs = std.fmt.parseInt(u64, raw, 10) catch return raw;
    // Keep the epoch conversion in range (year <= 9999).
    if (secs > 253_402_300_799) return raw;
    const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = secs };
    const year_day = epoch_seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch_seconds.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{
        year_day.year,
        month_day.month.numeric(),
        @as(u16, month_day.day_index) + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
    }) catch raw;
}

fn freeTokenList(allocator: std.mem.Allocator, tokens: *std.ArrayList(utils.web_authentication_tokens.TokenInfo)) void {
    for (tokens.items) |t| {
        allocator.free(t.name);
        allocator.free(t.created_at);
    }
    tokens.deinit(allocator);
}

fn tokenCreatedAtLessThan(_: void, a: utils.web_authentication_tokens.TokenInfo, b: utils.web_authentication_tokens.TokenInfo) bool {
    const ai = std.fmt.parseInt(u64, a.created_at, 10) catch 0;
    const bi = std.fmt.parseInt(u64, b.created_at, 10) catch 0;
    if (ai != bi) return ai < bi;
    return std.mem.lessThan(u8, a.name, b.name);
}

/// `zeg web --list-tokens`: print `name: created at <date> [READ-ONLY]`.
fn cmdListWebTokens(allocator: std.mem.Allocator) void {
    var tokens = utils.web_authentication_tokens.listTokens(allocator) catch {
        std.debug.print("Failed to list tokens\n", .{});
        std.process.exit(2);
    };
    defer freeTokenList(allocator, &tokens);

    // Upstream lists tokens ordered by creation time.
    std.mem.sort(utils.web_authentication_tokens.TokenInfo, tokens.items, {}, tokenCreatedAtLessThan);
    for (tokens.items) |t| {
        var when_buf: [32]u8 = undefined;
        const when = formatCreatedAtUTC(&when_buf, t.created_at);
        stdoutPrint("{s}: created at {s}{s}\n", .{ t.name, when, if (t.read_only) " [READ-ONLY]" else "" });
    }
}

/// Base URL used for the links printed after `--create-token`:
/// CLI `--public-url` > running gateway state > config > bind defaults.
fn resolveTokenDisplayBase(
    allocator: std.mem.Allocator,
    opts: CliOptions,
    cli_public_url: ?[]const u8,
) ?[]u8 {
    var cfg = resolveWebGatewayDefaults(allocator, opts);
    defer cfg.deinit(allocator);

    var state_ip: ?[]u8 = null;
    var state_public: ?[]u8 = null;
    var state_port: u16 = 0;
    defer if (state_ip) |p| allocator.free(p);
    defer if (state_public) |p| allocator.free(p);
    if (server_root.web.readGatewayState(allocator)) |gw| {
        state_ip = gw.ip;
        state_public = gw.public_url;
        state_port = gw.port;
    }

    if (cli_public_url orelse state_public orelse cfg.public_url) |raw| {
        return utils.web_url.normalizeBase(allocator, raw) catch {
            std.debug.print(
                "zeg web: invalid public address '{s}' (expected host[:port] or http(s)://host[:port][/prefix])\n",
                .{raw},
            );
            std.process.exit(2);
        };
    }

    var ip: []const u8 = state_ip orelse cfg.ip orelse "127.0.0.1";
    if (std.mem.eql(u8, ip, "0.0.0.0") or std.mem.eql(u8, ip, "::")) ip = "127.0.0.1";
    const port: u16 = if (state_ip != null) state_port else (cfg.port orelse DEFAULT_WEB_GATEWAY_PORT);
    return std.fmt.allocPrint(allocator, "http://{s}:{d}", .{ ip, port }) catch null;
}

/// Session name used for the links printed after `--create-token`:
/// `--session` > `$ZEG_SESSION_NAME` > the only live session (null when
/// ambiguous/absent, in which case a template is printed instead).
fn resolveTokenUrlSession(allocator: std.mem.Allocator, requested: ?[]const u8) ?[]u8 {
    if (requested) |n| {
        if (n.len > 0) return allocator.dupe(u8, n) catch null;
    }
    if (std.c.getenv("ZEG_SESSION_NAME")) |v| {
        const s = std.mem.span(v);
        if (s.len > 0) return allocator.dupe(u8, s) catch null;
    }
    if (utils.sessions.getSessions(allocator)) |sessions_const| {
        var sessions = sessions_const;
        defer {
            for (sessions.items) |si| allocator.free(si.name);
            sessions.deinit(allocator);
        }
        if (sessions.items.len == 1) {
            return allocator.dupe(u8, sessions.items[0].name) catch null;
        }
    } else |_| {}
    return null;
}

/// Local loopback base URL for the gateway on this machine (used when
/// `zeg upload` omits the share URL inside an attached session shell).
fn resolveLocalGatewayBase(allocator: std.mem.Allocator, opts: CliOptions) ?[]u8 {
    var cfg = resolveWebGatewayDefaults(allocator, opts);
    defer cfg.deinit(allocator);

    var state_ip: ?[]u8 = null;
    var state_port: u16 = 0;
    defer if (state_ip) |p| allocator.free(p);
    if (server_root.web.readGatewayState(allocator)) |gw| {
        state_ip = gw.ip;
        if (gw.public_url) |p| allocator.free(p);
        state_port = gw.port;
    }

    var ip: []const u8 = state_ip orelse cfg.ip orelse "127.0.0.1";
    if (std.mem.eql(u8, ip, "0.0.0.0") or std.mem.eql(u8, ip, "::") or std.mem.eql(u8, ip, "[::]"))
        ip = "127.0.0.1";
    const port: u16 = if (state_ip != null) state_port else (cfg.port orelse DEFAULT_WEB_GATEWAY_PORT);
    if (std.mem.indexOfScalar(u8, ip, ':') != null and !std.mem.startsWith(u8, ip, "[")) {
        return std.fmt.allocPrint(allocator, "http://[{s}]:{d}", .{ ip, port }) catch null;
    }
    return std.fmt.allocPrint(allocator, "http://{s}:{d}", .{ ip, port }) catch null;
}

/// `zeg upload <FILE> [<SHARE-URL>]`: PUT the local file into the session's
/// web file store. Without a URL, use the current session's local web channel
/// (works inside a pane of `zeg attach --url` / any zeg session).
fn runUpload(allocator: std.mem.Allocator, opts: CliOptions, up: anytype) void {
    var url_owned: ?[]u8 = null;
    defer if (url_owned) |u| allocator.free(u);
    var token_owned: ?[]u8 = null;
    defer if (token_owned) |t| allocator.free(t);

    const target_url: []const u8 = if (up.url) |u| u else blk: {
        const session = resolveTokenUrlSession(allocator, opts.session_name) orelse {
            std.debug.print(
                "zeg upload: no session selected\n" ++
                    "  pass the share URL, or run inside a session pane / with --session <NAME>\n",
                .{},
            );
            std.process.exit(1);
        };
        defer allocator.free(session);
        token_owned = readWebToken(allocator, session) orelse {
            std.debug.print(
                "zeg upload: session '{s}' has no web token\n" ++
                    "  enable it with: zeg web --session {s} --up\n",
                .{ session, session },
            );
            std.process.exit(1);
        };
        const base = resolveLocalGatewayBase(allocator, opts) orelse {
            std.debug.print("zeg upload: cannot resolve the local web gateway address\n", .{});
            std.process.exit(1);
        };
        defer allocator.free(base);
        url_owned = utils.web_url.pageUrl(allocator, base, session, token_owned.?) catch {
            std.debug.print("zeg upload: cannot build the gateway URL\n", .{});
            std.process.exit(1);
        };
        break :blk url_owned.?;
    };

    const token_override: ?[]const u8 = if (token_owned) |t| t else up.token;
    var outcome = client_root.remote.uploadFile(allocator, .{
        .url = target_url,
        .token = token_override,
        .ca_cert = up.ca_cert,
        .insecure = up.insecure,
    }, up.file) catch |err| {
        switch (err) {
            error.InvalidFileName => std.debug.print(
                "zeg upload: invalid file name (use a basename without slashes/control characters)\n",
                .{},
            ),
            error.FileOpenFailed => std.debug.print("zeg upload: cannot open '{s}'\n", .{up.file}),
            error.NotRegularFile => std.debug.print("zeg upload: not a regular file: '{s}'\n", .{up.file}),
            error.InvalidShareUrl, error.UnsupportedUrlScheme, error.MissingSessionInUrl, error.InvalidSessionName, error.MissingShareToken => std.debug.print(
                "zeg upload: invalid share URL or missing token ({s})\n",
                .{@errorName(err)},
            ),
            error.ConnectFailed => std.debug.print("zeg upload: cannot connect to the gateway\n", .{}),
            error.CaCertOpenFailed => std.debug.print("zeg upload: could not open --ca-cert file\n", .{}),
            error.CaCertInvalid => std.debug.print("zeg upload: --ca-cert file contains no valid certificates\n", .{}),
            error.CaBundleFailed => std.debug.print("zeg upload: could not load the system CA bundle\n", .{}),
            else => std.debug.print("zeg upload: failed: {s}\n", .{@errorName(err)}),
        }
        std.process.exit(1);
    };
    defer outcome.deinit(allocator);

    if (outcome.status != 200 and outcome.status != 201) {
        const body = std.mem.trim(u8, outcome.body, " \t\r\n");
        if (body.len > 0) {
            std.debug.print("zeg upload: HTTP {d}: {s}\n", .{ outcome.status, body });
        } else {
            std.debug.print("zeg upload: HTTP {d}\n", .{outcome.status});
        }
        std.process.exit(1);
    }

    const name = std.fs.path.basename(up.file);
    var saved_path: ?[]const u8 = null;
    if (std.json.parseFromSlice(std.json.Value, allocator, outcome.body, .{})) |parsed_const| {
        var parsed = parsed_const;
        defer parsed.deinit();
        if (parsed.value == .object) {
            if (parsed.value.object.get("path")) |v| {
                if (v == .string) saved_path = v.string;
            }
        }
        if (saved_path) |p| {
            stdoutPrint("Uploaded {s} -> {s}\n", .{ name, p });
            return;
        }
    } else |_| {}
    stdoutPrint("Uploaded {s}\n", .{name});
}

/// Is a session with this name currently running (active or detached)?
fn sessionRunning(allocator: std.mem.Allocator, name: []const u8) bool {
    if (utils.sessions.getSessions(allocator)) |sessions_const| {
        var sessions = sessions_const;
        defer {
            for (sessions.items) |si| allocator.free(si.name);
            sessions.deinit(allocator);
        }
        for (sessions.items) |si| {
            if (std.mem.eql(u8, si.name, name)) return true;
        }
    } else |_| {}
    return false;
}

/// `zeg web --session <NAME> --up|--down`: turn one session's web channel on or
/// off. A session has **no** browser access until it is enabled: `--up` writes
/// `~/.local/share/zeg/remote_tokens/<session>.json` (the token `zeg web
/// --serve` authenticates against and prints as page/ws URLs), `--down` removes
/// it, which makes the gateway refuse new handshakes for that session.
///
/// The session is `--session <NAME>`, else `$ZEG_SESSION_NAME` (set inside a
/// zeg pane), else the only live session.
fn runWebSessionChannel(alloc: std.mem.Allocator, exe_name: []const u8, opts: CliOptions, a: CliSubArgs) !void {
    const action: []const u8 = if (a.web_up) "up" else "down";
    const session = resolveTokenUrlSession(alloc, opts.session_name) orelse {
        std.debug.print(
            "zeg web: {s} failed — no session selected\n" ++
                "  name one with --session <NAME> (inside a zeg pane it is implied,\n" ++
                "  and so it is with a single running session)\n",
            .{action},
        );
        std.process.exit(2);
    };
    defer alloc.free(session);

    if (a.web_up) {
        // A channel for a session that does not exist has nothing to attach to,
        // so the session is started (detached, no client) instead of failing:
        // with the tunnel up, `zeg web -s work --up` should leave a working
        // browser link behind.
        var started_here = false;
        if (!sessionRunning(alloc, session)) {
            startDetachedSession(alloc, exe_name, opts, session) catch |err| {
                std.debug.print(
                    "zeg web: up failed — cannot start session '{s}' ({s})\n" ++
                        "  start it yourself with: zeg -s {s}\n",
                    .{ session, @errorName(err), session },
                );
                std.process.exit(1);
            };
            started_here = true;
        }
        const token = server_root.web.loadOrCreateToken(alloc, session) orelse {
            std.debug.print("zeg web: up failed — cannot save the session token (is $HOME writable?)\n", .{});
            std.process.exit(1);
        };
        defer alloc.free(token);

        // Which address to advertise:
        //
        //   1. an explicit `--public-url` on this invocation always wins — the
        //      user is describing the address they front the gateway with
        //      (their own reverse proxy / intranet name), and that is a
        //      statement about this run, not a stale artifact;
        //   2. otherwise it depends on whether this machine is *actually
        //      connected* to the portal, not on whether a credential is lying
        //      around: `zeg web --logout` deliberately keeps `credential.json`
        //      (so the next `--login` needs no token) while stopping the tunnel,
        //      and a portal URL printed in that state is a link to nothing;
        //   3. and with neither, the loopback address.
        const tunnel_live = a.web_public_url != null or tunnelConnected(alloc, opts, a);
        const base: ?[]u8 = if (tunnel_live)
            resolveTokenDisplayBase(alloc, opts, a.web_public_url)
        else
            localBase(alloc, opts, a);
        defer if (base) |b| alloc.free(b);
        // Without a tunnel the printed link only works if a local gateway is
        // actually listening; `--up` itself never starts the gateway.
        var local_gw_port: u16 = 0;
        const local_gateway_up = if (!tunnel_live) blk: {
            var gw_cfg = resolveWebGatewayDefaults(alloc, opts);
            defer gw_cfg.deinit(alloc);
            local_gw_port = a.web_port orelse gw_cfg.port orelse DEFAULT_WEB_GATEWAY_PORT;
            break :blk tcpPortOpen("127.0.0.1", local_gw_port);
        } else true;

        const page_url: ?[]u8 = if (base) |b| utils.web_url.pageUrl(alloc, b, session, token) catch null else null;
        defer if (page_url) |u| alloc.free(u);
        const ws_url: ?[]u8 = if (base) |b| utils.web_url.wsUrl(alloc, b, session, token) catch null else null;
        defer if (ws_url) |u| alloc.free(u);

        std.debug.print("zeg web: web access on for '{s}'{s}\n", .{
            session,
            if (started_here) "  (session started)" else "",
        });
        if (page_url) |u| std.debug.print("  page: {s}\n", .{u});
        if (ws_url) |u| std.debug.print("  ws:   {s}\n", .{u});
        if (!tunnel_live) {
            if (local_gateway_up) {
                std.debug.print(
                    "  this link works on this machine now; from the portal it works\n" ++
                        "  once the tunnel is up: zeg web --login\n",
                    .{},
                );
            } else {
                std.debug.print(
                    "  the local web gateway is not running yet; the link works once\n" ++
                        "  you start it: zeg web --serve --ip 127.0.0.1 --port {d}\n",
                    .{local_gw_port},
                );
            }
        }
        nudgeTunnelSupervisor(alloc);
        return;
    }

    if (server_root.web.deleteSessionToken(alloc, session)) {
        std.debug.print("zeg web: web access off for '{s}'\n", .{session});
        std.debug.print("  browser tabs that are already open keep working until they reload\n", .{});
    } else {
        std.debug.print("zeg web: web access for '{s}' was already off\n", .{session});
    }
    nudgeTunnelSupervisor(alloc);
}

/// Ask a running `zeg web --login` supervisor to heartbeat right now
/// (SIGUSR1) instead of on its next interval, so "My terminal" stops listing a
/// session the moment its channel is switched off. A no-op when no supervisor
/// runs (nothing here reads the token files in that case).
fn nudgeTunnelSupervisor(alloc: std.mem.Allocator) void {
    const pid = utils.frp.readLoginPid(alloc) orelse return;
    _ = C.kill(@intCast(pid), SIGUSR1);
}

/// Start `name` as a detached session server (no client attached) and wait
/// until its socket accepts connections. The same path `zeg attach <name>`
/// takes on a missing session, so `zg web --session <name> --up` can promise a
/// working browser link; the browser is then the first client.
fn startDetachedSession(
    alloc: std.mem.Allocator,
    exe_name: []const u8,
    opts: CliOptions,
    name: []const u8,
) !void {
    if (!utils.sessions.isValidSessionName(name)) return error.InvalidSessionName;
    const dir = try utils.sessions.getSocketDir(alloc);
    defer alloc.free(dir);
    const socket = try std.fmt.allocPrint(alloc, "{s}{s}.sock", .{ dir, name });
    defer alloc.free(socket);

    // A dead server can leave its socket behind; binding would fail on it.
    const z = try alloc.dupeSentinel(u8, socket, 0);
    defer alloc.free(z);
    _ = C.unlink(z.ptr);

    try spawnServer(alloc, exe_name, socket, opts);
    var waited_ms: usize = 0;
    while (waited_ms < 5000) : (waited_ms += 20) {
        if (canConnectToServer(socket)) return;
        _ = C.usleep(20_000);
    }
    return error.ServerStartFailed;
}

/// `zeg web --create-token [--token-name N] [--public-url URL]` /
/// `--create-read-only-token`. The token is shown once and only its file
/// (`~/.config/zeg/tokens`) keeps it. Page/WebSocket links are printed so the
/// result can be pasted into a browser or a script.
fn cmdCreateWebToken(
    allocator: std.mem.Allocator,
    opts: CliOptions,
    requested_name: ?[]const u8,
    read_only: bool,
    cli_public_url: ?[]const u8,
) void {
    var auto_buf: [32]u8 = undefined;
    const name = requested_name orelse autoWebTokenName(allocator, &auto_buf) orelse {
        std.debug.print("Failed to create token: could not find a free name\n", .{});
        std.process.exit(2);
    };
    if (!utils.web_authentication_tokens.isValidTokenName(name)) {
        std.debug.print("Failed to create token: invalid token name '{s}'\n", .{name});
        std.process.exit(2);
    }

    // Resolve the display base before creating anything: an invalid
    // --public-url must not leave a token behind that was never printed.
    const base = resolveTokenDisplayBase(allocator, opts, cli_public_url) orelse {
        std.debug.print("Failed to create token: could not determine the gateway URL\n", .{});
        std.process.exit(2);
    };
    defer allocator.free(base);

    const hex = generateWebToken();
    utils.web_authentication_tokens.createToken(name, read_only, &hex) catch |err| {
        switch (err) {
            error.duplicate_name => std.debug.print(
                "Failed to create token: a token named '{s}' already exists\n",
                .{name},
            ),
            error.invalid_path => std.debug.print("Failed to create token: invalid token name '{s}'\n", .{name}),
            else => std.debug.print("Failed to create token: {s}\n", .{@errorName(err)}),
        }
        std.process.exit(2);
    };

    stdoutPrint("Created token successfully\n\n{s}: {s}{s}\n", .{
        name,
        hex,
        if (read_only) " (read-only)" else "",
    });

    // Print ready-to-paste URLs. The token is global, so one session is enough
    // for the common case; when the session is ambiguous a template is shown.
    const session = resolveTokenUrlSession(allocator, opts.session_name);
    defer if (session) |s| allocator.free(s);

    if (session) |s| {
        const page_url: ?[]u8 = utils.web_url.pageUrl(allocator, base, s, &hex) catch null;
        defer if (page_url) |u| allocator.free(u);
        const ws_url: ?[]u8 = utils.web_url.wsUrl(allocator, base, s, &hex) catch null;
        defer if (ws_url) |u| allocator.free(u);
        if (page_url) |u| stdoutPrint("  page: {s}\n", .{u});
        if (ws_url) |u| stdoutPrint("  ws:   {s}\n", .{u});
    } else {
        stdoutPrint("  page: {s}/?session=<session>#token={s}\n", .{ base, hex });
        const ws_base = utils.web_url.wsBaseAlloc(allocator, base) catch null;
        defer if (ws_base) |w| allocator.free(w);
        if (ws_base) |w| stdoutPrint("  ws:   {s}/ws/<session>?token={s}\n", .{ w, hex });
        stdoutPrint("  (pass --session NAME for concrete URLs; the token works for any session)\n", .{});
    }
}

/// `zeg web --revoke-token <NAME>`.
fn cmdRevokeWebToken(name: []const u8) void {
    if (!utils.web_authentication_tokens.isValidTokenName(name)) {
        std.debug.print("Token by that name does not exist.\n", .{});
        std.process.exit(2);
    }
    utils.web_authentication_tokens.revokeToken(name) catch |err| switch (err) {
        error.token_not_found => {
            std.debug.print("Token by that name does not exist.\n", .{});
            std.process.exit(2);
        },
        else => {
            std.debug.print("Failed to revoke token: {s}\n", .{@errorName(err)});
            std.process.exit(2);
        },
    };
    stdoutPrint("Successfully revoked token.\n", .{});
}

/// `zeg web --revoke-all-tokens`.
fn cmdRevokeAllWebTokens(allocator: std.mem.Allocator) void {
    _ = allocator;
    utils.web_authentication_tokens.revokeAllTokens() catch |err| {
        std.debug.print("Failed to revoke all auth tokens: {s}\n", .{@errorName(err)});
        std.process.exit(2);
    };
    stdoutPrint("Successfully revoked all auth tokens\n", .{});
}

const WebGatewayDefaults = struct {
    ip: ?[]u8 = null,
    port: ?u16 = null,
    public_url: ?[]u8 = null,
    /// True when `public_url` was derived from the kept login credential
    /// rather than configured by the user. Status only advertises it while a
    /// tunnel is actually connected, matching `--up` after `--logout`.
    public_from_credential: bool = false,
    auth_key_file: ?[]u8 = null,
    require_signed_auth: ?bool = null,
    trusted_proxy_cidrs: ?[]u8 = null,
    /// `web_max_connections` written by `zeg web --login` (portal plan).
    max_connections: ?u32 = null,

    fn deinit(self: *WebGatewayDefaults, allocator: std.mem.Allocator) void {
        if (self.ip) |s| allocator.free(s);
        if (self.public_url) |s| allocator.free(s);
        if (self.auth_key_file) |s| allocator.free(s);
        if (self.trusted_proxy_cidrs) |s| allocator.free(s);
    }
};

/// Parse a 1-65535 port for a `zeg web` flag, naming the flag in errors.
fn parseWebPort(flag: []const u8, raw: ?[]const u8) !u16 {
    const value = raw orelse {
        std.debug.print("zeg web: {s} requires a value\n", .{flag});
        return error.MissingValue;
    };
    const port = std.fmt.parseInt(u16, value, 10) catch {
        std.debug.print("zeg web: invalid {s} '{s}' (expected 1-65535)\n", .{ flag, value });
        return error.InvalidPort;
    };
    if (port == 0) {
        std.debug.print("zeg web: invalid {s} '0' (expected 1-65535)\n", .{flag});
        return error.InvalidPort;
    }
    return port;
}

/// Resolve the `zeg web --serve` defaults from config.kdl:
/// `web_bind_ip`/`web_bind_port` (aliases `web_gateway_*`) and
/// `web_public_url` (aliases `web_gateway_public_url`/`web_host`).
/// Missing/unreadable config yields all-null defaults. `--clean` ignores it.
fn resolveWebGatewayDefaults(allocator: std.mem.Allocator, opts: CliOptions) WebGatewayDefaults {
    var out = WebGatewayDefaults{};
    if (opts.clean) return out;
    const path = resolveConfigPath(allocator, opts) orelse return out;
    defer allocator.free(path);
    var rt = utils.input.config.loadRuntimeConfigFromPath(allocator, path) orelse return out;
    defer rt.deinit();
    out.port = rt.web_bind_port;
    if (rt.web_bind_ip) |ip| out.ip = allocator.dupe(u8, ip) catch null;
    if (rt.web_public_url) |u| {
        out.public_url = allocator.dupe(u8, u) catch null;
    } else {
        // No `web_public_url` configured: a machine that ran `zeg web --login`
        // knows its public address (`<portal>/user/<uid>`), so advertise that
        // instead of the loopback bind address. This is what makes the hosted
        // deployment work without hand-editing config.kdl.
        // Custom `--key-file` lives on the web subcommand; the default key is
        // what an ordinary `zeg web --login` wrote next to the credential.
        out.public_url = server_root.web.credentialPublicUrl(allocator, null);
        out.public_from_credential = out.public_url != null;
    }
    if (rt.web_auth_key_file) |p| out.auth_key_file = allocator.dupe(u8, p) catch null;
    out.require_signed_auth = rt.web_auth_require_signed;
    out.max_connections = rt.web_max_connections;
    if (rt.web_auth_trusted_proxy_cidrs) |p| out.trusted_proxy_cidrs = allocator.dupe(u8, p) catch null;
    return out;
}

fn resolveConfigPath(allocator: std.mem.Allocator, opts: CliOptions) ?[]u8 {
    if (opts.config) |f| return allocator.dupe(u8, f) catch null;
    if (opts.config_dir) |d| return std.fmt.allocPrint(allocator, "{s}/config.kdl", .{d}) catch null;
    const cd = utils.home.findDefaultConfigDir(allocator) orelse return null;
    defer allocator.free(cd);
    return std.fmt.allocPrint(allocator, "{s}/config.kdl", .{cd}) catch null;
}

/// True for a bind address the portal shortcuts may trust without a MAC.
/// Refuse a secret file other users can read. `gateway-auth.key` and
/// `config.key` are the only thing standing between a leaked backup and a
/// forged portal identity / decrypted tunnel config, so a 0644 file is a
/// deployment error rather than a warning.
fn checkSecretFileMode(io: std.Io, path: []const u8) !void {
    if (@import("builtin").os.tag == .windows) return;
    const stat = try Io.Dir.cwd().statFile(io, path, .{});
    const mode: u32 = @intCast(@backingInt(stat.permissions) & 0o777);
    if (mode & 0o077 != 0) return error.InsecurePermissions;
}

fn isLoopbackBind(ip: []const u8) bool {
    const v = std.mem.trim(u8, ip, " \t");
    return std.mem.eql(u8, v, "127.0.0.1") or
        std.mem.eql(u8, v, "::1") or
        std.mem.eql(u8, v, "[::1]") or
        std.mem.eql(u8, v, "localhost");
}

/// `zeg web --install`: install `frpc`, write its zeg tunnel, and enable the
/// gateway defaults in config.kdl.
///
/// Everything is idempotent and non-destructive: an existing `frpc.toml` with a
/// `zeg-web` proxy is kept (unless `--frp-force`), an existing `frpc` binary is
/// reused, and `ensureWebDefaults` only fills in what the user has not set.
/// The `POST /api/agent/heartbeat` body: one JSON object with the flag, the
/// version, every session name, the web-enabled ones and the live browser
/// counts. Split out so the shape is testable — a missing brace here made the
/// portal reject the heartbeat and "My terminal" sit on "Connecting…".
fn heartbeatBody(
    alloc: std.mem.Allocator,
    gateway_running: bool,
    sessions: []const []const u8,
    web_sessions: []const []const u8,
    live: []const LiveWebSession,
) ![]u8 {
    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(alloc);
    try body.print(alloc, "{{\"gateway_running\":{s},\"version\":\"{s}\",\"sessions\":[", .{
        if (gateway_running) "true" else "false",
        VERSION,
    });
    for (sessions, 0..) |name, i| {
        if (i > 0) try body.append(alloc, ',');
        try body.append(alloc, '"');
        // Session names are already restricted (no control chars); escape the
        // few JSON metacharacters defensively.
        for (name) |c| {
            if (c == '"' or c == '\\') try body.append(alloc, '\\');
            try body.append(alloc, c);
        }
        try body.append(alloc, '"');
    }
    // Which of them have their web channel on (`zeg web --session X --up`).
    // The portal lists exactly these on "My terminal" and links them.
    try body.appendSlice(alloc, "],\"web_sessions\":[");
    for (web_sessions, 0..) |name, i| {
        if (i > 0) try body.append(alloc, ',');
        try body.append(alloc, '"');
        for (name) |c| {
            if (c == '"' or c == '\\') try body.append(alloc, '\\');
            try body.append(alloc, c);
        }
        try body.append(alloc, '"');
    }
    // Sessions a browser is attached to right now (the gateway's live counts):
    // the portal distinguishes "web-enabled" from "web connected" with these.
    try body.appendSlice(alloc, "],\"live\":{");
    for (live, 0..) |entry, i| {
        if (i > 0) try body.append(alloc, ',');
        try body.append(alloc, '"');
        for (entry.name) |c| {
            if (c == '"' or c == '\\') try body.append(alloc, '\\');
            try body.append(alloc, c);
        }
        try body.append(alloc, '"');
        try body.print(alloc, ":{d}", .{entry.count});
    }
    // Close the live object and the heartbeat body. (The web_sessions array was
    // closed by the `]` that starts "],\"live\":" above.)
    try body.appendSlice(alloc, "}}");

    return body.toOwnedSlice(alloc);
}

/// Reject values that are not safe inside the JSON body we send and that the
/// portal could never issue anyway (username/path are `[a-z0-9-]`, tokens hex).
fn isPortalName(v: []const u8) bool {
    if (v.len == 0 or v.len > 64) return false;
    for (v) |c| {
        if ((c < 'a' or c > 'z') and (c < '0' or c > '9') and c != '-') return false;
    }
    return true;
}

fn isOpaqueToken(v: []const u8) bool {
    if (v.len < 16 or v.len > 256) return false;
    for (v) |c| {
        const ok = (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
        if (!ok) return false;
    }
    return true;
}

/// Read a pasted secret from stdin.
///
/// Reads **one line** (a terminal in canonical mode returns it on Enter) and
/// stops at the newline, so `zeg web --login` does not hang waiting for EOF.
/// Non-interactive use (`echo "$TOKEN" | zeg web --login ...`) still works:
/// the pipe ends after the line.
fn readSecretFromStdin(alloc: std.mem.Allocator) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    var chunk: [256]u8 = undefined;
    const Cread = struct {
        extern "c" fn read(fd: i32, buf: [*]u8, n: usize) isize;
    };
    while (true) {
        const n = Cread.read(0, &chunk, chunk.len);
        if (n <= 0) break;
        const slice = chunk[0..@intCast(n)];
        if (std.mem.indexOfScalar(u8, slice, '\n')) |nl| {
            try buf.appendSlice(alloc, slice[0..nl]);
            break;
        }
        try buf.appendSlice(alloc, slice);
        if (buf.items.len > 4096) return error.TokenTooLong;
    }
    return alloc.dupe(u8, std.mem.trim(u8, buf.items, " \t\r\n"));
}

/// Resolve the tunnel config path used by `--login` and by `--up`/`--logout`
/// liveness checks (`--frp-config` > `<config dir>/frpc.toml`).
fn resolveFrpcConfigPath(allocator: std.mem.Allocator, opts: CliOptions, a: CliSubArgs) ?[]u8 {
    if (a.frp_config) |p| return allocator.dupe(u8, p) catch null;
    const config_path = resolveConfigPath(allocator, opts) orelse return null;
    defer allocator.free(config_path);
    return std.fmt.allocPrint(allocator, "{s}/frpc.toml", .{std.fs.path.dirname(config_path) orelse "."}) catch null;
}

const WebProcKind = enum { login, gateway, frpc };

const WebProcTarget = struct {
    pid: u32,
    kind: WebProcKind,
};

const ManagedProcs = struct {
    allocator: std.mem.Allocator,
    login: std.ArrayList(u32) = .empty,
    gateway: std.ArrayList(u32) = .empty,
    frpc: std.ArrayList(u32) = .empty,

    fn deinit(self: *ManagedProcs) void {
        self.login.deinit(self.allocator);
        self.gateway.deinit(self.allocator);
        self.frpc.deinit(self.allocator);
    }
};

fn addWebProcTarget(
    allocator: std.mem.Allocator,
    targets: *std.ArrayList(WebProcTarget),
    pid: u32,
    kind: WebProcKind,
) void {
    if (pid == 0) return;
    for (targets.items) |t| {
        if (t.pid == pid) return;
    }
    targets.append(allocator, .{ .pid = pid, .kind = kind }) catch {};
}

fn readProcFile(allocator: std.mem.Allocator, path: []const u8, max_len: usize) ?[]u8 {
    const z = allocator.dupeSentinel(u8, path, 0) catch return null;
    defer allocator.free(z);
    const fd = C.open(z.ptr, 0, 0);
    if (fd < 0) return null;
    defer _ = C.close(fd);
    var out: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (out.items.len < max_len) {
        const n = C.read(fd, &buf, buf.len);
        if (n <= 0) break;
        const got: usize = @intCast(n);
        const take = @min(got, max_len - out.items.len);
        out.appendSlice(allocator, buf[0..take]) catch {
            out.deinit(allocator);
            return null;
        };
        if (take < got) break;
    }
    return out.toOwnedSlice(allocator) catch {
        out.deinit(allocator);
        return null;
    };
}

fn cmdlineHasArg(cmdline: []const u8, needle: []const u8) bool {
    var it = std.mem.splitScalar(u8, cmdline, 0);
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, needle)) return true;
    }
    return false;
}

fn cmdlineFrpcConfig(cmdline: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, cmdline, 0);
    _ = it.next(); // argv[0]
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "-c")) return it.next();
    }
    return null;
}

fn procEnvValue(environ: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, environ, 0);
    while (it.next()) |entry| {
        if (entry.len <= key.len or entry[key.len] != '=') continue;
        if (std.mem.eql(u8, entry[0..key.len], key)) return entry[key.len + 1 ..];
    }
    return null;
}

fn envFrpDirAlloc(allocator: std.mem.Allocator, environ: []const u8) ?[]u8 {
    if (procEnvValue(environ, "XDG_DATA_HOME")) |xdg| {
        if (xdg.len > 0) return std.fmt.allocPrint(allocator, "{s}/zeg/frp", .{xdg}) catch null;
    }
    if (procEnvValue(environ, "HOME")) |home| {
        if (home.len > 0) return std.fmt.allocPrint(allocator, "{s}/.local/share/zeg/frp", .{home}) catch null;
    }
    return null;
}

fn currentFrpDirAlloc(allocator: std.mem.Allocator) ?[]u8 {
    const cred = utils.frp.defaultCredentialPath(allocator) catch return null;
    defer allocator.free(cred);
    const dir = std.fs.path.dirname(cred) orelse return null;
    return allocator.dupe(u8, dir) catch null;
}

/// Find live `zeg web --login` / `zeg web --serve` / `frpc` processes that
/// belong to this user and this data directory. PID files alone can be lost
/// (older versions or a second supervisor overwriting `login.pid`), and then
/// `--logout` would leave a tunnel or gateway running.
fn scanManagedProcesses(allocator: std.mem.Allocator, frpc_config_path: ?[]const u8) ManagedProcs {
    var out = ManagedProcs{ .allocator = allocator };
    if (builtin.os.tag != .linux) return out;
    const frp_dir = currentFrpDirAlloc(allocator) orelse return out;
    defer allocator.free(frp_dir);

    const dir = std.c.opendir("/proc") orelse return out;
    defer _ = std.c.closedir(dir);
    const self_pid: u32 = @intCast(C.getpid());

    while (std.c.readdir(dir)) |entry| {
        const name_ptr: [*:0]const u8 = @ptrCast(&entry.name);
        const name = std.mem.sliceTo(name_ptr, 0);
        const pid = std.fmt.parseInt(u32, name, 10) catch continue;
        if (pid == self_pid) continue;

        const cmdline_path = std.fmt.allocPrint(allocator, "/proc/{d}/cmdline", .{pid}) catch continue;
        defer allocator.free(cmdline_path);
        const cmdline = readProcFile(allocator, cmdline_path, 128 * 1024) orelse continue;
        defer allocator.free(cmdline);
        if (cmdline.len == 0) continue;

        const first_end = std.mem.indexOfScalar(u8, cmdline, 0) orelse cmdline.len;
        const argv0 = cmdline[0..first_end];
        const base = std.fs.path.basename(argv0);
        const maybe_zeg = std.mem.eql(u8, base, "zeg");
        const maybe_frpc = std.mem.startsWith(u8, base, "frpc");
        if (!maybe_zeg and !maybe_frpc) continue;

        const env_path = std.fmt.allocPrint(allocator, "/proc/{d}/environ", .{pid}) catch continue;
        defer allocator.free(env_path);
        const environ = readProcFile(allocator, env_path, 256 * 1024) orelse continue;
        defer allocator.free(environ);
        const proc_frp_dir = envFrpDirAlloc(allocator, environ) orelse continue;
        defer allocator.free(proc_frp_dir);
        if (!std.mem.eql(u8, proc_frp_dir, frp_dir)) continue;

        if (maybe_zeg) {
            if (!cmdlineHasArg(cmdline, "web")) continue;
            if (cmdlineHasArg(cmdline, "--login")) {
                out.login.append(allocator, pid) catch {};
            } else if (cmdlineHasArg(cmdline, "--serve") or cmdlineHasArg(cmdline, "--gateway")) {
                out.gateway.append(allocator, pid) catch {};
            }
        } else {
            const cfg = cmdlineFrpcConfig(cmdline) orelse continue;
            const ours = blk: {
                if (frpc_config_path) |cfg_path| {
                    if (std.mem.eql(u8, cfg, cfg_path)) break :blk true;
                }
                if (std.mem.startsWith(u8, cfg, "/proc/self/fd/") or
                    std.mem.startsWith(u8, cfg, "/dev/fd/"))
                {
                    break :blk true;
                }
                break :blk false;
            };
            if (ours) out.frpc.append(allocator, pid) catch {};
        }
    }
    return out;
}

fn removeStaleGatewayState(allocator: std.mem.Allocator) void {
    const still_alive = blk: {
        if (server_root.web.readGatewayState(allocator)) |st| {
            defer {
                allocator.free(st.ip);
                if (st.public_url) |p| allocator.free(p);
            }
            if (st.pid) |pid| break :blk C.kill(@intCast(pid), 0) == 0;
        }
        break :blk false;
    };
    if (still_alive) return;
    const cache_dir = utils.home.findDefaultCacheDir(allocator) orelse return;
    defer allocator.free(cache_dir);
    const path = std.fmt.allocPrint(allocator, "{s}/gateway.state", .{cache_dir}) catch return;
    defer allocator.free(path);
    const z = allocator.dupeSentinel(u8, path, 0) catch return;
    defer allocator.free(z);
    _ = C.unlink(z.ptr);
}

fn webProcLabel(kind: WebProcKind) []const u8 {
    return switch (kind) {
        .login => "`zeg web --login`",
        .gateway => "web gateway",
        .frpc => "tunnel client",
    };
}

/// Stop this machine's daemonized web processes (used by `--logout`, and
/// before a new `--login` replaces an existing supervisor). PID files are the
/// primary source, augmented by a `/proc` scan so orphaned supervisors,
/// gateways and frpc clients from older versions or a lost pid file cannot
/// keep the public URL alive after logout.
fn stopDaemons(
    alloc: std.mem.Allocator,
    opts: CliOptions,
    a: CliSubArgs,
    dry_run: bool,
    quiet: bool,
) usize {
    var targets: std.ArrayList(WebProcTarget) = .empty;
    defer targets.deinit(alloc);

    const frpc_path = resolveFrpcConfigPath(alloc, opts, a);
    defer if (frpc_path) |p| alloc.free(p);

    var procs = scanManagedProcesses(alloc, frpc_path);
    defer procs.deinit();

    if (utils.frp.readLoginPid(alloc)) |pid| addWebProcTarget(alloc, &targets, pid, .login);
    for (procs.login.items) |pid| addWebProcTarget(alloc, &targets, pid, .login);

    if (utils.frp.readFrpcPid(alloc)) |pid| addWebProcTarget(alloc, &targets, pid, .frpc);
    for (procs.frpc.items) |pid| addWebProcTarget(alloc, &targets, pid, .frpc);

    if (server_root.web.readGatewayState(alloc)) |st| {
        defer {
            alloc.free(st.ip);
            if (st.public_url) |p| alloc.free(p);
        }
        if (st.pid) |pid| addWebProcTarget(alloc, &targets, pid, .gateway);
    }
    for (procs.gateway.items) |pid| addWebProcTarget(alloc, &targets, pid, .gateway);

    if (targets.items.len == 0) {
        if (!quiet and !dry_run) std.debug.print("zeg web: nothing running (no daemonized gateway or `--login`)\n", .{});
        if (!dry_run) removeStaleGatewayState(alloc);
        return 0;
    }

    for (targets.items) |t| {
        if (dry_run) {
            std.debug.print("zeg web: would stop {s} (pid {d})\n", .{ webProcLabel(t.kind), t.pid });
        } else {
            std.debug.print("zeg web: stopping {s} (pid {d})\n", .{ webProcLabel(t.kind), t.pid });
        }
    }

    if (dry_run) {
        std.debug.print("zeg web: would stop {d} process(es)\n", .{targets.items.len});
        return targets.items.len;
    }

    // Signal the whole set together; a supervisor also tears down its own
    // children, so the extra targets are idempotent. Give cooperative exit up
    // to 3 s, then SIGKILL anything still alive.
    for (targets.items) |t| {
        if (C.kill(@intCast(t.pid), 0) == 0) _ = C.kill(@intCast(t.pid), SIGTERM);
    }
    var waited: usize = 0;
    while (waited < 3000) : (waited += 100) {
        var any_alive = false;
        for (targets.items) |t| {
            if (C.kill(@intCast(t.pid), 0) == 0) {
                any_alive = true;
                break;
            }
        }
        if (!any_alive) break;
        _ = C.usleep(100_000);
    }
    for (targets.items) |t| {
        if (C.kill(@intCast(t.pid), 0) == 0) _ = C.kill(@intCast(t.pid), SIGKILL);
    }

    for (targets.items) |t| switch (t.kind) {
        .login => utils.frp.clearLoginPidIf(alloc, t.pid),
        .frpc => utils.frp.clearFrpcPidIf(alloc, t.pid),
        .gateway => {},
    };
    removeStaleGatewayState(alloc);

    std.debug.print("zeg web: stopped {d} process(es)\n", .{targets.items.len});
    return targets.items.len;
}

/// `zeg web --logout [--credential <PATH>] [--frp-config <PATH>] [--forget] [--dry-run]`
///
/// Disconnect this machine from the portal: stop the `--login` supervisor (which
/// takes its frpc and gateway down) and a standalone daemonized `--serve`.
/// **The credential is kept**, so a later `zeg web --login` reuses the token
/// instead of prompting for one — logging out is not the same as forgetting.
///
/// `--forget` additionally deletes the credential and the generated `frpc.toml`
/// (token rotated/revoked, machine handed over, or a stale config to rebuild).
fn runWebLogout(alloc: std.mem.Allocator, opts: CliOptions, a: CliSubArgs) !void {
    const credential_path = if (a.credential_path) |p|
        try alloc.dupe(u8, p)
    else
        utils.frp.defaultCredentialPath(alloc) catch |err| {
            std.debug.print("zeg web: logout failed — cannot find your home directory ({s})\n", .{@errorName(err)});
            std.process.exit(2);
        };
    defer alloc.free(credential_path);
    const config_path = resolveConfigPath(alloc, opts) orelse {
        std.debug.print("zeg web: logout failed — cannot find your home directory\n", .{});
        std.process.exit(2);
    };
    defer alloc.free(config_path);
    const frpc_path = if (a.frp_config) |p|
        try alloc.dupe(u8, p)
    else
        try std.fmt.allocPrint(alloc, "{s}/frpc.toml", .{std.fs.path.dirname(config_path) orelse "."});
    defer alloc.free(frpc_path);

    if (a.dry_run) {
        std.debug.print("zeg web: logout (dry run) — nothing was changed\n", .{});
        _ = stopDaemons(alloc, opts, a, true, true);
        std.debug.print("  would {s}\n", .{
            if (a.logout_forget)
                "delete the saved login (the next --login asks for a token)"
            else
                "keep the saved login (--login reconnects without a token)",
        });
        return;
    }

    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const Fs = struct {
        fn exists(io_: std.Io, path: []const u8) bool {
            return if (std.Io.Dir.accessAbsolute(io_, path, .{})) |_| true else |_| false;
        }
        fn remove(io_: std.Io, path: []const u8) bool {
            if (!exists(io_, path)) return false;
            std.Io.Dir.deleteFileAbsolute(io_, path) catch |err| {
                std.debug.print("  could not delete {s}: {s}\n", .{ path, @errorName(err) });
                return false;
            };
            return true;
        }
    };

    const stopped = stopDaemons(alloc, opts, a, false, true);
    if (stopped == 0) {
        std.debug.print("zeg web: already offline — nothing was running\n", .{});
    } else {
        std.debug.print("zeg web: offline — the tunnel and the web gateway are stopped\n", .{});
    }

    if (a.logout_forget) {
        const Remove = Fs;
        const had_credential = Remove.remove(io, credential_path);
        _ = Remove.remove(io, frpc_path);
        if (had_credential) {
            std.debug.print("  saved login deleted: the next --login asks for a token\n", .{});
        } else {
            std.debug.print("  no saved login on this machine: the next --login asks for a token\n", .{});
        }
    } else if (Fs.exists(io, credential_path)) {
        std.debug.print("  saved login kept: --login reconnects without a token\n", .{});
        std.debug.print("  (zeg web --logout --forget deletes it too)\n", .{});
    } else {
        std.debug.print("  no saved login on this machine: the next --login asks for a token\n", .{});
    }
}

/// `zeg web --login` runtime: keep the tunnel and the gateway up and report
/// them to the portal (called at the end of `runWebLogin`).
///
/// Supervises the local side of a hosted tunnel:
///   * receives the credential the portal just validated (portal + user + token),
///   * starts `zeg web --serve --no-daemonize` when the portal says the tunnel is
///     enabled and the gateway is not answering `/healthz`,
///   * POSTs a heartbeat (gateway state, live session names, version) and
///     follows `desired.tunnel` from the answer (revoked -> stop starting).
///
/// `--login` calls this after it has validated the token and written
/// `frpc.toml` + the credential, so one command sets the machine up *and*
/// keeps it running. `--once` does a single pass (cron/timer, tests).
fn superviseTunnel(
    alloc: std.mem.Allocator,
    io: std.Io,
    opts: CliOptions,
    a: CliSubArgs,
    cred: server_root.web.Credential,
    frpc_path: []const u8,
    key_path: []const u8,
) !void {
    var cfg = resolveWebGatewayDefaults(alloc, opts);
    defer cfg.deinit(alloc);
    const gw_ip = a.web_ip orelse cfg.ip orelse "127.0.0.1";
    const gw_port = a.web_port orelse cfg.port orelse DEFAULT_WEB_GATEWAY_PORT;
    const interval = a.login_interval orelse 15;

    var client: std.http.Client = .{ .allocator = alloc, .io = io };
    defer client.deinit();

    // Signals: cooperative shutdown between heartbeats; frpc (our child) is
    // stopped by the defer below, the gateway is a daemon.
    installTunnelSignalHandlers();

    std.debug.print("zeg web: tunnel up — {s}{s}{s}\n", .{
        cred.portal,
        cred.path,
        if (a.login_once) " (one pass)" else "",
    });

    // The gateway must answer under *this* user's prefix; a gateway that only
    // answers at `/` is misconfigured (stale config.kdl or a leftover process)
    // and will 404 every request that frp routes here.
    const prefix = std.mem.trimEnd(u8, cred.path, "/");
    // Probe/dial the gateway where it actually listens: a wildcard bind
    // (`0.0.0.0`) is not a usable peer address for `connect`, especially on
    // macOS, so it maps to loopback exactly like the frpc `localIP` does.
    const probe_ip = utils.frp.localDialIp(gw_ip);

    var frpc: ?std.process.Child = null;
    var gateway_child: ?std.process.Child = null;
    // Server-driven tunnel config (shard/port), refreshed on every heartbeat.
    var desired_frp: ?DesiredFrp = null;
    defer if (desired_frp) |*d| d.deinit(alloc);
    var applied_frp_sig: ?[]u8 = null;
    defer if (applied_frp_sig) |s| alloc.free(s);
    defer stopFrpc(alloc, io, &gateway_child);
    // True when the tunnel client was already running before this command (for
    // example a systemd unit, or another `zeg web --login`): then we neither
    // spawn a duplicate nor stop it on exit.
    var frpc_external = utils.frp.frpcRunning(alloc, frpc_path);
    defer stopFrpc(alloc, io, &frpc);
    if (frpc_external) {
        std.debug.print("  tunnel client already running\n", .{});
    }

    while (!tunnel_stop.load(.acquire)) {
        var gateway_running = gatewayHealthy(alloc, &client, probe_ip, gw_port, prefix);

        // Heartbeat first: the answer decides whether we start anything, so a
        // revoked tunnel never boots the gateway or the tunnel.
        heartbeat(alloc, &client, cred, gateway_running, &.{}, &.{}, &.{}, &desired_frp) catch |err| {
            switch (err) {
                error.PortalUnauthorized => {
                    tunnel_desired = false;
                    std.debug.print(
                        "zeg web: the portal disabled this tunnel — run `zeg web --login` again\n" ++
                            "  with a new token from the portal\n",
                        .{},
                    );
                },
                else => std.debug.print("zeg web: cannot reach the portal ({s}); retrying\n", .{@errorName(err)}),
            }
        };

        // The portal may have moved this tenant to another frps shard (it
        // buckets by uid), which shows up here as a different server_port.
        // Rewrite frpc.toml *before* the spawn branch below so a reconnect uses
        // it, and never on a heartbeat we could not read.
        if (tunnel_desired) {
            if (desired_frp) |*d| {
                syncTunnelConfig(alloc, io, d, cred, frpc_path, key_path, probe_ip, gw_port, &applied_frp_sig, &frpc, &frpc_external);
            }
        }

        // The external client may have exited since the last pass.
        if (frpc_external and !utils.frp.frpcRunning(alloc, frpc_path)) frpc_external = false;

        // frpc exits on a server-side kick, a dropped network or a bad config
        // and does not reconnect by itself. Reap our own child as soon as it is
        // gone, so the branch below starts a replacement instead of believing
        // the tunnel is still up; a crash then costs one `--interval`.
        if (frpc != null and childExited(&frpc)) {
            std.debug.print("  tunnel client exited; restarting\n", .{});
        }

        if (!tunnel_desired) {
            stopFrpc(alloc, io, &frpc);
        } else if (!a.login_no_frpc and frpc == null and !frpc_external) {
            spawnFrpc(alloc, io, frpc_path, key_path, cred.user, cred.frpc_bin, &frpc) catch |err| {
                std.debug.print("zeg web: cannot start the tunnel client ({s})\n", .{@errorName(err)});
            };
        }

        if (!a.login_no_gateway and tunnel_desired and !gateway_running) {
            if (tcpPortOpen(probe_ip, gw_port)) {
                std.debug.print(
                    "zeg web: the gateway on port {d} is not serving this account;\n" ++
                        "  restart it so it picks up the new settings\n",
                    .{gw_port},
                );
            } else if (tunnel_desired) {
                spawnGatewayChild(alloc, io, opts, a, &gateway_child) catch |err| {
                    std.debug.print("zeg web: cannot start the web gateway ({s})\n", .{@errorName(err)});
                };
                // Give it a moment so the heartbeat reports what is true.
                sleepMillis(800);
                gateway_running = gatewayHealthy(alloc, &client, probe_ip, gw_port, prefix);
            }
        }

        // Live session names (the gateway lists only attached/detached ones).
        var sessions: std.ArrayList([]const u8) = .empty;
        defer {
            for (sessions.items) |n| alloc.free(n);
            sessions.deinit(alloc);
        }
        if (utils.sessions.getSessions(alloc)) |list_const| {
            var list = list_const;
            defer {
                for (list.items) |si| alloc.free(si.name);
                list.deinit(alloc);
            }
            for (list.items) |si| {
                const name = alloc.dupe(u8, si.name) catch continue;
                sessions.append(alloc, name) catch alloc.free(name);
            }
        } else |_| {}

        // Sessions whose web channel is on; the portal links these on "My
        // terminal" (the token stays here, the link relies on ForwardAuth).
        var web_sessions: std.ArrayList([]const u8) = .empty;
        defer web_sessions.deinit(alloc);
        for (sessions.items) |name| {
            if (readWebToken(alloc, name)) |tok| {
                alloc.free(tok);
                web_sessions.append(alloc, name) catch {};
            }
        }

        // Browsers currently attached, per session (the gateway mirrors them in
        // the cache dir; stale when it is down, hence the guard).
        var live: std.ArrayList(LiveWebSession) = .empty;
        defer {
            for (live.items) |e| alloc.free(e.name);
            live.deinit(alloc);
        }
        if (gateway_running) readLiveState(alloc, gw_port, &live);

        // Second heartbeat: report the state after the reconcile so the portal
        // shows `gateway_running`/sessions immediately (not one interval late).
        heartbeat(alloc, &client, cred, gateway_running, sessions.items, web_sessions.items, live.items, null) catch {};

        if (a.login_once) break;
        // Sleep in 100 ms slices so SIGTERM (stop) and SIGUSR1 ("report now",
        // sent by `zeg web --session X --up|--down`) are honoured promptly.
        // The live map is also polled every 500 ms: a tab attaching/detaching
        // is reported immediately, because the portal's terminal cap is
        // checked per request and must not lag behind the gateway.
        tunnel_report_now.store(false, .release);
        const last_live_sig = try liveSignature(alloc, live.items);
        defer alloc.free(last_live_sig);
        var waited_ms: u32 = 0;
        var ticks: u32 = 0;
        while (waited_ms < @as(u32, interval) * 1000 and
            !tunnel_stop.load(.acquire) and
            !tunnel_report_now.load(.acquire))
        {
            sleepMillis(100);
            waited_ms += 100;
            ticks += 1;
            if (ticks % 5 != 0 or !gateway_running) continue;

            var now_live: std.ArrayList(LiveWebSession) = .empty;
            defer {
                for (now_live.items) |e| alloc.free(e.name);
                now_live.deinit(alloc);
            }
            readLiveState(alloc, gw_port, &now_live);
            const sig = liveSignature(alloc, now_live.items) catch continue;
            const changed = !std.mem.eql(u8, sig, last_live_sig);
            alloc.free(sig);
            if (changed) break; // `last_live_sig` is freed by the defer
        }
    }
    std.debug.print("zeg web: offline — the tunnel stopped\n", .{});
}

/// Set by the SIGINT/SIGTERM handler so the loop can exit between heartbeats.
var tunnel_stop = std.atomic.Value(bool).init(false);

/// Set by SIGUSR1: cut the sleep short and report state again. A channel that
/// was just switched on/off therefore reaches the portal immediately instead
/// of up to one interval later.
var tunnel_report_now = std.atomic.Value(bool).init(false);

fn tunnelSignalHandler(_: c_int) callconv(.c) void {
    tunnel_stop.store(true, .release);
}

fn installTunnelSignalHandlers() void {
    const Sig = struct {
        extern "c" fn signal(sig: c_int, handler: *const fn (c_int) callconv(.c) void) ?*const anyopaque;
    };
    _ = Sig.signal(SIGINT, tunnelSignalHandler);
    _ = Sig.signal(SIGTERM, tunnelSignalHandler);
    _ = Sig.signal(SIGUSR1, tunnelReportHandler);
}

fn tunnelReportHandler(_: c_int) callconv(.c) void {
    tunnel_report_now.store(true, .release);
}

fn sleepMillis(ms: u32) void {
    const U = struct {
        extern "c" fn usleep(usec: u32) c_int;
    };
    _ = U.usleep(ms * 1000);
}

/// Does something accept TCP connections on `ip:port`? Used only to tell
/// "no gateway" apart from "a gateway that serves another prefix".
fn tcpPortOpen(ip: []const u8, port: u16) bool {
    const S = struct {
        extern "c" fn socket(domain: c_int, type_: c_int, protocol: c_int) c_int;
        extern "c" fn connect(fd: c_int, addr: *const anyopaque, len: u32) c_int;
        extern "c" fn close(fd: c_int) c_int;
        extern "c" fn inet_addr(cp: [*:0]const u8) u32;
        extern "c" fn htons(v: u16) u16;
    };
    const SockAddrIn = extern struct {
        family: u16,
        port: u16,
        addr: u32,
        zero: [8]u8 = @splat(0),
    };
    var ip_buf: [64]u8 = undefined;
    if (ip.len >= ip_buf.len) return false;
    @memcpy(ip_buf[0..ip.len], ip);
    ip_buf[ip.len] = 0;
    const fd = S.socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return false;
    defer _ = S.close(fd);
    var addr = SockAddrIn{ .family = AF_INET, .port = S.htons(port), .addr = S.inet_addr(@ptrCast(&ip_buf)) };
    return S.connect(fd, &addr, @sizeOf(SockAddrIn)) == 0;
}

/// Poll `GET <prefix>/healthz` on the gateway; true only on 200.
fn gatewayHealthy(
    alloc: std.mem.Allocator,
    client: *std.http.Client,
    ip: []const u8,
    port: u16,
    prefix: []const u8,
) bool {
    const url = std.fmt.allocPrint(alloc, "http://{s}:{d}{s}/healthz", .{ ip, port, prefix }) catch return false;
    defer alloc.free(url);
    const uri = std.Uri.parse(url) catch return false;
    var req = client.request(.GET, uri, .{}) catch return false;
    defer req.deinit();
    req.sendBodiless() catch return false;
    var head_buffer: [8 * 1024]u8 = undefined;
    const resp = req.receiveHead(&head_buffer) catch return false;
    return @backingInt(resp.head.status) == 200;
}

/// Copy the parent environment for `spawn`: Zig's `SpawnOptions.environ_map = null`
/// means "empty environment", and a child without `HOME` cannot find
/// `~/.config/zeg/config.kdl` (it would come up with no public URL, i.e. no
/// base path - the gateway then 404s every prefixed request).
fn inheritEnviron(alloc: std.mem.Allocator) !std.process.Environ.Map {
    var map: std.process.Environ.Map = .init(alloc);
    errdefer map.deinit();
    var i: usize = 0;
    while (std.c.environ[i]) |entry| : (i += 1) {
        const kv = std.mem.span(entry);
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        try map.put(kv[0..eq], kv[eq + 1 ..]);
    }
    return map;
}

/// Start `zeg web --serve --no-daemonize` as a child of this process, so it is
/// stopped together with the tunnel (`--login --no-daemonize`/daemonized).
/// Non-blocking "did this child exit on its own?" check that reaps it when it
/// did, so a supervisor can restart it without leaking zombies. `std.process`
/// only exposes a blocking wait, hence the direct `waitpid(WNOHANG)`.
fn childExited(slot: *?std.process.Child) bool {
    const child = slot.* orelse return false;
    if (child.id == null) {
        slot.* = null;
        return true;
    }
    var status: c_int = 0;
    const reaped = std.c.waitpid(child.id.?, &status, std.c.W.NOHANG);
    if (reaped <= 0) return false; // 0: still running; -1: someone else reaped it
    slot.* = null;
    return true;
}

fn spawnGatewayChild(
    alloc: std.mem.Allocator,
    io: std.Io,
    opts: CliOptions,
    a: CliSubArgs,
    slot: *?std.process.Child,
) !void {
    // The gateway is respawned when its health probe fails, so the previous
    // handle is normally a child that already exited: reap it here instead of
    // leaking a zombie (or, worse, signalling a reused pid).
    if (!childExited(slot)) {
        if (slot.*) |*old| {
            old.kill(io); // still running: a second gateway could not bind
            slot.* = null;
        }
    }

    const exe = try std.process.executablePathAlloc(io, alloc);
    defer alloc.free(exe);
    var env = try inheritEnviron(alloc);
    defer env.deinit();

    var argv: [12][]const u8 = .{ exe, "web", "--serve", "--no-daemonize", "", "", "", "", "", "", "", "" };
    var argc: usize = 4;
    if (opts.config) |cfg| {
        argv[argc] = cfg;
        argc += 1;
    }
    if (a.auth_key_file) |p| {
        argv[argc] = "--auth-key-file";
        argv[argc + 1] = p;
        argc += 2;
    }
    if (a.require_signed_auth) {
        argv[argc] = "--require-signed-auth";
        argc += 1;
    }
    if (a.trusted_proxy_cidrs) |p| {
        argv[argc] = "--trusted-proxy-cidr";
        argv[argc + 1] = p;
        argc += 2;
    }
    const child: std.process.Child = try std.process.spawn(io, .{
        .argv = argv[0..argc],
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    slot.* = child;
    std.debug.print("zeg web: started `zeg web --serve --no-daemonize`\n", .{});
}

/// Start `frpc -c <config>`; the supervisor keeps the handle so revocation can
/// stop it. frpc is a normal long-running process (no daemonize), so it stays a
/// child of this process and is reaped by `stopFrpc`.
///
/// An encrypted (`ZEGS1`) config is decrypted in memory and exposed as an
/// anonymous fd inherited by frpc (`frpc -c /proc/self/fd/N`, `/dev/fd/N` on
/// macOS); the plaintext never touches the filesystem.
fn spawnFrpc(
    alloc: std.mem.Allocator,
    io: std.Io,
    config_path: []const u8,
    key_path: []const u8,
    ad_uid: []const u8,
    frpc_bin_hint: []const u8,
    slot: *?std.process.Child,
) !void {
    if (slot.*) |*child| {
        const old_pid: ?u32 = if (child.id) |id| @intCast(id) else null;
        child.kill(io); // idempotent: no-op when the child already exited
        slot.* = null;
        if (old_pid) |pid| utils.frp.clearFrpcPidIf(alloc, pid);
    }
    const frpc_bin = utils.frp.findInstalledBin(alloc, io, frpc_bin_hint) catch |err| switch (err) {
        // findInstalledBin already explained that the binary is too old.
        error.FrpcTooOld => return error.FrpcTooOld,
        else => {
            std.debug.print(
                "zeg web: frpc not found; run `zeg web --login <NAME>` (or `zeg web --install`)\n",
                .{},
            );
            return error.FrpcNotFound;
        },
    };
    defer alloc.free(frpc_bin);

    // The library decrypts (when the file is a ZEGS1 envelope) and hands back
    // an anonymous fd; this process never holds the key.
    var secret = server_root.web.secretFd(alloc, io, config_path, key_path, ad_uid) catch |err| {
        std.debug.print(
            "zeg web: cannot start the tunnel — the saved tunnel config cannot be read ({s})\n" ++
                "  run `zeg web --login --frp-force` to rebuild it\n",
            .{@errorName(err)},
        );
        return err;
    };
    defer secret.deinit(alloc, io);

    var inherit_buf: [1]std.Io.File = undefined;
    var inherit_files: []const std.Io.File = &.{};
    // Linux passes an anonymous memfd (inherited so the child can open
    // `/proc/self/fd/N`); macOS uses a 0600 temp path that is unlinked below
    // once frpc has parsed it.
    if (secret.cleanup == null) {
        inherit_buf[0] = .{ .handle = secret.fd, .flags = .{ .nonblocking = false } };
        inherit_files = &inherit_buf;
    }

    var env = try inheritEnviron(alloc);
    defer env.deinit();
    slot.* = try std.process.spawn(io, .{
        .argv = &.{ frpc_bin, "-c", secret.arg },
        .environ_map = &env,
        .inherit_files = inherit_files,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    if (slot.*.?.id) |id| utils.frp.writeFrpcPid(alloc, @intCast(id));
    std.debug.print("  tunnel client started\n", .{});
    if (secret.cleanup) |p| {
        // frpc loads the config synchronously at startup; give it enough time
        // to open/parse before removing the only on-disk plaintext copy.
        sleepMillis(1000);
        Io.Dir.deleteFileAbsolute(io, p) catch {};
    }
}

fn stopFrpc(alloc: std.mem.Allocator, io: std.Io, slot: *?std.process.Child) void {
    if (slot.*) |*child| {
        const pid: ?u32 = if (child.id) |id| @intCast(id) else null;
        // `kill` reaps the child (`Child.id` becomes null); a following `wait`
        // would trip its `assert(child.id != null)`.
        child.kill(io);
        slot.* = null;
        if (pid) |p| utils.frp.clearFrpcPidIf(alloc, p);
        std.debug.print("  tunnel client stopped\n", .{});
    }
}

/// frpc parameters the portal wants this machine to use, as carried by the
/// heartbeat reply (`agentState()` on the portal side). Owned strings.
///
/// This is what makes a *re-bucketed* tenant heal by itself: the portal pins a
/// tenant to an frps shard by its uid's first character and hands out that
/// shard's `server_port`, so when the bucket changes the reply changes too. The
/// supervisor rewrites `frpc.toml` and reconnects — no `--login`, no new token.
const DesiredFrp = struct {
    server: []u8,
    domain: []u8,
    location: []u8,
    bootstrap_token: []u8,
    server_port: u16,

    fn deinit(self: *DesiredFrp, alloc: std.mem.Allocator) void {
        alloc.free(self.server);
        alloc.free(self.domain);
        alloc.free(self.location);
        alloc.free(self.bootstrap_token);
        self.* = undefined;
    }
};

/// The part of the heartbeat reply the supervisor reads. Split out (and
/// exported to the tests) because a typo here silently disables the refresh.
const HeartbeatReply = struct {
    desired: struct { tunnel: bool = true } = .{},
    frp: ?struct {
        server: []const u8 = "",
        server_port: u16 = 7000,
        domain: []const u8 = "",
        location: []const u8 = "",
        bootstrap_token: []const u8 = "",
    } = null,
};

/// Identity of one tunnel configuration: changing any of these means
/// `frpc.toml` must be rewritten and frpc reconnected.
fn frpSignature(
    alloc: std.mem.Allocator,
    desired: *const DesiredFrp,
    tenant_token: []const u8,
) ![]u8 {
    return std.fmt.allocPrint(alloc, "{s}:{d}|{s}|{s}|{s}", .{
        desired.server, desired.server_port, desired.domain, desired.location, tenant_token,
    });
}

/// Is this machine connected to the portal right now?
///
/// Two independent signals, either of which is enough:
///   * the `zeg web --login` supervisor pid (`frp/login.pid`) is alive — it
///     keeps frpc up and heartbeats every 15s;
///   * an `frpc -c <frpc.toml>` process is running (a systemd unit, or a
///     supervisor this invocation did not start).
///
/// A readable `credential.json` is deliberately *not* a signal: `--logout` keeps
/// it on purpose.
fn tunnelConnected(alloc: std.mem.Allocator, opts: CliOptions, a: CliSubArgs) bool {
    if (utils.frp.readLoginPid(alloc) != null) return true;
    if (utils.frp.readFrpcPid(alloc) != null) return true;
    const frpc_path = resolveFrpcConfigPath(alloc, opts, a) orelse return false;
    defer alloc.free(frpc_path);
    return utils.frp.frpcRunning(alloc, frpc_path);
}

/// Loopback base for a gateway on this machine (`http://127.0.0.1:<port>`).
/// Used whenever there is no live tunnel: the page is then reachable on this
/// host only, which is exactly what `--logout` leaves behind.
fn localBase(alloc: std.mem.Allocator, opts: CliOptions, a: CliSubArgs) ?[]u8 {
    var gw = resolveWebGatewayDefaults(alloc, opts);
    defer gw.deinit(alloc);
    const port = a.web_port orelse gw.port orelse DEFAULT_WEB_GATEWAY_PORT;
    return std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{port}) catch null;
}

/// POST /api/agent/heartbeat; on success refresh `desired_tunnel` and, when the
/// reply carries it, the tunnel's frp parameters in `desired_frp`.
fn heartbeat(
    alloc: std.mem.Allocator,
    client: *std.http.Client,
    cred: server_root.web.Credential,
    gateway_running: bool,
    sessions: []const []const u8,
    web_sessions: []const []const u8,
    live: []const LiveWebSession,
    desired_frp: ?*?DesiredFrp,
) !void {
    const url = try std.fmt.allocPrint(alloc, "{s}/api/agent/heartbeat", .{cred.portal});
    defer alloc.free(url);

    const body = try heartbeatBody(alloc, gateway_running, sessions, web_sessions, live);
    defer alloc.free(body);

    const auth = try std.fmt.allocPrint(alloc, "Bearer {s}", .{cred.token});
    defer alloc.free(auth);
    const uri = try std.Uri.parse(url);
    var req = try client.request(.POST, uri, .{
        .extra_headers = &.{
            .{ .name = "authorization", .value = auth },
            .{ .name = "content-type", .value = "application/json" },
        },
    });
    defer req.deinit();
    try req.sendBodyComplete(@constCast(body));

    var head_buffer: [16 * 1024]u8 = undefined;
    var resp = try req.receiveHead(&head_buffer);
    var rbuf: [16 * 1024]u8 = undefined;
    const reader = resp.reader(&rbuf);
    const payload = try reader.allocRemaining(alloc, .limited(1 << 16));
    defer alloc.free(payload);

    const status = @backingInt(resp.head.status);
    if (status == 401 or status == 403) return error.PortalUnauthorized;
    if (status != 200) {
        std.debug.print("zeg web: portal answered HTTP {d}: {s}\n", .{ status, payload });
        return error.PortalRejected;
    }
    // Unknown fields are ignored so a portal upgrade cannot break the
    // supervisor; `frp` itself is optional (an older portal does not send it,
    // and then nothing about the tunnel config changes here).
    const desired = std.json.parseFromSlice(HeartbeatReply, alloc, payload, .{ .ignore_unknown_fields = true }) catch return;
    defer desired.deinit();
    tunnel_desired = desired.value.desired.tunnel;
    if (!tunnel_desired) {
        std.debug.print("zeg web: tunnel disabled by the portal; not starting the gateway\n", .{});
    }
    if (desired_frp) |out| {
        if (desired.value.frp) |f| {
            if (f.server.len > 0 and f.server_port != 0) {
                const fresh: DesiredFrp = .{
                    .server = alloc.dupe(u8, f.server) catch return,
                    .domain = alloc.dupe(u8, f.domain) catch return,
                    .location = alloc.dupe(u8, f.location) catch return,
                    .bootstrap_token = alloc.dupe(u8, f.bootstrap_token) catch return,
                    .server_port = f.server_port,
                };
                if (out.*) |*old_frp| old_frp.deinit(alloc);
                out.* = fresh;
            }
        }
    }
}

/// Rewrite `frpc.toml` when the portal's frp parameters differ from the ones
/// this supervisor last applied. `applied_sig == null` means "this process has
/// not applied anything yet": the file may predate a re-bucketing, so it is
/// rewritten once (idempotent) and frpc is (re)started with the fresh config.
///
/// Returns nothing useful to the caller on purpose: a failure only logs, and the
/// next heartbeat retries. Losing a tunnel for one interval is worse than
/// retrying.
fn syncTunnelConfig(
    alloc: std.mem.Allocator,
    io: std.Io,
    desired: *const DesiredFrp,
    cred: server_root.web.Credential,
    frpc_path: []const u8,
    key_path: []const u8,
    local_ip: []const u8,
    local_port: u16,
    applied_sig: *?[]u8,
    frpc: *?std.process.Child,
    frpc_external: *bool,
) void {
    const sig = frpSignature(alloc, desired, cred.token) catch return;
    const first_sync = applied_sig.* == null;
    if (applied_sig.*) |prev| {
        if (std.mem.eql(u8, prev, sig)) {
            alloc.free(sig);
            return;
        }
    }

    const tunnel: server_root.web.Tunnel = .{
        .mode = .http,
        .server_addr = desired.server,
        .server_port = desired.server_port,
        .token = desired.bootstrap_token,
        .local_ip = local_ip,
        .local_port = local_port,
        .domain = desired.domain,
        .location = desired.location,
        .user = cred.user,
        .user_token = cred.token,
    };
    const outcome = server_root.web.writeTunnel(alloc, io, frpc_path, tunnel, true, key_path) catch |err| {
        std.debug.print("zeg web: cannot update the tunnel config ({s}); retrying\n", .{@errorName(err)});
        alloc.free(sig);
        return;
    };

    if (!first_sync) {
        std.debug.print("zeg web: the portal moved this account to {s}:{d}; reconnecting\n", .{
            desired.server, desired.server_port,
        });
        // Stop our child so the reconcile below starts it with the new config.
        // An frpc we do not own (systemd, another `zeg web`) is only reported.
        if (frpc.* != null) {
            stopFrpc(alloc, io, frpc);
        } else if (frpc_external.*) {
            std.debug.print("  the tunnel client is managed elsewhere; restart it to use the new address\n", .{});
        }
    } else if (outcome != .kept) {
        std.debug.print("  tunnel config updated\n", .{});
    }

    if (applied_sig.*) |prev| alloc.free(prev);
    applied_sig.* = sig;
}

/// Desired tunnel state from the last heartbeat (default: enabled).
var tunnel_desired: bool = true;

/// `zeg web --login [--user <NAME>] [--token <T>|$ZEG_TOKEN] [--portal <URL>]`
///
/// Exchanges the portal-issued tenant token for the vhost tunnel config, then
/// writes `frpc.toml` (0600) and `credential.json` (0600) and enables the
/// gateway defaults in `config.kdl` (bind address/port + public URL with the
/// `/user/<uid>` prefix, which `zeg web --serve` then serves under).
/// Nothing is started: the next steps are printed.
fn runWebLogin(alloc: std.mem.Allocator, opts: CliOptions, a: CliSubArgs) !void {
    // The user id is optional: the portal derives it from the token and returns
    // it (`/api/frp/login` answers `user_id`/`path`), so `--login` only needs
    // the token. `--user` (or a positional name, or $ZEG_USER) stays as an
    // optional cross-check.
    const user: []const u8 = a.login_user orelse envValue("ZEG_USER") orelse "";
    if (user.len > 0 and !isPortalName(user)) {
        std.debug.print("zeg web: login failed — invalid name '{s}' (lowercase letters, digits and '-')\n", .{user});
        std.process.exit(2);
    }

    // `daemonize()` keeps only the calling thread: the IO worker pool is torn
    // down before the fork and a fresh one is created inside the daemon (see
    // the end of this function), otherwise the daemon blocks on a futex.
    var threaded = std.Io.Threaded.init(alloc, .{});
    var threaded_live = true;
    defer if (threaded_live) threaded.deinit();
    const io = threaded.io();

    const credential_path = if (a.credential_path) |p|
        try alloc.dupe(u8, p)
    else
        utils.frp.defaultCredentialPath(alloc) catch |err| {
            std.debug.print("zeg web: login failed — cannot find your home directory ({s})\n", .{@errorName(err)});
            std.process.exit(2);
        };
    defer alloc.free(credential_path);

    // Paths the library reads/writes. Resolved first: the stored credential is
    // encrypted with the same key as `frpc.toml`, so it is needed to read it.
    const key_path = if (a.key_file) |p|
        try alloc.dupe(u8, p)
    else
        server_root.web.defaultKeyPath(alloc) catch |err| {
            std.debug.print("zeg web: login failed — cannot prepare the config directory ({s})\n", .{@errorName(err)});
            std.process.exit(2);
        };
    defer alloc.free(key_path);
    const auth_key_path = if (a.auth_key_file) |p|
        try alloc.dupe(u8, p)
    else
        server_root.web.defaultGatewayAuthPath(alloc) catch |err| {
            std.debug.print("zeg web: login failed — cannot prepare the config directory ({s})\n", .{@errorName(err)});
            std.process.exit(2);
        };
    defer alloc.free(auth_key_path);

    // Token resolution, in order:
    //   1. `--token` / `$ZEG_TOKEN` (a *new* token; persisted only on success),
    //   2. the credential written by an earlier `--login` (no prompt),
    //   3. ask the user.
    var previous: ?server_root.web.Credential = server_root.web.readCredential(alloc, io, credential_path, key_path) catch |err| blk: {
        // A corrupt/unreadable credential must not look like "no credential":
        // say so, otherwise the user is prompted for a token for no reason.
        const exists = if (Io.Dir.accessAbsolute(io, credential_path, .{})) |_| true else |_| false;
        if (exists) {
            std.debug.print(
                "zeg web: login failed — the saved login cannot be read ({s})\n" ++
                    "  run `zeg web --logout --forget`, then `zeg web --login --token <TOKEN>`\n",
                .{@errorName(err)},
            );
        }
        break :blk null;
    };
    defer if (previous) |*c| c.deinit(alloc);

    var token_owned: ?[]u8 = null;
    defer if (token_owned) |t| alloc.free(t);
    var token_from_credential = false;
    const token: []const u8 = a.login_token orelse envValue("ZEG_TOKEN") orelse blk: {
        if (previous) |c| {
            token_from_credential = true;
            break :blk c.token;
        }
        if (a.dry_run) {
            std.debug.print(
                "zeg web: login failed — --dry-run needs a token to check\n" ++
                    "  pass --token <TOKEN> or set $ZEG_TOKEN\n",
                .{},
            );
            std.process.exit(2);
        }
        if (user.len > 0) {
            std.debug.print("zeg: token for {s} (paste, or set $ZEG_TOKEN): ", .{user});
        } else {
            std.debug.print("zeg: paste the token from the portal (or set $ZEG_TOKEN): ", .{});
        }
        token_owned = readSecretFromStdin(alloc) catch {
            std.debug.print("\nzeg web: login failed — could not read the token\n", .{});
            std.process.exit(2);
        };
        std.debug.print("\n", .{});
        break :blk token_owned.?;
    };
    if (!isOpaqueToken(token)) {
        std.debug.print("zeg web: login failed — that does not look like a token (expected hex, 32-256 chars); got {d} chars\n", .{token.len});
        std.process.exit(2);
    }

    const portal_raw = a.login_portal orelse envValue("ZEG_PORTAL") orelse
        (if (previous) |c| c.portal else "https://zeg.joey.net.cn");
    const portal = utils.web_url.normalizeBase(alloc, portal_raw) catch {
        std.debug.print("zeg web: login failed — invalid portal address '{s}' (expected https://host[:port])\n", .{portal_raw});
        std.process.exit(2);
    };
    defer alloc.free(portal);

    // Paths: reuse the same defaults as `--install`.
    const config_path = resolveConfigPath(alloc, opts) orelse {
        std.debug.print("zeg web: login failed — cannot find your home directory\n", .{});
        std.process.exit(2);
    };
    defer alloc.free(config_path);
    const frpc_path = if (a.frp_config) |p|
        try alloc.dupe(u8, p)
    else
        try std.fmt.allocPrint(alloc, "{s}/frpc.toml", .{std.fs.path.dirname(config_path) orelse "."});
    defer alloc.free(frpc_path);

    // Ask the portal for the tunnel config. This is the only network call: it
    // also tells us whether the token is still valid before anything is written.
    var client: std.http.Client = .{ .allocator = alloc, .io = io };
    defer client.deinit();
    const url = try std.fmt.allocPrint(alloc, "{s}/api/frp/login", .{portal});
    defer alloc.free(url);
    const body = server_root.web.loginBody(alloc, user, token) catch {
        std.debug.print("zeg web: login failed — cannot prepare the request\n", .{});
        std.process.exit(1);
    };
    defer alloc.free(body);

    const uri = std.Uri.parse(url) catch {
        std.debug.print("zeg web: login failed — invalid portal address '{s}'\n", .{portal});
        std.process.exit(2);
    };
    var req = client.request(.POST, uri, .{
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "accept", .value = "application/json" },
        },
    }) catch |err| {
        std.debug.print("zeg web: login failed — cannot reach the portal {s} ({s})\n", .{ portal, @errorName(err) });
        std.process.exit(1);
    };
    defer req.deinit();
    try req.sendBodyComplete(@constCast(body));

    var head_buffer: [16 * 1024]u8 = undefined;
    var resp = req.receiveHead(&head_buffer) catch |err| {
        std.debug.print("zeg web: login failed — the portal did not answer ({s})\n", .{@errorName(err)});
        std.process.exit(1);
    };
    var rbuf: [16 * 1024]u8 = undefined;
    const reader = resp.reader(&rbuf);
    const payload = reader.allocRemaining(alloc, .limited(1 << 16)) catch |err| {
        std.debug.print("zeg web: login failed — could not read the portal reply ({s})\n", .{@errorName(err)});
        std.process.exit(1);
    };
    defer alloc.free(payload);

    const status = @backingInt(resp.head.status);
    if (status != 200) {
        std.debug.print("zeg web: login failed — the portal refused it (", .{});
        var msg_buf: [512]u8 = undefined;
        const trimmed = std.mem.trim(u8, payload, " \t\r\n");
        const shown = if (trimmed.len > msg_buf.len) trimmed[0..msg_buf.len] else trimmed;
        _ = std.fmt.bufPrint(&msg_buf, "{s}", .{shown}) catch {};
        std.debug.print("HTTP {d}): {s}\n", .{ status, shown });
        if (token_from_credential) {
            std.debug.print(
                "  the saved token is no longer valid (it was rotated or the tunnel revoked)\n" ++
                    "  issue a new token in the portal (My terminal) and run:\n" ++
                    "    zeg web --login --token <TOKEN>\n",
                .{},
            );
        } else {
            std.debug.print(
                "  check the token shown in the portal (avatar -> My terminal)\n",
                .{},
            );
        }
        std.process.exit(1);
    }

    // The reply's wire format lives in the gateway library, together with the
    // `frpc.toml` / gateway-key writers; this process only prints and spawns.
    var reply = server_root.web.loginReply(alloc, payload) catch {
        std.debug.print("zeg web: login failed — unexpected reply from the portal\n", .{});
        std.process.exit(1);
    };
    defer reply.deinit(alloc);
    const t = reply;

    var gw_defaults = resolveWebGatewayDefaults(alloc, opts);
    defer gw_defaults.deinit(alloc);
    // Effective bind address of the gateway this tunnel points at: CLI > config
    // > loopback. `frpc.toml` must dial the address it actually listens on,
    // otherwise the tunnel is up but every request is refused.
    const bind_ip: []const u8 = a.web_ip orelse gw_defaults.ip orelse "127.0.0.1";
    const local_ip = utils.frp.localDialIp(bind_ip);
    const tunnel: server_root.web.Tunnel = .{
        .mode = .http,
        .server_addr = t.frp.server,
        .server_port = t.frp.server_port,
        .token = t.frp.bootstrap_token,
        .local_ip = local_ip,
        .local_port = a.web_port orelse gw_defaults.port orelse DEFAULT_WEB_GATEWAY_PORT,
        .domain = t.frp.domain,
        .location = t.frp.location,
        .user = t.user_id,
        .user_token = t.tenant_token,
    };
    const public_url = try std.fmt.allocPrint(alloc, "{s}{s}", .{ portal, t.path });
    defer alloc.free(public_url);
    // Trim the trailing slash: `ensureWebDefaults` writes `web_public_url`, and
    // the gateway re-derives the same prefix from its path.
    const public_trimmed = std.mem.trimEnd(u8, public_url, "/");

    if (a.dry_run) {
        std.debug.print("zeg web: login ok — would connect as {s} at {s}{s}\n", .{
            t.user_id, portal, t.path,
        });
        std.debug.print("  tunnel {s}:{d}, gateway {s}:{d}; nothing was changed\n", .{
            t.frp.server, t.frp.server_port, local_ip, tunnel.local_port,
        });
        return;
    }

    // Install frpc when it is missing (same code path as `--install`).
    const installed = utils.frp.install(alloc, io, .{
        .version = a.frp_version,
        .from = a.frp_from,
        .bin_path = a.frp_bin,
        .no_brew = a.frp_no_brew,
        .force = a.frp_force,
        .dry_run = false,
    }) catch |err| {
        std.debug.print("zeg web: login failed — could not install the tunnel client ({s})\n", .{@errorName(err)});
        std.debug.print("  install frpc yourself and re-run with --frp-bin <path>\n", .{});
        std.process.exit(1);
    };
    defer installed.deinit(alloc);

    // A re-login replaces the existing supervisor instead of starting a second
    // one: `login.pid` can name only one process, and any older supervisor
    // would keep its tunnel and gateway alive across `--logout`.
    _ = stopDaemons(alloc, opts, a, false, true);

    // Persist only what changed. A token supplied on the command line is
    // written when the portal accepted it (reaching this point); a re-login
    // with the stored token leaves the files alone, so `frpc.toml` is not
    // rewritten (and re-backed-up) on every restart.
    const file_exists = struct {
        fn check(io_: std.Io, path: []const u8) bool {
            if (std.Io.Dir.accessAbsolute(io_, path, .{})) |_| return true else |_| return false;
        }
    }.check;
    const token_changed = if (previous) |c| !std.mem.eql(u8, c.token, t.tenant_token) else true;
    const frpc_changed = if (previous) |c| !std.mem.eql(u8, c.frpc_bin, installed.bin_path) else true;

    // `--login` always writes an encrypted `frpc.toml`. A plaintext file from
    // an older version is rewritten on the next login; `--frp-force` just
    // rebuilds it (still encrypted). The key is created/loaded inside the
    // library, so this process never holds the raw bytes.
    const existing_encrypted = server_root.web.tunnelEncrypted(io, frpc_path);

    const rewrite_tunnel = a.frp_force or token_changed or !file_exists(io, frpc_path) or
        !existing_encrypted;
    const rewrite_credential = rewrite_tunnel or frpc_changed or !file_exists(io, credential_path);

    if (rewrite_tunnel) {
        // The portal is authoritative for the tenant token and the path; a kept
        // `frpc.toml` would keep a revoked token alive. Replaced plaintext is
        // kept as `.bak`; encrypted mode never writes a plaintext backup.
        _ = server_root.web.writeTunnel(alloc, io, frpc_path, tunnel, true, key_path) catch |err| {
            std.debug.print("zeg web: login failed — cannot save the tunnel config {s} ({s})\n", .{ frpc_path, @errorName(err) });
            std.process.exit(1);
        };
    }
    if (rewrite_credential) {
        server_root.web.writeCredential(alloc, io, credential_path, key_path, .{
            .portal = portal,
            .user = t.user_id,
            .path = t.path,
            .token = t.tenant_token,
            .issued_at = std.Io.Clock.real.now(io).toSeconds(),
            .frpc_bin = installed.bin_path,
        }) catch |err| {
            std.debug.print("zeg web: login failed — cannot save the saved login {s} ({s})\n", .{ credential_path, @errorName(err) });
            std.process.exit(1);
        };
    }

    // The per-tenant gateway credentials come with the portal reply; only a
    // successful write matters here (a failure aborts below).
    if (t.gateway_auth) |ga| {
        if (ga.current.kid.len > 0 and ga.current.key.len > 0) {
            const prev_key: ?server_root.web.GatewayAuthKey = if (ga.previous) |prev|
                (if (prev.kid.len > 0 and prev.key.len > 0)
                    .{ .kid = prev.kid, .key = prev.key }
                else
                    null)
            else
                null;
            server_root.web.writeGatewayAuthKeys(alloc, io, auth_key_path, .{
                .kid = ga.current.kid,
                .key = ga.current.key,
            }, prev_key) catch |err| {
                std.debug.print("zeg web: login failed — cannot save the gateway settings ({s})\n", .{@errorName(err)});
                std.process.exit(1);
            };
        }
    }

    _ = utils.frp.ensureWebDefaults(alloc, io, config_path, .{
        // Persist the bind address the tunnel targets, so the gateway started
        // from `config.kdl` (daemonized or re-spawned) listens exactly where
        // `frpc.toml` dials. An existing user value is never overwritten.
        .ip = bind_ip,
        .port = tunnel.local_port,
        .public_url = public_trimmed,
        .replace_public_url = true,
        // The portal's per-account terminal cap becomes the gateway's
        // `web_max_connections` (0 = the portal does not advertise one).
        .max_connections = t.max_sessions,
    }) catch |err| {
        std.debug.print("zeg web: login failed — cannot update {s} ({s})\n", .{ config_path, @errorName(err) });
        std.process.exit(1);
    };

    std.debug.print("zeg web: connected as {s} — {s}\n", .{ t.user_id, public_trimmed });
    std.debug.print("  open that address in a browser; `zeg web --status` lists the session links\n", .{});

    // From here on the process supervises a tunnel: stop using the pre-fork IO
    // so `daemonize()` never leaves dead worker threads behind.
    threaded.deinit();
    threaded_live = false;

    // One command does the whole machine: keep the gateway and frpc running and
    // report them to the portal. Daemonized by default (like `--serve`); the
    // supervisor's pid is recorded so `zeg web --logout` can stop it.
    if (!a.web_foreground and !a.login_once) {
        std.debug.print(
            "  running in the background; `zeg web --logout` goes offline again\n",
            .{},
        );
        daemonize();
    } else {
        std.debug.print("  starting the tunnel{s}\n", .{
            if (a.login_once) " (one pass)" else "; Ctrl+C stops it",
        });
    }
    const supervisor_pid: u32 = @intCast(std.c.getpid());
    utils.frp.writeLoginPid(alloc, supervisor_pid);
    defer utils.frp.clearLoginPidIf(alloc, supervisor_pid);

    var threaded_daemon = std.Io.Threaded.init(alloc, .{});
    defer threaded_daemon.deinit();
    try superviseTunnel(alloc, threaded_daemon.io(), opts, a, .{
        .portal = portal,
        .user = t.user_id,
        .path = t.path,
        .token = t.tenant_token,
        .issued_at = 0,
        .frpc_bin = installed.bin_path,
    }, frpc_path, key_path);
}

fn runWebInstall(alloc: std.mem.Allocator, opts: CliOptions, a: CliSubArgs) !void {
    // `--port` / `web_bind_port` / 2010 is both the gateway's listen port and
    // the frpc `localPort`, so the tunnel always points at the right place.
    var cfg = resolveWebGatewayDefaults(alloc, opts);
    defer cfg.deinit(alloc);
    const gateway_port = a.web_port orelse cfg.port orelse DEFAULT_WEB_GATEWAY_PORT;
    const bind_ip = a.web_ip orelse cfg.ip orelse "127.0.0.1";

    const config_path_owned = resolveConfigPath(alloc, opts) orelse {
        std.debug.print("zeg web: cannot resolve the config path (is $HOME set?)\n", .{});
        std.process.exit(2);
    };
    defer alloc.free(config_path_owned);

    const frpc_path = if (a.frp_config) |p|
        try alloc.dupe(u8, p)
    else
        try std.fmt.allocPrint(alloc, "{s}/frpc.toml", .{std.fs.path.dirname(config_path_owned) orelse "."});
    defer alloc.free(frpc_path);

    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Values already in frpc.toml act as defaults, so re-running the command to
    // change a port does not ask for the relay address or token again.
    const existing_content: ?[]u8 = std.Io.Dir.cwd().readFileAlloc(io, frpc_path, alloc, .limited(1024 * 1024)) catch null;
    defer if (existing_content) |c| alloc.free(c);
    var existing: utils.frp.ExistingTunnel = if (existing_content) |c| utils.frp.readExisting(alloc, c) else .{};
    defer existing.deinit(alloc);

    const server_addr: []const u8 = a.frp_server orelse envValue("ZEG_FRP_SERVER") orelse existing.server_addr orelse exitMissing: {
        std.debug.print(
            "zeg web: --install needs the frps relay address.\n" ++
                "  pass --frp-server <HOST> (or set $ZEG_FRP_SERVER), e.g.\n" ++
                "    zeg web --install --frp-server frp.example.com --frp-token <TOKEN>\n",
            .{},
        );
        std.process.exit(2);
        break :exitMissing "";
    };
    const token: []const u8 = a.frp_token orelse envValue("ZEG_FRP_TOKEN") orelse existing.token orelse exitMissing: {
        std.debug.print(
            "zeg web: --install needs the frps auth token.\n" ++
                "  pass --frp-token <TOKEN> or set $ZEG_FRP_TOKEN (the `auth.token` of frps.toml).\n" ++
                "  It is written to {s} with mode 0600, never into config.kdl.\n",
            .{frpc_path},
        );
        std.process.exit(2);
        break :exitMissing "";
    };

    // `--frp-mode http`: vhost + path prefix instead of a public remotePort.
    // Domain/path default to the path-prefix public URL, so one `--public-url
    // https://zeg.joey.net.cn/user/alice` describes listen/reachability and
    // the tunnel.
    const mode: server_root.web.TunnelMode = if (a.frp_mode) |m|
        (if (std.mem.eql(u8, m, "http")) .http else .tcp)
    else switch (existing.mode orelse .tcp) {
        .tcp => .tcp,
        .http => .http,
    };

    var tunnel = server_root.web.Tunnel{
        .mode = mode,
        .server_addr = server_addr,
        .server_port = a.frp_port orelse existing.server_port orelse 7000,
        .token = token,
        // Dial the gateway where it actually binds (wildcard -> loopback).
        .local_ip = utils.frp.localDialIp(bind_ip),
        .local_port = gateway_port,
        .remote_port = a.frp_remote_port orelse existing.remote_port orelse gateway_port,
    };
    var public_for_tunnel: ?[]u8 = null;
    defer if (public_for_tunnel) |b| alloc.free(b);
    var path_for_tunnel: ?[]u8 = null;
    defer if (path_for_tunnel) |b| alloc.free(b);
    if (mode == .http) {
        if (a.web_public_url orelse cfg.public_url) |raw| {
            public_for_tunnel = utils.web_url.normalizeBase(alloc, raw) catch {
                std.debug.print(
                    "zeg web: invalid public address '{s}' (expected host[:port] or http(s)://host[:port][/prefix])\n",
                    .{raw},
                );
                std.process.exit(2);
            };
        }
        const domain: []const u8 = a.frp_domain orelse existing.domain orelse blk: {
            const base = public_for_tunnel orelse {
                std.debug.print(
                    "zeg web: --frp-mode http needs the vhost domain.\n" ++
                        "  pass --frp-domain zeg.joey.net.cn (or --public-url https://zeg.joey.net.cn/user/<name>)\n",
                    .{},
                );
                std.process.exit(2);
            };
            const authority = utils.web_url.hostOf(base);
            // frp `customDomains` are host names, never host:port.
            break :blk if (std.mem.indexOfScalar(u8, authority, ':')) |colon| authority[0..colon] else authority;
        };
        const location: []const u8 = a.frp_path orelse existing.location orelse blk: {
            const base = public_for_tunnel orelse {
                std.debug.print(
                    "zeg web: --frp-mode http needs a path prefix.\n" ++
                        "  pass --frp-path /user/<name>/ (or --public-url https://host/user/<name>)\n",
                    .{},
                );
                std.process.exit(2);
            };
            const prefix = utils.web_url.basePathOf(base);
            if (prefix.len == 0) {
                std.debug.print(
                    "zeg web: --frp-mode http needs a path prefix in --public-url (e.g. https://zeg.joey.net.cn/user/<name>)\n",
                    .{},
                );
                std.process.exit(2);
            }
            const normalized = utils.web_url.normalizeBasePath(alloc, prefix) catch {
                std.debug.print("zeg web: invalid path prefix '{s}'\n", .{prefix});
                std.process.exit(2);
            };
            if (normalized.len == 0) {
                alloc.free(normalized);
                std.debug.print("zeg web: --frp-mode http needs a non-empty path prefix\n", .{});
                std.process.exit(2);
            }
            path_for_tunnel = std.fmt.allocPrint(alloc, "{s}/", .{normalized}) catch {
                alloc.free(normalized);
                std.process.exit(1);
            };
            alloc.free(normalized);
            break :blk path_for_tunnel.?;
        };
        const user: []const u8 = a.frp_user orelse existing.user orelse blk: {
            std.debug.print(
                "zeg web: --frp-mode http needs the tenant name.\n" ++
                    "  pass --frp-user <name> (it becomes `user` and `metadatas.user`;\n" ++
                    "  frps prefixes the proxy name with it and the auth plugin reads it)\n",
                .{},
            );
            std.process.exit(2);
            break :blk "";
        };
        tunnel.domain = domain;
        tunnel.location = location;
        tunnel.user = user;
        tunnel.user_token = a.frp_user_token orelse envValue("ZEG_FRP_USER_TOKEN") orelse existing.user_token orelse "";
    }

    if (a.dry_run) {
        const target_preview: []const u8 = if (a.frp_bin) |p| p else blk: {
            const dir = try utils.frp.defaultBinDir(alloc);
            defer alloc.free(dir);
            break :blk try std.fmt.allocPrint(alloc, "{s}/frpc", .{dir});
        };
        defer if (a.frp_bin == null) alloc.free(target_preview);
        std.debug.print("zeg web: --install (dry run)\n  frpc:    {s}\n  tunnel:  {s}\n", .{
            target_preview,
            frpc_path,
        });
        switch (tunnel.mode) {
            .tcp => std.debug.print("           {s}:{d} -> {s}:{d} (remote port {d})\n", .{
                tunnel.server_addr,
                tunnel.server_port,
                tunnel.local_ip,
                tunnel.local_port,
                tunnel.remote_port,
            }),
            .http => std.debug.print("           {s}:{d}  {s}{s} -> {s}:{d}\n", .{
                tunnel.server_addr,
                tunnel.server_port,
                tunnel.domain,
                tunnel.location,
                tunnel.local_ip,
                tunnel.local_port,
            }),
        }
        std.debug.print(
            "  config:  {s}\n" ++
                "           web_bind_ip \"{s}\", web_bind_port {d}\n" ++
                "  nothing was written; drop --dry-run to apply\n",
            .{ config_path_owned, bind_ip, gateway_port },
        );
        return;
    }

    const installed = utils.frp.install(alloc, io, .{
        .version = a.frp_version,
        .from = a.frp_from,
        .bin_path = a.frp_bin,
        .no_brew = a.frp_no_brew,
        .force = a.frp_force,
        .dry_run = false,
    }) catch |err| {
        std.debug.print("zeg web: install failed — could not install frpc: {}\n", .{err});
        std.debug.print(
            "  install it manually and re-run with --frp-bin <path>:\n" ++
                "    macOS: brew install frpc\n" ++
                "    Linux: download frp_<version>_linux_<arch>.tar.gz from https://github.com/fatedier/frp/releases\n",
            .{},
        );
        std.process.exit(1);
    };
    defer installed.deinit(alloc);

    const outcome = server_root.web.writeTunnel(alloc, io, frpc_path, tunnel, a.frp_force, null) catch |err| {
        if (err == error.EncryptedConfig) {
            // Written by `--login`; `--install` writes self-hosted configs and
            // must not overwrite it with a different format.
            std.debug.print(
                "zeg web: install failed — {s} belongs to a `zeg web --login` setup\n" ++
                    "  use `zeg web --login --frp-force` to rewrite it instead\n",
                .{frpc_path},
            );
            std.process.exit(1);
        }
        std.debug.print("zeg web: install failed — could not write {s} ({})\n", .{ frpc_path, err });
        std.process.exit(1);
    };

    const change = utils.frp.ensureWebDefaults(alloc, io, config_path_owned, .{
        .ip = bind_ip,
        .port = gateway_port,
        .public_url = a.web_public_url,
    }) catch |err| {
        std.debug.print("zeg web: install failed — could not update {s} ({})\n", .{ config_path_owned, err });
        std.process.exit(1);
    };

    std.debug.print("zeg web: frpc {s} ({s}) at {s}\n", .{
        installed.version,
        switch (installed.method) {
            .brew => "homebrew",
            .archive => "release archive",
            .existing => "already installed",
        },
        installed.bin_path,
    });
    switch (outcome) {
        .written => std.debug.print("zeg web: tunnel written to {s}\n", .{frpc_path}),
        .kept => std.debug.print(
            "zeg web: kept the existing {s} (it already has a `{s}` proxy; use --frp-force to rewrite)\n",
            .{ frpc_path, utils.frp.proxy_name },
        ),
    }
    switch (tunnel.mode) {
        .tcp => std.debug.print("  relay {s}:{d} -> {s}:{d} (remote port {d})\n", .{
            tunnel.server_addr,
            tunnel.server_port,
            tunnel.local_ip,
            tunnel.local_port,
            tunnel.remote_port,
        }),
        .http => std.debug.print("  vhost {s}:{d}  https://{s}{s} -> {s}:{d}\n", .{
            tunnel.server_addr,
            tunnel.server_port,
            tunnel.domain,
            tunnel.location,
            tunnel.local_ip,
            tunnel.local_port,
        }),
    }
    if (change.created) {
        std.debug.print("zeg web: created {s} with the gateway defaults\n", .{config_path_owned});
    } else if (change.changed) {
        std.debug.print("zeg web: enabled the gateway defaults in {s} (backup: {s}.bak)\n", .{ config_path_owned, config_path_owned });
    } else {
        std.debug.print("zeg web: gateway defaults already set in {s}\n", .{config_path_owned});
    }
    std.debug.print(
        "  web_bind_ip \"{s}\", web_bind_port {d}\n" ++
            "zeg web: next steps\n" ++
            "  zeg web --serve                     # start the gateway frpc forwards to\n" ++
            "  {s} -c {s}   # start the tunnel (or use the service template)\n" ++
            "  services: packaging/linux/systemd, packaging/macos/launchd\n",
        .{ bind_ip, gateway_port, installed.bin_path, frpc_path },
    );
}

/// Environment value as a borrowed slice, or null when unset/empty.
/// The returned slice points into the process environment and lives as long as
/// the process, so there is nothing to free.
fn envValue(name: [*:0]const u8) ?[]const u8 {
    const raw = std.c.getenv(name) orelse return null;
    const text = std.mem.span(raw);
    return if (text.len == 0) null else text;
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

/// Format seconds into a short human-readable string (e.g. "5s", "3m", "2h", "1d").
/// Writes into the caller-provided buffer and returns the used slice.
fn formatDuration(seconds: u64, buf: *[32]u8) []const u8 {
    if (seconds < 60) {
        return std.fmt.bufPrint(buf, "{d}s", .{seconds}) catch buf[0..0];
    } else if (seconds < 3600) {
        return std.fmt.bufPrint(buf, "{d}m", .{seconds / 60}) catch buf[0..0];
    } else if (seconds < 86400) {
        return std.fmt.bufPrint(buf, "{d}h", .{seconds / 3600}) catch buf[0..0];
    } else {
        return std.fmt.bufPrint(buf, "{d}d", .{seconds / 86400}) catch buf[0..0];
    }
}

/// Write normal command output (help, version, listings) to stdout, so it can
/// be redirected or piped. Diagnostics and errors stay on stderr.
fn stdoutPrint(comptime fmt: []const u8, args: anytype) void {
    const Cw = struct {
        extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
    };
    var buf: [16 * 1024]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
    var written: usize = 0;
    while (written < s.len) {
        const n = Cw.write(1, s.ptr + written, s.len - written);
        if (n <= 0) return;
        written += @as(usize, @intCast(n));
    }
}

/// ANSI styling for `--help`: section headings, option tokens and <PLACEHOLDERS>.
const HELP_HEADING = "\x1b[1;36m";
const HELP_OPTION = "\x1b[1;33m";
const HELP_PLACEHOLDER = "\x1b[1;32m";
const HELP_RESET = "\x1b[0m";

/// Write bytes to stdout, preserving the original help text exactly when
/// color is disabled.
fn stdoutWriteAll(bytes: []const u8) void {
    const Cw = struct {
        extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
    };
    var written: usize = 0;
    while (written < bytes.len) {
        const n = Cw.write(1, bytes.ptr + written, bytes.len - written);
        if (n <= 0) return;
        written += @as(usize, @intCast(n));
    }
}

fn helpColorEnabled() bool {
    if (C.isatty(1) == 0) return false;
    if (std.c.getenv("NO_COLOR") != null) return false;
    if (std.c.getenv("ZEG_NO_COLOR") != null) return false;
    if (std.c.getenv("CLICOLOR")) |v| {
        if (std.mem.eql(u8, std.mem.span(v), "0")) return false;
    }
    if (std.c.getenv("TERM")) |term| {
        if (std.mem.eql(u8, std.mem.span(term), "dumb")) return false;
    }
    return true;
}

fn isHelpHeading(line: []const u8) bool {
    if (line.len == 0 or line[0] == ' ' or line[0] == '\t') return false;
    return line[line.len - 1] == ':';
}

fn appendHelpLine(out: *std.ArrayList(u8), allocator: std.mem.Allocator, line: []const u8, first_line: bool) !void {
    if (isHelpHeading(line)) {
        try out.appendSlice(allocator, HELP_HEADING);
        try out.appendSlice(allocator, line);
        try out.appendSlice(allocator, HELP_RESET);
        return;
    }

    var i: usize = 0;
    if (first_line and std.mem.startsWith(u8, line, "zeg ")) {
        // Color the command name in the usage line (`zeg list-sessions`), but
        // leave the flags/placeholders after it for the token pass below.
        const after = line["zeg ".len..];
        const cmd_end = if (std.mem.indexOfScalar(u8, after, ' ')) |off|
            "zeg ".len + off
        else
            line.len;
        try out.appendSlice(allocator, HELP_HEADING);
        try out.appendSlice(allocator, line[0..cmd_end]);
        try out.appendSlice(allocator, HELP_RESET);
        i = cmd_end;
    }

    while (i < line.len) {
        if (line[i] == ' ' or line[i] == '\t') {
            try out.append(allocator, line[i]);
            i += 1;
            continue;
        }
        const start = i;
        while (i < line.len and line[i] != ' ' and line[i] != '\t') : (i += 1) {}
        const token = line[start..i];
        const bracket = token.len >= 2 and token[0] == '[' and token[token.len - 1] == ']';
        const is_placeholder = (token.len >= 2 and token[0] == '<' and token[token.len - 1] == '>') or
            (bracket and std.mem.indexOfScalar(u8, token, '-') == null);
        const is_option = (token.len >= 2 and token[0] == '-') or
            (bracket and std.mem.indexOfScalar(u8, token, '-') != null);
        if (is_placeholder) {
            try out.appendSlice(allocator, HELP_PLACEHOLDER);
            try out.appendSlice(allocator, token);
            try out.appendSlice(allocator, HELP_RESET);
        } else if (is_option) {
            try out.appendSlice(allocator, HELP_OPTION);
            try out.appendSlice(allocator, token);
            try out.appendSlice(allocator, HELP_RESET);
        } else {
            try out.appendSlice(allocator, token);
        }
    }
}

/// Style a complete help text. `color` is passed explicitly so tests can
/// verify both paths without changing the process terminal.
fn colorizeHelpAlloc(allocator: std.mem.Allocator, text: []const u8, color: bool) ![]u8 {
    if (!color) return allocator.dupe(u8, text);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var start: usize = 0;
    var line_index: usize = 0;
    while (start <= text.len) {
        const end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
        try appendHelpLine(&out, allocator, text[start..end], line_index == 0);
        if (end < text.len) try out.append(allocator, '\n');
        if (end == text.len) break;
        start = end + 1;
        line_index += 1;
    }
    return out.toOwnedSlice(allocator);
}

/// Write help text with ANSI styling when stdout is an interactive color
/// terminal (`NO_COLOR`, `ZEG_NO_COLOR`, `CLICOLOR=0` and `TERM=dumb` opt out).
fn printHelpText(text: []const u8) void {
    if (!helpColorEnabled()) {
        stdoutWriteAll(text);
        return;
    }
    const allocator = std.heap.page_allocator;
    const colored = colorizeHelpAlloc(allocator, text, true) catch {
        stdoutWriteAll(text);
        return;
    };
    defer allocator.free(colored);
    stdoutWriteAll(colored);
}

/// Canonical command name for an alias (e.g. "ls" -> "list-sessions").
fn canonicalCommand(name: []const u8) ?[]const u8 {
    const Entry = struct { alias: []const u8, canonical: []const u8 };
    const table = [_]Entry{
        .{ .alias = "ls", .canonical = "list-sessions" },
        .{ .alias = "l", .canonical = "list-sessions" },
        .{ .alias = "a", .canonical = "attach" },
        .{ .alias = "w", .canonical = "watch" },
        .{ .alias = "k", .canonical = "kill-session" },
        .{ .alias = "ka", .canonical = "kill-all-sessions" },
        .{ .alias = "d", .canonical = "delete-session" },
        .{ .alias = "da", .canonical = "delete-all-sessions" },
        .{ .alias = "r", .canonical = "run" },
        .{ .alias = "e", .canonical = "edit" },
        .{ .alias = "ft", .canonical = "file-tree" },
        .{ .alias = "ac", .canonical = "action" },
        .{ .alias = "sub", .canonical = "subscribe" },
        .{ .alias = "p", .canonical = "plugin" },
        .{ .alias = "la", .canonical = "list-aliases" },
        .{ .alias = "serve", .canonical = "server" },
        .{ .alias = "upgrade", .canonical = "update" },
        .{ .alias = "h", .canonical = "help" },
    };
    const canonical_names = [_][]const u8{
        "list-sessions",     "attach",         "watch",               "kill-session",
        "kill-all-sessions", "delete-session", "delete-all-sessions", "run",
        "edit",              "file-tree",      "action",              "subscribe",
        "plugin",            "pipe",           "list-aliases",        "options",
        "setup",             "server",         "web",                 "upload",
        "update",            "help",
    };
    for (canonical_names) |c| {
        if (std.mem.eql(u8, name, c)) return c;
    }
    for (table) |e| {
        if (std.mem.eql(u8, name, e.alias)) return e.canonical;
    }
    return null;
}

fn isKnownCommand(name: []const u8) bool {
    return canonicalCommand(name) != null;
}

/// Detailed help for a subcommand. Returns false for unknown commands.
fn printCommandHelp(name: []const u8) bool {
    const canonical = canonicalCommand(name) orelse return false;
    // `server` is auto-spawned infrastructure; only document it in debug
    // builds (release users never need to run it directly).
    if (comptime builtin.mode != .debug) {
        if (std.mem.eql(u8, canonical, "server")) return false;
    }
    const text: []const u8 = if (std.mem.eql(u8, canonical, "list-sessions"))
        \\zeg list-sessions [--short] [--no-formatting] [--reverse]
        \\
        \\  List saved and running sessions (aliases: ls, l). Running sessions
        \\  are tagged (attached) when a client is connected and (detached)
        \\  otherwise; saved sessions appear as EXITED.
        \\    --short, -s          Print only the session name
        \\    --no-formatting, -n  No colors, machine-readable
        \\    --reverse, -r        Oldest first (default: newest first)
        \\
        \\  'zeg list-sessions --short' is used by the shell completion.
        \\
    else if (std.mem.eql(u8, canonical, "attach"))
        \\zeg attach [NAME|<SHARE-URL>] [--create|-c] [--socket <PATH>] [-l <NAME|FILE>]
        \\           [--url <SHARE-URL>] [--token <TOKEN>] [--ca-cert <FILE>]
        \\           [--insecure] [--trust-remote]
        \\
        \\  Attach to a session (alias: a). With a NAME it attaches to
        \\  <socket-dir>/<NAME>.sock (default /tmp/zeg-<uid>/; override with
        \\  $ZEG_SOCKET_DIR or $XDG_RUNTIME_DIR); without a NAME it attaches
        \\  directly to a single detached (idle) session. When the only
        \\  session is attached to another client, or several are running, it
        \\  shows a picker instead of silently creating a new session (the
        \\  last entry creates a new session). EXITED sessions are not
        \\  offered. An explicit --socket always wins.
        \\  With -l/--layout (and no NAME/--socket) a new session with that
        \\  layout is created directly; the picker is skipped.
        \\
        \\  Remote session: give a share URL (or --url <URL>, or `--url -` to
        \\  read the URL from stdin), e.g.
        \\    zeg attach 'https://zeg.example.com/user/alice/?session=dev#token=...'
        \\  The token is taken from the URL fragment, or --token; --ca-cert
        \\  adds a private CA, --insecure disables certificate verification,
        \\  and --trust-remote disables the default OSC/DCS output filter.
        \\  In a remote session, pressing `d` in a file-tree pane downloads the
        \\  selected file into `<user Downloads>/zeg`. The status bar
        \\  briefly shows `Download saved: <absolute path>`,
        \\  `Already downloaded: <absolute path>`, or
        \\  `Download failed (<file>): <error>`.
        \\
        \\  Accepted but ignored: --index/-i, --background,
        \\  --force-run-commands, --remember, --forget.
        \\
    else if (std.mem.eql(u8, canonical, "watch"))
        \\zeg watch [NAME] [--socket <PATH>]
        \\
        \\  Watch a session read-only (alias: w). Pane contents are streamed
        \\  to stdout. With a NAME it targets <socket-dir>/<NAME>.sock
        \\  (default /tmp/zeg-<uid>/).
        \\
    else if (std.mem.eql(u8, canonical, "kill-session"))
        \\zeg kill-session [NAME] [--socket <PATH>] [-s <NAME>]
        \\
        \\  Kill a running session (alias: k).
        \\  With no NAME and no explicit --socket/-s target, lists the
        \\  running sessions: move with ↑/↓, press k to kill the focused
        \\  row. The last row is `Esc: cancel`. A list that becomes
        \\  empty (or is empty at start) exits automatically.
        \\  With --socket/-s, kills that explicit target.
        \\
    else if (std.mem.eql(u8, canonical, "kill-all-sessions"))
        \\zeg kill-all-sessions [--yes|-y]
        \\
        \\  Kill every running session (alias: ka). Requires --yes.
        \\
    else if (std.mem.eql(u8, canonical, "delete-session"))
        \\zeg delete-session [NAME] [--force|-f] [--socket <PATH>] [-s <NAME>]
        \\
        \\  Delete a session's saved data (alias: d). --force also deletes
        \\  a session that is still running.
        \\  With no NAME and no explicit --socket/-s target, lists live and
        \\  EXITED sessions: move with ↑/↓, press d to delete the focused
        \\  row. The last row is `Esc: cancel`. A list that becomes
        \\  empty (or is empty at start) exits automatically.
        \\
    else if (std.mem.eql(u8, canonical, "delete-all-sessions"))
        \\zeg delete-all-sessions [--yes|-y] [--force|-f]
        \\
        \\  Delete every saved session (alias: da). Requires --yes.
        \\
    else if (std.mem.eql(u8, canonical, "run"))
        \\zeg run [OPTIONS] -- <COMMAND> [ARGS...]
        \\
        \\  Run a command in a new pane (alias: r). The command runs through
        \\  the shell; the pane stays open after it exits unless
        \\  --close-on-exit is given. With a --block-* flag, zeg waits and
        \\  exits with the command's exit code.
        \\    -d, --direction <DIR>      left|right|up|down (tiled panes)
        \\    --cwd <DIR>                Working directory (default: client cwd)
        \\    -f, --floating             Open a floating pane
        \\    -i, --in-place             Open stacked over the current pane
        \\                               (zeg has no pane suspension yet, so
        \\                               --in-place is emulated with stacking)
        \\    --close-replaced-pane      With --in-place: accepted, but the
        \\                               covered pane is kept (stacked)
        \\    --stacked                  Open a stacked pane
        \\    -n, --name <NAME>          Pane title
        \\    -c, --close-on-exit        Close the pane when the command exits
        \\    -s, --start-suspended      Accepted; panes start immediately
        \\    -x/-y/--width/--height     Floating geometry (integer or N%)
        \\    --pinned[=true|false]      Keep a floating pane on top
        \\    -b, --borderless[=BOOL]    Accepted; panes are still drawn with
        \\                               frames (use `zeg action
        \\                               set-pane-borderless` on tiled panes)
        \\    --near-current-pane        Accepted; single-focus model, so the
        \\                               new pane still takes focus
        \\    --tab-id <ID>              Accepted; the pane is created in the
        \\                               active tab
        \\    --blocking, --block-until-closes
        \\                               Wait for the command to exit; the
        \\                               blocking pane closes on exit
        \\    --block-until-exit / --block-until-exit-success /
        \\    --block-until-exit-failure Wait for the command's exit and
        \\                               propagate its exit code
        \\  Conflicts: --floating with --in-place; --direction with
        \\  --in-place/--stacked; --x/--y/--width/--height/--pinned need
        \\  --floating; --close-replaced-pane needs --in-place.
        \\
    else if (std.mem.eql(u8, canonical, "edit"))
        \\zeg edit [OPTIONS] <FILE>
        \\
        \\  Open a file in $VISUAL / $EDITOR in a new pane (alias: e).
        \\    -d, --direction <DIR>  left|right|up|down
        \\    -l, --line-number <N>  Jump to a line (editor-specific syntax)
        \\    --cwd <DIR>            Working directory (default: client cwd)
        \\    -f, --floating         Open a floating pane
        \\    -i, --in-place         Open stacked over the current pane
        \\    --stacked              Alias for --in-place
        \\    --target-role <ROLE>   Stack on the pane with this layout role
        \\                           (e.g. editor); implies --stacked
        \\    --close-replaced-pane  With --in-place: accepted, but the
        \\                           covered pane is kept (stacked)
        \\    -x/-y/--width/--height/--pinned
        \\                           Floating geometry (integer or N%)
        \\    -b, --borderless[=BOOL]
        \\                           Accepted; panes are still drawn with
        \\                           frames
        \\    --near-current-pane    Accepted; no effect (see `zeg help run`)
        \\    --tab-id <ID>          Accepted; the pane is created in the
        \\                           active tab
        \\    -s, --start-suspended  Accepted; the editor starts immediately
        \\  File names are shell-quoted; known editors get the right
        \\  line-number syntax (+N or file:N). The pane title is
        \\  `<Program>: <FILE>` (e.g. `Vim: src/main.zig`). The pane
        \\  closes when the editor exits. Ctrl+x is not bound by zeg, so
        \\  editors such as nano receive it unchanged.
        \\
    else if (std.mem.eql(u8, canonical, "file-tree"))
        \\zeg file-tree [OPTIONS]
        \\
        \\  Built-in file-tree TUI. Must be run inside a zeg pane; it cannot
        \\  target a session with -s/--session or --socket.
        \\    --root <DIR>, -C <DIR>  Directory to browse (default: .)
        \\    --target-role <ROLE>    Stack opened files on this role
        \\                            (default: editor)
        \\    --no-quit               Ignore q/Ctrl+C/Esc; layout-created
        \\                            explorers use this automatically.
        \\  The first entry is `..` (parent directory; not limited to the start
        \\  cwd). Enter opens text files in the editor and makes directories the
        \\  tree root; non-text files copy their absolute path. `y` copies the
        \\  selected file/directory path to both the system clipboard and zeg's
        \\  in-memory clipboard (Ctrl+v). `d` downloads the selected regular file
        \\  through the web gateway: a web terminal downloads it in the browser;
        \\  `zeg attach --url` saves it into `<user Downloads>/zeg` and
        \\  shows `Download saved: <path>` / `Already downloaded` / `Download
        \\  failed` on the status bar. Right/l expands directories only;
        \\  Left/h collapses; Space toggles a directory (files are inert);
        \\  mouse double-click opens/copies. Manually launched explorers quit
        \\  with q/Esc/Ctrl+c; layout-created explorers ignore those keys.
        \\  The bottom hint line is always shown.
        \\
    else if (std.mem.eql(u8, canonical, "action"))
        \\zeg action <ACTION> [FLAGS] [-- ARGS...]
        \\
        \\  Send one action to the session on --socket (alias: ac).
        \\  Subcommands use zeg's kebab-case spelling.
        \\
        \\  PANES
        \\    new-pane [RUN-OPTS] -- <CMD>...  (RUN-OPTS: see `zeg help run`)
        \\    (for new-pane, -b means --blocking; `zeg run` uses -b for
        \\    --borderless)
        \\    edit FILE [-d DIR] [-l N] [-f|-i] [--cwd DIR] [--tab-id ID]
        \\    close-pane [--pane-id ID]      rename-pane NAME --pane-id ID
        \\    undo-rename-pane [--pane-id ID]
        \\    toggle-pane-pinned [--pane-id ID]
        \\    toggle-pane-borderless ID      set-pane-borderless ID [BOOL]
        \\    set-pane-color --pane-id ID [--fg COLOR] [--bg COLOR] [--reset]
        \\    clear [--pane-id ID]           stack-panes IDS...
        \\    write-chars TEXT [--pane-id ID]  write BYTES [--pane-id ID]
        \\    paste TEXT [--pane-id ID]      send-keys KEYS... [--pane-id ID]
        \\    copy                           copy the current mouse selection
        \\                                   (same as the `Copy` action)
        \\    resize increase|decrease [DIR] [--pane-id ID]
        \\    move-focus DIR                 move-focus-or-tab DIR
        \\    move-pane [DIR]                move-pane-backwards
        \\    focus-next-pane / focus-previous-pane / focus-pane-id ID
        \\    scroll-up/-down/-to-top/-to-bottom [--pane-id ID]
        \\    page-scroll-up/-down, half-page-scroll-up/-down [--pane-id ID]
        \\    toggle-fullscreen [--pane-id ID]   toggle-pane-frames
        \\    toggle-pane-embed-or-floating [--pane-id ID]
        \\    toggle-explorer                (Ctrl+e toggles the file-tree
        \\                                   explorer pane)
        \\
        \\  TABS
        \\    new-tab [--name NAME] [--cwd DIR] [--close-on-exit]
        \\            [--block-until-exit[-success|-failure]] -- <CMD>...
        \\    close-tab [--tab-id ID]        go-to-tab N
        \\    go-to-tab-name NAME [--create] go-to-tab-by-id ID
        \\    go-to-next-tab                 go-to-previous-tab
        \\    rename-tab NAME --tab-id ID    undo-rename-tab [--tab-id ID]
        \\    move-tab DIRECTION [--tab-id ID]
        \\    toggle-active-sync-tab [--tab-id ID]
        \\    previous-swap-layout / next-swap-layout [--tab-id ID]
        \\    query-tab-names                dump-layout / save-session
        \\
        \\  FLOATING PANES
        \\    toggle-floating-panes [--tab-id ID]
        \\    show-floating-panes / hide-floating-panes /
        \\    are-floating-panes-visible [--tab-id ID]
        \\
        \\  QUERIES (text, or structured output with --json)
        \\    list-panes [--tab] [--command] [--state] [--geometry] [--all]
        \\               [--json]
        \\    list-tabs [--state] [--dimensions] [--panes] [--layout]
        \\              [--all] [--json]
        \\    current-tab-info [--json]      list-clients
        \\    dump-screen [PATH] [--full] [--ansi] [--pane-id ID]
        \\
        \\  PLUGINS & SESSION
        \\    launch-plugin / launch-or-focus-plugin [-f|-i] URL
        \\        [--configuration JSON] [--skip-plugin-cache] [--tab-id ID]
        \\        [--close-replaced-pane] [--move-to-focused-tab]
        \\    start-or-reload-plugin URL [--configuration JSON]
        \\    pipe [--name N] [--payload DATA] [--plugin URL]
        \\         [--args JSON] [--plugin-configuration JSON]
        \\         [--force-launch-plugin] [--skip-plugin-cache]
        \\         [--floating-plugin BOOL] [--in-place-plugin BOOL]
        \\         [--plugin-cwd DIR] [--plugin-title TITLE]
        \\    switch-mode MODE               rename-session NAME
        \\    switch-session NAME            detach
        \\    set-dark-theme / set-light-theme / toggle-theme
        \\
        \\  MODE names: normal locked pane tab resize move scroll search
        \\  entersearch renametab renamepane session prompt tmux
        \\  Pane ids: terminal_1, plugin_2 or a bare integer (= terminal_N).
        \\  Actions without an explicit id target the focused pane/tab.
        \\  rename-pane/rename-tab require --pane-id/--tab-id (there is no
        \\  interactive rename over the CLI protocol).
        \\  close-tab-by-id/rename-tab-by-id are parsed but act on the
        \\  active tab.
        \\  The older `name:value` colon syntax (e.g. `go_to_tab:2`,
        \\  `write_chars:hi`, `run:ls`) is still accepted as a fallback.
        \\
        \\  Not implemented yet: edit-scrollback, new-pane --plugin,
        \\  new-tab --layout/--layout-string/--layout-dir/--initial-plugin,
        \\  change-floating-pane-coordinates, override-layout, and the
        \\  switch-session targeting flags (tab-position/pane-id/layout/cwd).
        \\  These report an error instead of silently doing nothing.
        \\
    else if (std.mem.eql(u8, canonical, "subscribe"))
        \\zeg subscribe [PANE_ID...] [--scrollback[=N]] [--ansi] [--format raw|json]
        \\
        \\  Stream pane render updates to stdout (alias: sub).
        \\  PANE_ID is terminal_1, plugin_2 or a bare integer. Without ids,
        \\  all panes of the active tab are followed.
        \\    -p, --pane-id <ID>     May be repeated
        \\    -s, --scrollback[=N]   Include scrollback with the initial
        \\                           snapshot (bare flag = all, N = last N)
        \\    --ansi                 Keep SGR styling
        \\    -f, --format raw|json  One JSON object per update
        \\  Only changed viewports are re-sent; a closed pane emits
        \\  `pane_closed` (JSON) and the client exits when all are gone.
        \\  Streaming plugin pane contents is not implemented yet.
        \\
    else if (std.mem.eql(u8, canonical, "plugin"))
        \\zeg plugin [OPTIONS] <NAME|file:/path.wasm|https://...>
        \\
        \\  Load a plugin into a new pane (alias: p). NAME may be a built-in
        \\  tag (tab-bar, status-bar, compact-bar, link, ...) or a config alias.
        \\    --configuration <JSON>      Plugin configuration (key/value)
        \\    --floating --in-place --cwd <DIR> --skip-cache
        \\
    else if (std.mem.eql(u8, canonical, "pipe"))
        \\zeg pipe (--pipe-id <ID> | --plugin <NAME>) [OPTIONS]
        \\
        \\  Send a message to a plugin pipe.
        \\    --payload <TEXT> --name <NAME> --cwd <DIR>
        \\    --floating --in-place
        \\    --configuration <JSON> --args <JSON>
        \\
    else if (std.mem.eql(u8, canonical, "list-aliases"))
        \\zeg list-aliases
        \\
        \\  Print plugin aliases from the config's `plugins { ... }` block
        \\  (alias: la), one per line.
        \\
    else if (std.mem.eql(u8, canonical, "options"))
        \\zeg options [--session NAME] [--socket <PATH>]
        \\            [--key <KEY> --value <VALUE> | <KEY> <VALUE>]
        \\
        \\  Change a runtime option in the current session (or in a session
        \\  started by this command, e.g. with --session NAME). The change is
        \\  temporary: it is NOT written to config.kdl and is lost when that
        \\  session server exits.
        \\
        \\  Supported options (only what zeg actually implements):
        \\    theme <name>          built-in UI theme (Default, Dracula, Synthwave, ...)
        \\    mouse_mode BOOL       enable/disable mouse reporting
        \\    pane_frames BOOL      show/hide pane frames
        \\    copy_on_select BOOL   copy mouse selection on release (default true)
        \\    copy_clipboard MODE   system|primary
        \\    copy_command CMD      external clipboard command (empty: default)
        \\    default_shell SHELL   shell used by new panes
        \\    default_cwd DIR       cwd used by new panes
        \\    BOOL = true|false|1|0|yes|no|on|off
        \\
        \\  Without arguments prints this option list and the available
        \\  built-in theme names.
        \\
    else if (std.mem.eql(u8, canonical, "setup"))
        \\zeg setup [OPTION]
        \\
        \\  Inspect or bootstrap the installation.
        \\    --dump-config                  Print the default config
        \\    --dump-plugins [DIR]           Copy built-in plugins to DIR
        \\    --generate-completion <SHELL>  bash|fish|zsh
        \\    --generate-auto-start <SHELL>  bash|fish|zsh
        \\    --check                        Resolved dirs + config validation
        \\    --no-create                    Do not create a missing config
        \\    --clean                        Start a session with defaults
        \\
        \\  Every form creates the user config file when it does not exist yet
        \\  (~/.config/zeg/config.kdl, or the --config / --config-dir path) and
        \\  prints its path on stderr. An existing file is never overwritten;
        \\  --no-create skips the check entirely (for scripts that only want
        \\  stdout, e.g. `zeg setup --dump-config`).
        \\
    else if (std.mem.eql(u8, canonical, "server"))
        \\zeg server (--socket <PATH> | -s <NAME>) [--layout <NAME|FILE>] [--no-daemon]
        \\
        \\  Run the IPC server. Normally spawned automatically by attach
        \\  or the other commands; --no-daemon keeps it in the foreground.
        \\  The server does not create a session: --socket (or -s NAME,
        \\  meaning <socket-dir>/<NAME>.sock) selects the session it serves,
        \\  and that session is created when a client attaches to it.
        \\  --layout <NAME|FILE> builds that new session's content area from
        \\  a built-in layout name (see `zeg --help`) or a KDL file (same
        \\  as `-l/--layout` on the client).
        \\
        \\  Diagnostics are written to
        \\  $TMPDIR/zeg-<uid>/zeg-log/zeg-<session>.log (per session, plus a
        \\  matching .stderr.log for daemon panics).
        \\  ZEG_LOG_LEVEL=trace|debug|info|warn|error|off sets verbosity
        \\  (default: info); ZEG_LOG_STDERR=1 also copies lines to stderr.
        \\
    else if (std.mem.eql(u8, canonical, "web"))
        \\zeg web (--login [--token <TOKEN>] [<NAME>]
        \\         | --logout [--forget]
        \\         | --status [--session <NAME>]
        \\         | --up | --down [--session <NAME>]
        \\         | --serve [--ip <ADDR>] [--port <PORT>] [--public-url <URL>]
        \\         | --create-token | --create-read-only-token | --list-tokens
        \\         | --revoke-token <NAME> | --revoke-all-tokens
        \\         | --install --frp-server <HOST> --frp-token <TOKEN> [options])
        \\
        \\  Use zeg from a web browser.
        \\
        \\  With a hosted account (the usual case):
        \\
        \\    zeg web --login     one-time: paste the token the portal shows;
        \\                        afterwards this machine stays connected
        \\    zeg web --status    where to open it, and which sessions are
        \\                        reachable
        \\    zeg web --up        in a session: let the browser reach it
        \\    zeg web --down      stop browser access to that session
        \\    zeg web --logout    go offline again
        \\
        \\  --login [--token <TOKEN>] [<NAME>]
        \\    Connect this machine and keep the tunnel running. The token is
        \\    asked for once (--token or $ZEG_TOKEN skips the prompt); later
        \\    runs reuse the saved login. <NAME> is optional and only checked
        \\    against the account. --dry-run checks the token without changing
        \\    anything. Sessions become reachable with `zeg web --up`.
        \\
        \\  --logout [--forget] [--dry-run]
        \\    Go offline: stop the tunnel and the web gateway and clear the
        \\    gateway state. Every local supervisor/gateway/frpc process for
        \\    this account is stopped, including stale ones whose pid file was
        \\    lost or overwritten; --dry-run lists what would be stopped.
        \\    The saved login is kept, so the next `zeg web --login` needs no
        \\    token. --forget deletes it as well (use it when the token was
        \\    revoked).
        \\
        \\  --status [--session <NAME>] [--public-url <URL>]
        \\    Read-only. Prints the page address and, for every running
        \\    session, whether the browser can reach it (with its link) or how
        \\    to enable it. The credential-derived portal address is shown only
        \\    while the tunnel is connected; after `--logout` the loopback
        \\    gateway is shown as `(not reachable)`.
        \\
        \\  --up / --down [--session <NAME>]
        \\    --up makes one session reachable and prints its page link;
        \\    --down makes it unreachable again. The session is --session
        \\    <NAME>, else the one you are in, else the only running one.
        \\
        \\  --serve [--ip <ADDR>] [--port <PORT>] [--public-url <URL>]
        \\          [--no-daemonize]
        \\    Run the local web gateway yourself (default 127.0.0.1:2010), for
        \\    example behind your own reverse proxy or on a LAN.
        \\      --ip/--port         where to listen (0.0.0.0 exposes it to the
        \\                          network)
        \\      --public-url <URL>  the address users open, e.g.
        \\                          https://zeg.example.com/user/alice
        \\      --no-daemonize      stay in the foreground
        \\
        \\  Tokens (self-hosted use and scripts):
        \\      zeg web --create-token [--token-name <NAME>]
        \\      zeg web --create-read-only-token [--token-name <NAME>]
        \\      zeg web --list-tokens | --revoke-token <NAME> |
        \\              --revoke-all-tokens
        \\    A new token is printed once; keep it somewhere safe. A read-only
        \\    token can watch a session but not type into it. These commands
        \\    only work on local files and never contact a server.
        \\
        \\  Files (web terminal):
        \\    The top-bar Upload button stores a file for the session; HTTP
        \\    endpoints live under <base>files/<session>/ (GET list/download,
        \\    PUT upload, DELETE; ?path=<abs> downloads a server-local file
        \\    from the file tree). Opening a download URL in a browser without
        \\    the portal session shows a "Sign in to download" page and
        \\    redirects to <portal>/login after 3 seconds; curl/API clients
        \\    keep receiving JSON errors. In a `zeg attach --url` terminal,
        \\    file-tree `d` saves locally and reports the path/error in the
        \\    status bar.
        \\
        \\  --install --frp-server <HOST> --frp-token <TOKEN> [options]
        \\    Self-hosted setup without the portal: install frpc and write its
        \\    tunnel config. --frp-mode http together with --frp-domain,
        \\    --frp-path, --frp-user and --frp-user-token sets up a
        \\    path-prefixed tunnel. --dry-run prints the plan and changes
        \\    nothing.
        \\
        \\  Settings (config.kdl):
        \\      web_bind_ip 127.0.0.1
        \\      web_bind_port 2010
        \\      web_public_url "https://zeg.example.com"
        \\      web_max_connections 3      # tabs per user, 0 = unlimited
        \\    Command-line flags take precedence.
        \\
        \\  To reach the page from another machine, put HTTPS in front of the
        \\  gateway (nginx or frp); see zeg/docs/zeg-web.md.
        \\
        \\
    else if (std.mem.eql(u8, canonical, "upload"))
        \\zeg upload <FILE> [<SHARE-URL>] [--url <URL>] [--token <TOKEN>]
        \\                   [--ca-cert <FILE>] [--insecure] [--session <NAME>]
        \\
        \\  Upload a local file to the session's web file store over the same
        \\  HTTP endpoint the browser Upload button uses. The remote file name is
        \\  the local basename. A share URL supplies the gateway, session and
        \\  token; when omitted, the current session is used (inside a session
        \\  pane, including `zeg attach --url`, $ZEG_SESSION_NAME selects it)
        \\  together with this machine's local gateway and session web token.
        \\
        \\  --url <URL>         Share URL (otherwise positional URL / current
        \\                      session)
        \\  --token <TOKEN>     Override the URL's token
        \\  --ca-cert <FILE>    Trust a private CA
        \\  --insecure          Disable certificate verification
        \\  --session <NAME>    Session to use when no URL is given
        \\
    else if (std.mem.eql(u8, canonical, "update"))
        \\zeg update [--check] [--force|-f] [--version <V>] [--from <URL|DIR>]
        \\
        \\  Replace this binary with a newer release (alias: upgrade; both
        \\  names behave identically). With no arguments the
        \\  latest version is read from the release feed and installed only
        \\  when it is newer than the running build, after its SHA-256 has
        \\  been checked against the feed's SHA256SUMS.
        \\
        \\  --check                 Only print current/latest; change nothing
        \\  --force, -f             Reinstall even when already up to date
        \\  --version, -V <V>       Install this version (also: positional V,
        \\                          alias: --to)
        \\  --from <URL|DIR>        Release feed root (http(s):// or a local
        \\                          directory; aliases: --base, --base-url).
        \\                          Default: $ZEG_RELEASE_BASE_URL, else
        \\                          https://zeg.joey.net.cn/releases
        \\
        \\  Feed layout (the packaging script's dist/ plus latest.txt):
        \\    latest.txt                        e.g. "0.1.1"
        \\    SHA256SUMS                        "<sha256>  <archive>" lines
        \\    zeg-<V>-<os>-<arch>.tar.gz        archive containing bin/zeg
        \\
        \\  The new binary is staged as <zeg>.new and swapped in with renames;
        \\  the previous one is kept as <zeg>.old (`mv <zeg>.old <zeg>` to roll
        \\  back). Running sessions keep the old process until it exits.
        \\
        \\  Downloads use the standard proxy variables - https_proxy /
        \\  HTTPS_PROXY / all_proxy / ALL_PROXY for TLS, http_proxy /
        \\  HTTP_PROXY for plain HTTP - including user:password@ credentials.
        \\  Install into a directory you can write to (e.g. ~/.local/bin) or
        \\  re-run with sudo.
        \\
    else if (std.mem.eql(u8, canonical, "help"))
        \\zeg help [SUBCOMMAND]
        \\
        \\  Print the general help, or the help of one subcommand
        \\  (alias: h).
        \\
    else
        return false;
    printHelpText(text);
    return true;
}

fn printHelp() void {
    var help_buf: [32 * 1024]u8 = undefined;
    const help_text = std.fmt.bufPrint(&help_buf,
        \\zeg {s} — A tiny terminal multiplexer, made with Zig and built for ease.
        \\
        \\USAGE:
        \\  zeg [OPTIONS] [SUBCOMMAND]
        \\  zeg help <SUBCOMMAND>            Help for one subcommand (alias: h)
        \\  zeg <SUBCOMMAND> --help
        \\
        \\GLOBAL OPTIONS:
        \\  -c, --config <FILE>              Use this configuration file
        \\      --config-dir <DIR>           Load config/themes from DIR
        \\      --data-dir <DIR>             Look for plugins in DIR
        \\  -n, -s, --session <NAME>         Session to create/attach
        \\      --socket <PATH>              Talk to the server on this socket
        \\  -l, --layout <NAME|FILE>         Layout for a NEW session (content
        \\                                   area only; see LAYOUTS below)
        \\      --clean                      Ignore user config, use defaults
        \\  -h, --help                       Print help
        \\  -V, --version                    Print version
        \\  -d, --debug                      Enable debug-level logging (same as
        \\                                   ZEG_LOG_LEVEL=debug)
        \\
        \\LAYOUTS (-l/--layout; new sessions only):
        \\  default     one full-area shell
        \\  ide         explorer | editor / (terminal + shell)
        \\  ide-bottom  editor on top, terminal below
        \\  vscode      explorer | editor over terminal
        \\  columns     three side-by-side panes
        \\  quad        2x2 grid
        \\  dashboard   editor on top, explorer + two panes below
        \\  <NAME|FILE> also accepts a .kdl file or
        \\              <config-dir>/layouts/<name>.kdl
        \\  split_direction: "vertical" = side-by-side columns,
        \\                   "horizontal" = stacked rows (zeg semantics);
        \\                   omitted = stacked. `size="50%"` sets a pane's share.
        \\  close_on_exit=true|false: close a `command` pane when the command
        \\                   exits (default false: keep it with an exit notice).
        \\  role="explorer|editor": stable target for the file tree and
        \\                   `zeg edit --target-role`.
        \\  command="zeg file-tree ..." is resolved to the running zeg
        \\                   executable, so `./zeg -l ide` works even when
        \\                   the launch directory is not in PATH. Layout
        \\                   explorers get `--no-quit` automatically.
        \\  Only tiled content panes are built: bar/plugin entries are
        \\  ignored (bars always stay built-in), as are floating panes,
        \\  swap layouts and borderless/focus (fixed `size=N` is ignored
        \\  too; use `size="N%"`).
        \\
        \\KEYBINDINGS (defaults; see zeg/docs/keyboard-shortcuts.md):
        \\  Ctrl+v                           Paste zeg's in-memory clipboard
        \\                                   into the focused pane (NORMAL).
        \\                                   This is PASTE, not copy.
        \\  Ctrl+c                           Not intercepted in NORMAL: sent to
        \\                                   the pane as ^C / SIGINT. Secondary
        \\                                   modes define their own Ctrl+c
        \\                                   actions.
        \\  Ctrl+e                           Toggle the file-tree explorer pane
        \\                                   (spawn right, focus, or close it)
        \\  Ctrl+f                           Toggle fullscreen for the focused
        \\                                   pane, tiled or floating (not shown
        \\                                   in the first menu)
        \\  Ctrl+]                           Cycle the status-bar preview:
        \\                                   NORMAL -> CTRL (left mode menu
        \\                                   expanded) -> ALT (right-hand
        \\                                   shortcuts expanded) -> NORMAL.
        \\                                   Each step lasts 3 seconds and the
        \\                                   next key or menu click ends it;
        \\                                   clicking the `] SWITCH` tile in the
        \\                                   first menu does the same. On legacy
        \\                                   terminals Ctrl+= arrives as the same
        \\                                   ^] byte, so it works there too.
        \\  Esc                              (NORMAL) Hide the focused floating
        \\                                   pane (Help is deleted); in tiled
        \\                                   panes Esc is passed through to the
        \\                                   application.
        \\  unbound key in a secondary menu  The menu title flashes twice and
        \\                                   the key is ignored.
        \\  Ctrl+q                           Toggle lock / unlock
        \\  Ctrl+q Ctrl+q                    Detach (double-tap within 400ms;
        \\                                   works on any terminal, incl. macOS
        \\                                   Terminal.app). The client exits but
        \\                                   the session and its pane processes
        \\                                   keep running; re-attach with
        \\                                   `zeg a <name>`. Ctrl+x is unbound
        \\                                   and reaches the pane.
        \\  q                                (SESSION mode) Quit zeg: end the
        \\                                   session and its pane processes,
        \\                                   including every other terminal
        \\                                   attached to it. It never detaches
        \\                                   first; `quit_detach_when_shared
        \\                                   true` in config.kdl opts into that.
        \\                                   Quitting is only offered there and
        \\                                   when the last pane/tab is closed.
        \\
        \\COPY / PASTE (clipboard; settings under CLIPBOARD below):
        \\  mouse drag                       Select text; releasing copies it
        \\                                   unless `copy_on_select false`.
        \\                                   `copy_on_select true` is the default
        \\                                   and the portable copy path.
        \\  no portable copy shortcut        Cmd+C is consumed by macOS
        \\                                   terminals, Ctrl+C is SIGINT and
        \\                                   Ctrl+V is the conventional paste
        \\                                   key; bind `Copy` to a key that
        \\                                   reaches zeg if you disable copy-on-
        \\                                   select.
        \\  Ctrl+s                           SCROLL menu (wheel up over a pane
        \\                                   opens it too). Scroll with j/k,
        \\                                   d/u (half page), l/h (page); s opens
        \\                                   the search prompt; Enter closes the
        \\                                   menu (Back). In SEARCH, n/p jump
        \\                                   between hits and Ctrl+s switches
        \\                                   back to SCROLL without moving the
        \\                                   view, so the match on screen can be
        \\                                   yanked.
        \\  v                                (SCROLL) enter COPY mode: the
        \\                                   reversed cursor starts at the
        \\                                   visible top-left, so the selection
        \\                                   origin is visible immediately
        \\  j/k/h/l or arrows                (COPY) move the cursor; it scrolls
        \\                                   the view when it leaves the window
        \\  Space or v                       (COPY) start / cancel the selection
        \\  y                                (COPY) yank: copy the selected text
        \\                                   and leave COPY mode, keeping the
        \\                                   view; the next Enter/typing or
        \\                                   paste jumps back to the tail
        \\  Esc / Enter / Ctrl+c             (COPY) leave COPY mode without
        \\                                   copying
        \\  Ctrl+v                           (NORMAL) paste zeg's in-memory
        \\                                   clipboard into the focused pane;
        \\                                   Ctrl+V is not a copy key.
        \\  Alt+c / Alt+v                    Optional pair, enabled by binding
        \\                                   Copy; Alt+v is added automatically:
        \\                                     bind "Alt c" {{ Copy; }}
        \\                                     bind "Alt v" {{ Paste; }}
        \\                                   Alt+c copies the current mouse
        \\                                   selection. In SCROLL/SEARCH,
        \\                                   Alt+v leaves the menu first and
        \\                                   then pastes.
        \\
        \\ALT / OPTION KEY (why Alt+… may type a character into the pane):
        \\  Alt+… arrives as ESC+char (7-bit Meta), so the terminal must send
        \\  Option/Alt as Meta. macOS terminals compose a character instead
        \\  by default (Option+f = "ƒ"), so Alt+f types "ƒ" into the shell
        \\  instead of triggering the binding. Check with `cat -v` inside a
        \\  pane: "^[f" = good, "ƒ" = the terminal is composing. Fix per
        \\  terminal:
        \\    Terminal.app  Profiles > Keyboard > "Use Option as Meta key"
        \\    iTerm2        Profiles > Keys > Left/Right Option = "Esc+"
        \\    kitty         macos_option_as_alt left,right
        \\    Ghostty       macos-option-as-alt = true
        \\    Alacritty     option_as_alt = "Both"
        \\    WezTerm       send_composed_key_when_left_alt_is_pressed = false
        \\  Terminals speaking the Kitty keyboard protocol report Alt
        \\  directly and need no setting; e.g. `\x1b[102;3u` is Alt+f.
        \\  Without any of this, use the Ctrl+… bindings instead (e.g.
        \\  Ctrl+f for fullscreen).
        \\
        \\WEB TERMINAL (browser page served by `zeg web --serve`):
        \\  On phones/tablets the soft keyboard has no modifiers. The
        \\  status bar's CTRL / ALT / SHIFT words are sticky: tap one to arm
        \\  it (highlighted), then press an on-screen key. The key is sent as
        \\  Ctrl/Alt/Shift (combined when several are armed) and the arm
        \\  clears; tap it again to disarm. Clicking, scrolling or pasting
        \\  also cancels the arm.
        \\  Locked mode shows `ALT + │ SHIFT + │ ESC`: ALT and SHIFT are
        \\  sticky, ESC sends Escape immediately (handy for vim). All three
        \\  are tappable even though `│` separates them, and the LOCKED name
        \\  is not highlighted for web clients. The `Ctrl+q x2 DETACH` tile is
        \\  left out entirely there (detaching stays on the keyboard and in
        \\  the SESSION menu). When the bar is narrow, ALT is hidden first,
        \\  then SHIFT; ESC stays last.
        \\
        \\TMUX MODE (tmux-compatible: Ctrl+b enters; Enter / Esc / Ctrl+b exits):
        \\  h/j/k/l or arrows                Move focus
        \\  o                                Next pane
        \\  " or %                           Split down / right
        \\  c                                New tab
        \\  ,                                Rename tab
        \\  n / p                            Next / previous tab
        \\  z                                Toggle fullscreen
        \\  x                                Close pane
        \\  [                                Enter scroll mode
        \\  d                                Detach
        \\  Ctrl+b                           Send Ctrl+b to the terminal,
        \\                                   then exit tmux mode
        \\
        \\SESSION MODE (Ctrl+o):
        \\  t                                Edit the session title
        \\  d                                Detach (session keeps running)
        \\  h                                Open Help in a floating pane; it
        \\                                   closes on Esc, Ctrl+C or losing focus.
        \\                                   It does not count toward the four normal
        \\                                   floating panes and is skipped by Alt+A.
        \\  q                                Quit zeg (ends the session; other
        \\                                   attached terminals are dropped too)
        \\  Enter / Esc                      Back to normal mode
        \\
        \\LINKS:
        \\  HTTP(S) URLs, mailto: links and bare email addresses in pane output
        \\  are underlined and clickable. A URL soft-wrapped onto following
        \\  terminal rows is detected and opened as one link; a hard newline
        \\  still ends it. Clicking opens the platform browser, or
        \\  ZEG_OPEN_URL_COMMAND; over SSH without a command the URL is copied
        \\  via OSC 52.
        \\
        \\ENVIRONMENT:
        \\  ZEG_LOG_LEVEL                    Log verbosity: trace|debug|info|warn|
        \\                                   error|off (default: info)
        \\  ZEG_LOG_STDERR                   Set to 1/true to also copy log lines
        \\                                   to stderr
        \\  NO_COLOR / ZEG_NO_COLOR          Disable ANSI colors in --help output
        \\  ZEG_OPEN_URL_COMMAND             Shell command used for clicked links
        \\                                   instead of the platform opener; `{{}}`
        \\                                   is replaced by the quoted URL (else
        \\                                   the URL is appended). Useful over SSH
        \\                                   with a local opening bridge.
        \\  Log file: $TMPDIR/zeg-<uid>/zeg-log/zeg-<session>.log
        \\                                   (daemon stderr/panics land in the
        \\                                   matching .stderr.log)
        \\
        \\CLIPBOARD (config options, not CLI flags):
        \\  Mouse-drag selects text; releasing it copies the selection and
        \\  clears it. By default the copied text is sent to your terminal as
        \\  an OSC 52 sequence, so it lands on the machine you are typing on
        \\  (this also works over SSH). On macOS `pbcopy` is used as the
        \\  default copy command as well, so Cmd+V works in Terminal.app
        \\  (which ignores OSC 52).
        \\  Every copy — mouse release, COPY-mode `y`, the `Copy` action and
        \\  OSC 52 from the pane application — is also kept in zeg's
        \\  in-memory clipboard (1 MiB cap); Ctrl+v pastes it back into the
        \\  focused pane, so copying one pane and pasting into another works
        \\  even when the host terminal drops OSC 52.
        \\    copy_on_select true            Copy the mouse selection when the
        \\                                   button is released (default).
        \\    copy_on_select false           Do not copy on mouse release;
        \\                                   then bind a key to `Copy` (e.g.
        \\                                   Alt+c). Alt+v is added as Paste
        \\                                   automatically; in SCROLL/SEARCH
        \\                                   it leaves the menu first.
        \\    copy_clipboard "primary"       Use the primary selection
        \\                                   instead of the system
        \\                                   clipboard (x11/wayland)
        \\    copy_command "pbcopy"          Replace the platform default
        \\                                   with an external command
        \\                                   (OSC 52 is still sent when it
        \\                                   reaches a different machine)
        \\    mouse_mode false               Turn host mouse reporting off so
        \\                                   the terminal selects text natively;
        \\                                   pane clicks/wheel and the chrome
        \\                                   MOUSE tile are disabled with it.
        \\                                   Re-enable with Ctrl+u (web: the
        \\                                   Enable mouse button at the top).
        \\                                   Toggle with Ctrl+u while enabled.
        \\  SSH note: `copy_command` runs on the machine hosting zeg (the
        \\  remote host), so it sets the *remote* clipboard. When you are
        \\  connected from another machine, leave `copy_command` unset so
        \\  OSC 52 reaches your local terminal; only set it if that terminal
        \\  does not support OSC 52.
        \\
        \\SESSION MANAGEMENT:
        \\  ls,l list-sessions               List sessions (--short,
        \\                                   --no-formatting, --reverse)
        \\  a,   attach [NAME|<URL>]         Attach (lists running sessions; URL = remote)
        \\  w,   watch [NAME]                Watch read-only
        \\  k,   kill-session [NAME]         Kill a session (no NAME: pick)
        \\  ka,  kill-all-sessions           Kill all sessions (--yes)
        \\  d,   delete-session [NAME]       Delete saved data (no NAME: pick;
        \\                                   --force deletes the current one)
        \\  da,  delete-all-sessions         Delete all saved data (--yes, --force)
        \\
        \\SESSION SELECTION (CLI commands):
        \\  Inside a pane, $ZEG_SESSION_NAME is used automatically.
        \\  Exactly one live session: commands target it.
        \\  Several: pass --session/-s NAME (a list is printed).
        \\  None: action/run/edit/plugin/pipe/subscribe/watch report
        \\  "no active sessions" and do NOT create one (zeg behavior).
        \\  Bare `zeg` lists every live (attached/detached) session and
        \\  lets you pick one: up/down or j/k move, Enter attaches,
        \\  digits jump, `n` starts a new session, Esc cancels.
        \\  `zeg k` / `zeg d` without a NAME use the same idea: ↑/↓
        \\  move, then k kills / d deletes the focused row, Esc exits.
        \\  With none running it creates a session using a name from
        \\  the built-in pool; "default" is never used.
        \\  With -l/--layout (and no NAME/--socket) bare `zeg` and
        \\  `zeg attach` skip the picker and create a new session
        \\  directly, because layouts only apply to new sessions.
        \\
        \\PANES & TABS:
        \\  r,   run [OPTIONS] -- CMD [ARGS] Run a command in a new pane
        \\  e,   edit [OPTIONS] FILE         Edit a file in a new pane
        \\  ft,  file-tree [OPTIONS]         Browse files; open in a stacked pane
        \\  ac,  action ACTION [FLAGS]       Send an action (see `zeg help action`)
        \\  sub, subscribe [PANE_ID...]      Stream pane renders
        \\  Limits: max 16 tabs per session, max 32 panes per tab
        \\
        \\PLUGINS & PIPES:
        \\  p,   plugin [OPTIONS] NAME       Load a plugin (tag/file:/https:)
        \\  pipe [OPTIONS]                   Send data to a plugin pipe
        \\  la,  list-aliases                List configured plugin aliases
        \\
        \\SETUP & DIAGNOSTICS:
        \\  setup [OPTION]                   Dump config/plugins,
        \\                                   generate completions, --check
        \\  options [KEY VALUE]              Change a runtime option
        \\  update [--check] [-f] [--from URL]
        \\                                   Self-update from the release feed
        \\                                   (alias: upgrade; --force/-f force;
        \\                                   --to/--base accepted)
        \\  web --status                     Print session/page URLs from the
        \\                                   running web gateway
        \\  web --serve [--port N]           Multi-session WS gateway (one port)
        \\  web --session NAME --up|--down   Enable/disable a session's web channel
        \\                                   (--up prints the portal URL only while
        \\                                   the tunnel is up, else 127.0.0.1;
        \\                                   an explicit --public-url always wins)
        \\  web --login [--token TOKEN]      Hosted tunnel: write config and run it
        \\  web --logout [--forget]          Disconnect the tunnel/gateway
        \\  web --install --frp-server HOST  Install frpc and write a tunnel config
        \\  web --create-token|--create-read-only-token|--list-tokens|
        \\      --revoke-token NAME|--revoke-all-tokens
        \\                                   Manage global login tokens
        \\  upload FILE [SHARE-URL]          Upload a local file to a session's
        \\                                   web file store (URL optional inside
        \\                                   a session pane; basename = remote name)
        \\
    , .{VERSION}) catch return;
    printHelpText(help_text);

    // `server` is infrastructure (attach/run/... spawn it automatically).
    // Debug builds also document internal subcommands and known gaps;
    // release builds show only the user-facing feature set.
    if (comptime builtin.mode == .debug) {
        printHelpText(
            \\SERVER (debug builds only):
            \\  server --socket <PATH>           Run the server for one session's
            \\                                   socket (auto-spawned normally);
            \\                                   never creates a session by itself
            \\
            \\
        );

        printHelpText(
            \\PARTIAL / ACCEPTED-BUT-INEFFECTIVE (see `zeg help <COMMAND>`):
            \\  attach --index/--background/--force-run-commands/--remember/--forget
            \\  run/edit --start-suspended (panes start immediately)
            \\  run/edit --tab-id/--near-current-pane (active tab keeps focus)
            \\  run/edit -b/--borderless (panes keep their frames)
            \\  run/edit --close-replaced-pane (in-place keeps the old pane)
            \\  action close-tab-by-id/rename-tab-by-id (act on the active tab)
            \\  web --timeout (accepted, unused)
            \\
        );
    }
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

    // A session name becomes `<socket_dir>/<name>.sock` and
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

/// Reject a session name that would escape `<socket_dir>` or `<sessions_dir>`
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

/// Test if a string is a known CLI subcommand.
/// Try to connect to the server socket to verify it's accepting connections.
fn canConnectToServer(socket_path: []const u8) bool {
    const fd = C.socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return false;
    defer _ = C.close(fd);

    var addr = SockAddrUnix{};
    if (socket_path.len >= addr.sun_path.len) return false;
    @memcpy(addr.sun_path[0..socket_path.len], socket_path);
    // Ensure NUL-terminated
    if (socket_path.len < addr.sun_path.len - 1) {
        addr.sun_path[socket_path.len] = 0;
    }

    const result = C.connect(fd, &addr, SOCKADDR_UN_LEN);
    return result >= 0;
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

/// Reply to a `conn_status` query: attached-client count and the session's
/// cosmetic title (display name). `title` is allocated with the allocator the
/// caller passed to `querySessionStatus` and is empty when no title is set.
const SessionStatus = struct {
    client_count: u32,
    title: []u8,

    fn deinit(self: SessionStatus, allocator: std.mem.Allocator) void {
        if (self.title.len > 0) allocator.free(self.title);
    }
};

/// Ask a running server how many *other* clients are attached and what its
/// cosmetic title is. Returns null if the socket is stale or the server does
/// not answer in time.
///
/// The server treats every connection as a render target, so the `conn_status`
/// reply can arrive *behind* one or more `render` frames (a live, attached
/// session pushes a frame as soon as we connect). Skip everything that is not
/// the reply instead of parsing only the first frame — that used to make
/// `zeg ls` report every live session as "detached".
fn querySessionStatus(allocator: std.mem.Allocator, socket_path: []const u8) ?SessionStatus {
    const pa = std.heap.page_allocator;
    const fd = C.socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return null;
    defer _ = C.close(fd);

    var addr = SockAddrUnix{};
    if (socket_path.len >= addr.sun_path.len) return null;
    @memcpy(addr.sun_path[0..socket_path.len], socket_path);
    if (C.connect(fd, &addr, SOCKADDR_UN_LEN) < 0) return null;

    const msg = utils.ipc.framing.encodeClientToServerMsg(pa, .{ .conn_status = {} }) catch return null;
    defer pa.free(msg);
    var sent: usize = 0;
    while (sent < msg.len) {
        const n = C.write(fd, msg.ptr + sent, msg.len - sent);
        if (n <= 0) return null;
        sent += @intCast(n);
    }

    var waited_ms: i64 = 0;
    while (waited_ms < 500) {
        var pfd = [_]PollFd{.{ .fd = fd, .events = POLLIN, .revents = 0 }};
        const ready = C.poll(&pfd, 1, @intCast(500 - waited_ms));
        if (ready <= 0) return null;
        waited_ms += 100;

        var header: [4]u8 = undefined;
        var hgot: usize = 0;
        while (hgot < 4) {
            const n = C.read(fd, header[hgot..].ptr, 4 - hgot);
            if (n <= 0) return null;
            hgot += @intCast(n);
        }
        const total_len = std.mem.readInt(u32, &header, .little);
        if (total_len < 4 or total_len > 1024 * 1024) return null;
        const body = pa.alloc(u8, total_len - 4) catch return null;
        defer pa.free(body);
        var bgot: usize = 0;
        while (bgot < body.len) {
            const n = C.read(fd, body.ptr + bgot, body.len - bgot);
            if (n <= 0) return null;
            bgot += @intCast(n);
        }

        const parsed = std.json.parseFromSlice(utils.ipc.ServerToClientMsg, pa, body, .{}) catch continue;
        defer parsed.deinit();
        switch (parsed.value) {
            .conn_status => |st| return .{
                .client_count = st.client_count,
                .title = if (st.title.len > 0) (allocator.dupe(u8, st.title) catch return null) else "",
            },
            // Renders (and anything else the server streams) are not the reply.
            else => {},
        }
    }
    return null;
}

test "zeg cli querySessionStatus 跳过 render 帧取到 conn_status" {
    // A live, attached session pushes a render frame to every new connection, so
    // the `conn_status` reply arrives behind it. Parsing only the first frame
    // made `zeg ls` label every live session "detached".
    const aa = std.testing.allocator;
    var path_buf: [108]u8 = @splat(0);
    const path_len = (try std.fmt.bufPrint(path_buf[0 .. path_buf.len - 1], "/tmp/zeg-status-{d}.sock", .{C.getpid()})).len;
    const path: [:0]const u8 = path_buf[0..path_len :0];
    _ = C.unlink(path.ptr);

    const listen_fd = C.socket(AF_UNIX, SOCK_STREAM, 0);
    try std.testing.expect(listen_fd >= 0);
    defer _ = C.close(listen_fd);
    var addr = SockAddrUnix{};
    @memcpy(addr.sun_path[0..path.len], path);
    try std.testing.expect(C.bind(listen_fd, &addr, SOCKADDR_UN_LEN) == 0);
    defer _ = C.unlink(path.ptr);
    try std.testing.expect(C.listen(listen_fd, 1) == 0);

    const Fake = struct {
        fn readAll(fd: i32, buf: []u8) bool {
            var got: usize = 0;
            while (got < buf.len) {
                const n = C.read(fd, buf.ptr + got, buf.len - got);
                if (n <= 0) return false;
                got += @intCast(n);
            }
            return true;
        }

        fn writeFrame(fd: i32, body: []const u8) void {
            var hdr: [4]u8 = undefined;
            std.mem.writeInt(u32, &hdr, @intCast(4 + body.len), .little);
            _ = C.write(fd, &hdr, hdr.len);
            _ = C.write(fd, body.ptr, body.len);
        }

        fn run(lfd: i32) void {
            const conn = C.accept(lfd, null, null);
            if (conn < 0) return;
            defer _ = C.close(conn);
            // Drain the request (header + body), then answer like the server.
            var hdr: [4]u8 = undefined;
            if (!readAll(conn, &hdr)) return;
            const len = std.mem.readInt(u32, &hdr, .little);
            const req = std.heap.page_allocator.alloc(u8, len - 4) catch return;
            defer std.heap.page_allocator.free(req);
            if (!readAll(conn, req)) return;
            // A live session pushes a render frame to every new connection;
            // the real server sends it as a binary frame now. It must be
            // skipped (not JSON-parsed) before the conn_status reply.
            var render_body: [6]u8 = undefined;
            render_body[0] = utils.ipc.framing.render_frame_tag;
            std.mem.writeInt(u16, render_body[1..3], 0, .little); // cols
            std.mem.writeInt(u16, render_body[3..5], 0, .little); // rows
            render_body[5] = 'x';
            writeFrame(conn, &render_body);
            writeFrame(conn, "{\"conn_status\":{\"client_count\":3,\"title\":\"dev\"}}");
        }
    };

    const server = try std.Thread.spawn(.{}, Fake.run, .{listen_fd});
    defer server.join();

    const status = querySessionStatus(aa, path) orelse return error.TestUnexpectedResult;
    defer status.deinit(aa);
    try std.testing.expectEqual(@as(u32, 3), status.client_count);
    try std.testing.expectEqualStrings("dev", status.title);
}

/// A live (running) session discovered by a bare `zeg`. Resurrectable
/// (EXITED) sessions have no live socket and are therefore never included.
const LiveSession = struct {
    name: []const u8,
    socket_path: []const u8,
    /// Cosmetic session title (display name), empty when unset.
    title: []const u8 = "",
    /// Number of clients already attached (0 = idle/detached).
    client_count: u32,
    /// Epoch seconds of the session's last activity: the mtime of its saved
    /// `session.json` (written when the last client exits/detaches), falling
    /// back to the socket's creation time for sessions never saved yet.
    last_seconds: i64 = 0,
    /// True when `last_seconds` comes from a saved `session.json` (a real last
    /// exit) rather than the socket creation time.
    saved: bool = false,
};

/// What a bare `zeg` should do for the sessions it found.
const BareAction = enum {
    /// No live session: create one.
    new,
    /// One or more live sessions: list them all and let the user choose.
    pick,
};

/// Decide what a bare `zeg` should do:
///   * no live sessions → create a new one;
///   * one or more live sessions (attached or detached) → always show the
///     picker, so the user sees everything that is already running instead of
///     being silently bound to (or missing) an existing session.
fn decideBareAction(sessions: []const LiveSession) BareAction {
    return if (sessions.len == 0) .new else .pick;
}

/// Scan the per-user socket directory for live sessions, asking each server
/// how many clients it already has. Since the directory is per-user (and
/// sockets are owner-only), only this user's sessions are visible. Stale
/// sockets are skipped; EXITED/resurrectable sessions live under the data dir
/// and are naturally excluded.
fn listLiveSessions(allocator: std.mem.Allocator) ![]LiveSession {
    var result: std.ArrayList(LiveSession) = .empty;
    errdefer {
        for (result.items) |s| {
            allocator.free(s.name);
            allocator.free(s.socket_path);
            if (s.title.len > 0) allocator.free(s.title);
        }
        result.deinit(allocator);
    }

    const z_dir = try allocator.dupeSentinel(u8, socket_dir, 0);
    defer allocator.free(z_dir);
    const dir = std.c.opendir(z_dir.ptr) orelse return try result.toOwnedSlice(allocator);
    defer _ = std.c.closedir(dir);

    // Saved sessions live under the data dir; their `session.json` mtime is
    // the last time the session exited/was detached.
    const session_dir = utils.sessions.getSessionDir(allocator) catch null;
    defer if (session_dir) |d| allocator.free(d);

    while (std.c.readdir(dir)) |entry| {
        const name_ptr: [*:0]const u8 = @ptrCast(&entry.name);
        const entry_name = std.mem.sliceTo(name_ptr, 0);
        if (!std.mem.endsWith(u8, entry_name, ".sock")) continue;
        const base = entry_name[0 .. entry_name.len - ".sock".len];
        if (base.len == 0) continue;

        const socket_path = try std.fmt.allocPrint(allocator, "{s}{s}", .{ socket_dir, entry_name });
        errdefer allocator.free(socket_path);
        // A null answer means the socket is stale (server gone) — skip it.
        const status = querySessionStatus(allocator, socket_path) orelse {
            allocator.free(socket_path);
            continue;
        };
        const count = status.client_count;

        // Order by the last time the session was saved (i.e. its last client
        // exit/detach). Fall back to the socket mtime for a session that has
        // never been saved yet.
        var last_seconds: i64 = utils.sessions.fileMtimeSeconds(socket_path) orelse 0;
        var saved = false;
        if (session_dir) |d| {
            const json_path = std.fmt.allocPrint(allocator, "{s}/{s}/session.json", .{ d, base }) catch null;
            if (json_path) |jp| {
                defer allocator.free(jp);
                if (utils.sessions.fileMtimeSeconds(jp)) |m| {
                    last_seconds = m;
                    saved = true;
                }
            }
        }

        const name_dup = try allocator.dupe(u8, base);
        errdefer allocator.free(name_dup);
        try result.append(allocator, .{
            .name = name_dup,
            .socket_path = socket_path,
            .title = status.title,
            .client_count = count,
            .last_seconds = last_seconds,
            .saved = saved,
        });
    }

    // Most recent last-exit/activity first; ties break on name for stability.
    std.mem.sortUnstable(LiveSession, result.items, {}, liveSessionNewerFirst);

    return try result.toOwnedSlice(allocator);
}

/// Session ordering for the bare-`zeg` picker: most recent last-exit/activity
/// first, with the name ascending as a deterministic tie-breaker.
fn liveSessionNewerFirst(_: void, a: LiveSession, b: LiveSession) bool {
    if (a.last_seconds != b.last_seconds) return a.last_seconds > b.last_seconds;
    return std.mem.lessThan(u8, a.name, b.name);
}

// ---------------------------------------------------------------------------
// Interactive session picker (bare `zeg` / `zeg attach` with no name)
// ---------------------------------------------------------------------------

/// Keys understood by the session picker.
const PickerKey = union(enum) {
    up,
    down,
    enter,
    /// `n`: the trailing `[n] New session` entry, selected immediately.
    new_session,
    /// A digit: jump the highlight to that session index (Enter confirms).
    digit: u8,
    /// Esc / Ctrl+C: leave the picker without touching any session.
    cancel,
    /// Anything else (including unknown escape sequences) is ignored.
    unknown,
};

/// Minimal raw-mode handle for the picker: no line buffering, no echo and no
/// signal generation (we handle Ctrl+C ourselves so the terminal settings are
/// always restored). Output processing stays untouched, so `\n` still works.
const PickerTty = struct {
    orig: Termios = undefined,
    raw: bool = false,

    fn enter() PickerTty {
        var raw: Termios = undefined;
        if (C.tcgetattr(0, &raw) < 0) return .{};
        const orig = raw;
        raw.c_lflag &= ~@as(@TypeOf(raw.c_lflag), @intCast(PICKER_LFLAG_MASK));
        raw.c_iflag &= ~@as(@TypeOf(raw.c_iflag), @intCast(PICKER_IFLAG_MASK)); // keep CR distinct; Ctrl+S must not freeze
        raw.c_cc[@backingInt(std.posix.V.MIN)] = 1;
        raw.c_cc[@backingInt(std.posix.V.TIME)] = 0;
        if (C.tcsetattr(0, 0, &raw) < 0) return .{}; // TCSANOW
        return .{ .orig = orig, .raw = true };
    }

    fn leave(self: *PickerTty) void {
        if (!self.raw) return;
        self.raw = false;
        _ = C.tcsetattr(0, 0, &self.orig); // TCSANOW
    }
};

/// Read up to `buf.len` bytes, waiting at most `timeout_ms` for the first one.
fn readWithTimeout(buf: []u8, timeout_ms: i32) ?usize {
    var pfd = [_]PollFd{.{ .fd = 0, .events = POLLIN, .revents = 0 }};
    if (C.poll(&pfd, 1, timeout_ms) <= 0) return null;
    const n = C.read(0, buf.ptr, buf.len);
    if (n <= 0) return null;
    return @intCast(n);
}

/// Result of reading an ESC-prefixed key sequence.
const EscapeKey = union(enum) {
    up,
    down,
    /// Left/Right/Home/End and other sequences the pickers do not use.
    other,
    /// A lone Esc (or a truncated/invalid sequence).
    cancel,
};

/// Read the rest of an ESC-prefixed sequence. Arrow keys arrive as
/// `ESC [ A/B` (CSI) or `ESC O A/B` (SS3); a lone `ESC` cancels.
fn readEscapeKey() EscapeKey {
    // Distinguish a lone Esc from an escape sequence: arrow keys arrive in
    // one burst, so a 40ms gap means "just Esc".
    var prefix: [1]u8 = undefined;
    const got = readWithTimeout(&prefix, 40) orelse return .cancel;
    if (got != 1 or (prefix[0] != '[' and prefix[0] != 'O')) return .cancel;
    // Consume the rest of the sequence (parameters such as `1;2` for modified
    // arrows) up to its final byte, so leftover digits are never mistaken for
    // session indices.
    var final: u8 = 0;
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        var cb: [1]u8 = undefined;
        if (readWithTimeout(&cb, 40) != 1) return .cancel;
        if (cb[0] >= 0x40 and cb[0] <= 0x7e) {
            final = cb[0];
            break;
        }
    }
    return switch (final) {
        'A' => .up,
        'B' => .down,
        else => .other,
    };
}

/// Read one key chord for the attach picker.
fn readPickerKey() PickerKey {
    var b: [1]u8 = undefined;
    const n = C.read(0, &b, 1);
    if (n <= 0) return .cancel;

    switch (b[0]) {
        '\r', '\n' => return .enter,
        0x03 => return .cancel, // Ctrl+C (ISIG is off)
        0x1b => return switch (readEscapeKey()) {
            .up => .up,
            .down => .down,
            .other => .unknown,
            .cancel => .cancel,
        },
        'k' => return .up,
        'j' => return .down,
        'n', 'N' => return .new_session,
        '0'...'9' => return .{ .digit = b[0] - '0' },
        else => return .unknown,
    }
}

const SessionActionKind = enum { kill, delete };

/// The key that confirms this picker: `k` for kill, `d` for delete.
fn actionKey(kind: SessionActionKind) u8 {
    return switch (kind) {
        .kill => 'k',
        .delete => 'd',
    };
}

/// Keys understood by the delete/kill picker. Arrow keys move the focus;
/// the command's own key (`d` for delete, `k` for kill) confirms.
const ActionPickerKey = union(enum) {
    up,
    down,
    confirm,
    enter,
    cancel,
    unknown,
};

/// Read one key chord for the delete/kill picker.
fn readActionPickerKey(kind: SessionActionKind) ActionPickerKey {
    var b: [1]u8 = undefined;
    const n = C.read(0, &b, 1);
    if (n <= 0) return .cancel;

    switch (b[0]) {
        '\r', '\n' => return .enter,
        0x03 => return .cancel, // Ctrl+C (ISIG is off)
        0x1b => return switch (readEscapeKey()) {
            .up => .up,
            .down => .down,
            .other => .unknown,
            .cancel => .cancel,
        },
        else => {
            if (b[0] == actionKey(kind) or b[0] == std.ascii.toUpper(actionKey(kind))) return .confirm;
            return .unknown;
        },
    }
}

/// Display label for a live session: `name`, or `name: title` when the session
/// has a cosmetic title. The name is always the id (socket file) and never
/// changes when the title is edited.
fn sessionLabel(s: LiveSession) []const u8 {
    if (s.title.len == 0) return s.name;
    return std.fmt.allocPrint(std.heap.page_allocator, "{s}: {s}", .{ s.name, s.title }) catch s.name;
}

/// Free the label allocated by `sessionLabel` (no-op for the `name` fallback).
fn freeSessionLabel(s: LiveSession, label: []const u8) void {
    if (s.title.len == 0 or label.ptr == s.name.ptr) return;
    std.heap.page_allocator.free(label);
}

/// Move the picker highlight by one entry, wrapping around.
fn movePickerSelection(selected: usize, count: usize, down: bool) usize {
    if (count == 0) return 0;
    if (down) return (selected + 1) % count;
    return if (selected == 0) count - 1 else selected - 1;
}

/// Draw the picker block: one line per live session, the trailing `[n] New
/// session` and `Esc: cancel` entries, then the key hint. When `redraw` is set
/// the cursor is moved back over the previously drawn block first, so the list
/// updates in place.
fn printPickerList(sessions: []const LiveSession, selected: usize, now: i64, redraw: bool) void {
    const rows = sessions.len + 2;
    if (redraw) stdoutPrint("\x1b[{d}A", .{rows + 1});

    for (sessions, 0..) |s, i| {
        const is_selected = i == selected;
        const state: []const u8 = if (s.client_count == 0) "detached" else "attached";
        var age_buf: [32]u8 = undefined;
        const age: u64 = if (s.last_seconds > 0 and now > s.last_seconds)
            @intCast(now - s.last_seconds)
        else
            0;
        const age_str = formatDuration(age, &age_buf);
        const when: []const u8 = if (s.saved) "last exit" else "created";
        const label = sessionLabel(s);
        defer freeSessionLabel(s, label);
        stdoutPrint("\r\x1b[0K{s}{s}[{d}] {s} ({s}, {s} {s} ago){s}\n", .{
            if (is_selected) "> " else "  ",
            if (is_selected) "\x1b[7m" else "",
            i,
            label,
            state,
            when,
            age_str,
            if (is_selected) "\x1b[0m" else "",
        });
    }

    // Trailing "new session" entry: typed as `n`.
    const new_selected = selected == sessions.len;
    stdoutPrint("\r\x1b[0K{s}{s}[n] New session{s}\n", .{
        if (new_selected) "> " else "  ",
        if (new_selected) "\x1b[7m" else "",
        if (new_selected) "\x1b[0m" else "",
    });

    // Trailing cancel entry: Esc always cancels; Enter cancels when focused.
    const cancel_selected = selected == sessions.len + 1;
    stdoutPrint("\r\x1b[0K{s}{s}Esc: cancel{s}\n", .{
        if (cancel_selected) "> " else "  ",
        if (cancel_selected) "\x1b[7m" else "",
        if (cancel_selected) "\x1b[0m" else "",
    });

    // Key hint (also part of the redrawn block).
    stdoutPrint("\r\x1b[0K\x1b[2m(\xe2\x86\x91/\xe2\x86\x93 or j/k: move   Enter: attach   n: new session)\x1b[0m\n", .{});
}

/// Show the interactive session picker and return the chosen session index,
/// or null for "new session". Up/Down (or j/k) move the highlight, Enter
/// attaches, `n` creates a new session, digits jump to an entry, Esc/Ctrl+C
/// cancel the whole command. Only called on a tty: piped use never prompts.
fn promptLiveSessionChoice(sessions: []const LiveSession) ?usize {
    if (sessions.len == 0) return null;
    if (C.isatty(0) == 0 or C.isatty(1) == 0) return null;

    const now = C.time(null);
    const count = sessions.len + 2; // sessions + "[n] New session" + "Esc: cancel"
    var selected: usize = 0; // default: most recent session

    stdoutPrint("\nRunning zeg sessions (most recent first):\n", .{});

    var tty = PickerTty.enter();
    defer tty.leave();

    printPickerList(sessions, selected, now, false);

    while (true) {
        switch (readPickerKey()) {
            .up => {
                selected = movePickerSelection(selected, count, false);
                printPickerList(sessions, selected, now, true);
            },
            .down => {
                selected = movePickerSelection(selected, count, true);
                printPickerList(sessions, selected, now, true);
            },
            .enter => {
                if (selected == sessions.len + 1) {
                    // Focused `Esc: cancel` row: Enter exits the picker.
                    tty.leave();
                    stdoutPrint("\n", .{});
                    std.process.exit(0);
                }
                tty.leave();
                stdoutPrint("\n", .{});
                return if (selected < sessions.len) selected else null;
            },
            .new_session => {
                tty.leave();
                stdoutPrint("\n", .{});
                return null;
            },
            .digit => |d| {
                if (d < sessions.len) {
                    selected = d;
                    printPickerList(sessions, selected, now, true);
                }
            },
            .cancel => {
                // `std.process.exit` skips defers, so restore the tty first.
                tty.leave();
                stdoutPrint("\n", .{});
                std.process.exit(0);
            },
            .unknown => {},
        }
    }
}

// ---------------------------------------------------------------------------
// Interactive delete/kill picker (`zeg d` / `zeg k` without a name)
// ---------------------------------------------------------------------------

/// One row in the delete/kill picker. Unlike the attach picker there is no
/// trailing "new session" entry: confirming always acts on a session.
const ActionSession = struct {
    name: []const u8,
    title: []const u8 = "",
    client_count: u32 = 0,
    age_seconds: u64 = 0,
    is_dead: bool = false,
};

fn freeActionSessions(allocator: std.mem.Allocator, sessions: *std.ArrayList(ActionSession)) void {
    for (sessions.items) |s| {
        allocator.free(s.name);
        if (s.title.len > 0) allocator.free(s.title);
    }
    sessions.deinit(allocator);
}

/// Most recent activity first; live sessions before EXITED ones, then name for
/// a deterministic tie-break.
fn actionSessionNewerFirst(_: void, a: ActionSession, b: ActionSession) bool {
    if (a.is_dead != b.is_dead) return !a.is_dead;
    if (a.age_seconds != b.age_seconds) return a.age_seconds < b.age_seconds;
    return std.mem.lessThan(u8, a.name, b.name);
}

/// Collect the sessions the delete/kill picker should show. `kill` lists only
/// running sessions; `delete` also includes EXITED sessions with saved data.
fn listActionSessions(allocator: std.mem.Allocator, include_dead: bool) !std.ArrayList(ActionSession) {
    var result: std.ArrayList(ActionSession) = .empty;
    errdefer freeActionSessions(allocator, &result);

    var entries = try utils.sessions.listSessions(allocator);
    defer {
        for (entries.items) |e| allocator.free(e.name);
        entries.deinit(allocator);
    }

    for (entries.items) |e| {
        if (!include_dead and e.is_dead) continue;

        var title: []const u8 = "";
        var client_count: u32 = 0;
        if (!e.is_dead) {
            var sock_buf: [256]u8 = undefined;
            const sock: ?[]const u8 = std.fmt.bufPrint(&sock_buf, "{s}{s}.sock", .{ socket_dir, e.name }) catch null;
            if (sock) |sp| {
                if (querySessionStatus(allocator, sp)) |status| {
                    defer status.deinit(allocator);
                    client_count = status.client_count;
                    if (status.title.len > 0) {
                        title = try allocator.dupe(u8, status.title);
                    }
                }
            }
        }
        errdefer if (title.len > 0) allocator.free(title);

        const name = try allocator.dupe(u8, e.name);
        errdefer allocator.free(name);
        try result.append(allocator, .{
            .name = name,
            .title = title,
            .client_count = client_count,
            .age_seconds = e.age_seconds,
            .is_dead = e.is_dead,
        });
    }

    std.mem.sortUnstable(ActionSession, result.items, {}, actionSessionNewerFirst);
    return result;
}

fn actionSessionLabel(s: ActionSession) []const u8 {
    if (s.title.len == 0) return s.name;
    return std.fmt.allocPrint(std.heap.page_allocator, "{s}: {s}", .{ s.name, s.title }) catch s.name;
}

fn freeActionSessionLabel(s: ActionSession, label: []const u8) void {
    if (s.title.len == 0 or label.ptr == s.name.ptr) return;
    std.heap.page_allocator.free(label);
}

fn actionVerb(kind: SessionActionKind) []const u8 {
    return switch (kind) {
        .kill => "kill",
        .delete => "delete",
    };
}

/// Draw the delete/kill picker block. `redraw_from` is the number of rows in
/// the previous block (null for the first draw); it lets the cursor return to
/// the top even when the list shrank after an action.
fn printActionPickerList(
    kind: SessionActionKind,
    sessions: []const ActionSession,
    selected: usize,
    redraw_from: ?usize,
) void {
    // Sessions + the trailing `Esc: cancel` row + the hint row.
    if (redraw_from) |count| stdoutPrint("\x1b[{d}A", .{count + 2});

    for (sessions, 0..) |s, i| {
        const is_selected = i == selected;
        const state: []const u8 = if (s.is_dead)
            "EXITED"
        else if (s.client_count == 0)
            "detached"
        else
            "attached";
        var age_buf: [32]u8 = undefined;
        const age_str = formatDuration(s.age_seconds, &age_buf);
        const label = actionSessionLabel(s);
        defer freeActionSessionLabel(s, label);
        stdoutPrint("\r\x1b[0K{s}{s}{s} ({s}, {s} ago){s}\n", .{
            if (is_selected) "> " else "  ",
            if (is_selected) "\x1b[7m" else "",
            label,
            state,
            age_str,
            if (is_selected) "\x1b[0m" else "",
        });
    }

    const cancel_selected = selected == sessions.len;
    stdoutPrint("\r\x1b[0K{s}{s}Esc: cancel{s}\n", .{
        if (cancel_selected) "> " else "  ",
        if (cancel_selected) "\x1b[7m" else "",
        if (cancel_selected) "\x1b[0m" else "",
    });
    stdoutPrint("\r\x1b[0K\x1b[2m(\xe2\x86\x91/\xe2\x86\x93: move   {c}: {s})\x1b[0m\n\x1b[J", .{ actionKey(kind), actionVerb(kind) });
}

/// Kill or delete the named session without writing to stdout (the picker owns
/// the screen and redraws it after the action).
fn runSessionAction(kind: SessionActionKind, name: []const u8) void {
    var sock_buf: [256]u8 = undefined;
    const socket = std.fmt.bufPrint(&sock_buf, "{s}{s}.sock", .{ socket_dir, name }) catch return;
    switch (kind) {
        .kill => {
            _ = sendNamedKillSession(socket, name, false);
        },
        .delete => {
            // Wait for the server to finish saving its state before removing
            // the session directory, otherwise the exit snapshot would be
            // written back after the delete.
            if (canConnectToServer(socket)) _ = killOneServer(socket);
            utils.sessions.removeSessionData(name);
        },
    }
}

/// Interactive `zeg k` / `zeg d` without a session name. Returns after Esc, a
/// non-tty stdin/stdout, or when the last row has been acted on.
fn promptSessionAction(allocator: std.mem.Allocator, kind: SessionActionKind) void {
    var sessions = listActionSessions(allocator, kind == .delete) catch |err| {
        std.debug.print("zeg: could not list sessions: {s}\n", .{@errorName(err)});
        return;
    };
    defer freeActionSessions(allocator, &sessions);

    if (sessions.items.len == 0) {
        stdoutPrint("{s}\n", .{if (kind == .kill) "No running sessions found." else "No sessions found."});
        return;
    }

    // Piped use cannot move a focus. Print the names so scripts can still
    // discover them, and require an explicit name for the action.
    if (C.isatty(0) == 0 or C.isatty(1) == 0) {
        for (sessions.items) |s| stdoutPrint("{s}\n", .{s.name});
        std.debug.print("zeg: interactive selection requires a terminal; pass a session name.\n", .{});
        return;
    }

    var selected: usize = 0;
    stdoutPrint("\n{s} (most recent first):\n", .{if (kind == .kill) "Running zeg sessions" else "zeg sessions"});

    var tty = PickerTty.enter();
    defer tty.leave();

    printActionPickerList(kind, sessions.items, selected, null);

    while (sessions.items.len > 0) {
        switch (readActionPickerKey(kind)) {
            .up => {
                selected = movePickerSelection(selected, sessions.items.len + 1, false);
                printActionPickerList(kind, sessions.items, selected, sessions.items.len);
            },
            .down => {
                selected = movePickerSelection(selected, sessions.items.len + 1, true);
                printActionPickerList(kind, sessions.items, selected, sessions.items.len);
            },
            .enter => {
                if (selected == sessions.items.len) {
                    // The trailing `Esc: cancel` row: Enter cancels.
                    tty.leave();
                    stdoutPrint("\n", .{});
                    return;
                }
            },
            .confirm => {
                if (selected == sessions.items.len) {
                    // The trailing `Esc: cancel` row: activating it cancels.
                    tty.leave();
                    stdoutPrint("\n", .{});
                    return;
                }

                const victim = sessions.items[selected];
                const previous_count = sessions.items.len;
                runSessionAction(kind, victim.name);

                allocator.free(victim.name);
                if (victim.title.len > 0) allocator.free(victim.title);
                _ = sessions.orderedRemove(selected);

                if (sessions.items.len == 0) {
                    // Clear the old block before leaving, so the acted-on row
                    // does not linger on screen.
                    stdoutPrint("\x1b[{d}A\x1b[J", .{previous_count + 2});
                    break;
                }
                // `selected` is now either another session or the cancel row
                // (index == new length), so no clamp is needed.
                printActionPickerList(kind, sessions.items, selected, previous_count);
            },
            .cancel => {
                tty.leave();
                stdoutPrint("\n", .{});
                return;
            },
            .unknown => {},
        }
    }

    tty.leave();
    stdoutPrint("\n", .{});
}

/// Decide the socket a bare `zeg` (no session name, default socket) should use.
/// Returns the socket path to attach to (written into `buf`), or null when a
/// new session should be created.
fn chooseBareSession(allocator: std.mem.Allocator, buf: []u8) ?[]const u8 {
    const sessions = listLiveSessions(allocator) catch return null;
    defer {
        for (sessions) |s| {
            allocator.free(s.name);
            allocator.free(s.socket_path);
            if (s.title.len > 0) allocator.free(s.title);
        }
        allocator.free(sessions);
    }

    switch (decideBareAction(sessions)) {
        .new => return null,
        .pick => {
            // Headless (piped) use cannot prompt: keep the deterministic
            // fallback — reuse the first detached session, else start a new
            // one — instead of blocking on stdin.
            if (C.isatty(0) == 0 or C.isatty(1) == 0) {
                for (sessions) |s| {
                    if (s.client_count == 0) {
                        return std.fmt.bufPrint(buf, "{s}", .{s.socket_path}) catch null;
                    }
                }
                return null;
            }
            const choice = promptLiveSessionChoice(sessions) orelse return null;
            return std.fmt.bufPrint(buf, "{s}", .{sessions[choice].socket_path}) catch null;
        },
    }
}

/// Kill a single server listening on the given socket via IPC message,
/// falling back to SIGTERM → SIGKILL with short timeouts.
/// Returns true if a server was actually killed, false if the socket was stale.
fn killOneServer(socket_path: []const u8) bool {
    const fd = C.socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return false;
    defer _ = C.close(fd);

    var addr = SockAddrUnix{};
    if (socket_path.len >= addr.sun_path.len) return false;
    @memcpy(addr.sun_path[0..socket_path.len], socket_path);
    if (socket_path.len < addr.sun_path.len - 1) {
        addr.sun_path[socket_path.len] = 0;
    }

    if (C.connect(fd, &addr, SOCKADDR_UN_LEN) < 0) {
        _ = C.unlink(@ptrCast(socket_path.ptr));
        return false;
    }

    // Get the server's PID from the socket
    const pid = blk: {
        if (builtin.os.tag == .linux) {
            const Ucred = extern struct { pid: i32, uid: u32, gid: u32 };
            var cred = Ucred{ .pid = 0, .uid = 0, .gid = 0 };
            var cred_len: u32 = @sizeOf(Ucred);
            if (C.getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &cred, &cred_len) < 0) break :blk @as(i32, -1);
            break :blk cred.pid;
        } else {
            var pid_val: i32 = 0;
            var pid_len: u32 = @sizeOf(i32);
            if (C.getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid_val, &pid_len) < 0) break :blk @as(i32, -1);
            break :blk pid_val;
        }
    };

    // Send kill_session IPC message
    if (utils.ipc.framing.encodeClientToServerMsg(
        std.heap.c_allocator,
        utils.ipc.ClientToServerMsg{ .kill_session = .{} },
    )) |msg| {
        defer std.heap.c_allocator.free(msg);
        _ = C.write(fd, msg.ptr, msg.len);
    } else |_| {}

    // Short poll for graceful shutdown (500ms)
    var stopped = false;
    if (pid > 0) {
        var waited_ms: usize = 0;
        while (waited_ms < 500) : (waited_ms += 50) {
            _ = C.usleep(50000);
            if (C.kill(pid, 0) < 0) {
                stopped = true;
                break;
            }
        }
    }

    if (stopped) {
        _ = C.unlink(@ptrCast(socket_path.ptr));
        return true;
    }

    // SIGTERM fallback (500ms)
    if (pid > 0) {
        _ = C.kill(pid, SIGTERM);
        var waited_ms: usize = 0;
        while (waited_ms < 500) : (waited_ms += 50) {
            _ = C.usleep(50000);
            if (C.kill(pid, 0) < 0) {
                stopped = true;
                break;
            }
        }
    }

    if (!stopped and pid > 0) {
        _ = C.kill(pid, SIGKILL);
        var kwait: usize = 0;
        while (kwait < 500) : (kwait += 50) {
            _ = C.usleep(50000);
            if (C.kill(pid, 0) < 0) break;
        }
    }

    _ = C.unlink(@ptrCast(socket_path.ptr));
    return true;
}

/// Connect to the server and send a kill_session IPC message for a named session.
/// The server removes the session from its session map; the server stays running
/// if other sessions exist. Returns false when the socket cannot be reached.
/// `report_errors` is false for the interactive picker, which owns the screen.
fn sendNamedKillSession(socket_path: []const u8, session_name: []const u8, report_errors: bool) bool {
    const fd = C.socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return false;
    defer _ = C.close(fd);

    var addr = SockAddrUnix{};
    if (socket_path.len >= addr.sun_path.len) return false;
    @memcpy(addr.sun_path[0..socket_path.len], socket_path);
    if (socket_path.len < addr.sun_path.len - 1) {
        addr.sun_path[socket_path.len] = 0;
    }

    if (C.connect(fd, &addr, SOCKADDR_UN_LEN) < 0) {
        if (report_errors) std.debug.print("zeg: could not connect to server.\n", .{});
        return false;
    }

    const name_copy = std.heap.c_allocator.dupe(u8, session_name) catch return false;
    defer std.heap.c_allocator.free(name_copy);

    if (utils.ipc.framing.encodeClientToServerMsg(
        std.heap.c_allocator,
        utils.ipc.ClientToServerMsg{ .kill_session = .{ .name = name_copy } },
    )) |msg| {
        defer std.heap.c_allocator.free(msg);
        _ = C.write(fd, msg.ptr, msg.len);
    } else |_| return false;
    return true;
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

/// Spawn the server as a background process (matching Zeg's spawn_server).
/// Uses fork+exec to start the server in a child process. The server daemonizes
/// internally (double-fork), so this function returns after the intermediate
/// child exits.
fn spawnServer(allocator: std.mem.Allocator, exe_name: []const u8, socket_path: []const u8, opts: CliOptions) !void {
    // Arguments are built in a local arena: execvp replaces the process image,
    // so the parent only needs them alive until waitpid returns.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var argv: std.ArrayList(?[*:0]const u8) = .empty;

    // Pass flags BEFORE the `server` subcommand so parseArgs treats them as
    // globals. Forward every path option the user gave, otherwise a
    // client-spawned server would silently ignore `--config-dir` et al.
    try argv.append(a, (try a.dupeSentinel(u8, exe_name, 0)).ptr);
    try argv.append(a, (try a.dupeSentinel(u8, "--socket", 0)).ptr);
    try argv.append(a, (try a.dupeSentinel(u8, socket_path, 0)).ptr);
    if (opts.config_dir) |d| {
        try argv.append(a, (try a.dupeSentinel(u8, "--config-dir", 0)).ptr);
        try argv.append(a, (try a.dupeSentinel(u8, d, 0)).ptr);
    }
    if (opts.config) |c| {
        try argv.append(a, (try a.dupeSentinel(u8, "--config", 0)).ptr);
        try argv.append(a, (try a.dupeSentinel(u8, c, 0)).ptr);
    }
    if (opts.data_dir) |d| {
        try argv.append(a, (try a.dupeSentinel(u8, "--data-dir", 0)).ptr);
        try argv.append(a, (try a.dupeSentinel(u8, d, 0)).ptr);
    }
    if (opts.clean) try argv.append(a, (try a.dupeSentinel(u8, "--clean", 0)).ptr);
    if (opts.layout_preset orelse opts.layout_path) |lp| {
        try argv.append(a, (try a.dupeSentinel(u8, "--layout", 0)).ptr);
        try argv.append(a, (try a.dupeSentinel(u8, lp, 0)).ptr);
    }
    if (opts.debug) try argv.append(a, (try a.dupeSentinel(u8, "--debug", 0)).ptr);
    try argv.append(a, (try a.dupeSentinel(u8, "server", 0)).ptr);
    try argv.append(a, null);

    const pid = C.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        // Child: exec the server
        _ = C.execvp(argv.items[0].?, @ptrCast(argv.items.ptr));
        // execvp only returns on error
        C._exit(1);
    }
    // Parent: wait for the intermediate child to exit (server daemonizes)
    var status: i32 = 0;
    _ = C.waitpid(pid, &status, 0);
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

/// Daemonize the current process (double-fork + setsid).
/// After returning, the process is fully detached from the terminal.
fn daemonize() void {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return;

    const first_fork = C.fork();
    if (first_fork > 0) {
        // Parent: exit so the spawner's wait() returns
        C._exit(0);
    }
    if (first_fork < 0) return;

    // Child: create new session, detach from controlling terminal
    _ = C.setsid();

    // Second fork: the intermediate child exits, grandchild is fully detached
    const second_fork = C.fork();
    if (second_fork > 0) {
        C._exit(0);
    }
    if (second_fork < 0) return;

    // Grandchild: stdin/stdout -> /dev/null; stderr -> per-session log file so
    // panics and uncaught errors from the daemon are not lost.
    const O_RDWR = 2;
    const devnull = C.open("/dev/null", O_RDWR, 0);
    if (devnull >= 0) {
        _ = C.dup2(devnull, 0);
        _ = C.dup2(devnull, 1);
    }
    const errfd = utils.logging.openStderrLog();
    if (errfd >= 0) {
        _ = C.dup2(errfd, 2);
        if (errfd > 2) _ = C.close(errfd);
    } else if (devnull >= 0) {
        _ = C.dup2(devnull, 2);
    }
    if (devnull > 2) _ = C.close(devnull);

    // Change to root to avoid holding mounted filesystems
    _ = C.chdir("/");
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
        opts.socket_path = std.fmt.bufPrint(socket_buf, "{s}{s}.sock", .{ socket_dir, name }) catch opts.socket_path;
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
    opts.socket_path = std.fmt.bufPrint(socket_buf, "{s}{s}.sock", .{ socket_dir, name }) catch {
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
    socket_dir = utils.sessions.getSocketDir(std.heap.c_allocator) catch "/tmp/zeg/";

    // Resolve the effective socket when `--socket` was not given: the
    // session-specific socket for `-s/--session NAME`, else the per-user
    // default socket (used by CLI commands).
    var default_socket_buf: [256]u8 = undefined;
    var session_socket_buf: [256]u8 = undefined;
    if (!opts.socket_explicit) {
        if (opts.session_name) |sname| {
            opts.socket_path = std.fmt.bufPrint(&session_socket_buf, "{s}{s}.sock", .{ socket_dir, sname }) catch DEFAULT_SOCKET;
        } else if (opts.mode == .server) {
            // A server hosts exactly one session, whose name is derived from
            // its socket path. Picking a name here would make `zeg server`
            // implicitly create a session, so require an explicit target and
            // let the client (attach/run/...) create the session instead.
            std.debug.print("zeg: server requires --socket <PATH> (or -s/--session <NAME>)\n", .{});
            std.process.exit(2);
        } else {
            opts.socket_path = std.fmt.bufPrint(&default_socket_buf, "{s}default.sock", .{socket_dir}) catch DEFAULT_SOCKET;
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
                    const sock = std.fmt.bufPrint(&sock_buf, "{s}{s}.sock", .{ socket_dir, s.name }) catch null;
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
                // Construct socket path: use custom --socket if set, otherwise <socket_dir>/<name>.sock
                var socket_buf: [256]u8 = undefined;
                const socket = if (opts.socket_explicit)
                    opts.socket_path
                else
                    std.fmt.bufPrint(&socket_buf, "{s}{s}.sock", .{ socket_dir, name }) catch opts.socket_path;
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
                const socket = std.fmt.bufPrint(&socket_buf, "{s}{s}.sock", .{ socket_dir, name }) catch opts.socket_path;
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
                if (std.mem.startsWith(u8, opts.socket_path, socket_dir) and
                    std.mem.endsWith(u8, opts.socket_path, ".sock"))
                {
                    const name = opts.socket_path[socket_dir.len .. opts.socket_path.len - ".sock".len];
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
            //   (1) If a session name was given, use <socket_dir>/<name>.sock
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
                    break :blk std.fmt.bufPrint(&socket_buf, "{s}{s}.sock", .{ socket_dir, name }) catch opts.socket_path;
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
                    break :blk std.fmt.bufPrint(&socket_buf, "{s}{s}.sock", .{ socket_dir, new_name_owned.? }) catch opts.socket_path;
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
                break :blk std.fmt.bufPrint(&socket_buf, "{s}{s}.sock", .{ socket_dir, new_name_owned.? }) catch opts.socket_path;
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
            // Resolve `<NAME>` to <socket_dir>/<NAME>.sock (unless --socket was
            // given explicitly), so `zeg watch <name>` targets that session.
            var socket_buf: [256]u8 = undefined;
            var watch_opts = opts;
            if (session) |name| {
                if (!opts.socket_explicit) {
                    watch_opts.socket_path = std.fmt.bufPrint(&socket_buf, "{s}{s}.sock", .{ socket_dir, name }) catch opts.socket_path;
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
                .socket_dir = socket_dir,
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
                    break :blk std.fmt.bufPrint(&socket_buf, "{s}{s}.sock", .{ socket_dir, c.session }) catch opts.socket_path;
                }
                // A layout only applies to a new session: skip the session
                // picker and create one directly.
                if (opts.layout_preset != null or opts.layout_path != null) {
                    new_name_owned = try pickUnusedSessionName(alloc);
                    session_name = new_name_owned.?;
                    break :blk std.fmt.bufPrint(&socket_buf, "{s}{s}.sock", .{ socket_dir, new_name_owned.? }) catch opts.socket_path;
                }
                if (chooseBareSession(alloc, &socket_buf)) |s| {
                    // Reattach without switch_session so the running PTYs and
                    // their scrollback are preserved.
                    session_name = null;
                    break :blk s;
                }
                new_name_owned = try pickUnusedSessionName(alloc);
                session_name = new_name_owned.?;
                break :blk std.fmt.bufPrint(&socket_buf, "{s}{s}.sock", .{ socket_dir, new_name_owned.? }) catch opts.socket_path;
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
