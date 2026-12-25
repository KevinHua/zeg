/// Shared CLI option types and defaults.
const std = @import("std");
const utils = @import("utils");

/// Sentinel for "no explicit --socket given". Never used as a real path; the
/// effective default is resolved to the per-user socket directory at startup.
pub const DEFAULT_SOCKET = "/tmp/zeg.sock";
/// Default port for the standalone multi-session web gateway
/// (`zeg web --serve`). Overridable with `--port`, or by
/// `web_bind_port` (alias: `web_gateway_port`) in KDL.
pub const DEFAULT_WEB_GATEWAY_PORT: u16 = 2010;
/// Per-user session socket directory (ends with '/'), set once in `mainInner`.
pub var socket_dir: []const u8 = "/tmp/zeg/";

pub const CliSubArgs = struct {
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

pub const CliOptions = struct {
    /// Query-action flags for `zeg action list-panes ...` etc.
    pub const CliActionOptions = struct {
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
    pub const ListSessionsArgs = struct {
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
