/// IPC round-trip and socket test port — ported from
/// the upstream Rust utils' ipc/tests/roundtrip_tests.rs and socket_tests.rs.
///
/// Tests IPC framing round-trips (length-prefixed JSON frames) and IPC
/// common types construction. Full protobuf round-trip encoding/decoding
/// for ClientToServerMsg and ServerToClientMsg is not yet implemented
/// (protobuf_conversion.zig currently returns null stubs).

const std = @import("std");
const utils = @import("utils");

const framing = utils.ipc.framing;
const ClientToServerMsg = utils.ipc.client_to_server.ClientToServerMsg;
const ServerToClientMsg = utils.ipc.server_to_client.ServerToClientMsg;
const common = utils.ipc.common;

/// Run all IPC round-trip tests. Returns 0 on success, non-zero on failure.
pub fn testIpcRoundtrip(allocator: std.mem.Allocator) u32 {
    var result: u32 = 0;

    inline for (.{
        testFramingClientToServerRoundtrip,
        testFramingServerToClientRoundtrip,
        testFramingClientToServerAllVariants,
        testFramingServerToClientAllVariants,

        // IPC common types
        testSizeConstruct,
        testDirectionConstruct,
        testPaneIdConstruct,
        testKeyWithModifierConstruct,
        testMouseEventConstruct,
        testTiledPaneLayoutDefault,
        testFloatingPaneLayoutDefault,
        testSplitDirectionConstruct,
        testSplitSizeConstruct,
        testRunCommandConstruct,
        testPluginRunConstruct,
    }) |test_fn| {
        result |= test_fn(allocator);
    }

    return result;
}

fn runTest(allocator: std.mem.Allocator, comptime name: []const u8, test_fn: fn (std.mem.Allocator) anyerror!void) u32 {
    std.debug.print("  ipc: {s} ... ", .{name});
    test_fn(allocator) catch |err| {
        std.debug.print("FAIL: {}\n", .{err});
        return 1;
    };
    std.debug.print("OK\n", .{});
    return 0;
}

// =============================================================================
// IPC framing round-trip tests
// =============================================================================

fn testFramingClientToServerRoundtrip(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "ClientToServerMsg framing round-trip", struct {
        fn f(a: std.mem.Allocator) !void {
            const original = ClientToServerMsg{ .action = .{
                .action = .quit,
            } };
            const encoded = try framing.encodeClientToServerMsg(a, original);
            defer a.free(encoded);

            const decoded = try framing.decodeClientToServerMsg(a, encoded[4..]);
            try std.testing.expect(decoded == .action);
            try std.testing.expect(decoded.action.action == .quit);
        }
    }.f);
}

fn testFramingServerToClientRoundtrip(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "ServerToClientMsg framing round-trip", struct {
        fn f(a: std.mem.Allocator) !void {
            const original = ServerToClientMsg{ .exit = .{
                .exit_reason = .normal,
            } };
            const encoded = try framing.encodeServerToClientMsg(a, original);
            defer a.free(encoded);

            const decoded = try framing.decodeServerToClientMsg(a, encoded[4..]);
            try std.testing.expect(decoded == .exit);
        }
    }.f);
}

fn testFramingClientToServerAllVariants(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "ClientToServerMsg all variants", struct {
        fn f(a: std.mem.Allocator) !void {
            const variants = [_]ClientToServerMsg{
                .{ .action = .{ .action = .quit } },
                .{ .action = .{ .action = .no_op } },
                .{ .action = .{ .action = .{ .switch_to_mode = .{ .input_mode = .normal } } } },
            };
            for (variants) |original| {
                const encoded = try framing.encodeClientToServerMsg(a, original);
                defer a.free(encoded);
                try std.testing.expect(encoded.len > 0);
            }
        }
    }.f);
}

fn testFramingServerToClientAllVariants(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "ServerToClientMsg all variants", struct {
        fn f(a: std.mem.Allocator) !void {
            const variants = [_]ServerToClientMsg{
                .{ .exit = .{ .exit_reason = .normal } },
                .{ .render = .{ .content = "" } },
            };
            for (variants) |original| {
                const encoded = try framing.encodeServerToClientMsg(a, original);
                defer a.free(encoded);
                try std.testing.expect(encoded.len > 0);
            }
        }
    }.f);
}

// =============================================================================
// IPC common types construction tests
// =============================================================================

fn testSizeConstruct(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "Size construct", struct {
        fn f(_: std.mem.Allocator) !void {
            const s = common.Size{ .cols = 80, .rows = 24 };
            try std.testing.expectEqual(@as(u32, 80), s.cols);
            try std.testing.expectEqual(@as(u32, 24), s.rows);
        }
    }.f);
}

fn testDirectionConstruct(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "Direction construct", struct {
        fn f(_: std.mem.Allocator) !void {
            try std.testing.expect(common.Direction.left == .left);
            try std.testing.expect(common.Direction.right == .right);
            try std.testing.expect(common.Direction.up == .up);
            try std.testing.expect(common.Direction.down == .down);
        }
    }.f);
}

fn testPaneIdConstruct(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "PaneId construct", struct {
        fn f(_: std.mem.Allocator) !void {
            const tpid = common.PaneId{ .terminal = 1 };
            const ppid = common.PaneId{ .plugin = 2 };
            try std.testing.expect(tpid == .terminal);
            try std.testing.expect(ppid == .plugin);
        }
    }.f);
}

fn testKeyWithModifierConstruct(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "KeyWithModifier construct", struct {
        fn f(_: std.mem.Allocator) !void {
            const kwm = common.KeyWithModifier.init(.left);
            try std.testing.expect(kwm.bare_key == .left);
            try std.testing.expect(!kwm.key_modifiers.contains(.ctrl));
        }
    }.f);
}

fn testMouseEventConstruct(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "MouseEvent construct", struct {
        fn f(_: std.mem.Allocator) !void {
            const me = common.MouseEvent{
                .event_type = .press,
                .left = true,
                .position = .{ .line = 10, .column = 20 },
            };
            try std.testing.expect(me.event_type == .press);
            try std.testing.expect(me.left);
            try std.testing.expectEqual(@as(i32, 10), me.position.line);
        }
    }.f);
}

fn testTiledPaneLayoutDefault(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "TiledPaneLayout default", struct {
        fn f(_: std.mem.Allocator) !void {
            const tp = common.TiledPaneLayout{ .children_split_direction = .horizontal };
            try std.testing.expect(tp.children.len == 0);
            try std.testing.expect(tp.name == null);
            try std.testing.expect(!tp.children_are_stacked);
        }
    }.f);
}

fn testFloatingPaneLayoutDefault(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "FloatingPaneLayout default", struct {
        fn f(_: std.mem.Allocator) !void {
            const fp = common.FloatingPaneLayout{};
            try std.testing.expect(fp.x == null);
            try std.testing.expect(fp.y == null);
        }
    }.f);
}

fn testSplitDirectionConstruct(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "SplitDirection construct", struct {
        fn f(_: std.mem.Allocator) !void {
            try std.testing.expect(common.SplitDirection.horizontal == .horizontal);
            try std.testing.expect(common.SplitDirection.vertical == .vertical);
        }
    }.f);
}

fn testSplitSizeConstruct(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "SplitSize construct", struct {
        fn f(_: std.mem.Allocator) !void {
            const pct = common.SplitSize{ .percent = 50 };
            const fixed = common.SplitSize{ .fixed = 10 };
            try std.testing.expect(pct == .percent);
            try std.testing.expectEqual(@as(u32, 50), pct.percent);
            try std.testing.expectEqual(@as(u32, 10), fixed.fixed);
        }
    }.f);
}

fn testRunCommandConstruct(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "RunCommandAction construct", struct {
        fn f(_: std.mem.Allocator) !void {
            const cmd = common.RunCommandAction{
                .command = "htop",
                .args = &.{},
            };
            try std.testing.expectEqualStrings("htop", cmd.command);
            try std.testing.expectEqual(@as(usize, 0), cmd.args.len);
        }
    }.f);
}

fn testPluginRunConstruct(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "RunPlugin construct", struct {
        fn f(_: std.mem.Allocator) !void {
            const rp = common.RunPlugin{
                .location = .{
                    .location_type = .file,
                    .file_path = "status-bar.wasm",
                },
                .configuration = .{},
            };
            try std.testing.expect(rp.location.location_type == .file);
            try std.testing.expectEqualStrings("status-bar.wasm", rp.location.file_path.?);
        }
    }.f);
}
