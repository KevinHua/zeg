/// Loading indication — tracks plugin loading state (plugin name, error text),
/// provides progress_animation_offset() for the spinning dots animation,
/// and implements Display to render "Loading <name>..." or error messages.

const std = @import("std");
const utils = @import("utils");

/// Loading indication state.
pub const LoadingIndication = struct {
    allocator: std.mem.Allocator,
    plugin_name: ?[]const u8,
    error_text: ?[]const u8,
    animation_offset: usize,

    pub fn init(allocator: std.mem.Allocator) LoadingIndication {
        return .{
            .allocator = allocator,
            .plugin_name = null,
            .error_text = null,
            .animation_offset = 0,
        };
    }

    pub fn deinit(self: *LoadingIndication) void {
        if (self.plugin_name) |name| self.allocator.free(name);
        if (self.error_text) |text| self.allocator.free(text);
    }

    /// Set the loading plugin name.
    pub fn setPluginName(self: *LoadingIndication, name: []const u8) void {
        if (self.plugin_name) |old| self.allocator.free(old);
        self.plugin_name = self.allocator.dupe(u8, name) catch null;
    }

    /// Set the loading error text.
    pub fn setErrorText(self: *LoadingIndication, text: []const u8) void {
        if (self.error_text) |old| self.allocator.free(old);
        self.error_text = self.allocator.dupe(u8, text) catch null;
    }

    /// Get the progress animation offset for spinning dots.
    pub fn progressAnimationOffset(self: *LoadingIndication) usize {
        const now = std.time.milliTimestamp();
        self.animation_offset = @as(usize, @intCast(now % 1000)) / 250;
        return self.animation_offset;
    }

    /// Render the loading indication as a string.
    pub fn render(self: *LoadingIndication) []const u8 {
        if (self.error_text) |text| {
            return text; // Return error text directly.
        }

        if (self.plugin_name) |name| {
            const dots = switch (self.progressAnimationOffset()) {
                0 => ".",
                1 => "..",
                2 => "...",
                else => "....",
            };
            const buf = self.allocator.alloc(u8, name.len + 10) catch return "";
            defer self.allocator.free(buf);
            const len = std.fmt.bufPrint(buf, "Loading {s}{s}...", .{ name, dots }) catch return "";
            return buf[0..len];
        }

        return "Loading...";
    }

};
test "zeg server ui loading indication init" {
    const allocator = std.testing.allocator;
    var li = LoadingIndication.init(allocator);
    defer li.deinit();

    try std.testing.expect(li.plugin_name == null);
    try std.testing.expect(li.error_text == null);

    li.setPluginName("test-plugin");
    try std.testing.expect(li.plugin_name != null);

    li.setErrorText("Error occurred");
    try std.testing.expect(li.error_text != null);

    const rendered = li.render();
    // Should return error text when set.
    try std.testing.expect(std.mem.eql(u8, rendered, "Error occurred"));
}

