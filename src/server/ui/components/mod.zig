/// UI components — status bar, tab bar, pane frames, and other reusable widgets.
///
/// Re-exports the split component modules so callers keep using
/// `ui_components.StatusBar`, `ui_components.PaneFrame`, etc.
const std = @import("std");
const utils = @import("utils");

pub const themes = @import("themes.zig");
pub const common = @import("common.zig");
pub const menu_layout = @import("menu_layout.zig");
pub const status_bar = @import("status_bar.zig");
pub const tab_bar = @import("tab_bar.zig");
pub const stack_title_bar = @import("stack_title_bar.zig");
pub const pane_frame = @import("pane_frame.zig");

pub const setActivePalette = common.setActivePalette;

pub const MenuTarget = menu_layout.MenuTarget;
pub const MenuHit = menu_layout.MenuHit;
pub const MenuLayout = menu_layout.MenuLayout;

pub const StatusBar = status_bar.StatusBar;
pub const clickKeyForHint = status_bar.clickKeyForHint;

pub const TabBar = tab_bar.TabBar;

pub const StackTitleBar = stack_title_bar.StackTitleBar;
pub const StackTabSpan = stack_title_bar.StackTabSpan;
pub const StackTabSink = stack_title_bar.StackTabSink;
pub const MAX_STACK_TAB_SPANS = stack_title_bar.MAX_STACK_TAB_SPANS;

pub const PaneFrame = pane_frame.PaneFrame;

pub const displayWidth = common.displayWidth;
pub const truncateDisplayWidth = common.truncateDisplayWidth;
pub const truncateDisplayWidthRight = common.truncateDisplayWidthRight;
pub const truncateDisplayWidthMiddle = common.truncateDisplayWidthMiddle;

// Force test block inclusion from all imported modules (Zig 0.17 requirement)
comptime {
    _ = @import("themes.zig");
    _ = @import("common.zig");
    _ = @import("menu_layout.zig");
    _ = @import("status_bar.zig");
    _ = @import("tab_bar.zig");
    _ = @import("stack_title_bar.zig");
    _ = @import("pane_frame.zig");
}
