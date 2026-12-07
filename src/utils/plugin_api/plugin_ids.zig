/// Plugin API plugin IDs — plugin identification types.
///
/// Provides PluginIds and ZegVersion types for plugin identification.

const std = @import("std");
const data = @import("../data.zig");
const ClientId = data.ClientId;

/// Unique identifiers for a plugin instance.
pub const PluginIds = struct {
    /// The unique ID of this plugin within the session.
    plugin_id: u32,
    /// The PID of the Zeg process that loaded this plugin.
    zeg_pid: u32,
    /// The initial working directory when the plugin was loaded.
    initial_cwd: []const u8,
    /// The client ID that initiated this plugin.
    client_id: ClientId,

    pub fn init(plugin_id: u32, zeg_pid: u32, initial_cwd: []const u8, client_id: ClientId) PluginIds {
        return .{
            .plugin_id = plugin_id,
            .zeg_pid = zeg_pid,
            .initial_cwd = initial_cwd,
            .client_id = client_id,
        };
    }

    /// Get a string representation of this plugin's ID.
    pub fn idString(self: PluginIds) []u8 {
        return std.fmt.allocPrint(std.testing.allocator, "plugin:{d}", .{self.plugin_id}) catch "";
    }

    /// Check if this plugin ID matches another.
    pub fn equals(self: PluginIds, other: PluginIds) bool {
        return self.plugin_id == other.plugin_id and
            self.zeg_pid == other.zeg_pid and
            std.mem.eql(u8, self.initial_cwd, other.initial_cwd) and
            self.client_id == other.client_id;
    }

    /// Get the initial working directory.
    pub fn getCwd(self: PluginIds) []const u8 {
        return self.initial_cwd;
    }

    /// Get the client ID.
    pub fn getClientId(self: PluginIds) ClientId {
        return self.client_id;
    }

    /// Get the plugin ID.
    pub fn getPluginId(self: PluginIds) u32 {
        return self.plugin_id;
    }

    /// Get the Zeg process PID.
    pub fn getZegPid(self: PluginIds) u32 {
        return self.zeg_pid;
    }
};

/// Zeg version information.
pub const ZegVersion = struct {
    version: []const u8,

    pub fn init(version: []const u8) ZegVersion {
        return .{ .version = version };
    }

    /// Check if this version is at least the given version string.
    pub fn isAtLeast(self: ZegVersion, other_version: []const u8) bool {
        var self_parts = std.mem.splitScalar(u8, self.version, '.');
        var other_parts = std.mem.splitScalar(u8, other_version, '.');

        var self_components: [3]u32 = .{0, 0, 0};
        var other_components: [3]u32 = .{0, 0, 0};
        var i: usize = 0;

        while (self_parts.next()) |p| {
            if (i >= 3) break;
            self_components[i] = std.fmt.parseInt(u32, p[0..], 10) catch 0;
            i += 1;
        }
        i = 0;
        while (other_parts.next()) |p| {
            if (i >= 3) break;
            other_components[i] = std.fmt.parseInt(u32, p[0..], 10) catch 0;
            i += 1;
        }

        if (self_components[0] != other_components[0]) return self_components[0] >= other_components[0];
        if (self_components[1] != other_components[1]) return self_components[1] >= other_components[1];
        return self_components[2] >= other_components[2];
    }

    /// Get the version string.
    pub fn getVersion(self: ZegVersion) []const u8 {
        return self.version;
    }

    /// Parse a version string.
    pub fn parse(version_str: []const u8) ?ZegVersion {
        if (version_str.len == 0) return null;
        // Skip leading 'v' if present
        var start: usize = 0;
        if (version_str[0] == 'v') start = 1;
        return .{ .version = version_str[start..] };
    }

    /// Get the major version number.
    pub fn getMajor(self: ZegVersion) u32 {
        var parts = std.mem.splitScalar(u8, self.version, '.');
        if (parts.next()) |p| return std.fmt.parseInt(u32, p[0..], 10) catch 0;
        return 0;
    }

    /// Get the minor version number.
    pub fn getMinor(self: ZegVersion) u32 {
        var parts = std.mem.splitScalar(u8, self.version, '.');
        _ = parts.next(); // skip major
        if (parts.next()) |p| return std.fmt.parseInt(u32, p[0..], 10) catch 0;
        return 0;
    }

    /// Get the patch version number.
    pub fn getPatch(self: ZegVersion) u32 {
        var parts = std.mem.splitScalar(u8, self.version, '.');
        _ = parts.next(); // skip major
        _ = parts.next(); // skip minor
        if (parts.next()) |p| return std.fmt.parseInt(u32, p[0..], 10) catch 0;
        return 0;
    }
};

// ===========================================================================
// Tests
// ===========================================================================

test "zeg utils plugin_api plugin_ids PluginIds init" {
    const ids = PluginIds.init(1, 12345, "/tmp", 0);
    try std.testing.expectEqual(@as(u32, 1), ids.getPluginId());
    try std.testing.expectEqual(@as(u32, 12345), ids.getZegPid());
}

test "zeg utils plugin_api plugin_ids ZegVersion parse" {
    const v = ZegVersion.parse("0.40.0") orelse unreachable;
    try std.testing.expectEqual(@as(u32, 0), v.getMajor());
    try std.testing.expectEqual(@as(u32, 40), v.getMinor());
    try std.testing.expectEqual(@as(u32, 0), v.getPatch());
}

test "zeg utils plugin_api plugin_ids ZegVersion isAtLeast" {
    const v1 = ZegVersion.parse("0.40.0") orelse unreachable;
    const v2 = ZegVersion.parse("0.39.0") orelse unreachable;
    try std.testing.expect(v1.isAtLeast("0.39.0"));
    try std.testing.expect(!v2.isAtLeast("0.40.0"));
}
