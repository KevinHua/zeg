/// Public URL helpers for the web gateway.
///
/// `web_public_url` (CLI: `--public-url` / `--host`, KDL: `web_public_url`)
/// describes the address users should open in a browser when the gateway sits
/// behind nginx/frp (for example `https://zeg.example.com`). It only affects
/// advertised URLs; binding still uses `--ip`/`--port` (or `web_bind_ip` /
/// `web_bind_port`, alias `web_gateway_*`).
///
/// Accepted forms:
///   * `host[:port]`              -> `http://host[:port]`
///   * `http://host[:port][/p]`   -> kept as-is (trailing `/` stripped)
///   * `https://host[:port][/p]`  -> kept as-is (trailing `/` stripped)
///   * `ws://` / `wss://`         -> normalized to `http://` / `https://`
const std = @import("std");

pub const NormalizeError = error{
    InvalidWebPublicUrl,
    OutOfMemory,
};

/// Normalize a user-supplied public address into a scheme-qualified base URL
/// without a trailing slash. The caller owns the returned string.
pub fn normalizeBase(allocator: std.mem.Allocator, raw: []const u8) NormalizeError![]u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidWebPublicUrl;

    var scheme: []const u8 = "http://";
    var rest = trimmed;
    if (std.mem.indexOf(u8, trimmed, "://")) |idx| {
        const given = trimmed[0..idx];
        rest = trimmed[idx + 3 ..];
        if (std.ascii.eqlIgnoreCase(given, "http") or std.ascii.eqlIgnoreCase(given, "ws")) {
            scheme = "http://";
        } else if (std.ascii.eqlIgnoreCase(given, "https") or std.ascii.eqlIgnoreCase(given, "wss")) {
            scheme = "https://";
        } else {
            return error.InvalidWebPublicUrl;
        }
    }

    // Drop trailing slashes so callers can append "/...".
    var end = rest.len;
    while (end > 0 and rest[end - 1] == '/') end -= 1;
    rest = rest[0..end];
    if (rest.len == 0) return error.InvalidWebPublicUrl;
    // `https:///path` has no host.
    if (rest[0] == '/') return error.InvalidWebPublicUrl;

    // A base URL is a location, not a query/fragment; reject whitespace and
    // control characters so the result is always printable/clickable.
    for (rest) |c| {
        if (c <= 0x20 or c == 0x7f) return error.InvalidWebPublicUrl;
        if (c == '?' or c == '#') return error.InvalidWebPublicUrl;
    }
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ scheme, rest });
}

/// Normalize a URL path prefix into the form the gateway strips: "" (served
/// at the root) or `/a/b` with no trailing slash.
///
/// Used for `zeg web --serve --base-path` and, implicitly, for the path part of
/// `web_public_url` (`https://zeg.example.com/user/alice` -> `/user/alice`).
/// The prefix must survive a reverse proxy unchanged, so the accepted form is
/// deliberately strict: printable ASCII without query/fragment/whitespace,
/// non-empty segments, and no `.`/`..` segments (path traversal). Repeated
/// slashes collapse.
pub fn normalizeBasePath(allocator: std.mem.Allocator, raw: []const u8) NormalizeError![]u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return allocator.dupe(u8, "");

    for (trimmed) |c| {
        if (c <= 0x20 or c == 0x7f) return error.InvalidWebPublicUrl;
        if (c == '?' or c == '#') return error.InvalidWebPublicUrl;
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var it = std.mem.splitScalar(u8, trimmed, '/');
    while (it.next()) |seg| {
        if (seg.len == 0) continue; // leading, trailing or doubled slash
        if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return error.InvalidWebPublicUrl;
        try out.append(allocator, '/');
        try out.appendSlice(allocator, seg);
    }
    return out.toOwnedSlice(allocator);
}

/// Path part of an already-normalized base URL, as a borrowed slice:
/// `https://zeg.example.com/user/alice` -> `/user/alice`, `https://h` -> "".
pub fn basePathOf(base: []const u8) []const u8 {
    const scheme_end = std.mem.indexOf(u8, base, "://") orelse return "";
    const after_host = base[scheme_end + 3 ..];
    const slash = std.mem.indexOfScalar(u8, after_host, '/') orelse return "";
    return after_host[slash..];
}

/// Authority (`host[:port]`) of an already-normalized base URL, as a borrowed
/// slice: `https://zeg.example.com:8443/user/alice` -> `zeg.example.com:8443`.
pub fn hostOf(base: []const u8) []const u8 {
    const scheme_end = std.mem.indexOf(u8, base, "://") orelse return "";
    const after_host = base[scheme_end + 3 ..];
    const slash = std.mem.indexOfScalar(u8, after_host, '/') orelse return after_host;
    return after_host[0..slash];
}

/// Convert an already-normalized HTTP(S) base into its WebSocket counterpart.
pub fn wsBaseAlloc(allocator: std.mem.Allocator, base: []const u8) NormalizeError![]u8 {
    if (std.mem.startsWith(u8, base, "https://")) {
        return std.fmt.allocPrint(allocator, "wss://{s}", .{base["https://".len..]});
    }
    if (std.mem.startsWith(u8, base, "http://")) {
        return std.fmt.allocPrint(allocator, "ws://{s}", .{base["http://".len..]});
    }
    return error.InvalidWebPublicUrl;
}

/// Browser page URL: `<base>/?session=<s>#token=<t>`.
pub fn pageUrl(
    allocator: std.mem.Allocator,
    base: []const u8,
    session: []const u8,
    token: []const u8,
) NormalizeError![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/?session={s}#token={s}", .{ base, session, token });
}

/// WebSocket URL: `<ws-base>/ws/<s>?token=<t>`.
pub fn wsUrl(
    allocator: std.mem.Allocator,
    base: []const u8,
    session: []const u8,
    token: []const u8,
) NormalizeError![]u8 {
    const ws_base = try wsBaseAlloc(allocator, base);
    defer allocator.free(ws_base);
    return std.fmt.allocPrint(allocator, "{s}/ws/{s}?token={s}", .{ ws_base, session, token });
}

test "zeg utils web_url normalizeBase 主机与端口" {
    const a = std.testing.allocator;

    const plain = try normalizeBase(a, "127.0.0.1:2010");
    defer a.free(plain);
    try std.testing.expectEqualStrings("http://127.0.0.1:2010", plain);

    const https = try normalizeBase(a, "https://zeg.example.com/");
    defer a.free(https);
    try std.testing.expectEqualStrings("https://zeg.example.com", https);

    const prefix = try normalizeBase(a, "https://example.com/zeg///");
    defer a.free(prefix);
    try std.testing.expectEqualStrings("https://example.com/zeg", prefix);

    const ws = try normalizeBase(a, "ws://example.com:8080/");
    defer a.free(ws);
    try std.testing.expectEqualStrings("http://example.com:8080", ws);

    const wss = try normalizeBase(a, "wss://example.com");
    defer a.free(wss);
    try std.testing.expectEqualStrings("https://example.com", wss);

    try std.testing.expectError(error.InvalidWebPublicUrl, normalizeBase(a, ""));
    try std.testing.expectError(error.InvalidWebPublicUrl, normalizeBase(a, "   "));
    try std.testing.expectError(error.InvalidWebPublicUrl, normalizeBase(a, "ftp://example.com"));
    try std.testing.expectError(error.InvalidWebPublicUrl, normalizeBase(a, "http://"));
    try std.testing.expectError(error.InvalidWebPublicUrl, normalizeBase(a, "https:///path"));
    try std.testing.expectError(error.InvalidWebPublicUrl, normalizeBase(a, "https://x/?a=1"));
    try std.testing.expectError(error.InvalidWebPublicUrl, normalizeBase(a, "https://x/#t"));
}

test "zeg utils web_url pageUrl 与 wsUrl" {
    const a = std.testing.allocator;

    const page = try pageUrl(a, "https://example.com/zeg", "dev", "abc123");
    defer a.free(page);
    try std.testing.expectEqualStrings("https://example.com/zeg/?session=dev#token=abc123", page);

    const ws = try wsUrl(a, "https://example.com/zeg", "dev", "abc123");
    defer a.free(ws);
    try std.testing.expectEqualStrings("wss://example.com/zeg/ws/dev?token=abc123", ws);

    const ws_plain = try wsUrl(a, "http://127.0.0.1:2010", "dev", "abc123");
    defer a.free(ws_plain);
    try std.testing.expectEqualStrings("ws://127.0.0.1:2010/ws/dev?token=abc123", ws_plain);
}

test "zeg utils web_url normalizeBasePath" {
    const a = std.testing.allocator;

    const empty = try normalizeBasePath(a, "");
    defer a.free(empty);
    try std.testing.expectEqualStrings("", empty);

    const root = try normalizeBasePath(a, "/");
    defer a.free(root);
    try std.testing.expectEqualStrings("", root);

    const one = try normalizeBasePath(a, "user/alice");
    defer a.free(one);
    try std.testing.expectEqualStrings("/user/alice", one);

    const slashes = try normalizeBasePath(a, "//user//alice///");
    defer a.free(slashes);
    try std.testing.expectEqualStrings("/user/alice", slashes);

    try std.testing.expectError(error.InvalidWebPublicUrl, normalizeBasePath(a, "user/../etc"));
    try std.testing.expectError(error.InvalidWebPublicUrl, normalizeBasePath(a, "/a/./b"));
    try std.testing.expectError(error.InvalidWebPublicUrl, normalizeBasePath(a, "/a?b=1"));
    try std.testing.expectError(error.InvalidWebPublicUrl, normalizeBasePath(a, "/a b"));
}

test "zeg utils web_url basePathOf" {
    try std.testing.expectEqualStrings("", basePathOf("https://zeg.example.com"));
    try std.testing.expectEqualStrings("/zeg", basePathOf("https://zeg.example.com/zeg"));
    try std.testing.expectEqualStrings("/user/alice", basePathOf("https://zeg.joey.net.cn/user/alice"));
    try std.testing.expectEqualStrings("/p", basePathOf("http://127.0.0.1:2010/p"));
    try std.testing.expectEqualStrings("", basePathOf("nonsense"));
}

test "zeg utils web_url hostOf" {
    try std.testing.expectEqualStrings("zeg.example.com", hostOf("https://zeg.example.com"));
    try std.testing.expectEqualStrings("zeg.example.com", hostOf("https://zeg.example.com/user/alice"));
    try std.testing.expectEqualStrings("127.0.0.1:2010", hostOf("http://127.0.0.1:2010/"));
    try std.testing.expectEqualStrings("", hostOf("nonsense"));
}
