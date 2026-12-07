/// Tile — plugin SDK for Zig plugins compiled to WASM.
///
/// Compatible with plugin API. This module provides types and helpers
/// for writing plugins that run inside the zeg terminal multiplexer.
///
/// # Plugin lifecycle
///
/// The host calls these exports on the plugin:
///   1. `_plugin_init()`          — called once after loading
///   2. `_plugin_update(data, len)` — called on each event (data is serialized Event)
///   3. `_plugin_render(buf, len)`  — called each frame; plugin writes ANSI to buf
///
/// Plugins should export these functions:
/// ```zig
/// export fn _plugin_init() void { ... }
/// export fn _plugin_update(data: [*]const u8, len: u32) void { ... }
/// export fn _plugin_render(buf: [*]u8, max_len: u32) u32 { ... }
/// ```

const std = @import("std");
const utils_plugin_api = @import("utils").plugin_api;

// Re-export all plugin API types so plugin authors can import from one place.
pub const action = utils_plugin_api.action;
pub const event = utils_plugin_api.event;
pub const command = utils_plugin_api.command;
pub const permission = utils_plugin_api.permission;

pub const Action = action.Action;
pub const ActionName = action.ActionName;
pub const Event = event.Event;
pub const EventType = event.EventType;

// Prelude — convenient re-exports for plugin authors.
pub const prelude = @import("prelude.zig");

// WASM shim — generates standard plugin exports.
pub const shim = @import("shim.zig");
pub const EventSubscriber = event.EventType; // alias for clarity

// UI components — Text, Table, NestedList, Ribbon for plugin rendering.
pub const ui_components = @import("ui_components/mod.zig");

// ---------------------------------------------------------------------------
// Plugin protocol constants — must match host in plugins/mod.zig
// ---------------------------------------------------------------------------

/// Fixed offset in WASM linear memory where the host writes update data.
pub const UPDATE_DATA_OFFSET: u32 = 0x100000;
/// Fixed offset for render output buffer.
pub const RENDER_OUTPUT_OFFSET: u32 = 0x110000;
/// Maximum render output size.
pub const MAX_RENDER_OUTPUT: u32 = 4096;

// ---------------------------------------------------------------------------
// Subscription helpers
// ---------------------------------------------------------------------------

/// Bit position for each EventType in the subscriptions bitmask.
pub const subscription = struct {
    pub const mode_update: u32 = 0;
    pub const tab_update: u32 = 1;
    pub const pane_update: u32 = 2;
    pub const key: u32 = 3;
    pub const mouse: u32 = 4;
    pub const timer: u32 = 5;
    pub const copy_to_clipboard: u32 = 6;
    pub const system_clipboard_failure: u32 = 7;
    pub const input_received: u32 = 8;
    pub const visible: u32 = 9;
    pub const custom_message: u32 = 10;
    pub const file_system_create: u32 = 11;
    pub const file_system_read: u32 = 12;
    pub const file_system_update: u32 = 13;
    pub const file_system_delete: u32 = 14;
    pub const permission_request_result: u32 = 15;
    pub const session_update: u32 = 16;
    pub const run_command_result: u32 = 17;
    pub const web_request_result: u32 = 18;
    pub const command_pane_opened: u32 = 19;
    pub const command_pane_exited: u32 = 20;
    pub const pane_closed: u32 = 21;
    pub const edit_pane_opened: u32 = 22;
    pub const edit_pane_exited: u32 = 23;
    pub const command_pane_re_run: u32 = 24;
    pub const failed_to_write_config_to_disk: u32 = 25;
    pub const list_clients: u32 = 26;
    pub const host_folder_changed: u32 = 27;
    pub const failed_to_change_host_folder: u32 = 28;
    pub const pasted_text: u32 = 29;
    pub const config_was_written_to_disk: u32 = 30;
    pub const web_server_status: u32 = 31;
};

// ---------------------------------------------------------------------------
// ZegPlugin — base interface for plugin authors
// ---------------------------------------------------------------------------

/// The base plugin type. Plugin authors create their own struct
/// that includes this as a field and implements the lifecycle methods.
///
/// Usage:
/// ```zig
/// const tile = @import("tile");
///
/// const MyPlugin = struct {
///     plugin: tile.ZegPlugin = .{},
///     counter: u32 = 0,
///
///     pub fn init(self: *MyPlugin) void {
///         self.plugin.subscribe(.mode_update);
///         self.plugin.subscribe(.key);
///     }
///
///     pub fn update(self: *MyPlugin, event: tile.Event) void {
///         switch (event) {
///             .key => |k| self.counter += 1,
///             else => {},
///         }
///     }
///
///     pub fn render(self: *MyPlugin, output: *tile.RenderOutput) void {
///         output.write("Hello from plugin!") catch {};
///     }
/// };
/// ```
pub const ZegPlugin = struct {
    /// Bitmask of subscribed event types.
    subscriptions: u32 = 0,

    /// Subscribe to an event type.
    pub fn subscribe(self: *ZegPlugin, event_type: EventType) void {
        const bit = switch (event_type) {
            .mode_update => subscription.mode_update,
            .tab_update => subscription.tab_update,
            .pane_update => subscription.pane_update,
            .key => subscription.key,
            .mouse => subscription.mouse,
            .timer => subscription.timer,
            .copy_to_clipboard => subscription.copy_to_clipboard,
            .system_clipboard_failure => subscription.system_clipboard_failure,
            .input_received => subscription.input_received,
            .visible => subscription.visible,
            .custom_message => subscription.custom_message,
            .file_system_create => subscription.file_system_create,
            .file_system_read => subscription.file_system_read,
            .file_system_update => subscription.file_system_update,
            .file_system_delete => subscription.file_system_delete,
            .permission_request_result => subscription.permission_request_result,
            .session_update => subscription.session_update,
            .run_command_result => subscription.run_command_result,
            .web_request_result => subscription.web_request_result,
            .command_pane_opened => subscription.command_pane_opened,
            .command_pane_exited => subscription.command_pane_exited,
            .pane_closed => subscription.pane_closed,
            .edit_pane_opened => subscription.edit_pane_opened,
            .edit_pane_exited => subscription.edit_pane_exited,
            .command_pane_re_run => subscription.command_pane_re_run,
            .failed_to_write_config_to_disk => subscription.failed_to_write_config_to_disk,
            .list_clients => subscription.list_clients,
            .host_folder_changed => subscription.host_folder_changed,
            .failed_to_change_host_folder => subscription.failed_to_change_host_folder,
            .pasted_text => subscription.pasted_text,
            .config_was_written_to_disk => subscription.config_was_written_to_disk,
            .web_server_status => subscription.web_server_status,
            .before_close => 0, // always subscribed
            .failed_to_start_web_server => 0,
            .intercepted_key_press => 0,
            .pane_render_report => 0,
            .user_action => 0,
            .action_complete => 0,
            .cwd_changed => 0,
            .available_layout_info => 0,
            .plugin_configuration_changed => 0,
            .highlight_clicked => 0,
            .pane_render_report_with_ansi => 0,
            .initial_keybinds => 0,
            .command_changed => 0,
            .host_terminal_theme_changed => 0,
        };
        self.subscriptions |= @as(u32, 1) << @intCast(bit);
    }

    /// Unsubscribe from an event type.
    pub fn unsubscribe(self: *ZegPlugin, event_type: EventType) void {
        const bit = switch (event_type) {
            .mode_update => subscription.mode_update,
            .tab_update => subscription.tab_update,
            .pane_update => subscription.pane_update,
            .key => subscription.key,
            .mouse => subscription.mouse,
            .timer => subscription.timer,
            .copy_to_clipboard => subscription.copy_to_clipboard,
            .system_clipboard_failure => subscription.system_clipboard_failure,
            .input_received => subscription.input_received,
            .visible => subscription.visible,
            .custom_message => subscription.custom_message,
            .file_system_create => subscription.file_system_create,
            .file_system_read => subscription.file_system_read,
            .file_system_update => subscription.file_system_update,
            .file_system_delete => subscription.file_system_delete,
            .permission_request_result => subscription.permission_request_result,
            .session_update => subscription.session_update,
            .run_command_result => subscription.run_command_result,
            .web_request_result => subscription.web_request_result,
            .command_pane_opened => subscription.command_pane_opened,
            .command_pane_exited => subscription.command_pane_exited,
            .pane_closed => subscription.pane_closed,
            .edit_pane_opened => subscription.edit_pane_opened,
            .edit_pane_exited => subscription.edit_pane_exited,
            .command_pane_re_run => subscription.command_pane_re_run,
            .failed_to_write_config_to_disk => subscription.failed_to_write_config_to_disk,
            .list_clients => subscription.list_clients,
            .host_folder_changed => subscription.host_folder_changed,
            .failed_to_change_host_folder => subscription.failed_to_change_host_folder,
            .pasted_text => subscription.pasted_text,
            .config_was_written_to_disk => subscription.config_was_written_to_disk,
            .web_server_status => subscription.web_server_status,
            else => return, // can't unsubscribe
        };
        self.subscriptions &= ~(@as(u32, 1) << @intCast(bit));
    }

    /// Check if subscribed to an event type.
    pub fn isSubscribed(self: *const ZegPlugin, event_type: EventType) bool {
        const bit = switch (event_type) {
            .mode_update => subscription.mode_update,
            .tab_update => subscription.tab_update,
            .pane_update => subscription.pane_update,
            .key => subscription.key,
            .mouse => subscription.mouse,
            .timer => subscription.timer,
            .copy_to_clipboard => subscription.copy_to_clipboard,
            .system_clipboard_failure => subscription.system_clipboard_failure,
            .input_received => subscription.input_received,
            .visible => subscription.visible,
            .custom_message => subscription.custom_message,
            .file_system_create => subscription.file_system_create,
            .file_system_read => subscription.file_system_read,
            .file_system_update => subscription.file_system_update,
            .file_system_delete => subscription.file_system_delete,
            .permission_request_result => subscription.permission_request_result,
            .session_update => subscription.session_update,
            .run_command_result => subscription.run_command_result,
            .web_request_result => subscription.web_request_result,
            .command_pane_opened => subscription.command_pane_opened,
            .command_pane_exited => subscription.command_pane_exited,
            .pane_closed => subscription.pane_closed,
            .edit_pane_opened => subscription.edit_pane_opened,
            .edit_pane_exited => subscription.edit_pane_exited,
            .command_pane_re_run => subscription.command_pane_re_run,
            .failed_to_write_config_to_disk => subscription.failed_to_write_config_to_disk,
            .list_clients => subscription.list_clients,
            .host_folder_changed => subscription.host_folder_changed,
            .failed_to_change_host_folder => subscription.failed_to_change_host_folder,
            .pasted_text => subscription.pasted_text,
            .config_was_written_to_disk => subscription.config_was_written_to_disk,
            .web_server_status => subscription.web_server_status,
            else => return false,
        };
        return self.subscriptions & (@as(u32, 1) << @intCast(bit)) != 0;
    }
};

// ---------------------------------------------------------------------------
// RenderOutput — helper for writing to WASM linear memory
// ---------------------------------------------------------------------------

/// Simple output buffer that writes into the render buffer.
/// Plugins use this to produce their rendered output.
pub const RenderOutput = struct {
    buf: []u8,
    pos: usize = 0,

    pub fn init(buf: []u8) RenderOutput {
        return .{ .buf = buf };
    }

    /// Write bytes to the output buffer.
    pub fn write(self: *RenderOutput, bytes: []const u8) !void {
        if (self.pos + bytes.len > self.buf.len) return error.OutputFull;
        @memcpy(self.buf[self.pos..][0..bytes.len], bytes);
        self.pos += bytes.len;
    }

    /// Write a formatted string.
    pub fn writeFmt(self: *RenderOutput, comptime fmt: []const u8, args: anytype) !void {
        const n = try std.fmt.bufPrint(self.buf[self.pos..], fmt, args);
        self.pos += n.len;
    }

    /// Write a single byte.
    pub fn writeByte(self: *RenderOutput, byte: u8) !void {
        if (self.pos >= self.buf.len) return error.OutputFull;
        self.buf[self.pos] = byte;
        self.pos += 1;
    }

    /// Get the number of bytes written.
    pub fn len(self: *const RenderOutput) usize {
        return self.pos;
    }

    /// Get the written bytes so far.
    pub fn written(self: *const RenderOutput) []const u8 {
        return self.buf[0..self.pos];
    }
};

// ---------------------------------------------------------------------------
// Plugin build helpers
// ---------------------------------------------------------------------------

/// Declare the standard plugin exports with the given plugin type.
/// This macro generates _plugin_init, _plugin_update, and _plugin_render
/// that delegate to the plugin struct's methods.
///
/// Usage (in WASM-target code only):
/// ```zig
/// const tile = @import("tile");
/// const MyPlugin = struct {
///     plugin: tile.ZegPlugin = .{},
///     pub fn init(self: *MyPlugin) void { ... }
///     pub fn update(self: *MyPlugin, event: tile.Event) void { ... }
///     pub fn render(self: *MyPlugin, out: *tile.RenderOutput) void { ... }
/// };
/// comptime { _ = tile.exportPlugin(MyPlugin); }
/// ```
/// Plugin runtime — wraps a PluginType with lifecycle management.
///
/// Unlike `exportPlugin`, this does NOT generate WASM exports (which are
/// stripped by Zig 0.17 WASM backend DCE when inside returned struct types).
/// Instead, plugins declare their own module-level `export fn` and delegate
/// to this runtime:
///
/// Usage (in WASM-target plugin):
/// ```zig
/// const tile = @import("tile");
/// const Plugin = tile.PluginRuntime(MyPlugin);
///
/// export fn _plugin_init() void { Plugin.init(); }
/// export fn _plugin_update(ptr: [*]const u8, len: u32) void {
///     Plugin.update(ptr[0..len]);
/// }
/// export fn _plugin_render(buf: [*]u8, max_len: u32) u32 {
///     return Plugin.render(buf[0..max_len]);
/// }
/// export fn _start() void {}
/// ```
pub fn PluginRuntime(comptime PluginType: type) type {
    return struct {
        var plugin_instance: PluginType = .{};

        pub fn init() void {
            plugin_instance.init();
        }

        pub fn update(bytes: []const u8) void {
            if (bytes.len > 0) {
                const decoded = utils_plugin_api.pb.codec.decodeEvent(
                    std.heap.page_allocator,
                    bytes,
                ) catch return;
                plugin_instance.update(decoded);
            }
        }

        pub fn render(buf: []u8) u32 {
            var output = RenderOutput.init(buf);
            plugin_instance.render(&output) catch {};
            return @as(u32, @intCast(output.len()));
        }

        pub fn getPlugin() *PluginType {
            return &plugin_instance;
        }
    };
}

/// Legacy export helper — DEPRECATED.
///
/// WASM export functions inside returned struct types are stripped by the
/// Zig 0.17 WASM backend in ReleaseSmall mode. Use `PluginRuntime` instead
/// with module-level export declarations.
pub fn exportPlugin(comptime PluginType: type) type {
    if (@import("builtin").cpu.arch != .wasm32) return struct {};

    return struct {
        var plugin_instance: PluginType = .{};

        pub fn getPlugin() *PluginType {
            return &plugin_instance;
        }
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "zeg tile ZegPlugin 订阅" {
    var p = ZegPlugin{};
    try std.testing.expect(!p.isSubscribed(.mode_update));
    p.subscribe(.mode_update);
    try std.testing.expect(p.isSubscribed(.mode_update));
    p.unsubscribe(.mode_update);
    try std.testing.expect(!p.isSubscribed(.mode_update));
}

test "zeg tile ZegPlugin 多个订阅" {
    var p = ZegPlugin{};
    p.subscribe(.mode_update);
    p.subscribe(.tab_update);
    p.subscribe(.key);
    try std.testing.expect(p.isSubscribed(.mode_update));
    try std.testing.expect(p.isSubscribed(.tab_update));
    try std.testing.expect(p.isSubscribed(.key));
    try std.testing.expect(!p.isSubscribed(.mouse));
}

test "zeg tile RenderOutput 基础写入" {
    var buf: [64]u8 = undefined;
    var output = RenderOutput.init(&buf);
    try output.write("hello");
    try output.writeByte(' ');
    try output.write("world");
    try std.testing.expectEqual(@as(usize, 11), output.len());
    try std.testing.expectEqualSlices(u8, "hello world", output.written());
}

test "zeg tile RenderOutput 缓冲区溢出" {
    var buf: [4]u8 = undefined;
    var output = RenderOutput.init(&buf);
    try output.write("abcd");
    try std.testing.expectError(error.OutputFull, output.write("e"));
}

test "zeg tile exportPlugin 生成导出函数" {
    const TestPlugin = struct {
        plugin: ZegPlugin = .{},
        init_called: bool = false,
        update_called: bool = false,
        render_called: bool = false,

        pub fn init(self: *@This()) void {
            self.init_called = true;
        }
        pub fn update(self: *@This(), _: event.Event) void {
            self.update_called = true;
        }
        pub fn render(self: *@This(), _: *RenderOutput) !void {
            self.render_called = true;
        }
    };

    const Exports = exportPlugin(TestPlugin);
    _ = &Exports;
}

test "zeg tile 协议常量" {
    try std.testing.expectEqual(@as(u32, 0x100000), UPDATE_DATA_OFFSET);
    try std.testing.expectEqual(@as(u32, 0x110000), RENDER_OUTPUT_OFFSET);
    try std.testing.expectEqual(@as(u32, 4096), MAX_RENDER_OUTPUT);
}
