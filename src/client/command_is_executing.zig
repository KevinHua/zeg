/// Command is executing — mutex+condvar for blocking/unblocking the input thread
/// during long-running actions.

const std = @import("std");
const utils = @import("utils");

/// Command is executing state — tracks whether a long-running command is active.
pub const CommandIsExecuting = struct {
    allocator: std.mem.Allocator,
    is_executing: bool,
    mutex: std.Thread.Mutex,
    condvar: std.Thread.ConditionalVariable,

    pub fn init(allocator: std.mem.Allocator) CommandIsExecuting {
        return CommandIsExecuting{
            .allocator = allocator,
            .is_executing = false,
            .mutex = std.Thread.Mutex{},
            .condvar = std.Thread.ConditionalVariable{},
        };
    }

    pub fn deinit(self: *CommandIsExecuting) void {
        _ = self;
    }

    /// Check if a command is currently executing.
    pub fn isExecuting(self: *CommandIsExecuting) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.is_executing;
    }

    /// Block the input thread until a command finishes executing.
    pub fn block(self: *CommandIsExecuting) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        while (self.is_executing) {
            self.condvar.wait(&self.mutex);
        }
    }

    /// Unblock the input thread — signal that a command has finished.
    pub fn unblock(self: *CommandIsExecuting) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        self.is_executing = false;
        self.condvar.signal();
    }

    /// Set the executing state.
    pub fn setExecuting(self: *CommandIsExecuting, executing: bool) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        self.is_executing = executing;
        if (!executing) {
            self.condvar.signal();
        }
    }
};

test "zeg client command is executing init" {
    const allocator = std.heap.page_allocator;
    var cmd = CommandIsExecuting.init(allocator);
    defer cmd.deinit();

    try std.testing.expect(!cmd.isExecuting());

    cmd.setExecuting(true);
    try std.testing.expect(cmd.isExecuting());

    cmd.unblock();
    try std.testing.expect(!cmd.isExecuting());
}

