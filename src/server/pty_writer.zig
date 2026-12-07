/// PTY writer — writing bytes to terminal processes.

const std = @import("std");
const builtin = @import("builtin");
const Bus = @import("thread_bus.zig").Bus;

const TIOCSWINSZ: u64 = switch (builtin.os.tag) {
    .linux => 0x5414,
    else => 0x80087467, // macOS _IOW('t', 103, struct winsize)
};

// C externs
const C = struct {
    extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
    extern "c" fn ioctl(fd: i32, request: u64, ...) i32;
};

/// Instructions for the PTY writer thread.
pub const PtyWriteInstruction = union(enum) {
    write: WriteToPtyPayload,
    resize_pty: ResizePtyPayload,
    start_caching_resizes,
    apply_cached_resizes,
    exit,
};

pub const WriteToPtyPayload = struct {
    fd: i32,
    bytes: []const u8,
};

pub const ResizePtyPayload = struct {
    fd: i32,
    cols: u16,
    rows: u16,
};

/// Maximum pending bytes per terminal before dropping the buffer.
const max_pending_bytes: usize = 10 * 1024 * 1024; // 10 MB

/// A chunk of bytes waiting to be written to a terminal's stdin.
const PendingWrite = struct {
    bytes: []const u8,
    offset: usize,
};

/// Thread that processes PTY write instructions and manages pending writes.
pub const PtyWriterThread = struct {
    allocator: std.mem.Allocator,
    bus: Bus(PtyWriteInstruction),
    running: bool,
    /// Pending writes per fd (fd -> queue of pending writes)
    pending: std.AutoHashMap(i32, std.ArrayList(PendingWrite)),
    /// Whether resize caching is enabled.
    cache_resizes: bool = false,
    /// Cached resize events (fd -> last resize for that fd).
    cached_resizes: std.AutoHashMap(i32, ResizePtyPayload),

    pub fn init(allocator: std.mem.Allocator, bus: Bus(PtyWriteInstruction)) PtyWriterThread {
        return .{
            .allocator = allocator,
            .bus = bus,
            .running = false,
            .pending = std.AutoHashMap(i32, std.ArrayList(PendingWrite)).init(allocator),
            .cached_resizes = std.AutoHashMap(i32, ResizePtyPayload).init(allocator),
        };
    }

    pub fn deinit(self: *PtyWriterThread) void {
        var iter = self.pending.valueIterator();
        while (iter.next()) |list| list.deinit(self.allocator);
        self.pending.deinit();
        self.cached_resizes.deinit();
    }

    pub fn run(self: *PtyWriterThread) void {
        self.running = true;
        defer self.running = false;

        while (self.running) {
            // If pending writes exist, use a non-blocking check
            const has_pending = self.pending.count() > 0;
            const instr = if (has_pending)
                self.bus.recv() // will block; pending drain happens after recv
            else
                self.bus.recv();

            if (instr) |msg| {
                self.handle(msg);
            } else {
                break;
            }

            // Drain after handling
            var fds = std.ArrayList(i32).empty;
            defer fds.deinit(self.allocator);
            var iter = self.pending.keyIterator();
            while (iter.next()) |fd| {
                fds.append(self.allocator, fd.*) catch {};
            }
            for (fds.items) |fd| {
                self.drainPending(fd);
            }
        }
    }

    fn handle(self: *PtyWriterThread, instr: PtyWriteInstruction) void {
        switch (instr) {
            .write => |p| {
                // Add to pending queue
                const entry = self.pending.getPtr(p.fd) orelse {
                    var list = std.ArrayList(PendingWrite).empty;
                    list.append(self.allocator, .{ .bytes = p.bytes, .offset = 0 }) catch return;
                    self.pending.put(p.fd, list) catch return;
                    // Try to drain immediately
                    self.drainPending(p.fd);
                    return;
                };
                // Check buffer limits
                const queued: usize = blk: {
                    var total: usize = 0;
                    for (entry.items) |w| {
                        total += w.bytes.len - w.offset;
                    }
                    break :blk total;
                };
                if (queued + p.bytes.len > max_pending_bytes) {
                    entry.clearRetainingCapacity();
                }
                entry.append(self.allocator, .{ .bytes = p.bytes, .offset = 0 }) catch {};
                self.drainPending(p.fd);
            },
            .resize_pty => |p| {
                if (self.cache_resizes) {
                    // Store in cache — last resize per fd wins
                    self.cached_resizes.put(p.fd, p) catch {};
                } else {
                    self.applyResize(p.fd, p);
                }
            },
            .start_caching_resizes => {
                self.cache_resizes = true;
            },
            .apply_cached_resizes => {
                self.cache_resizes = false;
                // Apply all cached resizes (last per fd wins)
                var iter = self.cached_resizes.iterator();
                while (iter.next()) |entry| {
                    self.applyResize(entry.key_ptr.*, entry.value_ptr.*);
                }
                self.cached_resizes.clearRetainingCapacity();
            },
            .exit => {
                self.running = false;
            },
        }
    }

    /// Apply a resize using ioctl(TIOCSWINSZ).
    fn applyResize(self: *PtyWriterThread, fd: i32, p: ResizePtyPayload) void {
        _ = self;
        const winsize = extern struct {
            ws_row: u16,
            ws_col: u16,
            ws_xpixel: u16,
            ws_ypixel: u16,
        };
        var ws = winsize{ .ws_row = p.rows, .ws_col = p.cols, .ws_xpixel = 0, .ws_ypixel = 0 };
        _ = C.ioctl(fd, TIOCSWINSZ, &ws);
    }

    /// Try to write pending bytes for a given fd.
    fn drainPending(self: *PtyWriterThread, fd: i32) void {
        const queue = self.pending.getPtr(fd) orelse return;
        while (queue.items.len > 0) {
            const front = &queue.items[0];
            const remaining = front.bytes[front.offset..];
            if (remaining.len == 0) {
                _ = queue.swapRemove(0);
                continue;
            }
            const n = C.write(fd, remaining.ptr, remaining.len);
            if (n < 0) {
                const err = std.c._errno().*;
                if (err == @as(c_int, 35)) break; // EAGAIN — stop draining, will retry
                // Real error — discard remaining writes for this fd
                break;
            }
            front.offset += @as(usize, @intCast(n));
            if (front.offset >= front.bytes.len) {
                _ = queue.swapRemove(0);
            }
        }
        if (queue.items.len == 0) {
            queue.deinit(self.allocator);
            _ = self.pending.remove(fd);
        }
    }
};

test "zeg server pty_writer PtyWriteInstruction 构造" {
    const instr: PtyWriteInstruction = .exit;
    try std.testing.expect(instr == .exit);
}

test "zeg server pty_writer ResizePtyPayload 构造" {
    const payload: ResizePtyPayload = .{ .fd = 0, .cols = 80, .rows = 24 };
    try std.testing.expect(payload.fd == 0);
    try std.testing.expect(payload.cols == 80);
    try std.testing.expect(payload.rows == 24);
}

test "zeg server pty_writer PtyWriterThread init/deinit" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(PtyWriteInstruction).init(std.testing.allocator);
    defer ch.deinit();
    var thread = PtyWriterThread.init(std.testing.allocator, Bus(PtyWriteInstruction).init(&ch, .{}));
    defer thread.deinit();
    try std.testing.expect(!thread.running);
}
