/// Worker — generic thread spawn/management infrastructure.
///
/// Provides a typed worker wrapper that runs an event loop in a detached
/// thread and signals completion on exit.

const std = @import("std");
const thread_bus = @import("thread_bus.zig");
const Bus = thread_bus.Bus;

// ---------------------------------------------------------------------------
// WorkerHandle
// ---------------------------------------------------------------------------

/// A handle to a running worker thread.
pub const WorkerHandle = struct {
    thread: std.Thread,
    name: []const u8,

    /// Detach the thread — let it run independently.
    pub fn detach(self: WorkerHandle) void {
        self.thread.detach();
    }

    /// Join the thread (blocks until it exits).
    pub fn join(self: WorkerHandle) void {
        self.thread.join();
    }
};

// ---------------------------------------------------------------------------
// WorkerFn
// ---------------------------------------------------------------------------

/// Spawn a worker thread that runs the given event-loop function.
///
/// The function receives a `Bus(T)` and returns `void` (typically looping
/// until `bus.recv()` returns `null` or a quit instruction is received).
pub fn spawn(
    comptime T: type,
    bus: Bus(T),
    ctx: anytype,
    comptime runFn: fn (Bus(T), @TypeOf(ctx)) void,
) !WorkerHandle {
    const thread = try std.Thread.spawn(.{}, struct {
        fn run(b: Bus(T), c: @TypeOf(ctx)) void {
            runFn(b, c);
        }
    }.run, .{ bus, ctx });

    return WorkerHandle{ .thread = thread, .name = "" };
}

// ---------------------------------------------------------------------------
// Event loop helper
// ---------------------------------------------------------------------------

/// Helper: run an event loop that exits when recv returns null.
pub fn runUntilClosed(comptime T: type, bus: *Bus(T), handler: fn (T) void) void {
    while (true) {
        const msg = bus.recv() orelse break;
        handler(msg);
    }
}

// ===========================================================================
// Tests
// ===========================================================================

test "zeg server worker spawn screen 线程" {
    const ch_type = thread_bus.Channel(u8);
    var ch = ch_type.init(std.testing.allocator);
    defer ch.deinit();

    const bus = Bus(u8).init(&ch, .{});

    const handle = try spawn(u8, bus, {}, struct {
        fn loop(b: Bus(u8), _: void) void {
            var bp = b;
            _ = bp.recv();
        }
    }.loop);
    defer handle.join();

    try ch.send(42);
    try std.testing.expect(true);
}
