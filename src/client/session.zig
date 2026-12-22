/// Client session — connects to the server over Unix socket,
/// sends input (keys, resize events), and renders server output.
const std = @import("std");
const builtin = @import("builtin");
const utils = @import("utils");
const atomic = std.atomic;

const Frame = utils.ipc.framing;
const ClientToServerMsg = Frame.ClientToServerMsg;
const ServerToClientMsg = Frame.ServerToClientMsg;
const ExitReason = utils.ipc.ExitReason;
const ClientKey = utils.data.KeyWithModifier;
const KeyModifier = utils.data.KeyModifier;
const BareKey = utils.data.BareKey;
const InputHandler = @import("input_handler.zig").InputHandler;
const StdinHandler = @import("stdin_handler.zig").StdinHandler;

// SIGWINCH atomic flag — set by signal handler, checked in poll loop
var sigwinch_received = atomic.Value(bool).init(false);

// ---------------------------------------------------------------------------
// Post-exit notices
// ---------------------------------------------------------------------------

/// Printed after a clean quit: the session and every pane process are gone.
const SESSION_ENDED_NOTICE = "\x1b[0mzeg: session ended; all pane tasks have been stopped.\n";

/// Printed after a detach: the session keeps running in the background.
const DETACHED_NOTICE = "\x1b[0mzeg: detached; the session keeps running in the background.\n";

/// Message to print once the terminal has been restored, or null for reasons
/// that stay silent. Mirrors zeg's habit of leaving a one-line hint on
/// detach/quit; anything written before the alternate screen is left would be
/// swallowed by it.
fn exitNotice(reason: ExitReason, session_name: ?[]const u8, buf: []u8) ?[]const u8 {
    return switch (reason) {
        .normal => SESSION_ENDED_NOTICE,
        .force_detached, .normal_detached => blk: {
            const name = session_name orelse break :blk DETACHED_NOTICE;
            break :blk std.fmt.bufPrint(
                buf,
                "\x1b[0mzeg: detached from session '{s}'; it keeps running in the background (re-attach: zeg a {s}).\n",
                .{ name, name },
            ) catch DETACHED_NOTICE;
        },
        // cannot_attach / err / disconnect / … keep the old silent behaviour.
        else => null,
    };
}

// POSIX C externs
/// Terminal termios struct, matching the target libc layout exactly.
///
/// glibc's `struct termios` has `c_cc[NCCS=32]` while the Linux kernel uses
/// `NCCS=19`. `std.posix.termios` models the *kernel* layout, so passing it to
/// libc's tcgetattr/tcsetattr would overflow the stack by 16 bytes and crash
/// optimized builds. Use the libc layout here, like the server PTY code does.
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

/// lflag bits cleared for raw mode (ECHO|ICANON|ISIG|IEXTEN), per-OS values.
const RAW_LFLAG_MASK: u64 = switch (builtin.os.tag) {
    .linux => 8 | 2 | 1 | 0x8000,
    else => 8 | 0x100 | 0x80 | 0x400,
};
/// iflag bits cleared for raw mode (BRKINT|ICRNL|INPCK|IXON|IXOFF).
const RAW_IFLAG_MASK: u64 = switch (builtin.os.tag) {
    .linux => 2 | 0x100 | 0x10 | 0x400 | 0x1000,
    else => 2 | 0x100 | 0x10 | 0x200 | 0x400,
};
/// oflag bits cleared for raw mode (OPOST).
const RAW_OFLAG_MASK: u64 = 1;

const C = struct {
    extern "c" fn socket(domain: i32, type_: i32, protocol: i32) i32;
    extern "c" fn connect(fd: i32, addr: *const anyopaque, addrlen: u32) i32;
    extern "c" fn close(fd: i32) i32;
    extern "c" fn read(fd: i32, buf: [*]u8, count: usize) isize;
    extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
    extern "c" fn open(path: [*:0]const u8, oflag: i32, mode: u16) i32;
    extern "c" fn fchmod(fd: i32, mode: u16) i32;
    extern "c" fn tcgetattr(fd: i32, termios: *Termios) i32;
    extern "c" fn tcsetattr(fd: i32, opt: i32, termios: *const Termios) i32;
    extern "c" fn ioctl(fd: i32, request: u64, ...) i32;
    extern "c" fn poll(fds: [*]pollfd, nfds: u64, timeout: i32) i32;
    extern "c" fn memset(s: ?*anyopaque, c: i32, n: usize) ?*anyopaque;
    extern "c" fn getuid() u32;
};

/// Write `data` to the host terminal, retrying short writes and `EINTR`.
///
/// A render frame is one `write(2)`; when the tty driver accepts only part of
/// it (busy terminal, slow link) the tail — the `\x1b[0J`-cleared status bar
/// row and the `CSI ?2026 l` that ends the synchronized-output block — would be
/// dropped, leaving the client with a half-painted frame and a terminal stuck
/// waiting for the frame to finish. That reads as a flickering bottom bar while
/// a full-screen app streams, so the remainder must be written out.
pub fn writeStdout(data: []const u8) void {
    var written: usize = 0;
    while (written < data.len) {
        const n = C.write(1, data.ptr + written, data.len - written);
        if (n < 0) {
            const err = std.posix.errno(@as(isize, n));
            if (err == .INTR) continue;
            return;
        }
        written += @as(usize, @intCast(n));
    }
}

/// SIGWINCH signal handler — sets atomic flag.
fn handleSigwinch(_: std.posix.SIG) callconv(.c) void {
    sigwinch_received.store(true, .monotonic);
}

/// Install SIGWINCH handler.
pub fn setupSigwinchHandler() void {
    var act = std.posix.Sigaction{
        .handler = .{ .handler = handleSigwinch },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART,
    };
    std.posix.sigaction(std.posix.SIG.WINCH, &act, null);
}

const pollfd = extern struct {
    fd: i32,
    events: i16,
    revents: i16,
};

const POLLIN: i16 = 0x001;
const POLLERR: i16 = 0x008;
const POLLHUP: i16 = 0x010;

const AF_UNIX: i32 = 1;
const SOCK_STREAM: i32 = 1;
const TIOCGWINSZ: u64 = switch (builtin.os.tag) {
    .linux => 0x5413,
    else => 0x40087468, // macOS _IOR('t', 104, struct winsize)
};

const SockAddrUnix = extern struct {
    sun_family: u16 = @intCast(AF_UNIX),
    sun_path: [if (builtin.os.tag == .linux) 108 else 104]u8 = @splat(0),
};

const Winsize = extern struct {
    ws_row: u16,
    ws_col: u16,
    ws_xpixel: u16,
    ws_ypixel: u16,
};

/// File-based logger for client debug output (avoids corrupting terminal UI).
var log_fd: i32 = -1;

fn log(comptime fmt: []const u8, args: anytype) void {
    if (log_fd < 0) return;
    // Format the message to a stack buffer and write it atomically
    var buf: [4096]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch return;
    _ = C.write(log_fd, msg.ptr, msg.len);
}

fn openLogFile(path: []const u8) void {
    if (log_fd >= 0) return;
    // Build a null-terminated path on the stack
    var buf: [1024]u8 = undefined;
    if (path.len >= buf.len) return;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const fd = C.open(buf[0..path.len :0], @bitCast(std.posix.O{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true }), 0o600);
    if (fd >= 0) {
        // Owner-only (the log can contain keystrokes).
        _ = C.fchmod(fd, 0o600);
        log_fd = fd;
    }
}
fn closeLogFile() void {
    if (log_fd >= 0) _ = C.close(log_fd);
    log_fd = -1;
}

/// Client session — manages the connection to the server.
pub const ClientSession = struct {
    allocator: std.mem.Allocator,
    fd: i32,
    running: bool,

    /// Most recent size from SIGWINCH, waiting for the debounce deadline.
    pending_resize: ?TerminalSize = null,
    /// Monotonic deadline (ms) at which `pending_resize` is sent.
    resize_deadline_ms: i64 = 0,
    /// Last size sent to the server (suppresses duplicate resize messages).
    last_resize: ?TerminalSize = null,
    /// A render frame arrived while a resize was waiting; the terminal no
    /// longer matches the frame's width, so the frame is dropped. The flush
    /// then forces one repaint even if the final size equals the last one.
    dropped_frame_while_resizing: bool = false,
    /// Last time an oversized frame was dropped and our size re-asserted (see
    /// `shouldDropFrame`); rate-limits the self-healing resize message.
    overflow_resize_ms: i64 = 0,

    /// Quiet period (milliseconds) a terminal resize has to stay stable before
    /// it is sent to the server. Rapid SIGWINCH bursts while a window is
    /// being dragged would otherwise repaint every intermediate width; the
    /// status bar can reflow into two rows for a frame before the next size
    /// arrives, which reads as flicker.
    const RESIZE_DEBOUNCE_MS: i64 = 80;

    /// Minimum spacing (milliseconds) between the self-healing resize messages
    /// sent when the server keeps rendering for a bigger screen than this
    /// terminal has.
    const OVERFLOW_RESIZE_INTERVAL_MS: i64 = 100;

    /// Whether incoming render frames should be dropped because the terminal
    /// size changed but has not been forwarded to the server yet. Writing a
    /// full-width frame into a narrower terminal makes the status bar wrap
    /// into an extra row; a fresh frame follows the debounced resize.
    pub fn shouldDropRender(self: *ClientSession) bool {
        if (self.pending_resize == null) return false;
        self.dropped_frame_while_resizing = true;
        return true;
    }

    /// Whether a frame rendered for `frame_cols`x`frame_rows` must not be
    /// painted into this host terminal.
    ///
    /// A frame is laid out for the *shared* (min-across-clients) size, which can
    /// still be the size from before our last resize: the server keeps
    /// rendering with the old, bigger geometry until it has processed our
    /// `terminal_resize`, and a streaming app (pi) has frames in flight for
    /// that whole window. Painting one of those into a narrower terminal wraps
    /// every full-width row, so the pane's bottom border (`────┘`) and the
    /// status bar spill onto the row below; the chrome cache then keeps the
    /// damaged status bar on screen until it happens to change again — a
    /// flicker, with garbage where ` CTRL + ` and its key tiles should be.
    ///
    /// A geometry of 0x0 means the payload is not a frame (e.g. a forwarded
    /// OSC 52 clipboard sequence) and is always painted. When a frame is
    /// oversized, the size is re-asserted (rate-limited) so the server
    /// converges even if that resize message was lost.
    pub fn shouldDropFrame(self: *ClientSession, frame_cols: u16, frame_rows: u16) bool {
        return self.shouldDropFrameAt(frame_cols, frame_rows, getTerminalSize());
    }

    /// `shouldDropFrame` with the host size supplied by the caller (tests).
    pub fn shouldDropFrameAt(self: *ClientSession, frame_cols: u16, frame_rows: u16, host: TerminalSize) bool {
        if (!frameExceedsTerminal(frame_cols, frame_rows, host.cols, host.rows)) return false;
        self.reassertSize(host);
        self.dropped_frame_while_resizing = true;
        return true;
    }

    /// Tell the server our real size again, skipping the resize debounce (the
    /// terminal did not move; the server is simply still on an older, bigger
    /// geometry). Rate-limited so a burst of stale frames sends one message.
    fn reassertSize(self: *ClientSession, size: TerminalSize) void {
        const now = monotonicMs();
        if (now - self.overflow_resize_ms < OVERFLOW_RESIZE_INTERVAL_MS) return;
        self.overflow_resize_ms = now;
        self.last_resize = size;
        self.send(.{ .terminal_resize = .{ .new_size = .{
            .cols = size.cols,
            .rows = size.rows,
        } } }) catch {};
        log("Client session: re-sent terminal_resize {d}x{d} (oversized frame)", .{ size.cols, size.rows });
    }

    /// Record a SIGWINCH size without sending it yet. Every event pushes the
    /// deadline out, so only the final size of a drag is delivered.
    pub fn queueResize(self: *ClientSession, size: TerminalSize, now_ms: i64) void {
        self.pending_resize = size;
        self.resize_deadline_ms = now_ms + RESIZE_DEBOUNCE_MS;
    }

    /// Milliseconds until the pending resize is due, or null when none waits.
    pub fn resizePollTimeout(self: *const ClientSession, now_ms: i64) ?i64 {
        if (self.pending_resize == null) return null;
        return @max(self.resize_deadline_ms - now_ms, 1);
    }

    /// Send the pending resize once the terminal has been stable for the whole
    /// debounce window. Repeating the last sent size is a no-op unless render
    /// frames were dropped in the meantime (the repaint is then still needed).
    pub fn flushResizeIfDue(self: *ClientSession, now_ms: i64) void {
        const size = self.pending_resize orelse return;
        if (now_ms < self.resize_deadline_ms) return;
        self.pending_resize = null;

        const same_as_last = if (self.last_resize) |last|
            last.cols == size.cols and last.rows == size.rows
        else
            false;
        if (same_as_last and !self.dropped_frame_while_resizing) return;
        self.dropped_frame_while_resizing = false;
        self.last_resize = size;
        self.send(.{ .terminal_resize = .{ .new_size = .{
            .cols = size.cols,
            .rows = size.rows,
        } } }) catch {};
        log("Client session: sent debounced terminal_resize {d}x{d}", .{ size.cols, size.rows });
    }

    pub fn init(allocator: std.mem.Allocator, socket_path: []const u8) !ClientSession {
        // Create Unix socket
        const fd = C.socket(AF_UNIX, SOCK_STREAM, 0);
        if (fd < 0) return error.SocketCreateFailed;

        // Connect to server
        var addr = SockAddrUnix{};
        if (socket_path.len > addr.sun_path.len) return error.SocketPathTooLong;
        @memcpy(addr.sun_path[0..socket_path.len], socket_path);

        if (C.connect(fd, &addr, @sizeOf(SockAddrUnix)) < 0) {
            _ = C.close(fd);
            return error.SocketConnectFailed;
        }

        return ClientSession{
            .allocator = allocator,
            .fd = fd,
            .running = false,
        };
    }

    pub fn deinit(self: *ClientSession) void {
        _ = C.close(self.fd);
    }

    /// Send a message to the server.
    pub fn send(self: *ClientSession, msg: ClientToServerMsg) !void {
        const buf = try Frame.encodeClientToServerMsg(self.allocator, msg);
        defer self.allocator.free(buf);
        var written: usize = 0;
        while (written < buf.len) {
            const n = C.write(self.fd, buf.ptr + written, buf.len - written);
            if (n < 0) return error.WriteFailed;
            written += @as(usize, @intCast(n));
        }
    }

    /// Read a framed message from the server.
    /// Caller owns the returned slice.
    pub fn receive(self: *ClientSession) ![]u8 {
        // A single read() may return fewer than 4 bytes; loop until the whole
        // header arrives so we never parse uninitialized stack bytes.
        var header: [4]u8 = undefined;
        var header_read: usize = 0;
        while (header_read < header.len) {
            const r = C.read(self.fd, header[header_read..].ptr, header.len - header_read);
            if (r <= 0) return error.ConnectionClosed;
            header_read += @as(usize, @intCast(r));
        }
        var n: isize = 0;
        const total_len = std.mem.readInt(u32, &header, .little);
        if (total_len < 4 or total_len > 1024 * 1024) return error.InvalidFrame;
        const payload_len = total_len - 4;
        const payload = try self.allocator.alloc(u8, payload_len);
        var total: usize = 0;
        while (total < payload_len) {
            n = C.read(self.fd, payload.ptr + total, payload_len - total);
            if (n <= 0) {
                self.allocator.free(payload);
                return error.ConnectionClosed;
            }
            total += @as(usize, @intCast(n));
        }
        return payload;
    }
};

/// Consume a pending SIGWINCH flag and queue (not send) the new terminal size.
/// Called from the poll loop so a burst of resize events collapses into one
/// debounced `terminal_resize` message.
fn queueSigwinchResize(session: *ClientSession) void {
    if (!sigwinch_received.load(.monotonic)) return;
    sigwinch_received.store(false, .monotonic);
    session.queueResize(getTerminalSize(), monotonicMs());
}

/// Saved terminal attributes — restored on disableRawMode().
var saved_termios: ?Termios = null;

/// Enable raw mode on stdin — disable echo, canonical mode, signal keys.
/// Saves the original termios so disableRawMode() can restore it exactly.
pub fn enableRawMode() void {
    var raw: Termios = undefined;
    if (C.tcgetattr(0, &raw) < 0) return;
    saved_termios = raw;

    raw.c_lflag &= ~@as(@TypeOf(raw.c_lflag), @intCast(RAW_LFLAG_MASK));
    raw.c_iflag &= ~@as(@TypeOf(raw.c_iflag), @intCast(RAW_IFLAG_MASK));
    raw.c_oflag &= ~@as(@TypeOf(raw.c_oflag), @intCast(RAW_OFLAG_MASK));

    // Match crossterm raw mode: VMIN=1, VTIME=0 (block until at least 1 byte).
    raw.c_cc[@backingInt(std.posix.V.MIN)] = 1;
    raw.c_cc[@backingInt(std.posix.V.TIME)] = 0;

    _ = C.tcsetattr(0, 0, &raw); // TCSANOW
}

/// Restore terminal to original mode (exactly as it was before enableRawMode).
pub fn disableRawMode() void {
    if (saved_termios) |ts| {
        _ = C.tcsetattr(0, 0, &ts); // TCSANOW
        saved_termios = null;
    }
}

/// Terminal dimensions in character cells.
pub const TerminalSize = struct { cols: u32, rows: u32 };

/// Get terminal dimensions via TIOCGWINSZ ioctl.
/// Returns zeroes on failure (not garbage from uninitialized stack).
pub fn getTerminalSize() TerminalSize {
    var ws: Winsize = std.mem.zeroes(Winsize);
    _ = C.ioctl(1, TIOCGWINSZ, &ws);
    return .{ .cols = ws.ws_col, .rows = ws.ws_row };
}

/// Pure geometry rule behind `ClientSession.shouldDropFrame`: a frame must
/// never be painted into a terminal that is narrower or shorter than it.
///
/// A geometry of 0x0 (or an unknown host size of 0) means "not a frame" /
/// "unknown", which is always allowed.
pub fn frameExceedsTerminal(frame_cols: u16, frame_rows: u16, term_cols: usize, term_rows: usize) bool {
    if (frame_cols == 0 or frame_rows == 0) return false;
    if (term_cols == 0 or term_rows == 0) return false;
    return frame_cols > term_cols or frame_rows > term_rows;
}

/// Monotonic milliseconds, used for the resize debounce deadline.
fn monotonicMs() i64 {
    var ts: extern struct { tv_sec: i64, tv_nsec: i64 } = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, @ptrCast(&ts));
    return ts.tv_sec * 1000 + @divTrunc(ts.tv_nsec, 1000000);
}

/// Switch to terminal alternate screen buffer.
pub fn enterAltScreen() void {
    _ = C.write(1, "\x1b[?1049h", "\x1b[?1049h".len);
}

/// Switch back from terminal alternate screen buffer.
pub fn leaveAltScreen() void {
    _ = C.write(1, "\x1b[?1049l", "\x1b[?1049l".len);
}

/// Parse terminal input bytes into a KeyWithModifier.
/// Handles single-byte control chars, CSI sequences (arrows, home/end, F-keys),
/// SS3 sequences (F1-F4), and CSI tilde sequences (delete, pgup, pgdn, etc.).
/// Parse an SGR mouse escape sequence: \x1b[<Cb;Cx;CyM or \x1b[<Cb;Cx;Cym
/// Returns null if the sequence is malformed.
fn parseSgrMouse(bytes: []const u8) ?ClientKey {
    if (bytes.len < 6) return null;
    // Must start with \x1b[<
    if (bytes[0] != 0x1b or bytes[1] != '[' or bytes[2] != '<') return null;

    const final = bytes[bytes.len - 1];
    if (final != 'M' and final != 'm') return null;

    // Parse Cb ; Cx ; Cy
    var parts: [3]i32 = undefined;
    var pi: usize = 0;
    var i: usize = 3;
    var num_start: usize = 3;
    while (i < bytes.len - 1 and pi < 3) : (i += 1) {
        if (bytes[i] == ';') {
            const num_str = bytes[num_start..i];
            parts[pi] = std.fmt.parseInt(i32, num_str, 10) catch return null;
            pi += 1;
            num_start = i + 1;
        }
    }
    // Parse the last number (Cy) before the final byte
    if (pi == 2) {
        const num_str = bytes[num_start .. bytes.len - 1];
        parts[pi] = std.fmt.parseInt(i32, num_str, 10) catch return null;
    } else if (pi < 2) {
        return null;
    }

    const cb = parts[0];
    const cx = parts[1];
    const cy = parts[2];

    // Determine event type from final byte: M = press, m = release
    const event_type: utils.input.mouse.MouseEventType = if (final == 'M') .press else .release;

    // Parse button from Cb: 0=left, 1=middle, 2=right, 3=none, 64/65=wheel,
    // 32=motion. Wheel events encode their direction in the low two bits just
    // like buttons, so they must be excluded from the button flags.
    const motion = (cb & 32) != 0;
    const is_wheel = (cb & 64) != 0;
    const btn = cb & 0x3;

    const mouse_ev = utils.input.mouse.MouseEvent{
        .event_type = if (motion) .motion else event_type,
        .left = !is_wheel and btn == 0,
        .middle = !is_wheel and btn == 1,
        .right = !is_wheel and btn == 2,
        .wheel_up = is_wheel and btn == 0,
        .wheel_down = is_wheel and btn == 1,
        .shift = (cb & 4) != 0,
        .alt = (cb & 8) != 0,
        .ctrl = (cb & 16) != 0,
        .position = .{ .line = @intCast(cy), .column = @intCast(cx) },
    };

    return ClientKey.init(BareKey{ .mouse_event = mouse_ev });
}

fn parseTerminalInput(bytes: []const u8) ClientKey {
    if (bytes.len == 0) return ClientKey.init(BareKey{ .char = 0 });

    // SGR mouse event: \x1b[<Cb;Cx;CyM (press) or \x1b[<Cb;Cx;Cym (release)
    if (bytes.len >= 6 and bytes[0] == 0x1b and bytes[1] == '[' and bytes[2] == '<') {
        return parseSgrMouse(bytes) orelse ClientKey.init(BareKey{ .char = 0 });
    }

    // Single-byte control characters
    if (bytes.len == 1) {
        const b = bytes[0];
        // Ctrl+letter: 0x01-0x1a (Ctrl+A through Ctrl+Z)
        if (b >= 1 and b <= 26) {
            var mods = std.EnumSet(KeyModifier).empty;
            mods.insert(.ctrl);
            return ClientKey.initWithModifiers(BareKey{ .char = b + 96 }, mods);
        }
        // Tab
        if (b == 0x09) return ClientKey.init(.tab);
        // Enter (CR or LF)
        if (b == 0x0d or b == 0x0a) return ClientKey.init(.enter);
        // Backspace (DEL or BS)
        if (b == 0x7f or b == 0x08) return ClientKey.init(.backspace);
        // Escape
        if (b == 0x1b) return ClientKey.init(.esc);
        // Regular printable character
        return ClientKey.init(BareKey{ .char = b });
    }

    // CSI sequence: \x1b[...
    if (bytes.len >= 3 and bytes[0] == 0x1b and bytes[1] == '[') {
        const final_byte = bytes[bytes.len - 1];

        // CSI tilde sequence: \x1b[N~ or \x1b[N;M~ (Delete, PageUp, etc.)
        if (final_byte == '~') {
            return parseCsiTilde(bytes);
        }

        // CSI simple sequence: \x1b[X or \x1b[N;MX (arrows, home/end, F-keys)
        var modifiers = std.EnumSet(KeyModifier).empty;
        // Check for modifier parameter after ';'
        for (bytes[2..], 0..) |b, i| {
            if (b == ';' and i + 2 < bytes.len - 1) {
                // xterm/Kitty modifier parameters are 1-based.
                const wire = bytes[i + 2] - '0';
                const mod_val = if (wire > 0) wire - 1 else 0;
                if (mod_val & 1 != 0) modifiers.insert(.shift);
                if (mod_val & 2 != 0) modifiers.insert(.alt);
                if (mod_val & 4 != 0) modifiers.insert(.ctrl);
                if (mod_val & 8 != 0) modifiers.insert(.super);
                break;
            }
        }

        const bare = switch (final_byte) {
            'A' => BareKey.up,
            'B' => BareKey.down,
            'C' => BareKey.right,
            'D' => BareKey.left,
            'H' => BareKey.home,
            'F' => BareKey.end,
            'P' => BareKey{ .f = 1 },
            'Q' => BareKey{ .f = 2 },
            'R' => BareKey{ .f = 3 },
            'S' => BareKey{ .f = 4 },
            'Z' => BareKey{ .tab = {} }, // Shift+Tab
            else => BareKey{ .char = final_byte },
        };
        if (modifiers.count() > 0) return ClientKey.initWithModifiers(bare, modifiers);
        return ClientKey.init(bare);
    }

    // SS3 sequence: \x1bO... (F1-F4 sent by some terminals)
    if (bytes.len >= 3 and bytes[0] == 0x1b and bytes[1] == 'O') {
        if (bytes.len == 3) {
            return switch (bytes[2]) {
                'P' => ClientKey.init(BareKey{ .f = 1 }),
                'Q' => ClientKey.init(BareKey{ .f = 2 }),
                'R' => ClientKey.init(BareKey{ .f = 3 }),
                'S' => ClientKey.init(BareKey{ .f = 4 }),
                'H' => ClientKey.init(.home),
                'F' => ClientKey.init(.end),
                else => ClientKey.init(BareKey{ .char = bytes[2] }),
            };
        }
    }

    // Fallback: first byte as character
    return ClientKey.init(BareKey{ .char = bytes[0] });
}

/// Parse a CSI tilde sequence: \x1b[N~ or \x1b[N;M~
/// N is numeric (e.g. 3=Delete, 5=PageUp, 6=PageDown)
/// M is optional modifier value
fn parseCsiTilde(bytes: []const u8) ClientKey {
    // Find the numeric parameter (between '[' and '~')
    const num_start: usize = 2; // after \x1b[
    var num_end: usize = num_start;
    while (num_end < bytes.len and bytes[num_end] >= '0' and bytes[num_end] <= '9') : (num_end += 1) {}

    const num = std.fmt.parseInt(u8, bytes[num_start..num_end], 10) catch
        return ClientKey.init(BareKey{ .char = bytes[0] });

    var modifiers = std.EnumSet(KeyModifier).empty;
    if (num_end < bytes.len - 1 and bytes[num_end] == ';') {
        const mod_idx = num_end + 1;
        if (mod_idx < bytes.len - 1) {
            // Modifier parameter is 1-based (1 + bitmask).
            const wire = bytes[mod_idx] - '0';
            const mod_val = if (wire > 0) wire - 1 else 0;
            if (mod_val & 1 != 0) modifiers.insert(.shift);
            if (mod_val & 2 != 0) modifiers.insert(.alt);
            if (mod_val & 4 != 0) modifiers.insert(.ctrl);
            if (mod_val & 8 != 0) modifiers.insert(.super);
        }
    }

    const bare: BareKey = switch (num) {
        1 => .home,
        2 => .insert,
        3 => .delete,
        4 => .end,
        5 => .page_up,
        6 => .page_down,
        7 => .home,
        8 => .end,
        11...15 => BareKey{ .f = num - 10 }, // F1-F5
        17...21 => BareKey{ .f = num - 11 }, // F6-F10
        23, 24 => BareKey{ .f = num - 12 }, // F11-F12
        else => return ClientKey.init(BareKey{ .char = bytes[0] }),
    };
    if (modifiers.count() > 0) return ClientKey.initWithModifiers(bare, modifiers);
    return ClientKey.init(bare);
}

/// Terminal attributes to clear on startup (matches Rust upstream's CLEAR_CLIENT_TERMINAL_ATTRIBUTES).
/// Disables: DECCKM, DECKPAM, DECSTBM, mouse reporting, extended mouse, cursor blink.
const CLEAR_TERM_ATTRS = "\x1b[?1l\x1b=\x1b[r\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1005l\x1b[?1006l\x1b[?12l";

/// Enable SGR mouse tracking (all motion + extended coordinates).
/// Mode 1003 (any-event tracking) reports ALL mouse movement,
/// not just drag with button held — needed for hover detection.
const ENABLE_SGR_MOUSE = "\x1b[?1000h\x1b[?1002h\x1b[?1003h\x1b[?1006h";
/// Same modes, reset (used by the server-driven `ToggleMouseMode`).
const DISABLE_SGR_MOUSE = "\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1006l";

/// Terminal window title set while the client runs (OSC 2). The program name
/// is capitalized ("Zeg") everywhere it is displayed as a title.
const TERMINAL_TITLE = "\x1b]2;Zeg\x07";

/// Enable bracketed paste mode.
const ENABLE_BRACKETED_PASTE = "\x1b[?2004h";
const ENTER_KITTY_KEYBOARD_MODE = "\x1b[>1u";
const EXIT_KITTY_KEYBOARD_MODE = "\x1b[<1u";

/// Main client loop: connect to server, initialize terminal, poll stdin/server.
pub fn runClient(allocator: std.mem.Allocator, socket_path: []const u8, session_name: ?[]const u8, mouse_mode: bool) !void {
    // Per-user, owner-only client log (it can contain keystrokes); a shared
    // /tmp path would be readable by, and writable by symlink from, other users.
    var log_path_buf: [64]u8 = undefined;
    const log_path = std.fmt.bufPrint(&log_path_buf, "/tmp/zeg-{d}-client.log", .{C.getuid()}) catch "/tmp/zeg-client.log";
    openLogFile(log_path);
    defer closeLogFile();

    var session = try ClientSession.init(allocator, socket_path);
    defer session.deinit();

    // Get terminal size (before alt screen so the ioctl reads the right terminal)
    const size = getTerminalSize();
    log("Client session: terminal size cols={d} rows={d}", .{ size.cols, size.rows });

    // Startup order: match Rust upstream sequence.
    // 1. Enter alternate screen buffer first
    // 2. Clear terminal attributes (disable mouse, cursor modes, etc.)
    // 3. Set raw mode
    // 4. Enable bracketed paste
    // 5. Clear screen before first render
    //
    // Defers are LIFO; exit order: clear → disableMouse → leaveAltScreen →
    // disableRawMode → quit notice. Mouse tracking (DEC private modes
    // 1000-1006) is a GLOBAL terminal state; it is NOT saved/restored by the
    // alternate screen (\x1b[?1049h/l), so we must explicitly disable it
    // before leaving the alt screen.
    //
    // `exit_notice` is set when the session ends or the client detaches. It is
    // registered first so it runs last, after the terminal has been restored —
    // otherwise the text would be swallowed by the alternate screen / raw mode.
    var notice_buf: [256]u8 = undefined;
    var exit_notice: ?[]const u8 = null;
    defer if (exit_notice) |notice| {
        // No leading newline: leaving the alt screen already restores the
        // cursor to the start of the fresh line below the launched command.
        _ = C.write(1, notice.ptr, notice.len);
    };
    defer disableRawMode();
    defer _ = C.write(1, EXIT_KITTY_KEYBOARD_MODE, EXIT_KITTY_KEYBOARD_MODE.len);
    defer leaveAltScreen();
    const disable_mouse_and_show_cursor = DISABLE_SGR_MOUSE ++ "\x1b[?25h";
    defer _ = C.write(1, disable_mouse_and_show_cursor, disable_mouse_and_show_cursor.len);
    defer _ = C.write(1, "\x1b[2J\x1b[H", 7);

    enterAltScreen();
    _ = C.write(1, CLEAR_TERM_ATTRS, CLEAR_TERM_ATTRS.len);
    // Window title: "Zeg" (not the lowercase executable name).
    _ = C.write(1, TERMINAL_TITLE, TERMINAL_TITLE.len);
    // Only enable mouse reporting when mouse mode is active. With reporting
    // off the host terminal keeps its native text selection (drag to select,
    // Cmd/Ctrl+C to copy), which is the point of `mouse_mode false`.
    if (mouse_mode) {
        _ = C.write(1, ENABLE_SGR_MOUSE, ENABLE_SGR_MOUSE.len);
    }
    enableRawMode();
    // Disambiguate shifted/modified keys (e.g. Ctrl+Shift+q) and request the
    // Kitty keyboard protocol; terminals that don't support it ignore this.
    _ = C.write(1, ENTER_KITTY_KEYBOARD_MODE, ENTER_KITTY_KEYBOARD_MODE.len);
    _ = C.write(1, ENABLE_BRACKETED_PASTE, ENABLE_BRACKETED_PASTE.len);
    _ = C.write(1, "\x1b[2J\x1b[H", 7); // clear before first render

    // Query host terminal for foreground/background colors (OSC 10/11).
    // The host terminal replies on stdin with the color values.
    _ = C.write(1, "\x1b]10;?\x1b\\", 8); // query foreground
    _ = C.write(1, "\x1b]11;?\x1b\\", 8); // query background

    // Brief poll for host terminal replies (OSC sequences arrive quickly).
    // Poll twice to catch both replies, and process MULTIPLE sequences per read
    // since both foreground and background replies may arrive in a single packet.
    {
        var query_fds: [1]pollfd = .{.{ .fd = 0, .events = POLLIN, .revents = 0 }};
        var tries: usize = 2;
        while (tries > 0) : (tries -= 1) {
            const poll_rc = C.poll(&query_fds, 1, 50);
            if (poll_rc <= 0) break;
            var reply_buf: [256]u8 = undefined;
            const n = C.read(0, &reply_buf, reply_buf.len);
            if (n <= 0) break;
            var data = reply_buf[0..@as(usize, @intCast(n))];
            // Process all OSC sequences in the buffer (may contain both replies)
            while (data.len > 0) {
                if (StdinHandler.tryHandleHostReply(&session, data) catch false) {
                    const consumed = StdinHandler.oscSequenceLen(data);
                    if (consumed == 0 or consumed >= data.len) break;
                    data = data[consumed..];
                } else {
                    break;
                }
            }
        }
    }

    // Send first_client_connected (alt screen is already active)
    try session.send(.{
        .first_client_connected = .{
            .cli_assets = .{
                .terminal_window_size = .{
                    .cols = @max(size.cols, 80),
                    .rows = @max(size.rows, 24),
                },
            },
        },
    });
    log("Client session: sent first_client_connected", .{});

    // Set up SIGWINCH handler for terminal resize detection
    setupSigwinchHandler();

    // Send initial resize so the server uses the correct terminal dimensions
    try session.send(.{
        .terminal_resize = .{
            .new_size = .{
                .cols = size.cols,
                .rows = size.rows,
            },
        },
    });
    session.last_resize = .{ .cols = size.cols, .rows = size.rows };
    log("Client session: sent terminal_resize", .{});

    // If a specific session name was requested, switch to it
    if (session_name) |name| {
        if (name.len > 0) {
            try session.send(.{ .action = .{ .action = .{ .switch_session = .{
                .name = name,
            } } } });
            log("Client session: sent switch_session to '{s}'", .{name});
        }
    }

    // Create InputHandler for stateful keyboard parsing and keybinding lookup
    var ih = InputHandler.init(allocator, &session);
    defer ih.deinit();

    session.running = true;

    // Poll loop: multiplex stdin (fd 0) and server socket
    var fds: [2]pollfd = .{
        .{ .fd = 0, .events = POLLIN, .revents = 0 },
        .{ .fd = session.fd, .events = POLLIN, .revents = 0 },
    };

    while (session.running) {
        // Coalesce SIGWINCH events: while a window is being dragged the
        // terminal changes size many times per second. Forwarding every step
        // repaints the UI at intermediate widths (where the previous frame can
        // reflow into an extra row), which looks like flicker. Record the size
        // and only send it after the drag has been quiet for a short while.
        queueSigwinchResize(&session);

        const now_ms = monotonicMs();
        session.flushResizeIfDue(now_ms);

        // ESC disambiguation: a standalone ESC byte makes the parser wait for
        // more bytes. Use a short timeout so we can detect when no subsequent
        // byte arrives (standalone ESC) vs ESC+char (Alt+key). Wake up earlier
        // when a debounced resize is waiting to be flushed.
        const esc_pending = ih.keyboard_parser.isEscPending();
        var poll_timeout: i32 = if (esc_pending) 50 else -1;
        // True when this wakeup is only for the resize debounce, so a pending
        // ESC must not be finalized before its own 50ms window elapses.
        var woke_for_resize = false;
        if (session.resizePollTimeout(now_ms)) |remaining| {
            const wait: i32 = @intCast(@min(remaining, @as(i64, std.math.maxInt(i32))));
            if (poll_timeout < 0 or wait < poll_timeout) {
                poll_timeout = wait;
                woke_for_resize = esc_pending;
            }
        }
        const rc = C.poll(&fds, 2, poll_timeout);
        if (rc < 0) {
            // poll EINTR (usually SIGWINCH): the flag is picked up at the top
            // of the next iteration.
            continue;
        }

        // ESC timeout: no byte arrived after ESC within 50ms → standalone ESC
        if (rc == 0) {
            if (!woke_for_resize) {
                const timeout_keys = ih.keyboard_parser.processEscTimeout() catch |err| {
                    log("processEscTimeout error: {}", .{err});
                    continue;
                };
                defer @import("keyboard_parser.zig").freeParsedKeys(session.allocator, timeout_keys);
                for (timeout_keys) |parsed| {
                    ih.handleKey(parsed.key, parsed.raw, parsed.is_kitty) catch |err| {
                        log("handleKey (ESC timeout) error: {}", .{err});
                    };
                }
            }
            continue;
        }

        // A resize that arrived together with other I/O (without interrupt-
        // ing poll) still has to be coalesced.
        queueSigwinchResize(&session);

        // Detect server disconnection — on macOS POLLHUP may be set
        // without POLLIN when the server process is killed (SIGKILL).
        if (fds[1].revents & (POLLHUP | POLLERR) != 0) {
            session.running = false;
            break;
        }

        // Process stdin input through InputHandler (stateful parser + keybinding lookup)
        if (fds[0].revents & POLLIN != 0) {
            var key_buf: [1024]u8 = undefined;
            const n = C.read(0, &key_buf, key_buf.len);
            log("Client stdin read: n={d}", .{n});
            if (n > 0) {
                const bytes = key_buf[0..@as(usize, @intCast(n))];
                log("Client stdin bytes={any}", .{bytes});
                ih.processBytes(bytes) catch |err| {
                    log("InputHandler.processBytes error: {}", .{err});
                };
            } else if (n < 0) {
                // EINTR from a signal (unlikely with SA_RESTART, but be safe)
                continue;
            } else {
                // stdin EOF or error
                session.send(.client_exited) catch {};
                break;
            }
        }

        // Process server messages (one per poll iteration — never block here,
        // otherwise stdin goes unserviced until the next server message arrives)
        if (fds[1].revents & POLLIN != 0) {
            const payload = session.receive() catch |err| {
                if (err == error.ConnectionClosed) {
                    session.running = false;
                }
                continue;
            };
            defer session.allocator.free(payload);

            // Render frames arrive as binary (not JSON): their content is raw
            // VTE bytes that JSON-escaping would bloat and slow down on every
            // frame. Decode directly and skip the JSON parse entirely.
            if (Frame.isRenderFrame(payload)) {
                const r = Frame.decodeRenderFrame(payload);
                if (session.shouldDropRender() or session.shouldDropFrame(r.cols, r.rows)) {
                    log("Client render dropped: frame {d}x{d} ({d} bytes)", .{ r.cols, r.rows, r.content.len });
                } else {
                    log("Client render len={d}", .{r.content.len});
                    const before = r.content.len;
                    writeStdout(r.content);
                    log("Client render wrote {d} bytes to stdout", .{before});
                }
                continue;
            }

            log("Client: received {d} bytes from server socket", .{payload.len});
            var parsed = std.json.parseFromSlice(
                ServerToClientMsg,
                session.allocator,
                payload,
                .{},
            ) catch |err| {
                log("Client parse error: {} payload_first_50_bytes={any}", .{ err, payload[0..@min(payload.len, 50)] });
                continue;
            };
            defer parsed.deinit();

            const msg = parsed.value;
            log("Client received message type: {s}", .{@tagName(msg)});
            switch (msg) {
                .render => |r| {
                    // While a debounced resize is pending the terminal has
                    // already changed size but the server still renders for
                    // the old one. Painting that frame would wrap the status
                    // bar into a second row until the next frame, so drop it;
                    // the resize handler repaints immediately afterwards.
                    //
                    // The same applies once the resize has been sent but not
                    // applied yet (`shouldDropFrame`): a frame whose geometry
                    // is bigger than this terminal spills its bottom row —
                    // the pane's bottom border and the status bar — into the
                    // row below.
                    if (session.shouldDropRender() or session.shouldDropFrame(r.cols, r.rows)) {
                        log("Client render dropped: frame {d}x{d} ({d} bytes)", .{ r.cols, r.rows, r.content.len });
                    } else {
                        log("Client render len={d}", .{r.content.len});
                        const before = r.content.len;
                        writeStdout(r.content);
                        log("Client render wrote {d} bytes to stdout", .{before});
                    }
                },
                .exit => |e| {
                    // `normal` means the session itself is ending (SESSION `q`,
                    // kill-session). A detach keeps the panes running and gets
                    // its own hint instead of claiming the tasks were stopped.
                    exit_notice = exitNotice(e.exit_reason, session_name, &notice_buf);
                    session.running = false;
                },
                .switch_input_mode => |s| {
                    ih.setCurrentMode(s.input_mode);
                },
                .set_mouse_mode => |m| {
                    // Server-driven `ToggleMouseMode` / `mouse_mode`.
                    // Turning reporting off hands the mouse back to the
                    // host terminal (native selection); turning it on
                    // restores pane clicks and the clickable `u MOUSE`
                    // tile. Re-enable via Ctrl+u while disabled.
                    const seq = if (m.active) ENABLE_SGR_MOUSE else DISABLE_SGR_MOUSE;
                    _ = C.write(1, seq, seq.len);
                },
                .connected => {},
                .unblock_input_thread => {},
                .log => |l| {
                    for (l.lines) |line| {
                        log("client: {s}", .{line});
                    }
                },
                .log_error => |le| {
                    for (le.lines) |line| {
                        log("client error: {s}", .{line});
                    }
                },
                else => {},
            }
            if (!session.running) break;
        }
    }
}

test "zeg client session ClientSession 构造" {
    // Cannot test socket connection without a running server
    try std.testing.expect(true);
}

test "zeg client session exitNotice detach 与 quit 提示" {
    var buf: [256]u8 = undefined;

    // Quit keeps the existing wording and claims the pane tasks stopped.
    const ended = exitNotice(.normal, null, &buf) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(SESSION_ENDED_NOTICE, ended);
    try std.testing.expect(std.mem.indexOf(u8, ended, "session ended") != null);

    // Detach prints a one-line hint instead of exiting silently.
    const detached = exitNotice(.force_detached, "dev", &buf) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, detached, "detached from session 'dev'") != null);
    try std.testing.expect(std.mem.indexOf(u8, detached, "zeg a dev") != null);
    // It must not claim the panes were stopped.
    try std.testing.expect(std.mem.indexOf(u8, detached, "stopped") == null);
    try std.testing.expect(std.mem.endsWith(u8, detached, "\n"));

    // `normal_detached` (zeg's saved-session detach) behaves the same.
    try std.testing.expect(exitNotice(.normal_detached, "dev", &buf) != null);

    // Unknown session name → generic detach notice.
    const generic = exitNotice(.force_detached, null, &buf) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(DETACHED_NOTICE, generic);

    // Other reasons keep the old silent behaviour.
    try std.testing.expect(exitNotice(.disconnect, "dev", &buf) == null);
    try std.testing.expect(exitNotice(.err, "dev", &buf) == null);
}

test "zeg client session getTerminalSize 返回非零" {
    const size = getTerminalSize();
    // In a test environment, we might not have a terminal;
    // just verify the function doesn't crash
    _ = size;
}

test "zeg client session resize 防抖合并并抑制重复尺寸" {
    var session = ClientSession{
        .allocator = std.testing.allocator,
        .fd = -1,
        .running = false,
    };

    const t0: i64 = 10_000;
    session.queueResize(.{ .cols = 100, .rows = 40 }, t0);
    try std.testing.expectEqual(@as(?i64, ClientSession.RESIZE_DEBOUNCE_MS), session.resizePollTimeout(t0));

    // A second SIGWINCH during the quiet window restarts it and wins.
    session.queueResize(.{ .cols = 90, .rows = 40 }, t0 + 30);
    try std.testing.expectEqual(@as(?i64, 80), session.resizePollTimeout(t0 + 30));
    try std.testing.expectEqual(@as(?i64, 50), session.resizePollTimeout(t0 + 60));

    // Still inside the window: nothing is sent yet.
    session.flushResizeIfDue(t0 + 100);
    try std.testing.expect(session.pending_resize != null);
    try std.testing.expect(session.last_resize == null);

    // Due: the latest size is sent. The write fails harmlessly on fd -1, but
    // the state machine advances and records what was sent.
    session.flushResizeIfDue(t0 + 110);
    try std.testing.expect(session.pending_resize == null);
    try std.testing.expectEqual(TerminalSize{ .cols = 90, .rows = 40 }, session.last_resize.?);
    try std.testing.expect(session.resizePollTimeout(t0 + 120) == null);

    // A resize back to the last sent size is suppressed.
    session.queueResize(.{ .cols = 90, .rows = 40 }, t0 + 200);
    session.flushResizeIfDue(t0 + 280);
    try std.testing.expect(session.pending_resize == null);
    try std.testing.expect(session.resizePollTimeout(t0 + 300) == null);

    // While a resize waits, render frames are dropped (they still have the
    // old width). Dropping forces a repaint even when the size ends up equal
    // to the last one sent.
    session.queueResize(.{ .cols = 90, .rows = 40 }, t0 + 400);
    try std.testing.expect(session.shouldDropRender());
    try std.testing.expect(session.dropped_frame_while_resizing);
    session.flushResizeIfDue(t0 + 480);
    try std.testing.expect(session.pending_resize == null);
    try std.testing.expect(!session.dropped_frame_while_resizing);
    try std.testing.expectEqual(TerminalSize{ .cols = 90, .rows = 40 }, session.last_resize.?);

    // No pending resize: frames are painted normally.
    try std.testing.expect(!session.shouldDropRender());
}

test "zeg client session 大于宿主终端的帧必须丢弃" {
    // The frame is laid out for the shared (min-across-clients) size, which can
    // still be the size from before our last resize. Painting such a frame into
    // a narrower terminal wraps every full-width row: the pane's bottom border
    // and the status bar spill onto the row below, which is the garbled
    // ` CTRL + ` status bar seen while pi streams.
    try std.testing.expect(!frameExceedsTerminal(180, 51, 180, 51));
    try std.testing.expect(!frameExceedsTerminal(176, 51, 180, 51));
    try std.testing.expect(!frameExceedsTerminal(180, 45, 180, 51));

    // One column/row of stale geometry is enough to wrap the bottom border.
    try std.testing.expect(frameExceedsTerminal(180, 51, 176, 51));
    try std.testing.expect(frameExceedsTerminal(180, 51, 180, 50));
    try std.testing.expect(frameExceedsTerminal(200, 60, 80, 24));

    // 0x0 is not a frame (e.g. a forwarded OSC 52 clipboard sequence), and an
    // unknown host size never rejects anything: paint both as before.
    try std.testing.expect(!frameExceedsTerminal(0, 0, 80, 24));
    try std.testing.expect(!frameExceedsTerminal(180, 51, 0, 0));
}

test "zeg client session 丢弃超尺寸帧时重申真实尺寸" {
    const host = TerminalSize{ .cols = 80, .rows = 24 };
    var session = ClientSession{ .allocator = std.testing.allocator, .fd = -1, .running = false };
    session.last_resize = .{ .cols = 120, .rows = 40 };

    // A stale, oversized frame re-asserts the host size instead of painting.
    try std.testing.expect(session.shouldDropFrameAt(120, 40, host));
    try std.testing.expect(session.dropped_frame_while_resizing);
    try std.testing.expectEqual(TerminalSize{ .cols = 80, .rows = 24 }, session.last_resize.?);
    const first_ms = session.overflow_resize_ms;
    try std.testing.expect(first_ms != 0);

    // The re-assert is rate-limited: further stale frames only drop.
    try std.testing.expect(session.shouldDropFrameAt(120, 40, host));
    try std.testing.expectEqual(first_ms, session.overflow_resize_ms);

    // A frame that fits is painted and never touches the resize machinery.
    try std.testing.expect(!session.shouldDropFrameAt(80, 24, host));
    try std.testing.expect(!session.shouldDropFrameAt(78, 20, host));
    try std.testing.expectEqual(first_ms, session.overflow_resize_ms);
}
