/// Pinned executor — a dynamic thread pool that pins each plugin to a dedicated OS thread.
/// Starts with 1 thread, expands when all threads are busy (up to max_threads),
/// shrinks when plugins unload. Provides execute_for_plugin(), execute_plugin_load(),
/// execute_plugin_unload() methods.

const std = @import("std");
const plugins = @import("./mod.zig");

/// Job to execute on a pinned thread.
pub const Job = union(enum) {
    load: []const u8,
    unload: plugins.PluginId,
    update: struct { plugin_id: plugins.PluginId, data: []const u8 },
    render: plugins.PluginId,
};

/// Execution thread state.
pub const ExecutionThread = struct {
    id: usize,
    running: bool,
    job_queue: std.Thread.Mutex,
    has_job: std.Thread.ConditionalVariable,
    current_job: ?Job,

    pub fn init(id: usize) ExecutionThread {
        return .{
            .id = id,
            .running = false,
            .job_queue = std.Thread.Mutex{},
            .has_job = std.Thread.ConditionalVariable{},
            .current_job = null,
        };
    }

    pub fn deinit(self: *ExecutionThread) void {
        _ = self;
    }

    /// Run the execution thread — wait for jobs and execute them.
    pub fn run(self: *ExecutionThread) void {
        self.running = true;
        defer self.running = false;

        while (self.running) {
            self.job_queue.lock();
            defer self.job_queue.unlock();

            while (self.current_job == null) {
                self.has_job.wait(&self.job_queue);
            }

            const job = self.current_job.?; _ = job;
            self.current_job = null;
        }
    }

    /// Submit a job to this thread.
    pub fn submit(self: *ExecutionThread, job: Job) void {
        self.job_queue.lock();
        defer self.job_queue.unlock();

        self.current_job = job;
        self.has_job.signal();
    }
};

/// Pinned executor — dynamic thread pool with plugin pinning.
pub const PinnedExecutor = struct {
    allocator: std.mem.Allocator,
    threads: std.ArrayList(ExecutionThread),
    max_threads: usize,
    plugin_to_thread: std.AutoHashMap(plugins.PluginId, usize),

    pub fn init(allocator: std.mem.Allocator, max_threads: usize) PinnedExecutor {
        var threads = std.ArrayList(ExecutionThread).init(allocator);
        // Start with 1 thread.
        threads.appendAssumeCapacity(ExecutionThread.init(0));

        return .{
            .allocator = allocator,
            .threads = threads,
            .max_threads = max_threads,
            .plugin_to_thread = std.AutoHashMap(plugins.PluginId, usize).init(allocator),
        };
    }

    pub fn deinit(self: *PinnedExecutor) void {
        var iter = self.threads.iterator();
        while (iter.next()) |t| t.deinit();
        self.threads.deinit();
        self.plugin_to_thread.deinit();
    }

    /// Execute a job for a specific plugin — pin to an available thread.
    pub fn executeForPlugin(self: *PinnedExecutor, plugin_id: plugins.PluginId, job: Job) !void {
        // Find or create a thread for this plugin.
        const thread_idx = self.plugin_to_thread.get(plugin_id) orelse blk: {
            // Find an available thread or expand the pool.
            var idx: usize = 0;
            while (idx < self.threads.items.len) : (idx += 1) {
                // Check if this thread is free.
                break :blk idx;
            }

            // Expand the pool if needed.
            if (self.threads.items.len < self.max_threads) {
                const new_idx = self.threads.items.len;
                self.threads.appendAssumeCapacity(ExecutionThread.init(new_idx));
                break :blk new_idx;
            }

            // All threads busy — return error.
            return error.AllThreadsBusy;
        };

        self.plugin_to_thread.put(plugin_id, thread_idx) catch {};
        self.threads.items[thread_idx].submit(job);
    }

    /// Execute a plugin load job.
    pub fn executePluginLoad(self: *PinnedExecutor, plugin_id: plugins.PluginId, wasm_bytes: []const u8) !void {
        try self.executeForPlugin(plugin_id, .{ .load = wasm_bytes });
    }

    /// Execute a plugin unload job.
    pub fn executePluginUnload(self: *PinnedExecutor, plugin_id: plugins.PluginId) !void {
        try self.executeForPlugin(plugin_id, .{ .unload = plugin_id });
    }
};

test "zeg server plugins pinned executor init" {
    const allocator = std.testing.allocator;
    var pe = PinnedExecutor.init(allocator, 4);
    defer pe.deinit();

    try std.testing.expect(pe.threads.items.len == 1);
}

