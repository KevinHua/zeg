/// Tab — tab management, layout application, and mouse handling.

const std = @import("std");
const TerminalPane = @import("../panes/terminal_pane.zig").TerminalPane;

pub const tab_manager = @import("tab_manager.zig");
pub const TabInfo = tab_manager.TabInfo;
pub const Tab = tab_manager.Tab;
pub const TabManager = tab_manager.TabManager;

// Submodules
pub const clipboard = @import("clipboard.zig");
pub const copy_command = @import("copy_command.zig");
pub const swap_layouts = @import("swap_layouts.zig");
pub const layout_applier = @import("layout_applier.zig");
pub const mouse_handler = @import("mouse_handler.zig");

comptime {
    _ = @import("clipboard.zig");
    _ = @import("copy_command.zig");
    _ = @import("swap_layouts.zig");
    _ = @import("layout_applier.zig");
    _ = @import("mouse_handler.zig");
}

test "zeg server tab TabInfo 构造" {
    const ti = TabInfo{ .id = 1, .position = 0, .name = "tab1" };
    try std.testing.expectEqual(@as(usize, 1), ti.id);
    try std.testing.expectEqualStrings("tab1", ti.name);
}

test "zeg server tab TabManager 创建标签页" {
    var tm = TabManager.init(std.testing.allocator);
    defer tm.deinit();
    try std.testing.expectEqual(@as(usize, 0), tm.tabCount());
}

test "zeg server tab TabManager 添加标签页" {
    var tm = TabManager.init(std.testing.allocator);
    defer tm.deinit();
    try tm.newTabWithPane(80, 24, "main");
    try std.testing.expectEqual(@as(usize, 1), tm.tabCount());
    try std.testing.expect(tm.activeTab() != null);
}


test "zeg server tab TabManager 切换标签页" {
    var tm = TabManager.init(std.testing.allocator);
    defer tm.deinit();
    try tm.newTabWithPane(80, 24, "main");
    try tm.newTabWithPane(80, 24, "editor");
    try tm.newTabWithPane(80, 24, "terminal");

    try std.testing.expectEqual(@as(usize, 3), tm.tabCount());
    try std.testing.expectEqual(@as(usize, 2), tm.active_tab_idx); // last added is active

    tm.switchTab(0);
    try std.testing.expectEqual(@as(usize, 0), tm.active_tab_idx);
}

test "zeg server tab TabManager 切换下一个标签页" {
    var tm = TabManager.init(std.testing.allocator);
    defer tm.deinit();
    try tm.newTabWithPane(80, 24, "1");
    try tm.newTabWithPane(80, 24, "2");

    try std.testing.expectEqual(@as(usize, 1), tm.active_tab_idx);
    tm.nextTab();
    try std.testing.expectEqual(@as(usize, 0), tm.active_tab_idx); // wrap around
}

test "zeg server tab TabManager toggleTab 一致性与单标签页不退出" {
    var tm = TabManager.init(std.testing.allocator);
    defer tm.deinit();

    // A single tab is a no-op: it must not switch or exit.
    try tm.newTabWithPane(80, 24, "only");
    try std.testing.expect(!tm.toggleTab());
    try std.testing.expectEqual(@as(usize, 0), tm.active_tab_idx);

    // Two tabs toggle back and forth, reporting a change each time.
    try tm.newTabWithPane(80, 24, "second");
    try std.testing.expectEqual(@as(usize, 1), tm.active_tab_idx);
    try std.testing.expect(tm.toggleTab());
    try std.testing.expectEqual(@as(usize, 0), tm.active_tab_idx);
    try std.testing.expect(tm.toggleTab());
    try std.testing.expectEqual(@as(usize, 1), tm.active_tab_idx);

    // Three tabs behave the same way (toggle to the previously active tab).
    try tm.newTabWithPane(80, 24, "third");
    try std.testing.expectEqual(@as(usize, 2), tm.active_tab_idx);
    try std.testing.expect(tm.toggleTab());
    try std.testing.expectEqual(@as(usize, 1), tm.active_tab_idx);
    try std.testing.expect(tm.toggleTab());
    try std.testing.expectEqual(@as(usize, 2), tm.active_tab_idx);
}

test "zeg server tab TabManager 关闭标签页" {
    var tm = TabManager.init(std.testing.allocator);
    defer tm.deinit();
    try tm.newTabWithPane(80, 24, "1");
    try tm.newTabWithPane(80, 24, "2");
    try tm.newTabWithPane(80, 24, "3");

    tm.switchTab(1);
    tm.closeActiveTab();
    try std.testing.expectEqual(@as(usize, 2), tm.tabCount());
}

test "zeg server tab Tab Tab 聚焦切换" {
    const alloc = std.testing.allocator;
    var tab = try Tab.init(alloc, 1, 0, "test");
    defer tab.deinit();

    const pane1 = try alloc.create(TerminalPane);
    pane1.* = try TerminalPane.init(alloc, 1, 80, 24);
    try tab.newPane(pane1, null);

    const pane2 = try alloc.create(TerminalPane);
    pane2.* = try TerminalPane.init(alloc, 2, 40, 24);
    try tab.newPane(pane2, null);

    try std.testing.expectEqual(@as(u32, 2), tab.active_pane_id.?);

    tab.moveFocus(.left);
    try std.testing.expectEqual(@as(u32, 1), tab.active_pane_id.?);

    tab.moveFocus(.right);
    try std.testing.expectEqual(@as(u32, 2), tab.active_pane_id.?);
}
