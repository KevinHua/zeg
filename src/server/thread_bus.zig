/// Thread bus — message passing between server threads.
///
/// Owns a FIFO message queue used between server threads.
/// with sender/receiver patterns.
///
/// ## Payload ownership contract
///
/// All worker threads (screen, pty, pty_writer, plugin, background jobs, route
/// and pipe handlers) share the allocator owned by `Server` (`Server.allocator`;
/// the threaded `DebugAllocator` in Debug builds, `c_allocator` in Release).
/// Because of that, every message payload follows one rule:
///
/// > The sender allocates the payload with the shared allocator and transfers
/// > ownership with the message. The receiver frees it with the same allocator.
/// > A message that crosses more than one thread (route → server → screen/pty)
/// > is either handed on unchanged (ownership moves again) or duplicated by the
/// > forwarder, which keeps/frees its own copy.
///
/// Consequences:
/// - Never send a slice that borrows a stack buffer, a JSON parse arena, or
///   WASM linear memory; dupe it first (see `route.zig` and the plugin host).
/// - Never free a payload with a different allocator than the producer used.
/// - Zero-length slices are read as "no payload" by some handlers and may be
///   static (`""`); such fields are only freed when `len > 0`.
/// - Messages still queued at shutdown are owned by the channel: `Server.deinit`
///   drains the server channel through `freeServerInstruction`.
const std = @import("std");
const builtin = @import("builtin");
const screen = @import("screen.zig");
const pty = @import("pty.zig");
const plugins = @import("plugins/mod.zig");
const pty_writer = @import("pty_writer.zig");

pub const ScreenInstruction = screen.ScreenInstruction;
pub const PtyInstruction = pty.PtyInstruction;
pub const PluginInstruction = plugins.PluginInstruction;
pub const PtyWriteInstruction = pty_writer.PtyWriteInstruction;
pub const PluginPanePayload = screen.PluginPanePayload;

/// Direction for pane focus movement. Mirrors utils.data.Direction.
pub const Direction = enum(u8) {
    left,
    right,
    up,
    down,
    stacked,
};

// ---------------------------------------------------------------------------
// Channel — typed FIFO queue with blocking receive
// ---------------------------------------------------------------------------

const use_pthreads = builtin.os.tag != .windows and builtin.os.tag != .wasi and builtin.link_libc;

const Mutex = if (use_pthreads) struct {
    impl: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,

    fn lock(self: *Mutex) void {
        const rc = std.c.pthread_mutex_lock(&self.impl);
        if (rc != .SUCCESS) std.debug.panic("pthread_mutex_lock failed: {d}", .{@intFromEnum(rc)});
    }

    fn unlock(self: *Mutex) void {
        const rc = std.c.pthread_mutex_unlock(&self.impl);
        if (rc != .SUCCESS) std.debug.panic("pthread_mutex_unlock failed: {d}", .{@intFromEnum(rc)});
    }

    fn deinit(self: *Mutex) void {
        const rc = std.c.pthread_mutex_destroy(&self.impl);
        if (rc != .SUCCESS) std.debug.panic("pthread_mutex_destroy failed: {d}", .{@intFromEnum(rc)});
    }
} else struct {
    state: std.atomic.Value(u32) = .init(0),

    fn lock(self: *Mutex) void {
        while (self.state.swap(1, .acquire) != 0) {
            while (self.state.load(.monotonic) != 0) std.Thread.yield() catch {};
        }
    }

    fn unlock(self: *Mutex) void {
        self.state.store(0, .release);
    }

    fn deinit(self: *Mutex) void {
        _ = self;
    }
};

const Condition = if (use_pthreads) struct {
    impl: std.c.pthread_cond_t = std.c.PTHREAD_COND_INITIALIZER,

    fn wait(self: *Condition, mutex: *Mutex) void {
        const rc = std.c.pthread_cond_wait(&self.impl, &mutex.impl);
        if (rc != .SUCCESS) std.debug.panic("pthread_cond_wait failed: {d}", .{@intFromEnum(rc)});
    }

    fn signal(self: *Condition) void {
        const rc = std.c.pthread_cond_signal(&self.impl);
        if (rc != .SUCCESS) std.debug.panic("pthread_cond_signal failed: {d}", .{@intFromEnum(rc)});
    }

    fn broadcast(self: *Condition) void {
        const rc = std.c.pthread_cond_broadcast(&self.impl);
        if (rc != .SUCCESS) std.debug.panic("pthread_cond_broadcast failed: {d}", .{@intFromEnum(rc)});
    }

    fn deinit(self: *Condition) void {
        const rc = std.c.pthread_cond_destroy(&self.impl);
        if (rc != .SUCCESS) std.debug.panic("pthread_cond_destroy failed: {d}", .{@intFromEnum(rc)});
    }
} else struct {
    generation: std.atomic.Value(u32) = .init(0),

    fn wait(self: *Condition, mutex: *Mutex) void {
        const saved = self.generation.load(.monotonic);
        mutex.unlock();
        defer mutex.lock();
        while (self.generation.load(.monotonic) == saved) std.Thread.yield() catch {};
    }

    fn signal(self: *Condition) void {
        _ = self.generation.fetchAdd(1, .release);
    }

    fn broadcast(self: *Condition) void {
        _ = self.generation.fetchAdd(1, .release);
    }

    fn deinit(self: *Condition) void {
        _ = self;
    }
};

/// Typed buffered channel for inter-thread message passing.
///
/// Uses a head index so dequeue is O(1). The old zchan implementation removed
/// index 0 on every receive, which made a long queue (e.g. PTY output from a
/// full-screen app like cmatrix saturating the screen thread) quadratic and
/// eventually pinned a CPU core while the UI stopped responding.
pub fn Channel(comptime T: type) type {
    return struct {
        const Self = @This();

        mutex: Mutex = .{},
        condition: Condition = .{},
        queue: std.ArrayList(T) = .empty,
        head: usize = 0,
        allocator: std.mem.Allocator,
        closed: bool = false,

        /// Create a new buffered channel.
        pub fn init(allocator: std.mem.Allocator) Self {
            return .{ .allocator = allocator };
        }

        /// Free all resources held by the channel.
        pub fn deinit(self: *Self) void {
            self.mutex.lock();
            self.queue.deinit(self.allocator);
            self.mutex.unlock();
            self.mutex.deinit();
            self.condition.deinit();
        }

        /// Send an item into the channel (never blocks while open).
        pub fn send(self: *Self, item: T) !void {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.closed) return error.ChannelClosed;
            try self.queue.append(self.allocator, item);
            self.condition.signal();
        }

        fn popLocked(self: *Self) ?T {
            if (self.head >= self.queue.items.len) return null;
            const item = self.queue.items[self.head];
            self.head += 1;
            if (self.head == self.queue.items.len) {
                self.queue.clearRetainingCapacity();
                self.head = 0;
            } else if (self.head >= 64 and self.head * 2 >= self.queue.items.len) {
                const remaining = self.queue.items.len - self.head;
                std.mem.copyForwards(T, self.queue.items[0..remaining], self.queue.items[self.head..]);
                self.queue.shrinkRetainingCapacity(remaining);
                self.head = 0;
            }
            return item;
        }

        /// Receive an item, blocking until one is available or the channel is
        /// closed. Returns null when closed and empty.
        pub fn receive(self: *Self) ?T {
            self.mutex.lock();
            defer self.mutex.unlock();
            while (self.head >= self.queue.items.len and !self.closed) {
                self.condition.wait(&self.mutex);
            }
            return self.popLocked();
        }

        /// Pop an already-queued item without blocking.
        pub fn tryReceive(self: *Self) ?T {
            self.mutex.lock();
            defer self.mutex.unlock();
            return self.popLocked();
        }

        /// Close the channel. Prevents further sends and wakes receivers.
        pub fn close(self: *Self) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.closed = true;
            self.condition.broadcast();
        }
    };
}

/// Error context for thread communication.
pub const ErrorContext = struct {
    msg: []const u8 = "",
};

/// Channel-based sender with error context.
pub fn SenderWithContext(comptime T: type) type {
    return struct {
        const Self = @This();
        channel: *Channel(T),

        /// Create a sender attached to the given channel.
        pub fn init(channel: *Channel(T)) Self {
            return .{ .channel = channel };
        }

        /// Send a message through the channel.
        pub fn send(self: Self, msg: T) !void {
            try self.channel.send(msg);
        }
    };
}

/// Senders for all server threads.
pub const ThreadSenders = struct {
    to_screen: ?SenderWithContext(ScreenInstruction) = null,
    to_pty: ?SenderWithContext(PtyInstruction) = null,
    to_plugin: ?SenderWithContext(PluginInstruction) = null,
    to_server: ?SenderWithContext(ServerInstruction) = null,
    to_pty_writer: ?SenderWithContext(PtyWriteInstruction) = null,
    to_background_jobs: ?SenderWithContext(BackgroundJob) = null,
    should_silently_fail: bool = false,
    /// Shared mode value — pointer to an atomic u8 that both the screen and
    /// route threads can access. Stores the u8 representation of InputMode.
    /// Synchronises mode changes from screen-initiated focus changes back to
    /// the route thread's keybind lookup.
    shared_mode: ?*std.atomic.Value(u8) = null,

    pub fn sendToScreen(self: ThreadSenders, instruction: ScreenInstruction) !void {
        if (self.to_screen) |sender| {
            try sender.send(instruction);
        }
    }

    pub fn sendToPty(self: ThreadSenders, instruction: PtyInstruction) !void {
        if (self.to_pty) |sender| {
            try sender.send(instruction);
        }
    }

    pub fn sendToPlugin(self: ThreadSenders, instruction: PluginInstruction) !void {
        if (self.to_plugin) |sender| {
            try sender.send(instruction);
        }
    }

    pub fn sendToServer(self: ThreadSenders, instruction: ServerInstruction) !void {
        if (self.to_server) |sender| {
            try sender.send(instruction);
        }
    }

    pub fn sendToPtyWriter(self: ThreadSenders, instruction: PtyWriteInstruction) !void {
        if (self.to_pty_writer) |sender| {
            try sender.send(instruction);
        }
    }

    pub fn sendToBackgroundJobs(self: ThreadSenders, instruction: BackgroundJob) !void {
        if (self.to_background_jobs) |sender| {
            try sender.send(instruction);
        }
    }

    /// Create a copy of these senders (shares the underlying channels).
    pub fn clone(self: ThreadSenders) ThreadSenders {
        return .{
            .to_screen = self.to_screen,
            .to_pty = self.to_pty,
            .to_plugin = self.to_plugin,
            .to_server = self.to_server,
            .to_pty_writer = self.to_pty_writer,
            .to_background_jobs = self.to_background_jobs,
            .should_silently_fail = self.should_silently_fail,
            .shared_mode = self.shared_mode,
        };
    }
};

/// Thread bus — holds a channel and senders for inter-thread communication.
/// Generic over the message type T.
pub fn Bus(comptime T: type) type {
    return struct {
        const Self = @This();

        channel: *Channel(T),
        senders: ThreadSenders = .{},

        /// Create a bus backed by the given channel.
        pub fn init(channel: *Channel(T), senders: ThreadSenders) Self {
            return .{ .channel = channel, .senders = senders };
        }

        /// Receive a message from the bus. Blocks until a message arrives,
        /// returns null if channel is closed.
        pub fn recv(self: *Self) ?T {
            return self.channel.receive();
        }

        /// Try to receive without blocking.
        pub fn tryRecv(self: *Self) ?T {
            return self.channel.tryReceive();
        }

        /// Close the underlying channel.
        pub fn close(self: *Self) void {
            self.channel.close();
        }
    };
}

// ---------------------------------------------------------------------------
// Instruction types
// ---------------------------------------------------------------------------

/// Server-level instructions — sent to the main server event loop.
pub const ServerInstruction = union(enum) {
    clear_mouse_help_text: u16,
    first_client_connected: struct { client_id: u16, is_web_client: bool },
    render: ?struct { client_id: u16, content: []const u8 },
    /// Broadcast bytes (a whole render frame, or a raw sequence such as an OSC
    /// 52 clipboard write) to every attached client. `cols`/`rows` are the
    /// geometry the frame was rendered for; the client drops a frame that is
    /// bigger than its own terminal instead of wrapping it (see `RenderMsg`).
    render_to_all_clients: struct { content: []const u8, cols: u16 = 0, rows: u16 = 0 },
    unblock_input_thread: struct { client_id: u16 },
    client_exit: struct { client_id: u16 },
    remove_client: u16,
    err: struct { msg: []const u8 },
    kill_session,
    /// Kill a specific named session (remove it from the server's session map).
    kill_session_by_name: []const u8,
    detach_session: struct { client_ids: []const u16 },
    attach_client: struct { client_id: u16, is_web_client: bool },
    attach_watcher_client: struct { client_id: u16, is_web_client: bool },
    conn_status: struct { client_id: u16 },
    log: struct { client_id: u16, lines: []const []const u8 },
    log_error: struct { client_id: u16, lines: []const []const u8 },
    /// Ask a web client to open a clicked URL in its browser. Ignored by
    /// native clients (the screen only sends it to `is_web` clients).
    open_url_to_client: struct { client_id: u16, url: []const u8 },
    /// A pane requested a server-side file download (the file tree's `d`
    /// hotkey); the server broadcasts `download_file` to every attached
    /// client. The path is owned by the screen thread's allocator and freed
    /// after the broadcast.
    download_file: struct { path: []const u8 },
    switch_session: struct { session_id: usize, name: []const u8 },
    unblock_cli_pipe_input: struct { pipe_name: []const u8 },
    cli_pipe_output: struct { pipe_name: []const u8, output: []const u8 },
    associate_pipe_with_client: struct { pipe_id: []const u8, client_id: u16 },
    disconnect_all_clients_except: u16,
    change_mode: struct { client_id: u16, mode: u8 },
    change_mode_for_all_clients,

    /// Enable/disable mouse reporting on every connected client's terminal
    /// (`ToggleMouseMode` / `mouse_mode`).
    broadcast_mouse_mode: bool,

    /// Detach a client from the session (send exit to client, keep server running).
    detach_client: u16,

    /// A client asked to quit (`action quit` or `q` in the SESSION menu).
    /// The server decides between quitting the whole session and detaching the
    /// requesting client, depending on how many terminals are still attached.
    client_quit: u16,

    /// Rename the current session.
    rename_session: struct { name: []const u8 },
    /// Set/clear the cosmetic session title (display name). The slice is
    /// allocated with the shared allocator and handed on to the screen
    /// thread, which owns it afterwards.
    set_session_title: struct { title: []const u8 },

    /// Response to a client query (e.g. query_tab_names, list_panes).
    query_response: struct { client_id: u16, data: []const u8 },

    /// Stream pane render contents to a subscribed CLI client (`zeg subscribe`).
    /// viewport/scrollback are arrays of owned line strings (freed by the server).
    pane_render_update: struct {
        client_id: u16,
        pane_id: u32,
        viewport: []const []const u8 = &.{},
        scrollback: []const []const u8 = &.{},
        has_scrollback: bool = false,
        is_initial: bool = false,
    },

    /// Notify a subscribed CLI client that a pane it was watching closed.
    subscribed_pane_closed: struct { client_id: u16, pane_id: u32 },

    /// Notify a blocked CLI client (`zeg run --block-until-*`) that its pane
    /// exited, with the exit code.
    blocked_pane_exit: struct { client_id: u16, exit_code: i32 },

    /// Request the list of active session names.
    list_sessions: u16,

    // ---- Web sharing ----
    start_web_server: struct { client_id: u16, ip: ?[]const u8 = null, port: u16 = 8080 },
    /// Ask whether this session's web listener is up (plugin host function
    /// `query_web_server_status`). The server only *reports* the status back to
    /// the plugin; it must never start a listener (that requires an explicit
    /// `zeg web --serve` / user action).
    query_web_server_status: u32,
    stop_web_server: u16,
    share_current_session: u16,
    stop_sharing_current_session: u16,
    send_web_clients_forbidden: u16,
    web_server_started: []const u8,
    failed_to_start_web_server: []const u8,

    // ---- Configuration ----
    reconfigure: struct { client_id: u16, config: []const u8, write_to_disk: bool },
    set_config_option: struct { client_id: u16, key: []const u8, value: []const u8 },
    config_written_to_disk,
    failed_to_write_config_to_disk: u16,
    rebind_keys: struct {
        client_id: u16,
        keys_to_rebind: []const u8,
        keys_to_unbind: []const u8,
        write_config_to_disk: bool,
    },

    // ---- Host query relay ----
    forward_query_to_host: struct { client_id: u32, bytes: []const u8 },

    /// Execute a status-bar menu click. `key` is a static key chord recorded
    /// by the status bar (e.g. "Ctrl p", "n", "Alt f") and `mode` is the
    /// InputMode the click was rendered in. The server feeds it through the
    /// normal keybinding dispatcher so custom keybindings/handlers apply.
    status_bar_menu: struct { client_id: u16, mode: u8, key: []const u8 },

    /// Raw plugin action (from runAction host function), forwarded by server for dispatch.
    /// bytes contains the protobuf-encoded Action message (action.proto).
    run_action: struct { bytes: []const u8, should_free: bool },
};

/// Free any payload still owned by a `ServerInstruction` that will never be
/// handled (the channel is torn down with messages left in it).
///
/// Only called at shutdown: the receiver is gone, so the sender's ownership
/// transfer has no consumer left. Fields that may hold static (non-owned)
/// strings are guarded by `len > 0`.
pub fn freeServerInstruction(allocator: std.mem.Allocator, instr: ServerInstruction) void {
    switch (instr) {
        .render => |maybe| if (maybe) |p| allocator.free(p.content),
        .render_to_all_clients => |p| allocator.free(p.content),
        .err => |p| if (p.msg.len > 0) allocator.free(p.msg),
        .kill_session_by_name => |name| allocator.free(name),
        .detach_session => |p| allocator.free(p.client_ids),
        .log => |p| freeLines(allocator, p.lines),
        .log_error => |p| freeLines(allocator, p.lines),
        .open_url_to_client => |p| if (p.url.len > 0) allocator.free(p.url),
        .download_file => |p| if (p.path.len > 0) allocator.free(p.path),
        .switch_session => |p| if (p.name.len > 0) allocator.free(p.name),
        .unblock_cli_pipe_input => |p| if (p.pipe_name.len > 0) allocator.free(p.pipe_name),
        .cli_pipe_output => |p| {
            if (p.pipe_name.len > 0) allocator.free(p.pipe_name);
            if (p.output.len > 0) allocator.free(p.output);
        },
        .associate_pipe_with_client => |p| if (p.pipe_id.len > 0) allocator.free(p.pipe_id),
        .rename_session => |p| if (p.name.len > 0) allocator.free(p.name),
        .set_session_title => |p| if (p.title.len > 0) allocator.free(p.title),
        .query_response => |p| allocator.free(p.data),
        .pane_render_update => |p| {
            if (p.viewport.len > 0) {
                for (p.viewport) |line| allocator.free(line);
                allocator.free(p.viewport);
            }
            if (p.scrollback.len > 0) {
                for (p.scrollback) |line| allocator.free(line);
                allocator.free(p.scrollback);
            }
        },
        .start_web_server => |p| if (p.ip) |ip| allocator.free(ip),
        .reconfigure => |p| allocator.free(p.config),
        .set_config_option => |p| {
            allocator.free(p.key);
            allocator.free(p.value);
        },
        .rebind_keys => |p| {
            if (p.keys_to_rebind.len > 0) allocator.free(p.keys_to_rebind);
            if (p.keys_to_unbind.len > 0) allocator.free(p.keys_to_unbind);
        },
        .forward_query_to_host => |p| allocator.free(p.bytes),
        .run_action => |p| if (p.should_free) allocator.free(p.bytes),
        // No owned payload (or a borrowed/static one).
        else => {},
    }
}

fn freeLines(allocator: std.mem.Allocator, lines: []const []const u8) void {
    for (lines) |line| allocator.free(line);
    allocator.free(lines);
}

/// Payload for pane frame color overrides.
pub const AddPaneFrameColorOverridePayload = struct {
    pane_ids: []const u32,
    text: ?[]const u8 = null,
};

/// Payload for clearing pane frame color overrides.
pub const ClearPaneFrameColorOverridePayload = struct {
    pane_ids: []const u32,
};

/// Payload for tab bell flash state.
pub const SetTabBellFlashPayload = struct {
    tab_id: usize,
    flashing: bool,
};

/// Background jobs — asynchronous tasks dispatched to worker threads.
pub const BackgroundJob = union(enum) {
    display_pane_error: struct { pane_ids: []const u32, text: []const u8 },
    set_timer: struct {
        plugin_id: u32,
        secs: f64,
        callback_id: u32,
    },
    run_command: struct {
        plugin_id: u32,
        client_id: u16,
        command: []const u8,
        args: []const []const u8,
    },
    web_request: struct {
        plugin_id: u32,
        client_id: u16,
        url: []const u8,
        verb: []const u8,
        body: []const u8,
    },
    render_to_clients,
    /// Open a URL or mailto link with the OS default handler.
    open_url: struct { url: []const u8 },
    highlight_panes_with_message: struct { pane_ids: []const u32, text: []const u8 },
    clear_help_text: struct { client_id: u16 },
    exit,
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "zeg server thread_bus Channel 基本发送接收" {
    var ch = Channel(u8).init(std.testing.allocator);
    defer ch.deinit();

    try ch.send(42);
    try ch.send(100);

    try std.testing.expectEqual(@as(u8, 42), ch.receive().?);
    try std.testing.expectEqual(@as(u8, 100), ch.receive().?);
}

test "zeg server thread_bus Channel FIFO 与 tryReceive" {
    var ch = Channel(usize).init(std.testing.allocator);
    defer ch.deinit();

    var i: usize = 0;
    while (i < 200) : (i += 1) try ch.send(i);
    // Pop a few so the head-index compaction path is exercised too.
    i = 0;
    while (i < 70) : (i += 1) try std.testing.expectEqual(i, ch.receive().?);
    try std.testing.expectEqual(@as(usize, 70), ch.tryReceive().?);
    try std.testing.expectEqual(@as(usize, 71), ch.receive().?);
    i = 72;
    while (i < 200) : (i += 1) try std.testing.expectEqual(i, ch.receive().?);
    try std.testing.expect(ch.tryReceive() == null);
}

test "zeg server thread_bus Channel 关闭后接收null" {
    var ch = Channel(u8).init(std.testing.allocator);
    defer ch.deinit();

    ch.close();
    try std.testing.expect(ch.receive() == null);
}

test "zeg server thread_bus SenderWithContext 发送接收" {
    var ch = Channel(u8).init(std.testing.allocator);
    defer ch.deinit();

    const sender = SenderWithContext(u8).init(&ch);
    try sender.send(7);

    try std.testing.expectEqual(@as(u8, 7), ch.receive().?);
}

test "zeg server thread_bus ThreadSenders 默认值" {
    const ts = ThreadSenders{};
    try std.testing.expect(ts.to_screen == null);
    try std.testing.expect(!ts.should_silently_fail);
}

test "zeg server thread_bus Bus 创建与接收" {
    var ch = Channel(u8).init(std.testing.allocator);
    defer ch.deinit();

    var bus = Bus(u8).init(&ch, .{});
    try ch.send(5);
    try std.testing.expectEqual(@as(u8, 5), bus.recv().?);
}

test "zeg server thread_bus ServerInstruction 构造" {
    const instr: ServerInstruction = .kill_session;
    try std.testing.expect(instr == .kill_session);
}

test "zeg server thread_bus ThreadSenders 克隆" {
    var ch = Channel(u8).init(std.testing.allocator);
    defer ch.deinit();

    var ts1 = ThreadSenders{};
    const ts2 = ts1.clone();
    try std.testing.expect(ts2.to_screen == null);
}

test "zeg server thread_bus freeServerInstruction 释放未消费的 payload" {
    const a = std.testing.allocator;

    const render = try a.dupe(u8, "frame");
    freeServerInstruction(a, .{ .render = .{ .client_id = 1, .content = render } });

    const all = try a.dupe(u8, "screen");
    freeServerInstruction(a, .{ .render_to_all_clients = .{ .content = all } });

    const line = try a.dupe(u8, "log line");
    const lines = try a.alloc([]const u8, 1);
    lines[0] = line;
    freeServerInstruction(a, .{ .log = .{ .client_id = 2, .lines = lines } });

    const pipe_name = try a.dupe(u8, "p");
    const output = try a.dupe(u8, "out");
    freeServerInstruction(a, .{ .cli_pipe_output = .{ .pipe_name = pipe_name, .output = output } });

    const vp = try a.alloc([]const u8, 1);
    vp[0] = try a.dupe(u8, "row");
    freeServerInstruction(a, .{ .pane_render_update = .{
        .client_id = 3,
        .pane_id = 1,
        .viewport = vp,
        .scrollback = &.{},
    } });

    // Non-owning variants must be no-ops.
    freeServerInstruction(a, .kill_session);
    freeServerInstruction(a, .{ .set_session_title = .{ .title = "" } });
}
