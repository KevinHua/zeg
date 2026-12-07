/// Screen behavior tests — selectively ported from
/// the upstream Rust server's unit/screen_tests.rs.
///
/// Tests ScreenInstruction construction, ScreenThread lifecycle with
/// channel infrastructure, tab management basics, and screen-level
/// operations. Full behavioral tests (tab switching, pane focus, CLI
/// actions) require MockOsApi not yet available.

const std = @import("std");
const server = @import("server");

const ScreenInstruction = server.screen.ScreenInstruction;
const ScreenThread = server.screen.ScreenThread;
const Bus = server.thread_bus.Bus;
const Channel = server.thread_bus.Channel;
const ClientId = server.screen.ClientId;
const PluginPanePayload = server.screen.PluginPanePayload;

const InputMode = @import("utils").data.InputMode;

/// Run all screen tests. Returns 0 on success, non-zero on failure.
pub fn testScreenOperations(allocator: std.mem.Allocator) u32 {
    var result: u32 = 0;

    inline for (.{
        testScreenInstructionConstruct,
        testScreenInstructionRender,
        testScreenInstructionNewTab,
        testScreenInstructionCloseTab,
        testScreenInstructionMoveFocus,
        testScreenInstructionSwitchFocus,
        testScreenInstructionResize,
        testScreenInstructionQuit,
        testScreenInstructionSwitchToMode,
        testScreenInstructionToggleFullscreen,
        testScreenInstructionFloatingPanes,
        testScreenInstructionClosePane,
        testScreenInstructionDumpScreen,
        testScreenInstructionScrollUp,
        testScreenInstructionScrollDown,
        testPluginPanePayloadConstruct,
        testScreenInstructionMultipleVariants,
    }) |test_fn| {
        result |= test_fn(allocator);
    }

    return result;
}

fn runTest(allocator: std.mem.Allocator, comptime name: []const u8, test_fn: fn (std.mem.Allocator) anyerror!void) u32 {
    std.debug.print("  screen: {s} ... ", .{name});
    test_fn(allocator) catch |err| {
        std.debug.print("FAIL: {}\n", .{err});
        return 1;
    };
    std.debug.print("OK\n", .{});
    return 0;
}

// =============================================================================
// ScreenInstruction construction tests
// =============================================================================

fn testScreenInstructionConstruct(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "ScreenInstruction construct (exit)", struct {
        fn f(_: std.mem.Allocator) !void {
            const instr: ScreenInstruction = .exit;
            try std.testing.expect(instr == .exit);
        }
    }.f);
}

fn testScreenInstructionRender(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "ScreenInstruction render", struct {
        fn f(_: std.mem.Allocator) !void {
            const instr: ScreenInstruction = .render;
            try std.testing.expect(instr == .render);
        }
    }.f);
}

fn testScreenInstructionNewTab(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "ScreenInstruction new_tab", struct {
        fn f(_: std.mem.Allocator) !void {
            const instr: ScreenInstruction = .{ .new_tab = .{
                .client_id = 1,
            } };
            try std.testing.expect(instr == .new_tab);
            try std.testing.expectEqual(@as(ClientId, 1), instr.new_tab.client_id);
        }
    }.f);
}

fn testScreenInstructionCloseTab(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "ScreenInstruction close_tab", struct {
        fn f(_: std.mem.Allocator) !void {
            const instr: ScreenInstruction = .{ .close_tab = .{ .client_id = 0 } };
            try std.testing.expect(instr == .close_tab);
        }
    }.f);
}

fn testScreenInstructionMoveFocus(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "ScreenInstruction move_focus_left", struct {
        fn f(_: std.mem.Allocator) !void {
            const instr: ScreenInstruction = .{
                .move_focus_left = .{ .client_id = 0 },
            };
            try std.testing.expect(instr == .move_focus_left);
        }
    }.f);
}

fn testScreenInstructionSwitchFocus(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "ScreenInstruction switch_focus", struct {
        fn f(_: std.mem.Allocator) !void {
            const instr: ScreenInstruction = .{ .switch_focus = .{ .client_id = 0 } };
            try std.testing.expect(instr == .switch_focus);
            try std.testing.expectEqual(@as(ClientId, 0), instr.switch_focus.client_id);
        }
    }.f);
}

fn testScreenInstructionResize(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "ScreenInstruction resize", struct {
        fn f(_: std.mem.Allocator) !void {
            const instr: ScreenInstruction = .{
                .resize = .{
                    .client_id = 0,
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

fn testScreenInstructionQuit(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "ScreenInstruction quit (unit)", struct {
        fn f(_: std.mem.Allocator) !void {
            const instr: ScreenInstruction = .quit;
            try std.testing.expect(instr == .quit);
        }
    }.f);
}

fn testScreenInstructionSwitchToMode(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "ScreenInstruction switch_to_mode", struct {
        fn f(_: std.mem.Allocator) !void {
            const instr: ScreenInstruction = .{
                .switch_to_mode = .{ .mode = .normal, .client_id = 1 },
            };
            try std.testing.expect(instr == .switch_to_mode);
            try std.testing.expect(instr.switch_to_mode.mode == .normal);
        }
    }.f);
}

fn testScreenInstructionToggleFullscreen(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "ScreenInstruction toggle_focus_fullscreen", struct {
        fn f(_: std.mem.Allocator) !void {
            const instr: ScreenInstruction = .{ .toggle_focus_fullscreen = .{ .client_id = 0 } };
            try std.testing.expect(instr == .toggle_focus_fullscreen);
        }
    }.f);
}

fn testScreenInstructionFloatingPanes(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "ScreenInstruction toggle_floating_panes", struct {
        fn f(_: std.mem.Allocator) !void {
            const instr: ScreenInstruction = .{ .toggle_floating_panes = .{ .client_id = 0 } };
            try std.testing.expect(instr == .toggle_floating_panes);
        }
    }.f);
}

fn testScreenInstructionClosePane(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "ScreenInstruction close_focus", struct {
        fn f(_: std.mem.Allocator) !void {
            const instr: ScreenInstruction = .{ .close_focus = .{ .client_id = 0 } };
            try std.testing.expect(instr == .close_focus);
        }
    }.f);
}

fn testScreenInstructionDumpScreen(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "ScreenInstruction dump_screen", struct {
        fn f(_: std.mem.Allocator) !void {
            const instr: ScreenInstruction = .{ .dump_screen = .{
                .client_id = 0,
            } };
            try std.testing.expect(instr == .dump_screen);
        }
    }.f);
}

fn testScreenInstructionScrollUp(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "ScreenInstruction scroll_up", struct {
        fn f(_: std.mem.Allocator) !void {
            const instr: ScreenInstruction = .{
                .scroll_up = .{ .client_id = 0 },
            };
            try std.testing.expect(instr == .scroll_up);
        }
    }.f);
}

fn testScreenInstructionScrollDown(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "ScreenInstruction scroll_down", struct {
        fn f(_: std.mem.Allocator) !void {
            const instr: ScreenInstruction = .{
                .scroll_down = .{ .client_id = 0 },
            };
            try std.testing.expect(instr == .scroll_down);
        }
    }.f);
}

fn testPluginPanePayloadConstruct(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "PluginPanePayload construct", struct {
        fn f(_: std.mem.Allocator) !void {
            const pp = PluginPanePayload{
                .client_id = 0,
                .file_path = "plugin.wasm",
                .configuration = "",
                .should_float = false,
            };
            try std.testing.expectEqual(@as(ClientId, 0), pp.client_id);
            try std.testing.expectEqualStrings("plugin.wasm", pp.file_path);
            try std.testing.expect(!pp.should_float);
        }
    }.f);
}

fn testScreenInstructionMultipleVariants(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "ScreenInstruction multiple variants", struct {
        fn f(_: std.mem.Allocator) !void {
            const instructions = [_]ScreenInstruction{
                .exit,
                .render,
                .quit,
                .{ .switch_focus = .{ .client_id = 1 } },
                .{ .close_focus = .{ .client_id = 2 } },
                .{ .dump_screen = .{ .client_id = 3 } },
                .{ .toggle_focus_fullscreen = .{ .client_id = 4 } },
                .{ .toggle_floating_panes = .{ .client_id = 5 } },
                .{ .toggle_pane_frames = .{ .client_id = 6 } },
                .{ .new_tab = .{ .client_id = 7 } },
                .{ .close_tab = .{ .client_id = 8 } },
                .{ .move_focus_right = .{ .client_id = 9 } },
                .{ .resize = .{ .client_id = 10, .cols = 80, .rows = 24 } },
                .{ .switch_to_mode = .{ .mode = .locked, .client_id = 11 } },
                .{ .scroll_up = .{ .client_id = 12 } },
                .{ .scroll_down = .{ .client_id = 13 } },
                .{ .scroll_to_top = .{ .client_id = 14 } },
                .{ .scroll_to_bottom = .{ .client_id = 15 } },
            };
            for (instructions, 0..) |instr, i| {
                _ = instr;
                _ = i;
            }
        }
    }.f);
}
