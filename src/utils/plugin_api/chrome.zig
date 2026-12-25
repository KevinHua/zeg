/// Shared chrome rendering helpers for the built-in WASM bar plugins.
///
/// The native host renders its own tab/status bar (`server/ui/components/`).
/// These helpers are the single source for the compatibility WASM bar plugins
/// (`status-bar`, `tab-bar`, `compact-bar`), so their mode labels, keybind
/// hints and tab strip rendering cannot drift from each other.
const event = @import("event.zig");

pub const InputMode = event.InputMode;
pub const TabInfo = event.TabInfo;

/// Vertical bar drawn around every tab tile.
pub const TabSeparator = "\u{2502}";
/// Mode/session separator used by the status-bar plugin.
pub const ArrowSeparator = "\x1b[38;5;240m\u{E0B0}\x1b[0m";

/// Uppercase mode label wrapped for the status-bar plugin's first line.
pub fn modeIndicatorText(mode: InputMode) []const u8 {
    return switch (mode) {
        .normal => " NORMAL ",
        .locked => " LOCKED ",
        .resize => " RESIZE ",
        .pane => " PANE ",
        .tab => " TAB ",
        .scroll => " SCROLL ",
        .enter_search => " SEARCH>",
        .search => " SEARCH ",
        .rename_tab => " RENAME ",
        .rename_pane => " RENAME ",
        .session_title => " TITLE ",
        .session => " SESSION ",
        .move => " MOVE ",
        .prompt => " PROMPT ",
        .tmux => " TMUX ",
        .copy => " COPY ",
        .theme => " THEME ",
    };
}

/// Mode-specific keybind hints shown on the status-bar plugin's second line.
pub fn modeKeybindHints(mode: InputMode) []const u8 {
    return switch (mode) {
        .normal => " Ctrl-p:PANE  Ctrl-t:TAB  Ctrl-f:FULL  Ctrl-r:RESIZE  Ctrl-s:SEARCH/SCROLL  Ctrl-o:SESSION  Ctrl-h:MOVE  Ctrl-e:EXPLORER  Ctrl-q x2:DETACH  Ctrl-q:LOCK",
        .pane => " h/j/k/l:Move  p:Focus  n:New  r:Right  d:Down  s:Stacked  x:Close  t:Title  e:Export  f:Fullscreen  b:Border  i:Pin  [/]:Stack  Ctrl-p:Back",
        .tab => " h/l/j/k:Nav  n:New  x:Close  t:Title  s:Sync  b:Break  ][:Split  Tab:Toggle  Ctrl-t:Back",
        .resize => " h/j/k/l:Dir  H/J/K/L:Shrink  +/-:All  =:Inc  -:Dec  Ctrl-r:Back",
        .scroll => " j/k:Line  d/u:HalfPg  l/h:Pg  s:Search  v:Copy  Enter:Back",
        .search => " s:Search  Ctrl-s:Scroll  j/k:Line  d/u:HalfPg  n/p:Match  c:Case  w:Whole  r:Regex  Enter:Back",
        .enter_search => " Type+C-c:Cancel  Enter:Search",
        .rename_tab => " Type+Esc:Cancel  C-c:Back",
        .rename_pane => " Type+Esc:Cancel  C-c:Back",
        .session_title => " Type+Esc:Cancel  C-c:Back",
        .session => " t:Session title  d:Detach  q:Quit  Enter:Select  Ctrl-s:Scroll  Ctrl-o:Back",
        .move => " h/j/k/l:Move  n/p:Cycle  Tab:Cycle  Ctrl-h:Back",
        .locked => " Ctrl-q:Unlock  Ctrl-q x2:DETACH",
        .prompt => "",
        .tmux => " h/j/k/l:Move  c:Tab  z:Full  ,:Rename  \" :Down  % :Right  [:Scroll  n/p:Tabs  d:Detach  Ctrl-b:Send",
        .copy => " YANK  j/k:Down/Up  h/l:Left/Right  v/Space:Select  y:Yank  Esc:Exit",
        .theme => " 1-9:Pick theme  Ctrl-y/Esc:Back",
    };
}

/// 1-based index of the active tab, or 0 when none is active.
pub fn activeTabIndex(tabs: []const TabInfo) usize {
    for (tabs, 0..) |tab, i| {
        if (tab.active) return i + 1;
    }
    return 0;
}

/// Write the standard tab strip: `│tab1│tab2│` with the active tab reversed
/// and a yellow marker for a fullscreen tab.
pub fn writeTabStrip(output: anytype, tabs: []const TabInfo, active_tab_idx: usize) !void {
    try output.write(TabSeparator);
    for (tabs, 0..) |tab, i| {
        const is_active = (i + 1) == active_tab_idx;
        if (is_active) try output.write("\x1b[1;7m");
        try output.write(tab.name);
        if (is_active) try output.write("\x1b[0m");
        if (tab.is_fullscreen_active) {
            try output.write(" \x1b[33m\u{25A0}\x1b[0m");
        }
        try output.write(TabSeparator);
    }
}

test "zeg utils plugin_api chrome 模式文本" {
    try @import("std").testing.expectEqualStrings(" NORMAL ", modeIndicatorText(.normal));
    try @import("std").testing.expectEqualStrings(" SEARCH>", modeIndicatorText(.enter_search));
    try @import("std").testing.expect(modeKeybindHints(.normal).len > 0);
    try @import("std").testing.expectEqualStrings("", modeKeybindHints(.prompt));
}

test "zeg utils plugin_api chrome activeTabIndex 与 tab strip" {
    const std = @import("std");
    const tabs = [_]TabInfo{
        .{ .position = 0, .name = "one" },
        .{ .position = 1, .name = "two", .active = true, .is_fullscreen_active = true },
    };
    try std.testing.expectEqual(@as(usize, 2), activeTabIndex(&tabs));

    const Sink = struct {
        allocator: std.mem.Allocator,
        buf: std.ArrayList(u8) = .empty,
        fn write(self: *@This(), bytes: []const u8) !void {
            try self.buf.appendSlice(self.allocator, bytes);
        }
    };
    var sink = Sink{ .allocator = std.testing.allocator };
    defer sink.buf.deinit(std.testing.allocator);
    try writeTabStrip(&sink, &tabs, 2);
    try std.testing.expectEqualStrings(
        "\u{2502}one\u{2502}\x1b[1;7mtwo\x1b[0m \x1b[33m\u{25A0}\x1b[0m\u{2502}",
        sink.buf.items,
    );
}
