/// Web authentication tokens — token management for web sharing.
const std = @import("std");

/// POSIX C declarations for file operations.
const C = struct {
    // `open` is variadic in C; a fixed three-argument declaration mis-passes
    // `mode` on arm64 macOS (files landed with mode 0000), so declare it as
    // variadic and pass the mode as a `c_uint`.
    extern "c" fn open(path: [*:0]const u8, flags: i32, ...) i32;
    extern "c" fn fchmod(fd: i32, mode: u16) i32;
    extern "c" fn close(fd: i32) i32;
    extern "c" fn read(fd: i32, buf: [*]u8, count: usize) isize;
    extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
    extern "c" fn lseek(fd: i32, offset: i64, whence: i32) i64;
    extern "c" fn unlink(path: [*:0]const u8) i32;
    extern "c" fn mkdir(path: [*:0]const u8, mode: u16) i32;
    extern "c" fn time(t: ?*i64) i64;

    extern "c" fn rename(old: [*:0]const u8, new: [*:0]const u8) i32;
};

const SEEK_END: i32 = 2;
const SEEK_SET: i32 = 0;

/// Information about a stored login token.
pub const TokenInfo = struct {
    name: []const u8,
    created_at: []const u8,
    read_only: bool,
};

/// Token management errors.
pub const TokenError = error{
    database,
    io,
    invalid_path,
    duplicate_name,
    token_not_found,
    invalid_token,
};

/// Get the token storage directory.
///
/// Login tokens are credentials: without a real home directory there is no
/// private place to keep them. Never fall back to `/tmp` — another local user
/// could pre-create `$TMPDIR/.config` and receive the files we write there.
fn getTokenDir(allocator: std.mem.Allocator) ![]u8 {
    const home_z = std.c.getenv("HOME") orelse return error.NoHomeDir;
    const home = std.mem.span(home_z);
    if (home.len == 0 or home[0] != '/') return error.NoHomeDir;
    return std.fmt.allocPrint(allocator, "{s}/.config/zeg/tokens", .{home});
}

/// Whether `name` is safe to use as a token file name.
///
/// Token names become `<dir>/<name>.token`, so path separators, NUL bytes and
/// control characters are rejected (a plugin or CLI argument must not be able
/// to write outside the token directory).
pub fn isValidTokenName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |c| {
        if (c == '/' or c == '\\' or c == 0) return false;
        if (c < 0x20 or c == 0x7f) return false;
    }
    return true;
}

/// Get the full path for a token file.
fn getTokenPath(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    if (!isValidTokenName(name)) return error.invalid_path;
    const dir = try getTokenDir(allocator);
    defer allocator.free(dir);
    return std.fmt.allocPrint(allocator, "{s}/{s}.token", .{ dir, name });
}

/// Ensure the token directory exists (creating parents as needed).
/// Uses 0700 so other local users cannot read token names/secrets.
/// Does nothing when there is no usable home directory (see `getTokenDir`).
fn ensureTokenDir() void {
    const a = std.heap.page_allocator;
    const home_dir = std.c.getenv("HOME") orelse return;
    const home = std.mem.span(home_dir);
    if (home.len == 0 or home[0] != '/') return;
    const full = std.fmt.allocPrint(a, "{s}/.config/zeg/tokens", .{home}) catch return;
    defer a.free(full);

    var i: usize = 1; // absolute path: first component ends at the next '/'
    while (i <= full.len) : (i += 1) {
        if (i != full.len and full[i] != '/') continue;
        const z = a.dupeSentinel(u8, full[0..i], 0) catch return;
        defer a.free(z);
        _ = C.mkdir(z.ptr, 0o700);
    }
}

/// Read the entire contents of a file.
///
/// `O_NOFOLLOW`: a token path must never resolve through a symlink to some
/// other file. The read is looped because a single `read()` may return less
/// than `file_size` (a file being rewritten concurrently); returning the
/// untouched tail of the buffer would expose uninitialised memory and hand
/// garbage to the JSON parser.
fn readFileAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const z_path = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(z_path);
    const fd = C.open(z_path, @bitCast(std.posix.O{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true }), @as(c_uint, 0));
    if (fd < 0) return error.FileNotFound;
    defer _ = C.close(fd);
    const file_size = C.lseek(fd, 0, SEEK_END);
    if (file_size <= 0 or file_size >= 1024 * 1024) return error.FileTooLarge;
    _ = C.lseek(fd, 0, SEEK_SET);
    const size = std.math.cast(usize, file_size) orelse return error.FileTooLarge;
    const buf = try allocator.alloc(u8, size);
    errdefer allocator.free(buf);
    var total: usize = 0;
    while (total < buf.len) {
        const n = C.read(fd, buf.ptr + total, buf.len - total);
        if (n <= 0) return error.ReadFailed;
        total += @intCast(n);
    }
    return buf;
}

/// Write content to a file.
fn writeFile(path: []const u8, content: []const u8) !void {
    const a = std.heap.page_allocator;
    const z_path = try a.dupeSentinel(u8, path, 0);
    defer a.free(z_path);
    // `NOFOLLOW`: never write a credential through an attacker-planted symlink.
    const fd = C.open(z_path, @bitCast(std.posix.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true, .NOFOLLOW = true }), @as(c_uint, 0o600));
    if (fd < 0) return error.FileCreateFailed;
    defer _ = C.close(fd);
    // Belt and braces: make the file owner-only regardless of umask/ABI quirks.
    _ = C.fchmod(fd, 0o600);
    var total: usize = 0;
    while (total < content.len) {
        const n = C.write(fd, content.ptr + total, content.len - total);
        if (n <= 0) return error.WriteFailed;
        total += @intCast(n);
    }
}

/// Render the on-disk token file.
///
/// Built with the JSON writer instead of `{s}` interpolation: a token
/// containing a quote or backslash would otherwise produce invalid JSON and be
/// mis-parsed by `extractTokenValue` on the next login lookup.
fn buildTokenFile(
    allocator: std.mem.Allocator,
    token: []const u8,
    created_at: i64,
    read_only: bool,
) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .token = token,
        .created_at = created_at,
        .read_only = read_only,
    }, .{});
}

/// Create a new web authentication token.
pub fn createToken(name: []const u8, read_only: bool, token: []const u8) TokenError!void {
    ensureTokenDir();

    const a = std.heap.page_allocator;
    const path = getTokenPath(a, name) catch return error.io;
    defer a.free(path);

    // Check for duplicate
    if (readFileAlloc(a, path)) |_| return error.duplicate_name else |_| {}

    const timestamp = C.time(null);
    const content = buildTokenFile(a, token, timestamp, read_only) catch return error.io;
    defer a.free(content);

    writeFile(path, content) catch return error.io;
}

/// Revoke (delete) a token by name.
pub fn revokeToken(name: []const u8) TokenError!void {
    const a = std.heap.page_allocator;
    const path = getTokenPath(a, name) catch return error.io;
    defer a.free(path);

    const z_path = a.dupeSentinel(u8, path, 0) catch return error.io;
    defer a.free(z_path);

    if (C.unlink(z_path) < 0) return error.token_not_found;
}

/// Rename a token.
pub fn renameToken(name: []const u8, new_name: []const u8) TokenError!void {
    const a = std.heap.page_allocator;
    const old_path = getTokenPath(a, name) catch return error.io;
    defer a.free(old_path);
    const new_path = getTokenPath(a, new_name) catch return error.io;
    defer a.free(new_path);

    // Verify old token exists
    _ = readFileAlloc(a, old_path) catch return error.token_not_found;
    // Check new name doesn't already exist
    if (readFileAlloc(a, new_path)) |_| return error.duplicate_name else |_| {}

    const z_old = a.dupeSentinel(u8, old_path, 0) catch return error.io;
    defer a.free(z_old);
    const z_new = a.dupeSentinel(u8, new_path, 0) catch return error.io;
    defer a.free(z_new);

    if (C.rename(z_old, z_new) != 0) return error.io;
}

/// Revoke all stored tokens.
pub fn revokeAllTokens() TokenError!void {
    const a = std.heap.page_allocator;
    var tokens = listTokens(a) catch return;
    defer {
        for (tokens.items) |t| {
            a.free(t.name);
            a.free(t.created_at);
        }
        tokens.deinit(a);
    }
    for (tokens.items) |t| {
        revokeToken(t.name) catch {};
    }
}

/// Extract created_at value from token file JSON content.
fn extractCreatedAt(content: []const u8) ?[]const u8 {
    const marker = "\"created_at\":";
    const start = std.mem.indexOf(u8, content, marker) orelse return null;
    const value_start = start + marker.len;
    var end = value_start;
    while (end < content.len and content[end] != ',' and content[end] != '}') : (end += 1) {}
    if (end <= value_start) return null;
    return content[value_start..end];
}

/// Extract the token secret from token file JSON content.
fn extractTokenValue(content: []const u8) ?[]const u8 {
    const marker = "\"token\":\"";
    const start = std.mem.indexOf(u8, content, marker) orelse return null;
    const value_start = start + marker.len;
    const end = std.mem.indexOfScalarPos(u8, content, value_start, '"') orelse return null;
    if (end <= value_start) return null;
    return content[value_start..end];
}

fn constantTimeEq(provided: []const u8, expected: []const u8) bool {
    if (provided.len != expected.len) return false;
    var diff: u8 = 0;
    for (provided, expected) |a, b| diff |= a ^ b;
    return diff == 0;
}

/// A login token that matched a request secret.
pub const TokenMatch = struct {
    /// Token name (owned by the caller, free with the same allocator).
    name: []u8,
    read_only: bool,
};

/// Find a login token by its secret value in `dir_path` (no HOME lookup).
/// Returns the token's name and read-only flag, or null when nothing matches.
pub fn findTokenByValueInDir(
    allocator: std.mem.Allocator,
    dir_path: []const u8,
    provided: []const u8,
) ?TokenMatch {
    if (provided.len == 0) return null;

    const z_dir = allocator.dupeSentinel(u8, dir_path, 0) catch return null;
    defer allocator.free(z_dir);
    // Use std.c's translated `struct dirent`: the hand-rolled layout used to
    // miss `d_seekoff` on macOS, so every entry name read as empty.
    const dir = std.c.opendir(z_dir.ptr) orelse return null;
    defer _ = std.c.closedir(dir);

    while (std.c.readdir(dir)) |entry| {
        const name = std.mem.sliceTo(&entry.name, 0);
        if (!std.mem.endsWith(u8, name, ".token")) continue;
        if (name.len <= ".token".len) continue;
        const token_name = name[0 .. name.len - ".token".len];
        if (!isValidTokenName(token_name)) continue;

        const path = std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_path, name }) catch continue;
        defer allocator.free(path);
        const content = readFileAlloc(allocator, path) catch continue;
        defer allocator.free(content);

        const value = extractTokenValue(content) orelse continue;
        if (!constantTimeEq(provided, value)) continue;
        return .{
            .name = allocator.dupe(u8, token_name) catch return null,
            .read_only = std.mem.indexOf(u8, content, "\"read_only\":true") != null,
        };
    }
    return null;
}

/// Find a login token by its secret value in the user token store
/// (`~/.config/zeg/tokens`). Caller frees `name`.
pub fn findTokenByValue(allocator: std.mem.Allocator, provided: []const u8) ?TokenMatch {
    const dir = getTokenDir(allocator) catch return null;
    defer allocator.free(dir);
    return findTokenByValueInDir(allocator, dir, provided);
}

/// List all stored tokens.
pub fn listTokens(allocator: std.mem.Allocator) TokenError!std.ArrayList(TokenInfo) {
    var result: std.ArrayList(TokenInfo) = .empty;
    errdefer result.deinit(allocator);

    const dir_path = getTokenDir(allocator) catch return error.io;
    defer allocator.free(dir_path);

    const z_dir = allocator.dupeSentinel(u8, dir_path, 0) catch return error.io;
    defer allocator.free(z_dir);

    const dir = std.c.opendir(z_dir.ptr) orelse return result;
    defer _ = std.c.closedir(dir);

    while (std.c.readdir(dir)) |entry| {
        const name = std.mem.sliceTo(&entry.name, 0);
        if (name.len == 0) continue;
        if (!std.mem.endsWith(u8, name, ".token")) continue;

        const token_name = name[0 .. name.len - ".token".len];
        if (token_name.len == 0) continue;

        // Read token file to get metadata
        const path = getTokenPath(allocator, token_name) catch continue;
        defer allocator.free(path);

        const content = readFileAlloc(allocator, path) catch continue;
        defer allocator.free(content);

        // Parse basic JSON
        const read_only = std.mem.indexOf(u8, content, "\"read_only\":true") != null;
        const created_at_str = extractCreatedAt(content) orelse "0";
        const created_str = allocator.dupe(u8, created_at_str) catch continue;
        defer allocator.free(created_str);

        result.append(allocator, .{
            .name = allocator.dupe(u8, token_name) catch continue,
            .created_at = allocator.dupe(u8, created_str) catch continue,
            .read_only = read_only,
        }) catch continue;
    }

    return result;
}

test "zeg utils web_authentication_tokens TokenInfo 构造" {
    const ti = TokenInfo{ .name = "my-token", .created_at = "2024-01-01", .read_only = false };
    try std.testing.expectEqualStrings("my-token", ti.name);
    try std.testing.expect(!ti.read_only);
}

test "zeg utils web_authentication_tokens isValidTokenName 拒绝路径穿越" {
    try std.testing.expect(isValidTokenName("my-token"));
    try std.testing.expect(isValidTokenName("token_1"));
    try std.testing.expect(isValidTokenName("a b"));
    try std.testing.expect(!isValidTokenName(""));
    try std.testing.expect(!isValidTokenName("."));
    try std.testing.expect(!isValidTokenName(".."));
    try std.testing.expect(!isValidTokenName("../../etc/passwd"));
    try std.testing.expect(!isValidTokenName("a/b"));
    try std.testing.expect(!isValidTokenName("a\\b"));
    try std.testing.expect(!isValidTokenName("a\nb"));
}

test "zeg utils web_authentication_tokens extractTokenValue" {
    const content = "{\"token\":\"abc123\",\"created_at\":1700000000,\"read_only\":true}";
    try std.testing.expectEqualStrings("abc123", extractTokenValue(content).?);
    try std.testing.expect(extractTokenValue("{}") == null);
    try std.testing.expectEqualStrings("1700000000", extractCreatedAt(content).?);
}

test "zeg utils web_authentication_tokens findTokenByValueInDir 匹配只读标记" {
    const allocator = std.testing.allocator;
    const Cx = struct {
        extern "c" fn time(t: ?*i64) i64;
        extern "c" fn getpid() i32;
        extern "c" fn mkdir(path: [*:0]const u8, mode: u16) i32;
        extern "c" fn unlink(path: [*:0]const u8) i32;
        extern "c" fn rmdir(path: [*:0]const u8) i32;
    };
    const dir = try std.fmt.allocPrint(
        allocator,
        "/tmp/zeg-toktest-{d}-{d}",
        .{ Cx.time(null), Cx.getpid() },
    );
    defer allocator.free(dir);
    const dir_z = try allocator.dupeSentinel(u8, dir, 0);
    defer allocator.free(dir_z);
    _ = Cx.mkdir(dir_z.ptr, 0o700);
    defer _ = Cx.rmdir(dir_z.ptr);

    const path = try std.fmt.allocPrint(allocator, "{s}/ro.token", .{dir});
    defer allocator.free(path);
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    defer _ = Cx.unlink(path_z.ptr);
    try writeFile(path, "{\"token\":\"secret-ro\",\"created_at\":1,\"read_only\":true}");

    const match = findTokenByValueInDir(allocator, dir, "secret-ro").?;
    defer allocator.free(match.name);
    try std.testing.expectEqualStrings("ro", match.name);
    try std.testing.expect(match.read_only);
    try std.testing.expect(findTokenByValueInDir(allocator, dir, "wrong") == null);
    try std.testing.expect(findTokenByValueInDir(allocator, dir, "") == null);
}

test "zeg utils web_authentication_tokens createToken 创建和清理" {
    createToken("ztest-token-01", false, "") catch {};
    revokeToken("ztest-token-01") catch {};
}

test "zeg utils web_authentication_tokens token 文件是合法 JSON 且可回读" {
    const a = std.testing.allocator;
    // A quote/backslash in the secret must not break the JSON (it is escaped).
    const content = try buildTokenFile(a, "se\"cr\\et", 1700000000, true);
    defer a.free(content);

    const parsed = try std.json.parseFromSlice(std.json.Value, a, content, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("se\"cr\\et", parsed.value.object.get("token").?.string);
    try std.testing.expectEqual(@as(i64, 1700000000), parsed.value.object.get("created_at").?.integer);
    try std.testing.expect(parsed.value.object.get("read_only").?.bool);

    // The naive extractors used by the login lookup still agree with it.
    try std.testing.expectEqualStrings("1700000000", extractCreatedAt(content).?);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"read_only\":true") != null);
}
