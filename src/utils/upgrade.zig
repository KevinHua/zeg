/// `zeg update` (alias: `zeg upgrade`) — self-update from a static release
/// directory.
///
/// The release layout is the one `packaging/make-release.sh` already produces,
/// plus a `latest.txt` next to the archives:
///
///   <base>/latest.txt                        current version, e.g. "0.1.1\n"
///   <base>/SHA256SUMS                        "<sha256>  <file>" per line
///   <base>/zeg-<version>-<os>-<arch>.tar.gz  archive with bin/zeg inside
///
/// `<base>` is `--from <url|dir>`, then `$ZEG_RELEASE_BASE_URL`, then
/// [`default_base_url`]. A plain directory path is accepted as well (air-gapped
/// installs and tests), so the same code path serves both transports.
///
/// Safety properties:
///   * the archive's SHA-256 must match `SHA256SUMS` before anything is written
///     next to the running binary;
///   * the new binary is staged as `<exe>.new` and swapped in with renames, the
///     previous one is kept as `<exe>.old` (`mv zeg.old zeg` rolls back);
///   * the download is streamed through the shared [`Downloder`] timeout, so a
///     hung mirror fails instead of blocking the command.
///
/// HTTP(S) downloads honour the usual proxy environment variables through
/// `std.http.Client.initDefaultProxies` (`https_proxy`, `HTTPS_PROXY`,
/// `all_proxy`, `ALL_PROXY` for TLS; `http_proxy`/`HTTP_PROXY` for plain HTTP),
/// including `user:password@` credentials in the URL.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const flate = std.compress.flate;
const Downloader = @import("downloader.zig").Downloader;
const logging = @import("logging.zig");
const VERSION = @import("consts.zig").VERSION;

/// Default release feed (nginx-served directory; see the productization plan).
pub const default_base_url = "https://zeg.joey.net.cn/releases";

/// Environment variable that overrides [`default_base_url`].
pub const base_url_env = "ZEG_RELEASE_BASE_URL";

/// Upper bound for the downloaded archive and the decompressed tar stream.
const max_archive_bytes: usize = 256 * 1024 * 1024;
/// Timeout for the small text files (`latest.txt`, `SHA256SUMS`).
const text_timeout_ms: u64 = 30_000;
/// Timeout for the archive download.
const archive_timeout_ms: u64 = 10 * 60 * 1000;
/// Member looked up inside the archive produced by `make-release.sh`.
const binary_member = "bin/zeg";

pub const Options = struct {
    /// Release feed: `https://…/releases`, `http://…` or a local directory.
    base: ?[]const u8 = null,
    /// Install this version instead of the one in `latest.txt`.
    version: ?[]const u8 = null,
    /// Only report the versions; never touch the file system.
    check: bool = false,
    /// Reinstall even when the latest version is already running.
    force: bool = false,
};

/// Run `zeg update`.
pub fn run(allocator: std.mem.Allocator, opts: Options) !void {
    var threaded = Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const base = try resolveBase(allocator, opts.base);
    defer allocator.free(base);

    const latest = if (opts.version) |v|
        try allocator.dupe(u8, std.mem.trim(u8, v, " \t\r\n"))
    else
        try fetchText(allocator, io, base, "latest.txt");
    defer allocator.free(latest);
    if (latest.len == 0) return error.EmptyReleaseVersion;

    const newer = compareVersions(latest, VERSION) > 0;
    if (opts.check) {
        std.debug.print(
            "zeg: current {s}, latest {s}{s}\n",
            .{ VERSION, latest, if (newer) " (update available)" else " (up to date)" },
        );
        return;
    }
    if (!newer and !opts.force) {
        std.debug.print("zeg: {s} is already the latest version ({s})\n", .{ VERSION, latest });
        return;
    }

    const asset = try assetName(allocator, latest);
    defer allocator.free(asset);
    std.debug.print("zeg: updating {s} -> {s} ({s})\n", .{ VERSION, latest, asset });

    const sums_url = try joinBase(allocator, base, "SHA256SUMS");
    defer allocator.free(sums_url);
    const sums_text = try fetchMapped(allocator, io, sums_url, text_timeout_ms, false);
    defer allocator.free(sums_text);
    const want_hex = findChecksum(sums_text, asset) orelse {
        std.debug.print("zeg: {s} has no entry for {s}\n", .{ sums_url, asset });
        return error.ChecksumMissing;
    };

    const asset_url = try joinBase(allocator, base, asset);
    defer allocator.free(asset_url);
    const archive = try fetchMapped(allocator, io, asset_url, archive_timeout_ms, true);
    defer allocator.free(archive);

    var hex_buf: [64]u8 = undefined;
    const got_hex = sha256Hex(archive, &hex_buf);
    if (!std.ascii.eqlIgnoreCase(got_hex, want_hex)) {
        std.debug.print("zeg: checksum mismatch for {s}\n  expected {s}\n  got      {s}\n", .{ asset, want_hex, got_hex });
        return error.ChecksumMismatch;
    }

    const binary = try readMemberFromTarGz(allocator, archive, binary_member);
    defer allocator.free(binary);

    const exe_path = try selfExePath(allocator, io);
    defer allocator.free(exe_path);
    installBinary(io, exe_path, binary) catch |err| {
        std.debug.print(
            "zeg: cannot replace {s}: {}\n" ++
                "     (re-run with sudo, or extract {s} and install bin/zeg manually)\n",
            .{ exe_path, err, asset },
        );
        return err;
    };

    std.debug.print(
        "zeg: installed {s}\n" ++
            "     previous binary kept as {s}.old (rollback: mv {s}.old {s})\n" ++
            "     running sessions keep using the old process; new clients get {s}\n",
        .{ latest, exe_path, exe_path, exe_path, latest },
    );
}

// ---------------------------------------------------------------------------
// Release feed
// ---------------------------------------------------------------------------

/// `--from` / `$ZEG_RELEASE_BASE_URL` / [`default_base_url`], without a
/// trailing slash (owned).
fn resolveBase(allocator: std.mem.Allocator, explicit: ?[]const u8) ![]u8 {
    const env_base = std.c.getenv(base_url_env);
    const raw = explicit orelse (if (env_base) |v| std.mem.span(v) else default_base_url);
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const no_tail = std.mem.trimEnd(u8, trimmed, "/");
    return allocator.dupe(u8, if (no_tail.len > 0) no_tail else raw);
}

fn isRemote(location: []const u8) bool {
    return std.mem.startsWith(u8, location, "http://") or std.mem.startsWith(u8, location, "https://");
}

fn joinBase(allocator: std.mem.Allocator, base: []const u8, path: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, path });
}

/// Read a small text file from the feed and trim the trailing whitespace.
fn fetchText(allocator: std.mem.Allocator, io: Io, base: []const u8, path: []const u8) ![]u8 {
    const location = try joinBase(allocator, base, path);
    defer allocator.free(location);
    const raw = try fetchMapped(allocator, io, location, text_timeout_ms, false);
    defer allocator.free(raw);
    const text = std.mem.trim(u8, raw, " \t\r\n");
    return allocator.dupe(u8, text);
}

/// Fetch `location` (URL or local path) into memory only. `binary` skips the
/// UTF-8 validation the downloader applies to text payloads (layouts etc.),
/// which would reject a `.tar.gz` body.
///
/// Public so other release installers (`zeg web --install` fetching frpc) share
/// one download path, proxy handling and timeout behaviour.
pub fn fetchMapped(allocator: std.mem.Allocator, io: Io, location: []const u8, timeout_ms: u64, binary: bool) ![]u8 {
    if (!isRemote(location)) {
        return Io.Dir.cwd().readFileAlloc(io, location, allocator, .limited(max_archive_bytes));
    }

    const cache_dir = try cacheDir(allocator);
    defer allocator.free(cache_dir);
    var dl = try Downloader.init(allocator, cache_dir);
    defer dl.deinit();
    return if (binary)
        dl.downloadBinaryWithoutCache(location, timeout_ms)
    else
        dl.downloadWithoutCache(location, timeout_ms);
}

/// Scratch directory for the downloader (it needs one even when every request
/// bypasses the on-disk cache).
fn cacheDir(allocator: std.mem.Allocator) ![]u8 {
    const tmp = std.c.getenv("TMPDIR");
    const root = if (tmp) |v| std.mem.span(v) else "/tmp";
    const trimmed = std.mem.trimEnd(u8, root, "/");
    return std.fmt.allocPrint(allocator, "{s}/zeg-update", .{if (trimmed.len > 0) trimmed else "/tmp"});
}

/// Archive name for this platform, matching `packaging/make-release.sh`.
///
/// Linux builds are published per libc, and the *default* (unsuffixed) one is
/// the static musl build: `zeg-<version>-linux-<arch>.tar.gz`. A glibc build
/// updates itself with the explicit `-gnu` archive, so it never downloads a
/// binary linked against a different libc, and the static build keeps working
/// on both musl and glibc hosts.
pub fn assetName(allocator: std.mem.Allocator, version: []const u8) ![]u8 {
    const os_name = switch (builtin.os.tag) {
        .linux => "linux",
        .macos => "macos",
        else => return error.UnsupportedOperatingSystem,
    };
    const arch_name = switch (builtin.cpu.arch) {
        .x86_64 => "x86_64",
        .aarch64 => "aarch64",
        else => return error.UnsupportedArchitecture,
    };
    // Static musl is the default package and has no suffix; only the
    // dynamically linked glibc build says which libc it needs.
    const libc_suffix = if (builtin.os.tag == .linux and !builtin.abi.isMusl()) "-gnu" else "";
    return std.fmt.allocPrint(allocator, "zeg-{s}-{s}-{s}{s}.tar.gz", .{ version, os_name, arch_name, libc_suffix });
}

// ---------------------------------------------------------------------------
// Checksums
// ---------------------------------------------------------------------------

/// Hex SHA-256 of `data` (lowercase, as printed by `sha256sum`).
pub fn sha256Hex(data: []const u8, out: *[64]u8) []const u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return std.fmt.bufPrint(out, "{x}", .{&digest}) catch unreachable;
}

/// Hex digest of `file_name` in a `SHA256SUMS` file (`<hex>  <name>` or
/// `<hex> *<name>`), or null when the file has no entry for it.
pub fn findChecksum(sums: []const u8, file_name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, sums, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        // "<hex><space>[ *]<name>"
        const split = std.mem.indexOfAny(u8, line, " \t") orelse continue;
        const hex = line[0..split];
        if (hex.len != 64) continue;
        var rest = std.mem.trimStart(u8, line[split..], " \t");
        if (rest.len > 0 and (rest[0] == '*' or rest[0] == ' ')) rest = rest[1..];
        if (std.mem.eql(u8, rest, file_name)) return hex;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Version comparison
// ---------------------------------------------------------------------------

const ParsedVersion = struct {
    parts: [4]u64 = .{ 0, 0, 0, 0 },
    count: usize = 0,
    /// `1.2.3-rc1` sorts before `1.2.3`.
    pre_release: bool = false,
};

fn parseVersion(raw: []const u8) ParsedVersion {
    var v = std.mem.trim(u8, raw, " \t\r\n");
    if (v.len > 0 and (v[0] == 'v' or v[0] == 'V')) v = v[1..];

    var out = ParsedVersion{};
    var i: usize = 0;
    while (i < v.len and out.count < out.parts.len) {
        if (!std.ascii.isDigit(v[i])) {
            out.pre_release = v[i] == '-' or v[i] == '+' or v[i] == '.';
            break;
        }
        var value: u64 = 0;
        while (i < v.len and std.ascii.isDigit(v[i])) : (i += 1) {
            value = value *| 10 +| v[i] - '0';
        }
        out.parts[out.count] = value;
        out.count += 1;
        if (i < v.len and v[i] == '.') {
            i += 1;
            continue;
        }
        if (i < v.len) out.pre_release = true; // "-rc1", "+build"
        break;
    }
    return out;
}

/// Compare dot-separated versions: negative when `a < b`, zero when equal,
/// positive when `a > b`. Prefix `v` and trailing suffixes are tolerated.
pub fn compareVersions(a: []const u8, b: []const u8) i32 {
    const pa = parseVersion(a);
    const pb = parseVersion(b);
    const n = @max(pa.count, pb.count);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (pa.parts[i] < pb.parts[i]) return -1;
        if (pa.parts[i] > pb.parts[i]) return 1;
    }
    if (pa.pre_release == pb.pre_release) return 0;
    return if (pa.pre_release) -1 else 1;
}

// ---------------------------------------------------------------------------
// Archive handling
// ---------------------------------------------------------------------------

/// Decompress a `.tar.gz` archive holding the release tree and return a copy of
/// `member` (e.g. `bin/zeg`).
pub fn readMemberFromTarGz(allocator: std.mem.Allocator, archive: []const u8, member: []const u8) ![]u8 {
    var gz_reader = Io.Reader.fixed(archive);
    var window: [flate.max_window_len]u8 = undefined;
    var decompress = flate.Decompress.init(&gz_reader, .gzip, &window);

    const tar_bytes = decompress.reader.allocRemaining(allocator, .limited(max_archive_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.CorruptArchive,
    };
    defer allocator.free(tar_bytes);

    var tar_reader = Io.Reader.fixed(tar_bytes);
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    var it = std.tar.Iterator.init(&tar_reader, .{
        .file_name_buffer = &name_buf,
        .link_name_buffer = &link_buf,
    });

    while (it.next() catch return error.CorruptArchive) |entry| {
        if (entry.kind != .file) continue;
        const matches = std.mem.eql(u8, entry.name, member) or
            (std.mem.endsWith(u8, entry.name, member) and
                entry.name.len > member.len and
                entry.name[entry.name.len - member.len - 1] == '/');
        if (!matches) continue;
        if (entry.size == 0 or entry.size > max_archive_bytes) return error.EmptyBinary;
        return it.reader.readAllocAll(allocator, @intCast(entry.size)) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.CorruptArchive,
        };
    }
    return error.BinaryNotFound;
}

/// Absolute path of the running executable (`/proc/self/exe` on Linux,
/// `_NSGetExecutablePath` on macOS).
fn selfExePath(allocator: std.mem.Allocator, io: Io) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    switch (builtin.os.tag) {
        .linux => {
            const n = try Io.Dir.readLinkAbsolute(io, "/proc/self/exe", &buf);
            return allocator.dupe(u8, buf[0..n]);
        },
        .macos => {
            var path_buf: [std.fs.max_path_bytes]u8 = undefined;
            var len: u32 = path_buf.len;
            if (std.c._NSGetExecutablePath(&path_buf, &len) != 0) return error.NameTooLong;
            const path = std.mem.sliceTo(&path_buf, 0);
            const n = try Io.Dir.realPathFileAbsolute(io, path, &buf);
            return allocator.dupe(u8, buf[0..n]);
        },
        else => return error.UnsupportedOperatingSystem,
    }
}

/// Replace the running executable with `data`, keeping the previous one as
/// `<exe>.old`. The swap uses renames only, so a crash leaves either the old or
/// the new binary in place, never a half-written one.
fn installBinary(io: Io, exe_path: []const u8, data: []const u8) !void {
    var staged_buf: [std.fs.max_path_bytes]u8 = undefined;
    const staged = try std.fmt.bufPrint(&staged_buf, "{s}.new", .{exe_path});
    var backup_buf: [std.fs.max_path_bytes]u8 = undefined;
    const backup = try std.fmt.bufPrint(&backup_buf, "{s}.old", .{exe_path});

    const exe_permissions: Io.File.Permissions = if (builtin.os.tag == .windows) .default_file else @enumFromInt(0o755);
    {
        const file = try Io.Dir.createFileAbsolute(io, staged, .{ .truncate = true, .permissions = exe_permissions });
        errdefer Io.Dir.deleteFileAbsolute(io, staged) catch {};
        file.writeStreamingAll(io, data) catch |err| {
            file.close(io);
            Io.Dir.deleteFileAbsolute(io, staged) catch {};
            return err;
        };
        file.close(io);
    }
    errdefer Io.Dir.deleteFileAbsolute(io, staged) catch {};

    // Replace an older backup, then rotate: exe -> exe.old, exe.new -> exe.
    Io.Dir.deleteFileAbsolute(io, backup) catch {};
    try Io.Dir.renameAbsolute(exe_path, backup, io);
    Io.Dir.renameAbsolute(staged, exe_path, io) catch |err| {
        Io.Dir.renameAbsolute(backup, exe_path, io) catch {};
        return err;
    };
    logging.log(.info, "update", "installed new binary at {s}", .{exe_path});
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "zeg utils upgrade compareVersions 数字分段与预发布排序" {
    try std.testing.expectEqual(@as(i32, 0), compareVersions("0.1.0", "0.1.0"));
    try std.testing.expectEqual(@as(i32, 0), compareVersions("v0.1.0", "0.1"));
    try std.testing.expectEqual(@as(i32, 0), compareVersions("1.2", "1.2.0"));
    try std.testing.expectEqual(@as(i32, -1), compareVersions("0.1.0", "0.1.1"));
    try std.testing.expectEqual(@as(i32, 1), compareVersions("0.2", "0.1.9"));
    try std.testing.expectEqual(@as(i32, 1), compareVersions("1.0.0", "0.99.99"));
    // Pre-release sorts before the corresponding release...
    try std.testing.expectEqual(@as(i32, -1), compareVersions("1.2.3-rc1", "1.2.3"));
    try std.testing.expectEqual(@as(i32, 1), compareVersions("1.2.3", "1.2.3-rc1"));
    // ...and build metadata does not matter for ordering up to the release.
    try std.testing.expectEqual(@as(i32, 1), compareVersions("1.2.4", "1.2.3+build7"));
}

test "zeg utils upgrade findChecksum 解析 SHA256SUMS" {
    const sums =
        \\# generated by make-release.sh
        \\6f1c8f0c9f7c2c5b7d3d8a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f  zeg-0.1.1-linux-x86_64.tar.gz
        \\ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789  *zeg-0.1.1-macos-aarch64.tar.gz
        \\
    ;
    const linux = findChecksum(sums, "zeg-0.1.1-linux-x86_64.tar.gz");
    try std.testing.expectEqualStrings("6f1c8f0c9f7c2c5b7d3d8a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f", linux.?);
    const macos = findChecksum(sums, "zeg-0.1.1-macos-aarch64.tar.gz");
    try std.testing.expectEqualStrings("ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789", macos.?);
    try std.testing.expect(findChecksum(sums, "zeg-9.9.9-linux-x86_64.tar.gz") == null);
    // A checksum line for a longer name must not match a shorter one.
    try std.testing.expect(findChecksum(sums, "zeg-0.1.1-linux-x86_64.tar.gz.part") == null);
}

test "zeg utils upgrade assetName 与发布脚本命名一致" {
    const name = try assetName(std.testing.allocator, "0.1.1");
    defer std.testing.allocator.free(name);
    const os_name = switch (builtin.os.tag) {
        .linux => "linux",
        .macos => "macos",
        else => return error.SkipZigTest,
    };
    const arch_name = switch (builtin.cpu.arch) {
        .x86_64 => "x86_64",
        .aarch64 => "aarch64",
        else => return error.SkipZigTest,
    };
    const libc_suffix = if (builtin.os.tag == .linux and !builtin.abi.isMusl()) "-gnu" else "";
    const expected = try std.fmt.allocPrint(std.testing.allocator, "zeg-0.1.1-{s}-{s}{s}.tar.gz", .{ os_name, arch_name, libc_suffix });
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, name);
}

test "zeg utils upgrade readMemberFromTarGz 取出 bin/zeg" {
    const alloc = std.testing.allocator;
    const payload = "fake zeg binary\n";
    const tar_bytes = try makeTar(alloc, &.{
        .{ .name = "zeg-9.9.9-linux-x86_64/README.md", .data = "readme\n" },
        .{ .name = "zeg-9.9.9-linux-x86_64/bin/zeg", .data = payload },
        .{ .name = "zeg-9.9.9-linux-x86_64/share/zeg/index.html", .data = "<html></html>\n" },
    });
    defer alloc.free(tar_bytes);
    const gz = try gzip(alloc, tar_bytes);
    defer alloc.free(gz);

    const bin = try readMemberFromTarGz(alloc, gz, binary_member);
    defer alloc.free(bin);
    try std.testing.expectEqualStrings(payload, bin);

    // A missing member is an error, not an empty success.
    try std.testing.expectError(error.BinaryNotFound, readMemberFromTarGz(alloc, gz, "bin/other"));
}

test "zeg utils upgrade sha256Hex 与已知向量一致" {
    var buf: [64]u8 = undefined;
    const empty = sha256Hex("", &buf);
    try std.testing.expectEqualStrings("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", empty);
    const abc = sha256Hex("abc", &buf);
    try std.testing.expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", abc);
}

// ---------------------------------------------------------------------------
// Test helpers: build a tar archive and gzip it (release archives are .tar.gz)
// ---------------------------------------------------------------------------

const TarEntry = struct { name: []const u8, data: []const u8 };

fn makeTar(allocator: std.mem.Allocator, entries: []const TarEntry) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    for (entries) |entry| {
        var header: [512]u8 = @splat(0);
        @memcpy(header[0..entry.name.len], entry.name);
        @memcpy(header[100..108], "0000755\x00");
        @memcpy(header[108..116], "0000000\x00");
        @memcpy(header[116..124], "0000000\x00");
        _ = std.fmt.bufPrint(header[124..136], "{o:0>11}\x00", .{entry.data.len}) catch unreachable;
        @memcpy(header[136..148], "00000000000\x00");
        @memset(header[148..156], ' '); // checksum placeholder
        header[156] = '0'; // regular file
        @memcpy(header[257..263], "ustar\x00");
        @memcpy(header[263..265], "00");

        var sum: u32 = 0;
        for (header) |b| sum += b;
        _ = std.fmt.bufPrint(header[148..156], "{o:0>6}\x00 ", .{sum}) catch unreachable;

        try out.appendSlice(allocator, &header);
        try out.appendSlice(allocator, entry.data);
        const padding = (512 - entry.data.len % 512) % 512;
        try out.appendNTimes(allocator, 0, padding);
    }
    // Two zero blocks terminate the archive.
    try out.appendNTimes(allocator, 0, 1024);
    return out.toOwnedSlice(allocator);
}

fn gzip(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    // `Compress.init` needs a writer with a buffer already attached.
    var allocating = try Io.Writer.Allocating.initCapacity(allocator, 64 * 1024);
    errdefer allocating.deinit();

    var window: [flate.max_window_len]u8 = undefined;
    var compress = try flate.Compress.init(&allocating.writer, &window, .gzip, .default);
    try compress.writer.writeAll(data);
    try compress.finish();
    return allocating.toOwnedSlice();
}
