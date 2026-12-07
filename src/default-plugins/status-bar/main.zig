/// Status bar plugin — renders mode, keybinds, floating panes, clipboard, session info.
///
/// Multi-line display with styled segments, arrow separators, and keybind hints.

const std = @import("std");
const tile = @import("tile");
const utils_plugin_api = @import("utils").plugin_api;
const Event = utils_plugin_api.event;
const InputMode = Event.InputMode;
const Styling = Event.Styling;

extern fn get_plugin_ids() u32;

// ---- LinePart: building block for status bar segments ----
pub const LinePart = struct {
    text: []const u8,
    style: SegmentStyle,
};

pub const SegmentStyle = struct {
    fg_override: ?[]const u8 = null,
    bg_override: ?[]const u8 = null,
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
};

const ArrowSeparator = "\x1b[38;5;240m\u{E0B0}\x1b[0m";

/// Mode-specific keybind hints shown in the second line.
fn modeKeybindHints(mode: InputMode) []const u8 {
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

fn modeShortName(mode: InputMode) []const u8 {
    return switch (mode) {
        .normal => "NORMAL",
        .locked => "LOCKED",
        .resize => "RESIZE",
        .pane => "PANE",
        .tab => "TAB",
        .scroll => "SCROLL",
        .enter_search => "SEARCH",
        .search => "SEARCH",
        .rename_tab => "RENAME",
        .rename_pane => "RENAME",
        .session_title => "TITLE",
        .session => "SESSION",
        .move => "MOVE",
        .prompt => "PROMPT",
        .tmux => "TMUX",
        .theme => "THEME",
    };
}

pub const State = struct {
    mode_info: Event.ModeUpdatePayload = .{ .current_mode = .normal },
    cached_keybinds: []const Event.InputModeKeybinds = &.{},
    text_copy_destination: ?Event.CopyDestination = null,
    display_system_clipboard_failure: bool = false,
    base_mode_is_locked: bool = false,
    tabs: []const Event.TabInfo = &.{},
    session_name: []const u8 = "",
    palette: ?Styling = null,
    own_plugin_id: ?u32 = null,

    pub fn init() State { return .{}; }

    pub fn load(self: *State) void { self.own_plugin_id = get_plugin_ids(); }

    pub fn update(self: *State, event: tile.Event) bool {
        switch (event) {
            .mode_update => |p| {
                self.mode_info = p;
                if (self.cached_keybinds.len > 0 and self.mode_info.keybinds.len == 0)
                    self.mode_info.keybinds = self.cached_keybinds;
                return true;
            },
            .copy_to_clipboard => |d| { self.text_copy_destination = d; return true; },
            .tab_update => |p| { self.tabs = p.tab_info; return true; },
            .session_update => |p| {
                if (p.session_manifests.len > 0) self.session_name = p.session_manifests[0].name;
                return true;
            },
            .initial_keybinds => |p| {
                self.cached_keybinds = p.keybinds;
                if (self.cached_keybinds.len > 0) self.mode_info.keybinds = self.cached_keybinds;
                return true;
            },
            else => {},
        }
        return false;
    }

    fn modeIndicator(self: *const State) LinePart {
        const name = switch (self.mode_info.current_mode) {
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
        return .{ .text = name, .style = .{ .bold = true, .bg_override = "\x1b[48;5;33m" } };
    }

    fn sessionPart(self: *const State) ?LinePart {
        if (self.session_name.len == 0) return null;
        return .{ .text = self.session_name, .style = .{ .dim = true } };
    }

    fn tabPart(self: *const State) ?LinePart {
        if (self.tabs.len == 0) return null;
        const active = for (self.tabs, 0..) |t, i| { if (t.active) break i + 1; } else 0;
        var buf: [32]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, " Tabs: {d}/{d} ", .{ active, self.tabs.len }) catch return null;
        return .{ .text = buf[0..s.len], .style = .{ .dim = true } };
    }

    fn clipboardPart(self: *const State) ?LinePart {
        if (self.text_copy_destination) |dest| {
            const text = switch (dest) { .system_clipboard => " Copied! [clipboard] ", .selection => " Copied! [selection] " };
            return .{ .text = text, .style = .{ .bold = true, .fg_override = "\x1b[38;5;82m" } };
        }
        return null;
    }

    /// Build the keybind hint text for the second line.
    fn renderKeybindHints(self: *const State) []const u8 {
        return modeKeybindHints(self.mode_info.current_mode);
    }

    pub fn buildLines(self: *const State, allocator: std.mem.Allocator) !struct { first: []const u8, second: ?[]const u8 } {
        var buf: [1024]u8 = undefined;
        var pos: usize = 0;

        const write = struct {
            fn w(b: []u8, p: *usize, s: []const u8) void {
                const remaining = b.len - p.*;
                if (s.len <= remaining) {
                    @memcpy(b[p.*..][0..s.len], s);
                    p.* += s.len;
                }
            }
        }.w;

        // First line: clear + mode indicator
        write(&buf, &pos, "\x1b[0G\x1b[0K");
        const mode = self.modeIndicator();
        write(&buf, &pos, "\x1b[1m");
        write(&buf, &pos, mode.text);
        write(&buf, &pos, "\x1b[0m");

        if (self.sessionPart()) |p| {
            write(&buf, &pos, ArrowSeparator);
            write(&buf, &pos, "\x1b[2m");
            write(&buf, &pos, p.text);
            write(&buf, &pos, "\x1b[0m");
        }
        if (self.tabPart()) |p| {
            write(&buf, &pos, ArrowSeparator);
            write(&buf, &pos, "\x1b[2m");
            write(&buf, &pos, p.text);
            write(&buf, &pos, "\x1b[0m");
        }
        if (self.clipboardPart()) |p| {
            write(&buf, &pos, ArrowSeparator);
            write(&buf, &pos, p.style.fg_override orelse "\x1b[32m");
            write(&buf, &pos, p.text);
            write(&buf, &pos, "\x1b[0m");
        }

        const first_line = try allocator.alloc(u8, pos);
        @memcpy(first_line, buf[0..pos]);

        // Second line: keybind hints for current mode
        const hints = self.renderKeybindHints();
        var second_line: ?[]const u8 = null;
        if (hints.len > 0) {
            second_line = try allocator.dupe(u8, hints);
        }

        return .{ .first = first_line, .second = second_line };
    }
};

const MyPlugin = struct {
    plugin: tile.ZegPlugin = .{},
    state: State = .init(),

    pub fn init(self: *MyPlugin) void {
        self.plugin.subscribe(.mode_update);
        self.plugin.subscribe(.copy_to_clipboard);
        self.plugin.subscribe(.tab_update);
        self.plugin.subscribe(.session_update);
        self.plugin.subscribe(.initial_keybinds);
        self.state.own_plugin_id = get_plugin_ids();
    }

    pub fn update(self: *MyPlugin, event: tile.Event) void {
        _ = self.state.update(event);
    }

    pub fn render(self: *MyPlugin, output: *tile.RenderOutput) !void {
        const lines = try self.state.buildLines(std.heap.page_allocator);
        defer {
            std.heap.page_allocator.free(lines.first);
            if (lines.second) |s| std.heap.page_allocator.free(s);
        }
        try output.write(lines.first);
        try output.write("\n");
        if (lines.second) |s| {
            try output.write(s);
        }
    }
};

const Plugin = tile.PluginRuntime(MyPlugin);

export fn _plugin_init() void { Plugin.init(); }
export fn _plugin_update(ptr: [*]const u8, len: u32) void { Plugin.update(ptr[0..len]); }
export fn _plugin_render(buf: [*]u8, max_len: u32) u32 { return Plugin.render(buf[0..max_len]); }
export fn _start() void {}
