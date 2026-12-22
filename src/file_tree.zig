//! Built-in file-tree TUI for the `zeg file-tree` command.
//!
//! The file tree runs inside a normal terminal pane. It deliberately does not
//! use the plugin pane path or a new native `Pane` type: keyboard input, mouse
//! reporting, resize and web clients are all handled by the existing PTY
//! pipeline.
//!
//! Files are opened with:
//!
//!     zeg edit --stacked --target-role <role> <path>
//!
//! so the server creates a stacked editor pane on the layout's editor role. No
//! existing pane process is replaced and no editor-specific RPC is involved.

const std = @import("std");
const builtin = @import("builtin");

/// Terminal termios struct matching the target libc layout. glibc's
/// `struct termios` uses `c_cc[NCCS=32]` while the Linux kernel uses 19;
/// `std.posix.termios` models the kernel layout and would overflow when passed
/// to libc tcgetattr/tcsetattr, crashing optimized builds.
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

/// lflag bits cleared for the file-tree TUI (ECHO|ICANON|ISIG|IEXTEN).
const TUI_LFLAG_MASK: u64 = switch (builtin.os.tag) {
    .linux => 8 | 2 | 1 | 0x8000,
    else => 8 | 0x100 | 0x80 | 0x400,
};
/// iflag bits cleared for the file-tree TUI (ICRNL|IXON). Output post-
/// processing (OPOST) stays on so plain "\n" still reaches the terminal.
const TUI_IFLAG_MASK: u64 = switch (builtin.os.tag) {
    .linux => 0x100 | 0x400,
    else => 0x100 | 0x200,
};

const C = struct {
    extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;
    extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;
    extern "c" fn tcgetattr(fd: c_int, termios: *Termios) c_int;
    extern "c" fn tcsetattr(fd: c_int, opt: c_int, termios: *const Termios) c_int;
    extern "c" fn ioctl(fd: c_int, request: u64, ...) c_int;
    extern "c" fn execvp(file: [*:0]const u8, argv: [*]const ?[*:0]const u8) c_int;
    extern "c" fn fork() c_int;
    extern "c" fn waitpid(pid: c_int, status: *c_int, options: c_int) c_int;
    extern "c" fn pipe(fds: *[2]c_int) c_int;
    extern "c" fn dup2(old: c_int, new: c_int) c_int;
    extern "c" fn close(fd: c_int) c_int;
    extern "c" fn _exit(status: c_int) noreturn;
};

const TIOCGWINSZ: u64 = switch (builtin.os.tag) {
    .macos => 0x40087468,
    .linux => 0x5413,
    else => 0x5413,
};

const MAX_ENTRIES: usize = 4000;
const MAX_DEPTH: usize = 32;
const DOUBLE_CLICK_MS: i64 = 450;

pub const Options = struct {
    root: []const u8 = ".",
    target_role: []const u8 = "editor",
    /// Layout-created explorer panes keep running for the lifetime of the zeg
    /// session and ignore the file-tree's own quit keys. Manually started
    /// `zeg file-tree` (including Ctrl+e) keeps the default quit behavior.
    quit_enabled: bool = true,
};

pub fn run(allocator: std.mem.Allocator, options: Options) !void {
    try requirePaneContext();
    var app = try App.init(allocator, options);
    defer app.deinit();

    var tui = Tui.enter();
    defer tui.leave();

    try app.rebuild();
    app.render() catch {};

    while (true) {
        if (try app.readEvent(250)) |event| {
            if (!try app.handleEvent(event)) break;
            app.render() catch {};
        } else if (app.sizeChanged() or app.statusExpired()) {
            app.render() catch {};
        }
    }
}

/// Require that this process was spawned by a zeg pane. `zeg file-tree` is a
/// local TUI and is deliberately not proxied to a session over IPC, so it must
/// never be started from a plain shell.
pub fn requirePaneContext() !void {
    if (!envNonEmpty("ZEG_PANE_ID") or !envNonEmpty("ZEG_TAB_ID")) {
        std.debug.print("zeg file-tree: must be run inside a zeg pane\n", .{});
        return error.NotInsideZegPane;
    }
}

fn envNonEmpty(name: [:0]const u8) bool {
    const value = std.c.getenv(name) orelse return false;
    return std.mem.span(value).len > 0;
}

const Entry = struct {
    path: []const u8,
    name: []const u8,
    is_dir: bool,
    depth: usize,
    /// True only for a real regular file (symlinks/devices/FIFOs are not
    /// downloadable).
    is_regular: bool = false,
    /// Synthetic ".." entry at the first position; activating it changes the
    /// explorer root to the parent directory (no cwd confinement).
    is_parent: bool = false,
};

/// What a mouse click does after the clicked row becomes the selection.
const ClickAction = enum {
    /// Only move the selection (first click on a row, or a plain file).
    select_only,
    /// The row was already selected and is a directory: toggle it.
    toggle_dir,
    /// The row was already selected and is the synthetic `..` entry.
    go_to_parent,
};

/// Decide the effect of a click. A single click always selects the row;
/// clicking the already-selected row toggles directories (and keeps files for
/// the double-click/Enter "open" path).
fn clickAction(was_selected: bool, entry: ?*const Entry) ClickAction {
    if (!was_selected) return .select_only;
    const e = entry orelse return .select_only;
    if (e.is_parent) return .go_to_parent;
    if (e.is_dir) return .toggle_dir;
    return .select_only;
}

const MouseEvent = struct {
    button: u8,
    x: u16,
    y: u16,
    release: bool,
};

const Event = union(enum) {
    up,
    down,
    left,
    right,
    enter,
    quit,
    refresh,
    toggle_hidden,
    home,
    end,
    page_up,
    page_down,
    toggle_dir,
    copy_path,
    download,
    wheel_up,
    wheel_down,
    mouse: MouseEvent,
    unknown,
};

const Tui = struct {
    orig: Termios = undefined,
    raw: bool = false,

    fn enter() Tui {
        var raw: Termios = undefined;
        if (C.tcgetattr(0, &raw) < 0) return .{};
        const orig = raw;
        raw.c_lflag &= ~@as(@TypeOf(raw.c_lflag), @intCast(TUI_LFLAG_MASK));
        raw.c_iflag &= ~@as(@TypeOf(raw.c_iflag), @intCast(TUI_IFLAG_MASK));
        raw.c_cc[@backingInt(std.posix.V.MIN)] = 1;
        raw.c_cc[@backingInt(std.posix.V.TIME)] = 0;
        if (C.tcsetattr(0, 0, &raw) < 0) return .{}; // TCSANOW
        writeAll("\x1b[?1049h\x1b[?25l\x1b[?1000h\x1b[?1006h");
        return .{ .orig = orig, .raw = true };
    }

    fn leave(self: *Tui) void {
        writeAll("\x1b[?1006l\x1b[?1000l\x1b[?25h\x1b[?1049l");
        if (!self.raw) return;
        self.raw = false;
        _ = C.tcsetattr(0, 0, &self.orig); // TCSANOW
    }
};

const App = struct {
    allocator: std.mem.Allocator,
    root: [:0]u8,
    target_role: []u8,
    quit_enabled: bool = true,
    expanded: std.StringHashMapUnmanaged(void) = .empty,
    entries: std.ArrayList(Entry) = .empty,
    selected: usize = 0,
    scroll_start: usize = 0,
    show_hidden: bool = false,
    last_click_index: ?usize = null,
    last_click_ms: i64 = 0,
    last_rows: u16 = 0,
    last_cols: u16 = 0,
    /// Transient diagnostics (errors only) revert to the hints after this
    /// deadline. Successful opens do not write a status line.
    status: []const u8 = "",
    status_buf: [256]u8 = undefined,
    status_until_ms: i64 = 0,
    /// Chrome/status-bar normal foreground + dim foreground. No background or
    /// bold is used for the hint line.
    ui_fg: u8 = 34,
    ui_dim_fg: u8 = 22,

    fn init(allocator: std.mem.Allocator, options: Options) !App {
        const io = std.Io.Threaded.global_single_threaded.io();
        const root = try std.Io.Dir.cwd().realPathFileAlloc(io, options.root, allocator);
        errdefer allocator.free(root);
        const target_role = try allocator.dupe(u8, options.target_role);
        errdefer allocator.free(target_role);
        return .{
            .allocator = allocator,
            .root = root,
            .target_role = target_role,
            .quit_enabled = options.quit_enabled,
            .ui_fg = envColor("ZEG_UI_FG", 34),
            .ui_dim_fg = envColor("ZEG_UI_DIM_FG", 22),
        };
    }

    fn deinit(self: *App) void {
        self.freeEntries();
        self.entries.deinit(self.allocator);
        var it = self.expanded.keyIterator();
        while (it.next()) |key| self.allocator.free(key.*);
        self.expanded.deinit(self.allocator);
        self.allocator.free(self.root);
        self.allocator.free(self.target_role);
    }

    fn setStatus(self: *App, comptime fmt: []const u8, args: anytype) void {
        self.status = std.fmt.bufPrint(&self.status_buf, fmt, args) catch "";
        if (self.status.len > 0) self.status_until_ms = monotonicMs() + 2500;
    }

    fn clearStatus(self: *App) void {
        self.status = "";
        self.status_until_ms = 0;
    }

    fn freeEntries(self: *App) void {
        for (self.entries.items) |entry| {
            self.allocator.free(entry.path);
            self.allocator.free(entry.name);
        }
        self.entries.clearRetainingCapacity();
    }

    fn rebuild(self: *App) !void {
        const keep: ?[]u8 = if (self.selected < self.entries.items.len)
            try self.allocator.dupe(u8, self.entries.items[self.selected].path)
        else
            null;
        defer if (keep) |path| self.allocator.free(path);

        self.freeEntries();
        self.appendParentEntry();
        self.appendDir(self.root, 0);

        if (self.entries.items.len == 0) {
            self.selected = 0;
            self.setStatus("no files in {s}", .{self.root});
        } else if (keep) |path| {
            var found: ?usize = null;
            for (self.entries.items, 0..) |entry, i| {
                if (std.mem.eql(u8, entry.path, path)) {
                    found = i;
                    break;
                }
            }
            self.selected = found orelse @min(self.selected, self.entries.items.len - 1);
        } else {
            self.selected = @min(self.selected, self.entries.items.len - 1);
        }
        self.clampSelected();
    }

    fn appendParentEntry(self: *App) void {
        const parent = std.fs.path.dirname(self.root) orelse return;
        if (std.mem.eql(u8, parent, self.root)) return;

        const path = self.allocator.dupe(u8, parent) catch return;
        const name = self.allocator.dupe(u8, "..") catch {
            self.allocator.free(path);
            return;
        };
        self.entries.append(self.allocator, .{
            .path = path,
            .name = name,
            .is_dir = true,
            .depth = 0,
            .is_parent = true,
        }) catch {
            self.allocator.free(path);
            self.allocator.free(name);
        };
    }

    /// Make `path` the tree root. Entering a directory in the list uses this
    /// instead of copying its path, so the explorer can navigate downwards as
    /// well as upwards via the synthetic `..` row.
    fn setRoot(self: *App, path: []const u8) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        var dir = std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch {
            self.setStatus("cannot open {s}", .{path});
            return;
        };
        dir.close(io);

        const new_root = self.allocator.dupeSentinel(u8, path, 0) catch {
            self.setStatus("out of memory", .{});
            return;
        };
        self.allocator.free(self.root);
        self.root = new_root;
        self.selected = 0;
        self.scroll_start = 0;
        self.rebuild() catch {};
    }

    fn goToParent(self: *App) void {
        const parent = std.fs.path.dirname(self.root) orelse return;
        if (std.mem.eql(u8, parent, self.root)) return;
        self.setRoot(parent);
    }

    fn appendDir(self: *App, path: []const u8, depth: usize) void {
        if (depth > MAX_DEPTH or self.entries.items.len >= MAX_ENTRIES) return;

        const io = std.Io.Threaded.global_single_threaded.io();
        var dir = std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch return;
        defer dir.close(io);

        var iter = dir.iterate();
        var list: std.ArrayList(Entry) = .empty;
        defer list.deinit(self.allocator);

        while (iter.next(io) catch null) |item| {
            if (!self.show_hidden and item.name.len > 0 and item.name[0] == '.') continue;
            const full = std.fs.path.join(self.allocator, &.{ path, item.name }) catch continue;
            const name = self.allocator.dupe(u8, item.name) catch {
                self.allocator.free(full);
                continue;
            };
            list.append(self.allocator, .{
                .path = full,
                .name = name,
                .is_dir = item.kind == .directory,
                .is_regular = item.kind == .file,
                .depth = depth,
            }) catch {
                self.allocator.free(full);
                self.allocator.free(name);
            };
        }

        std.mem.sortUnstable(Entry, list.items, {}, entryLessThan);

        for (list.items) |entry| {
            if (self.entries.items.len >= MAX_ENTRIES) {
                self.allocator.free(entry.path);
                self.allocator.free(entry.name);
                continue;
            }
            self.entries.append(self.allocator, entry) catch {
                self.allocator.free(entry.path);
                self.allocator.free(entry.name);
                continue;
            };
            if (entry.is_dir and self.expanded.contains(entry.path)) {
                self.appendDir(entry.path, depth + 1);
            }
        }
    }

    fn clampSelected(self: *App) void {
        if (self.entries.items.len == 0) {
            self.selected = 0;
        } else if (self.selected >= self.entries.items.len) {
            self.selected = self.entries.items.len - 1;
        }
    }

    fn moveSelection(self: *App, delta: isize) void {
        if (self.entries.items.len == 0) return;
        const max: isize = @intCast(self.entries.items.len - 1);
        const current: isize = @intCast(self.selected);
        self.selected = @intCast(std.math.clamp(current + delta, 0, max));
    }

    fn toggleDir(self: *App, path: []const u8) void {
        if (self.expanded.fetchRemove(path)) |entry| {
            self.allocator.free(entry.key);
        } else {
            const key = self.allocator.dupe(u8, path) catch return;
            self.expanded.put(self.allocator, key, {}) catch {
                self.allocator.free(key);
                return;
            };
        }
        self.rebuild() catch {};
    }

    fn selectedEntry(self: *App) ?*Entry {
        if (self.selected >= self.entries.items.len) return null;
        return &self.entries.items[self.selected];
    }

    /// Enter only opens: directories become the new tree root and text files
    /// open in a stacked editor pane. Non-text files intentionally keep the
    /// old behavior of copying their path (use `y` to copy any entry).
    fn activateSelected(self: *App) void {
        const entry = self.selectedEntry() orelse return;
        if (entry.is_parent) {
            self.goToParent();
            return;
        }
        if (entry.is_dir) {
            self.setRoot(entry.path);
            return;
        }
        if (self.isTextFile(entry.path)) {
            self.openFile(entry.path);
        } else {
            self.copyPath(entry.path);
        }
    }

    /// `y` copies the selected entry's full path, both for files and
    /// directories (including the synthetic `..` row's parent path).
    fn copySelectedPath(self: *App) void {
        const entry = self.selectedEntry() orelse return;
        self.copyPath(entry.path);
    }

    /// `d` asks zeg's server side to expose the selected regular file for
    /// download. The request travels to the server as an internal OSC 5522
    /// sequence (base64 of the absolute path), which the server forwards to the
    /// web terminal (browser download) and to remote-attach clients (auto-save
    /// on the user's machine).
    fn downloadSelectedFile(self: *App) void {
        const entry = self.selectedEntry() orelse return;
        if (entry.is_parent or entry.is_dir or !entry.is_regular) {
            self.setStatus("download: select a regular file", .{});
            return;
        }
        if (!std.unicode.utf8ValidateSlice(entry.path)) {
            self.setStatus("download: unsupported path", .{});
            return;
        }
        const encoder = std.base64.standard.Encoder;
        const b64_len = encoder.calcSize(entry.path.len);
        // Keep the complete OSC inside the server grid's 4096-byte OSC buffer.
        if (b64_len + 32 > 4000) {
            self.setStatus("download: path too long", .{});
            return;
        }
        const encoded = self.allocator.alloc(u8, b64_len) catch {
            self.setStatus("download: out of memory", .{});
            return;
        };
        defer self.allocator.free(encoded);
        _ = encoder.encode(encoded, entry.path);

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);
        out.appendSlice(self.allocator, "\x1b]5522;zeg-download;") catch return;
        out.appendSlice(self.allocator, encoded) catch return;
        out.append(self.allocator, 0x07) catch return;
        writeAll(out.items);
        self.setStatus("download: {s}", .{entry.name});
    }

    fn collapseOrParent(self: *App) void {
        const entry = self.selectedEntry() orelse return;
        if (entry.is_parent) {
            self.goToParent();
            return;
        }
        if (entry.is_dir and self.expanded.contains(entry.path)) {
            self.toggleDir(entry.path);
            return;
        }

        // Select the parent directory entry when it is visible.
        const parent = std.fs.path.dirname(entry.path) orelse return;
        for (self.entries.items, 0..) |candidate, i| {
            if (std.mem.eql(u8, candidate.path, parent)) {
                self.selected = i;
                return;
            }
        }
    }

    fn expandSelected(self: *App) void {
        const entry = self.selectedEntry() orelse return;
        if (entry.is_parent) {
            self.goToParent();
            return;
        }
        // Right/l only expands directories. Opening a file is reserved for
        // Enter/double-click, which is the only explorer action that moves
        // focus to the editor pane.
        if (!entry.is_dir) return;
        if (!self.expanded.contains(entry.path)) self.toggleDir(entry.path);
    }

    /// Heuristic text detection: reject NUL/control bytes and invalid UTF-8.
    /// Files that cannot be read are treated as non-text so Enter copies their
    /// path instead of trying to launch an editor on them.
    fn isTextFile(self: *App, path: []const u8) bool {
        _ = self;
        const io = std.Io.Threaded.global_single_threaded.io();
        var buf: [4096]u8 = undefined;
        const data = std.Io.Dir.cwd().readFile(io, path, &buf) catch return false;
        if (data.len == 0) return true;
        if (std.mem.indexOfScalar(u8, data, 0) != null) return false;
        for (data) |byte| {
            if (byte < 0x20 and byte != '\n' and byte != '\r' and byte != '\t') return false;
        }
        return std.unicode.utf8ValidateSlice(data);
    }

    /// Copy an absolute path to the system clipboard and to zeg's in-memory
    /// clipboard.
    ///
    /// `copy_command` (when configured, e.g. macOS `pbcopy`) writes the system
    /// clipboard directly. OSC 52 is sent as well: the server mirrors it into
    /// its in-memory clipboard (so `Ctrl+v` works), forwards it to the outer
    /// terminal/web client, and it remains a fallback when the command is
    /// missing or fails.
    fn copyPath(self: *App, path: []const u8) void {
        const configured = if (std.c.getenv("ZEG_COPY_COMMAND")) |cmd| std.mem.span(cmd) else "";
        if (configured.len > 0) _ = self.runCopyCommand(configured, path);
        self.writeOsc52Clipboard(path);
        self.setStatus("copied: {s}", .{path});
    }

    fn writeOsc52Clipboard(self: *App, path: []const u8) void {
        const encoder = std.base64.standard.Encoder;
        const encoded_len = encoder.calcSize(path.len);
        const encoded = self.allocator.alloc(u8, encoded_len) catch return;
        defer self.allocator.free(encoded);
        _ = encoder.encode(encoded, path);

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);
        out.appendSlice(self.allocator, "\x1b]52;c;") catch return;
        out.appendSlice(self.allocator, encoded) catch return;
        out.append(self.allocator, 0x07) catch return;
        writeAll(out.items);
    }

    /// Run the configured `copy_command` (e.g. `pbcopy` / `xclip`) and pipe the
    /// path to its stdin. Returns false when the command could not be started
    /// or exited non-zero, so the caller can fall back to OSC 52.
    fn runCopyCommand(self: *App, command: []const u8, path: []const u8) bool {
        const cmd_z = self.allocator.dupeSentinel(u8, command, 0) catch return false;
        defer self.allocator.free(cmd_z);

        var fds: [2]c_int = undefined;
        if (C.pipe(&fds) < 0) return false;
        const pid = C.fork();
        if (pid < 0) {
            _ = C.close(fds[0]);
            _ = C.close(fds[1]);
            return false;
        }
        if (pid == 0) {
            _ = C.close(fds[1]);
            _ = C.close(std.posix.STDIN_FILENO);
            _ = C.dup2(fds[0], std.posix.STDIN_FILENO);
            _ = C.close(fds[0]);
            var argv = [_]?[*:0]const u8{ "/bin/sh", "-c", cmd_z, null };
            _ = C.execvp("/bin/sh", &argv);
            C._exit(1);
        }

        _ = C.close(fds[0]);
        var written: usize = 0;
        while (written < path.len) {
            const n = C.write(fds[1], path.ptr + written, path.len - written);
            if (n < 0) break;
            written += @intCast(n);
        }
        _ = C.close(fds[1]);
        var status: c_int = 0;
        _ = C.waitpid(pid, &status, 0);
        return (status & 0x7f) == 0 and ((status >> 8) & 0xff) == 0;
    }

    fn openFile(self: *App, path: []const u8) void {
        // `ZEG_EXE_PATH` is the directory of the running `zeg` binary (the
        // server exports it for built-in plugin tag resolution) — join the
        // binary name instead of executing the directory.
        var exe_joined: ?[]u8 = null;
        defer if (exe_joined) |e| self.allocator.free(e);
        const exe: []const u8 = if (std.c.getenv("ZEG_EXE_PATH")) |p| blk: {
            const dir = std.mem.span(p);
            exe_joined = std.fs.path.join(self.allocator, &.{ dir, "zeg" }) catch null;
            break :blk exe_joined orelse "zeg";
        } else "zeg";

        var owned: std.ArrayList([:0]u8) = .empty;
        defer {
            for (owned.items) |arg| self.allocator.free(arg);
            owned.deinit(self.allocator);
        }

        const parts = [_][]const u8{ exe, "edit", "--stacked", "--target-role", self.target_role, path };
        for (parts) |part| {
            const z = self.allocator.dupeSentinel(u8, part, 0) catch {
                self.setStatus("out of memory", .{});
                return;
            };
            owned.append(self.allocator, z) catch {
                self.allocator.free(z);
                self.setStatus("out of memory", .{});
                return;
            };
        }

        var argv: [8]?[*:0]const u8 = undefined;
        for (owned.items, 0..) |arg, i| argv[i] = arg.ptr;
        argv[owned.items.len] = null;

        const pid = C.fork();
        if (pid < 0) {
            self.setStatus("failed to start zeg edit", .{});
            return;
        }
        if (pid == 0) {
            _ = C.execvp(argv[0].?, &argv);
            C._exit(1);
        }

        var status: c_int = 0;
        _ = C.waitpid(pid, &status, 0);
        const exited_normally = (status & 0x7f) == 0;
        const exit_code = (status >> 8) & 0xff;
        if (!exited_normally or exit_code != 0) {
            self.setStatus("open failed (exit {d})", .{exit_code});
        } else {
            self.clearStatus();
        }
    }

    fn readByte(self: *App, timeout_ms: i32) ?u8 {
        _ = self;
        var fds = [_]std.posix.pollfd{.{
            .fd = std.posix.STDIN_FILENO,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const ready = std.posix.poll(&fds, timeout_ms) catch return null;
        if (ready == 0) return null;
        var byte: [1]u8 = undefined;
        const n = C.read(std.posix.STDIN_FILENO, &byte, byte.len);
        if (n <= 0) return null;
        return byte[0];
    }

    fn readEvent(self: *App, timeout_ms: i32) !?Event {
        const first = self.readByte(timeout_ms) orelse return null;
        switch (first) {
            '\r', '\n' => return .enter,
            0x03, 'q' => return if (self.quit_enabled) .quit else .unknown,
            'j' => return .down,
            'k' => return .up,
            'h' => return .left,
            'l' => return .right,
            'r' => return .refresh,
            '.' => return .toggle_hidden,
            'g' => return .home,
            'G' => return .end,
            ' ' => return .toggle_dir,
            'y' => return .copy_path,
            'd' => return .download,
            0x1b => return try self.readEscape(),
            else => return .unknown,
        }
    }

    fn readEscape(self: *App) !Event {
        const second = self.readByte(40) orelse return if (self.quit_enabled) .quit else .unknown;
        if (second != '[' and second != 'O') return .unknown;

        const next = self.readByte(40) orelse return .unknown;
        if (next == '<') return self.readMouse();

        return switch (next) {
            'A' => .up,
            'B' => .down,
            'C' => .right,
            'D' => .left,
            'H' => .home,
            'F' => .end,
            else => .unknown,
        };
    }

    fn readMouse(self: *App) Event {
        var buf: [64]u8 = undefined;
        var len: usize = 0;
        var final: u8 = 0;
        while (len < buf.len) {
            const byte = self.readByte(60) orelse return .unknown;
            if (byte == 'M' or byte == 'm') {
                final = byte;
                break;
            }
            buf[len] = byte;
            len += 1;
        }
        if (final == 0) return .unknown;

        var fields: [3]u16 = .{ 0, 0, 0 };
        var count: usize = 0;
        var start: usize = 0;
        for (buf[0..len], 0..) |byte, i| {
            if (byte != ';') continue;
            if (count >= fields.len) break;
            fields[count] = std.fmt.parseInt(u16, buf[start..i], 10) catch 0;
            count += 1;
            start = i + 1;
        }
        if (count < fields.len) {
            fields[count] = std.fmt.parseInt(u16, buf[start..len], 10) catch 0;
        }

        const button: u8 = @intCast(fields[0] & 0xff);
        const wheel = (button & 64) != 0;
        if (wheel) {
            return if ((button & 1) != 0) .wheel_down else .wheel_up;
        }
        return .{ .mouse = .{
            .button = button,
            .x = fields[1],
            .y = fields[2],
            .release = final == 'm',
        } };
    }

    fn handleEvent(self: *App, event: Event) !bool {
        switch (event) {
            .up => self.moveSelection(-1),
            .down => self.moveSelection(1),
            .home => self.selected = 0,
            .end => self.selected = if (self.entries.items.len > 0) self.entries.items.len - 1 else 0,
            .page_up => self.moveSelection(-10),
            .page_down => self.moveSelection(10),
            .left => self.collapseOrParent(),
            .right => self.expandSelected(),
            .enter => self.activateSelected(),
            .refresh => try self.rebuild(),
            .toggle_hidden => {
                self.show_hidden = !self.show_hidden;
                try self.rebuild();
            },
            .wheel_up => self.moveSelection(-3),
            .wheel_down => self.moveSelection(3),
            .toggle_dir => {
                const entry = self.selectedEntry() orelse return true;
                if (entry.is_parent) {
                    self.goToParent();
                } else if (entry.is_dir) {
                    // Space toggles folders only; files are intentionally inert.
                    self.toggleDir(entry.path);
                }
            },
            .copy_path => self.copySelectedPath(),
            .download => self.downloadSelectedFile(),
            .quit => return false,
            .unknown => {},
            .mouse => |mouse| {
                if (mouse.release) return true;
                if ((mouse.button & 3) != 0) return true;
                if (mouse.y < 2 or mouse.y >= self.last_rows) return true;
                const row: usize = @as(usize, mouse.y) - 2;
                const index = self.scroll_start + row;
                if (index >= self.entries.items.len) return true;

                const was_selected = self.selected == index;
                const now = monotonicMs();
                const double_click = self.last_click_index == index and now - self.last_click_ms <= DOUBLE_CLICK_MS;
                self.selected = index;
                self.last_click_index = index;
                self.last_click_ms = now;

                // Clicking the already-selected directory row toggles it (no
                // double-click timing needed); files keep the double-click open.
                switch (clickAction(was_selected, self.selectedEntry())) {
                    .go_to_parent => {
                        self.last_click_index = null;
                        self.goToParent();
                        return true;
                    },
                    .toggle_dir => {
                        const entry = self.selectedEntry() orelse return true;
                        self.last_click_index = null;
                        self.toggleDir(entry.path);
                        return true;
                    },
                    .select_only => {},
                }

                if (double_click) {
                    self.last_click_index = null;
                    self.activateSelected();
                }
            },
        }
        return true;
    }

    fn size(self: *App) struct { rows: u16, cols: u16 } {
        _ = self;
        var ws: std.posix.winsize = .{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 };
        _ = C.ioctl(std.posix.STDOUT_FILENO, TIOCGWINSZ, &ws);
        return .{
            .rows = if (ws.row > 2) ws.row else 24,
            .cols = if (ws.col > 10) ws.col else 80,
        };
    }

    fn sizeChanged(self: *App) bool {
        const s = self.size();
        return s.rows != self.last_rows or s.cols != self.last_cols;
    }

    fn statusExpired(self: *App) bool {
        return self.status.len > 0 and monotonicMs() >= self.status_until_ms;
    }

    fn render(self: *App) !void {
        const win = self.size();
        const rows = win.rows;
        const cols = win.cols;
        self.last_rows = rows;
        self.last_cols = cols;

        const view_rows: usize = if (rows > 2) @as(usize, rows) - 2 else 1;
        if (self.selected < self.scroll_start) self.scroll_start = self.selected;
        if (self.selected >= self.scroll_start + view_rows) {
            self.scroll_start = self.selected + 1 - view_rows;
        }

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);

        try out.appendSlice(self.allocator, "\x1b[2J\x1b[H");

        var line_buf: [1024]u8 = undefined;
        const header = std.fmt.bufPrint(&line_buf, " {s}", .{self.root}) catch "";
        try appendLine(&out, self.allocator, 1, cols, header, false);

        for (0..view_rows) |row| {
            const index = self.scroll_start + row;
            if (index >= self.entries.items.len) {
                try appendLine(&out, self.allocator, @intCast(row + 2), cols, "", false);
                continue;
            }
            const entry = self.entries.items[index];
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(self.allocator);
            const indent = @min(entry.depth * 2, 40);
            try text.appendNTimes(self.allocator, ' ', indent);
            try text.appendSlice(self.allocator, if (entry.is_dir) (if (self.expanded.contains(entry.path)) "[-] " else "[+] ") else "    ");
            try text.appendSlice(self.allocator, entry.name);
            try appendLine(&out, self.allocator, @intCast(row + 2), cols, text.items, index == self.selected);
        }

        const now = monotonicMs();
        if (self.status.len > 0 and now >= self.status_until_ms) self.clearStatus();
        if (self.status.len > 0 and now < self.status_until_ms) {
            try appendColoredLine(&out, self.allocator, rows, cols, self.status, self.ui_fg);
        } else {
            try appendHintLine(&out, self.allocator, rows, cols, self.ui_fg, self.ui_dim_fg, self.quit_enabled);
        }
        try out.appendSlice(self.allocator, "\x1b[?25l");

        writeAll(out.items);
    }
};

fn appendColoredLine(out: *std.ArrayList(u8), allocator: std.mem.Allocator, row: u16, cols: u16, text: []const u8, fg: u8) !void {
    const width: usize = if (cols > 1) cols - 1 else 1;
    const visible = if (text.len > width) text[0..width] else text;
    var buf: [64]u8 = undefined;
    const pos = std.fmt.bufPrint(&buf, "\x1b[{d};1H", .{row}) catch "";
    try out.appendSlice(allocator, pos);
    const color = std.fmt.bufPrint(&buf, "\x1b[38;5;{d}m", .{fg}) catch "";
    try out.appendSlice(allocator, color);
    try out.appendSlice(allocator, visible);
    try out.appendSlice(allocator, "\x1b[0m\x1b[K");
}

const HintSegment = struct { key: []const u8, label: []const u8 };

/// Rendered width of a hint line with `hidden` trailing labels omitted.
/// Hidden labels keep their key letters, separated by a single space.
fn hintLineWidth(hints: []const HintSegment, hidden: usize) usize {
    const shown = hints.len - hidden;
    var width: usize = 0;
    for (hints, 0..) |hint, i| {
        width += hint.key.len;
        if (i < shown) width += hint.label.len;
    }
    if (hidden > 0) width += hidden - 1;
    return width;
}

fn appendHintLine(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    row: u16,
    cols: u16,
    fg: u8,
    dim_fg: u8,
    quit_enabled: bool,
) !void {
    var buf: [64]u8 = undefined;
    const pos = std.fmt.bufPrint(&buf, "\x1b[{d};1H", .{row}) catch "";
    try out.appendSlice(allocator, pos);

    const width: usize = if (cols > 1) cols - 1 else 1;
    const hints_with_quit = [_]HintSegment{
        .{ .key = "Enter", .label = " open  " },
        .{ .key = "y", .label = " copy  " },
        .{ .key = "d", .label = " download  " },
        .{ .key = ".", .label = " hidden  " },
        .{ .key = "space", .label = " toggle  " },
        .{ .key = "r", .label = " refresh  " },
        .{ .key = "q", .label = " quit" },
    };
    // Layout-created explorers ignore q/Ctrl+C/Esc and stay for the session.
    // Closing them is a zeg-level action (Ctrl+e when focused, or pane close),
    // so don't advertise a local quit key.
    const hints_without_quit = [_]HintSegment{
        .{ .key = "Enter", .label = " open  " },
        .{ .key = "y", .label = " copy  " },
        .{ .key = "d", .label = " download  " },
        .{ .key = ".", .label = " hidden  " },
        .{ .key = "space", .label = " toggle  " },
        .{ .key = "r", .label = " refresh" },
    };
    const hints: []const HintSegment = if (quit_enabled) &hints_with_quit else &hints_without_quit;

    // Narrow panes drop menu names from the end, one at a time, so the key
    // letters (the part users actually press) stay visible as long as
    // possible. Only when even the bare keys do not fit do we truncate them.
    var hidden: usize = 0;
    while (hidden < hints.len and hintLineWidth(hints, hidden) > width) hidden += 1;

    if (hintLineWidth(hints, hidden) > width) {
        var remaining = width;
        for (hints) |hint| {
            if (remaining == 0) break;
            const key_color = std.fmt.bufPrint(&buf, "\x1b[38;5;{d}m", .{fg}) catch "";
            try out.appendSlice(allocator, key_color);
            try appendLimited(out, allocator, hint.key, &remaining);
            if (remaining == 0) break;
            const label_color = std.fmt.bufPrint(&buf, "\x1b[38;5;{d}m", .{dim_fg}) catch "";
            try out.appendSlice(allocator, label_color);
            try appendLimited(out, allocator, hint.label, &remaining);
        }
    } else {
        const shown = hints.len - hidden;
        for (hints, 0..) |hint, i| {
            const key_color = std.fmt.bufPrint(&buf, "\x1b[38;5;{d}m", .{fg}) catch "";
            try out.appendSlice(allocator, key_color);
            try out.appendSlice(allocator, hint.key);
            if (i < shown) {
                const label_color = std.fmt.bufPrint(&buf, "\x1b[38;5;{d}m", .{dim_fg}) catch "";
                try out.appendSlice(allocator, label_color);
                try out.appendSlice(allocator, hint.label);
            } else if (i + 1 < hints.len) {
                const label_color = std.fmt.bufPrint(&buf, "\x1b[38;5;{d}m", .{dim_fg}) catch "";
                try out.appendSlice(allocator, label_color);
                try out.appendSlice(allocator, " ");
            }
        }
    }
    try out.appendSlice(allocator, "\x1b[0m\x1b[K");
}

fn appendLimited(out: *std.ArrayList(u8), allocator: std.mem.Allocator, text: []const u8, remaining: *usize) !void {
    const n = @min(text.len, remaining.*);
    try out.appendSlice(allocator, text[0..n]);
    remaining.* -= n;
}

fn envColor(name: [:0]const u8, fallback: u8) u8 {
    const value = std.c.getenv(name) orelse return fallback;
    return std.fmt.parseInt(u8, std.mem.span(value), 10) catch fallback;
}

fn appendLine(out: *std.ArrayList(u8), allocator: std.mem.Allocator, row: u16, cols: u16, text: []const u8, selected: bool) !void {
    const width: usize = if (cols > 1) cols - 1 else 1;
    const visible = if (text.len > width) text[0..width] else text;
    var buf: [512]u8 = undefined;
    const prefix = std.fmt.bufPrint(&buf, "\x1b[{d};1H", .{row}) catch "";
    try out.appendSlice(allocator, prefix);
    if (selected) try out.appendSlice(allocator, "\x1b[7m");
    try out.appendSlice(allocator, visible);
    if (selected) try out.appendSlice(allocator, "\x1b[0m");
    try out.appendSlice(allocator, "\x1b[K");
}

fn writeAll(bytes: []const u8) void {
    var written: usize = 0;
    while (written < bytes.len) {
        const n = C.write(std.posix.STDOUT_FILENO, bytes.ptr + written, bytes.len - written);
        if (n <= 0) return;
        written += @intCast(n);
    }
}

/// Monotonic milliseconds, for double-click timing.
fn monotonicMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @as(i64, @intCast(@divTrunc(ts.nsec, 1_000_000)));
}

fn entryLessThan(_: void, a: Entry, b: Entry) bool {
    if (a.is_dir != b.is_dir) return a.is_dir;
    const len = @min(a.name.len, b.name.len);
    for (0..len) |i| {
        const ca = std.ascii.toLower(a.name[i]);
        const cb = std.ascii.toLower(b.name[i]);
        if (ca != cb) return ca < cb;
    }
    return std.mem.lessThan(u8, a.name, b.name);
}

test "zeg file_tree 文本文件检测" {
    var app = try App.init(std.testing.allocator, .{ .root = "." });
    defer app.deinit();

    try std.testing.expect(app.isTextFile("src/file_tree.zig"));
    try std.testing.expect(!app.isTextFile("/bin/sh"));
    try std.testing.expect(!app.isTextFile("src"));
}

test "zeg file_tree clickAction 已选目录再次单击切换展开" {
    const dir = Entry{ .path = "src", .name = "src", .is_dir = true, .depth = 0 };
    const file = Entry{ .path = "README.md", .name = "README.md", .is_dir = false, .depth = 0 };
    const parent = Entry{ .path = "..", .name = "..", .is_dir = true, .depth = 0, .is_parent = true };

    // First click on any row only selects it.
    try std.testing.expectEqual(ClickAction.select_only, clickAction(false, &dir));
    try std.testing.expectEqual(ClickAction.select_only, clickAction(false, &file));
    // Clicking the already-selected directory toggles it.
    try std.testing.expectEqual(ClickAction.toggle_dir, clickAction(true, &dir));
    // Already-selected files keep the double-click/Enter open path.
    try std.testing.expectEqual(ClickAction.select_only, clickAction(true, &file));
    // The synthetic parent row navigates up on a second click.
    try std.testing.expectEqual(ClickAction.go_to_parent, clickAction(true, &parent));
    try std.testing.expectEqual(ClickAction.select_only, clickAction(true, null));
}

test "zeg file_tree entryLessThan directories first and case-insensitive" {
    const a = Entry{ .path = "a", .name = "alpha", .is_dir = false, .depth = 0 };
    const b = Entry{ .path = "b", .name = "Beta", .is_dir = false, .depth = 0 };
    const c = Entry{ .path = "c", .name = "dir", .is_dir = true, .depth = 0 };
    try std.testing.expect(entryLessThan({}, a, b));
    try std.testing.expect(entryLessThan({}, c, a));
    try std.testing.expect(!entryLessThan({}, b, a));
}

test "zeg file_tree hintLineWidth 隐藏尾部菜单名只保留按键" {
    const hints = [_]HintSegment{
        .{ .key = "Enter", .label = " open  " },
        .{ .key = "y", .label = " copy  " },
    };
    try std.testing.expectEqual(@as(usize, 20), hintLineWidth(&hints, 0));
    try std.testing.expectEqual(@as(usize, 13), hintLineWidth(&hints, 1));
    try std.testing.expectEqual(@as(usize, 7), hintLineWidth(&hints, 2));
}

test "zeg file_tree appendHintLine 窄宽度从后隐藏菜单名保留按键" {
    const allocator = std.testing.allocator;

    var full: std.ArrayList(u8) = .empty;
    defer full.deinit(allocator);
    try appendHintLine(&full, allocator, 1, 80, 7, 8, true);
    try std.testing.expect(std.mem.indexOf(u8, full.items, "copy") != null);
    try std.testing.expect(std.mem.indexOf(u8, full.items, "quit") != null);

    // 27 content columns (cols-1) fit "Enter open" plus the bare keys.
    var wide: std.ArrayList(u8) = .empty;
    defer wide.deinit(allocator);
    try appendHintLine(&wide, allocator, 1, 28, 7, 8, true);
    try std.testing.expect(std.mem.indexOf(u8, wide.items, " open  ") != null);
    try std.testing.expect(std.mem.indexOf(u8, wide.items, "copy") == null);
    try std.testing.expect(std.mem.indexOf(u8, wide.items, "hidden") == null);
    try std.testing.expect(std.mem.indexOf(u8, wide.items, "space") != null);
    try std.testing.expect(std.mem.indexOf(u8, wide.items, "quit") == null);

    // 21 content columns hide every label but keep every key letter.
    var narrow: std.ArrayList(u8) = .empty;
    defer narrow.deinit(allocator);
    try appendHintLine(&narrow, allocator, 1, 22, 7, 8, true);
    for ([_][]const u8{ "open", "copy", "download", "hidden", "toggle", "refresh", "quit" }) |label| {
        try std.testing.expect(std.mem.indexOf(u8, narrow.items, label) == null);
    }
    for ([_][]const u8{ "Enter", "y", "d", ".", "space", "r", "q" }) |key| {
        try std.testing.expect(std.mem.indexOf(u8, narrow.items, key) != null);
    }

    // Even the key letters do not fit: truncate instead of overflowing.
    var tiny: std.ArrayList(u8) = .empty;
    defer tiny.deinit(allocator);
    try appendHintLine(&tiny, allocator, 1, 4, 7, 8, true);
}
