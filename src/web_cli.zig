/// `zeg web` CLI commands, token management and tunnel supervision.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const server_root = @import("server");
const client_root = @import("client");
const utils = @import("utils");
const VERSION = utils.consts.VERSION;
const cli_types = @import("cli_types.zig");
const CliOptions = cli_types.CliOptions;
const CliSubArgs = cli_types.CliSubArgs;
const DEFAULT_WEB_GATEWAY_PORT = cli_types.DEFAULT_WEB_GATEWAY_PORT;
const cli_posix = @import("cli_posix.zig");
const C = cli_posix.C;
const AF_INET = cli_posix.AF_INET;
const SOCK_STREAM = cli_posix.SOCK_STREAM;
const SIGINT = cli_posix.SIGINT;
const SIGTERM = cli_posix.SIGTERM;
const SIGKILL = cli_posix.SIGKILL;
const SIGUSR1 = cli_posix.SIGUSR1;
const cli_output = @import("cli_output.zig");
const envValue = cli_output.envValue;
const stdoutPrint = cli_output.stdoutPrint;
const cli_runtime = @import("cli_runtime.zig");
const canConnectToServer = cli_runtime.canConnectToServer;
const spawnServer = cli_runtime.spawnServer;
const daemonize = cli_runtime.daemonize;

/// Read the per-session web auth token from
/// `$HOME/.local/share/zeg/remote_tokens/<session>.json`, if present.
/// Sessions with at least one browser attached right now, read from the mirror
/// `zeg web --serve` writes (`<cache>/live-<port>.state`). Empty when the
/// gateway is down or nothing is attached; unparsable lines are skipped so a
/// read that races a write cannot invent a session.
/// A session with at least one browser attached (from the gateway mirror).
pub const LiveWebSession = struct { name: []u8, count: u32 };

pub fn readLiveState(allocator: std.mem.Allocator, port: u16, out: *std.ArrayList(LiveWebSession)) void {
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
pub fn liveSignature(allocator: std.mem.Allocator, live: []const LiveWebSession) ![]u8 {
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

pub fn readWebToken(allocator: std.mem.Allocator, session_name: []const u8) ?[]u8 {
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
pub fn generateWebToken() [64]u8 {
    var raw: [32]u8 = undefined;
    const io = std.Io.Threaded.global_single_threaded.io();
    io.randomSecure(&raw) catch io.random(&raw);
    return std.fmt.bytesToHex(raw, .lower);
}

/// First unused `token_<N>` name (upstream's default naming), or null
/// when no free slot exists.
pub fn autoWebTokenName(allocator: std.mem.Allocator, buf: *[32]u8) ?[]const u8 {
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
pub fn formatCreatedAtUTC(buf: []u8, raw: []const u8) []const u8 {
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

pub fn freeTokenList(allocator: std.mem.Allocator, tokens: *std.ArrayList(utils.web_authentication_tokens.TokenInfo)) void {
    for (tokens.items) |t| {
        allocator.free(t.name);
        allocator.free(t.created_at);
    }
    tokens.deinit(allocator);
}

pub fn tokenCreatedAtLessThan(_: void, a: utils.web_authentication_tokens.TokenInfo, b: utils.web_authentication_tokens.TokenInfo) bool {
    const ai = std.fmt.parseInt(u64, a.created_at, 10) catch 0;
    const bi = std.fmt.parseInt(u64, b.created_at, 10) catch 0;
    if (ai != bi) return ai < bi;
    return std.mem.lessThan(u8, a.name, b.name);
}

/// `zeg web --list-tokens`: print `name: created at <date> [READ-ONLY]`.
pub fn cmdListWebTokens(allocator: std.mem.Allocator) void {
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
pub fn resolveTokenDisplayBase(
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
pub fn resolveTokenUrlSession(allocator: std.mem.Allocator, requested: ?[]const u8) ?[]u8 {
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
pub fn resolveLocalGatewayBase(allocator: std.mem.Allocator, opts: CliOptions) ?[]u8 {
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
pub fn runUpload(allocator: std.mem.Allocator, opts: CliOptions, up: anytype) void {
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
pub fn sessionRunning(allocator: std.mem.Allocator, name: []const u8) bool {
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
pub fn runWebSessionChannel(alloc: std.mem.Allocator, exe_name: []const u8, opts: CliOptions, a: CliSubArgs) !void {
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
pub fn nudgeTunnelSupervisor(alloc: std.mem.Allocator) void {
    const pid = utils.frp.readLoginPid(alloc) orelse return;
    _ = C.kill(@intCast(pid), SIGUSR1);
}

/// Start `name` as a detached session server (no client attached) and wait
/// until its socket accepts connections. The same path `zeg attach <name>`
/// takes on a missing session, so `zg web --session <name> --up` can promise a
/// working browser link; the browser is then the first client.
pub fn startDetachedSession(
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
pub fn cmdCreateWebToken(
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
pub fn cmdRevokeWebToken(name: []const u8) void {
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
pub fn cmdRevokeAllWebTokens(allocator: std.mem.Allocator) void {
    _ = allocator;
    utils.web_authentication_tokens.revokeAllTokens() catch |err| {
        std.debug.print("Failed to revoke all auth tokens: {s}\n", .{@errorName(err)});
        std.process.exit(2);
    };
    stdoutPrint("Successfully revoked all auth tokens\n", .{});
}

pub const WebGatewayDefaults = struct {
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

    pub fn deinit(self: *WebGatewayDefaults, allocator: std.mem.Allocator) void {
        if (self.ip) |s| allocator.free(s);
        if (self.public_url) |s| allocator.free(s);
        if (self.auth_key_file) |s| allocator.free(s);
        if (self.trusted_proxy_cidrs) |s| allocator.free(s);
    }
};

/// Parse a 1-65535 port for a `zeg web` flag, naming the flag in errors.
pub fn parseWebPort(flag: []const u8, raw: ?[]const u8) !u16 {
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
pub fn resolveWebGatewayDefaults(allocator: std.mem.Allocator, opts: CliOptions) WebGatewayDefaults {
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

pub fn resolveConfigPath(allocator: std.mem.Allocator, opts: CliOptions) ?[]u8 {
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
pub fn checkSecretFileMode(io: std.Io, path: []const u8) !void {
    if (@import("builtin").os.tag == .windows) return;
    const stat = try Io.Dir.cwd().statFile(io, path, .{});
    const mode: u32 = @intCast(@backingInt(stat.permissions) & 0o777);
    if (mode & 0o077 != 0) return error.InsecurePermissions;
}

pub fn isLoopbackBind(ip: []const u8) bool {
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
pub fn heartbeatBody(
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
pub fn isPortalName(v: []const u8) bool {
    if (v.len == 0 or v.len > 64) return false;
    for (v) |c| {
        if ((c < 'a' or c > 'z') and (c < '0' or c > '9') and c != '-') return false;
    }
    return true;
}

pub fn isOpaqueToken(v: []const u8) bool {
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
pub fn readSecretFromStdin(alloc: std.mem.Allocator) ![]u8 {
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
pub fn resolveFrpcConfigPath(allocator: std.mem.Allocator, opts: CliOptions, a: CliSubArgs) ?[]u8 {
    if (a.frp_config) |p| return allocator.dupe(u8, p) catch null;
    const config_path = resolveConfigPath(allocator, opts) orelse return null;
    defer allocator.free(config_path);
    return std.fmt.allocPrint(allocator, "{s}/frpc.toml", .{std.fs.path.dirname(config_path) orelse "."}) catch null;
}

pub const WebProcKind = enum { login, gateway, frpc };

pub const WebProcTarget = struct {
    pid: u32,
    kind: WebProcKind,
};

pub const ManagedProcs = struct {
    allocator: std.mem.Allocator,
    login: std.ArrayList(u32) = .empty,
    gateway: std.ArrayList(u32) = .empty,
    frpc: std.ArrayList(u32) = .empty,

    pub fn deinit(self: *ManagedProcs) void {
        self.login.deinit(self.allocator);
        self.gateway.deinit(self.allocator);
        self.frpc.deinit(self.allocator);
    }
};

pub fn addWebProcTarget(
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

pub fn readProcFile(allocator: std.mem.Allocator, path: []const u8, max_len: usize) ?[]u8 {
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

pub fn cmdlineHasArg(cmdline: []const u8, needle: []const u8) bool {
    var it = std.mem.splitScalar(u8, cmdline, 0);
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, needle)) return true;
    }
    return false;
}

pub fn cmdlineFrpcConfig(cmdline: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, cmdline, 0);
    _ = it.next(); // argv[0]
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "-c")) return it.next();
    }
    return null;
}

pub fn procEnvValue(environ: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, environ, 0);
    while (it.next()) |entry| {
        if (entry.len <= key.len or entry[key.len] != '=') continue;
        if (std.mem.eql(u8, entry[0..key.len], key)) return entry[key.len + 1 ..];
    }
    return null;
}

pub fn envFrpDirAlloc(allocator: std.mem.Allocator, environ: []const u8) ?[]u8 {
    if (procEnvValue(environ, "XDG_DATA_HOME")) |xdg| {
        if (xdg.len > 0) return std.fmt.allocPrint(allocator, "{s}/zeg/frp", .{xdg}) catch null;
    }
    if (procEnvValue(environ, "HOME")) |home| {
        if (home.len > 0) return std.fmt.allocPrint(allocator, "{s}/.local/share/zeg/frp", .{home}) catch null;
    }
    return null;
}

pub fn currentFrpDirAlloc(allocator: std.mem.Allocator) ?[]u8 {
    const cred = utils.frp.defaultCredentialPath(allocator) catch return null;
    defer allocator.free(cred);
    const dir = std.fs.path.dirname(cred) orelse return null;
    return allocator.dupe(u8, dir) catch null;
}

/// Find live `zeg web --login` / `zeg web --serve` / `frpc` processes that
/// belong to this user and this data directory. PID files alone can be lost
/// (older versions or a second supervisor overwriting `login.pid`), and then
/// `--logout` would leave a tunnel or gateway running.
pub fn scanManagedProcesses(allocator: std.mem.Allocator, frpc_config_path: ?[]const u8) ManagedProcs {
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

pub fn removeStaleGatewayState(allocator: std.mem.Allocator) void {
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

pub fn webProcLabel(kind: WebProcKind) []const u8 {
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
pub fn stopDaemons(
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
pub fn runWebLogout(alloc: std.mem.Allocator, opts: CliOptions, a: CliSubArgs) !void {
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
pub fn superviseTunnel(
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
pub var tunnel_stop = std.atomic.Value(bool).init(false);

/// Set by SIGUSR1: cut the sleep short and report state again. A channel that
/// was just switched on/off therefore reaches the portal immediately instead
/// of up to one interval later.
pub var tunnel_report_now = std.atomic.Value(bool).init(false);

pub fn tunnelSignalHandler(_: c_int) callconv(.c) void {
    tunnel_stop.store(true, .release);
}

pub fn installTunnelSignalHandlers() void {
    const Sig = struct {
        extern "c" fn signal(sig: c_int, handler: *const fn (c_int) callconv(.c) void) ?*const anyopaque;
    };
    _ = Sig.signal(SIGINT, tunnelSignalHandler);
    _ = Sig.signal(SIGTERM, tunnelSignalHandler);
    _ = Sig.signal(SIGUSR1, tunnelReportHandler);
}

pub fn tunnelReportHandler(_: c_int) callconv(.c) void {
    tunnel_report_now.store(true, .release);
}

pub fn sleepMillis(ms: u32) void {
    const U = struct {
        extern "c" fn usleep(usec: u32) c_int;
    };
    _ = U.usleep(ms * 1000);
}

/// Does something accept TCP connections on `ip:port`? Used only to tell
/// "no gateway" apart from "a gateway that serves another prefix".
pub fn tcpPortOpen(ip: []const u8, port: u16) bool {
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
pub fn gatewayHealthy(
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
pub fn inheritEnviron(alloc: std.mem.Allocator) !std.process.Environ.Map {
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
pub fn childExited(slot: *?std.process.Child) bool {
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

pub fn spawnGatewayChild(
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
pub fn spawnFrpc(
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

pub fn stopFrpc(alloc: std.mem.Allocator, io: std.Io, slot: *?std.process.Child) void {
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
pub const DesiredFrp = struct {
    server: []u8,
    domain: []u8,
    location: []u8,
    bootstrap_token: []u8,
    server_port: u16,

    pub fn deinit(self: *DesiredFrp, alloc: std.mem.Allocator) void {
        alloc.free(self.server);
        alloc.free(self.domain);
        alloc.free(self.location);
        alloc.free(self.bootstrap_token);
        self.* = undefined;
    }
};

/// The part of the heartbeat reply the supervisor reads. Split out (and
/// exported to the tests) because a typo here silently disables the refresh.
pub const HeartbeatReply = struct {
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
pub fn frpSignature(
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
pub fn tunnelConnected(alloc: std.mem.Allocator, opts: CliOptions, a: CliSubArgs) bool {
    if (utils.frp.readLoginPid(alloc) != null) return true;
    if (utils.frp.readFrpcPid(alloc) != null) return true;
    const frpc_path = resolveFrpcConfigPath(alloc, opts, a) orelse return false;
    defer alloc.free(frpc_path);
    return utils.frp.frpcRunning(alloc, frpc_path);
}

/// Loopback base for a gateway on this machine (`http://127.0.0.1:<port>`).
/// Used whenever there is no live tunnel: the page is then reachable on this
/// host only, which is exactly what `--logout` leaves behind.
pub fn localBase(alloc: std.mem.Allocator, opts: CliOptions, a: CliSubArgs) ?[]u8 {
    var gw = resolveWebGatewayDefaults(alloc, opts);
    defer gw.deinit(alloc);
    const port = a.web_port orelse gw.port orelse DEFAULT_WEB_GATEWAY_PORT;
    return std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{port}) catch null;
}

/// POST /api/agent/heartbeat; on success refresh `desired_tunnel` and, when the
/// reply carries it, the tunnel's frp parameters in `desired_frp`.
pub fn heartbeat(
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
pub fn syncTunnelConfig(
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
pub var tunnel_desired: bool = true;

/// `zeg web --login [--user <NAME>] [--token <T>|$ZEG_TOKEN] [--portal <URL>]`
///
/// Exchanges the portal-issued tenant token for the vhost tunnel config, then
/// writes `frpc.toml` (0600) and `credential.json` (0600) and enables the
/// gateway defaults in `config.kdl` (bind address/port + public URL with the
/// `/user/<uid>` prefix, which `zeg web --serve` then serves under).
/// Nothing is started: the next steps are printed.
pub fn runWebLogin(alloc: std.mem.Allocator, opts: CliOptions, a: CliSubArgs) !void {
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

pub fn runWebInstall(alloc: std.mem.Allocator, opts: CliOptions, a: CliSubArgs) !void {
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
