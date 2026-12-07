/// Layout data structure tests — ported from
/// the upstream Rust utils' input/unit/layout_test.rs.
///
/// Tests layout data structure construction and behavior (SplitDirection,
/// SplitSize, PercentOrFixed, TiledPaneLayout, FloatingPaneLayout, Run
/// types). KDL parsing tests are not included because zig-kdl is a
/// streaming parser with no tree-building API — KDL parsing is tested
/// indirectly through config and keybinds tests.

const std = @import("std");
const utils = @import("utils");
const common = utils.ipc.common;

const SplitDirection = common.SplitDirection;
const SplitSize = common.SplitSize;
const PercentOrFixed = common.PercentOrFixed;
const TiledPaneLayout = common.TiledPaneLayout;
const FloatingPaneLayout = common.FloatingPaneLayout;
const Run = common.Run;
const RunCommandAction = common.RunCommandAction;
const RunPlugin = common.RunPlugin;
const RunPluginLocation = common.RunPluginLocation;
const RunPluginOrAlias = common.RunPluginOrAlias;

/// Run all layout tests. Returns 0 on success, non-zero on failure.
pub fn testLayoutParsing(allocator: std.mem.Allocator) u32 {
    var result: u32 = 0;

    inline for (.{
        testSplitDirectionIsHorizontal,
        testSplitDirectionIsVertical,
        testSplitSizePercent,
        testSplitSizeFixed,
        testPercentOrFixedToFixed,
        testPercentOrFixedToPercent,
        testFloatingPaneLayoutDefaults,
        testTiledPaneLayoutDefaults,
        testTiledPaneLayoutChildren,
        testRunCommandConstruct,
        testRunPluginConstruct,
        testPluginAliasConstruct,
        testRunPluginLocationParsing,
    }) |test_fn| {
        result |= test_fn(allocator);
    }

    return result;
}

fn runTest(allocator: std.mem.Allocator, comptime name: []const u8, test_fn: fn (std.mem.Allocator) anyerror!void) u32 {
    std.debug.print("  layout: {s} ... ", .{name});
    test_fn(allocator) catch |err| {
        std.debug.print("FAIL: {}\n", .{err});
        return 1;
    };
    std.debug.print("OK\n", .{});
    return 0;
}

// =============================================================================
// Data structure tests
// =============================================================================

fn testSplitDirectionIsHorizontal(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "SplitDirection horizontal", struct {
        fn f(_: std.mem.Allocator) !void {
            const dir: SplitDirection = .horizontal;
            try std.testing.expect(dir == .horizontal);
            try std.testing.expect(dir != .vertical);
        }
    }.f);
}

fn testSplitDirectionIsVertical(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "SplitDirection vertical", struct {
        fn f(_: std.mem.Allocator) !void {
            const dir: SplitDirection = .vertical;
            try std.testing.expect(dir == .vertical);
        }
    }.f);
}

fn testSplitSizePercent(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "SplitSize percent", struct {
        fn f(_: std.mem.Allocator) !void {
            const s: SplitSize = .{ .percent = 50 };
            try std.testing.expect(s == .percent);
            try std.testing.expectEqual(@as(u32, 50), s.percent);
        }
    }.f);
}

fn testSplitSizeFixed(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "SplitSize fixed", struct {
        fn f(_: std.mem.Allocator) !void {
            const s: SplitSize = .{ .fixed = 10 };
            try std.testing.expectEqual(@as(u32, 10), s.fixed);
        }
    }.f);
}

fn testPercentOrFixedToFixed(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "PercentOrFixed toFixed", struct {
        fn f(_: std.mem.Allocator) !void {
            const pf: PercentOrFixed = .{ .fixed = 42 };
            try std.testing.expectEqual(@as(usize, 42), pf.toFixed(100));
        }
    }.f);
}

fn testPercentOrFixedToPercent(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "PercentOrFixed toPercent", struct {
        fn f(_: std.mem.Allocator) !void {
            const pf: PercentOrFixed = .{ .percent = 50 };
            try std.testing.expectEqual(@as(usize, 50), pf.toFixed(100));
            try std.testing.expectEqual(@as(usize, 25), pf.toFixed(50));
        }
    }.f);
}

fn testFloatingPaneLayoutDefaults(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "FloatingPaneLayout defaults", struct {
        fn f(_: std.mem.Allocator) !void {
            const fp = FloatingPaneLayout{};
            try std.testing.expect(fp.name == null);
            try std.testing.expect(fp.x == null);
            try std.testing.expect(fp.y == null);
            try std.testing.expect(fp.width == null);
            try std.testing.expect(fp.height == null);
            try std.testing.expect(!fp.already_running);
        }
    }.f);
}

fn testTiledPaneLayoutDefaults(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "TiledPaneLayout defaults", struct {
        fn f(_: std.mem.Allocator) !void {
            const tp = TiledPaneLayout{ .children_split_direction = .horizontal };
            try std.testing.expect(tp.name == null);
            try std.testing.expect(tp.children.len == 0);
            try std.testing.expect(tp.run == null);
            try std.testing.expect(tp.split_size == null);
            try std.testing.expect(!tp.children_are_stacked);
        }
    }.f);
}

fn testTiledPaneLayoutChildren(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "TiledPaneLayout with children", struct {
        fn f(_: std.mem.Allocator) !void {
            const child1 = TiledPaneLayout{ .children_split_direction = .horizontal, .name = "left" };
            const child2 = TiledPaneLayout{ .children_split_direction = .horizontal, .name = "right" };
            const parent = TiledPaneLayout{
                .children_split_direction = .horizontal,
                .children = &.{ child1, child2 },
            };
            try std.testing.expect(parent.children_split_direction == .horizontal);
            try std.testing.expectEqual(@as(usize, 2), parent.children.len);
            try std.testing.expectEqualStrings("left", parent.children[0].name.?);
            try std.testing.expectEqualStrings("right", parent.children[1].name.?);
        }
    }.f);
}

fn testRunCommandConstruct(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "Run command construct", struct {
        fn f(a: std.mem.Allocator) !void {
            const cmd = RunCommandAction{
                .command = "htop",
                .args = &.{},
                .cwd = null,
            };
            const run: Run = .{ .command = cmd };
            try std.testing.expect(run == .command);
            try std.testing.expectEqualStrings("htop", run.command.command);

            const cwd_path = try a.dupe(u8, "/tmp");
            defer a.free(cwd_path);
            const cmd_with_cwd = RunCommandAction{
                .command = "bash",
                .cwd = cwd_path,
            };
            try std.testing.expectEqualStrings("/tmp", cmd_with_cwd.cwd.?);
        }
    }.f);
}

fn testRunPluginConstruct(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "Run plugin construct", struct {
        fn f(_: std.mem.Allocator) !void {
            const rp = RunPlugin{
                .location = .{
                    .location_type = .file,
                    .file_path = "tab-bar.wasm",
                },
                .configuration = .{},
            };
            try std.testing.expect(rp.location.location_type == .file);
            try std.testing.expectEqualStrings("tab-bar.wasm", rp.location.file_path.?);
        }
    }.f);
}

fn testPluginAliasConstruct(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "PluginAlias construct", struct {
        fn f(a: std.mem.Allocator) !void {
            const name = try a.dupe(u8, "status-bar");
            defer a.free(name);
            const alias = RunPluginOrAlias{ .alias = .{ .name = name } };
            try std.testing.expect(alias == .alias);
            try std.testing.expectEqualStrings("status-bar", alias.alias.name);
        }
    }.f);
}

fn testRunPluginLocationParsing(allocator: std.mem.Allocator) u32 {
    return runTest(allocator, "RunPluginLocation parsing", struct {
        fn f(_: std.mem.Allocator) !void {
            const file_loc: RunPluginLocation = .file;
            const zeg_loc: RunPluginLocation = .zeg;
            const remote_loc: RunPluginLocation = .remote;
            try std.testing.expect(file_loc == .file);
            try std.testing.expect(zeg_loc == .zeg);
            try std.testing.expect(remote_loc == .remote);
        }
    }.f);
}
