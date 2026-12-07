//! C ABI glue for the zeg web gateway static library.
//!
//! `zeg` no longer compiles any web server code: this module only declares the
//! stable C surface exported by `libzeg_web_gateway.a` and adapts the few
//! Zig-shaped types the rest of the server already uses. Zig types never cross
//! the boundary; ownership is explicit (host allocator callbacks + caller
//! buffers).

const std = @import("std");

pub const abi_version: u32 = 3;

// ---------------------------------------------------------------------------
// C declarations (keep in sync with zeg-web-gateway/include/zeg_web_gateway.h)
// ---------------------------------------------------------------------------

pub const AllocFn = *const fn (ctx: ?*anyopaque, size: usize, alignment: usize) callconv(.c) ?*anyopaque;
pub const FreeFn = *const fn (ctx: ?*anyopaque, ptr: ?*anyopaque, size: usize, alignment: usize) callconv(.c) void;
pub const LogFn = *const fn (ctx: ?*anyopaque, level: i32, msg: [*]const u8, len: usize) callconv(.c) void;

pub const Host = extern struct {
    abi_version: u32,
    ctx: ?*anyopaque,
    alloc: ?AllocFn,
    free: ?FreeFn,
    log: ?LogFn,
};

pub const GatewayConfig = extern struct {
    abi_version: u32,
    struct_size: u32,
    host: ?*const Host,
    ip: ?[*:0]const u8,
    port: u16,
    _pad: u16 = 0,
    socket_dir: ?[*:0]const u8,
    token_dir: ?[*:0]const u8,
    auth_token_dir: ?[*:0]const u8,
    state_dir: ?[*:0]const u8,
    public_url: ?[*:0]const u8,
    base_path: ?[*:0]const u8,
    exe_path: ?[*:0]const u8,
    /// `kid:key` entries separated by newline/comma (base64url, no padding).
    auth_keys: ?[*:0]const u8,
    /// IPv4 CIDRs allowed to use the portal shortcut.
    trusted_proxy_cidrs: ?[*:0]const u8,
    require_signed_auth: u8,
    _pad2: [7]u8 = @splat(0),
    /// Live WebSocket cap (0 = unlimited).
    max_connections: u32 = 0,
    _pad3: u32 = 0,
};

pub const ClientStartFn = *const fn (ctx: ?*anyopaque, client_id: *u16, route_fd: *i32) callconv(.c) c_int;

pub const SessionConfig = extern struct {
    abi_version: u32,
    struct_size: u32,
    host: ?*const Host,
    ip: ?[*:0]const u8,
    port: u16,
    _pad: u16 = 0,
    auth_token: ?[*:0]const u8,
    session_name: ?[*:0]const u8,
    auth_token_dir: ?[*:0]const u8,
    state_dir: ?[*:0]const u8,
    client_ctx: ?*anyopaque,
    start_client: ?ClientStartFn,
};

pub const GatewayStateC = extern struct {
    port: u16,
    has_public_url: u8,
    has_pid: u8,
    pid: u32,
};

pub extern fn zeg_web_gateway_abi_version() callconv(.c) u32;
pub extern fn zeg_web_gateway_run(config: *const GatewayConfig) callconv(.c) c_int;
pub extern fn zeg_web_gateway_start(config: *const GatewayConfig) callconv(.c) ?*anyopaque;
pub extern fn zeg_web_gateway_wait(gateway: ?*anyopaque) callconv(.c) void;
pub extern fn zeg_web_gateway_stop(gateway: ?*anyopaque) callconv(.c) void;
pub extern fn zeg_web_gateway_destroy(gateway: ?*anyopaque) callconv(.c) void;

pub extern fn zeg_web_gateway_session_create(host: ?*const Host) callconv(.c) ?*anyopaque;
pub extern fn zeg_web_gateway_session_start(session: ?*anyopaque, config: *const SessionConfig) callconv(.c) c_int;
pub extern fn zeg_web_gateway_session_stop(session: ?*anyopaque) callconv(.c) void;
pub extern fn zeg_web_gateway_session_destroy(session: ?*anyopaque) callconv(.c) void;
pub extern fn zeg_web_gateway_session_running(session: ?*anyopaque) callconv(.c) c_int;
pub extern fn zeg_web_gateway_session_port(session: ?*anyopaque) callconv(.c) u16;
pub extern fn zeg_web_gateway_session_ip(session: ?*anyopaque, buf: ?[*]u8, cap: usize) callconv(.c) usize;

pub extern fn zeg_web_gateway_load_or_create_token(
    token_dir: ?[*:0]const u8,
    session: ?[*:0]const u8,
    out: ?[*]u8,
    cap: usize,
) callconv(.c) usize;
pub extern fn zeg_web_gateway_delete_session_token(
    token_dir: ?[*:0]const u8,
    session: ?[*:0]const u8,
) callconv(.c) c_int;
pub extern fn zeg_web_gateway_session_channel_on(
    token_dir: ?[*:0]const u8,
    session: ?[*:0]const u8,
) callconv(.c) c_int;
pub extern fn zeg_web_gateway_save_session_port(
    state_dir: ?[*:0]const u8,
    session: ?[*:0]const u8,
    port: u16,
) callconv(.c) void;
/// `frpc.toml` written by the library. `key_path` non-null = encrypt at rest;
/// the 32-byte key is loaded/created inside the library and never crosses the
/// ABI.
pub const TunnelConfig = extern struct {
    abi_version: u32,
    struct_size: u32,
    host: ?*const Host,
    path: ?[*:0]const u8,
    key_path: ?[*:0]const u8,
    ad_uid: ?[*:0]const u8,
    server_addr: ?[*:0]const u8,
    bootstrap_token: ?[*:0]const u8,
    local_ip: ?[*:0]const u8,
    domain: ?[*:0]const u8,
    location: ?[*:0]const u8,
    user: ?[*:0]const u8,
    user_token: ?[*:0]const u8,
    server_port: u16,
    local_port: u16,
    remote_port: u16,
    mode: u8,
    tls: u8,
    force: u8,
    _pad: [3]u8 = @splat(0),
};

pub const LoginReplyFlags = struct {
    pub const gateway_auth: u32 = 1 << 0;
    pub const previous_key: u32 = 1 << 1;
};

pub const LoginReplyC = extern struct {
    struct_size: u32,
    flags: u32,
    server_port: u16,
    _pad: u16 = 0,
    user_id: [64]u8 = @splat(0),
    path: [256]u8 = @splat(0),
    frp_server: [256]u8 = @splat(0),
    frp_domain: [256]u8 = @splat(0),
    frp_location: [256]u8 = @splat(0),
    bootstrap_token: [512]u8 = @splat(0),
    tenant_token: [512]u8 = @splat(0),
    kid: [64]u8 = @splat(0),
    key: [64]u8 = @splat(0),
    prev_kid: [64]u8 = @splat(0),
    prev_key: [64]u8 = @splat(0),
    max_sessions: u16 = 0,
    _pad2: u16 = 0,
};

comptime {
    if (@sizeOf(TunnelConfig) != 112) @compileError("TunnelConfig layout out of sync with zeg_web_gateway.h");
    if (@sizeOf(LoginReplyC) != 2384) @compileError("LoginReplyC layout out of sync with zeg_web_gateway.h");
}

pub extern fn zeg_web_gateway_tunnel_write(config: *const TunnelConfig) callconv(.c) c_int;
pub extern fn zeg_web_gateway_tunnel_encrypted(path: ?[*:0]const u8) callconv(.c) c_int;
pub extern fn zeg_web_gateway_tunnel_secret_fd(
    config_path: ?[*:0]const u8,
    key_path: ?[*:0]const u8,
    uid: ?[*:0]const u8,
    arg: ?[*]u8,
    arg_cap: usize,
    cleanup: ?[*]u8,
    cleanup_cap: usize,
) callconv(.c) c_int;
pub extern fn zeg_web_gateway_gateway_auth_write(
    path: ?[*:0]const u8,
    kid: ?[*:0]const u8,
    key: ?[*:0]const u8,
    prev_kid: ?[*:0]const u8,
    prev_key: ?[*:0]const u8,
) callconv(.c) c_int;
pub extern fn zeg_web_gateway_default_key_path(out: ?[*]u8, cap: usize) callconv(.c) usize;
pub extern fn zeg_web_gateway_default_tunnel_path(out: ?[*]u8, cap: usize) callconv(.c) usize;
pub extern fn zeg_web_gateway_default_credential_path(out: ?[*]u8, cap: usize) callconv(.c) usize;
pub extern fn zeg_web_gateway_default_gateway_auth_path(out: ?[*]u8, cap: usize) callconv(.c) usize;
pub extern fn zeg_web_gateway_login_body(
    user: ?[*:0]const u8,
    token: ?[*:0]const u8,
    out: ?[*]u8,
    cap: usize,
) callconv(.c) usize;
pub extern fn zeg_web_gateway_login_reply(json: ?[*:0]const u8, out: *LoginReplyC) callconv(.c) c_int;

pub const CredentialFlags = struct {
    pub const encrypted: u32 = 1 << 0;
};

pub const CredentialC = extern struct {
    struct_size: u32,
    flags: u32,
    issued_at: i64,
    portal: [512]u8 = @splat(0),
    user: [64]u8 = @splat(0),
    path: [256]u8 = @splat(0),
    token: [512]u8 = @splat(0),
    frpc_bin: [512]u8 = @splat(0),
};

comptime {
    if (@sizeOf(CredentialC) != 1872) @compileError("CredentialC layout out of sync with zeg_web_gateway.h");
}

pub extern fn zeg_web_gateway_credential_write(
    file_path: ?[*:0]const u8,
    key_path: ?[*:0]const u8,
    portal: ?[*:0]const u8,
    user: ?[*:0]const u8,
    user_path: ?[*:0]const u8,
    token: ?[*:0]const u8,
    issued_at: i64,
    frpc_bin: ?[*:0]const u8,
) callconv(.c) c_int;
pub extern fn zeg_web_gateway_credential_read(
    file_path: ?[*:0]const u8,
    key_path: ?[*:0]const u8,
    out: *CredentialC,
) callconv(.c) c_int;
pub extern fn zeg_web_gateway_credential_public_url(
    file_path: ?[*:0]const u8,
    key_path: ?[*:0]const u8,
    out: ?[*]u8,
    cap: usize,
) callconv(.c) usize;

pub extern fn zeg_web_gateway_read_state(
    state_dir: ?[*:0]const u8,
    out: *GatewayStateC,
    ip: ?[*]u8,
    ip_cap: usize,
    public_url: ?[*]u8,
    public_url_cap: usize,
) callconv(.c) c_int;

// ---------------------------------------------------------------------------
// Host callback table
// ---------------------------------------------------------------------------

pub const HostState = struct {
    allocator: std.mem.Allocator,
    host: Host = undefined,

    pub fn create(allocator: std.mem.Allocator) !*HostState {
        const self = try allocator.create(HostState);
        self.* = .{ .allocator = allocator };
        self.host = .{
            .abi_version = abi_version,
            .ctx = @ptrCast(self),
            .alloc = hostAlloc,
            .free = hostFree,
            .log = hostLog,
        };
        return self;
    }

    pub fn destroy(self: *HostState) void {
        const allocator = self.allocator;
        allocator.destroy(self);
    }
};

/// `Alignment.fromByteUnits` asserts a non-zero power of two and strips the
/// assert in release builds, so validate the value the library hands us.
fn abiAlignment(alignment: usize) ?std.mem.Alignment {
    if (alignment == 0 or !std.math.isPowerOfTwo(alignment)) return null;
    if (alignment > 4096) return null;
    return std.mem.Alignment.fromByteUnits(alignment);
}

fn hostAlloc(ctx: ?*anyopaque, size: usize, alignment: usize) callconv(.c) ?*anyopaque {
    const self: *HostState = @ptrCast(@alignCast(ctx.?));
    const a = abiAlignment(alignment) orelse return null;
    const ptr = self.allocator.rawAlloc(size, a, 0) orelse return null;
    return @ptrCast(ptr);
}

fn hostFree(ctx: ?*anyopaque, ptr: ?*anyopaque, size: usize, alignment: usize) callconv(.c) void {
    const self: *HostState = @ptrCast(@alignCast(ctx.?));
    const ptr_value = ptr orelse return;
    const a = abiAlignment(alignment) orelse return;
    const bytes: [*]u8 = @ptrCast(ptr_value);
    self.allocator.rawFree(bytes[0..size], a, 0);
}

fn hostLog(_: ?*anyopaque, level: i32, msg: [*]const u8, len: usize) callconv(.c) void {
    // `len` crosses the ABI boundary: bound it instead of trusting it.
    const text = msg[0..@min(len, 64 * 1024)];
    if (level >= 2) {
        std.debug.print("zeg-web: {s}\n", .{text});
    } else {
        std.debug.print("{s}\n", .{text});
    }
}

var abi_checked: bool = false;

fn ensureAbi() !void {
    if (abi_checked) return;
    if (zeg_web_gateway_abi_version() != abi_version) return error.WebGatewayAbiMismatch;
    abi_checked = true;
}

fn dupeZ(allocator: std.mem.Allocator, s: []const u8) ![:0]u8 {
    return allocator.dupeSentinel(u8, s, 0);
}

fn optZ(allocator: std.mem.Allocator, s: ?[]const u8) !?[:0]u8 {
    const value = s orelse return null;
    return try dupeZ(allocator, value);
}

// ---------------------------------------------------------------------------
// Gateway (multi-session `zeg web --serve`)
// ---------------------------------------------------------------------------

pub const GatewayOptions = struct {
    ip: []const u8 = "127.0.0.1",
    port: u16 = 2010,
    socket_dir: []const u8,
    token_dir: ?[]const u8 = null,
    public_url: ?[]const u8 = null,
    base_path: []const u8 = "",
    exe_path: []const u8 = "zeg",
    auth_token_dir: ?[]const u8 = null,
    /// Raw `kid:key` key-set text (from `gateway-auth.key`) or empty.
    auth_keys: ?[]const u8 = null,
    require_signed_auth: bool = true,
    trusted_proxy_cidrs: ?[]const u8 = null,
    /// Cap on live gateway WebSockets (0 = unlimited). Comes from
    /// `web_max_connections` in config.kdl, written by `zeg web --login`
    /// from the portal's per-account plan.
    max_connections: u32 = 0,
};

pub fn runGateway(allocator: std.mem.Allocator, opts: GatewayOptions) !void {
    try ensureAbi();
    const host = try HostState.create(allocator);
    defer host.destroy();

    const ip_z = try dupeZ(allocator, opts.ip);
    defer allocator.free(ip_z);
    const socket_z = try dupeZ(allocator, opts.socket_dir);
    defer allocator.free(socket_z);
    const token_z = try optZ(allocator, opts.token_dir);
    defer if (token_z) |s| allocator.free(s);
    const auth_z = try optZ(allocator, opts.auth_token_dir);
    defer if (auth_z) |s| allocator.free(s);
    const public_z = try optZ(allocator, opts.public_url);
    defer if (public_z) |s| allocator.free(s);
    const base_z = try dupeZ(allocator, opts.base_path);
    defer allocator.free(base_z);
    const exe_z = try dupeZ(allocator, opts.exe_path);
    defer allocator.free(exe_z);
    const auth_keys_z = try optZ(allocator, opts.auth_keys);
    defer if (auth_keys_z) |s| allocator.free(s);
    const cidrs_z = try optZ(allocator, opts.trusted_proxy_cidrs);
    defer if (cidrs_z) |s| allocator.free(s);

    var cfg = GatewayConfig{
        .abi_version = abi_version,
        .struct_size = @sizeOf(GatewayConfig),
        .host = &host.host,
        .ip = ip_z.ptr,
        .port = opts.port,
        .socket_dir = socket_z.ptr,
        .token_dir = if (token_z) |s| s.ptr else null,
        .auth_token_dir = if (auth_z) |s| s.ptr else null,
        .state_dir = null,
        .public_url = if (public_z) |s| s.ptr else null,
        .base_path = base_z.ptr,
        .exe_path = exe_z.ptr,
        .auth_keys = if (auth_keys_z) |s| s.ptr else null,
        .trusted_proxy_cidrs = if (cidrs_z) |s| s.ptr else null,
        .require_signed_auth = @intFromBool(opts.require_signed_auth),
        .max_connections = opts.max_connections,
    };
    if (zeg_web_gateway_run(&cfg) != 0) return error.WebGatewayFailed;
}

// ---------------------------------------------------------------------------
// Per-session listener
// ---------------------------------------------------------------------------

pub const WebClientHandle = struct {
    client_id: u16,
    route_fd: i32,
};

pub const WebClientStarter = struct {
    ptr: *anyopaque,
    startFn: *const fn (ctx: *anyopaque) anyerror!WebClientHandle,
};

pub const WebServerConfig = struct {
    client_starter: WebClientStarter,
    ip: []const u8 = "127.0.0.1",
    auth_token: ?[]const u8 = null,
    session_name: ?[]const u8 = null,
    auth_token_dir: ?[]const u8 = null,
};

const ClientCtx = struct {
    starter: WebClientStarter,
};

fn startWebClientC(ctx: ?*anyopaque, client_id: *u16, route_fd: *i32) callconv(.c) c_int {
    const self: *ClientCtx = @ptrCast(@alignCast(ctx.?));
    const handle = self.starter.startFn(self.starter.ptr) catch return -1;
    client_id.* = handle.client_id;
    route_fd.* = handle.route_fd;
    return 0;
}

pub const WebServer = struct {
    allocator: std.mem.Allocator,
    host: ?*HostState = null,
    handle: ?*anyopaque = null,
    client_ctx: ClientCtx = undefined,
    default_port: u16 = 8080,

    pub fn init(allocator: std.mem.Allocator, port: u16) WebServer {
        return .{ .allocator = allocator, .default_port = port };
    }

    pub fn deinit(self: *WebServer) void {
        if (self.handle) |h| {
            zeg_web_gateway_session_destroy(h);
            self.handle = null;
        }
        if (self.host) |h| {
            h.destroy();
            self.host = null;
        }
    }

    pub fn start(self: *WebServer, config: WebServerConfig) !void {
        try ensureAbi();
        if (self.host == null) self.host = try HostState.create(self.allocator);
        if (self.handle == null) {
            self.handle = zeg_web_gateway_session_create(&self.host.?.host) orelse return error.WebGatewaySessionCreateFailed;
        }

        const ip_z = try dupeZ(self.allocator, config.ip);
        defer self.allocator.free(ip_z);
        const token_z = try optZ(self.allocator, config.auth_token);
        defer if (token_z) |s| self.allocator.free(s);
        const session_z = try optZ(self.allocator, config.session_name);
        defer if (session_z) |s| self.allocator.free(s);
        const auth_z = try optZ(self.allocator, config.auth_token_dir);
        defer if (auth_z) |s| self.allocator.free(s);

        self.client_ctx = .{ .starter = config.client_starter };
        var cfg = SessionConfig{
            .abi_version = abi_version,
            .struct_size = @sizeOf(SessionConfig),
            .host = &self.host.?.host,
            .ip = ip_z.ptr,
            .port = self.default_port,
            .auth_token = if (token_z) |s| s.ptr else null,
            .session_name = if (session_z) |s| s.ptr else null,
            .auth_token_dir = if (auth_z) |s| s.ptr else null,
            .state_dir = null,
            .client_ctx = @ptrCast(&self.client_ctx),
            .start_client = startWebClientC,
        };
        if (zeg_web_gateway_session_start(self.handle, &cfg) != 0) return error.WebGatewaySessionStartFailed;
    }

    pub fn stop(self: *WebServer) void {
        if (self.handle) |h| zeg_web_gateway_session_stop(h);
    }

    pub fn isRunning(self: *const WebServer) bool {
        const h = self.handle orelse return false;
        return zeg_web_gateway_session_running(h) != 0;
    }

    pub fn boundPort(self: *const WebServer) u16 {
        const h = self.handle orelse return self.default_port;
        const p = zeg_web_gateway_session_port(h);
        return if (p == 0) self.default_port else p;
    }

    pub fn boundIp(self: *const WebServer, buf: []u8) ?[]const u8 {
        const h = self.handle orelse return null;
        const n = zeg_web_gateway_session_ip(h, buf.ptr, buf.len);
        if (n == 0 or n > buf.len) return null;
        return buf[0..n];
    }

    pub fn bindIpMatches(self: *const WebServer, ip: []const u8) bool {
        var buf: [128]u8 = undefined;
        const got = self.boundIp(&buf) orelse return false;
        return std.mem.eql(u8, got, ip);
    }
};

// ---------------------------------------------------------------------------
// Token / state helpers
// ---------------------------------------------------------------------------

pub const GatewayState = struct {
    ip: []u8,
    port: u16,
    public_url: ?[]u8 = null,
    pid: ?u32 = null,
};

pub fn loadOrCreateToken(allocator: std.mem.Allocator, session: []const u8) ?[]u8 {
    const z = allocator.dupeSentinel(u8, session, 0) catch return null;
    defer allocator.free(z);
    var buf: [256]u8 = undefined;
    const n = zeg_web_gateway_load_or_create_token(null, z.ptr, &buf, buf.len);
    if (n == 0) return null;
    return allocator.dupe(u8, buf[0..n]) catch null;
}

pub fn deleteSessionToken(allocator: std.mem.Allocator, session: []const u8) bool {
    const z = allocator.dupeSentinel(u8, session, 0) catch return false;
    defer allocator.free(z);
    return zeg_web_gateway_delete_session_token(null, z.ptr) != 0;
}

pub fn sessionChannelOn(allocator: std.mem.Allocator, session: []const u8) bool {
    const z = allocator.dupeSentinel(u8, session, 0) catch return false;
    defer allocator.free(z);
    return zeg_web_gateway_session_channel_on(null, z.ptr) != 0;
}

pub fn saveSessionWebPort(allocator: std.mem.Allocator, session: []const u8, port: u16) void {
    const z = allocator.dupeSentinel(u8, session, 0) catch return;
    defer allocator.free(z);
    zeg_web_gateway_save_session_port(null, z.ptr, port);
}

pub fn readGatewayState(allocator: std.mem.Allocator) ?GatewayState {
    var out: GatewayStateC = undefined;
    var ip_buf: [256]u8 = undefined;
    var public_buf: [512]u8 = undefined;
    if (zeg_web_gateway_read_state(
        null,
        &out,
        &ip_buf,
        ip_buf.len,
        &public_buf,
        public_buf.len,
    ) == 0) return null;

    // `sliceTo` stays inside the stack buffer even if the library forgets the
    // NUL terminator; `std.mem.len` on a raw pointer would read past it.
    const ip = allocator.dupe(u8, std.mem.sliceTo(&ip_buf, 0)) catch return null;
    const public_url: ?[]u8 = if (out.has_public_url != 0)
        allocator.dupe(u8, std.mem.sliceTo(&public_buf, 0)) catch {
            allocator.free(ip);
            return null;
        }
    else
        null;

    return .{
        .ip = ip,
        .port = out.port,
        .public_url = public_url,
        .pid = if (out.has_pid != 0) out.pid else null,
    };
}

test "zeg web_link ABI 版本" {
    try std.testing.expectEqual(abi_version, zeg_web_gateway_abi_version());
}

fn testClientStarter(_: *anyopaque) anyerror!WebClientHandle {
    return error.NotSupported;
}

test "zeg web_link 每会话 listener 通过静态库启停" {
    const C = struct {
        extern "c" fn socket(domain: i32, type_: i32, protocol: i32) i32;
        extern "c" fn connect(fd: i32, addr: *const anyopaque, addrlen: u32) i32;
        extern "c" fn close(fd: i32) i32;
        extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
        extern "c" fn read(fd: i32, buf: [*]u8, count: usize) isize;
        extern "c" fn htons(v: u16) u16;
        extern "c" fn inet_addr(cp: [*:0]const u8) u32;
    };
    const SockAddrIn = extern struct {
        family: u16,
        port: u16,
        addr: u32,
        zero: [8]u8 = @splat(0),
    };

    const port: u16 = 22000 + @as(u16, @intCast(@as(u32, @intCast(std.c.getpid())) % 1000));
    var ws = WebServer.init(std.testing.allocator, port);
    defer ws.deinit();

    ws.start(.{
        .client_starter = .{ .ptr = undefined, .startFn = testClientStarter },
        .ip = "127.0.0.1",
        .auth_token = "test-token",
        .session_name = null,
    }) catch return error.SkipZigTest;
    try std.testing.expect(ws.isRunning());
    try std.testing.expectEqual(port, ws.boundPort());
    try std.testing.expect(ws.bindIpMatches("127.0.0.1"));

    const fd = C.socket(2, 1, 0);
    try std.testing.expect(fd >= 0);
    defer _ = C.close(fd);
    var addr = SockAddrIn{
        .family = 2,
        .port = C.htons(port),
        .addr = C.inet_addr("127.0.0.1"),
    };
    try std.testing.expect(C.connect(fd, &addr, @sizeOf(SockAddrIn)) == 0);

    const req = "GET /healthz HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
    _ = C.write(fd, req.ptr, req.len);
    var buf: [512]u8 = undefined;
    const n = C.read(fd, &buf, buf.len);
    try std.testing.expect(n > 0);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..@intCast(n)], "200 OK") != null);

    ws.stop();
    try std.testing.expect(!ws.isRunning());
}

// ---------------------------------------------------------------------------
// credential.json
// ---------------------------------------------------------------------------

/// Credentials written by `zeg web --login` (owned slices).
pub const Credential = struct {
    portal: []u8,
    user: []u8,
    path: []u8,
    token: []u8,
    issued_at: i64,
    frpc_bin: []u8,
    encrypted: bool = false,

    pub fn deinit(self: *Credential, allocator: std.mem.Allocator) void {
        allocator.free(self.portal);
        allocator.free(self.user);
        allocator.free(self.path);
        allocator.free(self.token);
        allocator.free(self.frpc_bin);
        self.* = undefined;
    }
};

/// Read `credential.json`, decrypting it with `key_path` when needed. A
/// plaintext credential from an older release is accepted (and rewritten
/// encrypted by the next `--login`).
pub fn readCredential(
    allocator: std.mem.Allocator,
    io: std.Io,
    file_path: []const u8,
    key_path: ?[]const u8,
) !Credential {
    _ = io;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const file_z = try dupeZ(a, file_path);
    const key_z: ?[:0]u8 = if (key_path) |p| try dupeZ(a, p) else null;

    var raw: CredentialC = .{ .struct_size = @sizeOf(CredentialC), .flags = 0, .issued_at = 0 };
    if (zeg_web_gateway_credential_read(file_z.ptr, if (key_z) |k| k.ptr else null, &raw) != 0) {
        return error.InvalidCredential;
    }
    const dup = struct {
        fn f(al: std.mem.Allocator, field: []const u8) ![]u8 {
            return al.dupe(u8, std.mem.sliceTo(field, 0));
        }
    }.f;
    var out = Credential{
        .portal = try dup(allocator, &raw.portal),
        .user = try dup(allocator, &raw.user),
        .path = try dup(allocator, &raw.path),
        .token = try dup(allocator, &raw.token),
        .issued_at = raw.issued_at,
        .frpc_bin = try dup(allocator, &raw.frpc_bin),
        .encrypted = raw.flags & CredentialFlags.encrypted != 0,
    };
    errdefer out.deinit(allocator);
    return out;
}

pub const CredentialInput = struct {
    portal: []const u8,
    user: []const u8,
    path: []const u8,
    token: []const u8,
    issued_at: i64,
    frpc_bin: []const u8 = "",
};

/// Write `credential.json` (0600). With `key_path` it is encrypted with the
/// same key as the tunnel config.
pub fn writeCredential(
    allocator: std.mem.Allocator,
    io: std.Io,
    file_path: []const u8,
    key_path: ?[]const u8,
    c: CredentialInput,
) !void {
    _ = io;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rc = zeg_web_gateway_credential_write(
        (try dupeZ(a, file_path)).ptr,
        if (key_path) |p| (try dupeZ(a, p)).ptr else null,
        (try dupeZ(a, c.portal)).ptr,
        (try dupeZ(a, c.user)).ptr,
        (try dupeZ(a, c.path)).ptr,
        (try dupeZ(a, c.token)).ptr,
        c.issued_at,
        (try dupeZ(a, c.frpc_bin)).ptr,
    );
    if (rc != 0) return error.CredentialWriteFailed;
}

/// `<portal><path>` implied by the credential (`https://zeg.example.com/user/alice`),
/// or null when there is none / it cannot be read.
pub fn credentialPublicUrl(allocator: std.mem.Allocator, key_override: ?[]const u8) ?[]u8 {
    const a = std.heap.c_allocator;
    const cred_path = abiPath(a, zeg_web_gateway_default_credential_path) catch return null;
    defer a.free(cred_path);
    const key_path: ?[]u8 = if (key_override) |p|
        a.dupe(u8, p) catch null
    else
        abiPath(a, zeg_web_gateway_default_key_path) catch null;
    defer if (key_path) |p| a.free(p);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const cred_z = dupeZ(ar, cred_path) catch return null;
    const key_z: ?[:0]u8 = if (key_path) |p| (dupeZ(ar, p) catch return null) else null;

    var buf: [4096]u8 = undefined;
    const n = zeg_web_gateway_credential_public_url(
        cred_z.ptr,
        if (key_z) |k| k.ptr else null,
        &buf,
        buf.len,
    );
    if (n == 0) return null;
    return allocator.dupe(u8, buf[0..n]) catch null;
}

// ---------------------------------------------------------------------------
// Tunnel / credential-path helpers on top of the C surface
//
// These are `pub fn` (not raw `extern`) so `main.zig` can keep using Zig
// types; the C ABI, the struct layouts and the key handling stay in the
// library. Raw keys never appear here: paths and rendered text only.
// ---------------------------------------------------------------------------

/// Proxy type, mirrored from `tunnel.Mode` in the library.
pub const TunnelMode = enum { tcp, http };

/// `frpc.toml` fields `zeg` fills from the portal reply / CLI flags.
pub const Tunnel = struct {
    mode: TunnelMode = .tcp,
    server_addr: []const u8,
    server_port: u16 = 7000,
    token: []const u8,
    local_ip: []const u8 = "127.0.0.1",
    local_port: u16 = 2010,
    remote_port: u16 = 2010,
    tls: bool = true,
    domain: []const u8 = "",
    location: []const u8 = "",
    user: []const u8 = "",
    user_token: []const u8 = "",
};

pub const WriteOutcome = enum { written, kept };

/// Resolve a default path from the gateway library, so `--login` (which writes
/// it) and `--serve` (which reads it) can never drift apart.
fn abiPath(allocator: std.mem.Allocator, comptime f: fn (?[*]u8, usize) callconv(.c) usize) ![]u8 {
    var buf: [4096]u8 = undefined;
    const n = f(&buf, buf.len);
    if (n == 0) return error.NoHomeDirectory;
    return allocator.dupe(u8, buf[0..n]);
}

/// `--login`'s encrypted-config key (`<data dir>/frp/config.key`, 0600).
pub fn defaultKeyPath(allocator: std.mem.Allocator) ![]u8 {
    return abiPath(allocator, zeg_web_gateway_default_key_path);
}

/// `<data dir>/frp/frpc.toml`.
pub fn defaultTunnelPath(allocator: std.mem.Allocator) ![]u8 {
    return abiPath(allocator, zeg_web_gateway_default_tunnel_path);
}

/// Default per-tenant gateway signing key written by `zeg web --login` and
/// read by `zeg web --serve` (`<data dir>/frp/gateway-auth.key`, 0600).
pub fn defaultGatewayAuthPath(allocator: std.mem.Allocator) ![]u8 {
    return abiPath(allocator, zeg_web_gateway_default_gateway_auth_path);
}

/// One `<kid>:<key>` pair (base64url, no padding) of the portal signing key.
pub const GatewayAuthKey = struct {
    kid: []const u8,
    key: []const u8,
};

/// Write the gateway key set (0600) through the library, which validates the
/// base64url material and renders `current` first, `previous` second.
pub fn writeGatewayAuthKeys(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    current: GatewayAuthKey,
    previous: ?GatewayAuthKey,
) !void {
    _ = io;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const prev_kid: ?[:0]const u8 = if (previous) |p| try dupeZ(a, p.kid) else null;
    const prev_key: ?[:0]const u8 = if (previous) |p| try dupeZ(a, p.key) else null;
    const rc = zeg_web_gateway_gateway_auth_write(
        (try dupeZ(a, path)).ptr,
        (try dupeZ(a, current.kid)).ptr,
        (try dupeZ(a, current.key)).ptr,
        if (prev_kid) |p| p.ptr else null,
        if (prev_key) |p| p.ptr else null,
    );
    if (rc != 0) return error.InvalidAuthKey;
}

/// `POST /api/frp/login` request body (owned).
pub fn loginBody(allocator: std.mem.Allocator, user: []const u8, token: []const u8) ![]u8 {
    var user_z: ?[:0]u8 = null;
    defer if (user_z) |u| allocator.free(u);
    user_z = try allocator.dupeSentinel(u8, user, 0);
    const token_z = try allocator.dupeSentinel(u8, token, 0);
    defer allocator.free(token_z);

    var buf: [4096]u8 = undefined;
    const n = zeg_web_gateway_login_body(
        if (user.len > 0) user_z.?.ptr else null,
        token_z.ptr,
        &buf,
        buf.len,
    );
    if (n == 0) return error.LoginBodyFailed;
    return allocator.dupe(u8, buf[0..n]);
}

/// Parsed portal reply (`POST /api/frp/login`), owned by the caller.
pub const LoginReply = struct {
    user_id: []u8,
    path: []u8,
    frp: struct {
        server: []u8,
        server_port: u16,
        domain: []u8,
        location: []u8,
        bootstrap_token: []u8,
    },
    tenant_token: []u8,
    /// Per-account terminal cap advertised by the portal (0 = none).
    max_sessions: u16,
    gateway_auth: ?struct {
        current: GatewayAuthKey,
        previous: ?GatewayAuthKey,
    },

    pub fn deinit(self: *LoginReply, allocator: std.mem.Allocator) void {
        allocator.free(self.user_id);
        allocator.free(self.path);
        allocator.free(self.frp.server);
        allocator.free(self.frp.domain);
        allocator.free(self.frp.location);
        allocator.free(self.frp.bootstrap_token);
        allocator.free(self.tenant_token);
        if (self.gateway_auth) |ga| {
            allocator.free(ga.current.kid);
            allocator.free(ga.current.key);
            if (ga.previous) |p| {
                allocator.free(p.kid);
                allocator.free(p.key);
            }
        }
        self.* = undefined;
    }
};

/// Parse and validate the portal reply. The wire format lives in the library,
/// so a portal-side change is a library change.
pub fn loginReply(allocator: std.mem.Allocator, json: []const u8) !LoginReply {
    const json_z = try allocator.dupeSentinel(u8, json, 0);
    defer allocator.free(json_z);
    var raw: LoginReplyC = .{ .struct_size = @sizeOf(LoginReplyC), .flags = 0, .server_port = 0 };
    if (zeg_web_gateway_login_reply(json_z.ptr, &raw) != 0) return error.InvalidPortalReply;

    const dupeField = struct {
        fn f(a: std.mem.Allocator, field: []const u8) ![]u8 {
            return a.dupe(u8, std.mem.sliceTo(field, 0));
        }
    }.f;
    var reply = LoginReply{
        .user_id = try dupeField(allocator, &raw.user_id),
        .path = try dupeField(allocator, &raw.path),
        .frp = .{
            .server = try dupeField(allocator, &raw.frp_server),
            .server_port = raw.server_port,
            .domain = try dupeField(allocator, &raw.frp_domain),
            .location = try dupeField(allocator, &raw.frp_location),
            .bootstrap_token = try dupeField(allocator, &raw.bootstrap_token),
        },
        .tenant_token = try dupeField(allocator, &raw.tenant_token),
        .max_sessions = raw.max_sessions,
        .gateway_auth = null,
    };
    errdefer reply.deinit(allocator);
    if (raw.flags & LoginReplyFlags.gateway_auth != 0) {
        const current = GatewayAuthKey{
            .kid = try dupeField(allocator, &raw.kid),
            .key = try dupeField(allocator, &raw.key),
        };
        reply.gateway_auth = .{
            .current = current,
            .previous = if (raw.flags & LoginReplyFlags.previous_key != 0) .{
                .kid = try dupeField(allocator, &raw.prev_kid),
                .key = try dupeField(allocator, &raw.prev_key),
            } else null,
        };
    }
    return reply;
}

/// Write `path` with `tunnel` through the gateway library.
///
/// `key_path` non-null encrypts at rest (the library loads/creates the 32-byte
/// key; the raw key never enters this process's Zig code). `key_path` null is
/// the `zeg web --install` plaintext path, which still refuses to downgrade an
/// existing encrypted file.
pub fn writeTunnel(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    tunnel: Tunnel,
    force: bool,
    key_path: ?[]const u8,
) !WriteOutcome {
    _ = io;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cfg = TunnelConfig{
        .abi_version = abi_version,
        .struct_size = @sizeOf(TunnelConfig),
        .host = null,
        .path = (try dupeZ(a, path)).ptr,
        .key_path = if (key_path) |p| (try dupeZ(a, p)).ptr else null,
        .ad_uid = (try dupeZ(a, tunnel.user)).ptr,
        .server_addr = (try dupeZ(a, tunnel.server_addr)).ptr,
        .bootstrap_token = (try dupeZ(a, tunnel.token)).ptr,
        .local_ip = (try dupeZ(a, tunnel.local_ip)).ptr,
        .domain = (try dupeZ(a, tunnel.domain)).ptr,
        .location = (try dupeZ(a, tunnel.location)).ptr,
        .user = (try dupeZ(a, tunnel.user)).ptr,
        .user_token = (try dupeZ(a, tunnel.user_token)).ptr,
        .server_port = tunnel.server_port,
        .local_port = tunnel.local_port,
        .remote_port = tunnel.remote_port,
        .mode = if (tunnel.mode == .http) 1 else 0,
        .tls = @intFromBool(tunnel.tls),
        .force = @intFromBool(force),
    };
    return switch (zeg_web_gateway_tunnel_write(&cfg)) {
        0 => .written,
        1 => .kept,
        2 => error.TunnelWriteFailed,
        else => error.TunnelWriteFailed,
    };
}

/// True when `path` holds a ZEGS1 envelope (false when the file is missing).
pub fn tunnelEncrypted(io: std.Io, path: []const u8) bool {
    _ = io;
    const z_path = dupeZ(std.heap.c_allocator, path) catch return false;
    defer std.heap.c_allocator.free(z_path);
    return zeg_web_gateway_tunnel_encrypted(z_path.ptr) == 1;
}

/// Decrypted `frpc.toml` handed to frpc without a readable plaintext file.
pub const SecretConfig = struct {
    fd: std.posix.fd_t,
    /// The `-c` argument (`/proc/self/fd/N` on Linux, a temp path elsewhere).
    arg: []u8,
    /// macOS/FreeBSD only: the temp path to unlink after frpc parsed it.
    cleanup: ?[]u8,

    pub fn deinit(self: *SecretConfig, allocator: std.mem.Allocator, io: std.Io) void {
        const file: std.Io.File = .{ .handle = self.fd, .flags = .{ .nonblocking = false } };
        file.close(io);
        if (self.cleanup) |p| {
            std.Io.Dir.deleteFileAbsolute(io, p) catch {};
            allocator.free(p);
        }
        allocator.free(self.arg);
        self.* = undefined;
    }
};

/// Decrypt `config_path` (if needed) into an anonymous fd. Errors carry a
/// human-readable reason the caller prints; the library logs the details.
pub fn secretFd(
    allocator: std.mem.Allocator,
    io: std.Io,
    config_path: []const u8,
    key_path: []const u8,
    uid: []const u8,
) !SecretConfig {
    _ = io;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var arg_buf: [1024]u8 = undefined;
    var cleanup_buf: [1024]u8 = undefined;
    const fd = zeg_web_gateway_tunnel_secret_fd(
        (try dupeZ(a, config_path)).ptr,
        (try dupeZ(a, key_path)).ptr,
        (try dupeZ(a, uid)).ptr,
        &arg_buf,
        arg_buf.len,
        &cleanup_buf,
        cleanup_buf.len,
    );
    if (fd < 0) return error.SecretConfigFailed;

    const cleanup_len = std.mem.indexOfScalar(u8, &cleanup_buf, 0) orelse cleanup_buf.len;
    return .{
        .fd = fd,
        .arg = try allocator.dupe(u8, std.mem.sliceTo(&arg_buf, 0)),
        .cleanup = if (cleanup_len == 0) null else try allocator.dupe(u8, cleanup_buf[0..cleanup_len]),
    };
}
