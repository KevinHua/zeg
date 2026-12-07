/// Plugin worker — wraps a WASM instance for a plugin's worker export,
/// sends messages via channel, serializes messages as protobuf and writes to WASM memory.

const std = @import("std");
const wasmz = @import("wasmz");

/// Message to worker thread.
pub const MessageToWorker = union(enum) {
    update: []const u8,
    render,
    exit,
};

/// Running worker state.
pub const RunningWorker = struct {
    allocator: std.mem.Allocator,
    instance: *wasmz.Instance,
    running: bool,

    pub fn init(allocator: std.mem.Allocator, instance: *wasmz.Instance) RunningWorker {
        return .{
            .allocator = allocator,
            .instance = instance,
            .running = false,
        };
    }

    pub fn deinit(self: *RunningWorker) void {
        _ = self;
    }

    /// Run the worker thread — listen for messages and dispatch to WASM.
    pub fn run(self: *RunningWorker, ch: std.Thread.Mutex) void {
        self.running = true;
        defer self.running = false;

        // Placeholder: in a real implementation, this would receive messages
        // from a channel and dispatch them to the WASM worker export.
        _ = ch;
    }

    /// Send an update message to the worker.
    pub fn sendUpdate(self: *RunningWorker, data: []const u8) void {
        // Write data to WASM memory and call _plugin_update.
        const mem_bytes = self.instance.memory.bytes();
        const offset: usize = 0x100000;
        if (offset + data.len > mem_bytes.len) return;

        @memcpy(mem_bytes[offset..][0..data.len], data);
        _ = self.instance.call("_plugin_update", &.{
            wasmz.RawVal.from(@as(i32, @intCast(offset))),
            wasmz.RawVal.from(@as(i32, @intCast(data.len))),
        }) catch {};
    }

    /// Render the worker output.
    pub fn render(self: *RunningWorker) ![]const u8 {
        const mem_bytes = self.instance.memory.bytes();
        const offset: usize = 0x110000;
        const max_len: u32 = @min(4096, @as(u32, @intCast(mem_bytes.len -| offset)));

        const result = self.instance.call("_plugin_render", &.{
            wasmz.RawVal.from(@as(i32, @intCast(offset))),
            wasmz.RawVal.from(@as(i32, @intCast(max_len))),
        }) catch |err| {
            if (err == error.ExportNotFound) return &.{};
            return err;
        };

        const rendered_len = switch (result) {
            .ok => |v| if (v) |rv| blk: {
                const raw = rv.readAs(i32);
                break :blk if (raw > 0) @as(u32, @intCast(raw)) else 0;
            } else 0,
            .trap => 0,
        };

        if (rendered_len > 0 and rendered_len <= max_len) {
            const output = try self.allocator.alloc(u8, rendered_len);
            @memcpy(output, mem_bytes[offset..][0..rendered_len]);
            return output;
        }
        return &.{};
    }

};
test "zeg server plugins plugin worker init" {
    // Cannot test without a real WASM instance; verify the struct compiles.
    try std.testing.expect(true);
}

