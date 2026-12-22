/// PTY management — terminal process I/O.
///
/// Manages pseudo-terminals (PTYs) for terminal panes: spawning shell
/// processes via forkpty, reading output via per-pane reader threads,
/// and writing input on request.

const std = @import("std");
const builtin = @import("builtin");
const thread_bus = @import("thread_bus.zig");
const Bus = thread_bus.Bus;
const ThreadSenders = thread_bus.ThreadSenders;
const logging = @import("utils").logging;

// ---------------------------------------------------------------------------
// C externs — POSIX system calls
// ---------------------------------------------------------------------------

const C = struct {
    extern "c" fn forkpty(amaster: *i32, name: ?[*:0]u8, termp: ?*const anyopaque, winp: ?*const anyopaque) i32;
    extern "c" fn close(fd: i32) i32;
    extern "c" fn read(fd: i32, buf: [*]u8, count: usize) isize;
    extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
    extern "c" fn kill(pid: i32, sig: i32) i32;
    extern "c" fn ioctl(fd: i32, request: u64, ...) i32;
    extern "c" fn execvp(file: [*:0]const u8, argv: [*]?[*:0]const u8) i32;
    extern "c" fn execlp(file: [*:0]const u8, arg0: [*:0]const u8, ...) i32;
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: i32) i32;
    extern "c" fn unsetenv(name: [*:0]const u8) i32;
    extern "c" fn waitpid(pid: i32, status: *i32, options: i32) i32;
    extern "c" fn poll(fds: [*]PollFd, nfds: c_uint, timeout: i32) i32;
    extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
    extern "c" fn usleep(usec: u32) i32;
};

/// `struct pollfd` (same layout on macOS and Linux).
const PollFd = extern struct {
    fd: i32,
    events: i16,
    revents: i16,
};
const POLLIN: i16 = 0x0001;
const WNOHANG: i32 = 1;

const TIOCSWINSZ: u64 = switch (builtin.os.tag) {
    .linux => 0x5414,
    else => 0x80087467, // macOS _IOW('t', 103, struct winsize)
};
const SIGTERM: i32 = 15;

/// Terminal termios struct (macOS and Linux layouts differ).
const Termios = switch (builtin.os.tag) {
    .linux => extern struct {
        c_iflag: u32,
        c_oflag: u32,
        c_cflag: u32,
        c_lflag: u32,
        c_line: u8,
        c_cc: [32]u8,
        c_ispeed: u32,
        c_ospeed: u32,
    },
    else => extern struct {
        c_iflag: u64,
        c_oflag: u64,
        c_cflag: u64,
        c_lflag: u64,
        c_cc: [20]u8,
        c_ispeed: u64,
        c_ospeed: u64,
    },
};
const SIGKILL: i32 = 9;
const SIGINT: i32 = 2;

/// Max bytes to read per reader-thread iteration.
///
/// Larger than the kernel PTY's typical burst size so a streaming full-screen
/// app (cmatrix, vim, pi) is read in fewer, larger chunks: each read also
/// allocates an owned copy for the screen thread, so fewer reads means fewer
/// heap allocations in the hot path.
const READ_BUF_SIZE: usize = 16384;

// ---------------------------------------------------------------------------
// Public types
// ---------------------------------------------------------------------------

/// PID of a terminal process.
pub const Pid = u32;

/// Terminal file descriptor.
pub const TerminalFd = i32;

/// PTY instruction variants for inter-thread communication.
pub const PtyInstruction = union(enum) {
    new_tab: NewTabPayload,
    new_pane: NewPanePtyPayload,
    terminal_bytes: TerminalBytesPayload,
    resize: ResizePtyPayload,
    resize_pane: struct { pane_id: u32, cols: u16, rows: u16 },
    close_pane: ClosePanePtyPayload,
    exit,
    focus_pane_id: FocusPanePtyPayload,
    write_to_pane_id: WriteToPanePayload,
    write_to_pane_id_with_bytes: WriteToPaneBytesPayload,

    // ---- Tab management ----
    close_tab: struct { tab_id: usize },
    go_to_tab: struct { tab_id: usize, client_id: u16 },

    // ---- Pane operations ----
    drop_to_shell_in_pane: struct { pane_id: u32 },

    // ---- Layout / config ----
    dump_layout: struct {},
    dump_layout_to_plugin: struct {},
    log_layout_to_hd: struct {},
    override_layout: struct {},
    reconfigure: struct { config: []const u8 },
    /// Runtime `zeg options default_shell` — owned by the PTY thread.
    set_default_shell: struct { value: []u8 },
    /// Runtime `zeg options default_cwd` — owned by the PTY thread.
    set_default_cwd: struct { value: []u8 },

    // ---- CWD tracking ----
    fill_plugin_cwd: struct { pane_id: u32, cwd: []const u8 },
    get_pane_cwd: struct { pane_id: u32 },
    notify_cwd_from_osc: struct { pane_id: u32, cwd: []const u8 },
    report_plugin_cwd: struct { pane_id: u32, cwd: []const u8 },

    // ---- Signal operations ----
    send_sigint_to_pane: struct { pane_id: u32 },
    send_sigkill_to_pane: struct { pane_id: u32 },
    send_signal: struct { pane_id: u32, signal: i32 },

    // ---- Active pane tracking ----
    update_active_pane: struct { pane_id: u32 },

    // ---- Command rerun ----
    rerun_command_pane: struct { pane_id: u32 },

    // ---- In-place terminal spawn ----
    spawn_in_place_terminal: struct { pane_id: u32 },

    // ---- Session persistence ----
    save_session_to_disk: struct {},

    // ---- Info queries ----
    get_pane_pid: struct { pane_id: u32 },
    get_pane_running_command: struct { pane_id: u32 },
    list_clients_metadata: struct {},
    list_clients_to_plugin: struct {},
};

pub const NewTabPayload = struct {
    tab_id: usize,
    pid: Pid,
    fd: TerminalFd,
};

pub const NewPanePtyPayload = struct {
    pane_id: usize,
    tab_id: usize,
    pid: Pid,
    fd: TerminalFd,
    command: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    /// Set when `command`/`cwd` are heap-allocated for this message and the
    /// PTY thread must free them after forking (layout-driven spawns).
    command_owned: bool = false,
    cwd_owned: bool = false,
    /// Stable layout role, injected as `ZEG_PANE_ROLE` for file-tree/editor
    /// panes. Owned by the PTY thread when `pane_role_owned` is set.
    pane_role: ?[]const u8 = null,
    pane_role_owned: bool = false,
    cols: ?u16 = null,
    rows: ?u16 = null,
};

pub const TerminalBytesPayload = struct {
    tab_id: usize,
    pane_id: usize,
    bytes: []const u8,
};

pub const ResizePtyPayload = struct {
    tab_id: usize,
    cols: usize,
    rows: usize,
};

pub const ClosePanePtyPayload = struct {
    pane_id: usize,
};

pub const FocusPanePtyPayload = struct {
    pane_id: usize,
};

pub const WriteToPanePayload = struct {
    pane_id: usize,
    bytes: []const u8,
    free_after_use: bool = false,
};

pub const WriteToPaneBytesPayload = struct {
    pane_id: usize,
    bytes: []const u8,
};

// ---------------------------------------------------------------------------
// PtyThread
// ---------------------------------------------------------------------------

/// All per-pane state bundled as a single struct (avoids scattered HashMaps).
const PaneInfo = struct {
    reader_thread: std.Thread,
    child_pid: u32,
    fd: i32,
    tab_id: usize,
    /// Set to true to make the reader thread leave its poll loop. Heap-owned
    /// so its address stays stable while the map rehashes.
    stop: *std.atomic.Value(bool),
    /// Last window size pushed to the PTY. Used to skip redundant
    /// TIOCSWINSZ ioctls, which can deliver spurious SIGWINCH to a running
    /// foreground job.
    cols: u16,
    rows: u16,
};

/// PTY management thread — spawns terminal processes and reads their output.
pub const PtyThread = struct {
    pub const Error = error{
        ForkFailed,
        PaneNotFound,
        WriteFailed,
    };
    allocator: std.mem.Allocator,
    bus: Bus(PtyInstruction),
    running: bool,

    /// Per-pane state keyed by pane_id (single map, not three scattered ones).
    panes: std.AutoHashMap(u32, PaneInfo),

    /// Currently focused pane_id (for resize and signal targeting).
    active_pane_id: u32,

    /// Allocator used for duplicating strings sent through channels.
    /// (Ownership: strings created here are freed by the screen thread.)
    string_allocator: std.mem.Allocator,

    /// Per-pane CWD tracking (pane_id → cwd string).
    /// Strings are allocated with string_allocator, freed in deinit.
    pane_cwds: std.AutoHashMap(u32, []const u8),

    /// `default_shell` / `default_cwd` from the config file (borrowed from the
    /// server's runtime config — outlives this thread). Used for panes started
    /// without an explicit command / working directory.
    default_shell: ?[]const u8 = null,
    default_cwd: ?[]const u8 = null,
    /// Owned copies set at runtime by `zeg options` (null for config borrows).
    default_shell_owned: ?[]u8 = null,
    default_cwd_owned: ?[]u8 = null,

    pub fn init(allocator: std.mem.Allocator, bus: Bus(PtyInstruction)) PtyThread {
        return .{
            .allocator = allocator,
            .bus = bus,
            .running = false,
            .panes = std.AutoHashMap(u32, PaneInfo).init(allocator),
            .active_pane_id = 0,
            .string_allocator = allocator,
            .pane_cwds = std.AutoHashMap(u32, []const u8).init(allocator),
        };
    }

    /// Apply `default_shell` / `default_cwd` from the config file.
    pub fn setDefaults(self: *PtyThread, shell: ?[]const u8, cwd: ?[]const u8) void {
        self.default_shell = shell;
        self.default_cwd = cwd;
    }

    pub fn deinit(self: *PtyThread) void {
        // Join reader threads, kill children, and close FDs for all panes.
        // Reaching here means the server is shutting down (kill_session or a
        // signal), which is the only path that terminates pane processes.
        if (self.panes.count() > 0) {
            logging.log(.info, "pty", "server shutting down: terminating {d} pane process(es)", .{self.panes.count()});
        }
        // First pass: signal every reader to stop and ask every child to
        // terminate. The reader polls with a short timeout, so it leaves its
        // read loop promptly (closing the master fd does not wake a blocked
        // read() on macOS).
        var iter = self.panes.valueIterator();
        while (iter.next()) |info| {
            info.stop.store(true, .release);
            _ = C.kill(@as(i32, @intCast(info.child_pid)), SIGTERM);
        }
        // Second pass: join readers, close fds, free the stop flags.
        iter = self.panes.valueIterator();
        while (iter.next()) |info| {
            info.reader_thread.join();
            _ = C.close(info.fd);
            self.allocator.destroy(info.stop);
        }
        self.panes.deinit();

        // Free all CWD strings
        var cwd_iter = self.pane_cwds.valueIterator();
        while (cwd_iter.next()) |cwd| {
            self.allocator.free(cwd.*);
        }
        if (self.default_shell_owned) |v| self.allocator.free(v);
        if (self.default_cwd_owned) |v| self.allocator.free(v);
        self.pane_cwds.deinit();
    }

    /// Main event loop — processes PtyInstructions until exit.
    pub fn run(self: *PtyThread) void {
        self.running = true;
        defer self.running = false;

        while (self.running) {
            const instr = self.bus.recv() orelse break;
            self.handle(instr) catch |err| {
                logging.log(.err, "pty", "error handling instruction: {}", .{err});
            };
        }
    }

    /// Dispatch a single PtyInstruction.
    fn handle(self: *PtyThread, instr: PtyInstruction) !void {
        switch (instr) {
            .new_tab => |p| {
                // Spawn terminal for the first pane in a new tab
                const pane_id: u32 = @intCast(p.pid);
                try self.spawnTerminal(pane_id, p.tab_id, null, null, 80, 24, false, false, null, false);
            },
            .new_pane => |p| {
                const pane_id: u32 = @intCast(p.pane_id);
                const actual_cols = p.cols orelse 80;
                const actual_rows = p.rows orelse 24;
                try self.spawnTerminal(
                    pane_id,
                    p.tab_id,
                    p.command,
                    p.cwd,
                    actual_cols,
                    actual_rows,
                    p.command_owned,
                    p.cwd_owned,
                    p.pane_role,
                    p.pane_role_owned,
                );
            },
            .terminal_bytes => |p| {
                // PTY output from reader thread → forward to screen
                // (This is handled in the readerThread directly)
                // NO-OP: reader threads send directly to screen
                _ = p;
            },
            .resize => |p| {
                self.resizePanesInTab(p.tab_id, @intCast(p.cols), @intCast(p.rows));
            },
            .resize_pane => |p| {
                self.resizePane(p.pane_id, p.cols, p.rows);
            },
            .close_pane => |p| {
                self.closePane(@intCast(p.pane_id));
            },
            .exit => {
                self.running = false;
            },
            .focus_pane_id => |p| {
                self.active_pane_id = @intCast(p.pane_id);
            },
            .write_to_pane_id => |p| {
                logging.log(.trace, "pty", "write_to_pane_id pane_id={d} bytes_len={d}", .{ p.pane_id, p.bytes.len });
                self.writeToPane(@intCast(p.pane_id), p.bytes) catch |err| {
                    logging.log(.err, "pty", "write_to_pane_id error: {}", .{err});
                };
                // Some callers hand us ownership (allocated with the same
                // shared allocator); release it now that the bytes are written.
                if (p.free_after_use) self.allocator.free(p.bytes);
            },
            .write_to_pane_id_with_bytes => |p| {
                self.writeToPane(@intCast(p.pane_id), p.bytes) catch {};
            },
            .close_tab => |p| {
                // Close all panes in the specified tab
                var to_remove: [256]u32 = undefined;
                var count: usize = 0;
                var iter = self.panes.iterator();
                while (iter.next()) |entry| {
                    if (entry.value_ptr.tab_id == p.tab_id) {
                        to_remove[count] = entry.key_ptr.*;
                        count += 1;
                    }
                }
                for (to_remove[0..count]) |pid| {
                    self.closePane(pid);
                }
            },
            .go_to_tab => |p| {
                // Focus first pane in the specified tab
                var iter = self.panes.iterator();
                while (iter.next()) |entry| {
                    if (entry.value_ptr.tab_id == p.tab_id) {
                        self.active_pane_id = entry.key_ptr.*;
                        break;
                    }
                }
            },
            .drop_to_shell_in_pane => |p| {
                // Kill the current process and spawn a new shell in its place
                const info = self.panes.get(p.pane_id) orelse return;
                const tab_id = info.tab_id;
                self.closePane(p.pane_id);
                self.spawnTerminal(p.pane_id, tab_id, null, null, 80, 24, false, false, null, false) catch |err| {
                    logging.log(.err, "pty", "drop_to_shell_in_pane spawn failed: {}", .{err});
                };
            },
            .dump_layout => |p| {
                _ = p;
                logging.log(.debug, "pty", "dump_layout (layout info not available in PTY thread)", .{});
            },
            .dump_layout_to_plugin => |p| {
                _ = p;
                logging.log(.debug, "pty", "dump_layout_to_plugin (layout info not available in PTY thread)", .{});
            },
            .log_layout_to_hd => {
                logging.log(.debug, "pty", "log_layout_to_hd (layout logging not available in PTY thread)", .{});
            },
            .override_layout => {
                logging.log(.debug, "pty", "override_layout (layout override not available in PTY thread)", .{});
            },
            .reconfigure => |p| {
                logging.log(.debug, "pty", "reconfigure (config reload not available in PTY thread, len={d})", .{p.config.len});
            },
            .set_default_shell => |p| {
                if (self.default_shell_owned) |old| self.allocator.free(old);
                if (p.value.len > 0) {
                    self.default_shell_owned = p.value;
                    self.default_shell = p.value;
                } else {
                    self.default_shell_owned = null;
                    self.default_shell = null;
                    self.allocator.free(p.value);
                }
            },
            .set_default_cwd => |p| {
                if (self.default_cwd_owned) |old| self.allocator.free(old);
                if (p.value.len > 0) {
                    self.default_cwd_owned = p.value;
                    self.default_cwd = p.value;
                } else {
                    self.default_cwd_owned = null;
                    self.default_cwd = null;
                    self.allocator.free(p.value);
                }
            },
            .fill_plugin_cwd => |p| {
                // Store CWD for the given pane
                const owned = self.allocator.dupe(u8, p.cwd) catch return;
                self.pane_cwds.put(p.pane_id, owned) catch {
                    self.allocator.free(owned);
                    return;
                };
                logging.log(.debug, "pty", "fill_plugin_cwd pane_id={d} cwd={s}", .{ p.pane_id, p.cwd });
            },
            .get_pane_cwd => |p| {
                const cwd = self.pane_cwds.get(p.pane_id) orelse {
                    logging.log(.debug, "pty", "get_pane_cwd pane_id={d} — no CWD stored", .{p.pane_id});
                    return;
                };
                logging.log(.debug, "pty", "get_pane_cwd pane_id={d} cwd={s}", .{ p.pane_id, cwd });
            },
            .notify_cwd_from_osc => |p| {
                // Store CWD reported by the terminal via OSC escape sequence
                const owned = self.allocator.dupe(u8, p.cwd) catch return;
                self.pane_cwds.put(p.pane_id, owned) catch {
                    self.allocator.free(owned);
                    return;
                };
                logging.log(.trace, "pty", "notify_cwd_from_osc pane_id={d} cwd={s}", .{ p.pane_id, p.cwd });
            },
            .report_plugin_cwd => |p| {
                const owned = self.allocator.dupe(u8, p.cwd) catch return;
                self.pane_cwds.put(p.pane_id, owned) catch {
                    self.allocator.free(owned);
                    return;
                };
                // TODO: also send CWD to plugin thread
                logging.log(.debug, "pty", "report_plugin_cwd pane_id={d} cwd={s} (not yet sent to plugin)", .{ p.pane_id, p.cwd });
            },
            .get_pane_pid => |p| {
                const info = self.panes.get(p.pane_id) orelse {
                    logging.log(.debug, "pty", "get_pane_pid pane_id={d} not found", .{p.pane_id});
                    return;
                };
                logging.log(.trace, "pty", "get_pane_pid pane_id={d} pid={d}", .{ p.pane_id, info.child_pid });
            },
            .get_pane_running_command => |p| {
                const info = self.panes.get(p.pane_id) orelse {
                    logging.log(.debug, "pty", "get_pane_running_command pane_id={d} not found", .{p.pane_id});
                    return;
                };
                logging.log(.trace, "pty", "get_pane_running_command pane_id={d} pid={d}", .{ p.pane_id, info.child_pid });
            },
            .list_clients_metadata => |p| {
                _ = p;
                logging.log(.debug, "pty", "list_clients_metadata (client info not available in PTY thread)", .{});
            },
            .list_clients_to_plugin => {
                logging.log(.debug, "pty", "list_clients_to_plugin (client info not available in PTY thread)", .{});
            },
            .send_sigint_to_pane => |p| {
                self.signalPane(p.pane_id, SIGINT);
            },
            .send_sigkill_to_pane => |p| {
                self.signalPane(p.pane_id, SIGKILL);
            },
            .send_signal => |p| {
                self.signalPane(p.pane_id, p.signal);
            },
            .update_active_pane => |p| {
                self.active_pane_id = p.pane_id;
            },
            .rerun_command_pane => |p| {
                // Close the pane and re-spawn a shell.
                // Full implementation would store the original command and re-execute it.
                const info = self.panes.get(p.pane_id) orelse return;
                const tab_id = info.tab_id;
                self.closePane(p.pane_id);
                self.spawnTerminal(p.pane_id, tab_id, null, null, 80, 24, false, false, null, false) catch |err| {
                    logging.log(.err, "pty", "rerun_command_pane spawn failed: {}", .{err});
                };
            },
            .spawn_in_place_terminal => |p| {
                // Close the existing pane and spawn a new terminal in its place
                const info = self.panes.get(p.pane_id) orelse return;
                const tab_id = info.tab_id;
                self.closePane(p.pane_id);
                self.spawnTerminal(p.pane_id, tab_id, null, null, 80, 24, false, false, null, false) catch |err| {
                    logging.log(.err, "pty", "spawn_in_place_terminal spawn failed: {}", .{err});
                };
            },
            .save_session_to_disk => {
                logging.log(.debug, "pty", "save_session_to_disk (session persistence handled in screen thread)", .{});
            },
        }
    }

    // -----------------------------------------------------------------------
    // Core PTY operations
    // -----------------------------------------------------------------------

    /// Build a termios struct with ICRNL and other cooked-mode flags.
    ///
    /// forkpty(NULL) inherits the current terminal's termios settings.
    /// Since the client calls enableRawMode() which clears ICRNL, the PTY
    /// child would inherit raw-mode settings — meaning \r (Enter) sent to
    /// the master fd would NOT be converted to \n on the slave side, and
    /// the shell would receive carriage-return-only. This function builds
    /// an explicit termios with cooked-mode flags so Enter works properly.
    fn getPtyTermios() Termios {
        var t = std.mem.zeroes(Termios);
        switch (builtin.os.tag) {
            .linux => {
                t.c_iflag = 0x00000100 | 0x00000002 | 0x00000010 | 0x00000400 | 0x00000800; // ICRNL|BRKINT|INPCK|IXON|IXANY
                t.c_oflag = 0x00000001 | 0x00000004; // OPOST|ONLCR
                t.c_cflag = 0x00000030 | 0x00000080 | 0x00000800; // CS8|CREAD|CLOCAL
                t.c_lflag = 0x00000002 | 0x00000001 | 0x00000008 | 0x00000010; // ICANON|ISIG|ECHO|ECHOE
                // Linux NCCS=32 control characters.
                t.c_cc[0] = 0x03; // VINTR
                t.c_cc[1] = 0x1c; // VQUIT
                t.c_cc[2] = 0x7f; // VERASE
                t.c_cc[3] = 0x15; // VKILL
                t.c_cc[4] = 0x04; // VEOF
                t.c_cc[5] = 0; // VTIME
                t.c_cc[6] = 1; // VMIN
                t.c_cc[8] = 0x11; // VSTART
                t.c_cc[9] = 0x13; // VSTOP
                t.c_cc[10] = 0x1a; // VSUSP
                t.c_cc[14] = 0x17; // VWERASE
                t.c_cc[15] = 0x16; // VLNEXT
            },
            else => {
                t.c_iflag = 0x00000100 | 0x00000002 | 0x00000010 | 0x00000200 | 0x00000800; // ICRNL|BRKINT|INPCK|IXON|IXANY
                t.c_oflag = 0x00000001 | 0x00000002; // OPOST|ONLCR
                t.c_cflag = 0x00000300 | 0x00000800 | 0x00008000; // CS8|CREAD|CLOCAL
                t.c_lflag = 0x00000100 | 0x00000080 | 0x00000008 | 0x00000002; // ICANON|ISIG|ECHO|ECHOE
                // macOS NCCS=20 control characters. These must not stay zero:
                // VINTR=0 would make the line discipline stop treating 0x03 as
                // interrupt, so Ctrl+C would never generate SIGINT in a pane.
                t.c_cc[0] = 0x04; // VEOF
                t.c_cc[3] = 0x7f; // VERASE
                t.c_cc[4] = 0x17; // VWERASE
                t.c_cc[5] = 0x15; // VKILL
                t.c_cc[6] = 0x12; // VREPRINT
                t.c_cc[8] = 0x03; // VINTR
                t.c_cc[9] = 0x1c; // VQUIT
                t.c_cc[10] = 0x1a; // VSUSP
                t.c_cc[12] = 0x11; // VSTART
                t.c_cc[13] = 0x13; // VSTOP
                t.c_cc[14] = 0x16; // VLNEXT
                t.c_cc[15] = 0x0f; // VDISCARD
                t.c_cc[16] = 1; // VMIN
                t.c_cc[17] = 0; // VTIME
            },
        }
        return t;
    }

    /// Spawn a terminal process via forkpty.
    ///
    /// Creates a new PTY, forks, executes the user's shell (or the given
    /// command) in the child, and spawns a reader thread in the parent.
    /// `cols` and `rows` set the initial PTY window size (default 80×24).
    fn spawnTerminal(
        self: *PtyThread,
        pane_id: u32,
        tab_id: usize,
        command: ?[]const u8,
        cwd: ?[]const u8,
        cols: u16,
        rows: u16,
        command_owned: bool,
        cwd_owned: bool,
        pane_role: ?[]const u8,
        pane_role_owned: bool,
    ) !void {
        logging.log(.info, "pty", "spawnTerminal pane_id={d} tab_id={d} cols={d} rows={d} cmd='{s}'", .{ pane_id, tab_id, cols, rows, command orelse "<shell>" });

        // Winsize struct (matches C layout)
        const Winsize = extern struct {
            ws_row: u16,
            ws_col: u16,
            ws_xpixel: u16,
            ws_ypixel: u16,
        };

        var master_fd: i32 = undefined;
        const ws = Winsize{
            .ws_row = rows,
            .ws_col = cols,
            .ws_xpixel = 0,
            .ws_ypixel = 0,
        };
        const pty_termios = getPtyTermios();

        // Prepare every string the child needs *before* forking. The child of a
        // multi-threaded process must not allocate: in Debug builds the shared
        // allocator is a mutex-protected `DebugAllocator`, and another thread
        // may hold that lock at fork time — the child would then deadlock
        // before `exec`, leaving the pane with a PTY but no shell. The buffers
        // below are inherited copy-on-write and freed by the parent after fork.
        const chdir_z: ?[:0]u8 = if (cwd orelse self.default_cwd) |dir|
            (self.allocator.dupeSentinel(u8, dir, 0) catch null)
        else
            null;
        defer if (chdir_z) |z| self.allocator.free(z);

        const shell_name = self.default_shell orelse getDefaultShell();
        const shell_z = self.allocator.dupeSentinel(u8, shell_name, 0) catch return error.OutOfMemory;
        defer self.allocator.free(shell_z);

        const cmd_z: ?[:0]u8 = if (command) |cmd|
            (self.allocator.dupeSentinel(u8, cmd, 0) catch return error.OutOfMemory)
        else
            null;
        defer if (cmd_z) |z| self.allocator.free(z);

        // Pane identity / role for child processes (file-tree TUI and tools).
        var pane_id_buf: [24]u8 = undefined;
        const pane_id_str = std.fmt.bufPrint(&pane_id_buf, "{d}", .{pane_id}) catch return error.OutOfMemory;
        const pane_id_z = self.allocator.dupeSentinel(u8, pane_id_str, 0) catch return error.OutOfMemory;
        defer self.allocator.free(pane_id_z);

        var tab_id_buf: [24]u8 = undefined;
        const tab_id_str = std.fmt.bufPrint(&tab_id_buf, "{d}", .{tab_id}) catch return error.OutOfMemory;
        const tab_id_z = self.allocator.dupeSentinel(u8, tab_id_str, 0) catch return error.OutOfMemory;
        defer self.allocator.free(tab_id_z);

        const role_z: ?[:0]u8 = if (pane_role) |role|
            (self.allocator.dupeSentinel(u8, role, 0) catch return error.OutOfMemory)
        else
            null;
        defer if (role_z) |z| self.allocator.free(z);

        const child_pid = C.forkpty(&master_fd, null, &pty_termios, &ws);
        if (child_pid < 0) {
            logging.log(.err, "pty", "forkpty failed: {}", .{child_pid});
            return error.ForkFailed;
        }

        if (child_pid == 0) {
            // ---- Child process ----
            // Reset signal mask inherited from the daemon (SIGHUP/SIGPIPE are blocked
            // in parent threads). The child should have default signal handling so
            // it receives SIGHUP on PTY close and can be managed normally.
            {
                const Csig = struct {
                    extern "c" fn sigemptyset(set: *std.c.sigset_t) i32;
                    extern "c" fn sigfillset(set: *std.c.sigset_t) i32;
                    extern "c" fn pthread_sigmask(how: i32, set: ?*const std.c.sigset_t, old: ?*std.c.sigset_t) i32;
                };
                var all: std.c.sigset_t = undefined;
                _ = Csig.sigfillset(&all);
                _ = Csig.pthread_sigmask(2, &all, null); // SIG_UNBLOCK = 2
            }

            // Restore the default SIGPIPE disposition: the parent process
            // ignores SIGPIPE (Rust-compatible), and SIG_IGN is inherited
            // across exec, which would otherwise make every shell command in
            // a pipeline ignore SIGPIPE. The child must get the normal
            // semantics.
            {
                const Csigpipe = struct {
                    extern "c" fn signal(sig: i32, handler: usize) usize;
                };
                const SIGPIPE: i32 = 13;
                const SIG_DFL: usize = 0;
                _ = Csigpipe.signal(SIGPIPE, SIG_DFL);
            }

            // Change to cwd if provided (falling back to `default_cwd`). The
            // path was prepared before fork; do not allocate here.
            if (chdir_z) |dir_z| {
                const Cd = struct { extern "c" fn chdir(path: [*:0]const u8) i32; };
                _ = Cd.chdir(dir_z);
            }

            // Set ZEG environment variable so programs and plugins can
            // detect that they are running inside a zeg multiplexer.
            _ = C.setenv("ZEG", "0", 1);

            // Pane identity is used by `zeg file-tree` and other helpers to
            // avoid targeting themselves and to address their tab/session.
            _ = C.setenv("ZEG_PANE_ID", pane_id_z, 1);
            _ = C.setenv("ZEG_TAB_ID", tab_id_z, 1);
            if (role_z) |rz| {
                _ = C.setenv("ZEG_PANE_ROLE", rz, 1);
            } else {
                // Don't inherit a stale role when zeg itself was launched
                // from inside a role-bearing pane.
                _ = C.unsetenv("ZEG_PANE_ROLE");
            }

            // Set TERM for proper cursor movement and color support
            _ = C.setenv("TERM", "xterm-256color", 1);

            // A pane is not the host terminal's shell session. macOS
            // Terminal.app exports TERM_SESSION_ID, and
            // /etc/zshrc_Apple_Terminal then sources + removes
            // ~/.zsh_sessions/<id>.session in every shell that has it. All
            // panes share the outer id, so on resurrection (many shells start
            // at once) they race on that file, printing "Restored session" and
            // "rm: ... No such file or directory". Drop it for pane shells.
            _ = C.unsetenv("TERM_SESSION_ID");

            if (cmd_z) |cmd_c| {
                // Execute the specified command via shell. All strings were
                // prepared before fork (no allocation in the child).
                var argv: [4]?[*:0]const u8 = .{ shell_z, "-c", cmd_c, null };
                _ = C.execvp(shell_z, &argv);
            } else {
                // Execute the default shell (config `default_shell` wins over $SHELL)
                var argv: [2]?[*:0]const u8 = .{ shell_z, null };
                _ = C.execvp(shell_z, &argv);
                // If exec fails, try execlp as fallback
                _ = C.execlp(shell_z, shell_z, @as(?[*:0]const u8, null));
            }

            // If we get here, exec failed — exit child
            const Cx = struct { extern "c" fn _exit(status: i32) noreturn; };
            Cx._exit(1);
        }

        // ---- Parent process ----
        // Free buffers whose ownership was transferred with the message (the
        // forked child has its own copy, so this is safe immediately).
        defer {
            if (command_owned) {
                if (command) |c| self.allocator.free(c);
            }
            if (cwd_owned) {
                if (cwd) |c| self.allocator.free(c);
            }
            if (pane_role_owned) {
                if (pane_role) |r| self.allocator.free(r);
            }
        }
        // Spawn a reader thread for this pane, then record all state in a single map entry
        logging.log(.debug, "pty", "child_pid={d} master_fd={d}", .{ child_pid, master_fd });
        const bus_senders = self.bus.senders.clone();
        const stop = try self.allocator.create(std.atomic.Value(bool));
        stop.* = .init(false);
        const thread = std.Thread.spawn(.{}, readerThread, .{
            self.allocator,
            pane_id,
            tab_id,
            master_fd,
            child_pid,
            bus_senders,
            stop,
        }) catch |err| {
            self.allocator.destroy(stop);
            return err;
        };
        self.panes.put(pane_id, .{
            .reader_thread = thread,
            .child_pid = @intCast(child_pid),
            .fd = master_fd,
            .tab_id = tab_id,
            .stop = stop,
            .cols = cols,
            .rows = rows,
        }) catch |err| {
            stop.store(true, .release);
            _ = C.kill(@as(i32, @intCast(child_pid)), SIGKILL);
            thread.join();
            self.allocator.destroy(stop);
            return err;
        };
    }

    /// Close a pane — stop the reader, kill the child, then join/close/free.
    fn closePane(self: *PtyThread, pane_id: u32) void {
        const info = self.panes.get(pane_id) orelse return;
        logging.log(.info, "pty", "close_pane pane_id={d}: terminating process (only on explicit pane close)", .{pane_id});
        info.stop.store(true, .release);
        _ = C.kill(@as(i32, @intCast(info.child_pid)), SIGTERM);
        info.reader_thread.join();
        _ = C.close(info.fd);
        self.allocator.destroy(info.stop);
        _ = self.panes.remove(pane_id);
    }

    /// Write bytes to a pane's PTY master fd (stdin of the child process).
    fn writeToPane(self: *PtyThread, pane_id: u32, bytes: []const u8) !void {
        const info = self.panes.get(pane_id) orelse return error.PaneNotFound;
        var written: usize = 0;
        while (written < bytes.len) {
            const n = C.write(info.fd, bytes.ptr + written, bytes.len - written);
            if (n < 0) return error.WriteFailed;
            written += @as(usize, @intCast(n));
        }
    }

    /// Resize a pane's terminal.
    fn resizePane(self: *PtyThread, pane_id: u32, cols: u16, rows: u16) void {
        const info = self.panes.getPtr(pane_id) orelse return;
        // Skip the ioctl when nothing changed: an attach/render often repeats
        // the same size, and a redundant TIOCSWINSZ can deliver a spurious
        // SIGWINCH to the pane's foreground job.
        if (info.cols == cols and info.rows == rows) return;
        const Winsize = extern struct {
            ws_row: u16,
            ws_col: u16,
            ws_xpixel: u16,
            ws_ypixel: u16,
        };
        logging.log(.debug, "pty", "resizePane pane_id={d} {d}x{d} -> {d}x{d}", .{ pane_id, info.cols, info.rows, cols, rows });
        var ws = Winsize{ .ws_row = rows, .ws_col = cols, .ws_xpixel = 0, .ws_ypixel = 0 };
        _ = C.ioctl(info.fd, TIOCSWINSZ, &ws);
        info.cols = cols;
        info.rows = rows;
    }

    /// Resize all panes belonging to a given tab.
    fn resizePanesInTab(self: *PtyThread, tab_id: usize, cols: u16, rows: u16) void {
        var iter = self.panes.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.tab_id == tab_id) {
                self.resizePane(entry.key_ptr.*, cols, rows);
            }
        }
    }

    /// Send a signal to a pane's child process.
    fn signalPane(self: *PtyThread, pane_id: u32, sig: i32) void {
        const info = self.panes.get(pane_id) orelse {
            logging.log(.warn, "pty", "signalPane pane_id={d} not found", .{pane_id});
            return;
        };
        logging.log(.debug, "pty", "signalPane pane_id={d} sig={d}", .{ pane_id, sig });
        _ = C.kill(@as(i32, @intCast(info.child_pid)), sig);
    }
};

// ---------------------------------------------------------------------------
// Reader thread — per-pane PTY output reader
// ---------------------------------------------------------------------------

/// Reader thread function: reads PTY output and forwards to screen.
///
/// Runs in a dedicated thread per pane. Reads bytes from the PTY master fd
/// and sends them to the screen thread via the bus senders.
fn readerThread(allocator: std.mem.Allocator, pane_id: u32, tab_id: usize, fd: i32, child_pid: i32, senders: ThreadSenders, stop: *std.atomic.Value(bool)) void {
    var buf: [READ_BUF_SIZE]u8 = undefined;

    while (true) {
        if (stop.load(.acquire)) break;
        // Poll with a timeout instead of a blocking read: closing the master
        // fd does not reliably wake a reader blocked in read() (notably on
        // macOS), so shutdown would otherwise hang joining this thread.
        var pfd = [_]PollFd{.{ .fd = fd, .events = POLLIN, .revents = 0 }};
        const poll_rc = C.poll(&pfd, 1, 50);
        if (poll_rc < 0) break;
        if (poll_rc == 0) continue; // timeout — re-check `stop`
        const n = C.read(fd, &buf, buf.len);
        if (n <= 0) {
            // EOF or error — pane has closed
            logging.log(.debug, "pty", "readerThread pane_id={d} EOF/error n={d}", .{ pane_id, n });
            break;
        }
        const bytes = buf[0..@as(usize, @intCast(n))];

        // Send the output to the screen thread.
        // The bytes are stack-allocated, so we need owned memory. Use the
        // pty thread's allocator (the server's), so the screen thread — which
        // shares it — can free the payload.
        const owned = allocator.dupe(u8, bytes) catch {
            // Allocation failure — drop these bytes. The terminal output is lost
            // but the PTY child process continues running. Backpressure signaling
            // (e.g. CTS flow control) would require OS-level PTY buffer management.
            logging.log(.err, "pty", "dropped {d} bytes from pane {d} (oom)", .{ bytes.len, pane_id });
            continue;
        };

        logging.log(.trace, "pty", "readerThread pane_id={d} read {d} bytes", .{ pane_id, n });
        senders.sendToScreen(.{ .pty_bytes = .{
            .tab_id = @intCast(tab_id),
            .pane_id = pane_id,
            .bytes = owned,
        } }) catch {};
        // Note: render is NOT sent here — the pty_bytes handler in screen
        // already calls renderToBus() after processing the bytes.
    }

    // Reap the child and extract its exit status for held-pane notices.
    // Bounded WNOHANG loop with SIGKILL escalation: a SIGTERM-ignoring child
    // must not block the pty worker's shutdown join forever.
    var status: i32 = 0;
    var reaped = false;
    var waited_ms: usize = 0;
    // When shutting down/closing, give the child a short grace period before
    // force-killing it; a naturally-exited child is reaped immediately anyway.
    const grace_ms: usize = if (stop.load(.acquire)) 200 else 2000;
    while (waited_ms < grace_ms) : (waited_ms += 10) {
        const r = C.waitpid(child_pid, &status, WNOHANG);
        if (r == child_pid or r < 0) {
            reaped = true;
            break;
        }
        _ = C.usleep(10_000);
    }
    if (!reaped) {
        _ = C.kill(child_pid, SIGKILL);
        _ = C.waitpid(child_pid, &status, 0);
    }
    const exit_status: ?i32 = if ((status & 0x7f) == 0)
        @as(?i32, @intCast((status >> 8) & 0xff))
    else
        null;

    // Send pane-exit notification to screen
    senders.sendToScreen(.{ .pane_exit = .{
        .pane_id = pane_id,
        .exit_status = exit_status,
    } }) catch {};
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

/// Get the default shell for the current platform.
///
/// Order: `$SHELL`, then `/bin/bash`, then `/bin/sh`. The bash step matters in
/// WSL, where `$SHELL` is often unset when the process tree is started from the
/// Windows side (scheduled tasks, `wsl.exe -e ...`, IDE integrations): without
/// it panes would silently get `/bin/sh` (dash) instead of the user's shell.
pub fn getDefaultShell() []const u8 {
    if (std.c.getenv("SHELL")) |shell| {
        const s = std.mem.span(shell);
        // A stale `$SHELL` (pointing at a shell this container/distro does not
        // have) would kill every new pane, so only accept an existing binary.
        if (s.len > 0 and fileExists(s)) return s;
    }
    if (fileExists("/bin/bash")) return "/bin/bash";
    return "/bin/sh";
}

/// True when `path` exists (regular file or symlink).
fn fileExists(path: []const u8) bool {
    const z_path = std.heap.page_allocator.dupeSentinel(u8, path, 0) catch return false;
    defer std.heap.page_allocator.free(z_path);
    return C.access(z_path.ptr, 0) == 0; // F_OK
}

// ===========================================================================
// Tests
// ===========================================================================

test "zeg server pty getDefaultShell 返回可用的 shell" {
    const shell = getDefaultShell();
    try std.testing.expect(shell.len > 0);
    try std.testing.expect(std.mem.startsWith(u8, shell, "/"));
}

test "zeg server pty PtyInstruction 构造" {
    const instr: PtyInstruction = .exit;
    try std.testing.expect(instr == .exit);
}

test "zeg server pty PtyThread init/deinit" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(PtyInstruction).init(std.testing.allocator);
    defer ch.deinit();

    var pt = PtyThread.init(std.testing.allocator, Bus(PtyInstruction).init(&ch, .{}));
    defer pt.deinit();

    try std.testing.expect(!pt.running);
}

test "zeg server pty getDefaultShell 返回非空" {
    const shell = getDefaultShell();
    try std.testing.expect(shell.len > 0);
}

test "zeg server pty closePane 处理不存在的窗格" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(PtyInstruction).init(std.testing.allocator);
    defer ch.deinit();

    var pt = PtyThread.init(std.testing.allocator, Bus(PtyInstruction).init(&ch, .{}));
    defer pt.deinit();

    // Should not crash when closing a non-existent pane
    pt.closePane(999);
    try std.testing.expect(true);
}

test "zeg server pty writeToPane 处理不存在的窗格" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(PtyInstruction).init(std.testing.allocator);
    defer ch.deinit();

    var pt = PtyThread.init(std.testing.allocator, Bus(PtyInstruction).init(&ch, .{}));
    defer pt.deinit();

    // Should return error for non-existent pane
    const result = pt.writeToPane(999, "hello");
    try std.testing.expect(result == error.PaneNotFound);
}

test "zeg server pty resizePane 处理不存在的窗格" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(PtyInstruction).init(std.testing.allocator);
    defer ch.deinit();

    var pt = PtyThread.init(std.testing.allocator, Bus(PtyInstruction).init(&ch, .{}));
    defer pt.deinit();

    // Should not crash when resizing a non-existent pane
    pt.resizePane(999, 80, 24);
    try std.testing.expect(true);
}
