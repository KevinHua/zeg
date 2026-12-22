/// Server orchestrator — thread creation, IPC listener, and event loop.
///
/// Creates all worker threads (screen, pty, pty_writer, plugins,
/// background_jobs), wires them together with channels, and enters the main
/// event loop processing ServerInstructions.
const std = @import("std");
const zchan = @import("zchan");
const utils = @import("utils");

const thread_bus = @import("thread_bus.zig");
const session_module = @import("session.zig");
const os_input_output = @import("os_input_output.zig");
const screen_mod = @import("screen.zig");
const pty_mod = @import("pty.zig");
const pty_writer_mod = @import("pty_writer.zig");
const plugins_mod = @import("plugins/mod.zig");
const background_jobs_mod = @import("background_jobs.zig");
const worker = @import("worker.zig");
const ipc_mod = @import("ipc.zig");
const route_mod = @import("route.zig");
const web_mod = @import("web_link.zig");
const pipe_handler = @import("pipe_handler.zig");

const ServerToClientMsg = utils.ipc.ServerToClientMsg;

// ---------------------------------------------------------------------------
// Signal handling — pthread_sigmask + sigwait (POSIX-recommended approach)
//
// In a multi-threaded program, the recommended approach is:
//   (1) Block SIGTERM/SIGINT in every thread via pthread_sigmask.
//   (2) Spawn a dedicated thread that calls sigwait() to catch signals.
//
// This avoids all async-signal-safety issues and is the POSIX-correct way
// to handle signals in multi-threaded programs.
//
// The watcher thread is DETACHED at shutdown — it runs until the process
// exits. This avoids needing to join it while it's blocked on sigwait().
// ---------------------------------------------------------------------------

/// Block SIGTERM/SIGINT/SIGHUP/SIGPIPE in the calling thread (mask inherits to children).
fn blockSignals() void {
    const C = struct {
        extern "c" fn pthread_sigmask(how: i32, set: ?*const std.c.sigset_t, old: ?*std.c.sigset_t) i32;
        extern "c" fn sigemptyset(set: *std.c.sigset_t) i32;
        extern "c" fn sigaddset(set: *std.c.sigset_t, sig: i32) i32;
    };
    var set: std.c.sigset_t = undefined;
    _ = C.sigemptyset(&set);
    _ = C.sigaddset(&set, 15); // SIGTERM
    _ = C.sigaddset(&set, 2); // SIGINT
    _ = C.sigaddset(&set, 1); // SIGHUP  — survive terminal window close
    _ = C.sigaddset(&set, 13); // SIGPIPE — survive writes to disconnected clients
    // SIG_BLOCK is 1 on macOS/BSD but 0 on Linux; the hardcoded 1 used to mean
    // SIG_UNBLOCK on Linux, so SIGTERM/SIGINT killed the server outright
    // instead of reaching `sigwait` (no graceful shutdown, no leak report).
    _ = C.pthread_sigmask(std.c.SIG.BLOCK, &set, null);
}

/// Watcher thread: blocked on sigwait() until SIGTERM/SIGINT arrives.
fn sigtermWatcherThread(senders: ThreadSenders) void {
    const C = struct {
        extern "c" fn sigwait(set: *const std.c.sigset_t, sig: *i32) i32;
        extern "c" fn sigemptyset(set: *std.c.sigset_t) i32;
        extern "c" fn sigaddset(set: *std.c.sigset_t, sig: i32) i32;
    };
    var set: std.c.sigset_t = undefined;
    _ = C.sigemptyset(&set);
    _ = C.sigaddset(&set, 15);
    _ = C.sigaddset(&set, 2);

    var received: i32 = 0;
    _ = C.sigwait(&set, &received);
    _ = senders.sendToServer(.kill_session) catch {};
}

// ---------------------------------------------------------------------------
// ClientFdState — thread-safe client fd tracking for render output
// ---------------------------------------------------------------------------

const FdMutex = struct {
    inner: std.atomic.Mutex = .unlocked,

    fn lock(m: *FdMutex) void {
        while (!m.inner.tryLock()) {
            std.Thread.yield() catch {};
        }
    }

    fn unlock(m: *FdMutex) void {
        m.inner.unlock();
    }
};

/// One connected client's outbound side: a FIFO of framed (length-prefixed
/// JSON) messages drained by a dedicated writer thread. A slow or stuck client
/// only blocks its own writer thread; the server event loop just appends to the
/// queue and never blocks on the socket.
const ClientConn = struct {
    fd: i32,
    mutex: FdMutex = .{},
    queue: std.ArrayList([]u8) = .empty,
    /// Index of the next frame to write; kept so dequeue is O(1) instead of
    /// `orderedRemove(0)` on a large backpressured queue.
    queue_head: usize = 0,
    closed: bool = false,
    thread: std.Thread,
};

const ClientFdState = struct {
    allocator: std.mem.Allocator,
    map: std.AutoHashMap(u16, *ClientConn),
    mutex: FdMutex = .{},

    /// Maximum messages queued for one client before it is treated as stuck
    /// and disconnected — bounds memory for a client that stops reading.
    const max_queued: usize = 4096;

    fn init(allocator: std.mem.Allocator) ClientFdState {
        return .{ .allocator = allocator, .map = std.AutoHashMap(u16, *ClientConn).init(allocator) };
    }

    fn deinit(self: *ClientFdState) void {
        self.mutex.lock();
        var conns: std.ArrayList(*ClientConn) = .empty;
        var it = self.map.valueIterator();
        while (it.next()) |c| conns.append(self.allocator, c.*) catch {};
        self.map.clearRetainingCapacity();
        self.mutex.unlock();
        for (conns.items) |conn| destroyConn(self.allocator, conn);
        conns.deinit(self.allocator);
        self.map.deinit();
    }

    /// Signal the writer thread to drain and exit, join it, then free the
    /// connection. Called from the client's own route thread on disconnect, so
    /// joining (which may wait for one in-flight blocking write) never stalls
    /// the server event loop or other clients.
    fn destroyConn(allocator: std.mem.Allocator, conn: *ClientConn) void {
        conn.mutex.lock();
        conn.closed = true;
        conn.mutex.unlock();
        conn.thread.join();
        // Frames before `queue_head` were already written and freed by the
        // writer thread; only the still-pending tail is owned here.
        var i = conn.queue_head;
        while (i < conn.queue.items.len) : (i += 1) allocator.free(conn.queue.items[i]);
        conn.queue.deinit(allocator);
        allocator.destroy(conn);
    }

    fn writerLoop(self: *ClientFdState, conn: *ClientConn) void {
        const Cw = struct {
            extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
        };
        const Sleep = struct {
            extern "c" fn usleep(usec: u32) i32;
        };
        while (true) {
            conn.mutex.lock();
            if (conn.queue_head >= conn.queue.items.len) {
                const closed = conn.closed;
                if (conn.queue.items.len > 0) {
                    conn.queue.clearRetainingCapacity();
                    conn.queue_head = 0;
                }
                conn.mutex.unlock();
                if (closed) break;
                // Idle poll: this thread only ever waits for its own client.
                _ = Sleep.usleep(1000);
                continue;
            }
            const msg = conn.queue.items[conn.queue_head];
            conn.queue_head += 1;
            if (conn.queue_head == conn.queue.items.len) {
                conn.queue.clearRetainingCapacity();
                conn.queue_head = 0;
            } else if (conn.queue_head >= 64 and conn.queue_head * 2 >= conn.queue.items.len) {
                const remaining = conn.queue.items.len - conn.queue_head;
                std.mem.copyForwards([]u8, conn.queue.items[0..remaining], conn.queue.items[conn.queue_head..]);
                conn.queue.shrinkRetainingCapacity(remaining);
                conn.queue_head = 0;
            }
            conn.mutex.unlock();
            // Blocking write: only this client's writer thread waits here.
            var written: usize = 0;
            while (written < msg.len) {
                const n = Cw.write(conn.fd, msg.ptr + written, msg.len - written);
                if (n <= 0) break; // client gone — drop the rest of this frame
                written += @intCast(n);
            }
            self.allocator.free(msg);
        }
    }

    fn register(self: *ClientFdState, client_id: u16, fd: i32) void {
        const conn = self.allocator.create(ClientConn) catch return;
        conn.* = .{ .fd = fd, .thread = undefined };
        conn.thread = std.Thread.spawn(.{}, writerLoop, .{ self, conn }) catch {
            self.allocator.destroy(conn);
            return;
        };
        self.mutex.lock();
        defer self.mutex.unlock();
        self.map.put(client_id, conn) catch {};
    }

    fn unregister(self: *ClientFdState, client_id: u16) void {
        self.mutex.lock();
        const removed = self.map.fetchRemove(client_id);
        self.mutex.unlock();
        const conn = (removed orelse return).value;
        destroyConn(self.allocator, conn);
    }

    fn has(self: *ClientFdState, client_id: u16) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.map.contains(client_id);
    }

    fn count(self: *ClientFdState) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.map.count();
    }

    /// Return the raw fd for shutdown (used during server shutdown only).
    fn getFd(self: *ClientFdState, client_id: u16) ?i32 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const c = self.map.get(client_id) orelse return null;
        return c.fd;
    }

    /// Length-prefix + JSON-encode `msg` into one owned buffer.
    ///
    /// Render frames skip JSON entirely: their content is raw VTE bytes that
    /// would otherwise be scanned and control-escaped (`\x1b` -> `\u001b`) on
    /// every frame, both here and when the client parses it. They are sent as
    /// a binary frame instead — one allocation, one `@memcpy`, no escaping.
    fn frame(self: *ClientFdState, msg: ServerToClientMsg) ?[]u8 {
        if (msg == .render) return self.frameRender(msg.render);
        return self.frameJson(msg);
    }

    /// Serialize the JSON message straight into a buffer whose first 4 bytes
    /// are the length prefix: a single allocation and no intermediate JSON
    /// string (the old path allocated the JSON string, then allocated the
    /// frame and copied into it).
    fn frameJson(self: *ClientFdState, msg: ServerToClientMsg) ?[]u8 {
        const allocator = self.allocator;
        var list = std.ArrayList(u8).empty;
        list.appendNTimes(allocator, 0, 4) catch return null;
        var aw = std.Io.Writer.Allocating.fromArrayList(allocator, &list);
        std.json.Stringify.value(msg, .{}, &aw.writer) catch {
            aw.deinit();
            return null;
        };
        const owned = aw.toOwnedSlice() catch {
            aw.deinit();
            return null;
        };
        std.mem.writeInt(u32, owned[0..4], @intCast(owned.len), .little);
        return owned;
    }

    /// Build a binary render frame: `[u32 len][tag][u16 cols][u16 rows][bytes]`.
    fn frameRender(self: *ClientFdState, r: utils.ipc.server_to_client.RenderMsg) ?[]u8 {
        const allocator = self.allocator;
        const total = 4 + 1 + 2 + 2 + r.content.len;
        const buf = allocator.alloc(u8, total) catch return null;
        std.mem.writeInt(u32, buf[0..4], @intCast(total), .little);
        buf[4] = utils.ipc.framing.render_frame_tag;
        std.mem.writeInt(u16, buf[5..7], r.cols, .little);
        std.mem.writeInt(u16, buf[7..9], r.rows, .little);
        @memcpy(buf[9..], r.content);
        return buf;
    }

    /// Requires the map lock to be held. Append an owned framed buffer to one
    /// conn's queue, freeing it if the conn is closed/gone or too slow.
    fn enqueueToConnLocked(self: *ClientFdState, conn: *ClientConn, framed: []u8) void {
        conn.mutex.lock();
        defer conn.mutex.unlock();
        if (conn.closed) {
            self.allocator.free(framed);
            return;
        }
        if (conn.queue.items.len - conn.queue_head >= max_queued) {
            self.allocator.free(framed);
            // Too slow to keep up — disconnect it. The route thread observes
            // EOF and cleans up.
            const Csh = struct {
                extern "c" fn shutdown(fd: i32, how: i32) i32;
            };
            _ = Csh.shutdown(conn.fd, 2);
            return;
        }
        conn.queue.append(self.allocator, framed) catch self.allocator.free(framed);
    }

    /// Take ownership of a framed buffer and append it to `client_id`'s queue.
    /// Holds the map lock across the lookup + append so a concurrent
    /// `unregister` (which also needs the map lock) cannot free the conn out
    /// from under us.
    fn enqueueOwned(self: *ClientFdState, client_id: u16, framed: []u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const conn = self.map.get(client_id) orelse {
            self.allocator.free(framed);
            return;
        };
        self.enqueueToConnLocked(conn, framed);
    }

    /// Frame `msg` and enqueue one copy for `client_id` (no-op if gone).
    fn sendToOne(self: *ClientFdState, client_id: u16, msg: ServerToClientMsg) void {
        const framed = self.frame(msg) orelse return;
        self.enqueueOwned(client_id, framed);
    }

    /// Frame `msg` once, then enqueue it for every registered client.
    ///
    /// A single attached client takes the framed buffer directly (no copy);
    /// this is the common case for one terminal watching a session and saves
    /// one full-frame `dupe` per render.
    fn sendToAll(self: *ClientFdState, msg: ServerToClientMsg) void {
        const framed = self.frame(msg) orelse return;
        self.mutex.lock();
        defer self.mutex.unlock();
        var it = self.map.valueIterator();
        const first = it.next() orelse {
            self.allocator.free(framed);
            return;
        };
        if (it.next() == null) {
            self.enqueueToConnLocked(first.*, framed);
            return;
        }
        // Two or more clients: hand each a private copy.
        var all = self.map.valueIterator();
        while (all.next()) |connp| {
            const copy = self.allocator.dupe(u8, framed) catch continue;
            self.enqueueToConnLocked(connp.*, copy);
        }
        self.allocator.free(framed);
    }

    /// Append every registered client id to `out`.
    fn collectIds(self: *ClientFdState, out: *std.ArrayList(u16)) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var it = self.map.keyIterator();
        while (it.next()) |k| out.append(self.allocator, k.*) catch {};
    }

    fn writeToAllClients(self: *ClientFdState, content: []const u8, cols: u16, rows: u16) void {
        self.sendToAll(.{ .render = .{ .content = content, .cols = cols, .rows = rows } });
    }

    fn writeMsgToAllClients(self: *ClientFdState, msg: ServerToClientMsg) void {
        self.sendToAll(msg);
    }
};

const Bus = thread_bus.Bus;
const ServerInstruction = thread_bus.ServerInstruction;
const ThreadSenders = thread_bus.ThreadSenders;
const ScreenInstruction = thread_bus.ScreenInstruction;
const PtyInstruction = thread_bus.PtyInstruction;
const PluginInstruction = thread_bus.PluginInstruction;
const PtyWriteInstruction = thread_bus.PtyWriteInstruction;
const BackgroundJob = thread_bus.BackgroundJob;
const SessionState = session_module.SessionState;
const WorkerHandle = worker.WorkerHandle;

const ScreenChannel = thread_bus.Channel(ScreenInstruction);
const PtyChannel = thread_bus.Channel(PtyInstruction);
const PtyWriterChannel = thread_bus.Channel(PtyWriteInstruction);
const PluginChannel = thread_bus.Channel(PluginInstruction);
const ServerChannel = thread_bus.Channel(ServerInstruction);
const BackgroundJobChannel = thread_bus.Channel(BackgroundJob);

// ---------------------------------------------------------------------------
// AttachedClients — who is actually watching the session
// ---------------------------------------------------------------------------

/// Tracks the connected clients that are *attached to the UI* rather than just
/// talking to the socket.
///
/// Every accepted connection opens a route thread and gets registered in
/// `ClientFdState` — including the short-lived ones from `zeg action …`,
/// `zeg ls` and plugins. Those must not count as "somebody is watching" when
/// `quit_detach_when_shared` is enabled, otherwise a one-shot CLI command
/// running at the same time as a quit would turn the quit into a detach. A
/// client joins this set when it sends `first_client_connected`/`attach_client`
/// and leaves it when it detaches or disconnects.
///
/// Only `quit_detach_when_shared` consults this set today: the default quit path
/// ends the session unconditionally.
///
/// All access happens on the server event loop thread, so no lock is needed.
const AttachedClients = struct {
    ids: std.AutoHashMap(u16, void),

    fn init(allocator: std.mem.Allocator) AttachedClients {
        return .{ .ids = std.AutoHashMap(u16, void).init(allocator) };
    }

    fn deinit(self: *AttachedClients) void {
        self.ids.deinit();
    }

    fn add(self: *AttachedClients, client_id: u16) void {
        self.ids.put(client_id, {}) catch {};
    }

    fn remove(self: *AttachedClients, client_id: u16) void {
        _ = self.ids.remove(client_id);
    }

    fn count(self: *const AttachedClients) usize {
        return self.ids.count();
    }

    fn has(self: *const AttachedClients, client_id: u16) bool {
        return self.ids.contains(client_id);
    }
};

/// Decide what a client's quit request means.
///
/// This is the opt-in, protective behaviour used when the config sets
/// `quit_detach_when_shared true`: quitting only ends the session when the
/// requesting terminal is the last one attached. When other terminals are
/// watching, the requester detaches and the session (with its pane processes)
/// keeps running, so a stray quit in one window cannot destroy somebody else's
/// session. Requests from clients that are not attached at all
/// (`zeg action quit`, plugin-hosted actions) keep the old meaning and end the
/// session.
///
/// The default (config option `false`) skips this function entirely: a quit
/// always ends the session, however many terminals are attached. See
/// `quitDetachesFirst` and the `.client_quit` handler.
fn quitMeansDetach(requester_attached: bool, attached_count: usize) bool {
    return requester_attached and attached_count > 1;
}

/// Apply `quit_detach_when_shared` to `quitMeansDetach`.
///
/// `enabled == false` (the default) always returns false, i.e. `q` quits the
/// session outright instead of detaching the requester first. The detach
/// attempt is kept behind the config option so shared sessions can opt back in
/// without a code change.
fn quitDetachesFirst(enabled: bool, requester_attached: bool, attached_count: usize) bool {
    return enabled and quitMeansDetach(requester_attached, attached_count);
}

test "zeg server server AttachedClients 跟踪附加客户端" {
    var attached = AttachedClients.init(std.testing.allocator);
    defer attached.deinit();

    try std.testing.expectEqual(@as(usize, 0), attached.count());
    attached.add(1);
    attached.add(2);
    attached.add(2); // idempotent
    try std.testing.expectEqual(@as(usize, 2), attached.count());
    try std.testing.expect(attached.has(2));
    attached.remove(2);
    try std.testing.expectEqual(@as(usize, 1), attached.count());
    try std.testing.expect(!attached.has(2));
    attached.remove(99); // unknown id is a no-op
    try std.testing.expectEqual(@as(usize, 1), attached.count());
}

test "zeg server server quitMeansDetach 仅在还有其它终端时摘离" {
    // Sole terminal: quitting really quits (unchanged behaviour).
    try std.testing.expect(!quitMeansDetach(true, 1));
    try std.testing.expect(!quitMeansDetach(true, 0));
    // Somebody else is still watching: detach instead.
    try std.testing.expect(quitMeansDetach(true, 2));
    try std.testing.expect(quitMeansDetach(true, 5));
    // Not attached (CLI action / plugin): an explicit quit still ends the
    // session, however many terminals are attached.
    try std.testing.expect(!quitMeansDetach(false, 3));
}

test "zeg server server quitDetachesFirst 默认直接退出、开启后先尝试 detach" {
    // Default (config option off): q always quits, even when other terminals
    // are attached to the same session.
    try std.testing.expect(!quitDetachesFirst(false, true, 5));
    try std.testing.expect(!quitDetachesFirst(false, true, 2));
    try std.testing.expect(!quitDetachesFirst(false, false, 3));
    // Opt-in (`quit_detach_when_shared true`): the old detach-first rule.
    try std.testing.expect(quitDetachesFirst(true, true, 2));
    try std.testing.expect(!quitDetachesFirst(true, true, 1));
    try std.testing.expect(!quitDetachesFirst(true, false, 3));
}

// ---------------------------------------------------------------------------
// ServerConfig
// ---------------------------------------------------------------------------

pub const ServerConfig = struct {
    config_dir: ?[]const u8 = null,
    config_file: ?[]const u8 = null,
    data_dir: ?[]const u8 = null,
    /// `--clean`: ignore user configuration entirely and use the shipped
    /// defaults (mirrors zeg's `setup --clean`).
    clean: bool = false,
    /// Directory zeg was launched from (captured before daemonize() chdir's
    /// to `/`). Used as the default pane cwd when `default_cwd` is unset.
    initial_cwd: ?[]const u8 = null,
    /// Built-in layout preset name (`default`, `ide`, `quad`, ...), when
    /// `-l/--layout` selected one. Takes precedence over `layout_path`.
    layout_name: ?[]const u8 = null,
    /// Absolute path to the KDL layout for this new session's content area
    /// (`-l/--layout`). Null = built-in layout.
    layout_path: ?[]const u8 = null,
};

/// Resolve the config file path for runtime-config loading:
/// explicit `--config`, else `<config-dir>/config.kdl`, else the default
/// config directory. Returns owned memory or null when it cannot be resolved.
fn resolveConfigFilePath(allocator: std.mem.Allocator, server_config: ServerConfig) ?[]u8 {
    if (server_config.config_file) |f| return allocator.dupe(u8, f) catch null;
    if (server_config.config_dir) |d| {
        return std.fmt.allocPrint(allocator, "{s}/config.kdl", .{d}) catch null;
    }
    const cd = utils.home.findDefaultConfigDir(allocator) orelse return null;
    defer allocator.free(cd);
    return std.fmt.allocPrint(allocator, "{s}/config.kdl", .{cd}) catch null;
}

/// Read a whole file (POSIX I/O; Zig 0.17 removed the old std.fs helpers).
/// Returns owned memory or null on any error.
fn readFileAlloc(allocator: std.mem.Allocator, path: []const u8, max_bytes: usize) ?[]u8 {
    const Cio = struct {
        extern "c" fn open(path: [*:0]const u8, flags: i32, ...) i32;
        extern "c" fn read(fd: i32, buf: [*]u8, count: usize) isize;
        extern "c" fn lseek(fd: i32, offset: i64, whence: i32) i64;
        extern "c" fn close(fd: i32) i32;
    };
    const z_path = allocator.dupeSentinel(u8, path, 0) catch return null;
    defer allocator.free(z_path);
    const fd = Cio.open(z_path.ptr, 0, @as(u32, 0)); // O_RDONLY
    if (fd < 0) return null;
    defer _ = Cio.close(fd);
    const size = Cio.lseek(fd, 0, 2); // SEEK_END
    if (size < 0 or size > max_bytes) return null;
    _ = Cio.lseek(fd, 0, 0); // SEEK_SET
    const buf = allocator.alloc(u8, @intCast(size)) catch return null;
    errdefer allocator.free(buf);
    var total: usize = 0;
    while (total < buf.len) {
        const n = Cio.read(fd, buf.ptr + total, buf.len - total);
        if (n <= 0) return null;
        total += @as(usize, @intCast(n));
    }
    return buf;
}

// ---------------------------------------------------------------------------
// Server
// ---------------------------------------------------------------------------

pub const Server = struct {
    allocator: std.mem.Allocator,
    running: bool,
    socket_path: []const u8,
    config: ServerConfig,

    /// Values parsed from the config file that the runtime actually applies
    /// (default shell/cwd, pane frames, initial mode, theme, plugin aliases).
    runtime: utils.input.config.RuntimeConfig,

    screen_ch: *ScreenChannel,
    pty_ch: *PtyChannel,
    pty_writer_ch: *PtyWriterChannel,
    plugin_ch: *PluginChannel,
    server_ch: *ServerChannel,
    background_jobs_ch: *BackgroundJobChannel,

    senders: ThreadSenders,
    session: SessionState,
    os_api: os_input_output.ServerOsApi,

    // Running worker handles (populated by start())
    screen_handle: ?WorkerHandle,
    pty_handle: ?WorkerHandle,
    pty_writer_handle: ?WorkerHandle,
    plugin_handle: ?WorkerHandle,
    background_jobs_handle: ?std.Thread,

    // IPC listener handle
    listener_handle: ?std.Thread,

    // Signal monitor thread handle
    sigterm_monitor: ?std.Thread,

    // Client fd tracking for render output
    client_fd_state: ClientFdState,

    /// Connected clients that are attached to the UI (see `AttachedClients`).
    /// Used to decide whether a quit request ends the session or just detaches.
    attached_clients: AttachedClients,

    // Keybind configuration for route threads
    keybinds: utils.input.keybinds.Keybinds,

    // Web server (TCP/WebSocket listener for remote clients)
    web_server: web_mod.WebServer,
    /// Per-session web auth token (owned). Loaded/generated on first web
    /// server start; required by the WebSocket handshake.
    web_token: ?[]u8 = null,

    // Whether the session is shared with web clients
    is_sharing: bool,

    // Pipe infrastructure: maps pipe_name → client_id for CLI pipes
    pipe_map: std.StringHashMap(u16),

    // Pipe handler thread handle
    pipe_handle: ?std.Thread,

    // Owned socket directory string (freed in shutdown)
    socket_dir: ?[]const u8 = null,

    // Background jobs bus (freed after thread join in shutdown)
    background_jobs_bus: ?*Bus(BackgroundJob) = null,

    // Multi-session tracking
    sessions: std.StringHashMap(usize),
    current_session_id: usize,
    next_session_id: usize,

    // Atomically-incremented client ID counter for WebSocket clients
    next_ws_client_id: std.atomic.Value(u16) = std.atomic.Value(u16).init(1000),

    // Number of currently-running per-client route threads (both IPC and Web).
    // Detached threads keep pointers into this Server (channels, fd state), so
    // shutdown() waits for this to reach zero before the channels are freed.
    active_route_threads: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    pub fn init(allocator: std.mem.Allocator, socket_path: []const u8) !Server {
        return try initWithLayout(allocator, socket_path, .{});
    }

    pub fn initWithLayout(allocator: std.mem.Allocator, socket_path: []const u8, server_config: ServerConfig) !Server {
        const sc = try allocator.create(ScreenChannel);
        sc.* = ScreenChannel.init(allocator);
        const pc = try allocator.create(PtyChannel);
        pc.* = PtyChannel.init(allocator);
        const pwc = try allocator.create(PtyWriterChannel);
        pwc.* = PtyWriterChannel.init(allocator);
        const plc = try allocator.create(PluginChannel);
        plc.* = PluginChannel.init(allocator);
        const svc = try allocator.create(ServerChannel);
        svc.* = ServerChannel.init(allocator);
        const bjc = try allocator.create(BackgroundJobChannel);
        bjc.* = BackgroundJobChannel.init(allocator);

        const shared_mode = try allocator.create(std.atomic.Value(u8));
        shared_mode.* = std.atomic.Value(u8).init(@backingInt(utils.data.InputMode.normal));

        const senders = ThreadSenders{
            .to_screen = thread_bus.SenderWithContext(ScreenInstruction).init(sc),
            .to_pty = thread_bus.SenderWithContext(PtyInstruction).init(pc),
            .to_plugin = thread_bus.SenderWithContext(PluginInstruction).init(plc),
            .to_server = thread_bus.SenderWithContext(ServerInstruction).init(svc),
            .to_pty_writer = thread_bus.SenderWithContext(PtyWriteInstruction).init(pwc),
            .to_background_jobs = thread_bus.SenderWithContext(BackgroundJob).init(bjc),
            .shared_mode = shared_mode,
        };

        // Runtime config (options/themes/plugin aliases). `--clean` always uses
        // the built-in defaults; otherwise the same file the keybinds loader
        // uses, best-effort.
        var runtime_cfg = blk: {
            if (server_config.clean) break :blk utils.input.config.RuntimeConfig.init(allocator);
            const cfg_path = resolveConfigFilePath(allocator, server_config) orelse
                break :blk utils.input.config.RuntimeConfig.init(allocator);
            defer allocator.free(cfg_path);
            const content = readFileAlloc(allocator, cfg_path, 1024 * 1024) orelse
                break :blk utils.input.config.RuntimeConfig.init(allocator);
            defer allocator.free(content);
            break :blk utils.input.config.loadRuntimeConfig(allocator, content);
        };
        errdefer runtime_cfg.deinit();

        // Fall back to the launch directory (the daemon chdir'd to `/`) so new
        // panes do not start in the root directory.
        if (runtime_cfg.default_cwd == null) {
            if (server_config.initial_cwd) |c| {
                runtime_cfg.default_cwd = allocator.dupe(u8, c) catch null;
            }
        }

        // Reuse the theme chosen from the Ctrl+y picker on the previous run
        // when the config file does not specify one itself.
        if (runtime_cfg.theme_name == null) {
            if (utils.input.config.readThemeState(allocator)) |name| {
                runtime_cfg.theme_name = name;
            }
        }

        return Server{
            .allocator = allocator,
            .running = false,
            .socket_path = try allocator.dupe(u8, socket_path),
            .config = server_config,
            .runtime = runtime_cfg,
            .screen_ch = sc,
            .pty_ch = pc,
            .pty_writer_ch = pwc,
            .plugin_ch = plc,
            .server_ch = svc,
            .background_jobs_ch = bjc,
            .senders = senders,
            .session = SessionState.init(allocator, 1),
            .os_api = os_input_output.ServerOsApi.init(allocator),
            .client_fd_state = ClientFdState.init(allocator),
            .attached_clients = AttachedClients.init(allocator),
            .keybinds = blk: {
                var kb = utils.input.keybinds.Keybinds.init(allocator);
                kb.populateDefaults(allocator);
                // Merge config file keybinds on top of defaults.
                // Priority: explicit --config / --config-dir → zeg defaults → auto-create.
                if (server_config.clean) {
                    // `--clean`: no user configuration at all — only the shipped
                    // defaults (what `Config::from_default_assets()` does in the
                    // Rust original).
                    _ = utils.input.config.mergeKeybindsFromString(allocator, &kb, utils.setup.DEFAULT_CONFIG_CONTENT) catch {};
                } else if (server_config.config_file) |cfg_path| {
                    _ = utils.input.config.mergeKeybindsFromFile(allocator, &kb, cfg_path) catch {};
                } else if (server_config.config_dir) |dir| {
                    // User-specified config dir (borrowed from argv, no free needed)
                    const zeg_path = std.fmt.allocPrint(allocator, "{s}/config.kdl", .{dir}) catch null;
                    if (zeg_path) |zp| {
                        defer allocator.free(zp);
                        _ = utils.input.config.mergeKeybindsFromFile(allocator, &kb, zp) catch {};
                    }
                } else {
                    // Default config dir (allocated by findDefaultConfigDir)
                    if (utils.home.findDefaultConfigDir(allocator)) |cfg_dir| {
                        defer allocator.free(cfg_dir);
                        const zeg_path = std.fmt.allocPrint(allocator, "{s}/config.kdl", .{cfg_dir}) catch null;
                        if (zeg_path) |zp| {
                            defer allocator.free(zp);
                            // The default config path is auto-created by zeg:
                            // drop the old auto-generated `Ctrl d` / `Ctrl e` /
                            // `Ctrl x` Detach bindings so they cannot shadow the
                            // current defaults (Ctrl+d reaches the pane, Ctrl+x
                            // reaches editors, detach is Ctrl+q twice).
                            if (utils.input.config.mergeKeybindsFromFileWithOptions(allocator, &kb, zp, .{
                                .drop_legacy_detach_bindings = true,
                            })) {
                                // loaded from zeg config — skip embedded fallback.
                                // Upgraded installs may still carry the legacy
                                // `Ctrl d`/`Ctrl e`/`Ctrl x` Detach lines:
                                // rewrite the file so it stops advertising
                                // them (those keys reach the pane).
                                _ = utils.setup.migrateLegacyDetachBindings(allocator, zp);
                            } else |err| {
                                // Only a genuinely missing file is bootstrapped:
                                // an existing config that cannot be read (EACCES,
                                // >1 MiB) must never be replaced by the default
                                // template. `ensureDefaultConfig` also refuses to
                                // overwrite, so a file created concurrently by
                                // another process survives.
                                if (err == error.FileNotFound) {
                                    _ = utils.setup.ensureDefaultConfig(allocator, zp);
                                }
                                // Load embedded default config directly
                                _ = utils.input.config.mergeKeybindsFromString(allocator, &kb, utils.setup.DEFAULT_CONFIG_CONTENT) catch {};
                            }
                        }
                    }
                }
                break :blk kb;
            },
            .screen_handle = null,
            .pty_handle = null,
            .plugin_handle = null,
            .pty_writer_handle = null,
            .background_jobs_handle = null,
            .listener_handle = null,
            .sigterm_monitor = null,
            .web_server = web_mod.WebServer.init(allocator, 8080),
            .web_token = null,
            .is_sharing = false,
            .pipe_map = std.StringHashMap(u16).init(allocator),
            .pipe_handle = null,
            .socket_dir = null,
            .background_jobs_bus = null,
            .sessions = std.StringHashMap(usize).init(allocator),
            .current_session_id = 1,
            .next_session_id = 2,
        };
    }

    pub fn deinit(self: *Server) void {
        // Safety net: if we are torn down before/without a graceful shutdown
        // (e.g. start() failed after spawning some workers), stop and join the
        // worker threads before their channels are destroyed below. A worker
        // still blocked in recv() on a destroyed mutex would abort the process.
        self.stopAndJoinWorkers();
        self.web_server.deinit();
        if (self.web_token) |t| self.allocator.free(t);
        self.web_token = null;
        self.runtime.deinit();
        self.pipe_map.deinit();
        self.screen_ch.deinit();
        self.allocator.destroy(self.screen_ch);
        self.pty_ch.deinit();
        self.allocator.destroy(self.pty_ch);
        self.pty_writer_ch.deinit();
        self.allocator.destroy(self.pty_writer_ch);
        self.plugin_ch.deinit();
        self.allocator.destroy(self.plugin_ch);
        // The server event loop has stopped; any message still queued owns its
        // payloads and nobody else will free them. `close()` keeps already
        // queued items receivable and makes `receive()` return null at the end.
        self.server_ch.close();
        while (self.server_ch.receive()) |instr| {
            thread_bus.freeServerInstruction(self.allocator, instr);
        }
        self.server_ch.deinit();
        self.allocator.destroy(self.server_ch);
        self.background_jobs_ch.deinit();
        self.allocator.destroy(self.background_jobs_ch);
        self.session.deinit();
        self.client_fd_state.deinit();
        self.attached_clients.deinit();
        self.keybinds.deinit();
        self.allocator.free(self.socket_path);
        // Free session name→ID mappings
        {
            var it = self.sessions.keyIterator();
            while (it.next()) |k| self.allocator.free(k.*);
        }
        self.sessions.deinit();
        if (self.senders.shared_mode) |sm| self.allocator.destroy(sm);
    }

    // -----------------------------------------------------------------------
    // Start — spawn all worker threads
    // -----------------------------------------------------------------------

    /// Extract `<name>` from `<socket_dir>/<name>.sock` (shared by token file,
    /// web server config and the plugin-driven `start_web_server` response).
    fn sessionNameFromSocket(socket_path: []const u8) []const u8 {
        const base = std.fs.path.basename(socket_path);
        return if (std.mem.endsWith(u8, base, ".sock"))
            base[0 .. base.len - ".sock".len]
        else
            base;
    }

    /// Ensure the per-session web auth token exists (generated on first use).
    /// The token is stored at
    /// `$HOME/.local/share/zeg/remote_tokens/<session>.json` (mode 0600).
    fn ensureWebToken(self: *Server) ?[]const u8 {
        if (self.web_token) |t| return t;
        self.web_token = web_mod.loadOrCreateToken(self.allocator, sessionNameFromSocket(self.socket_path));
        return self.web_token;
    }

    /// Reply to a plugin's `query_web_server_status` with a `web_server_status`
    /// event. This is strictly read-only: it reports whether this session's
    /// listener is up and never starts one (starting web access requires an
    /// explicit user action, e.g. `zeg web --serve`).
    fn sendWebServerStatusToPlugin(self: *Server, plugin_id: u32) void {
        // The plugin thread frees `bytes` with the shared (server) allocator,
        // so encode with the same allocator here.
        const allocator = self.allocator;
        const online = self.web_server.isRunning();
        var base_url_buf: [96]u8 = undefined;
        var ip_buf: [128]u8 = undefined;
        const base_url: ?[]const u8 = if (online)
            std.fmt.bufPrint(&base_url_buf, "http://{s}:{d}", .{
                self.web_server.boundIp(&ip_buf) orelse "127.0.0.1",
                self.web_server.boundPort(),
            }) catch null
        else
            null;

        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        var w = utils.plugin_api.pb.encode.Writer{ .buf = &buf, .allocator = allocator };
        utils.plugin_api.pb.codec.encodeEvent(&w, .{ .web_server_status = .{
            .web_server_status_indication = if (online) .online else .offline,
            .payload = base_url,
        } }) catch return;

        const owned = allocator.dupe(u8, buf.items) catch return;
        _ = self.senders.sendToPlugin(.{ .update = .{
            .plugin_id = plugin_id,
            .bytes = owned,
            .should_free = true,
        } }) catch allocator.free(owned);
    }

    /// Spawn all worker threads, the IPC listener, and then enter the
    /// server event loop.  Blocks until the server is shut down.
    pub fn start(self: *Server) !void {
        self.running = true;
        errdefer self.running = false;

        // Export the session name so panes (and CLI commands run inside a
        // pane shell, e.g. `zeg web --status`) can target the current session
        // without an explicit --session flag.
        utils.envs.setSessionName(sessionNameFromSocket(self.socket_path));
        // If any step below fails after some workers were spawned (e.g. the
        // IPC listener refuses an insecure socket directory), join them before
        // the error propagates to main(), where deinit() destroys the channels
        // they are reading from.
        errdefer self.stopAndJoinWorkers();

        // Block SIGTERM/SIGINT before spawning any threads so the blocked
        // mask propagates to all threads via inheritance.
        blockSignals();

        // New session started with `-l/--layout`: resolve the built-in preset
        // or read the KDL file here and hand it to the screen thread, which
        // builds the content area from it. File paths are already absolute
        // (resolved by main.zig before spawn).
        const initial_layout: ?[]u8 = blk: {
            if (self.config.layout_name) |name| {
                const preset = utils.layout_presets.find(name) orelse {
                    utils.logging.log(.warn, "server", "unknown layout preset '{s}'; using the built-in layout", .{name});
                    break :blk null;
                };
                break :blk self.allocator.dupe(u8, preset.kdl) catch null;
            }
            if (self.config.layout_path) |path| {
                const kdl = readFileAlloc(self.allocator, path, 1024 * 1024);
                if (kdl == null) {
                    utils.logging.log(.warn, "server", "could not read layout '{s}'; using the built-in layout", .{path});
                }
                break :blk kdl;
            }
            break :blk null;
        };
        errdefer if (initial_layout) |k| self.allocator.free(k);

        // Screen thread
        const ScreenCtx = struct {
            allocator: std.mem.Allocator,
            socket_path: []const u8,
            runtime: *const utils.input.config.RuntimeConfig,
            layout_kdl: ?[]const u8,
        };
        self.screen_handle = try worker.spawn(ScreenInstruction, self.screenBus(), ScreenCtx{
            .allocator = self.allocator,
            .socket_path = self.socket_path,
            .runtime = &self.runtime,
            .layout_kdl = initial_layout,
        }, struct {
            fn loop(b: Bus(ScreenInstruction), ctx: ScreenCtx) void {
                // Derive the session name from the socket path
                // (/tmp/zeg/<name>.sock → <name>) so serialized session data
                // lands under the same name used by list-sessions/da/
                // delete-session. Falls back to null for non-standard sockets.
                const base = std.fs.path.basename(ctx.socket_path);
                const name: ?[]const u8 = if (std.mem.endsWith(u8, base, ".sock"))
                    base[0 .. base.len - ".sock".len]
                else
                    null;
                var st = screen_mod.ScreenThread.init(ctx.allocator, b, name);
                if (ctx.layout_kdl) |kdl| {
                    st.setInitialLayout(kdl);
                    ctx.allocator.free(kdl);
                }
                st.applyRuntimeConfig(ctx.runtime);
                st.run();
                st.deinit();
            }
        }.loop);

        // PTY thread
        const PtyCtx = struct {
            allocator: std.mem.Allocator,
            shell: ?[]const u8,
            cwd: ?[]const u8,
        };
        self.pty_handle = try worker.spawn(PtyInstruction, self.ptyBus(), PtyCtx{
            .allocator = self.allocator,
            .shell = self.runtime.default_shell,
            .cwd = self.runtime.default_cwd,
        }, struct {
            fn loop(b: Bus(PtyInstruction), ctx: PtyCtx) void {
                var pt = pty_mod.PtyThread.init(ctx.allocator, b);
                pt.setDefaults(ctx.shell, ctx.cwd);
                pt.run();
                pt.deinit();
            }
        }.loop);

        // PTY writer thread
        self.pty_writer_handle = try worker.spawn(PtyWriteInstruction, self.ptyWriterBus(), self.allocator, struct {
            fn loop(b: Bus(PtyWriteInstruction), allocator: std.mem.Allocator) void {
                var pw = pty_writer_mod.PtyWriterThread.init(allocator, b);
                pw.run();
                pw.deinit();
            }
        }.loop);

        // Plugin thread
        self.plugin_handle = try worker.spawn(PluginInstruction, self.pluginBus(), self.allocator, struct {
            fn loop(b: Bus(PluginInstruction), allocator: std.mem.Allocator) void {
                var pl = plugins_mod.PluginThread.init(allocator, b);
                pl.run();
                pl.deinit();
            }
        }.loop);

        // Background jobs thread — async task forwarding
        {
            self.background_jobs_bus = try self.allocator.create(Bus(BackgroundJob));
            self.background_jobs_bus.?.* = self.backgroundJobsBus();
            const bg_allocator = self.allocator;
            self.background_jobs_handle = try std.Thread.spawn(.{}, struct {
                fn loop(allocator: std.mem.Allocator, b: *Bus(BackgroundJob)) void {
                    background_jobs_mod.backgroundJobsMain(allocator, b);
                }
            }.loop, .{ bg_allocator, self.background_jobs_bus.? });
        }

        // Spawn the sigwait watcher thread
        const sig_senders = self.senders.clone();
        self.sigterm_monitor = try std.Thread.spawn(.{}, sigtermWatcherThread, .{sig_senders});

        // Create IPC listener before spawning the listener thread
        var ipc_listener = try ipc_mod.IpcListener.init(self.allocator, self.socket_path);
        errdefer ipc_listener.deinit();

        // IPC listener thread — accepts client connections and spawns route threads
        const senders = self.senders.clone();
        const fd_state = &self.client_fd_state;
        const keybinds = &self.keybinds;
        self.listener_handle = try std.Thread.spawn(.{}, serveClients, .{
            self.allocator,
            &ipc_listener,
            senders,
            fd_state,
            keybinds,
            &self.active_route_threads,
        });

        // No web token is created here on purpose: a session has **no** web
        // channel until the user enables it (`zeg web --session <name> --up`),
        // which writes `remote_tokens/<session>.json`. The gateway
        // (`zeg web --serve`) only accepts sessions whose token file exists,
        // so a fresh session is not reachable from a browser at all.

        // Pipe handler thread — FIFO CLI/keybind pipes
        {
            const socket_dir = std.fs.path.dirname(self.socket_path) orelse "/tmp";
            self.socket_dir = try self.allocator.dupe(u8, socket_dir);
            const pipe_senders = self.senders.clone();
            self.pipe_handle = try std.Thread.spawn(.{}, pipe_handler.run, .{
                self.allocator,
                self.socket_dir.?,
                pipe_senders.to_server.?,
            });
        }

        // Server event loop
        var srv_bus = self.serverBus();
        while (self.running) {
            const instr = srv_bus.recv() orelse break;
            self.handleInstruction(instr) catch {};
        }

        // Shut down: close the IPC socket (unblocks accept()), then join
        // all threads.
        ipc_listener.deinit();
        self.shutdown();
    }

    /// Send exit to all threads and wait for them to finish.
    fn shutdown(self: *Server) void {
        // Detach the signal watcher thread — it may still be blocked on
        // sigwait() if shutdown was triggered via IPC rather than a signal.
        // Once detached, the OS reclaims its resources when the process exits
        // or when the thread eventually returns (on signal delivery).
        if (self.sigterm_monitor) |thread| {
            thread.detach();
            self.sigterm_monitor = null;
        }

        // Stop the web server — closes the listen fd so accept() unblocks
        self.web_server.stop();

        // Join the IPC listener thread
        if (self.listener_handle) |handle| {
            handle.join();
            self.listener_handle = null;
        }

        // The IPC listener is gone, so no new route threads can appear.
        // Ask existing ones to finish and wait (bounded) for them before the
        // channels they hold pointers to are destroyed in deinit().
        self.unblockRouteThreads();
        self.waitForRouteThreads();

        // Signal pipe handler to stop FIRST (while server event loop is still
        // running, so zchan sends won't block).
        pipe_handler.requestStop();
        if (self.pipe_handle) |handle| {
            handle.join();
            self.pipe_handle = null;
        }
        if (self.socket_dir) |dir| {
            self.allocator.free(dir);
            self.socket_dir = null;
        }

        // Persist the current layout + content before the screen thread stops,
        // so a session killed via `zeg ka`/`kill-session` (or a signal) can
        // still be resurrected with its latest state. The screen channel is
        // ordered, so this save is processed before `.exit`.
        _ = self.senders.sendToScreen(.{ .serialize_layout_for_resurrection = {} }) catch {};

        // Signal every worker to stop and join it before returning: deinit()
        // destroys the channels they read from, so a worker still blocked in
        // recv() on a destroyed mutex would abort the process.
        self.stopAndJoinWorkers();
    }

    /// Ask every worker thread to stop, then join it. Idempotent: handles are
    /// nulled after joining, so a second call only re-sends `.exit` (harmless;
    /// channels are unbounded and may simply hold the message until deinit).
    fn stopAndJoinWorkers(self: *Server) void {
        _ = self.senders.sendToScreen(.exit) catch {};
        _ = self.senders.sendToPty(.exit) catch {};
        _ = self.senders.sendToPtyWriter(.exit) catch {};
        _ = self.senders.sendToPlugin(.{ .exit = {} }) catch {};
        _ = self.senders.sendToBackgroundJobs(.exit) catch {};

        if (self.screen_handle) |h| {
            h.join();
            self.screen_handle = null;
        }
        if (self.pty_handle) |h| {
            h.join();
            self.pty_handle = null;
        }
        if (self.pty_writer_handle) |h| {
            h.join();
            self.pty_writer_handle = null;
        }
        if (self.plugin_handle) |h| {
            h.join();
            self.plugin_handle = null;
        }
        if (self.background_jobs_handle) |h| {
            h.join();
            self.background_jobs_handle = null;
        }
        if (self.background_jobs_bus) |bus| {
            self.allocator.destroy(bus);
            self.background_jobs_bus = null;
        }
    }

    /// Shut down every registered client fd so its route thread's blocking
    /// read returns (sockets deliver EOF once the local end is shut down).
    /// Called during shutdown, after the accept loop has stopped.
    fn unblockRouteThreads(self: *Server) void {
        const Csh = struct {
            extern "c" fn shutdown(fd: i32, how: i32) i32;
        };
        const SHUT_RDWR: i32 = 2; // value is 2 on both macOS/BSD and Linux
        self.client_fd_state.mutex.lock();
        defer self.client_fd_state.mutex.unlock();
        var it = self.client_fd_state.map.valueIterator();
        while (it.next()) |conn| {
            _ = Csh.shutdown(conn.*.fd, SHUT_RDWR);
        }
    }

    /// Wait for detached route threads to exit, up to a bounded timeout so a
    /// misbehaving client can never hang server shutdown.
    fn waitForRouteThreads(self: *Server) void {
        const Sleep = struct {
            extern "c" fn usleep(usec: u32) i32;
        };
        var waited_ms: usize = 0;
        while (self.active_route_threads.load(.acquire) > 0 and waited_ms < 2000) : (waited_ms += 10) {
            _ = Sleep.usleep(10_000);
        }
    }

    // -----------------------------------------------------------------------
    // Bus helpers
    // -----------------------------------------------------------------------

    pub fn screenBus(self: *Server) Bus(ScreenInstruction) {
        return Bus(ScreenInstruction).init(self.screen_ch, self.senders.clone());
    }

    pub fn ptyBus(self: *Server) Bus(PtyInstruction) {
        return Bus(PtyInstruction).init(self.pty_ch, self.senders.clone());
    }

    pub fn ptyWriterBus(self: *Server) Bus(PtyWriteInstruction) {
        return Bus(PtyWriteInstruction).init(self.pty_writer_ch, self.senders.clone());
    }

    pub fn pluginBus(self: *Server) Bus(PluginInstruction) {
        return Bus(PluginInstruction).init(self.plugin_ch, self.senders.clone());
    }

    pub fn serverBus(self: *Server) Bus(ServerInstruction) {
        return Bus(ServerInstruction).init(self.server_ch, self.senders.clone());
    }

    pub fn backgroundJobsBus(self: *Server) Bus(BackgroundJob) {
        return Bus(BackgroundJob).init(self.background_jobs_ch, self.senders.clone());
    }

    // -----------------------------------------------------------------------
    // IPC listener — accept loop
    // -----------------------------------------------------------------------

    /// Accept client connections and spawn a route thread for each.
    /// Runs in a dedicated listener thread.
    fn serveClients(allocator: std.mem.Allocator, listener: *ipc_mod.IpcListener, senders: ThreadSenders, fd_state: *ClientFdState, keybinds: *const utils.input.keybinds.Keybinds, active_route_threads: *std.atomic.Value(u32)) void {
        var next_id: u16 = 1;
        while (true) {
            const conn = listener.acceptConnection() catch |err| {
                if (err == error.AcceptFailed) return;
                continue;
            };

            const client_id = next_id;
            next_id +%= 1;

            // Register client fd for render output
            fd_state.register(client_id, conn.fd);

            const ThreadData = struct {
                allocator: std.mem.Allocator,
                senders: ThreadSenders,
                fd: i32,
                client_id: u16,
                fd_state: *ClientFdState,
                keybinds: *const utils.input.keybinds.Keybinds,
                active_route_threads: *std.atomic.Value(u32),
            };

            const td = allocator.create(ThreadData) catch {
                const C2 = struct {
                    extern "c" fn close(fd: i32) i32;
                };
                _ = C2.close(conn.fd);
                continue;
            };
            td.* = .{
                .allocator = allocator,
                .senders = senders.clone(),
                .fd = conn.fd,
                .client_id = client_id,
                .fd_state = fd_state,
                .keybinds = keybinds,
                .active_route_threads = active_route_threads,
            };

            _ = active_route_threads.fetchAdd(1, .monotonic);
            const client_thread = std.Thread.spawn(.{}, struct {
                fn run(data: *ThreadData) void {
                    const C2 = struct {
                        extern "c" fn close(fd: i32) i32;
                    };
                    defer {
                        data.senders.sendToServer(.{ .client_exit = .{ .client_id = data.client_id } }) catch {};
                        data.fd_state.unregister(data.client_id);
                        _ = C2.close(data.fd);
                        _ = data.active_route_threads.fetchSub(1, .acq_rel);
                        data.allocator.destroy(data);
                    }
                    route_mod.routeThreadMain(data.allocator, data.senders, data.fd, data.client_id, data.keybinds) catch {};
                }
            }.run, .{td}) catch {
                _ = active_route_threads.fetchSub(1, .acq_rel);
                fd_state.unregister(client_id);
                const C2 = struct {
                    extern "c" fn close(fd: i32) i32;
                };
                _ = C2.close(conn.fd);
                allocator.destroy(td);
                continue;
            };
            // Detach immediately: the thread is self-contained (it owns `td`
            // and its fd). Without detach the finished thread's stack and
            // pthread metadata are never reclaimed, leaking per connection.
            client_thread.detach();
        }
    }

    /// Start a WebSocket client: create socket pair, spawn route thread,
    /// register with client_fd_state for render output.
    /// Called by the web server's WS handler via WebClientStarter.
    fn startWebClient(self: *Server) !web_mod.WebClientHandle {
        const Cs = struct {
            extern "c" fn socketpair(domain: i32, type_: i32, protocol: i32, sv: *[2]i32) i32;
        };
        const Cc = struct {
            extern "c" fn close(fd: i32) i32;
        };

        // Create a Unix socket pair for bidirectional communication
        var sv: [2]i32 = undefined;
        if (Cs.socketpair(1, 1, 0, &sv) < 0) return error.SocketPairFailed;
        errdefer {
            _ = Cc.close(sv[0]);
            _ = Cc.close(sv[1]);
        }
        // Keep the pair out of PTY children (pane shells inherit every
        // non-CLOEXEC fd; leaking the route side would confuse them and keep
        // the session's fds alive after a crash).
        {
            const Cf = struct {
                extern "c" fn fcntl(fd: i32, cmd: i32, ...) i32;
            };
            const F_SETFD: i32 = 2;
            const FD_CLOEXEC: i32 = 1;
            _ = Cf.fcntl(sv[0], F_SETFD, FD_CLOEXEC);
            _ = Cf.fcntl(sv[1], F_SETFD, FD_CLOEXEC);
        }

        const client_id = self.next_ws_client_id.fetchAdd(1, .monotonic);

        // Register route side with client_fd_state for render output
        self.client_fd_state.register(client_id, sv[0]);
        errdefer self.client_fd_state.unregister(client_id);

        // Spawn route thread on sv[0]
        const ThreadData = struct {
            allocator: std.mem.Allocator,
            senders: ThreadSenders,
            fd: i32,
            client_id: u16,
            keybinds: *const utils.input.keybinds.Keybinds,
            fd_state: *ClientFdState,
            active_route_threads: *std.atomic.Value(u32),
        };

        const td = self.allocator.create(ThreadData) catch |err| {
            self.client_fd_state.unregister(client_id);
            _ = Cc.close(sv[0]);
            _ = Cc.close(sv[1]);
            return err;
        };
        td.* = .{
            .allocator = self.allocator,
            .senders = self.senders.clone(),
            .fd = sv[0],
            .client_id = client_id,
            .keybinds = &self.keybinds,
            .fd_state = &self.client_fd_state,
            .active_route_threads = &self.active_route_threads,
        };

        _ = self.active_route_threads.fetchAdd(1, .monotonic);
        const web_thread = std.Thread.spawn(.{}, struct {
            fn run(data: *ThreadData) void {
                defer {
                    data.fd_state.unregister(data.client_id);
                    const Cc2 = struct {
                        extern "c" fn close(fd: i32) i32;
                    };
                    _ = Cc2.close(data.fd);
                    _ = data.active_route_threads.fetchSub(1, .acq_rel);
                    data.allocator.destroy(data);
                }
                route_mod.routeThreadMain(data.allocator, data.senders, data.fd, data.client_id, data.keybinds) catch {};
            }
        }.run, .{td}) catch |err| {
            _ = self.active_route_threads.fetchSub(1, .acq_rel);
            self.client_fd_state.unregister(client_id);
            _ = Cc.close(sv[0]);
            _ = Cc.close(sv[1]);
            self.allocator.destroy(td);
            return err;
        };
        // Self-contained thread — detach so its resources are reclaimed on exit.
        web_thread.detach();

        return web_mod.WebClientHandle{ .client_id = client_id, .route_fd = sv[1] };
    }

    /// Send exit(web_clients_forbidden) to all web clients (client_id >= 1000).
    /// The route thread forwards this to the WS forwardLoop which sends it as
    /// a WS frame, then the web client disconnects.
    fn sendWebClientsForbidden(self: *Server) void {
        const msg = ServerToClientMsg{ .exit = .{ .exit_reason = .web_clients_forbidden } };
        // Snapshot the client ids first, then enqueue to each web client.
        var ids: std.ArrayList(u16) = .empty;
        self.client_fd_state.collectIds(&ids);
        defer ids.deinit(self.allocator);
        for (ids.items) |id| {
            if (id >= 1000) self.client_fd_state.sendToOne(id, msg);
        }
    }

    // -----------------------------------------------------------------------
    // Session / client lifecycle
    // -----------------------------------------------------------------------

    /// End the whole session: tell every client to restore its terminal and
    /// leave, then stop the server event loop (which reaps the panes).
    ///
    /// The `.exit` broadcast matters: without it clients stay in alt-screen
    /// mode until they notice the closed socket, which may never happen.
    fn killSession(self: *Server) void {
        self.client_fd_state.writeMsgToAllClients(.{ .exit = .{ .exit_reason = .normal } });
        self.running = false;
    }

    /// Detach one client and keep the session (and its panes) running.
    ///
    /// Sends `exit(force_detached)` so the client prints the detach notice and
    /// returns to the shell, drops it from the session/attached set, and lets
    /// the screen re-fit the shared size to the remaining clients.
    fn detachClient(self: *Server, client_id: u16, reason: []const u8) void {
        utils.logging.log(.info, "server", "detaching client {d} ({s}); server stays alive", .{ client_id, reason });
        self.client_fd_state.sendToOne(client_id, .{ .exit = .{ .exit_reason = .force_detached } });
        self.session.removeClient(client_id);
        self.attached_clients.remove(client_id);
        // The client's route thread unregisters its fd on disconnect.
        _ = self.senders.sendToScreen(.{ .remove_client = .{ .client_id = client_id } }) catch {};
    }

    // -----------------------------------------------------------------------
    // ServerInstruction event loop
    // -----------------------------------------------------------------------

    fn handleInstruction(self: *Server, instr: ServerInstruction) !void {
        switch (instr) {
            .clear_mouse_help_text => |client_id| {
                _ = client_id;
            },
            .first_client_connected => |p| {
                _ = try self.session.addClient(0);
                self.attached_clients.add(p.client_id);
            },
            .render => |maybe_payload| {
                if (maybe_payload) |p| {
                    defer self.allocator.free(p.content);
                    self.client_fd_state.sendToOne(p.client_id, .{ .render = .{ .content = p.content } });
                }
            },
            .render_to_all_clients => |p| {
                defer self.allocator.free(p.content);
                self.client_fd_state.writeToAllClients(p.content, p.cols, p.rows);
            },
            .broadcast_mouse_mode => |active| {
                self.client_fd_state.writeMsgToAllClients(.{
                    .set_mouse_mode = .{ .active = active },
                });
            },
            .unblock_input_thread => |p| {
                self.client_fd_state.sendToOne(p.client_id, .{ .unblock_input_thread = {} });
            },
            .client_exit => |payload| {
                const was_registered = self.session.hasClient(payload.client_id);
                self.session.removeClient(payload.client_id);
                self.attached_clients.remove(payload.client_id);
                // The client's own route thread unregisters its fd in its defer
                // (and joins its writer thread there). Renders enqueued to a
                // disconnecting client are non-blocking and bounded, so there is
                // no need to unregister from the server event loop (which must
                // never join a client's writer thread).
                // Let the screen re-fit the shared size to the remaining clients.
                _ = self.senders.sendToScreen(.{ .remove_client = .{ .client_id = payload.client_id } }) catch {};
                utils.logging.log(.info, "server", "client {d} exited (remaining clients: {d})", .{ payload.client_id, self.session.clientCount() });
                if (was_registered and self.session.clientCount() == 0) {
                    // Last client disconnected — save session state to disk for
                    // potential resurrection, then keep the server alive so
                    // processes continue running.
                    utils.logging.log(.info, "server", "last client gone; server stays alive and keeps pane processes running", .{});
                    _ = self.senders.sendToScreen(.{ .serialize_layout_for_resurrection = {} }) catch {};
                }
            },
            .detach_client => |client_id| {
                self.detachClient(client_id, "detached by request");
            },
            .client_quit => |client_id| {
                // `q` in the SESSION menu (or `action quit`) from a client.
                //
                // Default: quit is taken literally — the session and its pane
                // processes end, and any other attached terminal is dropped
                // with it. Nobody is detached first.
                //
                // `quit_detach_when_shared true` restores the protective
                // behaviour: when other terminals are still attached, the
                // requester only detaches and the session keeps running for
                // them (see `quitDetachesFirst`).
                if (quitDetachesFirst(
                    self.runtime.quit_detach_when_shared,
                    self.attached_clients.has(client_id),
                    self.attached_clients.count(),
                )) {
                    self.detachClient(client_id, "quit requested while other clients are attached (quit_detach_when_shared)");
                } else {
                    utils.logging.log(.info, "server", "quit requested by client {d}; ending the session", .{client_id});
                    self.killSession();
                }
            },
            .remove_client => |client_id| {
                self.session.removeClient(client_id);
                self.attached_clients.remove(client_id);
                _ = self.senders.sendToScreen(.{ .remove_client = .{ .client_id = client_id } }) catch {};
            },
            .err => |payload| {
                // Produced by the plugin thread (shared allocator).
                if (payload.msg.len > 0) self.allocator.free(payload.msg);
            },
            .kill_session_by_name => |name| {
                // `name` arrives from a route thread, which allocates with
                // `self.allocator`; free it with the same allocator.
                defer self.allocator.free(name);

                // Look up the session ID before removing
                const killed_id = self.sessions.get(name);

                // Remove the session from the map and free its key
                if (self.sessions.fetchRemove(name)) |kv| {
                    self.allocator.free(kv.key);
                }

                if (self.sessions.count() == 0) {
                    // Last session killed — stop the server
                    self.running = false;
                    return;
                }

                // If the killed session was current, switch to another session
                if (killed_id) |sid| {
                    if (sid == self.current_session_id) {
                        var iter = self.sessions.iterator();
                        if (iter.next()) |entry| {
                            // Switch to first available session by ID (no name string needed)
                            _ = self.senders.sendToScreen(.{ .switch_session = .{
                                .session_id = entry.value_ptr.*,
                                .name = "",
                            } }) catch {};
                            self.current_session_id = entry.value_ptr.*;
                        }
                    }
                }
            },
            .kill_session => {
                self.killSession();
            },
            .detach_session => |payload| {
                for (payload.client_ids) |id| {
                    self.session.removeClient(id);
                    self.attached_clients.remove(id);
                }
                self.allocator.free(payload.client_ids);
            },
            .attach_client => |payload| {
                _ = try self.session.addClient(0);
                self.attached_clients.add(payload.client_id);
            },
            .conn_status => |p| {
                // Reply with the number of *other* attached clients so the CLI
                // can tell an idle (detached) session from a busy one, plus the
                // cosmetic title so `zeg ls` can show `name: title`.
                //
                // Counted from `attached_clients`, not from the connected fds:
                // the querying CLI connection is a fd too, and one-shot `zeg`
                // commands must not make a detached session look busy.
                const attached = self.attached_clients.count();
                const others: u32 = if (self.attached_clients.has(p.client_id))
                    @intCast(if (attached > 0) attached - 1 else 0)
                else
                    @intCast(attached);
                self.client_fd_state.sendToOne(p.client_id, .{ .conn_status = .{
                    .client_count = others,
                    .title = self.session.title,
                } });
            },
            .switch_session => |p| {
                // Resolve session name to ID (or create a new session)
                const session_id = if (p.name.len > 0) blk: {
                    if (self.sessions.get(p.name)) |sid| {
                        break :blk sid;
                    }
                    // New session name — assign the next available ID
                    const sid = self.next_session_id;
                    self.next_session_id += 1;
                    const name_copy = self.allocator.dupe(u8, p.name) catch break :blk 1;
                    self.sessions.put(name_copy, sid) catch {
                        self.allocator.free(name_copy);
                    };
                    break :blk sid;
                } else p.session_id;

                // Forward to screen thread — it saves current, loads target, creates tabs
                _ = self.senders.sendToScreen(.{ .switch_session = .{ .session_id = session_id, .name = p.name } }) catch {};

                self.current_session_id = session_id;
            },
            .change_mode => |payload| {
                // `mode` is an untrusted small integer from the client's JSON;
                // an unknown tag must fall back instead of producing an
                // invalid enum (illegal behaviour with safety checks off).
                const mode = std.enums.fromInt(utils.data.InputMode, payload.mode) orelse utils.data.InputMode.normal;
                self.client_fd_state.sendToOne(payload.client_id, .{ .switch_input_mode = .{
                    .input_mode = mode,
                } });
            },
            .change_mode_for_all_clients => {},
            .rename_session => |p| {
                self.session.rename(p.name);
                // `name` is owned by the route/plugin thread (shared allocator);
                // duped by routeAction / the plugin host before sending. Empty
                // payloads may be the static empty literal.
                if (p.name.len > 0) self.allocator.free(p.name);

                // Broadcast renamed_session to all clients
                self.client_fd_state.writeMsgToAllClients(.{ .renamed_session = .{ .name = self.session.name } });
            },
            .set_session_title => |p| {
                // `title` is cosmetic: the session name/socket stays untouched.
                self.session.setTitle(p.title);

                // The screen thread owns the chrome copy (it is allocated with
                // the shared allocator by the screen thread itself or by a route thread).
                _ = self.senders.sendToScreen(.{ .session_title = .{ .title = p.title } }) catch {
                    self.allocator.free(p.title);
                };

                // Clients that render their own chrome (web page, plugins).
                self.client_fd_state.writeMsgToAllClients(.{ .session_title = .{ .title = self.session.title } });
            },
            .query_response => |p| {
                defer self.allocator.free(p.data);
                // Determine the query type from context — use a default here
                self.client_fd_state.sendToOne(p.client_id, .{ .query_response = .{
                    .query = "",
                    .data = p.data,
                } });
            },
            .pane_render_update => |p| {
                // Owned line slices from the screen thread — free them after forwarding.
                defer {
                    for (p.viewport) |line| self.allocator.free(line);
                    self.allocator.free(p.viewport);
                    for (p.scrollback) |line| self.allocator.free(line);
                    self.allocator.free(p.scrollback);
                }
                self.client_fd_state.sendToOne(p.client_id, .{ .pane_render_update = .{
                    .pane_id = .{ .terminal = p.pane_id },
                    .viewport = p.viewport,
                    .scrollback = p.scrollback,
                    .has_scrollback = p.has_scrollback,
                    .is_initial = p.is_initial,
                } });
            },
            .subscribed_pane_closed => |p| {
                self.client_fd_state.sendToOne(p.client_id, .{ .subscribed_pane_closed = .{
                    .pane_id = .{ .terminal = p.pane_id },
                } });
            },
            .blocked_pane_exit => |p| {
                self.client_fd_state.sendToOne(p.client_id, .{ .blocked_pane_exit = .{
                    .exit_code = p.exit_code,
                } });
            },
            .list_sessions => |client_id| {
                // Collect session names
                var names = std.ArrayList([]const u8).empty;
                var iter = self.sessions.iterator();
                while (iter.next()) |entry| {
                    names.append(self.allocator, entry.key_ptr.*) catch continue;
                }
                self.client_fd_state.sendToOne(client_id, .{ .list_sessions_response = .{
                    .sessions = names.items,
                } });
                names.deinit(self.allocator);
            },
            .attach_watcher_client => {
                // Watcher clients observe state changes (minimal registration)
            },
            .log => |p| {
                // Forward log lines to the specific client. The screen thread
                // allocates both the strings and the outer slice with
                // the shared allocator and transfers ownership here.
                defer {
                    for (p.lines) |line| self.allocator.free(line);
                    self.allocator.free(p.lines);
                }
                self.client_fd_state.sendToOne(p.client_id, .{ .log = .{ .lines = p.lines } });
            },
            .log_error => |p| {
                // Forward error log lines to the specific client (same
                // ownership rule as `.log`).
                defer {
                    for (p.lines) |line| self.allocator.free(line);
                    self.allocator.free(p.lines);
                }
                self.client_fd_state.sendToOne(p.client_id, .{ .log_error = .{ .lines = p.lines } });
            },
            .open_url_to_client => |p| {
                defer if (p.url.len > 0) self.allocator.free(p.url);
                self.client_fd_state.sendToOne(p.client_id, .{ .open_url = .{ .url = p.url } });
            },
            .download_file => |p| {
                // Broadcast to every client: web pages turn it into a gateway
                // download, remote-attach shims fetch it locally, native
                // clients ignore it. The path is owned by the screen thread's
                // allocator and freed after the synchronous broadcast.
                defer if (p.path.len > 0) self.allocator.free(p.path);
                self.client_fd_state.writeMsgToAllClients(.{ .download_file = .{ .path = p.path } });
            },
            .unblock_cli_pipe_input => |p| {
                // `pipe_name` is owned by the route/plugin thread (shared allocator).
                defer if (p.pipe_name.len > 0) self.allocator.free(p.pipe_name);
                // Forward to the client associated with this pipe
                if (self.pipe_map.get(p.pipe_name)) |client_id| {
                    self.client_fd_state.sendToOne(client_id, .{ .unblock_cli_pipe_input = .{ .pipe_name = p.pipe_name } });
                }
                // Clean up the pipe mapping
                if (self.pipe_map.fetchRemove(p.pipe_name)) |entry| {
                    self.allocator.free(entry.key);
                }
            },
            .cli_pipe_output => |p| {
                // pipe_handler / plugin thread own these (shared allocator).
                defer {
                    if (p.pipe_name.len > 0) self.allocator.free(p.pipe_name);
                    if (p.output.len > 0) self.allocator.free(p.output);
                }
                // Forward output to the client associated with this pipe
                if (self.pipe_map.get(p.pipe_name)) |client_id| {
                    self.client_fd_state.sendToOne(client_id, .{ .cli_pipe_output = .{ .pipe_name = p.pipe_name, .output = p.output } });
                }
            },
            .associate_pipe_with_client => |p| {
                // `p.pipe_id` is owned by the route thread (shared allocator).
                defer if (p.pipe_id.len > 0) self.allocator.free(p.pipe_id);
                // Store pipe_name → client_id mapping
                const pipe_name = self.allocator.dupe(u8, p.pipe_id) catch return;
                self.pipe_map.put(pipe_name, p.client_id) catch {
                    self.allocator.free(pipe_name);
                };
                // Notify the client that the pipe is associated
                self.client_fd_state.sendToOne(p.client_id, .{ .unblock_cli_pipe_input = .{ .pipe_name = p.pipe_id } });
            },
            .disconnect_all_clients_except => |except_id| {
                // Disconnect all clients except the specified one
                const msg = ServerToClientMsg{ .exit = .{ .exit_reason = .force_detached } };
                var ids: std.ArrayList(u16) = .empty;
                self.client_fd_state.collectIds(&ids);
                defer ids.deinit(self.allocator);
                for (ids.items) |id| {
                    if (id != except_id) self.client_fd_state.sendToOne(id, msg);
                }
            },
            .start_web_server => |p| {
                // `ip` is an owned copy from the route thread (shared allocator).
                defer if (p.ip) |i| self.allocator.free(i);
                const ip = p.ip orelse "127.0.0.1";
                _ = self.ensureWebToken();
                // Restart when the requested bind address/port differs from the
                // running listener (a plugin-started listener inherits the
                // server's default bind until `start_web_server` supplies one).
                const same_bind = self.web_server.isRunning() and
                    self.web_server.boundPort() == p.port and
                    self.web_server.bindIpMatches(ip);
                if (self.web_server.isRunning() and !same_bind) self.web_server.stop();
                if (!self.web_server.isRunning()) {
                    self.web_server.default_port = p.port;
                    self.web_server.start(.{
                        .client_starter = .{
                            .ptr = self,
                            .startFn = struct {
                                fn start(ctx: *anyopaque) !web_mod.WebClientHandle {
                                    const s: *Server = @ptrCast(@alignCast(ctx));
                                    return s.startWebClient();
                                }
                            }.start,
                        },
                        .ip = ip,
                        .auth_token = self.web_token,
                        .session_name = sessionNameFromSocket(self.socket_path),
                    }) catch {};
                }
                const started = self.web_server.isRunning() and
                    self.web_server.boundPort() == p.port and
                    self.web_server.bindIpMatches(ip);
                if (started) {
                    // Ensure the per-session port record exists even when the
                    // listener was already running on the same bind (the
                    // `same_bind` short-circuit above).
                    web_mod.saveSessionWebPort(
                        self.allocator,
                        sessionNameFromSocket(self.socket_path),
                        self.web_server.boundPort(),
                    );
                    if (self.web_token) |t| {
                        utils.logging.log(.info, "web", "web server listening on http://{s}:{d}/?token={s}", .{ ip, p.port, t });
                    }
                }
                // Notify the requesting client with the bound address/token.
                self.client_fd_state.sendToOne(p.client_id, .{ .start_web_server = .{
                    .ip = ip,
                    .port = p.port,
                    .token = self.web_token orelse "",
                    .session_name = sessionNameFromSocket(self.socket_path),
                    .success = started,
                } });
            },
            .stop_web_server => |client_id| {
                if (self.web_server.isRunning()) {
                    self.web_server.stop();
                }
                // Notify the requesting client
                self.client_fd_state.sendToOne(client_id, .{ .stop_web_server = {} });
            },
            .share_current_session => {
                self.is_sharing = true;
                _ = self.senders.sendToScreen(.{ .session_sharing_status_change = .{ .sharing = true } }) catch {};
            },
            .stop_sharing_current_session => {
                self.is_sharing = false;
                self.sendWebClientsForbidden();
                _ = self.senders.sendToScreen(.{ .session_sharing_status_change = .{ .sharing = false } }) catch {};
            },
            .send_web_clients_forbidden => {
                self.sendWebClientsForbidden();
            },
            .web_server_started => {},
            .failed_to_start_web_server => {},
            .query_web_server_status => |plugin_id| self.sendWebServerStatusToPlugin(plugin_id),
            .reconfigure => |p| {
                // The plugin host owns `config` (shared allocator). This handler
                // reloads from disk instead of applying the payload, so just
                // release it.
                defer self.allocator.free(p.config);
                // Reload configuration from disk
                if (utils.home.findDefaultConfigDir(self.allocator)) |cfg_dir| {
                    defer self.allocator.free(cfg_dir);
                    const cfg_path = std.fmt.allocPrint(self.allocator, "{s}/config.kdl", .{cfg_dir}) catch return;
                    defer self.allocator.free(cfg_path);
                    _ = utils.input.config.mergeKeybindsFromFile(self.allocator, &self.keybinds, cfg_path) catch {};
                }
            },
            .set_config_option => |p| {
                // Apply a single config option at runtime (temporary; never
                // written to config.kdl). p.key/p.value were duped by the
                // route thread before crossing the channel, with the same
                // shared allocator every worker uses.
                defer self.allocator.free(p.key);
                defer self.allocator.free(p.value);

                if (std.mem.eql(u8, p.key, "default_shell")) {
                    const v = try self.allocator.dupe(u8, p.value);
                    errdefer self.allocator.free(v);
                    try self.senders.sendToPty(.{ .set_default_shell = .{ .value = v } });
                } else if (std.mem.eql(u8, p.key, "default_cwd")) {
                    const v = try self.allocator.dupe(u8, p.value);
                    errdefer self.allocator.free(v);
                    try self.senders.sendToPty(.{ .set_default_cwd = .{ .value = v } });
                } else {
                    // Screen-owned copies (screen frees them after applying).
                    const k = try self.allocator.dupe(u8, p.key);
                    errdefer self.allocator.free(k);
                    const v = try self.allocator.dupe(u8, p.value);
                    errdefer self.allocator.free(v);
                    try self.senders.sendToScreen(.{ .set_config_option = .{ .key = k, .value = v } });
                }

                // Notify the CLI client that the option was accepted.
                self.client_fd_state.sendToOne(p.client_id, .{ .option_changed = .{
                    .key = p.key,
                    .value = p.value,
                } });
            },
            .config_written_to_disk => {},
            .failed_to_write_config_to_disk => {},
            .rebind_keys => |p| {
                // Both slices are owned by the plugin thread (shared allocator).
                defer {
                    if (p.keys_to_rebind.len > 0) self.allocator.free(p.keys_to_rebind);
                    if (p.keys_to_unbind.len > 0) self.allocator.free(p.keys_to_unbind);
                }
                if (p.keys_to_rebind.len > 0) {
                    var new_kb = utils.input.keybinds.Keybinds.init(self.allocator);
                    new_kb.populateDefaults(self.allocator);
                    _ = utils.input.config.mergeKeybindsFromString(self.allocator, &new_kb, p.keys_to_rebind) catch {};
                    self.keybinds.deinit();
                    self.keybinds = new_kb;
                }
                if (p.write_config_to_disk) {
                    if (utils.home.findDefaultConfigDir(self.allocator)) |cfg_dir| {
                        defer self.allocator.free(cfg_dir);
                        const cfg_path = std.fmt.allocPrint(self.allocator, "{s}/config.kdl", .{cfg_dir}) catch return;
                        defer self.allocator.free(cfg_path);
                        const cfg_z = self.allocator.dupeSentinel(u8, cfg_path, 0) catch return;
                        defer self.allocator.free(cfg_z);
                        const Cio = struct {
                            extern "c" fn open(path: [*:0]const u8, flags: i32, mode: u32) i32;
                            extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
                            extern "c" fn close(fd: i32) i32;
                        };
                        const fd = Cio.open(cfg_z, @bitCast(std.posix.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }), 0o644);
                        if (fd < 0) return;
                        defer _ = Cio.close(fd);
                        _ = Cio.write(fd, p.keys_to_rebind.ptr, p.keys_to_rebind.len);
                    }
                }
            },
            .status_bar_menu => |p| {
                // A click on the status bar is translated into the key chord
                // the menu advertises, then routed through the normal keybind
                // lookup. This keeps custom keybindings and all action
                // semantics in one place.
                const mode: utils.data.InputMode = std.enums.fromInt(utils.data.InputMode, p.mode) orelse utils.data.InputMode.normal;
                route_mod.routeKeyInMode(
                    self.allocator,
                    self.senders,
                    p.client_id,
                    &self.keybinds,
                    mode,
                    p.key,
                ) catch {};
            },
            .forward_query_to_host => |p| {
                // Forward an OSC query from a pane to the client's host terminal.
                // The client writes the query bytes to the actual terminal and
                // routes the response back through forwarded_reply_from_host.
                const client_id: u16 = @intCast(p.client_id);
                self.client_fd_state.sendToOne(client_id, .{ .forward_query_to_host = .{
                    .token = 0,
                    .query_bytes = p.bytes,
                } });
            },
            .run_action => |p| {
                // Plugin thread owns `bytes` (shared allocator).
                defer if (p.should_free) self.allocator.free(p.bytes);
                self.dispatchPluginAction(p.bytes);
            },
        }
    }

    /// Dispatch a plugin action (from runAction host function).
    /// Parses the protobuf-encoded Action message and sends the
    /// appropriate instruction to the target thread.
    fn dispatchPluginAction(self: *Server, bytes: []const u8) void {
        const dec = utils.plugin_api.pb.decode;
        const ActionName = utils.plugin_api.action.ActionName;

        var reader = dec.Reader.init(bytes);
        // Parse field 1 (ActionName as varint enum)
        const tag = (dec.readTag(&reader) catch null) orelse {
            return;
        };
        if (tag.field_number != 1 or tag.wire_type != .varint) {
            return;
        }
        const action_val = dec.readInt(&reader) catch {
            return;
        };
        // Plugin-supplied: an unknown tag is dropped instead of decoding to an
        // invalid enum value (UB in ReleaseSmall, panic with safety checks).
        const action_name: ActionName = std.enums.fromInt(ActionName, action_val) orelse return;

        // Plugins don't have a meaningful client_id; use 0 for dispatches.
        const pid: u16 = 0;

        // Dispatch based on action name
        switch (action_name) {
            // ---- Server-level actions ----
            .quit => {
                _ = self.senders.sendToServer(.kill_session) catch {};
            },
            .detach => {
                _ = self.senders.sendToServer(.{ .detach_session = .{ .client_ids = &.{} } }) catch {};
            },
            .no_op => {},

            // ---- Screen-level actions (no payload, or trivial client_id payload) ----
            .switch_to_mode => {
                _ = self.senders.sendToScreen(.{ .switch_to_mode = .{ .client_id = pid, .mode = .normal } }) catch {};
            },
            .switch_mode_for_all_clients => {
                _ = self.senders.sendToScreen(.{ .change_mode_for_all_clients = .{ .mode = @backingInt(utils.data.InputMode.normal), .previous_mode = null } }) catch {};
            },
            .focus_next_pane => {
                _ = self.senders.sendToScreen(.{ .focus_next_pane = .{ .client_id = pid } }) catch {};
            },
            .focus_previous_pane => {
                _ = self.senders.sendToScreen(.{ .focus_previous_pane = .{ .client_id = pid } }) catch {};
            },
            .focus_next_in_stack => {
                _ = self.senders.sendToScreen(.{ .focus_next_in_stack = .{ .client_id = pid } }) catch {};
            },
            .focus_previous_in_stack => {
                _ = self.senders.sendToScreen(.{ .focus_previous_in_stack = .{ .client_id = pid } }) catch {};
            },
            .switch_focus => {
                _ = self.senders.sendToScreen(.{ .switch_focus = .{ .client_id = pid } }) catch {};
            },

            // move_focus → specific direction variants
            .move_focus => {
                _ = self.senders.sendToScreen(.{ .move_focus_right = .{ .client_id = pid } }) catch {};
            },
            .move_focus_or_tab => {
                _ = self.senders.sendToScreen(.{ .move_focus_right_or_next_tab = .{ .client_id = pid } }) catch {};
            },
            .move_pane => {
                _ = self.senders.sendToScreen(.{ .move_pane = .{ .client_id = pid } }) catch {};
            },
            .move_pane_backwards => {
                _ = self.senders.sendToScreen(.{ .move_pane_backwards = .{ .client_id = pid } }) catch {};
            },

            // Scrolling
            .clear_screen => {
                _ = self.senders.sendToScreen(.{ .clear_screen = .{ .client_id = pid } }) catch {};
            },
            .scroll_up => {
                _ = self.senders.sendToScreen(.{ .scroll_up = .{ .client_id = pid } }) catch {};
            },
            .scroll_down => {
                _ = self.senders.sendToScreen(.{ .scroll_down = .{ .client_id = pid } }) catch {};
            },
            .scroll_to_bottom => {
                _ = self.senders.sendToScreen(.{ .scroll_to_bottom = .{ .client_id = pid } }) catch {};
            },
            .scroll_to_top => {
                _ = self.senders.sendToScreen(.{ .scroll_to_top = .{ .client_id = pid } }) catch {};
            },
            .page_scroll_up => {
                _ = self.senders.sendToScreen(.{ .page_scroll_up = .{ .client_id = pid } }) catch {};
            },
            .page_scroll_down => {
                _ = self.senders.sendToScreen(.{ .page_scroll_down = .{ .client_id = pid } }) catch {};
            },
            .half_page_scroll_up => {
                _ = self.senders.sendToScreen(.{ .half_page_scroll_up = .{ .client_id = pid } }) catch {};
            },
            .half_page_scroll_down => {
                _ = self.senders.sendToScreen(.{ .half_page_scroll_down = .{ .client_id = pid } }) catch {};
            },

            // Toggles (all use TogglePayload = { client_id })
            .toggle_focus_fullscreen => {
                _ = self.senders.sendToScreen(.{ .toggle_focus_fullscreen = .{ .client_id = pid } }) catch {};
            },
            .toggle_pane_frames => {
                _ = self.senders.sendToScreen(.{ .toggle_pane_frames = .{ .client_id = pid } }) catch {};
            },
            .toggle_active_sync_tab => {
                _ = self.senders.sendToScreen(.{ .toggle_active_sync_tab = .{ .client_id = pid } }) catch {};
            },
            .toggle_floating_panes => {
                _ = self.senders.sendToScreen(.{ .toggle_floating_panes = .{ .client_id = pid } }) catch {};
            },
            .toggle_pane_embed_or_floating => {
                _ = self.senders.sendToScreen(.{ .toggle_pane_embed_or_floating = .{ .client_id = pid } }) catch {};
            },
            .previous_swap_layout => {
                _ = self.senders.sendToScreen(.{ .previous_swap_layout = .{ .client_id = pid } }) catch {};
            },
            .next_swap_layout => {
                _ = self.senders.sendToScreen(.{ .next_swap_layout = .{ .client_id = pid } }) catch {};
            },
            .toggle_mouse_mode => {
                _ = self.senders.sendToScreen(.toggle_mouse_mode) catch {};
            },
            .toggle_pane_pinned => {
                _ = self.senders.sendToScreen(.{ .toggle_pane_pinned = .{ .client_id = pid } }) catch {};
            },
            .toggle_pane_in_group => {
                _ = self.senders.sendToScreen(.{ .toggle_pane_in_group = .{ .client_id = pid } }) catch {};
            },
            .toggle_group_marking => {
                _ = self.senders.sendToScreen(.{ .toggle_group_marking = .{ .client_id = pid } }) catch {};
            },
            .set_dark_theme => {
                _ = self.senders.sendToScreen(.{ .set_dark_theme = .{ .client_id = pid } }) catch {};
            },
            .set_light_theme => {
                _ = self.senders.sendToScreen(.{ .set_light_theme = .{ .client_id = pid } }) catch {};
            },
            .toggle_theme => {
                _ = self.senders.sendToScreen(.{ .toggle_theme = .{ .client_id = pid } }) catch {};
            },
            .undo_rename_pane => {
                _ = self.senders.sendToScreen(.{ .undo_rename_pane = .{ .client_id = pid } }) catch {};
            },
            .undo_rename_tab => {
                _ = self.senders.sendToScreen(.{ .undo_rename_tab = .{ .client_id = pid } }) catch {};
            },
            // Focus / close actions (all use client_id payloads)
            .close_focus => {
                _ = self.senders.sendToScreen(.{ .close_focus = .{ .client_id = pid } }) catch {};
            },
            .break_pane => {
                _ = self.senders.sendToScreen(.{ .break_pane = .{ .client_id = pid } }) catch {};
            },
            .break_pane_right => {
                _ = self.senders.sendToScreen(.{ .break_pane_right = .{ .client_id = pid } }) catch {};
            },
            .break_pane_left => {
                _ = self.senders.sendToScreen(.{ .break_pane_left = .{ .client_id = pid } }) catch {};
            },

            // Tab navigation (use client_id payloads)
            .go_to_next_tab => {
                _ = self.senders.sendToScreen(.{ .go_to_next_tab = .{ .client_id = pid } }) catch {};
            },
            .go_to_previous_tab => {
                _ = self.senders.sendToScreen(.{ .go_to_previous_tab = .{ .client_id = pid } }) catch {};
            },
            .close_tab => {
                _ = self.senders.sendToScreen(.{ .close_tab = .{ .client_id = pid } }) catch {};
            },
            .toggle_tab => {
                _ = self.senders.sendToScreen(.{ .toggle_tab = .{ .client_id = pid } }) catch {};
            },
            .new_tab => {
                _ = self.senders.sendToScreen(.{ .new_tab = .{ .client_id = pid } }) catch {};
            },

            // Queries (use client_id payloads)
            .query_tab_names => {
                _ = self.senders.sendToScreen(.{ .query_tab_names = .{ .client_id = pid } }) catch {};
            },

            // Input actions
            .pane_name_input => {
                _ = self.senders.sendToScreen(.{ .pane_name_input = .{ .client_id = pid, .input = "" } }) catch {};
            },
            .tab_name_input => {
                _ = self.senders.sendToScreen(.{ .tab_name_input = .{ .client_id = pid, .input = "" } }) catch {};
            },

            // ---- Actions with payloads (partial support) ----
            .go_to_tab => {
                const tab_idx = parseOneofU32(bytes, 18) orelse 0;
                _ = self.senders.sendToScreen(.{ .go_to_tab = .{ .client_id = pid, .tab_index = tab_idx } }) catch {};
            },
            .go_to_tab_by_id => {
                const tab_id = parseOneofU64(bytes, 55) orelse 0;
                _ = self.senders.sendToScreen(.{ .go_to_tab_by_id = .{ .client_id = pid, .tab_id = @as(usize, @intCast(tab_id)) } }) catch {};
            },
            .close_tab_by_id => {
                const tab_id = parseOneofU64(bytes, 56) orelse 0;
                _ = self.senders.sendToScreen(.{ .close_tab_with_id = .{ .tab_id = @intCast(tab_id) } }) catch {};
            },
            .close_terminal_pane => {
                const pane_id = parseOneofU32(bytes, 38) orelse 0;
                _ = self.senders.sendToScreen(.{ .close_terminal_pane = .{ .client_id = pid, .pane_id = pane_id } }) catch {};
            },
            .close_plugin_pane => {
                const pane_id = parseOneofU32(bytes, 39) orelse 0;
                _ = self.senders.sendToScreen(.{ .close_terminal_pane = .{ .client_id = pid, .pane_id = pane_id } }) catch {};
            },
            .resize => {
                const dir_val = parseOneofEnum(bytes, 6) orelse 0;
                const dir: utils.data.Direction = if (dir_val == 1) .left else if (dir_val == 2) .right else if (dir_val == 3) .up else if (dir_val == 4) .down else .right;
                _ = self.senders.sendToScreen(.{ .resize_pane = .{ .client_id = pid, .resize = .increase, .direction = dir } }) catch {};
            },
            .rename_session => {
                const name = parseOneofString(bytes, 45) orelse "";
                const owned = if (name.len > 0) self.allocator.dupe(u8, name) catch {
                    _ = self.senders.sendToServer(.{ .rename_session = .{ .name = "" } }) catch {};
                    return;
                } else "";
                _ = self.senders.sendToServer(.{ .rename_session = .{ .name = owned } }) catch {
                    if (owned.len > 0) self.allocator.free(owned);
                };
            },
            .show_floating_panes => {
                _ = self.senders.sendToScreen(.{ .show_floating_panes = .{ .client_id = pid } }) catch {};
            },
            .hide_floating_panes => {
                _ = self.senders.sendToScreen(.{ .hide_floating_panes = .{ .client_id = pid } }) catch {};
            },
            .are_floating_panes_visible => {
                _ = self.senders.sendToScreen(.{ .are_floating_panes_visible = .{ .client_id = pid } }) catch {};
            },

            // ---- Actions with complex payloads ----
            .write => {
                const payload = parseOneofString(bytes, 3) orelse return;
                const data = parseFieldString(payload, 1) orelse return;
                const owned = self.allocator.dupe(u8, data) catch return;
                _ = self.senders.sendToScreen(.{ .write = .{ .client_id = pid, .bytes = owned, .free_after_use = true } }) catch {
                    self.allocator.free(owned);
                };
            },
            .write_chars => {
                const payload = parseOneofString(bytes, 4) orelse return;
                const chars = parseFieldString(payload, 1) orelse return;
                const owned = self.allocator.dupe(u8, chars) catch return;
                _ = self.senders.sendToScreen(.{ .write_chars = .{ .client_id = pid, .chars = owned, .free_after_use = true } }) catch {
                    self.allocator.free(owned);
                };
            },
            .dump_screen => {
                const payload = parseOneofString(bytes, 10) orelse return;
                const path = parseFieldString(payload, 1);
                const owned = if (path) |p| self.allocator.dupe(u8, p) catch null else null;
                _ = self.senders.sendToScreen(.{ .dump_screen = .{ .client_id = pid, .path = owned } }) catch {
                    if (owned) |o| self.allocator.free(o);
                };
            },
            .scroll_up_at => {
                const payload = parseOneofString(bytes, 11) orelse return;
                const pos_bytes = parseFieldString(payload, 1);
                const line = if (pos_bytes) |pb| parseFieldU64(pb, 1) orelse 0 else 0;
                const col = if (pos_bytes) |pb| parseFieldU64(pb, 2) orelse 0 else 0;
                _ = self.senders.sendToScreen(.{ .scroll_up_at = .{
                    .client_id = pid,
                    .position = .{ .line = @intCast(line), .column = @intCast(col) },
                } }) catch {};
            },
            .scroll_down_at => {
                const payload = parseOneofString(bytes, 12) orelse return;
                const pos_bytes = parseFieldString(payload, 1);
                const line = if (pos_bytes) |pb| parseFieldU64(pb, 1) orelse 0 else 0;
                const col = if (pos_bytes) |pb| parseFieldU64(pb, 2) orelse 0 else 0;
                _ = self.senders.sendToScreen(.{ .scroll_down_at = .{
                    .client_id = pid,
                    .position = .{ .line = @intCast(line), .column = @intCast(col) },
                } }) catch {};
            },
            .new_pane => {
                const payload = parseOneofString(bytes, 13) orelse return;
                const dir_val = parseFieldU32(payload, 1) orelse 0;
                const dir: ?utils.data.Direction = if (dir_val == 1) .left else if (dir_val == 2) .right else if (dir_val == 3) .up else if (dir_val == 4) .down else null;
                _ = self.senders.sendToScreen(.{ .new_pane = .{
                    .pane_id = .{ .terminal = 0 },
                    .tab_id = 0,
                    .direction = dir,
                } }) catch {};
            },
            .edit_file => {
                const payload = parseOneofString(bytes, 14) orelse return;
                const file_path = parseFieldString(payload, 1) orelse return;
                const owned = self.allocator.dupe(u8, file_path) catch return;
                _ = self.senders.sendToScreen(.{ .new_terminal_pane_from_plugin = .{
                    .command = owned,
                    .cwd = null,
                } }) catch {
                    self.allocator.free(owned);
                };
            },
            .new_floating_pane => {
                _ = self.senders.sendToScreen(.{ .new_floating_pane = .{ .client_id = pid } }) catch {};
            },
            .new_tiled_pane => {
                _ = self.senders.sendToScreen(.{ .new_pane = .{ .pane_id = .{ .terminal = 0 }, .tab_id = 0 } }) catch {};
            },
            .run => {
                const payload = parseOneofString(bytes, 21) orelse return;
                const command = parseFieldString(payload, 1) orelse return;
                const owned_cmd = self.allocator.dupe(u8, command) catch return;
                _ = self.senders.sendToScreen(.{ .new_terminal_pane_from_plugin = .{
                    .command = owned_cmd,
                    .cwd = null,
                } }) catch {
                    self.allocator.free(owned_cmd);
                };
            },
            .left_click => {
                const payload = parseOneofString(bytes, 22) orelse return;
                const line = parseFieldU64(payload, 1) orelse 0;
                const col = parseFieldU64(payload, 2) orelse 0;
                _ = self.senders.sendToScreen(.{ .mouse_event = .{
                    .client_id = pid,
                    .event_kind = "left_click",
                    .x = @intCast(col),
                    .y = @intCast(line),
                } }) catch {};
            },
            .right_click => {
                const payload = parseOneofString(bytes, 23) orelse return;
                const line = parseFieldU64(payload, 1) orelse 0;
                const col = parseFieldU64(payload, 2) orelse 0;
                _ = self.senders.sendToScreen(.{ .mouse_event = .{
                    .client_id = pid,
                    .event_kind = "right_click",
                    .x = @intCast(col),
                    .y = @intCast(line),
                } }) catch {};
            },
            .middle_click => {
                const payload = parseOneofString(bytes, 24) orelse return;
                const line = parseFieldU64(payload, 1) orelse 0;
                const col = parseFieldU64(payload, 2) orelse 0;
                _ = self.senders.sendToScreen(.{ .mouse_event = .{
                    .client_id = pid,
                    .event_kind = "middle_click",
                    .x = @intCast(col),
                    .y = @intCast(line),
                } }) catch {};
            },
            .launch_or_focus_plugin => {
                const payload = parseOneofString(bytes, 25) orelse return;
                const url = parseFieldString(payload, 1) orelse "";
                const should_float = parseFieldBool(payload, 2) orelse false;
                const owned = self.allocator.dupe(u8, url) catch return;
                _ = self.senders.sendToScreen(.{ .launch_or_focus_plugin = .{
                    .client_id = pid,
                    .file_path = owned,
                    .configuration = "",
                    .should_float = should_float,
                } }) catch {
                    self.allocator.free(owned);
                };
            },
            .left_mouse_release => {
                const payload = parseOneofString(bytes, 26) orelse return;
                const line = parseFieldU64(payload, 1) orelse 0;
                const col = parseFieldU64(payload, 2) orelse 0;
                _ = self.senders.sendToScreen(.{ .mouse_event = .{
                    .client_id = pid,
                    .event_kind = "left_release",
                    .x = @intCast(col),
                    .y = @intCast(line),
                } }) catch {};
            },
            .right_mouse_release => {
                const payload = parseOneofString(bytes, 27) orelse return;
                const line = parseFieldU64(payload, 1) orelse 0;
                const col = parseFieldU64(payload, 2) orelse 0;
                _ = self.senders.sendToScreen(.{ .mouse_event = .{
                    .client_id = pid,
                    .event_kind = "right_release",
                    .x = @intCast(col),
                    .y = @intCast(line),
                } }) catch {};
            },
            .middle_mouse_release => {
                const payload = parseOneofString(bytes, 28) orelse return;
                const line = parseFieldU64(payload, 1) orelse 0;
                const col = parseFieldU64(payload, 2) orelse 0;
                _ = self.senders.sendToScreen(.{ .mouse_event = .{
                    .client_id = pid,
                    .event_kind = "middle_release",
                    .x = @intCast(col),
                    .y = @intCast(line),
                } }) catch {};
            },
            .search_input => {
                const input = parseOneofString(bytes, 32) orelse "";
                const owned = self.allocator.dupe(u8, input) catch return;
                _ = self.senders.sendToScreen(.{ .search_input = .{ .client_id = pid, .input = owned } }) catch {
                    self.allocator.free(owned);
                };
            },
            .search => {
                const dir_val = parseOneofU32(bytes, 33) orelse 0;
                const dir: utils.data.Direction = if (dir_val == 1) .down else .up;
                _ = self.senders.sendToScreen(.{ .search = .{ .client_id = pid, .direction = dir } }) catch {};
            },
            .search_toggle_option => {
                _ = self.senders.sendToScreen(.{ .search_toggle_option = .{ .client_id = pid, .option = .case_sensitivity } }) catch {};
            },
            .new_tiled_plugin_pane => {
                const payload = parseOneofString(bytes, 35) orelse return;
                const url = parseFieldString(payload, 1) orelse return;
                const owned = self.allocator.dupe(u8, url) catch return;
                _ = self.senders.sendToScreen(.{ .new_tiled_plugin_pane = .{
                    .client_id = pid,
                    .file_path = owned,
                    .configuration = "",
                    .should_float = false,
                } }) catch {
                    self.allocator.free(owned);
                };
            },
            .new_floating_plugin_pane => {
                const payload = parseOneofString(bytes, 36) orelse return;
                const url = parseFieldString(payload, 1) orelse return;
                const owned = self.allocator.dupe(u8, url) catch return;
                _ = self.senders.sendToScreen(.{ .new_floating_plugin_pane = .{
                    .client_id = pid,
                    .file_path = owned,
                    .configuration = "",
                    .should_float = true,
                } }) catch {
                    self.allocator.free(owned);
                };
            },
            .start_or_reload_plugin => {
                const url = parseOneofString(bytes, 37) orelse return;
                const owned = self.allocator.dupe(u8, url) catch return;
                _ = self.senders.sendToScreen(.{ .start_or_reload_plugin_pane = .{
                    .client_id = pid,
                    .file_path = owned,
                    .configuration = "",
                    .should_float = false,
                } }) catch {
                    self.allocator.free(owned);
                };
            },
            .focus_terminal_pane_with_id => {
                const payload = parseOneofString(bytes, 40) orelse return;
                const pane_id = parseFieldU32(payload, 1) orelse return;
                _ = self.senders.sendToScreen(.{ .focus_pane_with_id = .{ .client_id = pid, .pane_id = pane_id } }) catch {};
            },
            .focus_plugin_pane_with_id => {
                const payload = parseOneofString(bytes, 41) orelse return;
                const pane_id = parseFieldU32(payload, 1) orelse return;
                _ = self.senders.sendToScreen(.{ .focus_pane_with_id = .{ .client_id = pid, .pane_id = pane_id } }) catch {};
            },
            .rename_terminal_pane => {
                const payload = parseOneofString(bytes, 42) orelse return;
                const name = parseFieldString(payload, 1) orelse return;
                const pane_id = parseFieldU32(payload, 2) orelse return;
                const owned = self.allocator.dupe(u8, name) catch return;
                _ = self.senders.sendToScreen(.{ .rename_terminal_pane = .{ .client_id = pid, .pane_id = pane_id, .name = owned } }) catch {
                    self.allocator.free(owned);
                };
            },
            .rename_plugin_pane => {
                const payload = parseOneofString(bytes, 43) orelse return;
                const name = parseFieldString(payload, 1) orelse return;
                const pane_id = parseFieldU32(payload, 2) orelse return;
                const owned = self.allocator.dupe(u8, name) catch return;
                _ = self.senders.sendToScreen(.{ .rename_terminal_pane = .{ .client_id = pid, .pane_id = pane_id, .name = owned } }) catch {
                    self.allocator.free(owned);
                };
            },
            .rename_tab => {
                const payload = parseOneofString(bytes, 44) orelse return;
                const name = parseFieldString(payload, 1) orelse return;
                const tab_id = parseFieldU32(payload, 2) orelse return;
                const owned = self.allocator.dupe(u8, name) catch return;
                _ = self.senders.sendToScreen(.{ .rename_tab = .{ .tab_id = tab_id, .name = owned } }) catch {
                    self.allocator.free(owned);
                };
            },
            .new_blocking_pane => {
                const payload = parseOneofString(bytes, 50) orelse return;
                // RunCommandAction is submessage field 3; extract command string (field 1)
                const cmd_msg = parseFieldString(payload, 3) orelse return;
                const command = parseFieldString(cmd_msg, 1) orelse return;
                const owned = self.allocator.dupe(u8, command) catch return;
                _ = self.senders.sendToScreen(.{ .new_terminal_pane_from_plugin = .{
                    .command = owned,
                    .cwd = null,
                } }) catch {
                    self.allocator.free(owned);
                };
            },
            .new_in_place_pane => {
                const payload = parseOneofString(bytes, 52) orelse return;
                const command_bytes = parseFieldString(payload, 1) orelse return;
                const owned = self.allocator.dupe(u8, command_bytes) catch return;
                _ = self.senders.sendToScreen(.{ .new_terminal_pane_from_plugin = .{
                    .command = owned,
                    .cwd = null,
                } }) catch {
                    self.allocator.free(owned);
                };
            },
            .override_layout => {
                const payload = parseOneofString(bytes, 53) orelse return;
                const tab_info = parseFieldString(payload, 1) orelse return;
                const tiled_proto = parseFieldString(tab_info, 3);
                const kdl = if (tiled_proto) |tp|
                    self.tiledPaneLayoutToKdl(tp, self.allocator) catch return
                else
                    self.allocator.dupe(u8, "layout {\n    pane\n}\n") catch return;
                _ = self.senders.sendToScreen(.{ .store_layout_from_plugin = .{ .layout_data = kdl } }) catch {
                    self.allocator.free(kdl);
                };
                _ = self.senders.sendToScreen(.{ .override_layout = .{ .client_id = @intCast(pid) } }) catch {};
            },
            .set_pane_borderless => {
                const payload = parseOneofString(bytes, 54) orelse return;
                const pane_id_bytes = parseFieldString(payload, 1) orelse &.{};
                const pane_id = parseFieldU32(pane_id_bytes, 1) orelse parseFieldU32(pane_id_bytes, 2) orelse 0;
                const borderless = parseFieldBool(payload, 2) orelse false;
                _ = self.senders.sendToScreen(.{ .set_pane_borderless = .{ .client_id = pid, .pane_id = pane_id, .borderless = borderless } }) catch {};
            },
            .rename_tab_by_id => {
                const payload = parseOneofString(bytes, 57) orelse return;
                const tab_id = parseFieldU64(payload, 1) orelse return;
                const name = parseFieldString(payload, 2) orelse return;
                const owned = self.allocator.dupe(u8, name) catch return;
                _ = self.senders.sendToScreen(.{ .rename_tab_with_id = .{ .tab_id = @intCast(tab_id), .name = owned } }) catch {
                    self.allocator.free(owned);
                };
            },
            .switch_session => {
                _ = self.senders.sendToScreen(.{ .switch_session = .{ .session_id = 0, .name = "" } }) catch {};
            },
            .launch_plugin => {
                const payload = parseOneofString(bytes, 46) orelse return;
                const url = parseFieldString(payload, 1) orelse "";
                const should_float = parseFieldBool(payload, 2) orelse false;
                const owned = self.allocator.dupe(u8, url) catch return;
                _ = self.senders.sendToScreen(.{ .launch_plugin = .{
                    .client_id = pid,
                    .file_path = owned,
                    .configuration = "",
                    .should_float = should_float,
                } }) catch {
                    self.allocator.free(owned);
                };
            },
            .cli_pipe => {
                const payload = parseOneofString(bytes, 47) orelse return;
                const pipe_data = parseFieldString(payload, 2) orelse return;
                const pipe_name = if (parseFieldString(payload, 1)) |n| n else "";
                const owned_name = self.allocator.dupe(u8, pipe_name) catch return;
                const owned_data = self.allocator.dupe(u8, pipe_data) catch {
                    self.allocator.free(owned_name);
                    return;
                };
                _ = self.senders.sendToServer(.{ .cli_pipe_output = .{
                    .pipe_name = owned_name,
                    .output = owned_data,
                } }) catch {
                    self.allocator.free(owned_name);
                    self.allocator.free(owned_data);
                };
            },
            .move_tab => {
                const dir_val = parseOneofU32(bytes, 48) orelse 0;
                if (dir_val == 0) {
                    _ = self.senders.sendToScreen(.{ .move_tab_left = .{ .client_id = pid } }) catch {};
                } else {
                    _ = self.senders.sendToScreen(.{ .move_tab_right = .{ .client_id = pid } }) catch {};
                }
            },
            .keybind_pipe => {},
            .mouse_event => {
                const payload = parseOneofString(bytes, 49) orelse return;
                const event_type = parseFieldU32(payload, 1) orelse return;
                const line = parseFieldU64(payload, 10) orelse 0;
                const col = parseFieldU64(payload, 11) orelse 0;
                _ = self.senders.sendToScreen(.{ .mouse_event = .{
                    .client_id = pid,
                    .event_kind = if (event_type == 0) "mouse" else "other",
                    .x = @intCast(col),
                    .y = @intCast(line),
                } }) catch {};
            },
            .new_stacked_pane => {
                _ = self.senders.sendToScreen(.{ .new_stacked_pane = .{ .pane_id = .{ .terminal = 0 }, .tab_id = 0 } }) catch {};
            },
            .go_to_tab_name => {
                const payload = parseOneofString(bytes, 19) orelse return;
                const name = parseFieldString(payload, 1) orelse "";
                const create = parseFieldBool(payload, 2) orelse false;
                const owned = self.allocator.dupe(u8, name) catch return;
                _ = self.senders.sendToScreen(.{ .go_to_tab_name = .{ .client_id = pid, .name = owned, .create = create } }) catch {
                    self.allocator.free(owned);
                };
            },
        }
    }

    // ---- Protobuf oneof parsing helpers for dispatchPluginAction ----

    /// Parse a uint32 value from a oneof payload field (wire_type 0 = varint).
    fn parseOneofU32(bytes: []const u8, field_num: u32) ?u32 {
        const dec = utils.plugin_api.pb.decode;
        var reader = dec.Reader.init(bytes);
        while (dec.readTag(&reader) catch null) |tag| {
            if (tag.field_number == field_num) {
                if (tag.wire_type == .varint) return @intCast(dec.readInt(&reader) catch return null);
                // Length-delimited (could be uint64 wrapped as submessage)
                if (tag.wire_type == .len) {
                    const data = dec.readLengthDelimited(&reader) catch return null;
                    var sub = dec.Reader.init(data);
                    return @intCast(dec.readInt(&sub) catch return null);
                }
            }
            dec.skipField(&reader, tag.wire_type) catch return null;
        }
        return null;
    }

    /// Parse a uint64 value from a oneof payload field.
    fn parseOneofU64(bytes: []const u8, field_num: u32) ?u64 {
        const dec = utils.plugin_api.pb.decode;
        var reader = dec.Reader.init(bytes);
        while (dec.readTag(&reader) catch null) |tag| {
            if (tag.field_number == field_num) {
                if (tag.wire_type == .varint) return dec.readInt(&reader) catch null;
                if (tag.wire_type == .len) {
                    const data = dec.readLengthDelimited(&reader) catch return null;
                    var sub = dec.Reader.init(data);
                    return dec.readInt(&sub) catch null;
                }
            }
            dec.skipField(&reader, tag.wire_type) catch return null;
        }
        return null;
    }

    /// Parse an enum value from a oneof payload field (wire_type 0 = varint).
    fn parseOneofEnum(bytes: []const u8, field_num: u32) ?u32 {
        return parseOneofU32(bytes, field_num);
    }

    /// Parse a string value from a oneof payload field (wire_type 2 = len).
    fn parseOneofString(bytes: []const u8, field_num: u32) ?[]const u8 {
        const dec = utils.plugin_api.pb.decode;
        var reader = dec.Reader.init(bytes);
        while (dec.readTag(&reader) catch null) |tag| {
            if (tag.field_number == field_num and tag.wire_type == .len) {
                return dec.readLengthDelimited(&reader) catch null;
            }
            dec.skipField(&reader, tag.wire_type) catch return null;
        }
        return null;
    }

    /// Parse a uint32 from a submessage (not top-level Action).
    fn parseFieldU32(msg: []const u8, field_num: u32) ?u32 {
        const dec = utils.plugin_api.pb.decode;
        var r = dec.Reader.init(msg);
        while (dec.readTag(&r) catch null) |t| {
            if (t.field_number == field_num and t.wire_type == .varint)
                return @intCast(dec.readInt(&r) catch return null);
            dec.skipField(&r, t.wire_type) catch return null;
        }
        return null;
    }

    /// Parse a uint64 from a submessage.
    fn parseFieldU64(msg: []const u8, field_num: u32) ?u64 {
        const dec = utils.plugin_api.pb.decode;
        var r = dec.Reader.init(msg);
        while (dec.readTag(&r) catch null) |t| {
            if (t.field_number == field_num and t.wire_type == .varint)
                return dec.readInt(&r) catch null;
            dec.skipField(&r, t.wire_type) catch return null;
        }
        return null;
    }

    /// Parse a string (length-delimited) from a submessage.
    fn parseFieldString(msg: []const u8, field_num: u32) ?[]const u8 {
        const dec = utils.plugin_api.pb.decode;
        var r = dec.Reader.init(msg);
        while (dec.readTag(&r) catch null) |t| {
            if (t.field_number == field_num and t.wire_type == .len)
                return dec.readLengthDelimited(&r) catch null;
            dec.skipField(&r, t.wire_type) catch return null;
        }
        return null;
    }

    /// Parse a bool from a submessage.
    fn parseFieldBool(msg: []const u8, field_num: u32) ?bool {
        const dec = utils.plugin_api.pb.decode;
        var r = dec.Reader.init(msg);
        while (dec.readTag(&r) catch null) |t| {
            if (t.field_number == field_num and t.wire_type == .varint)
                return dec.readBool(&r) catch null;
            dec.skipField(&r, t.wire_type) catch return null;
        }
        return null;
    }

    /// Convert a TiledPaneLayout protobuf submessage to a KDL layout string.
    /// Recursively walks children (field 3) and generates KDL nodes.
    fn tiledPaneLayoutToKdl(self: *Server, data: []const u8, allocator: std.mem.Allocator) ![]u8 {
        const dec = utils.plugin_api.pb.decode;

        // Extract children_split_direction (field 1, varint): 0=unspec, 1=horizontal, 2=vertical
        const split_dir = blk: {
            var r = dec.Reader.init(data);
            while (dec.readTag(&r) catch null) |t| {
                if (t.field_number == 1 and t.wire_type == .varint) break :blk dec.readInt(&r) catch 0;
                dec.skipField(&r, t.wire_type) catch {};
            }
            break :blk 0;
        };

        // Extract name (field 2)
        const tile_name = blk: {
            var r = dec.Reader.init(data);
            while (dec.readTag(&r) catch null) |t| {
                if (t.field_number == 2 and t.wire_type == .len) break :blk dec.readLengthDelimited(&r) catch "";
                dec.skipField(&r, t.wire_type) catch {};
            }
            break :blk "";
        };

        // Collect children (field 3, repeated submessages)
        var children = std.ArrayList([]const u8).empty;
        defer children.deinit(allocator);
        {
            var r = dec.Reader.init(data);
            while (dec.readTag(&r) catch null) |t| {
                if (t.field_number == 3 and t.wire_type == .len) {
                    const child_data = dec.readLengthDelimited(&r) catch break;
                    children.append(allocator, child_data) catch {};
                } else dec.skipField(&r, t.wire_type) catch {};
            }
        }

        // Build KDL output
        var buf = std.ArrayList(u8).empty;
        if (children.items.len > 0) {
            const node_type = if (split_dir == 1) "Horizontal" else if (split_dir == 2) "Vertical" else "Pane";
            try buf.appendSlice(allocator, node_type);
            if (tile_name.len > 0) {
                try buf.append(allocator, ' ');
                try buf.append(allocator, '"');
                try buf.appendSlice(allocator, tile_name);
                try buf.append(allocator, '"');
            }
            try buf.appendSlice(allocator, " {\n");
            for (children.items) |child| {
                const child_kdl = try self.tiledPaneLayoutToKdl(child, allocator);
                try buf.appendSlice(allocator, child_kdl);
                allocator.free(child_kdl);
            }
            try buf.appendSlice(allocator, "    }\n");
        } else {
            try buf.appendSlice(allocator, "Pane");
            if (tile_name.len > 0) {
                try buf.append(allocator, ' ');
                try buf.append(allocator, '"');
                try buf.appendSlice(allocator, tile_name);
                try buf.append(allocator, '"');
            }
            try buf.append(allocator, '\n');
        }
        const result = try allocator.dupe(u8, buf.items);
        buf.deinit(allocator);
        return result;
    }

    /// Top-level entry point. Spawns worker threads and enters the
    /// server event loop (blocking).
    pub fn run(self: *Server) !void {
        try self.start();
    }

    pub fn stop(self: *Server) void {
        self.running = false;
    }
};

// ===========================================================================
// Tests
// ===========================================================================

test "zeg server server Server 初始化" {
    var server = try Server.init(std.testing.allocator, "/tmp/zeg-test.sock");
    defer server.deinit();
    try std.testing.expect(!server.running);
}

test "zeg server server Server Bus 创建" {
    var server = try Server.init(std.testing.allocator, "/tmp/zeg-test.sock");
    defer server.deinit();
    _ = server.screenBus();
    _ = server.ptyBus();
    _ = server.ptyWriterBus();
    _ = server.pluginBus();
    _ = server.serverBus();
}

test "zeg server server Server 发送 kill" {
    var server = try Server.init(std.testing.allocator, "/tmp/zeg-test.sock");
    defer server.deinit();
    try server.senders.sendToServer(.kill_session);
}

test "zeg server server render 管线：ServerInstruction.render → 客户端 fd" {
    var server = try Server.init(std.testing.allocator, "/tmp/zeg-test.sock");
    defer server.deinit();

    const Cio = struct {
        extern "c" fn socketpair(domain: i32, type_: i32, protocol: i32, sv: *[2]i32) i32;
        extern "c" fn read(fd: i32, buf: [*]u8, count: usize) isize;
        extern "c" fn close(fd: i32) i32;
    };

    // Create a socket pair for simulated client fd
    var sv: [2]i32 = undefined;
    _ = Cio.socketpair(1, 1, 0, &sv);
    defer {
        _ = Cio.close(sv[0]);
        _ = Cio.close(sv[1]);
    }

    // Register the server-side fd
    server.client_fd_state.register(1, sv[1]);
    defer server.client_fd_state.unregister(1);

    // Send a render instruction via the channel
    const content = "\x1b[HHello Render!";
    const duped = try std.testing.allocator.dupe(u8, content);
    try server.senders.sendToServer(.{ .render = .{
        .client_id = 1,
        .content = duped,
    } });

    // Process the instruction (simulating the server event loop)
    const msg = server.server_ch.receive() orelse return error.NoMessage;
    try server.handleInstruction(msg);

    // Read framed data from the client side of the socket pair
    var header_buf: [4]u8 = undefined;
    const n = Cio.read(sv[0], &header_buf, 4);
    try std.testing.expect(n == 4);

    const total_len = std.mem.readInt(u32, &header_buf, .little);
    try std.testing.expect(total_len >= 4);

    const payload_len = total_len - 4;
    const payload = try std.testing.allocator.alloc(u8, payload_len);
    defer std.testing.allocator.free(payload);
    const m = Cio.read(sv[0], payload.ptr, payload_len);
    try std.testing.expect(m == payload_len);

    // Render frames are framed as binary (not JSON): tag + cols + rows + bytes.
    try std.testing.expect(utils.ipc.framing.isRenderFrame(payload));
    const r = utils.ipc.framing.decodeRenderFrame(payload);
    try std.testing.expectEqualStrings("\x1b[HHello Render!", r.content);
    try std.testing.expectEqual(@as(u16, 0), r.cols);
    try std.testing.expectEqual(@as(u16, 0), r.rows);
}

test "zeg server server frame 二进制 render 帧布局" {
    var fs = ClientFdState.init(std.testing.allocator);
    defer fs.deinit();

    const framed = fs.frame(.{ .render = .{ .content = "hi\x1b", .cols = 180, .rows = 51 } }) orelse return error.NoFrame;
    defer std.testing.allocator.free(framed);

    // [u32 total][0x01][u16 cols][u16 rows][content]
    try std.testing.expectEqual(@as(usize, 4 + 1 + 2 + 2 + 3), framed.len);
    try std.testing.expectEqual(@as(u32, @intCast(framed.len)), std.mem.readInt(u32, framed[0..4], .little));
    const payload = framed[4..];
    try std.testing.expect(utils.ipc.framing.isRenderFrame(payload));
    const r = utils.ipc.framing.decodeRenderFrame(payload);
    try std.testing.expectEqual(@as(u16, 180), r.cols);
    try std.testing.expectEqual(@as(u16, 51), r.rows);
    try std.testing.expectEqualStrings("hi\x1b", r.content);
}
