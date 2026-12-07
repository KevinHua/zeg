/// Link plugin — background-only opener for links detected by the host.
///
/// URL/email detection, highlighting and mouse hit-testing are native host
/// features (`server/panes/link_detector.zig` + `screen.zig`). This plugin
/// registers itself so a click is delivered as a `HighlightClicked` event;
/// it then asks the host to open the link with the OS default handler.
///
/// The host falls back to opening links directly when this plugin is not
/// loaded, so the feature works out of the box. Loading the plugin only routes
/// clicks through the zeg-compatible event path.
const std = @import("std");
const tile = @import("tile");

extern fn set_selectable(selectable: bool) void;
extern fn register_link_plugin() void;
extern fn open_url(ptr: [*]const u8, len: u32) void;

pub const State = struct {
    pub fn init() State {
        return .{};
    }

    pub fn load(_: *State) void {
        set_selectable(false);
        register_link_plugin();
    }

    pub fn update(_: *State, event: tile.Event) bool {
        switch (event) {
            .highlight_clicked => |h| {
                if (h.matched_string.len == 0) return false;
                open_url(h.matched_string.ptr, @intCast(h.matched_string.len));
            },
            else => {},
        }
        return false;
    }

    pub fn render(_: *State, _: *tile.RenderOutput) !void {
        // Background-only plugin.
    }
};

const MyPlugin = struct {
    plugin: tile.ZegPlugin = .{},
    state: State = .init(),

    pub fn init(self: *MyPlugin) void {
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

export fn _plugin_init() void {
    Plugin.init();
}
export fn _plugin_update(ptr: [*]const u8, len: u32) void {
    Plugin.update(ptr[0..len]);
}
export fn _plugin_render(buf: [*]u8, max_len: u32) u32 {
    return Plugin.render(buf[0..max_len]);
}
export fn _start() void {}
