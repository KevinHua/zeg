/// Command types — OpenFilePayload, RunCommand, TerminalAction.

const std = @import("std");
const common = @import("../ipc/common_types.zig");

pub const Direction = common.Direction;
pub const OriginatingPlugin = common.OriginatingPlugin;
pub const RunCommandAction = common.RunCommandAction;

// ---------------------------------------------------------------------------
// OpenFilePayload
// ---------------------------------------------------------------------------

pub const OpenFilePayload = struct {
    path: []const u8,
    line_number: ?usize = null,
    cwd: ?[]const u8 = null,
    originating_plugin: ?OriginatingPlugin = null,

    pub fn init(path: []const u8, line_number: ?usize, cwd: ?[]const u8) OpenFilePayload {
        return .{
            .path = path,
            .line_number = line_number,
            .cwd = cwd,
        };
    }

    pub fn withOriginatingPlugin(self: OpenFilePayload, plugin: OriginatingPlugin) OpenFilePayload {
        var copy = self;
        copy.originating_plugin = plugin;
        return copy;
    }
};

// ---------------------------------------------------------------------------
// RunCommand
// ---------------------------------------------------------------------------

pub const RunCommand = struct {
    command: []const u8,
    args: [][]const u8 = &.{},
    cwd: ?[]const u8 = null,
    hold_on_close: bool = false,
    hold_on_start: bool = false,
    originating_plugin: ?OriginatingPlugin = null,
    use_terminal_title: bool = false,

    pub fn init(command: []const u8) RunCommand {
        return .{ .command = command };
    }

    pub fn withCwd(self: RunCommand, cwd: []const u8) RunCommand {
        var copy = self;
        copy.cwd = cwd;
        return copy;
    }
};

// ---------------------------------------------------------------------------
// TerminalAction
// ---------------------------------------------------------------------------

pub const TerminalAction = union(enum) {
    open_file: OpenFilePayload,
    run_command: RunCommand,

    pub fn changeCwd(self: *TerminalAction, new_cwd: []const u8) void {
        switch (self.*) {
            .open_file => |*payload| payload.cwd = new_cwd,
            .run_command => |*cmd| cmd.cwd = new_cwd,
        }
    }
};

test "zeg utils input command OpenFilePayload 构造" {
    const payload = OpenFilePayload.init("/tmp/test", 10, null);
    try std.testing.expectEqualStrings("/tmp/test", payload.path);
    try std.testing.expectEqual(@as(?usize, 10), payload.line_number);
}

test "zeg utils input command RunCommand 构造" {
    const cmd = RunCommand.init("/bin/ls");
    try std.testing.expectEqualStrings("/bin/ls", cmd.command);
}

test "zeg utils input command TerminalAction 构造" {
    const action = TerminalAction{ .run_command = RunCommand.init("/bin/sh") };
    try std.testing.expect(action == .run_command);
}
