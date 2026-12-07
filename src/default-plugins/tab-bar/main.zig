/// Tab bar plugin — renders the standard tab bar with mode indicators.

const std = @import("std");
const tile = @import("tile");
const utils_plugin_api = @import("utils").plugin_api;

extern fn get_plugin_ids() u32;
extern fn switch_tab_to(tab_index: u32) void;
extern fn set_selectable(selectable: bool) void;

const ARROW_SEPARATOR: []const u8 = " \u{2580}"; // upper block as separator

pub const State = struct {
    tabs: []const utils_plugin_api.event.TabInfo,
    active_tab_idx: usize,
    mode_info: utils_plugin_api.event.ModeUpdatePayload,
    hide_swap_layout_indication: bool,
    cached_keybinds: []const utils_plugin_api.event.InputModeKeybinds,
    own_plugin_id: ?u32 = null,

    pub fn init() State {
        return .{
            .tabs = &[_]utils_plugin_api.event.TabInfo{},
            .active_tab_idx = 0,
            .mode_info = .{ .current_mode = .normal },
            .hide_swap_layout_indication = false,
            .cached_keybinds = &.{},
            .own_plugin_id = null,
        };
    }

    pub fn load(self: *State) void {
        const pid = get_plugin_ids();
        self.own_plugin_id = pid;
        set_selectable(false);
    }

    pub fn update(self: *State, event: tile.Event) bool {
        var should_render = false;
        switch (event) {
            .initial_keybinds => |payload| {
                self.cached_keybinds = payload.keybinds;
                if (self.cached_keybinds.len > 0) self.mode_info.keybinds = self.cached_keybinds;
                should_render = true;
            },
            .mode_update => |payload| {
                if (self.cached_keybinds.len > 0 and payload.keybinds.len == 0)
                    self.mode_info.keybinds = self.cached_keybinds
                else if (payload.keybinds.len > 0)
                    self.cached_keybinds = payload.keybinds;
                if (self.mode_info.current_mode != payload.current_mode)
                    should_render = true;
                self.mode_info = payload;
            },
            .tab_update => |payload| {
                var active_tab_idx: usize = 0;
                for (payload.tab_info, 0..) |tab, i| {
                    if (tab.active) { active_tab_idx = i + 1; break; }
                }
                if (self.active_tab_idx != active_tab_idx or self.tabs.len != payload.tab_info.len)
                    should_render = true;
                self.active_tab_idx = active_tab_idx;
                self.tabs = payload.tab_info;
            },
            .mouse => |me| {
                switch (me) {
                    .mouse_scroll_up => switch_tab_to(@as(u32, @intCast(@min(self.active_tab_idx + 1, self.tabs.len)))),
                    .mouse_scroll_down => switch_tab_to(@as(u32, @intCast(@max(self.active_tab_idx - 1, 1)))),
                    else => {},
                }
            },
            else => {},
        }
        return if (self.tabs.len == 0) false else should_render;
    }

    pub fn render(self: *State, output: *tile.RenderOutput) !void {
        if (self.tabs.len == 0) return;

        // Clear line
        try output.write("\x1b[0G\x1b[0K");

        // Render each tab — `│` separators between names, active tab text has inverse bg.
        try output.write("\u{2502}");
        for (self.tabs, 0..) |tab, i| {
            const tab_idx = i + 1;
            const is_active = tab_idx == self.active_tab_idx;

            if (is_active) try output.write("\x1b[1;7m");
            try output.write(tab.name);
            if (is_active) try output.write("\x1b[0m");

            if (tab.is_fullscreen_active) {
                try output.write(" \x1b[33m\u{25A0}\x1b[0m");
            }

            try output.write("\u{2502}");
        }

        // Show swap layout indication
        if (!self.hide_swap_layout_indication) {
            for (self.tabs) |tab| {
                if (tab.active and tab.is_swap_layout_dirty) {
                    try output.write(" \x1b[33m*\x1b[0m");
                    break;
                }
            }
        }

        // Show mode
        try output.write(" \x1b[2m[\x1b[22m");
        try output.writeFmt("{s}", .{@tagName(self.mode_info.current_mode)});
        try output.write("\x1b[2m]\x1b[22m");
    }
};

const MyPlugin = struct {
    plugin: tile.ZegPlugin = .{},
    state: State = .init(),

    pub fn init(self: *MyPlugin) void {
        self.plugin.subscribe(.tab_update);
        self.plugin.subscribe(.mode_update);
        self.plugin.subscribe(.mouse);
        self.plugin.subscribe(.initial_keybinds);
        const pid = get_plugin_ids();
        self.state.own_plugin_id = pid;
    }

    pub fn update(self: *MyPlugin, event: tile.Event) void {
        _ = self.state.update(event);
    }

    pub fn render(self: *MyPlugin, output: *tile.RenderOutput) !void {
        try self.state.render(output);
    }
};

const Plugin = tile.PluginRuntime(MyPlugin);

export fn _plugin_init() void { Plugin.init(); }
export fn _plugin_update(ptr: [*]const u8, len: u32) void { Plugin.update(ptr[0..len]); }
export fn _plugin_render(buf: [*]u8, max_len: u32) u32 { return Plugin.render(buf[0..max_len]); }
export fn _start() void {}
