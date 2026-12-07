/// Pipe handler — FIFO-based CLI and keybind pipe infrastructure.
///
/// Creates named pipes (FIFOs) in the session socket directory and
/// reads JSON commands from them, dispatching to the server event loop.
///
/// Supports clean shutdown via an atomic stop flag checked in the read loop.

const std = @import("std");
const thread_bus = @import("thread_bus.zig");
const ServerInstruction = thread_bus.ServerInstruction;

const C = struct {
    extern "c" fn mkfifo(path: [*:0]const u8, mode: u16) i32;
    extern "c" fn open(path: [*:0]const u8, flags: u32, mode: u32) i32;
    extern "c" fn read(fd: i32, buf: [*]u8, count: usize) isize;
    extern "c" fn close(fd: i32) i32;
    extern "c" fn unlink(path: [*:0]const u8) i32;
};

/// Global stop flag — set to true by the server to signal the pipe handler
/// to exit its read loop. Using a module-level atomic avoids needing to thread
/// a stop channel through the FIFO read path.
var stop_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

/// Signal the pipe handler to stop. Called by Server.shutdown() before join.
pub fn requestStop() void {
    stop_flag.store(true, .monotonic);
}

/// Reset the stop flag (for testing).
pub fn resetStop() void {
    stop_flag.store(false, .monotonic);
}

/// Run the pipe handler background thread.
/// Creates FIFOs at `socket_dir`/cli-pipe and `socket_dir`/keybind-pipe,
/// reads JSON frames from them, and sends ServerInstructions.
/// Exits when stop_flag is set, allowing clean thread join.
pub fn run(allocator: std.mem.Allocator, socket_dir: []const u8, send_to_server: thread_bus.SenderWithContext(ServerInstruction)) void {
    defer resetStop();

    const cli_path = std.fs.path.joinZ(allocator, &.{ socket_dir, "cli-pipe" }) catch {
        return;
    };
    defer allocator.free(cli_path);

    const keybind_path = std.fs.path.joinZ(allocator, &.{ socket_dir, "keybind-pipe" }) catch return;
    defer allocator.free(keybind_path);

    // Create FIFOs (ignore EEXIST for reconnection)
    _ = C.mkfifo(cli_path, 0o600);
    _ = C.mkfifo(keybind_path, 0o600);

    // Open FIFOs (O_RDWR to avoid blocking on open; O_NONBLOCK for non-blocking read)
    const fifo_flags: u32 = @bitCast(std.posix.O{ .ACCMODE = .RDWR, .NONBLOCK = true, .CLOEXEC = true });
    const cli_fd = C.open(cli_path, fifo_flags, 0);
    const keybind_fd = C.open(keybind_path, fifo_flags, 0);

    if (cli_fd < 0) {
        return;
    }
    if (keybind_fd < 0) {
        _ = C.close(cli_fd);
        return;
    }
    defer _ = C.close(cli_fd);
    defer _ = C.close(keybind_fd);


    var buf: [4096]u8 = undefined;

    // Read loop — alternate between cli and keybind FIFOs
    while (!stop_flag.load(.monotonic)) {
        const cli_n = C.read(cli_fd, &buf, buf.len);
        if (cli_n > 0) {
            const data = buf[0..@as(usize, @intCast(cli_n))];
            handlePipeData(allocator, &send_to_server, "cli-pipe", data);
        }

        const keybind_n = C.read(keybind_fd, &buf, buf.len);
        if (keybind_n > 0) {
            const data = buf[0..@as(usize, @intCast(keybind_n))];
            handlePipeData(allocator, &send_to_server, "keybind-pipe", data);
        }

        // Sleep briefly to avoid busy-waiting when no data
        const timespec = extern struct { tv_sec: i64, tv_nsec: i64 };
        const TsC = struct {
            extern "c" fn nanosleep(rqtp: *const timespec, rmtp: ?*timespec) i32;
        };
        var ts = timespec{ .tv_sec = 0, .tv_nsec = 50_000_000 }; // 50ms
        _ = TsC.nanosleep(&ts, null);
    }
}

/// Parse and dispatch data from a pipe. Sends the raw bytes through the channel.
/// Ownership: server event loop frees instruction data after processing.
fn handlePipeData(allocator: std.mem.Allocator, sender: *const thread_bus.SenderWithContext(ServerInstruction), pipe_name: []const u8, data: []const u8) void {
    const owned_name = allocator.dupe(u8, pipe_name) catch {
        return;
    };
    const owned_data = allocator.dupe(u8, data) catch {
        allocator.free(owned_name);
        return;
    };

    sender.send(.{ .cli_pipe_output = .{ .pipe_name = owned_name, .output = owned_data } }) catch {
        allocator.free(owned_name);
        allocator.free(owned_data);
    };
}
