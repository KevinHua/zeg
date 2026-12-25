/// Shared CLI runtime helpers: socket probe, server spawn, daemonize.
const std = @import("std");
const builtin = @import("builtin");
const utils = @import("utils");
const cli_posix = @import("cli_posix.zig");
const C = cli_posix.C;
const AF_UNIX = cli_posix.AF_UNIX;
const SOCK_STREAM = cli_posix.SOCK_STREAM;
const SOCKADDR_UN_LEN = cli_posix.SOCKADDR_UN_LEN;
const SockAddrUnix = cli_posix.SockAddrUnix;
const cli_types = @import("cli_types.zig");
const CliOptions = cli_types.CliOptions;

/// Test if a string is a known CLI subcommand.
/// Try to connect to the server socket to verify it's accepting connections.
pub fn canConnectToServer(socket_path: []const u8) bool {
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

/// Spawn the server as a background process (matching Zeg's spawn_server).
/// Uses fork+exec to start the server in a child process. The server daemonizes
/// internally (double-fork), so this function returns after the intermediate
/// child exits.
pub fn spawnServer(allocator: std.mem.Allocator, exe_name: []const u8, socket_path: []const u8, opts: CliOptions) !void {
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

/// Daemonize the current process (double-fork + setsid).
/// After returning, the process is fully detached from the terminal.
pub fn daemonize() void {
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
