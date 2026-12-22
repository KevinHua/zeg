//! Remote session attach over the web gateway's WebSocket channel (F2).
//!
//! `zeg attach <share-url>` runs a local Unix-socket shim that speaks the
//! normal `[u32 len][...]` IPC framing to the existing client: JSON messages
//! ride WebSocket text frames, and binary render frames (raw VTE bytes) ride
//! WebSocket binary frames on the gateway's `/ws/...` endpoint.
//!
//! Remote render payloads are filtered by default (OSC/DCS/APC/PM/SOS and
//! risky private modes are dropped) before they reach the local terminal;
//! `--trust-remote` disables that filter.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const http = std.http;
const utils = @import("utils");
const session_mod = @import("session.zig");

const C = struct {
    extern "c" fn socket(domain: i32, type_: i32, protocol: i32) i32;
    extern "c" fn bind(fd: i32, addr: *const anyopaque, addrlen: u32) i32;
    extern "c" fn listen(fd: i32, backlog: i32) i32;
    extern "c" fn accept(fd: i32, addr: ?*anyopaque, addrlen: ?*u32) i32;
    extern "c" fn close(fd: i32) i32;
    extern "c" fn unlink(path: [*:0]const u8) i32;
    extern "c" fn chmod(path: [*:0]const u8, mode: u32) i32;
    extern "c" fn read(fd: i32, buf: [*]u8, count: usize) isize;
    extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
    extern "c" fn shutdown(fd: i32, how: i32) i32;
    extern "c" fn poll(fds: [*]PollFd, nfds: u64, timeout: i32) i32;
    extern "c" fn getentropy(buf: [*]u8, len: usize) i32;
    extern "c" fn connect(fd: i32, addr: *const anyopaque, addrlen: u32) i32;
    extern "c" fn getsockname(fd: i32, addr: *anyopaque, addrlen: *u32) i32;
    extern "c" fn htons(v: u16) u16;
    extern "c" fn inet_addr(cp: [*:0]const u8) u32;
    extern "c" fn usleep(usec: u32) i32;
    extern "c" fn getcwd(buf: [*]u8, size: usize) ?[*:0]u8;
};

const PollFd = extern struct { fd: i32, events: i16, revents: i16 };
const POLLIN: i16 = 0x001;
const AF_UNIX: i32 = 1;
const SOCK_STREAM: i32 = 1;
const SOCKADDR_UN_LEN: u32 = if (builtin.os.tag == .linux) 110 else 106;
const SockAddrUnix = extern struct {
    sun_family: u16 = @intCast(AF_UNIX),
    sun_path: [if (builtin.os.tag == .linux) 108 else 104]u8 = @splat(0),
};

const WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const max_ws_message: usize = 4 * 1024 * 1024;
const max_local_frame: usize = 1024 * 1024;
// Binary render frame tag (keep in sync with src/utils/ipc/framing.zig).
const render_frame_tag: u8 = 0x01;

pub const RemoteOptions = struct {
    url: []const u8,
    token: ?[]const u8 = null,
    ca_cert: ?[]const u8 = null,
    insecure: bool = false,
    trust_remote: bool = false,
};

pub const ShareTarget = struct {
    host: []u8,
    port: u16,
    host_header: []u8,
    request_target: []u8,
    session: []u8,
    /// Path prefix the gateway is served under (`/user/<uid>` or `""`).
    base_path: []u8,
    /// Token used for the WebSocket handshake; the shim reuses it for file
    /// downloads on the same gateway.
    token: []u8,
    tls: bool,

    pub fn deinit(self: *ShareTarget, allocator: std.mem.Allocator) void {
        allocator.free(self.host);
        allocator.free(self.host_header);
        allocator.free(self.request_target);
        allocator.free(self.session);
        allocator.free(self.base_path);
        allocator.free(self.token);
        self.* = undefined;
    }
};

fn queryParamRaw(query: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..eq], name)) return pair[eq + 1 ..];
    }
    return null;
}

fn percentDecodeAlloc(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '%') {
            if (i + 2 >= text.len) return error.InvalidEncoding;
            const hi = std.fmt.charToDigit(text[i + 1], 16) catch return error.InvalidEncoding;
            const lo = std.fmt.charToDigit(text[i + 2], 16) catch return error.InvalidEncoding;
            try out.append(allocator, @as(u8, hi) * 16 + @as(u8, lo));
            i += 3;
        } else {
            try out.append(allocator, text[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

fn percentEncodeAlloc(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    const hex = "0123456789ABCDEF";
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (text) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
            try out.append(allocator, c);
        } else {
            try out.append(allocator, '%');
            try out.append(allocator, hex[c >> 4]);
            try out.append(allocator, hex[c & 0xf]);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn componentRawAlloc(allocator: std.mem.Allocator, component: ?std.Uri.Component) !?[]u8 {
    const comp = component orelse return null;
    var buf: [4096]u8 = undefined;
    const raw = comp.toRaw(&buf) catch return error.UrlTooLong;
    return try allocator.dupe(u8, raw);
}

/// Parse a browser page/WS share URL into the endpoint we connect to.
///
/// Accepted forms:
///   https://host[:port][/prefix]/...?session=NAME#token=TOKEN
///   wss://host[:port][/prefix]/ws/NAME?token=TOKEN
///   http://127.0.0.1:2010/?session=NAME#token=TOKEN
pub fn parseShareUrl(allocator: std.mem.Allocator, raw: []const u8, token_override: ?[]const u8) !ShareTarget {
    const text = std.mem.trim(u8, raw, " \t\r\n");
    if (text.len == 0) return error.InvalidShareUrl;
    const uri = std.Uri.parse(text) catch return error.InvalidShareUrl;

    const scheme_lower_buf = try allocator.alloc(u8, uri.scheme.len);
    defer allocator.free(scheme_lower_buf);
    for (uri.scheme, 0..) |c, i| scheme_lower_buf[i] = std.ascii.toLower(c);
    const tls = std.mem.eql(u8, scheme_lower_buf, "https") or std.mem.eql(u8, scheme_lower_buf, "wss");
    const is_http_page = std.mem.eql(u8, scheme_lower_buf, "http") or std.mem.eql(u8, scheme_lower_buf, "https");
    const is_ws = std.mem.eql(u8, scheme_lower_buf, "ws") or std.mem.eql(u8, scheme_lower_buf, "wss");
    if (!is_http_page and !is_ws) return error.UnsupportedUrlScheme;

    const default_port: u16 = if (tls) 443 else 80;
    const port = uri.port orelse default_port;
    const host_raw = (try componentRawAlloc(allocator, uri.host)) orelse return error.InvalidShareUrl;
    defer allocator.free(host_raw);
    if (host_raw.len == 0 or host_raw.len > 253) return error.InvalidShareUrl;
    const host = if (host_raw.len >= 2 and host_raw[0] == '[' and host_raw[host_raw.len - 1] == ']')
        try allocator.dupe(u8, host_raw[1 .. host_raw.len - 1])
    else
        try allocator.dupe(u8, host_raw);
    errdefer allocator.free(host);

    const path_raw = (try componentRawAlloc(allocator, uri.path)) orelse try allocator.dupe(u8, "/");
    defer allocator.free(path_raw);
    const path = if (path_raw.len == 0) "/" else path_raw;
    const query_raw = (try componentRawAlloc(allocator, uri.query)) orelse try allocator.dupe(u8, "");
    defer allocator.free(query_raw);
    const fragment_raw = (try componentRawAlloc(allocator, uri.fragment)) orelse try allocator.dupe(u8, "");
    defer allocator.free(fragment_raw);

    var session_owned: ?[]u8 = null;
    errdefer if (session_owned) |s| allocator.free(s);

    // session: query ?session= first, else the /ws/<name> path segment.
    if (queryParamRaw(query_raw, "session")) |raw_s| {
        session_owned = percentDecodeAlloc(allocator, raw_s) catch return error.InvalidShareUrl;
    } else if (std.mem.indexOf(u8, path, "/ws/")) |idx| {
        var seg = path[idx + "/ws/".len ..];
        if (std.mem.indexOfScalar(u8, seg, '/')) |end| seg = seg[0..end];
        if (seg.len > 0) session_owned = percentDecodeAlloc(allocator, seg) catch return error.InvalidShareUrl;
    }
    const session = session_owned orelse return error.MissingSessionInUrl;
    if (!utils.sessions.isValidSessionName(session)) return error.InvalidSessionName;

    // token: explicit override > #token=... > ?token=...
    var token_owned: ?[]u8 = null;
    defer if (token_owned) |t| allocator.free(t);
    if (token_override) |t| {
        if (t.len == 0) return error.MissingShareToken;
        token_owned = try allocator.dupe(u8, t);
    } else if (queryParamRaw(fragment_raw, "token")) |t_raw| {
        token_owned = percentDecodeAlloc(allocator, t_raw) catch return error.InvalidShareUrl;
        if (token_owned.?.len == 0) return error.MissingShareToken;
    } else if (queryParamRaw(query_raw, "token")) |t_raw| {
        token_owned = percentDecodeAlloc(allocator, t_raw) catch return error.InvalidShareUrl;
        if (token_owned.?.len == 0) return error.MissingShareToken;
    } else {
        return error.MissingShareToken;
    }
    const token = token_owned.?;
    const token_result = try allocator.dupe(u8, token);
    errdefer allocator.free(token_result);

    // Base path for HTTP file downloads: everything before `/ws/` for a WS
    // URL, or the page path without a trailing slash for a page URL.
    var base_slice = path;
    if (std.mem.indexOf(u8, path, "/ws/")) |idx| base_slice = path[0..idx];
    while (base_slice.len > 0 and base_slice[base_slice.len - 1] == '/') base_slice = base_slice[0 .. base_slice.len - 1];
    const base_path = try allocator.dupe(u8, base_slice);
    errdefer allocator.free(base_path);

    // Build the WebSocket request target (path + ?token=...).
    var ws_path: []u8 = undefined;
    errdefer allocator.free(ws_path);
    if (is_ws or std.mem.indexOf(u8, path, "/ws/") != null) {
        ws_path = try allocator.dupe(u8, path);
    } else {
        var base_end = path.len;
        while (base_end > 0 and path[base_end - 1] == '/') base_end -= 1;
        const base = path[0..base_end];
        const session_enc = try percentEncodeAlloc(allocator, session);
        defer allocator.free(session_enc);
        ws_path = try std.fmt.allocPrint(allocator, "{s}/ws/{s}", .{ base, session_enc });
    }
    const token_enc = try percentEncodeAlloc(allocator, token);
    defer allocator.free(token_enc);
    const request_target = try std.fmt.allocPrint(allocator, "{s}?token={s}", .{ ws_path, token_enc });
    allocator.free(ws_path);
    errdefer allocator.free(request_target);

    const host_header = if (uri.port != null and port != default_port)
        try std.fmt.allocPrint(allocator, "{s}:{d}", .{ host, port })
    else
        try allocator.dupe(u8, host);
    errdefer allocator.free(host_header);

    return .{
        .host = host,
        .port = port,
        .host_header = host_header,
        .request_target = request_target,
        .session = session,
        .base_path = base_path,
        .token = token_result,
        .tls = tls,
    };
}

// ---------------------------------------------------------------------------
// ANSI output filter
// ---------------------------------------------------------------------------

/// Sanitize remote render bytes before they reach the local terminal.
///
/// Keeps printable text, common C0 whitespace and SGR/cursor/clear/scroll CSI
/// sequences. Drops OSC/DCS/APC/PM/SOS (titles, hyperlinks, clipboard OSC 52),
/// unknown ESC sequences and risky DEC private modes.
pub fn sanitizeAnsi(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < input.len) {
        const c = input[i];
        if (c != 0x1b) {
            if (c == '\n' or c == '\r' or c == '\t' or c == 0x07 or c >= 0x20) {
                if (c != 0x7f) try out.append(allocator, c);
            } else if (c == 0x08) {
                try out.append(allocator, c);
            }
            i += 1;
            continue;
        }
        if (i + 1 >= input.len) break;
        const kind = input[i + 1];
        switch (kind) {
            '[' => {
                // CSI: parameters/intermediates + final byte.
                var j = i + 2;
                while (j < input.len and input[j] >= 0x20 and input[j] <= 0x3f) : (j += 1) {}
                if (j >= input.len) break;
                const final = input[j];
                const params = input[i + 2 .. j];
                if (final >= 0x40 and final <= 0x7e and csiAllowed(final, params)) {
                    try out.appendSlice(allocator, input[i .. j + 1]);
                }
                i = j + 1;
            },
            ']' => {
                // OSC: ends with BEL or ST (ESC \).
                i = skipStringSequence(input, i + 2);
            },
            'P', 'X', '^', '_' => {
                // DCS / SOS / PM / APC.
                i = skipStringSequence(input, i + 2);
            },
            '7', '8', '=', '>' => {
                try out.appendSlice(allocator, input[i .. i + 2]);
                i += 2;
            },
            else => {
                // Unknown/unsafe ESC sequence: drop the ESC + this byte.
                i += 2;
            },
        }
    }
    return out.toOwnedSlice(allocator);
}

fn skipStringSequence(input: []const u8, start: usize) usize {
    var j = start;
    while (j < input.len) {
        if (input[j] == 0x07) return j + 1;
        if (input[j] == 0x1b and j + 1 < input.len and input[j + 1] == '\\') return j + 2;
        j += 1;
    }
    return input.len;
}

fn csiAllowed(final: u8, params: []const u8) bool {
    switch (final) {
        'm', 'H', 'f', 'A', 'B', 'C', 'D', 'E', 'F', 'G', 'J', 'K', 'L', 'M', 'P', '@', 'X', 'S', 'T', 'd', 'r', 's', 'u' => return true,
        'h', 'l' => {
            // DEC private modes: keep cursor/screen/alt-screen/sync output,
            // drop mouse-reporting/kitty/clipboard-style switches.
            if (params.len == 0 or params[0] != '?') return false;
            var it = std.mem.splitScalar(u8, params[1..], ';');
            while (it.next()) |p| {
                if (p.len == 0) continue;
                const num = std.fmt.parseInt(u16, p, 10) catch return false;
                switch (num) {
                    1, 7, 12, 25, 1049, 2026 => {},
                    else => return false,
                }
            }
            return true;
        },
        else => return false,
    }
}

// ---------------------------------------------------------------------------
// WebSocket connection
// ---------------------------------------------------------------------------

/// A single WebSocket message: text (opcode 0x01, JSON) or binary (opcode
/// 0x02, render frame). `payload` is owned by the caller.
const WsMessage = struct {
    opcode: u8,
    payload: []u8,
};

const WsConn = struct {
    allocator: std.mem.Allocator,
    io: Io,
    threaded: *Io.Threaded,
    stream: Io.net.Stream,
    sock_reader: Io.net.Stream.Reader,
    sock_writer: Io.net.Stream.Writer,
    sock_read_buf: []u8,
    sock_write_buf: []u8,
    tls: ?*std.crypto.tls.Client = null,
    tls_read_buf: []u8 = &.{},
    tls_write_buf: []u8 = &.{},
    ca_bundle: std.crypto.Certificate.Bundle = .empty,
    ca_lock: Io.RwLock = .init,
    write_mutex: std.atomic.Mutex = .unlocked,
    closed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn lockWrite(self: *WsConn) void {
        while (!self.write_mutex.tryLock()) std.Thread.yield() catch {};
    }
    fn unlockWrite(self: *WsConn) void {
        self.write_mutex.unlock();
    }

    fn reader(self: *WsConn) *Io.Reader {
        if (self.tls) |t| return &t.reader;
        return &self.sock_reader.interface;
    }

    fn writer(self: *WsConn) *Io.Writer {
        if (self.tls) |t| return &t.writer;
        return &self.sock_writer.interface;
    }

    fn flush(self: *WsConn) !void {
        if (self.tls) |t| t.writer.flush() catch return error.WriteFailed;
        self.sock_writer.interface.flush() catch return error.WriteFailed;
    }

    /// Open the TCP/TLS transport without performing the WebSocket handshake.
    /// `connect` and `uploadFile` share this so both honour `--ca-cert` and
    /// `--insecure` exactly the same way.
    fn connectStream(allocator: std.mem.Allocator, target: *const ShareTarget, opts: *const RemoteOptions) !*WsConn {
        const threaded = try allocator.create(Io.Threaded);
        threaded.* = Io.Threaded.init(allocator, .{});
        var threaded_owned = true;
        errdefer if (threaded_owned) {
            threaded.deinit();
            allocator.destroy(threaded);
        };
        const io = threaded.io();

        const stream: Io.net.Stream = blk: {
            if (Io.net.IpAddress.parse(target.host, target.port)) |addr| {
                break :blk addr.connect(io, .{ .mode = .stream }) catch return error.ConnectFailed;
            } else |_| {
                const host_name = Io.net.HostName.init(target.host) catch return error.InvalidHostName;
                break :blk host_name.connect(io, target.port, .{ .mode = .stream }) catch return error.ConnectFailed;
            }
        };
        var stream_owned = true;
        errdefer if (stream_owned) stream.close(io);

        // `std.crypto.tls.Client` requires both the encrypted input and output
        // writers to have room for a full ciphertext record (`min_buffer_len`,
        // ~16.6 KB). A smaller socket buffer makes `output.flush()` spin forever
        // in `defaultRebase` (draining zero bytes without making progress), which
        // looked like a hung TLS handshake on wss:// connections.
        const io_buf_len = @max(16 * 1024, std.crypto.tls.Client.min_buffer_len);
        const sock_read = try allocator.alloc(u8, io_buf_len);
        var sock_read_owned = true;
        errdefer if (sock_read_owned) allocator.free(sock_read);
        const sock_write = try allocator.alloc(u8, io_buf_len);
        var sock_write_owned = true;
        errdefer if (sock_write_owned) allocator.free(sock_write);

        const self = try allocator.create(WsConn);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .threaded = threaded,
            .stream = stream,
            .sock_reader = stream.reader(io, sock_read),
            .sock_writer = stream.writer(io, sock_write),
            .sock_read_buf = sock_read,
            .sock_write_buf = sock_write,
        };
        // Ownership moved to `self`; only `closeInner` may release these now.
        threaded_owned = false;
        stream_owned = false;
        sock_read_owned = false;
        sock_write_owned = false;
        errdefer self.closeInner();

        if (target.tls) {
            const now = Io.Clock.real.now(io);
            if (opts.ca_cert) |ca_path| {
                var file = Io.Dir.cwd().openFile(io, ca_path, .{}) catch return error.CaCertOpenFailed;
                defer file.close(io);
                var fr = file.reader(io, &.{});
                self.ca_bundle.addCertsFromFile(allocator, &fr, now.toSeconds()) catch return error.CaCertInvalid;
            } else if (!opts.insecure) {
                self.ca_bundle.rescan(allocator, io, now) catch return error.CaBundleFailed;
            }
            self.tls_read_buf = try allocator.alloc(u8, std.crypto.tls.Client.min_buffer_len);
            self.tls_write_buf = try allocator.alloc(u8, io_buf_len);
            const tls = try allocator.create(std.crypto.tls.Client);
            var random_buf: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined;
            io.random(&random_buf);
            tls.* = std.crypto.tls.Client.init(
                &self.sock_reader.interface,
                &self.sock_writer.interface,
                .{
                    .host = if (opts.insecure) .no_verification else .{ .explicit = target.host },
                    .ca = if (opts.insecure) .no_verification else .{ .bundle = .{
                        .gpa = allocator,
                        .io = io,
                        .lock = &self.ca_lock,
                        .bundle = &self.ca_bundle,
                    } },
                    .read_buffer = self.tls_read_buf,
                    .write_buffer = self.tls_write_buf,
                    .entropy = &random_buf,
                    .realtime_now = now,
                    .allow_truncation_attacks = true,
                },
            ) catch {
                allocator.destroy(tls);
                return error.TlsHandshakeFailed;
            };
            self.tls = tls;
        }
        return self;
    }

    fn connect(allocator: std.mem.Allocator, target: *const ShareTarget, opts: *const RemoteOptions) !*WsConn {
        const self = try connectStream(allocator, target, opts);
        errdefer self.destroy();

        var key_raw: [16]u8 = undefined;
        self.io.random(&key_raw);
        var key_buf: [24]u8 = undefined;
        const key = std.base64.standard.Encoder.encode(&key_buf, &key_raw);

        var req_buf: [2048]u8 = undefined;
        const req = std.fmt.bufPrint(
            &req_buf,
            "GET {s} HTTP/1.1\r\nHost: {s}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\n\r\n",
            .{ target.request_target, target.host_header, key },
        ) catch return error.RequestTooLong;
        self.writer().writeAll(req) catch return error.HandshakeWriteFailed;
        self.flush() catch return error.HandshakeWriteFailed;

        // Read the response head byte-by-byte so no body/WS bytes are lost.
        var head: [8192]u8 = undefined;
        var head_len: usize = 0;
        while (head_len < head.len) {
            var one: [1]u8 = undefined;
            const n = self.reader().readSliceShort(&one) catch return error.HandshakeReadFailed;
            if (n != 1) return error.HandshakeReadFailed;
            head[head_len] = one[0];
            head_len += 1;
            if (head_len >= 4 and std.mem.eql(u8, head[head_len - 4 .. head_len], "\r\n\r\n")) break;
        }
        if (head_len < 4) return error.HandshakeReadFailed;
        const head_slice = head[0..head_len];
        if (!std.mem.startsWith(u8, head_slice, "HTTP/1.1 101")) return error.HandshakeRejected;

        // Verify Sec-WebSocket-Accept.
        var accept_input: [24 + WS_GUID.len]u8 = undefined;
        @memcpy(accept_input[0..key.len], key);
        @memcpy(accept_input[key.len..], WS_GUID);
        var digest: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(&accept_input, &digest, .{});
        var expected_buf: [28]u8 = undefined;
        const expected_accept = std.base64.standard.Encoder.encode(&expected_buf, &digest);
        var lines = std.mem.splitSequence(u8, head_slice, "\r\n");
        _ = lines.next();
        var got_accept: ?[]const u8 = null;
        while (lines.next()) |line| {
            if (line.len == 0) break;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const name = std.mem.trim(u8, line[0..colon], " \t");
            if (std.ascii.eqlIgnoreCase(name, "sec-websocket-accept")) {
                got_accept = std.mem.trim(u8, line[colon + 1 ..], " \t");
            }
        }
        const got = got_accept orelse return error.HandshakeRejected;
        if (!std.mem.eql(u8, got, expected_accept)) return error.HandshakeRejected;
        return self;
    }

    fn closeInner(self: *WsConn) void {
        if (self.closed.swap(true, .acq_rel)) return;
        if (self.tls) |t| {
            t.end() catch {};
            self.sock_writer.interface.flush() catch {};
            self.allocator.destroy(t);
            self.tls = null;
        }
        self.stream.close(self.io);
        if (self.tls_read_buf.len > 0) self.allocator.free(self.tls_read_buf);
        if (self.tls_write_buf.len > 0) self.allocator.free(self.tls_write_buf);
        self.ca_bundle.deinit(self.allocator);
        self.allocator.free(self.sock_read_buf);
        self.allocator.free(self.sock_write_buf);
        self.threaded.deinit();
        self.allocator.destroy(self.threaded);
    }

    fn destroy(self: *WsConn) void {
        self.closeInner();
        self.allocator.destroy(self);
    }

    fn rawWriteFrame(self: *WsConn, opcode: u8, payload: []const u8) !void {
        self.lockWrite();
        defer self.unlockWrite();
        if (self.closed.load(.acquire)) return error.ConnectionClosed;
        var hdr: [14]u8 = undefined;
        hdr[0] = 0x80 | (opcode & 0x0f);
        var hdr_len: usize = 2;
        if (payload.len <= 125) {
            hdr[1] = 0x80 | @as(u8, @intCast(payload.len));
        } else if (payload.len <= 0xffff) {
            hdr[1] = 0x80 | 126;
            std.mem.writeInt(u16, hdr[2..4], @intCast(payload.len), .big);
            hdr_len = 4;
        } else {
            hdr[1] = 0x80 | 127;
            std.mem.writeInt(u64, hdr[2..10], @intCast(payload.len), .big);
            hdr_len = 10;
        }
        var mask: [4]u8 = undefined;
        self.io.random(&mask);
        @memcpy(hdr[hdr_len .. hdr_len + 4], &mask);
        hdr_len += 4;

        const maybe_stack: usize = 8192;
        var stack_buf: [maybe_stack]u8 = undefined;
        const framed: []u8 = if (payload.len <= maybe_stack - hdr_len)
            stack_buf[0 .. payload.len + hdr_len]
        else
            try self.allocator.alloc(u8, payload.len + hdr_len);
        defer if (payload.len > maybe_stack - hdr_len) self.allocator.free(framed);

        @memcpy(framed[0..hdr_len], hdr[0..hdr_len]);
        for (payload, 0..) |b, i| framed[hdr_len + i] = b ^ mask[i & 3];

        self.writer().writeAll(framed) catch return error.WriteFailed;
        self.flush() catch return error.WriteFailed;
    }

    fn sendText(self: *WsConn, payload: []const u8) !void {
        return self.rawWriteFrame(0x01, payload);
    }

    fn sendPong(self: *WsConn, payload: []const u8) void {
        self.rawWriteFrame(0x0a, payload) catch {};
    }

    fn sendClose(self: *WsConn) void {
        self.rawWriteFrame(0x08, &.{}) catch {};
    }

    fn readMessageFin(self: *WsConn, allocator: std.mem.Allocator) !WsMessage {
        var assembled: std.ArrayList(u8) = .empty;
        errdefer assembled.deinit(allocator);
        var started = false;
        var msg_opcode: u8 = 0;
        while (true) {
            var hdr: [2]u8 = undefined;
            try readExactIo(self.reader(), &hdr);
            const fin = (hdr[0] & 0x80) != 0;
            const opcode = hdr[0] & 0x0f;
            const masked = (hdr[1] & 0x80) != 0;
            var len: u64 = hdr[1] & 0x7f;
            if (len == 126) {
                var ext: [2]u8 = undefined;
                try readExactIo(self.reader(), &ext);
                len = std.mem.readInt(u16, &ext, .big);
            } else if (len == 127) {
                var ext: [8]u8 = undefined;
                try readExactIo(self.reader(), &ext);
                len = std.mem.readInt(u64, &ext, .big);
            }
            if (len > max_ws_message) return error.FrameTooLarge;
            var mask: [4]u8 = .{ 0, 0, 0, 0 };
            if (masked) try readExactIo(self.reader(), &mask);
            const payload = try allocator.alloc(u8, @intCast(len));
            defer allocator.free(payload);
            if (payload.len > 0) {
                try readExactIo(self.reader(), payload);
                if (masked) {
                    for (payload, 0..) |*b, i| b.* ^= mask[i & 3];
                }
            }
            switch (opcode) {
                0x01, 0x02 => {
                    if (started) return error.ProtocolError;
                    started = true;
                    msg_opcode = opcode;
                    try assembled.appendSlice(allocator, payload);
                    if (fin) return .{ .opcode = msg_opcode, .payload = try assembled.toOwnedSlice(allocator) };
                },
                0x00 => {
                    if (!started) return error.ProtocolError;
                    try assembled.appendSlice(allocator, payload);
                    if (fin) return .{ .opcode = msg_opcode, .payload = try assembled.toOwnedSlice(allocator) };
                },
                0x08 => return error.ConnectionClosed,
                0x09 => self.sendPong(payload),
                0x0a => continue,
                else => continue,
            }
        }
    }

    fn shutdownTransport(self: *WsConn) void {
        if (self.closed.load(.acquire)) return;
        _ = C.shutdown(self.stream.socket.handle, 2);
    }
};

pub const UploadOutcome = struct {
    status: u16,
    body: []u8,

    pub fn deinit(self: *UploadOutcome, allocator: std.mem.Allocator) void {
        allocator.free(self.body);
        self.* = undefined;
    }
};

/// Validate the remote file name with the same rules as the gateway's
/// `files/<session>/<name>` endpoint.
fn isValidUploadName(name: []const u8) bool {
    if (name.len == 0 or name.len > 255) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    if (!std.unicode.utf8ValidateSlice(name)) return false;
    for (name) |c| {
        if (c == '/' or c == '\\' or c == 0) return false;
        if (c < 0x20 or c == 0x7f) return false;
    }
    return true;
}

/// Path for `PUT <base>/files/<session>/<name>`; exposed for tests.
fn uploadRequestPathAlloc(
    allocator: std.mem.Allocator,
    target: *const ShareTarget,
    name: []const u8,
) ![]u8 {
    const session_enc = try percentEncodeAlloc(allocator, target.session);
    defer allocator.free(session_enc);
    const name_enc = try percentEncodeAlloc(allocator, name);
    defer allocator.free(name_enc);
    return std.fmt.allocPrint(allocator, "{s}/files/{s}/{s}", .{ target.base_path, session_enc, name_enc });
}

/// Upload `file_path` to the session's gateway file store. The remote name is
/// always the local basename (no override flag). `opts.url` is a share URL
/// with the session token in the fragment/query or `opts.token`.
pub fn uploadFile(
    allocator: std.mem.Allocator,
    opts: RemoteOptions,
    file_path: []const u8,
) !UploadOutcome {
    var target = try parseShareUrl(allocator, opts.url, opts.token);
    defer target.deinit(allocator);
    if (std.mem.indexOfAny(u8, target.token, "\r\n") != null) return error.InvalidShareUrl;

    const name = std.fs.path.basename(file_path);
    if (!isValidUploadName(name)) return error.InvalidFileName;

    const conn = try WsConn.connectStream(allocator, &target, &opts);
    defer conn.destroy();
    const io = conn.io;

    var file = Io.Dir.cwd().openFile(io, file_path, .{}) catch return error.FileOpenFailed;
    defer file.close(io);
    const st = file.stat(io) catch return error.FileStatFailed;
    if (st.kind != .file) return error.NotRegularFile;

    const path = try uploadRequestPathAlloc(allocator, &target, name);
    defer allocator.free(path);
    const header = try std.fmt.allocPrint(allocator,
        "PUT {s} HTTP/1.1\r\nHost: {s}\r\nX-Zeg-Token: {s}\r\nContent-Type: application/octet-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{ path, target.host_header, target.token, st.size },
    );
    defer allocator.free(header);

    const writer = conn.writer();
    writer.writeAll(header) catch return error.SendFailed;
    var file_buf: [64 * 1024]u8 = undefined;
    var file_reader = file.reader(io, &file_buf);
    file_reader.interface.streamExact64(writer, st.size) catch return error.SendFailed;
    conn.flush() catch return error.SendFailed;

    // Read the response head byte-by-byte so body bytes stay in the stream.
    var head_buf: [8192]u8 = undefined;
    var head_len: usize = 0;
    while (head_len < head_buf.len) {
        var one: [1]u8 = undefined;
        const n = conn.reader().readSliceShort(&one) catch return error.ResponseReadFailed;
        if (n != 1) return error.ResponseReadFailed;
        head_buf[head_len] = one[0];
        head_len += 1;
        if (head_len >= 4 and std.mem.eql(u8, head_buf[head_len - 4 .. head_len], "\r\n\r\n")) break;
    }
    if (head_len < 4) return error.ResponseReadFailed;
    const head = head_buf[0..head_len];

    const first_end = std.mem.indexOf(u8, head, "\r\n") orelse return error.ResponseReadFailed;
    const status_line = head[0..first_end];
    const sp = std.mem.indexOfScalar(u8, status_line, ' ') orelse return error.ResponseReadFailed;
    const after = status_line[sp + 1 ..];
    const code_end = std.mem.indexOfScalar(u8, after, ' ') orelse after.len;
    const status = std.fmt.parseInt(u16, after[0..code_end], 10) catch return error.ResponseReadFailed;

    var content_length: ?u64 = null;
    var lines = std.mem.splitSequence(u8, head[first_end + 2 ..], "\r\n");
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const hname = std.mem.trim(u8, line[0..colon], " \t");
        if (!std.ascii.eqlIgnoreCase(hname, "content-length")) continue;
        content_length = std.fmt.parseInt(u64, std.mem.trim(u8, line[colon + 1 ..], " \t"), 10) catch null;
    }

    const body_cap: usize = 64 * 1024;
    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(allocator);
    var buf: [8192]u8 = undefined;
    if (content_length) |cl| {
        var remaining: usize = @intCast(@min(cl, @as(u64, body_cap)));
        while (remaining > 0) {
            const want = @min(remaining, buf.len);
            const n = conn.reader().readSliceShort(buf[0..want]) catch break;
            if (n == 0) break;
            try body.appendSlice(allocator, buf[0..n]);
            remaining -= n;
        }
    } else {
        while (body.items.len < body_cap) {
            const want = @min(body_cap - body.items.len, buf.len);
            const n = conn.reader().readSliceShort(buf[0..want]) catch break;
            if (n == 0) break;
            try body.appendSlice(allocator, buf[0..n]);
        }
    }
    return .{ .status = status, .body = try body.toOwnedSlice(allocator) };
}

fn readExactIo(reader: *Io.Reader, buf: []u8) !void {
    var total: usize = 0;
    while (total < buf.len) {
        const n = reader.readSliceShort(buf[total..]) catch return error.ReadFailed;
        if (n == 0) return error.ConnectionClosed;
        total += n;
    }
}

// ---------------------------------------------------------------------------
// Local Unix-socket shim
// ---------------------------------------------------------------------------

fn readExactFd(fd: i32, buf: []u8) bool {
    var total: usize = 0;
    while (total < buf.len) {
        const n = C.read(fd, buf.ptr + total, buf.len - total);
        if (n <= 0) return false;
        total += @intCast(n);
    }
    return true;
}

fn writeAllFd(fd: i32, bytes: []const u8) bool {
    var total: usize = 0;
    while (total < bytes.len) {
        const n = C.write(fd, bytes.ptr + total, bytes.len - total);
        if (n <= 0) return false;
        total += @intCast(n);
    }
    return true;
}

fn writeLocalFrame(allocator: std.mem.Allocator, fd: i32, payload: []const u8) bool {
    var hdr: [4]u8 = undefined;
    std.mem.writeInt(u32, &hdr, @intCast(payload.len + 4), .little);
    _ = allocator;
    return writeAllFd(fd, &hdr) and writeAllFd(fd, payload);
}

/// Native clients announce themselves with `first_client_connected`, while the
/// gateway's read-only path only allows `attach_client`/watcher messages. The
/// two IPC messages carry the same cli_assets, so rename the tag on the wire;
/// the gateway then handles both writable and read-only tokens uniformly.
fn rewriteClientPayload(allocator: std.mem.Allocator, payload: []const u8) ![]u8 {
    const prefix = "{\"first_client_connected\":";
    if (std.mem.startsWith(u8, payload, prefix)) {
        return try std.fmt.allocPrint(allocator, "{{\"attach_client\":{s}", .{payload[prefix.len..]});
    }
    return try allocator.dupe(u8, payload);
}

/// Filter a server->client JSON payload: render content is sanitized unless
/// `trust_remote` is set. Returns an owned slice (caller frees).
fn filterServerPayload(
    allocator: std.mem.Allocator,
    payload: []const u8,
    trust_remote: bool,
    read_only_seen: *bool,
) !?[]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, payload, .{}) catch {
        return try allocator.dupe(u8, payload);
    };
    defer parsed.deinit();

    if (parsed.value != .object) return try allocator.dupe(u8, payload);
    if (parsed.value.object.get("read_only")) |ro| {
        if (ro == .bool and ro.bool) {
            read_only_seen.* = true;
            return null;
        }
    }
    if (trust_remote) return try allocator.dupe(u8, payload);
    const render_ptr = parsed.value.object.getPtr("render") orelse return try allocator.dupe(u8, payload);
    if (render_ptr.* != .object) return try allocator.dupe(u8, payload);
    const content_ptr = render_ptr.object.getPtr("content") orelse return try allocator.dupe(u8, payload);
    if (content_ptr.* != .string) return try allocator.dupe(u8, payload);
    const clean = try sanitizeAnsi(allocator, content_ptr.string);
    defer allocator.free(clean);
    content_ptr.* = .{ .string = clean };
    // Stringify while `clean` is alive, then duplicate into the caller arena.
    const out = try std.json.Stringify.valueAlloc(allocator, parsed.value, .{});
    return out;
}

/// Sanitize a binary render frame `[0x01][u16 cols][u16 rows][content]`.
/// The content is filtered exactly like the JSON render path (unless
/// `trust_remote`); the frame is re-emitted as binary, same layout.
fn sanitizeRenderFrame(
    allocator: std.mem.Allocator,
    payload: []const u8,
    trust_remote: bool,
) !?[]u8 {
    if (payload.len < 5 or payload[0] != render_frame_tag) return try allocator.dupe(u8, payload);
    if (trust_remote) return try allocator.dupe(u8, payload);
    const cols = std.mem.readInt(u16, payload[1..3], .little);
    const rows = std.mem.readInt(u16, payload[3..5], .little);
    const clean = try sanitizeAnsi(allocator, payload[5..]);
    defer allocator.free(clean);
    const out = try allocator.alloc(u8, 5 + clean.len);
    out[0] = render_frame_tag;
    std.mem.writeInt(u16, out[1..3], cols, .little);
    std.mem.writeInt(u16, out[3..5], rows, .little);
    @memcpy(out[5..], clean);
    return out;
}

const Bridge = struct {
    allocator: std.mem.Allocator,
    ws: *WsConn,
    listen_fd: i32,
    trust_remote: bool,
    /// `http(s)://host[:port]<base_path>` for file downloads.
    http_base: []u8,
    session: []u8,
    token: []u8,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    local_fd: std.atomic.Value(i32) = std.atomic.Value(i32).init(-1),
    read_only: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Keeps the bridge (and its WebSocket) alive while detached download
    /// threads may still send their completion hint.
    refs: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),

    fn retain(self: *Bridge) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    fn release(self: *Bridge) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.ws.destroy();
        self.allocator.free(self.http_base);
        self.allocator.free(self.session);
        self.allocator.free(self.token);
        self.allocator.destroy(self);
    }

    /// Ask the remote session screen to show a status-bar hint (the local
    /// client sees it in the rendered status bar, with the normal timeout).
    fn sendStatusHint(self: *Bridge, text: []const u8) void {
        const a = std.heap.c_allocator;
        const msg: utils.ipc.ClientToServerMsg = .{ .show_status_hint = .{
            .text = text,
            .duration_ms = 6000,
        } };
        const json = std.json.Stringify.valueAlloc(a, msg, .{}) catch return;
        defer a.free(json);
        self.ws.sendText(json) catch {};
    }

    /// Fetch a server-local file selected in the file tree and save it in
    /// `<user Downloads>/zeg`. Runs off the reader thread so the WebSocket
    /// keeps answering pings and forwarding frames while a large file
    /// downloads.
    fn startDownload(self: *Bridge, path: []const u8) void {
        const a = std.heap.c_allocator;
        const raw_name = std.fs.path.basename(path);
        if (raw_name.len == 0 or std.mem.eql(u8, raw_name, ".") or std.mem.eql(u8, raw_name, "..")) {
            self.sendStatusHint(" Download failed: invalid file path ");
            return;
        }
        const name = a.dupe(u8, raw_name) catch return;
        for (name) |*c| {
            if (c.* == '\\' or c.* == '/' or c.* == 0) c.* = '_';
        }
        const path_enc = percentEncodeAlloc(a, path) catch {
            a.free(name);
            return;
        };
        const sess_enc = percentEncodeAlloc(a, self.session) catch {
            a.free(name);
            a.free(path_enc);
            return;
        };
        const url = std.fmt.allocPrint(a, "{s}/files/{s}/?path={s}", .{ self.http_base, sess_enc, path_enc }) catch {
            a.free(name);
            a.free(path_enc);
            a.free(sess_enc);
            return;
        };
        a.free(path_enc);
        a.free(sess_enc);
        const token = a.dupe(u8, self.token) catch {
            a.free(name);
            a.free(url);
            return;
        };
        const ctx = a.create(DownloadCtx) catch {
            a.free(name);
            a.free(url);
            a.free(token);
            return;
        };
        ctx.* = .{ .bridge = self, .url = url, .name = name, .token = token };
        self.retain();
        const th = std.Thread.spawn(.{}, DownloadCtx.run, .{ctx}) catch {
            self.release();
            a.free(name);
            a.free(url);
            a.free(token);
            a.destroy(ctx);
            return;
        };
        th.detach();
    }
};

/// Absolute path of a downloaded file inside `dir`, for the completion hint.
/// A relative `dir` (the `.` fallback when no home directory is known) is
/// resolved against the attach process's current directory.
fn downloadDestPathAlloc(allocator: std.mem.Allocator, dir: []const u8, name: []const u8) ?[]u8 {
    if (std.fs.path.isAbsolute(dir)) {
        return std.fs.path.join(allocator, &.{ dir, name }) catch null;
    }
    var buf: [4096]u8 = undefined;
    const p = C.getcwd(&buf, buf.len) orelse return null;
    const cwd = std.mem.span(p);
    if (std.mem.eql(u8, dir, ".")) {
        return std.fs.path.join(allocator, &.{ cwd, name }) catch null;
    }
    return std.fs.path.join(allocator, &.{ cwd, dir, name }) catch null;
}

const DownloadCtx = struct {
    bridge: *Bridge,
    url: []u8,
    name: []u8,
    token: []u8,

    fn fail(ctx: *@This(), err: anyerror) void {
        var buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, " Download failed ({s}): {s} ", .{ ctx.name, @errorName(err) }) catch
            " Download failed ";
        ctx.bridge.sendStatusHint(msg);
    }

    fn run(ctx: *@This()) void {
        const a = std.heap.c_allocator;
        const bridge = ctx.bridge;
        defer bridge.release();
        defer {
            a.free(ctx.url);
            a.free(ctx.name);
            a.free(ctx.token);
            a.destroy(ctx);
        }
        const downloads_dir = utils.home.findDefaultDownloadsDir(a);
        defer if (downloads_dir) |d| a.free(d);
        const dest_dir = downloads_dir orelse ".";
        var dl = utils.downloader.Downloader.init(a, dest_dir) catch |err| {
            ctx.fail(err);
            return;
        };
        defer dl.deinit();
        const timeout_ms: u64 = 30 * 60 * 1000;
        const outcome = if (ctx.token.len > 0)
            dl.downloadWithTokenOutcome(ctx.url, ctx.name, timeout_ms, ctx.token) catch |err| {
                ctx.fail(err);
                return;
            }
        else
            dl.downloadOutcome(ctx.url, ctx.name, timeout_ms) catch |err| {
                ctx.fail(err);
                return;
            };
        const abs = downloadDestPathAlloc(a, dest_dir, ctx.name);
        defer if (abs) |p| a.free(p);
        const path = abs orelse ctx.name;
        var buf: [4096]u8 = undefined;
        const msg = switch (outcome) {
            .downloaded => std.fmt.bufPrint(&buf, " Download saved: {s} ", .{path}) catch " Download saved ",
            .already_exists => std.fmt.bufPrint(&buf, " Already downloaded: {s} ", .{path}) catch " Already downloaded ",
        };
        bridge.sendStatusHint(msg);
    }
};

/// Extract the `download_file.path` field from a server message, if present.
fn extractDownloadPath(allocator: std.mem.Allocator, payload: []const u8) ?[]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, payload, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const df = parsed.value.object.get("download_file") orelse return null;
    if (df != .object) return null;
    const p = df.object.get("path") orelse return null;
    if (p != .string or p.string.len == 0 or p.string[0] != '/') return null;
    return allocator.dupe(u8, p.string) catch null;
}

const ReaderThreadCtx = struct {
    bridge: *Bridge,
    local_fd: i32,
};

fn remoteReaderThread(ctx: *ReaderThreadCtx) void {
    const b = ctx.bridge;
    while (!b.stop.load(.acquire)) {
        const frame = b.ws.readMessageFin(b.allocator) catch {
            _ = C.shutdown(ctx.local_fd, 2);
            return;
        };
        defer b.allocator.free(frame.payload);

        // Binary render frame (raw VTE bytes): sanitize and re-emit as binary.
        if (frame.opcode == 0x02) {
            const out = sanitizeRenderFrame(b.allocator, frame.payload, b.trust_remote) catch null;
            if (out) |o| {
                defer b.allocator.free(o);
                if (!writeLocalFrame(b.allocator, ctx.local_fd, o)) return;
            }
            continue;
        }

        if (extractDownloadPath(b.allocator, frame.payload)) |path| {
            defer b.allocator.free(path);
            b.startDownload(path);
            continue;
        }
        var read_only_seen = false;
        const filtered = filterServerPayload(b.allocator, frame.payload, b.trust_remote, &read_only_seen) catch null;
        if (filtered) |out| {
            defer b.allocator.free(out);
            if (!writeLocalFrame(b.allocator, ctx.local_fd, out)) return;
        } else if (read_only_seen) {
            b.read_only.store(true, .release);
        }
    }
}

fn bridgeThread(b: *Bridge) void {
    defer _ = C.close(b.listen_fd);

    var local_fd: i32 = -1;
    while (!b.stop.load(.acquire)) {
        var pfd = [_]PollFd{.{ .fd = b.listen_fd, .events = POLLIN, .revents = 0 }};
        const rc = C.poll(&pfd, 1, 100);
        if (rc < 0) break;
        if (rc == 0) continue;
        local_fd = C.accept(b.listen_fd, null, null);
        break;
    }
    if (local_fd < 0) return;
    b.local_fd.store(local_fd, .release);
    defer _ = C.close(local_fd);

    var rctx = ReaderThreadCtx{ .bridge = b, .local_fd = local_fd };
    const rt = std.Thread.spawn(.{}, remoteReaderThread, .{&rctx}) catch {
        b.local_fd.store(-1, .release);
        return;
    };

    // Local client -> remote WS.
    while (!b.stop.load(.acquire)) {
        var hdr: [4]u8 = undefined;
        if (!readExactFd(local_fd, &hdr)) break;
        const total = std.mem.readInt(u32, &hdr, .little);
        if (total < 4 or total > max_local_frame) break;
        const payload_len = total - 4;
        const payload = b.allocator.alloc(u8, payload_len) catch break;
        defer b.allocator.free(payload);
        if (payload_len > 0 and !readExactFd(local_fd, payload)) break;
        const outgoing = rewriteClientPayload(b.allocator, payload) catch break;
        defer b.allocator.free(outgoing);
        b.ws.sendText(outgoing) catch break;
    }

    b.stop.store(true, .release);
    b.ws.sendClose();
    b.ws.shutdownTransport();
    _ = C.shutdown(local_fd, 2);
    _ = C.shutdown(local_fd, 2);
    b.local_fd.store(-1, .release);
    rt.join();
}

pub const Shim = struct {
    allocator: std.mem.Allocator,
    socket_path: []u8,
    bridge: *Bridge,
    thread: ?std.Thread,

    pub fn start(allocator: std.mem.Allocator, opts: RemoteOptions) !Shim {
        var target = try parseShareUrl(allocator, opts.url, opts.token);
        defer target.deinit(allocator);

        const ws = try WsConn.connect(allocator, &target, &opts);
        errdefer ws.destroy();

        const cache = utils.home.findDefaultCacheDir(allocator) orelse return error.NoCacheDir;
        defer allocator.free(cache);
        const dir = try std.fmt.allocPrint(allocator, "{s}/remote", .{cache});
        defer allocator.free(dir);
        utils.home.ensureDirAll(allocator, dir);

        var hash: [32]u8 = undefined;
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update(target.request_target);
        hasher.update(target.host);
        hasher.update(target.session);
        hasher.final(&hash);
        const hex = std.fmt.bytesToHex(hash, .lower);
        const pid = std.c.getpid();
        const sock_path = try std.fmt.allocPrint(allocator, "{s}/remote-{s}-{d}.sock", .{ dir, hex[0..16], pid });
        errdefer allocator.free(sock_path);

        const z_sock = try allocator.dupeSentinel(u8, sock_path, 0);
        defer allocator.free(z_sock);
        _ = C.unlink(z_sock.ptr);

        const lfd = C.socket(AF_UNIX, SOCK_STREAM, 0);
        if (lfd < 0) return error.SocketCreateFailed;
        errdefer _ = C.close(lfd);
        var addr = SockAddrUnix{};
        if (sock_path.len >= addr.sun_path.len) return error.SocketPathTooLong;
        @memcpy(addr.sun_path[0..sock_path.len], sock_path);
        if (C.bind(lfd, &addr, @sizeOf(SockAddrUnix)) != 0) return error.SocketBindFailed;
        if (C.listen(lfd, 1) != 0) return error.SocketListenFailed;
        _ = C.chmod(z_sock.ptr, 0o600);

        const scheme = if (target.tls) "https" else "http";
        const http_base = try std.fmt.allocPrint(allocator, "{s}://{s}{s}", .{ scheme, target.host_header, target.base_path });
        errdefer allocator.free(http_base);
        const bridge_session = try allocator.dupe(u8, target.session);
        errdefer allocator.free(bridge_session);
        const bridge_token = try allocator.dupe(u8, target.token);
        errdefer allocator.free(bridge_token);

        const bridge = try allocator.create(Bridge);
        bridge.* = .{
            .allocator = allocator,
            .ws = ws,
            .listen_fd = lfd,
            .trust_remote = opts.trust_remote,
            .http_base = http_base,
            .session = bridge_session,
            .token = bridge_token,
        };
        errdefer allocator.destroy(bridge);

        const thread = std.Thread.spawn(.{}, bridgeThread, .{bridge}) catch return error.ThreadSpawnFailed;
        return .{ .allocator = allocator, .socket_path = sock_path, .bridge = bridge, .thread = thread };
    }

    pub fn deinit(self: *Shim) void {
        self.bridge.stop.store(true, .release);
        const lfd = self.bridge.local_fd.load(.acquire);
        if (lfd >= 0) _ = C.shutdown(lfd, 2);
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
        const z = self.allocator.dupeSentinel(u8, self.socket_path, 0) catch null;
        if (z) |zz| {
            _ = C.unlink(zz.ptr);
            self.allocator.free(zz);
        }
        self.bridge.release();
        self.allocator.free(self.socket_path);
        self.* = undefined;
    }
};

fn readStdinAlloc(allocator: std.mem.Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var buf: [1024]u8 = undefined;
    while (true) {
        const n = C.read(0, &buf, buf.len);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        if (out.items.len + @as(usize, @intCast(n)) > 64 * 1024) return error.UrlTooLong;
        try out.appendSlice(allocator, buf[0..@intCast(n)]);
    }
    return out.toOwnedSlice(allocator);
}

/// Connect to a shared session URL and hand it to the existing TUI client.
pub fn attachRemote(allocator: std.mem.Allocator, opts: RemoteOptions, mouse_mode: bool) !void {
    var owned_url: ?[]u8 = null;
    defer if (owned_url) |u| allocator.free(u);
    var effective = opts;
    if (std.mem.eql(u8, std.mem.trim(u8, effective.url, " \t\r\n"), "-")) {
        owned_url = try readStdinAlloc(allocator);
        effective.url = owned_url.?;
    }

    var target = try parseShareUrl(allocator, effective.url, effective.token);
    defer target.deinit(allocator);
    std.debug.print("zeg: connecting to remote session '{s}' at {s}://{s}/...\n", .{
        target.session,
        if (target.tls) "wss" else "ws",
        target.host_header,
    });

    var shim = try Shim.start(allocator, effective);
    defer shim.deinit();

    try session_mod.runClient(allocator, shim.socket_path, null, mouse_mode);
}

test "zeg remote uploadRequestPathAlloc 使用 base path 与编码后的文件名" {
    const a = std.testing.allocator;
    var t = try parseShareUrl(a, "https://zeg.example.com/user/alice/?session=dev#token=tok", null);
    defer t.deinit(a);
    const path = try uploadRequestPathAlloc(a, &t, "report final#1.log");
    defer a.free(path);
    try std.testing.expectEqualStrings("/user/alice/files/dev/report%20final%231.log", path);
    try std.testing.expect(isValidUploadName("report final#1.log"));
    try std.testing.expect(!isValidUploadName(".."));
    try std.testing.expect(!isValidUploadName("a/b"));

    var local = try parseShareUrl(a, "http://127.0.0.1:2010/?session=work#token=tok", null);
    defer local.deinit(a);
    const local_path = try uploadRequestPathAlloc(a, &local, "x.bin");
    defer a.free(local_path);
    try std.testing.expectEqualStrings("/files/work/x.bin", local_path);
}

test "zeg remote parseShareUrl 页面 URL 与 fragment token" {
    const a = std.testing.allocator;
    var t = try parseShareUrl(a, "https://zeg.example.com/user/alice/?session=dev#token=abc%2B1", null);
    defer t.deinit(a);
    try std.testing.expectEqualStrings("zeg.example.com", t.host);
    try std.testing.expectEqual(@as(u16, 443), t.port);
    try std.testing.expectEqualStrings("zeg.example.com", t.host_header);
    try std.testing.expectEqualStrings("/user/alice/ws/dev?token=abc%2B1", t.request_target);
    try std.testing.expectEqualStrings("dev", t.session);
    try std.testing.expectEqualStrings("/user/alice", t.base_path);
    try std.testing.expectEqualStrings("abc+1", t.token);
    try std.testing.expect(t.tls);

    var t2 = try parseShareUrl(a, "http://127.0.0.1:2010/?session=work#token=tok", "override");
    defer t2.deinit(a);
    try std.testing.expectEqualStrings("127.0.0.1:2010", t2.host_header);
    try std.testing.expectEqualStrings("/ws/work?token=override", t2.request_target);
    try std.testing.expectEqualStrings("", t2.base_path);
    try std.testing.expectEqualStrings("override", t2.token);
    try std.testing.expect(!t2.tls);

    var t3 = try parseShareUrl(a, "wss://host/p/ws/dev?token=xyz", null);
    defer t3.deinit(a);
    try std.testing.expectEqualStrings("/p/ws/dev?token=xyz", t3.request_target);
    try std.testing.expectEqualStrings("/p", t3.base_path);
    try std.testing.expectEqualStrings("xyz", t3.token);

    try std.testing.expectError(error.MissingShareToken, parseShareUrl(a, "https://h/?session=s", null));
    try std.testing.expectError(error.MissingSessionInUrl, parseShareUrl(a, "https://h/#token=x", null));
    try std.testing.expectError(error.UnsupportedUrlScheme, parseShareUrl(a, "ftp://h/?session=s#token=x", null));
}

test "zeg remote extractDownloadPath 提取服务器文件路径" {
    const a = std.testing.allocator;
    const path = extractDownloadPath(a, "{\"download_file\":{\"path\":\"/tmp/report.log\"}}").?;
    defer a.free(path);
    try std.testing.expectEqualStrings("/tmp/report.log", path);
    try std.testing.expect(extractDownloadPath(a, "{\"download_file\":{\"path\":\"relative\"}}") == null);
    try std.testing.expect(extractDownloadPath(a, "{\"render\":{}}") == null);
    try std.testing.expect(extractDownloadPath(a, "not json") == null);
}

test "zeg remote sanitizeAnsi 过滤 OSC/DCS 保留 SGR 与光标" {
    const a = std.testing.allocator;
    const raw = "a\x1b[31mred\x1b[0m\x1b]52;c;QQ==\x07b\x1b]8;;https://x\x1b\\c\x1bPabc\x1b\\d\x1b[?1000h\x1b[?25l\x1b[2J";
    const out = try sanitizeAnsi(a, raw);
    defer a.free(out);
    try std.testing.expectEqualStrings("a\x1b[31mred\x1b[0mbcd\x1b[?25l\x1b[2J", out);
}
test "zeg remote filterServerPayload 只替换 render content" {
    const a = std.testing.allocator;
    const payload = "{\"render\":{\"content\":\"hi\\u001b[31mred\\u001b[0m\\u001b]52;c;QQ==\\u0007\",\"cols\":80,\"rows\":24}}";
    var ro = false;
    const out = (try filterServerPayload(a, payload, false, &ro)).?;
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "\\u001b[31m") != null or std.mem.indexOf(u8, out, "red") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "52;c") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"cols\":80") != null);
    const ro_out = try filterServerPayload(a, "{\"read_only\":true}", false, &ro);
    try std.testing.expect(ro_out == null);
    try std.testing.expect(ro);
}

test "zeg remote sanitizeRenderFrame 过滤二进制 render 帧内容" {
    const a = std.testing.allocator;
    const content = "\x1b[31mred\x1b[0m\x1b]52;c;QQ==\x07";
    var frame: [5 + content.len]u8 = undefined;
    frame[0] = render_frame_tag;
    std.mem.writeInt(u16, frame[1..3], 180, .little);
    std.mem.writeInt(u16, frame[3..5], 51, .little);
    @memcpy(frame[5..], content);

    const out = (try sanitizeRenderFrame(a, &frame, false)).?;
    defer a.free(out);
    try std.testing.expectEqual(@as(u8, render_frame_tag), out[0]);
    try std.testing.expectEqual(@as(u16, 180), std.mem.readInt(u16, out[1..3], .little));
    try std.testing.expectEqual(@as(u16, 51), std.mem.readInt(u16, out[3..5], .little));
    // SGR survives, the OSC 52 clipboard set is dropped.
    try std.testing.expect(std.mem.indexOf(u8, out[5..], "\x1b[31m") != null);
    try std.testing.expect(std.mem.indexOf(u8, out[5..], "52;c") == null);

    // trust_remote passes the frame through untouched.
    const passthrough = (try sanitizeRenderFrame(a, &frame, true)).?;
    defer a.free(passthrough);
    try std.testing.expectEqualStrings(&frame, passthrough);
}

test "zeg remote websocket shim 端到端（伪网关）" {
    const a = std.testing.allocator;
    const SockAddrIn = extern struct {
        family: u16,
        port: u16,
        addr: u32,
        zero: [8]u8 = @splat(0),
    };
    const lfd = C.socket(2, 1, 0); // AF_INET, SOCK_STREAM
    if (lfd < 0) return error.SkipZigTest;
    defer _ = C.close(lfd);

    const ip = C.inet_addr("127.0.0.1");
    var addr = SockAddrIn{ .family = 2, .port = 0, .addr = ip };
    if (C.bind(lfd, &addr, @sizeOf(SockAddrIn)) != 0) return error.SkipZigTest;
    if (C.listen(lfd, 4) != 0) return error.SkipZigTest;
    var bound_len: u32 = @sizeOf(SockAddrIn);
    if (C.getsockname(lfd, &addr, &bound_len) != 0) return error.SkipZigTest;
    const port = std.mem.bigToNative(u16, addr.port);

    const Fake = struct {
        var saw_client_frame: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
        fn run(listen_fd: i32) void {
            const conn = C.accept(listen_fd, null, null);
            if (conn < 0) return;
            defer _ = C.close(conn);
            var req_buf: [4096]u8 = undefined;
            var n: usize = 0;
            while (n < req_buf.len) {
                if (!readExactFd(conn, req_buf[n .. n + 1])) return;
                n += 1;
                if (n >= 4 and std.mem.eql(u8, req_buf[n - 4 .. n], "\r\n\r\n")) break;
            }
            const key_start = std.mem.indexOf(u8, req_buf[0..n], "Sec-WebSocket-Key: ") orelse return;
            const key_line = req_buf[key_start + "Sec-WebSocket-Key: ".len ..];
            const key_end = std.mem.indexOf(u8, key_line, "\r\n") orelse return;
            const key = key_line[0..key_end];
            var accept_in: [24 + WS_GUID.len]u8 = undefined;
            @memcpy(accept_in[0..key.len], key);
            @memcpy(accept_in[key.len..], WS_GUID);
            var digest: [20]u8 = undefined;
            std.crypto.hash.Sha1.hash(&accept_in, &digest, .{});
            var accept_buf: [28]u8 = undefined;
            const accept = std.base64.standard.Encoder.encode(&accept_buf, &digest);
            var resp_buf: [512]u8 = undefined;
            const resp = std.fmt.bufPrint(&resp_buf, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{accept}) catch return;
            if (!writeAllFd(conn, resp)) return;

            // One unfragmented text frame with a render payload.
            const payload = "{\"render\":{\"content\":\"hi\\u001b[31mred\\u001b[0m\\u001b]52;c;QQ==\\u0007\",\"cols\":80,\"rows\":24}}";
            var frame: [4 + 512]u8 = undefined;
            frame[0] = 0x81;
            frame[1] = @intCast(payload.len);
            @memcpy(frame[2 .. 2 + payload.len], payload);
            if (!writeAllFd(conn, frame[0 .. 2 + payload.len])) return;

            // Read one masked client frame and record its payload.
            var hdr: [2]u8 = undefined;
            if (!readExactFd(conn, &hdr)) return;
            if ((hdr[1] & 0x80) == 0) return;
            var plen: usize = hdr[1] & 0x7f;
            if (plen == 126) {
                var ext: [2]u8 = undefined;
                if (!readExactFd(conn, &ext)) return;
                plen = std.mem.readInt(u16, &ext, .big);
            } else if (plen == 127) {
                var ext: [8]u8 = undefined;
                if (!readExactFd(conn, &ext)) return;
                plen = @intCast(std.mem.readInt(u64, &ext, .big));
            }
            var mask: [4]u8 = undefined;
            if (!readExactFd(conn, &mask)) return;
            var body: [512]u8 = undefined;
            if (plen > body.len) return;
            if (plen > 0 and !readExactFd(conn, body[0..plen])) return;
            for (body[0..plen], 0..) |*b, i| b.* ^= mask[i & 3];
            if (std.mem.eql(u8, body[0..plen], "{\"client_exited\":{}}")) {
                saw_client_frame.store(true, .release);
            }
            // Close frame (unmasked).
            _ = writeAllFd(conn, &[_]u8{ 0x88, 0x00 });
        }
    };
    Fake.saw_client_frame.store(false, .release);
    const server = try std.Thread.spawn(.{}, Fake.run, .{lfd});

    const url = try std.fmt.allocPrint(a, "ws://127.0.0.1:{d}/ws/sess?token=tok", .{port});
    defer a.free(url);
    var shim = try Shim.start(a, .{ .url = url });
    defer shim.deinit();

    const cfd = C.socket(AF_UNIX, SOCK_STREAM, 0);
    try std.testing.expect(cfd >= 0);
    defer _ = C.close(cfd);
    var uaddr = SockAddrUnix{};
    @memcpy(uaddr.sun_path[0..shim.socket_path.len], shim.socket_path);
    try std.testing.expect(C.connect(cfd, &uaddr, @sizeOf(SockAddrUnix)) == 0);

    var lhdr: [4]u8 = undefined;
    try std.testing.expect(readExactFd(cfd, &lhdr));
    const frame_len = std.mem.readInt(u32, &lhdr, .little);
    try std.testing.expect(frame_len >= 4 and frame_len < 1024);
    const local_payload = try a.alloc(u8, frame_len - 4);
    defer a.free(local_payload);
    try std.testing.expect(readExactFd(cfd, local_payload));
    try std.testing.expect(std.mem.indexOf(u8, local_payload, "red") != null);
    try std.testing.expect(std.mem.indexOf(u8, local_payload, "52;c") == null);

    // Send a local frame to the remote; the fake server verifies it.
    const out_payload = "{\"client_exited\":{}}";
    try std.testing.expect(writeLocalFrame(a, cfd, out_payload));

    // Wait briefly for the server thread to observe it.
    var tries: usize = 0;
    while (!Fake.saw_client_frame.load(.acquire) and tries < 100) : (tries += 1) {
        _ = C.usleep(10_000);
    }
    server.join();
    try std.testing.expect(Fake.saw_client_frame.load(.acquire));
}

test "zeg remote downloadDestPathAlloc 指向下载目录下的文件" {
    const a = std.testing.allocator;
    const p = downloadDestPathAlloc(a, "/home/alice/Downloads/zeg", "report.log") orelse return error.TestExpectedPath;
    defer a.free(p);
    try std.testing.expectEqualStrings("/home/alice/Downloads/zeg/report.log", p);

    const fallback = downloadDestPathAlloc(a, ".", "report.log") orelse return error.TestExpectedPath;
    defer a.free(fallback);
    try std.testing.expect(std.fs.path.isAbsolute(fallback));
    try std.testing.expect(std.mem.endsWith(u8, fallback, "/report.log"));
}

test "zeg remote rewriteClientPayload first_client_connected -> attach_client" {
    const a = std.testing.allocator;
    const input = "{\"first_client_connected\":{\"cli_assets\":{\"terminal_window_size\":{\"cols\":80,\"rows\":24}},\"is_web_client\":false}}";
    const out = try rewriteClientPayload(a, input);
    defer a.free(out);
    try std.testing.expect(std.mem.startsWith(u8, out, "{\"attach_client\":{"));
    const parsed = try std.json.parseFromSlice(std.json.Value, a, out, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("attach_client") != null);
    const other = try rewriteClientPayload(a, "{\"client_exited\":{}}");
    defer a.free(other);
    try std.testing.expectEqualStrings("{\"client_exited\":{}}", other);
}
