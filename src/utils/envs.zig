/// Environment variable helpers for ZEG_* variables.

const std = @import("std");

pub const ZEG_ENV_KEY = "ZEG";
pub const SESSION_NAME_ENV_KEY = "ZEG_SESSION_NAME";
pub const SOCKET_DIR_ENV_KEY = "ZEG_SOCKET_DIR";
/// Chrome foreground/dim colors exposed to terminal apps (the file-tree TUI
/// uses the status bar's normal foreground instead of the highlighted key
/// color).
pub const UI_FG_ENV_KEY = "ZEG_UI_FG";
pub const UI_DIM_FG_ENV_KEY = "ZEG_UI_DIM_FG";
/// `copy_command` from the config, exposed to terminal TUIs (file tree).
pub const COPY_COMMAND_ENV_KEY = "ZEG_COPY_COMMAND";

const C = struct {
    extern "c" fn getenv(name: [*:0]const u8) ?[*:0]u8;
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: i32) i32;
    extern "c" fn unsetenv(name: [*:0]const u8) i32;
};

pub fn getZeg() ![]const u8 {
    const v = C.getenv(ZEG_ENV_KEY) orelse return error.EnvironmentVariableNotFound;
    return std.mem.span(v);
}

pub fn setZeg(value: []const u8) void {
    const a = std.heap.c_allocator;
    const z = a.dupeSentinel(u8, value, 0) catch return;
    defer a.free(z);
    _ = C.setenv(ZEG_ENV_KEY, z, 1);
}

pub fn getSessionName() ![]const u8 {
    const v = C.getenv(SESSION_NAME_ENV_KEY) orelse return error.EnvironmentVariableNotFound;
    return std.mem.span(v);
}

pub fn setSessionName(value: []const u8) void {
    const a = std.heap.c_allocator;
    const z = a.dupeSentinel(u8, value, 0) catch return;
    defer a.free(z);
    _ = C.setenv(SESSION_NAME_ENV_KEY, z, 1);
}

/// Publish the active chrome palette colors for child TUIs.
pub fn setUiColors(fg: u8, dim_fg: u8) void {
    setSmallEnv(UI_FG_ENV_KEY, fg);
    setSmallEnv(UI_DIM_FG_ENV_KEY, dim_fg);
}

fn setSmallEnv(name: []const u8, value: u8) void {
    const a = std.heap.c_allocator;
    const nz = a.dupeSentinel(u8, name, 0) catch return;
    defer a.free(nz);
    var buf: [8]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d}", .{value}) catch return;
    const vz = a.dupeSentinel(u8, text, 0) catch return;
    defer a.free(vz);
    _ = C.setenv(nz, vz, 1);
}

/// Publish or clear the configured clipboard command for child TUIs.
pub fn setCopyCommand(value: ?[]const u8) void {
    const a = std.heap.c_allocator;
    const name = a.dupeSentinel(u8, COPY_COMMAND_ENV_KEY, 0) catch return;
    defer a.free(name);
    if (value) |v| {
        if (v.len == 0) {
            _ = C.unsetenv(name);
            return;
        }
        const vz = a.dupeSentinel(u8, v, 0) catch return;
        defer a.free(vz);
        _ = C.setenv(name, vz, 1);
    } else {
        _ = C.unsetenv(name);
    }
}

pub fn getSocketDir() ![]const u8 {
    const v = C.getenv(SOCKET_DIR_ENV_KEY) orelse return error.EnvironmentVariableNotFound;
    return std.mem.span(v);
}

/// Environment variables from config and layout files.
pub const EnvironmentVariables = struct {
    map: std.StringHashMap([]const u8),

    pub fn init(allocator: std.mem.Allocator) EnvironmentVariables {
        return .{ .map = std.StringHashMap([]const u8).init(allocator) };
    }

    pub fn deinit(self: *EnvironmentVariables) void {
        self.map.deinit();
    }

    pub fn fromData(data: std.StringHashMap([]const u8)) EnvironmentVariables {
        return .{ .map = data };
    }

    pub fn merge(self: *EnvironmentVariables, other: EnvironmentVariables) void {
        var iter = other.map.iterator();
        while (iter.next()) |entry| {
            self.map.put(entry.key_ptr.*, entry.value_ptr.*) catch {};
        }
    }

    /// Set all configured environment variables into the process environment.
    pub fn setVars(self: *const EnvironmentVariables) void {
        const a = std.heap.c_allocator;
        var iter = self.map.iterator();
        while (iter.next()) |entry| {
            const kz = a.dupeSentinel(u8, entry.key_ptr.*, 0) catch continue;
            defer a.free(kz);
            const vz = a.dupeSentinel(u8, entry.value_ptr.*, 0) catch continue;
            defer a.free(vz);
            _ = C.setenv(kz, vz, 1);
        }
    }
};

test "zeg utils envs EnvironmentVariables 构造" {
    const allocator = std.testing.allocator;
    var env = EnvironmentVariables.init(allocator);
    defer env.deinit();
    try std.testing.expectEqual(@as(usize, 0), env.map.count());
}

test "zeg utils envs EnvironmentVariables 合并变量" {
    const allocator = std.testing.allocator;
    var env1 = EnvironmentVariables.init(allocator);
    defer env1.deinit();
    try env1.map.put("KEY1", "val1");

    var env2 = EnvironmentVariables.init(allocator);
    defer env2.deinit();
    try env2.map.put("KEY2", "val2");

    env1.merge(env2);
    try std.testing.expectEqual(@as(usize, 2), env1.map.count());
}

test "zeg utils envs setSessionName 设置环境变量" {
    setSessionName("test-session");
    _ = C.unsetenv(SESSION_NAME_ENV_KEY);
}
