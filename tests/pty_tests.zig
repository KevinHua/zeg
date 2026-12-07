/// PTY test port — ported from the upstream Rust server's unit/pty_tests.rs.
///
/// Tests PtyInstruction construction, PtyThread lifecycle, and PTY channel
/// infrastructure. Full PTY behavioral tests (foreground detection, CWD
/// tracking, OSC7) require MockOsApi infrastructure not yet available.

const std = @import("std");
const server = @import("server");

const PtyThread = server.pty.PtyThread;
const PtyInstruction = server.pty.PtyInstruction;
const PtyWriteInstruction = server.pty_writer.PtyWriteInstruction;
const Bus = server.thread_bus.Bus;
const Channel = server.thread_bus.Channel;

/// Run all PTY tests. Returns 0 on success, non-zero on failure.
pub fn testPtyOperations(allocator: std.mem.Allocator) u32 {
    var result: u32 = 0;

    inline for (.{
        testPtyInstructionConstruct,
        testPtyInstructionNewPane,
        testPtyInstructionResize,
        testPtyInstructionWrite,
        testPtyInstructionClosePane,
        testPtyWriteInstructionConstruct,
        testPtyWriteInstructionResize,
        testPtyChannelSendReceive,
        testPtyThreadInitDeinit,
    }) |test_fn| {
        result |= test_fn(allocator);
    }

    return result;
}

fn runTest(allocator: std.mem.Allocator, comptime name: []const u8, test_fn: fn (std.mem.Allocator) anyerror!void) u32 {
    std.debug.print("  pty: {s} ... ", .{name});
    test_fn(allocator) catch |err| {
        std.debug.print("FAIL: {}\n", .{err});
        return 1;
    };
    std.debug.print("OK\n", .{});
    return 0;
}

fn testPtyInstructionConstruct(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "PtyInstruction construct", struct {
        fn f(_: std.mem.Allocator) !void {
            const instr: PtyInstruction = .exit;
            try std.testing.expect(instr == .exit);
        }
    }.f);
}

fn testPtyInstructionNewPane(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "PtyInstruction new_pane", struct {
        fn f(_: std.mem.Allocator) !void {
            const instr: PtyInstruction = .{
                .new_pane = .{
                    .pane_id = 42,
                    .tab_id = 1,
                    .pid = 100,
                    .fd = 3,
                },
            };
            try std.testing.expect(instr == .new_pane);
            try std.testing.expectEqual(@as(usize, 42), instr.new_pane.pane_id);
            try std.testing.expectEqual(@as(usize, 1), instr.new_pane.tab_id);
        }
    }.f);
}

fn testPtyInstructionResize(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "PtyInstruction resize", struct {
        fn f(_: std.mem.Allocator) !void {
            const instr: PtyInstruction = .{
                .resize = .{
                    .tab_id = 0,
                    .cols = 120,
                    .rows = 40,
                },
            };
            try std.testing.expect(instr == .resize);
            try std.testing.expectEqual(@as(usize, 120), instr.resize.cols);
            try std.testing.expectEqual(@as(usize, 40), instr.resize.rows);
        }
    }.f);
}

fn testPtyInstructionWrite(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "PtyInstruction write_to_pane_id", struct {
        fn f(_: std.mem.Allocator) !void {
            const instr: PtyInstruction = .{
                .write_to_pane_id = .{
                    .pane_id = 1,
                    .bytes = "hello",
                },
            };
            try std.testing.expect(instr == .write_to_pane_id);
            try std.testing.expectEqualStrings("hello", instr.write_to_pane_id.bytes);
        }
    }.f);
}

fn testPtyInstructionClosePane(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "PtyInstruction close_pane", struct {
        fn f(_: std.mem.Allocator) !void {
            const instr: PtyInstruction = .{ .close_pane = .{ .pane_id = 42 } };
            try std.testing.expect(instr == .close_pane);
            try std.testing.expectEqual(@as(usize, 42), instr.close_pane.pane_id);
        }
    }.f);
}

fn testPtyWriteInstructionConstruct(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "PtyWriteInstruction construct", struct {
        fn f(_: std.mem.Allocator) !void {
            const instr: PtyWriteInstruction = .exit;
            try std.testing.expect(instr == .exit);
        }
    }.f);
}

fn testPtyWriteInstructionResize(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "PtyWriteInstruction resize", struct {
        fn f(_: std.mem.Allocator) !void {
            const instr: PtyWriteInstruction = .{
                .resize_pty = .{
                    .fd = 0,
                    .cols = 80,
                    .rows = 24,
                },
            };
            try std.testing.expectEqual(@as(u16, 80), instr.resize_pty.cols);
            try std.testing.expectEqual(@as(u16, 24), instr.resize_pty.rows);
        }
    }.f);
}

fn testPtyChannelSendReceive(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "PtyInstruction channel send/receive", struct {
        fn f(a: std.mem.Allocator) !void {
            var ch = Channel(PtyInstruction).init(a);
            defer ch.deinit();

            try ch.send(.exit);
            try ch.send(.{ .close_pane = .{ .pane_id = 5 } });

            const msg1 = ch.receive().?;
            try std.testing.expect(msg1 == .exit);

            const msg2 = ch.receive().?;
            try std.testing.expect(msg2 == .close_pane);
            try std.testing.expectEqual(@as(usize, 5), msg2.close_pane.pane_id);
        }
    }.f);
}

fn testPtyThreadInitDeinit(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "PtyThread init/deinit", struct {
        fn f(a: std.mem.Allocator) !void {
            var ch = Channel(PtyInstruction).init(a);
            defer ch.deinit();

            var pt = PtyThread.init(a, Bus(PtyInstruction).init(&ch, .{}));
            defer pt.deinit();

            try std.testing.expect(!pt.running);
        }
    }.f);
}
