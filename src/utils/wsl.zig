/// Windows Subsystem for Linux (WSL) helpers.
///
/// zeg only supports running *inside* WSL (a normal Linux environment); a
/// native Windows build is out of scope. These helpers exist to keep the Linux
/// path working in WSL:
///
/// * `isWsl()` — used to decide whether the WSL-specific warnings apply.
/// * `isDrvfsPath()` — `/mnt/<drive>/...` is the 9p mount of a Windows drive.
///   It has no Unix sockets and no inotify, and is much slower than the WSL
///   native filesystem, so sockets must not live there (see
///   `sessions.getSocketDir`) and data dirs produce a one-time warning.
///
/// Everything degrades to "not WSL" when detection fails, so Linux/macOS
/// behaviour is unchanged.
const std = @import("std");
const logging = @import("logging.zig");

/// Result of the (cached) WSL detection: 0 = unknown, 1 = no, 2 = yes.
var wsl_state = std.atomic.Value(u8).init(0);

/// True when running inside Windows Subsystem for Linux.
///
/// Detection order: `$WSL_DISTRO_NAME` / `$WSL_INTEROP` (set by WSL for every
/// interop-capable process), then the kernel release string, which WSL tags
/// with `-microsoft-standard` (e.g. `5.15.153.1-microsoft-standard-WSL2`).
pub fn isWsl() bool {
    const cached = wsl_state.load(.monotonic);
    if (cached != 0) return cached == 2;

    const detected = detectWsl();
    wsl_state.store(if (detected) 2 else 1, .monotonic);
    return detected;
}

fn detectWsl() bool {
    const env_names = [_][*:0]const u8{ "WSL_DISTRO_NAME", "WSL_INTEROP" };
    for (env_names) |name| {
        if (std.c.getenv(name)) |value| {
            if (std.mem.span(value).len > 0) return true;
        }
    }
    return kernelReleaseMentionsMicrosoft();
}

/// Read `/proc/sys/kernel/osrelease` and look for "microsoft" (case-insensitive).
fn kernelReleaseMentionsMicrosoft() bool {
    const C = struct {
        extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
        extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;
        extern "c" fn close(fd: c_int) c_int;
    };
    const path: [*:0]const u8 = "/proc/sys/kernel/osrelease";
    const fd = C.open(path, 0, @as(c_int, 0));
    if (fd < 0) return false;
    defer _ = C.close(fd);

    var buf: [128]u8 = undefined;
    const n = C.read(fd, &buf, buf.len);
    if (n <= 0) return false;
    const release = buf[0..@intCast(n)];
    return indexOfIgnoreCase(release, "microsoft") != null;
}

fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or haystack.len < needle.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

/// Name of the WSL distribution (`$WSL_DISTRO_NAME`), when set.
/// The returned slice points into the process environment (stable).
pub fn distroName() ?[]const u8 {
    const name_z: [*:0]const u8 = "WSL_DISTRO_NAME";
    if (std.c.getenv(name_z)) |value| {
        const name = std.mem.span(value);
        if (name.len > 0) return name;
    }
    return null;
}

/// True when `path` lives on the DrvFs mount of a Windows drive
/// (`/mnt/c/...`, `/mnt/d`, but not `/mnt/wsl` or `/mnt/wslg`).
///
/// DrvFs is a 9p share: no AF_UNIX sockets, no inotify, and much slower than
/// the WSL native filesystem.
pub fn isDrvfsPath(path: []const u8) bool {
    const prefix = "/mnt/";
    if (!std.mem.startsWith(u8, path, prefix)) return false;
    const rest = path[prefix.len..];
    if (rest.len == 0) return false;
    // A single drive letter followed by nothing or `/`.
    if (!std.ascii.isAlphabetic(rest[0])) return false;
    if (rest.len == 1) return true;
    if (rest[1] == '/') return true;
    if (rest.len > 2 and rest[1] == ':' and rest[2] == '/') return true; // /mnt/c:/...
    return false;
}

/// Which lookup triggered a DrvFs warning (one warning per kind per process).
pub const DrvfsContext = enum(u5) {
    socket_dir,
    config_dir,
    data_dir,
    cache_dir,
};

var warned_mask = std.atomic.Value(u32).init(0);

/// Warn once when `path` is on DrvFs and we are inside WSL.
/// Never refuses or rewrites the path: callers decide what to do.
pub fn warnIfDrvfs(ctx: DrvfsContext, path: []const u8) void {
    if (!isWsl() or !isDrvfsPath(path)) return;

    const bit = @as(u32, 1) << @backingInt(ctx);
    if (warned_mask.fetchOr(bit, .monotonic) & bit != 0) return;

    switch (ctx) {
        .socket_dir => logging.log(
            .warn,
            "wsl",
            "socket dir '{s}' is on the Windows filesystem (/mnt/...): Unix sockets are not supported there, falling back to a native path",
            .{path},
        ),
        .config_dir, .data_dir, .cache_dir => logging.log(
            .warn,
            "wsl",
            "directory '{s}' is on the Windows filesystem (/mnt/...): expect slow I/O and no inotify; keep zeg data on the WSL native filesystem",
            .{path},
        ),
    }
}

/// Reset the once-per-process warning state (tests only).
pub fn resetWarningsForTest() void {
    warned_mask.store(0, .monotonic);
    wsl_state.store(0, .monotonic);
}

// ---------------------------------------------------------------------------
// Windows Terminal
// ---------------------------------------------------------------------------

/// Capabilities of the host terminal as seen from inside WSL.
///
/// Windows Terminal is detected through the variables it injects into the WSL
/// environment (`$WT_SESSION`, `$WT_PROFILE_ID`, `$TERM_PROGRAM`). Its version
/// comes from `$TERM_PROGRAM_VERSION` when the build exports it, otherwise from
/// an opt-out-able `powershell.exe` probe (Get-AppxPackage), since the WSL side
/// cannot see the Windows package metadata any other way.
pub const WindowsTerminal = struct {
    /// Windows Terminal launched this WSL session.
    detected: bool = false,
    /// `$COLORTERM` advertises 24-bit color (`truecolor` / `24bit`).
    truecolor: bool = false,
    /// Raw `$COLORTERM` value, for diagnostics (points into the environment).
    colorterm: ?[]const u8 = null,
    /// `clip.exe` (Windows clipboard writer) is reachable through interop.
    clip_exe: bool = false,
    /// `powershell.exe` is reachable through interop.
    powershell: bool = false,
    /// Why the version is (un)known, so callers can explain it precisely.
    version_state: VersionState = .unknown,
    version_buf: [64]u8 = undefined,
    version_len: usize = 0,

    pub fn version(self: *const WindowsTerminal) ?[]const u8 {
        if (self.version_len == 0) return null;
        return self.version_buf[0..self.version_len];
    }
};

/// How the Windows Terminal version was (or was not) determined.
pub const VersionState = enum {
    /// Not looked at (no Windows Terminal, or probing was not requested).
    unknown,
    /// Version known.
    known,
    /// `powershell.exe` ran but returned nothing usable.
    probe_failed,
    /// Interop is unavailable (`powershell.exe` not on PATH).
    probe_skipped_no_interop,
    /// Skewed by `ZEG_NO_WT_PROBE`.
    probe_skipped_disabled,
};

/// Detect the host terminal capabilities. `probe_version` gates the
/// `powershell.exe` call (~1s); `$TERM_PROGRAM_VERSION` is always preferred
/// and costs nothing. Set `ZEG_NO_WT_PROBE=1` to skip the probe.
pub fn detectWindowsTerminal(allocator: std.mem.Allocator, probe_version: bool) WindowsTerminal {
    var info = WindowsTerminal{};
    const program_is_wt = isWindowsTerminalProgram();
    info.detected = program_is_wt or detectWindowsTerminalHost();
    info.clip_exe = findInPath(allocator, "clip.exe");
    info.powershell = findInPath(allocator, "powershell.exe");

    if (envValue("COLORTERM")) |ct| {
        info.colorterm = ct;
        info.truecolor = std.ascii.eqlIgnoreCase(ct, "truecolor") or
            std.ascii.eqlIgnoreCase(ct, "24bit");
    }

    if (!info.detected) return info;

    // Cheap source first: newer Windows Terminal versions export it. Only trust
    // it when TERM_PROGRAM really is Windows Terminal — a WSL shell started from
    // another terminal (iTerm/VS Code/...) inherits that terminal's
    // TERM_PROGRAM_VERSION, which would be reported as a WT version.
    if (program_is_wt) {
        if (envValue("TERM_PROGRAM_VERSION")) |v| {
            info.version_len = copyVersion(&info.version_buf, v);
            if (info.version_len > 0) {
                info.version_state = .known;
                return info;
            }
        }
    }

    if (!probe_version) return info;
    if (envTruthy("ZEG_NO_WT_PROBE")) {
        info.version_state = .probe_skipped_disabled;
        return info;
    }
    if (!info.powershell) {
        info.version_state = .probe_skipped_no_interop;
        return info;
    }
    info.version_len = probeVersionViaPowerShell(&info.version_buf);
    info.version_state = if (info.version_len > 0) .known else .probe_failed;
    return info;
}

fn detectWindowsTerminalHost() bool {
    if (isWindowsTerminalProgram()) return true;
    if (envValue("WT_SESSION")) |v| {
        if (v.len > 0) return true;
    }
    if (envValue("WT_PROFILE_ID")) |v| {
        if (v.len > 0) return true;
    }
    return false;
}

/// `$TERM_PROGRAM` names Windows Terminal ("Windows_Terminal").
fn isWindowsTerminalProgram() bool {
    const program = envValue("TERM_PROGRAM") orelse return false;
    return indexOfIgnoreCase(program, "windows_terminal") != null or
        indexOfIgnoreCase(program, "windowsterminal") != null;
}

fn envTruthy(name: [*:0]const u8) bool {
    const value = envValue(name) orelse return false;
    return std.mem.eql(u8, value, "1") or std.ascii.eqlIgnoreCase(value, "true") or
        std.ascii.eqlIgnoreCase(value, "yes");
}

/// `std.c.getenv` wrapper returning a borrowed (environment-backed) slice.
fn envValue(name: [*:0]const u8) ?[]const u8 {
    const value = std.c.getenv(name) orelse return null;
    return std.mem.span(value);
}

/// Copy a version string when it looks like one, trimmed. Returns its length.
fn copyVersion(buf: []u8, raw: []const u8) usize {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > buf.len) return 0;
    if (!looksLikeVersion(trimmed)) return 0;
    @memcpy(buf[0..trimmed.len], trimmed);
    return trimmed.len;
}

/// True for `1.22.10352.0` / `1.21.0-beta`: starts with a digit and only
/// contains version-ish characters. Anything else (an error message, a path)
/// is rejected so it never ends up in the `--check` report.
fn looksLikeVersion(s: []const u8) bool {
    if (s.len == 0 or s.len > 40) return false;
    if (!std.ascii.isDigit(s[0])) return false;
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c)) continue;
        if (c == '.' or c == '-' or c == '+' or c == '_') continue;
        return false;
    }
    return true;
}

/// Ask Windows for the Windows Terminal package version through interop.
/// Uses `Get-AppxPackage` (never opens a window; `wt.exe --version` does on old
/// builds). Returns 0 when interop is off, the package is unknown, or the
/// output is not a version.
fn probeVersionViaPowerShell(buf: []u8) usize {
    const C = struct {
        extern "c" fn popen(command: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
        extern "c" fn pclose(stream: *anyopaque) c_int;
        extern "c" fn fgets(out: [*]u8, size: c_int, stream: *anyopaque) ?[*]u8;
    };
    // Single-quoted for /bin/sh, so PowerShell sees the statement verbatim.
    const command: [*:0]const u8 =
        "powershell.exe -NoProfile -NonInteractive -Command " ++
        "'$p=Get-AppxPackage Microsoft.WindowsTerminal;" ++
        "if(-not $p){$p=Get-AppxPackage Microsoft.WindowsTerminalPreview};" ++
        "if($p){$p.Version.ToString()}'";

    const stream = C.popen(command, "r") orelse return 0;
    defer _ = C.pclose(stream);

    var line: [128]u8 = undefined;
    if (C.fgets(&line, @intCast(line.len), stream) == null) return 0;
    const text = std.mem.sliceTo(&line, 0);
    return copyVersion(buf, text);
}

/// True when `name` resolves through `$PATH` (interop puts
/// `/mnt/c/Windows/System32` first, so `clip.exe`/`powershell.exe` show up).
fn findInPath(allocator: std.mem.Allocator, name: []const u8) bool {
    _ = allocator;
    const path_env = envValue("PATH") orelse return false;
    var buf: [512]u8 = undefined;
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const full = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, name }) catch continue;
        if (isExecutable(full)) return true;
    }
    return false;
}

fn isExecutable(path: []const u8) bool {
    const C = struct {
        extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
    };
    const z = std.heap.page_allocator.dupeSentinel(u8, path, 0) catch return false;
    defer std.heap.page_allocator.free(z);
    return C.access(z.ptr, 1) == 0; // X_OK
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "zeg utils wsl isDrvfsPath 识别 Windows 盘挂载点" {
    try std.testing.expect(isDrvfsPath("/mnt/c"));
    try std.testing.expect(isDrvfsPath("/mnt/c/"));
    try std.testing.expect(isDrvfsPath("/mnt/c/Users/alice"));
    try std.testing.expect(isDrvfsPath("/mnt/d/projects/zeg"));
    try std.testing.expect(isDrvfsPath("/mnt/C:/x"));

    // WSL's own mounts and native paths are not DrvFs.
    try std.testing.expect(!isDrvfsPath("/mnt/wsl"));
    try std.testing.expect(!isDrvfsPath("/mnt/wslg/distro"));
    try std.testing.expect(!isDrvfsPath("/mnt"));
    try std.testing.expect(!isDrvfsPath("/mnt/"));
    try std.testing.expect(!isDrvfsPath("/tmp/zeg-501/"));
    try std.testing.expect(!isDrvfsPath("/home/alice/mnt/c"));
    try std.testing.expect(!isDrvfsPath("mnt/c/x"));
    try std.testing.expect(!isDrvfsPath(""));
}

test "zeg utils wsl isWsl 与运行环境一致且结果被缓存" {
    resetWarningsForTest();
    defer resetWarningsForTest();

    const has_env = std.c.getenv("WSL_DISTRO_NAME") != null or std.c.getenv("WSL_INTEROP") != null;
    if (!has_env and !kernelReleaseMentionsMicrosoft()) {
        // Normal Linux/macOS host (CI, developer machines).
        try std.testing.expect(!isWsl());
    }
    // Cached: repeated calls agree.
    try std.testing.expectEqual(isWsl(), isWsl());
}

test "zeg utils wsl 内核版本字符串匹配 microsoft" {
    try std.testing.expect(indexOfIgnoreCase("5.15.153.1-microsoft-standard-WSL2", "microsoft") != null);
    try std.testing.expect(indexOfIgnoreCase("6.6.87.1-Microsoft-standard-WSL2", "microsoft") != null);
    try std.testing.expect(indexOfIgnoreCase("6.8.0-45-generic", "microsoft") == null);
    try std.testing.expect(indexOfIgnoreCase("", "microsoft") == null);
    try std.testing.expect(indexOfIgnoreCase("microsoft", "microsoft") != null);
}

// --- Windows Terminal detection -------------------------------------------
// These tests mutate the process environment; every variable they touch is
// saved and restored so other tests (and the developer shell) are unaffected.

const EnvC = struct {
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    extern "c" fn unsetenv(name: [*:0]const u8) c_int;
};

fn testEnvSet(name: [*:0]const u8, value: []const u8) void {
    const a = std.heap.page_allocator;
    const z = a.dupeSentinel(u8, value, 0) catch return;
    defer a.free(z);
    _ = EnvC.setenv(name, z.ptr, 1);
}

fn testEnvUnset(name: [*:0]const u8) void {
    _ = EnvC.unsetenv(name);
}

fn testEnvSave(allocator: std.mem.Allocator, name: [*:0]const u8) ?[]u8 {
    const value = std.c.getenv(name) orelse return null;
    return allocator.dupe(u8, std.mem.span(value)) catch null;
}

fn testEnvRestore(allocator: std.mem.Allocator, name: [*:0]const u8, saved: ?[]const u8) void {
    if (saved) |v| {
        testEnvSet(name, v);
        allocator.free(v);
    } else {
        testEnvUnset(name);
    }
}

test "zeg utils wsl detectWindowsTerminal 识别 Windows Terminal 与版本来源" {
    const a = std.testing.allocator;
    const names = [_][*:0]const u8{
        "WT_SESSION", "WT_PROFILE_ID",        "TERM_PROGRAM",
        "COLORTERM",  "TERM_PROGRAM_VERSION", "ZEG_NO_WT_PROBE",
    };
    var saved: [names.len]?[]u8 = undefined;
    for (names, 0..) |name, i| saved[i] = testEnvSave(a, name);
    defer for (names, 0..) |name, i| testEnvRestore(a, name, saved[i]);
    for (names) |name| testEnvUnset(name);

    // Nothing set: not Windows Terminal, no truecolor, version unknown.
    {
        const info = detectWindowsTerminal(a, false);
        try std.testing.expect(!info.detected);
        try std.testing.expect(!info.truecolor);
        try std.testing.expect(info.version() == null);
        try std.testing.expectEqual(VersionState.unknown, info.version_state);
    }

    // WT_SESSION alone detects it; without TERM_PROGRAM_VERSION the version
    // stays unknown when probing is not requested.
    {
        testEnvSet("WT_SESSION", "abc-123");
        const info = detectWindowsTerminal(a, false);
        try std.testing.expect(info.detected);
        try std.testing.expect(info.version() == null);
        try std.testing.expectEqual(VersionState.unknown, info.version_state);
    }

    // $TERM_PROGRAM_VERSION is trusted only when TERM_PROGRAM is Windows Terminal.
    {
        testEnvSet("TERM_PROGRAM", "Apple_Terminal");
        testEnvSet("TERM_PROGRAM_VERSION", "488");
        const info = detectWindowsTerminal(a, false);
        try std.testing.expect(info.detected); // WT_SESSION is still set
        try std.testing.expect(info.version() == null);

        testEnvSet("TERM_PROGRAM", "Windows_Terminal");
        testEnvSet("TERM_PROGRAM_VERSION", "1.21.2911.0");
        const wt = detectWindowsTerminal(a, false);
        try std.testing.expect(wt.detected);
        try std.testing.expectEqualStrings("1.21.2911.0", wt.version().?);
        try std.testing.expectEqual(VersionState.known, wt.version_state);
    }

    // COLORTERM advertises truecolor.
    {
        testEnvSet("COLORTERM", "truecolor");
        const info = detectWindowsTerminal(a, false);
        try std.testing.expect(info.truecolor);
        try std.testing.expectEqualStrings("truecolor", info.colorterm.?);

        testEnvSet("COLORTERM", "24bit");
        try std.testing.expect(detectWindowsTerminal(a, false).truecolor);

        testEnvSet("COLORTERM", "256");
        try std.testing.expect(!detectWindowsTerminal(a, false).truecolor);
    }

    // The interop probe can be disabled without spawning anything.
    {
        testEnvUnset("TERM_PROGRAM");
        testEnvUnset("TERM_PROGRAM_VERSION");
        testEnvSet("WT_SESSION", "abc-123");
        testEnvSet("ZEG_NO_WT_PROBE", "1");
        const info = detectWindowsTerminal(a, true);
        try std.testing.expect(info.detected);
        try std.testing.expect(info.version() == null);
        try std.testing.expectEqual(VersionState.probe_skipped_disabled, info.version_state);
    }
}

test "zeg utils wsl looksLikeVersion 只接受版本形态" {
    try std.testing.expect(looksLikeVersion("1.21.2911.0"));
    try std.testing.expect(looksLikeVersion("1.22.10352.0-beta"));
    try std.testing.expect(!looksLikeVersion(""));
    try std.testing.expect(!looksLikeVersion("Windows Terminal"));
    try std.testing.expect(!looksLikeVersion("abc"));
}

test "zeg utils wsl warnIfDrvfs 每类目录只警告一次" {
    resetWarningsForTest();
    defer resetWarningsForTest();
    if (!isWsl()) return; // Nothing to warn about outside WSL.

    // Repeated calls must not spam the log; the mask is set exactly once.
    warnIfDrvfs(.data_dir, "/mnt/c/Users/alice/zeg");
    warnIfDrvfs(.data_dir, "/mnt/c/Users/alice/zeg");
    const bit = @as(u32, 1) << @backingInt(DrvfsContext.data_dir);
    try std.testing.expect(warned_mask.load(.monotonic) & bit != 0);
}
