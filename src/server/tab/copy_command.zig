const std = @import("std");
const posix = std.posix;

/// Handles executing user-configured copy commands.
/// Spawns a child process via POSIX fork/exec, pipes text to its stdin.
pub const CopyCommand = struct {
    allocator: std.mem.Allocator,
    command: []const u8,
    args: [][]const u8,

    pub fn init(allocator: std.mem.Allocator, command: []const u8) !CopyCommand {
        var arg_list = std.ArrayList([]const u8).empty;
        errdefer arg_list.deinit(allocator);

        var it = std.mem.splitScalar(u8, command, ' ');
        while (it.next()) |part| {
            if (part.len > 0) {
                try arg_list.append(allocator, part);
            }
        }

        return CopyCommand{
            .allocator = allocator,
            .command = try allocator.dupe(u8, command),
            .args = try arg_list.toOwnedSlice(allocator),
        };
    }

    pub fn deinit(self: *CopyCommand) void {
        self.allocator.free(self.command);
        self.allocator.free(self.args);
    }

    /// Pipe text to the copy command's stdin.
    pub fn set(self: *CopyCommand, text: []const u8) !void {
        // Create pipe for child's stdin
        var pipe_fds: [2]posix.fd_t = undefined;
        try posix.pipe(&pipe_fds);
        errdefer {
            _ = posix.close(pipe_fds[0]);
            _ = posix.close(pipe_fds[1]);
        }

        const pid = try posix.fork();
        if (pid == 0) {
            // --- Child process ---
            // Close write end, redirect read end to stdin
            _ = posix.close(pipe_fds[1]);
            _ = posix.dup2(pipe_fds[0], posix.STDIN_FILENO);
            _ = posix.close(pipe_fds[0]);

            // Build null-terminated argv
            var argv_buf: [64][*:0]u8 = undefined;
            if (self.args.len > argv_buf.len) posix.exit(1);
            for (self.args, 0..) |arg, i| {
                argv_buf[i] = @ptrCast(arg.ptr);
            }
            argv_buf[self.args.len] = null;
            _ = posix.execvpZ(argv_buf[0], &argv_buf);
            posix.exit(1);
        }

        // --- Parent process ---
        _ = posix.close(pipe_fds[0]);

        // Write text to child's stdin
        var written: usize = 0;
        while (written < text.len) {
            const n = posix.write(pipe_fds[1], text.ptr + written, text.len - written);
            if (n < 0) return error.WriteFailed;
            written += @as(usize, @intCast(n));
        }
        _ = posix.close(pipe_fds[1]);

        // Wait with 1-second timeout using WNOHANG polling
        var status: posix.WaitStatus = undefined;
        const timeout_ns: u64 = 1_000_000_000;
        const poll_ns: u64 = 50_000_000;
        var waited: u64 = 0;
        while (waited < timeout_ns) {
            const pid_result = posix.waitpid(pid, &status, posix.WNOHANG);
            if (pid_result == pid) return; // Finished
            std.time.sleep(poll_ns);
            waited += poll_ns;
        }
        // Timeout reached — kill and reap
        _ = posix.kill(pid, posix.SIGTERM);
        std.time.sleep(100_000_000); // 100ms for cleanup
        _ = posix.waitpid(pid, &status, 0);
    }
};

test "zeg server tab copy_command CopyCommand 创建" {
    var cc = try CopyCommand.init(std.testing.allocator, "cat");
    defer cc.deinit();
    try std.testing.expectEqualStrings("cat", cc.command);
}
