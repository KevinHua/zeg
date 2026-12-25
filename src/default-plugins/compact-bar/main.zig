/// Compact bar plugin — minimal status bar with mode, tabs, and session name.

const std = @import("std");
const tile = @import("tile");
const utils_plugin_api = @import("utils").plugin_api;
const chrome = utils_plugin_api.chrome;

extern fn get_plugin_ids() u32;
extern fn switch_tab_to(tab_index: u32) void;
extern fn set_selectable(selectable: bool) void;

pub const State = struct {
    tabs: []const utils_plugin_api.event.TabInfo = &.{},
    active_tab_idx: usize = 0,
    mode_info: utils_plugin_api.event.ModeUpdatePayload = .{ .current_mode = .normal },
    session_name: []const u8 = "",
    own_plugin_id: ?u32 = null,

    pub fn init() State { return .{}; }

    pub fn load(self: *State) void {
        self.own_plugin_id = get_plugin_ids();
        set_selectable(false);
    }

    pub fn update(self: *State, event: tile.Event) bool {
        switch (event) {
            .mode_update => |p| { self.mode_info = p; return true; },
            .tab_update => |p| {
                self.active_tab_idx = chrome.activeTabIndex(p.tab_info);
                self.tabs = p.tab_info;
                return true;
            },
            .session_update => |p| {
                if (p.session_manifests.len > 0)
                    self.session_name = p.session_manifests[0].name;
                return true;
            },
            .mouse => |me| {
                switch (me) {
                    .mouse_scroll_up => switch_tab_to(@intCast(@min(self.active_tab_idx + 1, self.tabs.len))),
                    .mouse_scroll_down => switch_tab_to(@intCast(@max(self.active_tab_idx, 1) - 1)),
                    else => {},
                }
            },
            else => {},
        }
        return false;
    }

    pub fn render(self: *State, output: *tile.RenderOutput) !void {
        try output.write("\x1b[0G\x1b[0K");

        // Mode
        try output.writeFmt("\x1b[1;7m {s} \x1b[0m", .{@tagName(self.mode_info.current_mode)});

        // Session name
        if (self.session_name.len > 0) {
            try output.writeFmt(" \x1b[2m{s}\x1b[22m", .{self.session_name});
        }

        // Tabs — shared strip renderer (one source for tab-bar/compact-bar).
        if (self.tabs.len > 0) {
            try output.write(" ");
            try chrome.writeTabStrip(output, self.tabs, self.active_tab_idx);
        }
    }
};

const MyPlugin = struct {
    plugin: tile.ZegPlugin = .{},
    state: State = .init(),

    pub fn init(self: *MyPlugin) void {
        self.plugin.subscribe(.mode_update);
        self.plugin.subscribe(.tab_update);
        self.plugin.subscribe(.session_update);
        self.plugin.subscribe(.mouse);
        self.state.load();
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
