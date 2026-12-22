/// frp client (`frpc`) bootstrapping for `zeg web --install`.
///
/// One command should take a machine from "no tunnel client" to "gateway
/// reachable through frps", so this module does three things:
///
///   1. install `frpc` — Homebrew (`brew install frpc`) on macOS when
///      available, otherwise the official release archive from
///      `https://github.com/fatedier/frp/releases`, SHA-256 verified against
///      `frp_sha256_checksums.txt`;
///   2. render/write `frpc.toml` with the `zeg-web` TCP proxy that forwards a
///      local `zeg web --serve` gateway to the relay (`serverAddr`,
///      `serverPort`, `auth.token`, `localPort`, `remotePort`);
///   3. switch on the gateway defaults in `config.kdl`
///      (`web_bind_ip`/`web_bind_port`) so `zeg web --serve` binds exactly the
///      address the proxy forwards to.
///
/// Nothing here starts a daemon: the caller prints the next steps (the
/// systemd/launchd template from `packaging/`, then `zeg web --serve`).
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const upgrade = @import("upgrade.zig");
const setup = @import("setup.zig");

/// Version used when the GitHub API is unreachable, `--frp-from` points at a
/// local mirror (laid out per version), or `--dry-run` is in effect.
pub const default_version = "0.72.0";

/// Oldest `frpc` that can run the hosted tunnel.
///
/// frp 0.52.0 is the first release with the v1 (TOML/YAML/JSON) configuration
/// format; older clients only read `frpc.ini` and reject the generated
/// `frpc.toml` (`invalid configuration file, not found [common] section`).
/// Tested end to end against our frps 0.72.0 (orginally 2026-11-23):
///   0.52.0 / 0.58.1 / 0.61.1 / 0.64.0 / 0.67.0 / 0.72.0 → login, proxy,
///   HTTP 200 and WS 101 all work, and `metadatas.token` is validated by the
///   frps auth plugin (a wrong token is rejected).
pub const min_supported_version = "0.52.0";

/// What frps runs (and what `zeg web --install` fetches by default). An
/// older-but-supported client (>= [`min_supported_version`]) is reused as-is,
/// silently: it works, so nothing nags the user to upgrade.
pub const recommended_version = default_version;

/// Compatibility alias: callers that just need "is this acceptable".
pub const required_version = min_supported_version;

/// `1.2.3` (leading `v` and a `-pre`/`+build` suffix tolerated).
const Semver = struct { major: u32, minor: u32, patch: u32 };

fn parseSemver(text: []const u8) ?Semver {
    var rest = std.mem.trim(u8, text, " \t\r\n");
    if (rest.len > 0 and (rest[0] == 'v' or rest[0] == 'V')) rest = rest[1..];
    var it = std.mem.splitScalar(u8, rest, '.');
    const major = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
    const minor = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
    var patch_text = it.next() orelse return null;
    if (std.mem.indexOfAny(u8, patch_text, "-+")) |cut| patch_text = patch_text[0..cut];
    const patch = std.fmt.parseInt(u32, patch_text, 10) catch return null;
    return .{ .major = major, .minor = minor, .patch = patch };
}

fn atLeast(have: []const u8, want: []const u8) bool {
    const h = parseSemver(have) orelse return false;
    const r = parseSemver(want) orelse return false;
    if (h.major != r.major) return h.major > r.major;
    if (h.minor != r.minor) return h.minor > r.minor;
    return h.patch >= r.patch;
}

/// True when `have` can run the tunnel (>= [`min_supported_version`]).
pub fn versionSupported(have: []const u8) bool {
    return atLeast(have, min_supported_version);
}

/// True when `have` matches the relay version (>= [`recommended_version`]).
pub fn versionRecommended(have: []const u8) bool {
    return atLeast(have, recommended_version);
}

/// GitHub API endpoint used to resolve "latest" (`tag_name` → `v0.72.0`).
pub const latest_api = "https://api.github.com/repos/fatedier/frp/releases/latest";

/// Release download prefix; the base for a version is `<releases_base>/v<ver>`.
pub const releases_base = "https://github.com/fatedier/frp/releases/download";

/// Checksum file published next to every archive.
pub const checksums_file = "frp_sha256_checksums.txt";

/// Name of the proxy block written into `frpc.toml`.
pub const proxy_name = "zeg-web";

const text_timeout_ms: u64 = 30_000;
/// The frp archive is ~15 MB (the whole frp+frps toolchain), 12x a zeg
/// release: a 10 min budget like `zeg update` is not enough on a slow uplink
/// (~30 KB/s takes over 8 minutes), so allow 20.
const archive_timeout_ms: u64 = 20 * 60 * 1000;
/// Upper bound for a config/checksum text file.
const max_text_bytes: usize = 1024 * 1024;

// ---------------------------------------------------------------------------
// Platform / asset naming
// ---------------------------------------------------------------------------

/// `linux`/`darwin` plus the Go architecture name frp uses in its assets
/// (`amd64`, `arm64`, `arm`, ...).
pub const Platform = struct { os: []const u8, arch: []const u8 };

/// Platform tag for the release assets of the running build.
pub fn platform() !Platform {
    const os = switch (builtin.os.tag) {
        .linux => "linux",
        .macos => "darwin",
        else => return error.UnsupportedOperatingSystem,
    };
    const arch = switch (builtin.cpu.arch) {
        .x86_64 => "amd64",
        .aarch64 => "arm64",
        .arm, .armeb, .thumb, .thumbeb => "arm",
        .riscv64 => "riscv64",
        .loongarch64 => "loong64",
        .mips64el => "mips64le",
        .mipsel => "mipsle",
        .mips64 => "mips64",
        .mips => "mips",
        .x86 => "386",
        else => return error.UnsupportedCpuArchitecture,
    };
    return .{ .os = os, .arch = arch };
}

fn trimVersion(version: []const u8) []const u8 {
    const t = std.mem.trim(u8, version, " \t\r\n");
    return if (t.len > 0 and (t[0] == 'v' or t[0] == 'V')) t[1..] else t;
}

/// Release archive name in frp's spelling: `frp_<version>_<os>_<arch>.tar.gz`.
pub fn assetName(allocator: std.mem.Allocator, version: []const u8) ![]u8 {
    const p = try platform();
    return std.fmt.allocPrint(allocator, "frp_{s}_{s}_{s}.tar.gz", .{ trimVersion(version), p.os, p.arch });
}

/// Path of the client binary inside the archive (`frp_0.72.0_linux_amd64/frpc`).
pub fn archiveMember(allocator: std.mem.Allocator, version: []const u8) ![]u8 {
    const p = try platform();
    return std.fmt.allocPrint(allocator, "frp_{s}_{s}_{s}/frpc", .{ trimVersion(version), p.os, p.arch });
}

/// Extract `tag_name` from the GitHub "latest release" JSON, without the
/// leading `v`. Null when the payload is not a release description.
pub fn parseLatestTag(json: []const u8) ?[]const u8 {
    const key = "\"tag_name\"";
    const at = std.mem.indexOf(u8, json, key) orelse return null;
    var i = at + key.len;
    while (i < json.len and (json[i] == ' ' or json[i] == '\t' or json[i] == ':')) i += 1;
    if (i >= json.len or json[i] != '"') return null;
    i += 1;
    const start = i;
    while (i < json.len and json[i] != '"') i += 1;
    if (i >= json.len or i == start) return null;
    const tag = trimVersion(json[start..i]);
    return if (tag.len == 0) null else tag;
}

// ---------------------------------------------------------------------------
// Install
// ---------------------------------------------------------------------------

pub const InstallOptions = struct {
    /// `--frp-version`; null = query the GitHub API for the latest release.
    version: ?[]const u8 = null,
    /// `--frp-from <dir|url>`: release directory holding the archive and
    /// `frp_sha256_checksums.txt` (mirror / air-gapped installs).
    from: ?[]const u8 = null,
    /// `--frp-bin <PATH>`: where to put the `frpc` binary.
    bin_path: ?[]const u8 = null,
    /// `--frp-no-brew`: never use Homebrew, always the release archive.
    no_brew: bool = false,
    /// `--force`: reinstall even when `frpc` is already present.
    force: bool = false,
    /// `--dry-run`: report the plan, touch nothing and stay offline.
    dry_run: bool = false,
};

pub const Method = enum { brew, archive, existing };

pub const InstallResult = struct {
    /// Absolute path of the installed `frpc` (owned).
    bin_path: []u8,
    /// Version that was installed (owned).
    version: []u8,
    method: Method,

    pub fn deinit(self: InstallResult, allocator: std.mem.Allocator) void {
        allocator.free(self.bin_path);
        allocator.free(self.version);
    }
};

/// Directory the `frpc` binary goes to when `--frp-bin` is not given:
/// `/usr/local/bin` for root, `$XDG_BIN_HOME` or `~/.local/bin` otherwise (the
/// same convention as `packaging/install.sh`).
pub fn defaultBinDir(allocator: std.mem.Allocator) ![]u8 {
    if (std.c.getuid() == 0) return allocator.dupe(u8, "/usr/local/bin");
    if (std.c.getenv("XDG_BIN_HOME")) |v| {
        const s = std.mem.span(v);
        if (s.len > 0) return allocator.dupe(u8, s);
    }
    const home = std.c.getenv("HOME") orelse return allocator.dupe(u8, "/usr/local/bin");
    return std.fmt.allocPrint(allocator, "{s}/.local/bin", .{std.mem.span(home)});
}

/// Install `frpc` and return where it ended up.
///
/// The archive path verifies SHA-256 before anything is written to the target,
/// and stages through `<path>.new` + rename, so a failed install never leaves a
/// truncated binary behind.
pub fn install(
    allocator: std.mem.Allocator,
    io: Io,
    opts: InstallOptions,
) !InstallResult {
    const target = try resolveTargetPath(allocator, opts);
    errdefer allocator.free(target);

    if (opts.dry_run) {
        const version = if (opts.version) |v|
            try allocator.dupe(u8, trimVersion(v))
        else if (opts.from != null)
            try allocator.dupe(u8, default_version)
        else
            try allocator.dupe(u8, default_version);
        return .{ .bin_path = target, .version = version, .method = .archive };
    }

    // Only fall back to Homebrew when the user did not pin a binary path,
    // release source or version: those flags mean "install exactly this".
    const explicit_release = opts.bin_path != null or opts.from != null or opts.version != null;
    if (builtin.os.tag == .macos and !opts.no_brew and !explicit_release) {
        if (try installViaBrew(allocator, opts)) |result| {
            allocator.free(target);
            return result;
        }
    }

    // Reuse a compatible frpc already sitting at the target (<bin dir>/frpc)
    // instead of downloading ~15 MB again on every `--login`. An older one is
    // replaced: the hosted tunnel requires >= required_version.
    // Reuse whatever is already at the target path when the user did not ask
    // for a specific release (`--frp-version`/`--frp-from`) or a reinstall
    // (`--frp-force`); `--frp-bin` only says *where*, not *which version*.
    if (!opts.force and opts.version == null and opts.from == null) {
        if (Io.Dir.accessAbsolute(io, target, .{})) |_| {
            if (frpcVersion(allocator, target)) |v| {
                defer allocator.free(v);
                if (versionSupported(v)) {
                    // Supported (>= 0.52): reuse it silently - a client older
                    // than the relay works, so no version note and no forced
                    // 15 MB download.
                    return .{
                        .bin_path = target,
                        .version = try allocator.dupe(u8, v),
                        .method = .existing,
                    };
                }
                std.debug.print(
                    "zeg web: {s} is frpc {s}, which cannot read the tunnel config; installing {s}\n",
                    .{ target, v, recommended_version },
                );
            }
        } else |_| {}
    }

    const version = try resolveVersion(allocator, io, opts);
    errdefer allocator.free(version);

    const archive_name = try assetName(allocator, version);
    defer allocator.free(archive_name);
    const member = try archiveMember(allocator, version);
    defer allocator.free(member);

    const base = try resolveBase(allocator, opts, version);
    defer allocator.free(base);

    const sums_url = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, checksums_file });
    defer allocator.free(sums_url);
    const sums = try upgrade.fetchMapped(allocator, io, sums_url, text_timeout_ms, false);
    defer allocator.free(sums);
    const want_hex = upgrade.findChecksum(sums, archive_name) orelse {
        std.debug.print("zeg web: {s} has no entry for {s}\n", .{ sums_url, archive_name });
        return error.ChecksumMissing;
    };

    std.debug.print("zeg web: downloading {s} (about 15 MB)\n", .{archive_name});
    const archive_url = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, archive_name });
    defer allocator.free(archive_url);
    const archive = try upgrade.fetchMapped(allocator, io, archive_url, archive_timeout_ms, true);
    defer allocator.free(archive);

    var hex_buf: [64]u8 = undefined;
    const got_hex = upgrade.sha256Hex(archive, &hex_buf);
    if (!std.ascii.eqlIgnoreCase(got_hex, want_hex)) {
        std.debug.print(
            "zeg web: checksum mismatch for {s}\n  expected {s}\n  got      {s}\n",
            .{ archive_name, want_hex, got_hex },
        );
        return error.ChecksumMismatch;
    }

    const binary = try upgrade.readMemberFromTarGz(allocator, archive, member);
    defer allocator.free(binary);

    try installBinary(allocator, io, target, binary);

    // Verify what is actually on disk: a wrapper/alias at the target path must
    // not silently keep the old version in place.
    if (frpcVersion(allocator, target)) |probed| {
        defer allocator.free(probed);
        if (!versionSupported(probed)) {
            std.debug.print(
                "zeg web: {s} reports frpc {s} after install; {s}+ is required\n",
                .{ target, probed, required_version },
            );
            return error.FrpcTooOld;
        }
    }

    // A different `frpc` earlier on PATH (e.g. /usr/local/bin) would still be
    // picked by a bare `frpc -c ...`; say so instead of leaving a broken loop.
    warnIfPathFrpcIsOlder(allocator, target);

    return .{ .bin_path = target, .version = version, .method = .archive };
}

/// `--frp-bin`, or `<default bin dir>/frpc`.
fn resolveTargetPath(allocator: std.mem.Allocator, opts: InstallOptions) ![]u8 {
    if (opts.bin_path) |p| return allocator.dupe(u8, p);
    const dir = try defaultBinDir(allocator);
    defer allocator.free(dir);
    return std.fmt.allocPrint(allocator, "{s}/frpc", .{dir});
}

/// Base directory (or URL) containing the archive and the checksum file.
fn resolveBase(allocator: std.mem.Allocator, opts: InstallOptions, version: []const u8) ![]u8 {
    if (opts.from) |raw| {
        const trimmed = std.mem.trimEnd(u8, std.mem.trim(u8, raw, " \t\r\n"), "/");
        return allocator.dupe(u8, if (trimmed.len > 0) trimmed else raw);
    }
    return std.fmt.allocPrint(allocator, "{s}/v{s}", .{ releases_base, version });
}

/// `--frp-version`, else the GitHub "latest" tag, else [`default_version`].
fn resolveVersion(allocator: std.mem.Allocator, io: Io, opts: InstallOptions) ![]u8 {
    if (opts.version) |v| {
        const trimmed = trimVersion(v);
        if (trimmed.len == 0) return error.InvalidVersion;
        return allocator.dupe(u8, trimmed);
    }
    // A local mirror is laid out per version; asking GitHub for "latest" would
    // pick a version the mirror does not have.
    if (opts.from) |from| {
        if (!std.mem.startsWith(u8, from, "http://") and !std.mem.startsWith(u8, from, "https://")) {
            return allocator.dupe(u8, default_version);
        }
    }

    const body = upgrade.fetchMapped(allocator, io, latest_api, text_timeout_ms, false) catch |err| {
        std.debug.print(
            "zeg web: could not query {s} ({}) - falling back to frpc {s}\n",
            .{ latest_api, err, default_version },
        );
        return allocator.dupe(u8, default_version);
    };
    defer allocator.free(body);
    const tag = parseLatestTag(body) orelse {
        std.debug.print("zeg web: unexpected release feed; falling back to frpc {s}\n", .{default_version});
        return allocator.dupe(u8, default_version);
    };
    return allocator.dupe(u8, tag);
}

/// `brew install frpc` when Homebrew is available. Returns null (after
/// explaining why) so the caller falls back to the release archive.
fn installViaBrew(allocator: std.mem.Allocator, opts: InstallOptions) !?InstallResult {
    if (!commandExists(allocator, "brew")) return null;

    if (commandExists(allocator, "frpc") and !opts.force and opts.bin_path == null) {
        const path = which(allocator, "frpc") orelse return null;
        if (frpcVersion(allocator, path)) |version| {
            defer allocator.free(version);
            if (versionSupported(version)) {
                return .{
                    .bin_path = path,
                    .version = try allocator.dupe(u8, version),
                    .method = .existing,
                };
            }
            std.debug.print(
                "zeg web: frpc {s} at {s} cannot run the tunnel (needs {s}+); installing {s}\n",
                .{ version, path, min_supported_version, recommended_version },
            );
        }
        allocator.free(path);
    }

    std.debug.print(
        "zeg web: installing frpc with Homebrew (brew {s} frpc)\n",
        .{if (opts.force) "reinstall" else "install"},
    );
    const brew_cmd = if (opts.force) "brew reinstall frpc </dev/null 2>&1" else "brew install frpc </dev/null 2>&1";
    const out = runShell(allocator, brew_cmd) orelse {
        std.debug.print("zeg web: 'brew install frpc' could not run; using the release archive\n", .{});
        return null;
    };
    defer allocator.free(out);

    const path = which(allocator, "frpc") orelse {
        std.debug.print("zeg web: Homebrew did not put frpc on PATH:\n{s}\n", .{out});
        return null;
    };
    errdefer allocator.free(path);
    const version = frpcVersion(allocator, path) orelse try allocator.dupe(u8, "unknown");
    return .{ .bin_path = path, .version = version, .method = .brew };
}

/// `<path> --version` → `0.72.0` (frp prints the bare version).
fn frpcVersion(allocator: std.mem.Allocator, path: []const u8) ?[]u8 {
    const quoted = shellQuote(allocator, path) catch return null;
    defer allocator.free(quoted);
    const cmd = std.fmt.allocPrint(allocator, "{s} --version 2>/dev/null", .{quoted}) catch return null;
    defer allocator.free(cmd);
    const out = runShell(allocator, cmd) orelse return null;
    defer allocator.free(out);
    const trimmed = std.mem.trim(u8, out, " \t\r\n");
    if (trimmed.len == 0) return null;
    var it = std.mem.tokenizeAny(u8, trimmed, " \t\r\n");
    var last: ?[]const u8 = null;
    while (it.next()) |tok| last = tok;
    const tok = last orelse return null;
    return allocator.dupe(u8, tok) catch null;
}

/// Write `data` to `path` (mode 0755) through `<path>.new` + rename, so an
/// interrupted install cannot leave a half-written executable in place.
fn installBinary(allocator: std.mem.Allocator, io: Io, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir| {
        if (dir.len > 0) try Io.Dir.cwd().createDirPath(io, dir);
    }

    const staged = try std.fmt.allocPrint(allocator, "{s}.new", .{path});
    defer allocator.free(staged);
    {
        const file = try Io.Dir.createFileAbsolute(io, staged, .{
            .truncate = true,
            .permissions = @fromBackingInt(@intCast(0o755)),
        });
        file.writeStreamingAll(io, data) catch |err| {
            file.close(io);
            Io.Dir.deleteFileAbsolute(io, staged) catch {};
            return err;
        };
        file.close(io);
    }
    errdefer Io.Dir.deleteFileAbsolute(io, staged) catch {};
    try Io.Dir.renameAbsolute(staged, path, io);
}

// ---------------------------------------------------------------------------
// frpc.toml (the zeg tunnel)
// ---------------------------------------------------------------------------

/// Proxy type written into frpc.toml.
///
///   `tcp`  — historical default: frps listens on a public `remotePort`.
///   `http` — vhost mode: frps routes by `Host` + path prefix (`locations`),
///            which is how one host serves many tenants
///            (`zeg.joey.net.cn/user/<uid>/`, see
///            `docs/zeg-web-path-multi-tenant.md` in the parent repo).
pub const Mode = enum { tcp, http };

pub const Tunnel = struct {
    mode: Mode = .tcp,
    server_addr: []const u8,
    server_port: u16 = 7000,
    token: []const u8,
    /// Address frpc dials for the local gateway. Keep it equal to the gateway's
    /// bind address (see [`localDialIp`]), never the wildcard address.
    local_ip: []const u8 = "127.0.0.1",
    /// Must match the `zeg web --serve` port (`web_bind_port`).
    local_port: u16 = 2010,
    /// `tcp` only: port frps listens on; independent from `local_port`.
    remote_port: u16 = 2010,
    tls: bool = true,
    /// `http` only: vhost domain registered with frps (`customDomains`).
    domain: []const u8 = "",
    /// `http` only: path prefix frps routes to this proxy (`locations`). Must
    /// be lowercase and end with `/`, e.g. `/user/alice/`.
    location: []const u8 = "",
    /// `http` only: tenant key. frps prefixes proxy names with it (`user`) and
    /// hands it to the auth plugin; also mirrored into `metadatas.user`.
    user: []const u8 = "",
    /// Per-tenant credential for the frps auth plugin (`metadatas.token`).
    user_token: []const u8 = "",
};

pub const WriteOutcome = enum { written, kept };

/// Address frpc should dial for a gateway bound to `bind_ip`.
///
/// `localIP` must be an address the gateway actually accepts connections on,
/// so a wildcard bind maps to loopback; every other bind address (including a
/// specific LAN/NIC address) is dialed as-is. `zeg web --serve` binds through
/// `inet_addr(3)`, i.e. IPv4 only, so `0.0.0.0`/`::` cannot be dialed directly
/// and `127.0.0.1` is the address that always works for them.
pub fn localDialIp(bind_ip: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, bind_ip, " \t");
    if (trimmed.len == 0) return "127.0.0.1";
    if (std.mem.eql(u8, trimmed, "0.0.0.0") or
        std.mem.eql(u8, trimmed, "::") or
        std.mem.eql(u8, trimmed, "[::]"))
    {
        return "127.0.0.1";
    }
    return trimmed;
}

/// Default credential path: `<data dir>/frp/credential.json`, i.e.
/// `$XDG_DATA_HOME/zeg` or `~/.local/share/zeg`.
pub fn defaultCredentialPath(allocator: std.mem.Allocator) ![]u8 {
    if (std.c.getenv("XDG_DATA_HOME")) |xdg| {
        const s = std.mem.span(xdg);
        if (s.len > 0) return std.fmt.allocPrint(allocator, "{s}/zeg/frp/credential.json", .{s});
    }
    if (std.c.getenv("HOME")) |home| {
        const s = std.mem.span(home);
        if (s.len > 0) return std.fmt.allocPrint(allocator, "{s}/.local/share/zeg/frp/credential.json", .{s});
    }
    return error.NoHomeDirectory;
}

/// Locate the `frpc` the agent should run: `$ZEG_FRPC_BIN`, then `frpc` on
/// `PATH`, then `<bin dir>/frpc` (where `zeg web --install` puts it).
/// Returns an owned path; the caller must free it.
pub fn findInstalledBin(allocator: std.mem.Allocator, io: Io, explicit: []const u8) ![]u8 {
    if (explicit.len > 0) {
        Io.Dir.accessAbsolute(io, explicit, .{}) catch return error.FrpcNotFound;
        if (frpcVersion(allocator, explicit)) |v| {
            defer allocator.free(v);
            if (!versionSupported(v)) {
                std.debug.print(
                    "zeg web: frpc at {s} is {s}; {s} or newer is required " ++
                        "(run `zeg web --install --frp-force`)\n",
                    .{ explicit, v, required_version },
                );
                return error.FrpcTooOld;
            }
        }
        return allocator.dupe(u8, explicit);
    }
    if (std.c.getenv("ZEG_FRPC_BIN")) |v| {
        const s = std.mem.span(v);
        if (s.len > 0) return allocator.dupe(u8, s);
    }
    const dir = try defaultBinDir(allocator);
    defer allocator.free(dir);
    const candidate = try std.fmt.allocPrint(allocator, "{s}/frpc", .{dir});
    Io.Dir.accessAbsolute(io, candidate, .{}) catch {
        allocator.free(candidate);
        return error.FrpcNotFound;
    };
    return candidate;
}

/// Values already present in an `frpc.toml`.
pub const ExistingTunnel = struct {
    server_addr: ?[]u8 = null,
    server_port: ?u16 = null,
    token: ?[]u8 = null,
    local_port: ?u16 = null,
    remote_port: ?u16 = null,
    /// `type = "http"` / `"tcp"` of the `zeg-web` proxy, when present.
    mode: ?Mode = null,
    domain: ?[]u8 = null,
    location: ?[]u8 = null,
    user: ?[]u8 = null,
    user_token: ?[]u8 = null,

    pub fn deinit(self: *ExistingTunnel, allocator: std.mem.Allocator) void {
        if (self.server_addr) |v| allocator.free(v);
        if (self.token) |v| allocator.free(v);
        if (self.domain) |v| allocator.free(v);
        if (self.location) |v| allocator.free(v);
        if (self.user) |v| allocator.free(v);
        if (self.user_token) |v| allocator.free(v);
        self.* = undefined;
    }
};

/// Replace `slot` with a copy of `value` (freeing the previous one).
fn replaceOwned(allocator: std.mem.Allocator, slot: *?[]u8, value: []const u8) void {
    if (slot.*) |old| allocator.free(old);
    slot.* = allocator.dupe(u8, value) catch null;
}

/// First string of a one-line TOML array: `["a", "b"]` -> `a`.
fn tomlArrayFirst(value: []const u8) ?[]const u8 {
    const open = std.mem.indexOfScalar(u8, value, '[') orelse return null;
    const close = std.mem.lastIndexOfScalar(u8, value, ']') orelse return null;
    if (close <= open) return null;
    const inner = value[open + 1 .. close];
    const first = std.mem.indexOfScalar(u8, inner, '"') orelse return null;
    const after = inner[first + 1 ..];
    const end = std.mem.indexOfScalar(u8, after, '"') orelse return null;
    return after[0..end];
}

/// Parse the handful of keys `zeg web --install` cares about. Comments, other
/// keys and other proxies are ignored.
///
/// Plaintext only: decryption and the at-rest envelope live in the gateway
/// library (`zeg_web_gateway_tunnel_*`), which is also what writes the file.
/// An encrypted file (ZEGS1) yields an empty result here; `--install` checks
/// [`tunnelEncrypted`] first so it can never silently downgrade one.
pub fn readExisting(allocator: std.mem.Allocator, content: []const u8) ExistingTunnel {
    var out = ExistingTunnel{};
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (std.mem.startsWith(u8, trimmed, "#")) continue;
        const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
        const line_key = std.mem.trim(u8, trimmed[0..eq], " \t");
        const value = std.mem.trim(u8, trimmed[eq + 1 ..], " \t");
        if (std.mem.eql(u8, line_key, "serverAddr")) {
            if (tomlString(value)) |sv| replaceOwned(allocator, &out.server_addr, sv);
        } else if (std.mem.eql(u8, line_key, "serverPort")) {
            out.server_port = std.fmt.parseInt(u16, value, 10) catch out.server_port;
        } else if (std.mem.eql(u8, line_key, "auth.token") or std.mem.eql(u8, line_key, "token")) {
            if (tomlString(value)) |sv| replaceOwned(allocator, &out.token, sv);
        } else if (std.mem.eql(u8, line_key, "user")) {
            if (tomlString(value)) |sv| replaceOwned(allocator, &out.user, sv);
        } else if (std.mem.eql(u8, line_key, "type")) {
            if (tomlString(value)) |sv| {
                if (std.mem.eql(u8, sv, "http")) out.mode = .http;
                if (std.mem.eql(u8, sv, "tcp")) out.mode = .tcp;
            }
        } else if (std.mem.eql(u8, line_key, "customDomains")) {
            if (tomlArrayFirst(value)) |sv| replaceOwned(allocator, &out.domain, sv);
        } else if (std.mem.eql(u8, line_key, "locations")) {
            if (tomlArrayFirst(value)) |sv| replaceOwned(allocator, &out.location, sv);
        } else if (std.mem.eql(u8, line_key, "metadatas.user")) {
            if (tomlString(value)) |sv| replaceOwned(allocator, &out.user, sv);
        } else if (std.mem.eql(u8, line_key, "metadatas.token")) {
            if (tomlString(value)) |sv| replaceOwned(allocator, &out.user_token, sv);
        } else if (std.mem.eql(u8, line_key, "localPort")) {
            out.local_port = std.fmt.parseInt(u16, value, 10) catch out.local_port;
        } else if (std.mem.eql(u8, line_key, "remotePort")) {
            out.remote_port = std.fmt.parseInt(u16, value, 10) catch out.remote_port;
        }
    }
    return out;
}

fn tomlString(value: []const u8) ?[]const u8 {
    if (value.len < 2 or value[0] != '"') return null;
    const end = std.mem.lastIndexOfScalar(u8, value, '"') orelse return null;
    if (end == 0) return null;
    return value[1..end];
}

// ---------------------------------------------------------------------------
// Web gateway defaults in config.kdl
// ---------------------------------------------------------------------------

pub const WebDefaults = struct {
    ip: []const u8 = "127.0.0.1",
    port: u16 = 2010,
    /// Written only when given (`--public-url`, `--login`).
    public_url: ?[]const u8 = null,
    /// Overwrite an existing `web_public_url` instead of keeping it. `--login`
    /// sets this: the URL is derived from the portal (and the signed-in user),
    /// so a value left over from another account must not win.
    replace_public_url: bool = false,
    /// `web_max_connections`: the portal's per-account terminal cap. Written
    /// only when given (0 = leave the file alone).
    max_connections: u32 = 0,
};

pub const WebDefaultsChange = struct {
    /// The config file did not exist and was created from the shipped template.
    created: bool = false,
    /// The content changed (a placeholder was uncommented or a key appended).
    changed: bool = false,
};

const DefaultKey = enum { ip, port, public_url, max_connections };
const default_keys = [_]DefaultKey{ .ip, .port, .public_url, .max_connections };

fn defaultKeyName(k: DefaultKey) []const u8 {
    return switch (k) {
        .ip => "web_bind_ip",
        .port => "web_bind_port",
        .public_url => "web_public_url",
        .max_connections => "web_max_connections",
    };
}

/// The active KDL line for `k`, or null when there is nothing to write.
fn defaultKeyLine(allocator: std.mem.Allocator, k: DefaultKey, d: WebDefaults) !?[]u8 {
    switch (k) {
        .ip => return try std.fmt.allocPrint(allocator, "web_bind_ip \"{s}\"", .{d.ip}),
        .port => return try std.fmt.allocPrint(allocator, "web_bind_port {d}", .{d.port}),
        .public_url => {
            if (d.public_url) |u| return try std.fmt.allocPrint(allocator, "web_public_url \"{s}\"", .{u});
            return null;
        },
        .max_connections => {
            if (d.max_connections == 0) return null;
            return try std.fmt.allocPrint(allocator, "web_max_connections {d}", .{d.max_connections});
        },
    }
}

/// First token of a line (skipping leading spaces and a `//` comment marker):
/// `web_bind_ip` for both `web_bind_ip "127.0.0.1"` and
/// `// web_bind_ip "127.0.0.1"`. Null only for blank lines. Callers compare the
/// token against the three `web_*` option names, so prose comments (whose first
/// word is not an option name) are simply not matched.
fn lineKey(line: []const u8) ?[]const u8 {
    var rest = std.mem.trim(u8, line, " \t\r");
    if (std.mem.startsWith(u8, rest, "//")) rest = std.mem.trimStart(u8, rest[2..], " \t");
    if (rest.len == 0) return null;
    var end: usize = 0;
    while (end < rest.len and rest[end] != ' ' and rest[end] != '\t' and rest[end] != '=') end += 1;
    if (end == 0) return null;
    return rest[0..end];
}

fn isCommented(line: []const u8) bool {
    return std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), "//");
}

/// Make `web_bind_ip` / `web_bind_port` (and the optional `web_public_url`)
/// active in `config_path` without disturbing any other line.
///
/// The shipped template has these keys commented out, so "enabling a default"
/// means replacing that placeholder line with the real one. A key the user
/// already set is left exactly as it is; keys that are neither set nor present
/// as a placeholder are appended at the end.
pub fn ensureWebDefaults(
    allocator: std.mem.Allocator,
    io: Io,
    config_path: []const u8,
    d: WebDefaults,
) !WebDefaultsChange {
    var change = WebDefaultsChange{ .created = setup.ensureDefaultConfig(allocator, config_path) == .created };

    const content = try Io.Dir.cwd().readFileAlloc(io, config_path, allocator, .limited(max_text_bytes));
    defer allocator.free(content);

    // Sized from the key list so adding a default (web_max_connections) cannot
    // index past the end.
    var active: [default_keys.len]bool = @splat(false);
    var replaced: [default_keys.len]bool = @splat(false);
    var value_lines: [default_keys.len]?[]u8 = @splat(null);
    defer for (value_lines) |maybe| {
        if (maybe) |v| allocator.free(v);
    };

    // Which keys already carry an active value?
    var scan = std.mem.splitScalar(u8, content, '\n');
    while (scan.next()) |line| {
        const key = lineKey(line) orelse continue;
        if (isCommented(line)) continue;
        for (default_keys, 0..) |k, i| {
            if (!std.mem.eql(u8, key, defaultKeyName(k))) continue;
            // `--login` replaces the derived public URL but keeps the bind
            // address/port the user may have tuned.
            if (k == .public_url and d.public_url != null and d.replace_public_url) continue;
            // `--login` rotates the cap with the plan; keep a user-set value
            // when the portal does not advertise one.
            if (k == .max_connections and d.max_connections != 0) continue;
            active[i] = true;
        }
    }
    for (default_keys, 0..) |k, i| {
        if (!active[i]) value_lines[i] = try defaultKeyLine(allocator, k, d);
    }

    // Rebuild: replace the first commented placeholder of each inactive key,
    // keep every other byte.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var lines = std.mem.splitScalar(u8, content, '\n');
    var index: usize = 0;
    while (lines.next()) |line| : (index += 1) {
        // Re-inserting the separator keeps a trailing newline (the split yields
        // a final empty item) and every blank line intact.
        if (index > 0) try out.append(allocator, '\n');

        const key = lineKey(line) orelse {
            try out.appendSlice(allocator, line);
            continue;
        };
        var handled = false;
        // `--login` replaces an existing `web_public_url` in place (same key,
        // new value) instead of appending a duplicate.
        if (!isCommented(line) and d.replace_public_url and d.public_url != null and
            std.mem.eql(u8, key, "web_public_url"))
        {
            for (default_keys, 0..) |k, i| {
                if (k != .public_url or replaced[i] or value_lines[i] == null) continue;
                try out.appendSlice(allocator, value_lines[i].?);
                replaced[i] = true;
                handled = true;
                break;
            }
        }
        if (!handled and isCommented(line)) {
            for (default_keys, 0..) |k, i| {
                if (replaced[i] or value_lines[i] == null) continue;
                if (!std.mem.eql(u8, key, defaultKeyName(k))) continue;
                try out.appendSlice(allocator, value_lines[i].?);
                replaced[i] = true;
                handled = true;
                break;
            }
        }
        if (!handled) try out.appendSlice(allocator, line);
    }

    // Keys with neither an active value nor a placeholder go at the end.
    var pending: usize = 0;
    for (default_keys, 0..) |_, i| {
        if (active[i] or replaced[i] or value_lines[i] == null) continue;
        pending += 1;
    }
    if (pending > 0) {
        if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(allocator, '\n');
        try out.print(allocator, "\n// Added by `zeg web --install`.\n", .{});
        for (default_keys, 0..) |_, i| {
            if (active[i] or replaced[i] or value_lines[i] == null) continue;
            try out.appendSlice(allocator, value_lines[i].?);
            try out.append(allocator, '\n');
            replaced[i] = true;
        }
    }

    if (std.mem.eql(u8, out.items, content)) return change;

    if (!change.created) {
        const bak = try std.fmt.allocPrint(allocator, "{s}.bak", .{config_path});
        defer allocator.free(bak);
        try writeFileAbsolute(allocator, io, bak, content, 0o644);
    }
    try writeFileAbsolute(allocator, io, config_path, out.items, 0o644);
    change.changed = true;
    return change;
}

// ---------------------------------------------------------------------------
// Process / file helpers
// ---------------------------------------------------------------------------

const C = struct {
    extern "c" fn popen(command: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
    extern "c" fn pclose(stream: *anyopaque) c_int;
    extern "c" fn fread(buf: *anyopaque, size: usize, count: usize, stream: *anyopaque) usize;
    extern "c" fn feof(stream: *anyopaque) c_int;
    extern "c" fn system(command: [*:0]const u8) c_int;
};

/// Run `command` through the POSIX shell and return its combined output.
/// Null when the shell could not be started; a non-zero exit is not an error
/// by itself (callers check for the side effect they need).
fn runShell(allocator: std.mem.Allocator, command: []const u8) ?[]u8 {
    const z = allocator.dupeSentinel(u8, command, 0) catch return null;
    defer allocator.free(z);
    const stream = C.popen(z.ptr, "r") orelse return null;
    var out: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (C.feof(stream) == 0) {
        const n = C.fread(&buf, 1, buf.len, stream);
        if (n > 0) out.appendSlice(allocator, buf[0..n]) catch {};
    }
    _ = C.pclose(stream);
    return out.toOwnedSlice(allocator) catch null;
}

fn shellQuote(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '\'');
    for (value) |c| {
        if (c == '\'') {
            try out.appendSlice(allocator, "'\\''");
        } else {
            try out.append(allocator, c);
        }
    }
    try out.append(allocator, '\'');
    return out.toOwnedSlice(allocator);
}

/// Print a warning when `frpc` on PATH is older than required and resolves to
/// a different file than the one just installed (the user would run the old
/// one from the shell).
fn warnIfPathFrpcIsOlder(allocator: std.mem.Allocator, installed: []const u8) void {
    const path = which(allocator, "frpc") orelse return;
    defer allocator.free(path);
    if (std.mem.eql(u8, path, installed)) return;
    const version = frpcVersion(allocator, path) orelse return;
    defer allocator.free(version);
    if (versionRecommended(version)) return;
    if (versionSupported(version)) return;
    std.debug.print(
        "zeg web: warning: `frpc` on PATH is {s} ({s}), too old for the tunnel ({s}+);\n" ++
            "  run it with {s} -c <frpc.toml> (or put {s} first on PATH)\n",
        .{
            version,
            path,
            min_supported_version,
            installed,
            std.fs.path.dirname(installed) orelse installed,
        },
    );
}

/// PID file of the `zeg web --login` supervisor (`<data dir>/frp/login.pid`),
/// so `zeg web --logout` can stop it without hunting for a process.
pub fn defaultLoginPidPath(allocator: std.mem.Allocator) ![]u8 {
    const cred = try defaultCredentialPath(allocator);
    defer allocator.free(cred);
    return std.fmt.allocPrint(allocator, "{s}", .{cred[0 .. cred.len - "credential.json".len]}) catch
        error.OutOfMemory;
}

/// `mkdir -p` over raw syscalls: the pid file is written before any `Io`
/// instance exists in the daemonized supervisor.
fn mkdirAll(path: []const u8) void {
    const Cx = struct {
        extern "c" fn mkdir(p: [*:0]const u8, mode: u32) c_int;
    };
    if (path.len == 0 or path.len >= 4096) return;
    var buf: [4096]u8 = undefined;
    @memcpy(buf[0..path.len], path);
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i != path.len and buf[i] != '/') continue;
        buf[i] = 0;
        _ = Cx.mkdir(@ptrCast(&buf), 0o700);
        if (i != path.len) buf[i] = '/';
    }
}

const PidC = struct {
    extern "c" fn open(p: [*:0]const u8, flags: i32, ...) i32;
    extern "c" fn read(fd: i32, buf: [*]u8, n: usize) isize;
    extern "c" fn write(fd: i32, buf: [*]const u8, n: usize) isize;
    extern "c" fn close(fd: i32) i32;
    extern "c" fn kill(pid: i32, sig: i32) i32;
    extern "c" fn unlink(p: [*:0]const u8) c_int;
};

fn pidFilePath(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    const dir = try defaultLoginPidPath(allocator);
    defer allocator.free(dir);
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ dir, name });
}

fn writePidAt(allocator: std.mem.Allocator, path: []const u8, pid: u32) void {
    // Create the whole chain (`$XDG_DATA_HOME/zeg/frp`): a single mkdir of the
    // leaf fails while `zeg/` is still missing, which used to lose the pid
    // silently — and then `zeg web --logout` could not stop the process.
    if (std.fs.path.dirname(path)) |d| mkdirAll(d);
    const z = allocator.dupeSentinel(u8, path, 0) catch return;
    defer allocator.free(z);
    const fd = PidC.open(z.ptr, @bitCast(std.posix.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }), @as(u32, 0o600));
    if (fd < 0) return;
    defer _ = PidC.close(fd);
    var buf: [32]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d}\n", .{pid}) catch return;
    _ = PidC.write(fd, text.ptr, text.len);
}

fn readPidAt(allocator: std.mem.Allocator, path: []const u8) ?u32 {
    const z = allocator.dupeSentinel(u8, path, 0) catch return null;
    defer allocator.free(z);
    const fd = PidC.open(z.ptr, 0);
    if (fd < 0) return null;
    defer _ = PidC.close(fd);
    var buf: [32]u8 = undefined;
    const n = PidC.read(fd, &buf, buf.len);
    if (n <= 0) return null;
    const text = std.mem.trim(u8, buf[0..@intCast(n)], " \t\r\n");
    return std.fmt.parseInt(u32, text, 10) catch null;
}

fn removePidAt(allocator: std.mem.Allocator, path: []const u8) void {
    const z = allocator.dupeSentinel(u8, path, 0) catch return;
    defer allocator.free(z);
    _ = PidC.unlink(z.ptr);
}

fn pidAlive(pid: u32) bool {
    return PidC.kill(@intCast(pid), 0) == 0;
}

fn clearPidIfAt(allocator: std.mem.Allocator, path: []const u8, pid: u32) void {
    const current = readPidAt(allocator, path) orelse return;
    if (current == pid) removePidAt(allocator, path);
}

/// Write the supervisor pid (0600). Best effort.
pub fn writeLoginPid(allocator: std.mem.Allocator, pid: u32) void {
    const path = pidFilePath(allocator, "login.pid") catch return;
    defer allocator.free(path);
    writePidAt(allocator, path, pid);
}

/// PID recorded by a running `zeg web --login`, or null.
pub fn readLoginPid(allocator: std.mem.Allocator) ?u32 {
    const path = pidFilePath(allocator, "login.pid") catch return null;
    defer allocator.free(path);
    const pid = readPidAt(allocator, path) orelse return null;
    // Stale pid file (process gone): treat as absent.
    if (!pidAlive(pid)) return null;
    return pid;
}

/// Remove the supervisor pid file.
pub fn clearLoginPid(allocator: std.mem.Allocator) void {
    const path = pidFilePath(allocator, "login.pid") catch return;
    defer allocator.free(path);
    removePidAt(allocator, path);
}

/// Remove the supervisor pid file only if it still names `pid`. A newer
/// supervisor may already own the file; an older one exiting must not erase it.
pub fn clearLoginPidIf(allocator: std.mem.Allocator, pid: u32) void {
    const path = pidFilePath(allocator, "login.pid") catch return;
    defer allocator.free(path);
    clearPidIfAt(allocator, path, pid);
}

/// Write the pid of the `frpc` child started by the login supervisor.
pub fn writeFrpcPid(allocator: std.mem.Allocator, pid: u32) void {
    const path = pidFilePath(allocator, "frpc.pid") catch return;
    defer allocator.free(path);
    writePidAt(allocator, path, pid);
}

/// PID of a live `frpc` child recorded by the supervisor, or null.
pub fn readFrpcPid(allocator: std.mem.Allocator) ?u32 {
    const path = pidFilePath(allocator, "frpc.pid") catch return null;
    defer allocator.free(path);
    const pid = readPidAt(allocator, path) orelse return null;
    if (!pidAlive(pid)) return null;
    return pid;
}

/// Clear the recorded frpc pid only if it still belongs to `pid`.
pub fn clearFrpcPidIf(allocator: std.mem.Allocator, pid: u32) void {
    const path = pidFilePath(allocator, "frpc.pid") catch return;
    defer allocator.free(path);
    clearPidIfAt(allocator, path, pid);
}

/// Is an `frpc -c <config_path>` process already running? Used so a second
/// `zeg web --login` (or a restart while the tunnel lives) does not spawn a
/// duplicate client, which frps would reject as a conflicting proxy.
pub fn frpcRunning(allocator: std.mem.Allocator, config_path: []const u8) bool {
    if (!commandExists(allocator, "pgrep")) return false;
    const quoted = shellQuote(allocator, config_path) catch return false;
    defer allocator.free(quoted);
    const cmd = std.fmt.allocPrint(allocator, "pgrep -f 'frpc -c {s}' >/dev/null 2>&1", .{quoted}) catch return false;
    defer allocator.free(cmd);
    const z = allocator.dupeSentinel(u8, cmd, 0) catch return false;
    defer allocator.free(z);
    const status = C.system(z.ptr);
    return status == 0;
}

fn commandExists(allocator: std.mem.Allocator, name: []const u8) bool {
    const path = which(allocator, name) orelse return false;
    allocator.free(path);
    return true;
}

/// `command -v <name>` as an absolute path (owned), or null. The name must be
/// a literal (no shell metacharacters), which is the case for every caller.
fn which(allocator: std.mem.Allocator, name: []const u8) ?[]u8 {
    const cmd = std.fmt.allocPrint(allocator, "command -v {s} 2>/dev/null", .{name}) catch return null;
    defer allocator.free(cmd);
    const out = runShell(allocator, cmd) orelse return null;
    defer allocator.free(out);
    const trimmed = std.mem.trim(u8, std.mem.sliceTo(out, '\n'), " \t\r");
    if (trimmed.len == 0) return null;
    return allocator.dupe(u8, trimmed) catch null;
}

/// Write `data` to `path` atomically (temp file + rename) with an explicit
/// mode, creating parent directories as needed.
fn writeFileAbsolute(
    allocator: std.mem.Allocator,
    io: Io,
    path: []const u8,
    data: []const u8,
    mode: u32,
) !void {
    if (std.fs.path.dirname(path)) |dir| {
        if (dir.len > 0) try Io.Dir.cwd().createDirPath(io, dir);
    }
    const staged = try std.fmt.allocPrint(allocator, "{s}.tmp", .{path});
    defer allocator.free(staged);
    {
        const file = try Io.Dir.createFileAbsolute(io, staged, .{
            .truncate = true,
            .permissions = @fromBackingInt(@intCast(mode)),
        });
        file.writeStreamingAll(io, data) catch |err| {
            file.close(io);
            Io.Dir.deleteFileAbsolute(io, staged) catch {};
            return err;
        };
        file.close(io);
    }
    errdefer Io.Dir.deleteFileAbsolute(io, staged) catch {};
    try Io.Dir.renameAbsolute(staged, path, io);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "zeg utils frp assetName 与 frp 发布命名一致" {
    const allocator = std.testing.allocator;
    const p = platform() catch return error.SkipZigTest;

    const name = try assetName(allocator, "v0.72.0");
    defer allocator.free(name);
    const expected = try std.fmt.allocPrint(allocator, "frp_0.72.0_{s}_{s}.tar.gz", .{ p.os, p.arch });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, name);

    const member = try archiveMember(allocator, "0.72.0");
    defer allocator.free(member);
    const expected_member = try std.fmt.allocPrint(allocator, "frp_0.72.0_{s}_{s}/frpc", .{ p.os, p.arch });
    defer allocator.free(expected_member);
    try std.testing.expectEqualStrings(expected_member, member);
}

test "zeg utils frp parseLatestTag 解析 GitHub release JSON" {
    const json =
        \\{"url":"https://api.github.com/repos/fatedier/frp/releases/1","tag_name":"v0.72.0","name":"0.72.0"}
    ;
    try std.testing.expectEqualStrings("0.72.0", parseLatestTag(json).?);
    try std.testing.expectEqualStrings("1.2.3", parseLatestTag("{\"tag_name\": \"1.2.3\"}").?);
    try std.testing.expect(parseLatestTag("{\"message\":\"Not Found\"}") == null);
    try std.testing.expect(parseLatestTag("{\"tag_name\":\"\"}") == null);
}

test "zeg utils frp readExisting 读取已有 frpc.toml" {
    const allocator = std.testing.allocator;
    const src =
        \\# comment
        \\serverAddr = "relay.example.com"
        \\serverPort = 7001
        \\
        \\auth.method = "token"
        \\auth.token = "abc"
        \\
        \\[[proxies]]
        \\name = "zeg-web"
        \\localPort = 2012
        \\remotePort = 2112
        \\
    ;
    var existing = readExisting(allocator, src);
    defer existing.deinit(allocator);
    try std.testing.expectEqualStrings("relay.example.com", existing.server_addr.?);
    try std.testing.expectEqual(@as(u16, 7001), existing.server_port.?);
    try std.testing.expectEqualStrings("abc", existing.token.?);
    try std.testing.expectEqual(@as(u16, 2012), existing.local_port.?);
    try std.testing.expectEqual(@as(u16, 2112), existing.remote_port.?);

    // vhost mode: the same parser recovers domain/path/tenant so re-running
    // `zeg web --install` does not silently switch back to a tcp proxy.
    const http_src =
        \\user = "alice"
        \\serverAddr = "zeg.joey.net.cn"
        \\serverPort = 7000
        \\
        \\[[proxies]]
        \\name = "zeg-web"
        \\type = "http"
        \\customDomains = ["zeg.joey.net.cn"]
        \\locations = ["/user/alice/"]
        \\localPort = 2010
        \\metadatas.user = "alice"
        \\metadatas.token = "tenant-token"
        \\
    ;
    var http_existing = readExisting(allocator, http_src);
    defer http_existing.deinit(allocator);
    try std.testing.expectEqual(Mode.http, http_existing.mode.?);
    try std.testing.expectEqualStrings("zeg.joey.net.cn", http_existing.domain.?);
    try std.testing.expectEqualStrings("/user/alice/", http_existing.location.?);
    try std.testing.expectEqualStrings("alice", http_existing.user.?);
    try std.testing.expectEqualStrings("tenant-token", http_existing.user_token.?);
    try std.testing.expectEqual(@as(u16, 2010), http_existing.local_port.?);
}

test "zeg utils frp lineKey 区分有效项与注释占位" {
    try std.testing.expectEqualStrings("web_bind_ip", lineKey("web_bind_ip \"127.0.0.1\"").?);
    try std.testing.expectEqualStrings("web_bind_ip", lineKey("// web_bind_ip \"127.0.0.1\"").?);
    try std.testing.expectEqualStrings("web_bind_port", lineKey("    web_bind_port 2010").?);
    try std.testing.expect(lineKey("") == null);
    // Prose comments yield their first word; it never matches an option name,
    // which is what the placeholder replacement depends on.
    try std.testing.expectEqualStrings("just", lineKey("// just a comment").?);
    try std.testing.expectEqualStrings("keybinds", lineKey("keybinds {").?);
    try std.testing.expect(isCommented("// web_bind_ip \"x\""));
    try std.testing.expect(!isCommented("web_bind_ip \"x\""));
}

test "zeg utils frp ensureWebDefaults 启用默认项且不覆盖已有值" {
    const allocator = std.testing.allocator;
    var threaded = Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var buf: [160]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, "/tmp/zeg-frp-reset-{d}", .{std.c.getpid()});
    try Io.Dir.cwd().createDirPath(io, dir);
    const path = try std.fmt.allocPrint(allocator, "{s}/config.kdl", .{dir});
    defer allocator.free(path);
    const z_path = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(z_path);
    defer {
        _ = std.c.unlink(z_path.ptr);
        const z_dir = allocator.dupeSentinel(u8, dir, 0) catch unreachable;
        defer allocator.free(z_dir);
        _ = std.c.rmdir(z_dir.ptr);
    }

    // 1) No file: the template is created and the keys become active.
    const first = try ensureWebDefaults(allocator, io, path, .{ .port = 2011 });
    try std.testing.expect(first.created);
    try std.testing.expect(first.changed);
    const text = try Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_text_bytes));
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "\nweb_bind_ip \"127.0.0.1\"\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\nweb_bind_port 2011\n") != null);
    // The placeholders are gone, and the other commented keys are still there.
    try std.testing.expect(std.mem.indexOf(u8, text, "// web_bind_ip") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "// web_public_url") != null);

    // 2) Second run: nothing left to do.
    const second = try ensureWebDefaults(allocator, io, path, .{ .port = 2011 });
    try std.testing.expect(!second.created);
    try std.testing.expect(!second.changed);

    // 3) A user-set value wins over the default we would write.
    const custom =
        \\options {
        \\    simplified_ui true
        \\}
        \\web_bind_port 2999
        \\
    ;
    try writeFileAbsolute(allocator, io, path, custom, 0o644);
    _ = try ensureWebDefaults(allocator, io, path, .{ .port = 2011 });
    const after = try Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_text_bytes));
    defer allocator.free(after);
    try std.testing.expect(std.mem.indexOf(u8, after, "web_bind_port 2999") != null);
    try std.testing.expect(std.mem.indexOf(u8, after, "web_bind_port 2011") == null);
    // The missing key is appended, existing content is preserved.
    try std.testing.expect(std.mem.indexOf(u8, after, "web_bind_ip \"127.0.0.1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, after, "simplified_ui true") != null);

    // 4) web_public_url is only written when it is requested.
    try std.testing.expect(std.mem.indexOf(u8, after, "web_public_url") == null);
    _ = try ensureWebDefaults(allocator, io, path, .{ .port = 2011, .public_url = "https://zeg.example.com" });
    const with_url = try Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_text_bytes));
    defer allocator.free(with_url);
    try std.testing.expect(std.mem.indexOf(u8, with_url, "web_public_url \"https://zeg.example.com\"") != null);
}

test "zeg utils frp localDialIp 网关绑定地址与 localIP 对齐" {
    // Default / wildcard binds dial loopback: a wildcard is not a dialable
    // peer and the gateway is IPv4-only (`inet_addr`).
    try std.testing.expectEqualStrings("127.0.0.1", localDialIp(""));
    try std.testing.expectEqualStrings("127.0.0.1", localDialIp("127.0.0.1"));
    try std.testing.expectEqualStrings("127.0.0.1", localDialIp("0.0.0.0"));
    try std.testing.expectEqualStrings("127.0.0.1", localDialIp("::"));
    try std.testing.expectEqualStrings("127.0.0.1", localDialIp("[::]"));
    // A specific bind address is the only place the gateway listens on.
    try std.testing.expectEqualStrings("192.168.1.5", localDialIp("192.168.1.5"));
    try std.testing.expectEqualStrings("192.168.1.5", localDialIp(" 192.168.1.5 "));
}

test "zeg utils frp versionSupported 支持 0.52+，建议 0.72" {
    // 0.52.0 is the first release with the v1 (TOML) config format; every
    // version from there up works against frps 0.72 in our tests.
    try std.testing.expect(versionSupported("0.52.0"));
    try std.testing.expect(versionSupported("v0.52.0"));
    try std.testing.expect(versionSupported("0.58.1"));
    try std.testing.expect(versionSupported("0.64.0"));
    try std.testing.expect(versionSupported("0.67.0"));
    try std.testing.expect(versionSupported("0.72.0"));
    try std.testing.expect(versionSupported("1.0.0"));
    try std.testing.expect(versionSupported("0.72.0-rc1"));
    // Older than the v1 config format: cannot read frpc.toml.
    try std.testing.expect(!versionSupported("0.51.9"));
    try std.testing.expect(!versionSupported("0.50.0"));
    try std.testing.expect(!versionSupported(""));
    try std.testing.expect(!versionSupported("unknown"));
    // Recommended (relay) version is 0.72: older supported clients warn only.
    try std.testing.expect(versionRecommended("0.72.0"));
    try std.testing.expect(!versionRecommended("0.67.0"));
    try std.testing.expect(versionSupported("0.67.0"));
}
