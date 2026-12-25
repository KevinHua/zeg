/// Status bar plugin — renders mode, keybinds, floating panes, clipboard, session info.
///
/// Multi-line display with styled segments, arrow separators, and keybind hints.

const std = @import("std");
const tile = @import("tile");
const utils_plugin_api = @import("utils").plugin_api;
const Event = utils_plugin_api.event;
const InputMode = Event.InputMode;
const Styling = Event.Styling;
const chrome = utils_plugin_api.chrome;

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

const ArrowSeparator = chrome.ArrowSeparator;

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
        return .{
            .text = chrome.modeIndicatorText(self.mode_info.current_mode),
            .style = .{ .bold = true, .bg_override = "\x1b[48;5;33m" },
        };
    }

    fn sessionPart(self: *const State) ?LinePart {
        if (self.session_name.len == 0) return null;
        return .{ .text = self.session_name, .style = .{ .dim = true } };
    }

    fn tabPart(self: *const State) ?LinePart {
        if (self.tabs.len == 0) return null;
        const active = chrome.activeTabIndex(self.tabs);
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
        return chrome.modeKeybindHints(self.mode_info.current_mode);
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
