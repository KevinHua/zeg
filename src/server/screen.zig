/// Screen — manages tabs, panes, and rendering.
const std = @import("std");
const builtin = @import("builtin");
const utils = @import("utils");
const Bus = @import("thread_bus.zig").Bus;
const PluginInstruction = @import("thread_bus.zig").PluginInstruction;
const session_serialization = utils.session_serialization;
const SerializedSession = session_serialization.SerializedSession;
const SerializedTab = session_serialization.SerializedTab;

/// Clipboard helper: fork + pipe + exec pbcopy, write text to stdin.
/// (`open(2)` flags are bitcast from `std.posix.O`; the raw O_* values differ
/// between macOS and Linux, so they must not be hard-coded.)
/// Number of terminal rows consumed by chrome (tab bar + status bar).
const CHROME_HEIGHT: usize = 2;
/// Secondary-menu title flash: two fast on/off cycles in 800ms.
const MENU_FLASH_PERIOD_MS: i64 = 200;
const MENU_FLASH_DURATION_MS: i64 = 800;
/// How long a clicked ` CTRL + ` / ` ALT + ` status-bar toggle keeps its
/// side of the first line expanded before it collapses back.
const STATUS_EXPAND_MS: i64 = 3000;

fn menuFlashOn(start_ms: i64, until_ms: i64, now_ms: i64) bool {
    if (until_ms == 0 or now_ms >= until_ms) return false;
    const elapsed = now_ms -| start_ms;
    return @mod(@divTrunc(elapsed, MENU_FLASH_PERIOD_MS), 2) == 0;
}

/// Next on/off boundary for the title flash, or 0 when it has finished.
fn menuFlashNextDeadline(start_ms: i64, until_ms: i64, now_ms: i64) i64 {
    if (until_ms == 0 or now_ms >= until_ms) return 0;
    const elapsed = now_ms -| start_ms;
    const phase = @divTrunc(elapsed, MENU_FLASH_PERIOD_MS);
    const next = start_ms + (phase + 1) * MENU_FLASH_PERIOD_MS;
    return @min(next, until_ms);
}

/// Upper bound for the in-memory clipboard (`Ctrl+v` paste source). Copies
/// larger than this are truncated so a huge OSC 52 payload from a pane
/// application cannot grow the screen thread's memory without limit.
const MAX_CLIPBOARD_BYTES: usize = 1024 * 1024;

/// Sanity bounds for a client-reported terminal size. The grid computes
/// `cols - 1`/`rows - 1` in many places, so 0 is not representable, and an
/// enormous value would make the screen thread allocate (and render) a huge
/// grid on behalf of a single client.
const MAX_TERMINAL_COLS: usize = 1000;
const MAX_TERMINAL_ROWS: usize = 500;

fn clampTerminalDim(value: usize, max: usize) usize {
    return @min(@max(value, 1), max);
}

/// Stable tab role for the built-in file-tree explorer pane (Ctrl+e). Layout
/// presets use the same name, so a preset explorer is reused instead of
/// spawning a second one.
const EXPLORER_ROLE = "explorer";

/// Quote one argument for the `sh -c` command line used by pane spawns.
fn shellQuoteAlloc(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    try buf.append(allocator, '\'');
    for (value) |c| {
        if (c == '\'') {
            try buf.appendSlice(allocator, "'\\''");
        } else {
            try buf.append(allocator, c);
        }
    }
    try buf.append(allocator, '\'');
    return buf.toOwnedSlice(allocator);
}

/// Absolute path of the running zeg executable (or the bare `zeg` fallback
/// when it was launched through PATH). Caller owns the result.
fn currentZegExeAlloc(allocator: std.mem.Allocator) ?[]u8 {
    if (std.c.getenv("ZEG_EXE_PATH")) |p| {
        const dir = std.mem.span(p);
        return std.fs.path.join(allocator, &.{ dir, "zeg" }) catch null;
    }
    return allocator.dupe(u8, "zeg") catch null;
}

/// Build the Ctrl+e explorer command line. `--root .` resolves against the
/// pane's cwd, inherited from the focused pane at spawn time. The running
/// binary's directory (`ZEG_EXE_PATH`) is preferred over PATH so the explorer
/// works when zeg was started by absolute path.
fn explorerCommandAlloc(allocator: std.mem.Allocator) ?[]u8 {
    const exe = currentZegExeAlloc(allocator) orelse return null;
    defer allocator.free(exe);
    const quoted = shellQuoteAlloc(allocator, exe) catch return null;
    defer allocator.free(quoted);
    return std.fmt.allocPrint(allocator, "{s} file-tree --root . --target-role editor", .{quoted}) catch null;
}

/// Command for the Help floating pane: print this binary's `--help`, then
/// replace the shell with `sleep` so the pane has no prompt and ignores input.
fn helpCommandAlloc(allocator: std.mem.Allocator) ?[]u8 {
    const exe = currentZegExeAlloc(allocator) orelse return null;
    defer allocator.free(exe);
    const quoted = shellQuoteAlloc(allocator, exe) catch return null;
    defer allocator.free(quoted);
    return std.fmt.allocPrint(
        allocator,
        "{s} --help; stty -echo 2>/dev/null; printf '\\033[?25l'; exec sleep 2147483647",
        .{quoted},
    ) catch null;
}

/// State object types for infrastructure tracking.
const FrameColorOverride = struct {
    color: []const u8,
    text: ?[]const u8 = null,
};
const PaneGroup = struct {
    group_id: u32,
    pane_ids: std.ArrayList(u32),
    highlighted: bool,
};

/// A CLI client blocked on a pane's exit (`zeg run --block-until-*`).
const BlockedClient = struct {
    client_id: u16,
    condition: ?utils.data.UnblockCondition,
};

/// A CLI client's pane-render subscription (`zeg subscribe`).
const RenderSubscription = struct {
    /// Pane IDs to stream (empty = all panes of the active tab).
    pane_ids: std.ArrayList(PaneId),
    /// If non-null, include the last N scrollback lines with the initial
    /// snapshot (0 = all scrollback).
    scrollback: ?u32,
    /// Whether to include ANSI escape sequences in the streamed text.
    ansi: bool,
    /// Whether the subscription requested scrollback (for the has_scrollback flag).
    has_scrollback: bool,
    /// Hash of the last viewport delivered per terminal pane, so unchanged
    /// panes don't produce a stream of identical updates (zeg behaviour).
    previous_hashes: std.AutoHashMap(u32, u64),
};

/// Resolve a floating-pane coordinate (`1` or `10%`) against a viewport size.
fn coordToSize(coord: utils.ipc.common.FloatingCoordinate, total: usize) usize {
    return switch (coord) {
        .fixed => |v| v,
        .percent => |pct| blk: {
            const f = @as(f32, @floatFromInt(total)) * pct / 100.0;
            break :blk @intFromFloat(@max(0.0, @round(f)));
        },
    };
}

/// Find a terminal pane anywhere in the session (not just the active tab).
fn findTerminalPane(screen: *ScreenThread, pane_id: u32) ?*TerminalPane {
    for (screen.tab_manager.tabs.items) |*t| {
        if (t.getPane(pane_id)) |p| return p;
    }
    return null;
}
const SuppressedPaneInfo = struct {
    tab_id: usize,
};
const PaneColorOverride = struct {
    fg: ?[]const u8 = null,
    bg: ?[]const u8 = null,
};

const C = struct {
    extern "c" fn fork() i32;
    extern "c" fn pipe(fds: *[2]i32) i32;
    extern "c" fn close(fd: i32) i32;
    extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
    extern "c" fn dup2(old_fd: i32, new_fd: i32) i32;
    extern "c" fn execvp(file: [*:0]const u8, argv: [*]?[*:0]const u8) i32;
    extern "c" fn waitpid(pid: i32, status: *i32, options: i32) i32;
    // NOTE: `open` is variadic in libc. Declaring the mode as a fixed third
    // parameter made the Darwin ABI pass it in a register while libc reads it
    // from the variadic stack area, producing garbage file modes (e.g.
    // dump-layout files ended up unreadable for their owner).
    extern "c" fn open(path: [*:0]const u8, flags: i32, ...) i32;
    extern "c" fn read(fd: i32, buf: [*]u8, count: usize) isize;
    extern "c" fn unlink(path: [*:0]const u8) i32;
    extern "c" fn usleep(usec: u32) i32;
    extern "c" fn mkdir(path: [*:0]const u8, mode: u32) i32;
};

/// Replace a cached chrome row with `bytes` (capacity is reused).
fn cacheRow(slot: *std.ArrayList(u8), allocator: std.mem.Allocator, bytes: []const u8) void {
    slot.clearRetainingCapacity();
    slot.appendSlice(allocator, bytes) catch {};
}

/// Write bytes to a file at the given path, creating or truncating.
fn writeFile(path: []const u8, content: []const u8) void {
    const allocator = std.heap.page_allocator;
    const z_path = allocator.dupeSentinel(u8, path, 0) catch return;
    defer allocator.free(z_path);
    const fd = C.open(z_path, @bitCast(std.posix.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }), @as(u32, 0o600));
    if (fd < 0) return;
    defer _ = C.close(fd);
    var written: usize = 0;
    while (written < content.len) {
        const n = C.write(fd, content.ptr + written, content.len - written);
        if (n < 0) break;
        written += @as(usize, @intCast(n));
    }
}

/// Append a grid row's plain text (trailing spaces trimmed) to the buffer.
fn appendRowPlainText(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, row: *const @import("panes/grid.zig").Row) !void {
    var last_non_space: i64 = -1;
    for (row.chars.items, 0..) |*tc, i| {
        if (tc.character != ' ') last_non_space = @intCast(i);
    }
    const end: usize = if (last_non_space >= 0) @intCast(last_non_space + 1) else 0;
    for (row.chars.items[0..end]) |*tc| {
        if (tc.character == ' ') {
            try buf.append(allocator, ' ');
        } else {
            var cb: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(tc.character, &cb) catch 0;
            try buf.appendSlice(allocator, cb[0..len]);
        }
    }
}

/// Maximum length (bytes) of a file name typed into the export prompt.
const MAX_EXPORT_PATH_BYTES: usize = 4096;

/// Characters accepted in an exported file name. Only a plain file name is
/// allowed: letters/digits, spaces, a few punctuation marks and UTF-8 text.
/// Path separators (`/`), home expansion (`~`), quotes (`'`, `"`), brackets,
/// backslashes and shell metacharacters are dropped as they are typed/pasted
/// so a slip cannot create a strange file or write outside the pane's cwd.
fn isAllowedExportChar(ch: u8) bool {
    if (ch >= 0x80) return true; // UTF-8 text (Chinese, emoji, ...)
    if (std.ascii.isAlphanumeric(ch)) return true;
    return switch (ch) {
        ' ', '.', '_', '-', '(', ')', '+', ',', '@', '#', '%', '=' => true,
        else => false,
    };
}

/// Append typed/pasted characters to the export file-name buffer. Control
/// characters and escape sequences are stripped first, then any character not
/// in the safe file-name set is ignored. The total length is capped so a paste
/// cannot grow the buffer without bound.
fn appendExportFileName(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, chunk: []const u8) void {
    var filtered: std.ArrayList(u8) = .empty;
    defer filtered.deinit(allocator);
    utils.data.appendPrintableInput(&filtered, allocator, chunk);
    const room = MAX_EXPORT_PATH_BYTES -| buf.items.len;
    if (room == 0) return;
    var written: usize = 0;
    for (filtered.items) |ch| {
        if (written >= room) break;
        if (!isAllowedExportChar(ch)) continue;
        buf.append(allocator, ch) catch return;
        written += 1;
    }
}

/// True when `name` contains at least one letter/digit (or non-ASCII text), so
/// punctuation-only leftovers such as `]` or `/` cannot create a file.
fn hasExportNameBody(name: []const u8) bool {
    for (name) |ch| {
        if (ch >= 0x80 or std.ascii.isAlphanumeric(ch)) return true;
    }
    return false;
}

/// True when `s` ends with `.txt` (ASCII case-insensitive).
fn endsWithTxt(s: []const u8) bool {
    if (s.len < 4) return false;
    return std.ascii.eqlIgnoreCase(s[s.len - 4 ..], ".txt");
}

/// Suggested export file name: the pane title with path-hostile characters
/// replaced by `-`, plus a `.txt` suffix. Falls back to `pane-<id>.txt` when
/// the title is empty.
fn defaultExportFileName(allocator: std.mem.Allocator, title: []const u8, pane_id: u32) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    const trimmed = std.mem.trim(u8, title, " \t\r\n");
    for (trimmed) |ch| {
        if (out.items.len >= 80) break;
        const bad = ch < 0x20 or ch == 0x7f or
            ch == '/' or ch == '\\' or ch == ':' or ch == '*' or ch == '?' or
            ch == '"' or ch == '<' or ch == '>' or ch == '|';
        if (bad) {
            // One replacement dash per run of hostile characters.
            if (out.items.len > 0 and out.items[out.items.len - 1] != '-') {
                try out.append(allocator, '-');
            }
        } else {
            try out.append(allocator, ch);
        }
    }

    const base = std.mem.trim(u8, out.items, " .-");
    if (base.len == 0) return std.fmt.allocPrint(allocator, "pane-{d}.txt", .{pane_id});
    if (endsWithTxt(base)) return allocator.dupe(u8, base);
    return std.fmt.allocPrint(allocator, "{s}.txt", .{base});
}

/// `$HOME`, or null when it is unset/empty.
fn homeDir() ?[]const u8 {
    const home = std.c.getenv("HOME") orelse return null;
    const s = std.mem.span(home);
    return if (s.len > 0) s else null;
}

/// Resolve the file name typed into the PANE menu's export prompt.
///
/// * `~`/`~/...` expand against `home`;
/// * absolute paths are used verbatim;
/// * anything else is relative to the pane's cwd, falling back to the
///   session launch directory (`default_cwd`) and finally `$HOME`.
fn resolveExportPath(
    allocator: std.mem.Allocator,
    pane_cwd: ?[]const u8,
    default_cwd: ?[]const u8,
    home: ?[]const u8,
    raw_in: []const u8,
) ![]u8 {
    const raw = std.mem.trim(u8, raw_in, " \t\r\n");
    if (raw.len == 0) return error.EmptyFileName;

    if (raw[0] == '~' and (raw.len == 1 or raw[1] == '/')) {
        const h = home orelse return error.NoHomeDir;
        if (raw.len == 1) return allocator.dupe(u8, h);
        return std.fs.path.join(allocator, &.{ h, raw[2..] });
    }
    if (std.fs.path.isAbsolute(raw)) return allocator.dupe(u8, raw);

    const base = pane_cwd orelse default_cwd orelse home orelse return error.NoBaseDir;
    if (base.len == 0) return allocator.dupe(u8, raw);
    return std.fs.path.join(allocator, &.{ base, raw });
}

/// Collect the pane's full text (scrollback + viewport), one line per row,
/// with trailing blank lines/whitespace trimmed. Mirrors `dump-screen --full`
/// output but returns a tidy file body.
fn collectPaneText(allocator: std.mem.Allocator, grid: *const @import("panes/grid.zig").Grid, buf: *std.ArrayList(u8)) !void {
    for (grid.lines_above.items) |*row| {
        try appendRowPlainText(buf, allocator, row);
        try buf.append(allocator, '\n');
    }
    for (grid.viewport.items) |*row| {
        try appendRowPlainText(buf, allocator, row);
        try buf.append(allocator, '\n');
    }
    var end = buf.items.len;
    while (end > 0 and (buf.items[end - 1] == '\n' or buf.items[end - 1] == ' ' or buf.items[end - 1] == '\t')) end -= 1;
    buf.shrinkRetainingCapacity(end);
    if (buf.items.len > 0) try buf.append(allocator, '\n');
}

/// Write `content` to `path`, creating missing parent directories. Returns an
/// error instead of silently doing nothing so the status bar can report it.
fn writeExportFile(path: []const u8, content: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir| {
        if (dir.len > 0) mkdirs(dir);
    }
    const allocator = std.heap.page_allocator;
    const z_path = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(z_path);
    const fd = C.open(z_path, @bitCast(std.posix.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }), @as(u32, 0o600));
    if (fd < 0) return error.OpenFailed;
    defer _ = C.close(fd);
    var written: usize = 0;
    while (written < content.len) {
        const n = C.write(fd, content.ptr + written, content.len - written);
        if (n <= 0) return error.WriteFailed;
        written += @as(usize, @intCast(n));
    }
}

/// `mkdir -p` for the export destination's parent directory. Existing
/// components are ignored; permission failures surface when the file is
/// opened.
fn mkdirs(path: []const u8) void {
    const allocator = std.heap.page_allocator;
    var i: usize = 1; // skip a leading '/'
    if (path[0] != '/') i = 0;
    while (i <= path.len) : (i += 1) {
        if (i != path.len and path[i] != '/') continue;
        const prefix = path[0..i];
        const z = allocator.dupeSentinel(u8, prefix, 0) catch return;
        defer allocator.free(z);
        _ = C.mkdir(z.ptr, 0o755);
    }
}

/// Determine the preferred terminal editor command.
/// Checks $VISUAL first, then $EDITOR, falling back to "vim".
fn getEditorCommand() []const u8 {
    if (std.c.getenv("VISUAL")) |s| return std.mem.span(s);
    if (std.c.getenv("EDITOR")) |s| return std.mem.span(s);
    return "vim";
}

pub fn clipboardCopy(text: []const u8) void {
    var fds: [2]i32 = undefined;
    if (C.pipe(&fds) < 0) return;

    const pid = C.fork();
    if (pid < 0) {
        _ = C.close(fds[0]);
        _ = C.close(fds[1]);
        return;
    }

    if (pid == 0) {
        // Child: read end -> stdin, close write end
        _ = C.close(fds[1]);
        _ = C.close(0); // close old stdin
        _ = C.dup2(fds[0], 0);
        _ = C.close(fds[0]);
        var argv: [2]?[*:0]const u8 = .{ "/usr/bin/pbcopy", null };
        _ = C.execvp("/usr/bin/pbcopy", &argv);
        const Cx = struct {
            extern "c" fn _exit(status: i32) noreturn;
        };
        Cx._exit(1);
    }

    // Parent: write end, close read end
    _ = C.close(fds[0]);
    var written: usize = 0;
    while (written < text.len) {
        const n = C.write(fds[1], text.ptr + written, text.len - written);
        if (n < 0) break;
        written += @as(usize, @intCast(n));
    }
    _ = C.close(fds[1]);
    var status: i32 = 0;
    _ = C.waitpid(pid, &status, 0);
}

/// Pipe `text` to `command`'s stdin (e.g. `copy_command "pbcopy"` or
/// `"xclip -selection clipboard"`). The command line is split on spaces.
/// Mirrors `clipboardCopy` but with a user-provided program.
fn copyToCommand(command: []const u8, text: []const u8) void {
    var fds: [2]i32 = undefined;
    if (C.pipe(&fds) < 0) return;

    const pid = C.fork();
    if (pid < 0) {
        _ = C.close(fds[0]);
        _ = C.close(fds[1]);
        return;
    }

    if (pid == 0) {
        // Child: stdin <- pipe read end.
        _ = C.close(fds[1]);
        _ = C.close(0);
        _ = C.dup2(fds[0], 0);
        _ = C.close(fds[0]);

        var buf: [1024]u8 = undefined;
        const n = @min(command.len, buf.len - 1);
        @memcpy(buf[0..n], command[0..n]);
        buf[n] = 0;

        var argv: [32]?[*:0]const u8 = undefined;
        var argc: usize = 0;
        var start: ?usize = null;
        var i: usize = 0;
        while (i <= n) : (i += 1) {
            const sep = i == n or buf[i] == ' ' or buf[i] == '\t';
            if (sep) {
                if (start) |s| {
                    buf[i] = 0;
                    if (argc + 1 < argv.len) {
                        argv[argc] = @ptrCast(&buf[s]);
                        argc += 1;
                    }
                    start = null;
                }
            } else if (start == null) {
                start = i;
            }
        }
        argv[argc] = null;
        if (argc == 0) {
            const Cx = struct {
                extern "c" fn _exit(status: i32) noreturn;
            };
            Cx._exit(1);
        }
        _ = C.execvp(argv[0].?, &argv);
        const Cx = struct {
            extern "c" fn _exit(status: i32) noreturn;
        };
        Cx._exit(1);
    }

    // Parent: write the selection, close the pipe, reap the child.
    _ = C.close(fds[0]);
    var written: usize = 0;
    while (written < text.len) {
        const w = C.write(fds[1], text.ptr + written, text.len - written);
        if (w < 0) break;
        written += @as(usize, @intCast(w));
    }
    _ = C.close(fds[1]);
    var status: i32 = 0;
    _ = C.waitpid(pid, &status, 0);
}

pub const ClientId = u16;
pub const TabIndex = usize;
pub const PaneId = utils.data.PaneId;
pub const Position = utils.position.Position;

/// Payload for plugin pane creation instructions.
pub const PluginPanePayload = struct {
    client_id: ClientId,
    file_path: []const u8,
    configuration: []const u8,
    should_float: bool,
    pane_name: ?[]const u8 = null,
};

/// ScreenInstruction — messages sent to the screen thread.
pub const ScreenInstruction = union(enum) {
    pty_bytes: PtyBytesPayload,
    render,
    render_to_clients,
    new_pane: NewPaneScreenPayload,
    resize: ResizeScreenPayload,
    resize_pane: ResizePanePayload,
    switch_focus: SwitchFocusPayload,
    move_focus_left: MoveFocusPayload,
    move_focus_down: MoveFocusPayload,
    move_focus_up: MoveFocusPayload,
    move_focus_right: MoveFocusPayload,
    move_focus_left_or_previous_tab: MoveFocusPayload,
    move_focus_right_or_next_tab: MoveFocusPayload,
    move_pane: MovePaneScreenPayload,
    move_pane_up: MovePaneScreenPayload,
    move_pane_down: MovePaneScreenPayload,
    move_pane_right: MovePaneScreenPayload,
    move_pane_left: MovePaneScreenPayload,
    move_pane_backwards: MovePaneScreenPayload,
    exit,
    clear_screen: ClearScreenPayload,
    dump_screen: DumpScreenPayload,
    dump_layout: DumpLayoutPayload,
    scroll_up: ScrollPayload,
    scroll_down: ScrollPayload,
    scroll_up_at: ScrollAtPayload,
    scroll_down_at: ScrollAtPayload,
    scroll_to_top: ScrollPayload,
    scroll_to_bottom: ScrollPayload,
    page_scroll_up: ScrollPayload,
    page_scroll_down: ScrollPayload,
    half_page_scroll_up: ScrollPayload,
    half_page_scroll_down: ScrollPayload,
    copy_mode_move_cursor: struct { client_id: ClientId, direction: utils.data.Direction },
    copy_mode_toggle_select: TogglePayload,
    copy_mode_yank: TogglePayload,
    /// Paste the in-memory clipboard (`clipboard_buffer`) into the focused
    /// pane (Ctrl+v).
    paste_clipboard: TogglePayload,
    toggle_focus_fullscreen: TogglePayload,
    toggle_pane_frames: TogglePayload,
    toggle_active_sync_tab: TogglePayload,
    /// Show/focus the built-in file-tree explorer pane, or close it when it
    /// already has focus (Ctrl+e).
    toggle_explorer: TogglePayload,
    close_focus: CloseFocusPayload,
    go_to_next_tab: GoToTabPayload,
    go_to_previous_tab: GoToTabPayload,
    go_to_tab: GoToTabIndexPayload,
    go_to_tab_by_id: GoToTabByIdPayload,
    go_to_tab_name: GoToTabByNamePayload,
    toggle_tab: GoToTabPayload,
    close_tab: CloseTabPayload,
    new_tab: NewTabScreenPayload,
    move_tab: MoveTabScreenPayload,
    detach,
    quit,
    switch_to_mode: SwitchModePayload,
    write: WritePayload,
    write_chars: WriteCharsPayload,
    paste: PastePayload,
    search: SearchPayload,
    search_input: SearchInputPayload,
    search_toggle_option: SearchToggleOptionPayload,
    toggle_mouse_mode,
    /// Expand the left ` CTRL + ` mode menu for a few seconds (`Ctrl +`, same
    /// as clicking the prefix). The right-side hints yield.
    expand_status_main,
    /// Expand the right-side ` ALT + ` status-bar hints for a few seconds
    /// (`Alt +`, same as clicking the token). The left menu yields.
    expand_status_hints,
    /// Cycle the first line through NORMAL -> CTRL (left menu expanded) ->
    /// ALT (right hints expanded) -> NORMAL (`Ctrl ]`).
    cycle_status_expansion,
    /// Collapse either transient status-bar expansion: raised by any menu
    /// click or key press while one is open.
    collapse_status_expansion,
    /// Runtime-only config override (`zeg options`); strings are owned by the screen thread.
    set_config_option: struct { key: []const u8, value: []const u8 },
    write_character: WriteCharacterPayload,
    focus_next_pane: FocusPayload,
    focus_previous_pane: FocusPayload,
    focus_next_in_stack: FocusPayload,
    focus_previous_in_stack: FocusPayload,
    add_red_pane_frame_color_override: struct { pane_ids: []const u32, text: []const u8 },
    add_highlight_pane_frame_color_override: struct { pane_ids: []const u32, text: []const u8 },

    // Tab/pane rename support
    tab_name_input: TabNameInputPayload,
    undo_rename_tab: TogglePayload,
    pane_name_input: PaneNameInputPayload,
    /// Mark the current rename-style inline prompt as the PANE menu's `e`
    /// export-file-name prompt (Enter writes the pane content to that file).
    start_pane_export: struct { client_id: ClientId },
    undo_rename_pane: TogglePayload,
    /// Set the chrome title from the server (after `set_session_title`).
    /// The slice is owned by the screen thread.
    session_title: struct { title: []const u8 },
    /// Show a transient status-bar hint requested by a client (remote-attach
    /// download results). `text` is owned by the screen thread.
    show_status_hint: struct { text: []const u8, duration_ms: u32 = 5000 },
    /// One typed chunk for the SESSION menu's title prompt (owned by screen).
    session_title_input: struct { client_id: ClientId, input: []const u8 },
    rename_terminal_pane: struct { client_id: ClientId, pane_id: u32, name: []const u8 },

    // Stacked pane support
    new_stacked_pane: NewPaneScreenPayload,

    // Floating pane support
    new_floating_pane: struct {
        client_id: ClientId,
        command: ?[]const u8 = null,
        cwd: ?[]const u8 = null,
        /// Pane title; owned by the screen thread.
        pane_name: ?[]const u8 = null,
        /// Close the pane when its command exits.
        close_on_exit: bool = false,
        /// Explicit floating geometry (`zeg run --floating --x/--y/--width/--height`).
        coordinates: ?utils.ipc.common.FloatingPaneCoordinates = null,
        /// CLI client blocked on this pane's exit (`--block-until-*`).
        blocked_client_id: ?u16 = null,
        unblock_condition: ?utils.data.UnblockCondition = null,
        /// Absolute file path for `zeg edit --floating` panes; owned by the
        /// screen thread.
        open_path: ?[]const u8 = null,
    },
    toggle_floating_panes: TogglePayload,
    show_floating_panes: struct { client_id: ClientId, tab_id: ?usize = null },
    hide_floating_panes: struct { client_id: ClientId, tab_id: ?usize = null },
    toggle_floating_visibility: struct { client_id: ClientId, tab_id: ?usize = null },
    toggle_floating_tile: struct { client_id: ClientId, tab_id: ?usize = null },
    toggle_pane_embed_or_floating: TogglePayload,

    // Background job support
    clear_pane_frame_color_override: struct { pane_ids: []const u32 },
    serialize_layout_for_resurrection,
    set_tab_bell_flash: struct { tab_id: usize, flashing: bool },

    // Input mode / dialog actions
    copy: TogglePayload,
    /// SESSION menu `h`: show the built-in help in a transient floating pane.
    show_help: TogglePayload,
    /// NORMAL Esc: hide the focused floating pane, otherwise forward Esc.
    escape: TogglePayload,
    /// An unbound key was pressed in a secondary menu: flash its title.
    flash_menu_title,
    confirm: TogglePayload,
    deny: TogglePayload,
    rename_backspace: TogglePayload,

    // Layout swap actions
    previous_swap_layout: TogglePayload,
    next_swap_layout: TogglePayload,

    // Pane-level operations
    close_terminal_pane: struct { client_id: ClientId, pane_id: u32 },
    /// Pane process exited — from PTY reader thread.
    pane_exit: struct {
        pane_id: u32,
        exit_status: ?i32 = null,
    },

    // Borderless pane support
    toggle_pane_borderless: struct { client_id: ClientId, pane_id: u32 },
    set_pane_borderless: struct { client_id: ClientId, pane_id: u32, borderless: bool },

    // Focus a specific pane by ID
    focus_pane_with_id: struct { client_id: ClientId, pane_id: u32 },

    // Plugin render output — bytes produced by a PluginInstance.render()
    plugin_render_output: PluginRenderPayload,

    // Deliver `zeg pipe --plugin <url> --payload <data>` data to matching plugins
    cli_pipe_to_plugin: struct {
        plugin: []const u8,
        payload: []const u8,
        cli_client_id: u16,
    },

    // Apply a KDL layout to the active tab
    apply_kdl_layout: []const u8,

    // IPC queries — responses are sent back via ServerInstruction.query_response
    query_tab_names: struct { client_id: ClientId },
    list_panes: struct {
        client_id: ClientId,
        show_tab: bool = false,
        show_command: bool = false,
        show_state: bool = false,
        show_geometry: bool = false,
        show_all: bool = false,
        output_json: bool = false,
    },
    list_tabs: struct {
        client_id: ClientId,
        show_state: bool = false,
        show_dimensions: bool = false,
        show_panes: bool = false,
        show_layout: bool = false,
        show_all: bool = false,
        output_json: bool = false,
    },
    list_clients: struct { client_id: ClientId },
    current_tab_info: struct { client_id: ClientId, output_json: bool = false },
    are_floating_panes_visible: struct { client_id: ClientId, tab_id: ?usize = null },

    // Mouse event forwarding
    mouse_event: MouseEventPayload,

    // Theme switching
    set_theme: SetThemePayload,

    // Apply a built-in UI theme by index (from the Ctrl+y picker).
    set_ui_theme: struct { client_id: ClientId, index: usize },

    // Web/mobile sticky modifier state. Display only: the browser applies the
    // modifiers to its next key event and sends `false` again afterwards.
    set_web_sticky_modifiers: struct { client_id: ClientId, ctrl: bool, alt: bool, shift: bool = false },

    // Pane color override
    set_pane_color: SetPaneColorPayload,

    // Open file in an editor pane (zeg edit CLI command)
    edit_file: EditFileScreenPayload,

    // Session operations
    save_session: TogglePayload,
    dump_layout_to_plugin: struct { plugin_id: u32, tab_index: ?usize },
    get_focused_pane_info: struct { client_id: ClientId, plugin_id: u32 },
    get_pane_info: struct { pane_id: PaneId },
    get_tab_info: struct { tab_id: usize },
    get_pane_scrollback: struct { pane_id: PaneId, client_id: ClientId, full_scrollback: bool },

    // Scroll-related operations
    clear_scroll: TogglePayload,
    set_selectable: struct { pane_id: PaneId, selectable: bool },
    show_plugin_cursor: struct { plugin_id: u32, client_id: ClientId },
    /// The link plugin registers itself so clicks can be routed to it. The
    /// host still detects/highlights links natively.
    register_link_plugin: struct { plugin_id: u32 },

    // Pane lifecycle operations
    close_pane: struct { pane_id: PaneId, client_id: ?ClientId, exit_status: ?i32 },
    hold_pane: struct { pane_id: PaneId, exit_status: ?i32, run_command: bool },
    update_pane_name: struct { name: []const u8, client_id: ClientId },

    // Apply a layout to a tab (full structured layout, not KDL string)
    apply_layout: struct { client_id: ClientId },

    // Tab operations — rename, move, close by id
    update_tab_name: struct { name: []const u8, client_id: ClientId },
    move_tab_left: TogglePayload,
    move_tab_right: TogglePayload,
    close_tab_with_id: struct { tab_id: usize },
    rename_tab_with_id: struct { tab_id: usize, name: []const u8 },
    break_panes_to_tab_with_id: struct { pane_ids: []const u32, tab_id: usize, client_id: ClientId },

    // Terminal-level settings
    terminal_resize: struct { cols: usize, rows: usize },
    terminal_pixel_dimensions: struct { cols: usize, rows: usize },
    terminal_background_color: []const u8,
    terminal_foreground_color: []const u8,
    terminal_color_registers: []const u8,

    // Host query forwarding (app-in-pane protocol)
    forward_host_query: struct { pane_id: PaneId },
    forwarded_reply_from_host: struct { token: u32, reply_bytes: []const u8 },
    resume_pane_after_forward: struct { pane_id: PaneId, reply_bytes: []const u8 },

    // Host terminal theme detection / override
    host_terminal_theme_changed: struct { mode: []const u8 },
    set_dark_theme: TogglePayload,
    set_light_theme: TogglePayload,
    toggle_theme: TogglePayload,

    // Input mode changes
    change_mode: struct { mode: usize, previous_mode: ?usize, client_id: ClientId },
    change_mode_for_all_clients: struct { mode: usize, previous_mode: ?usize },

    // Client lifecycle
    add_client: struct { client_id: ClientId, is_web_client: bool, tab_position: ?usize },
    remove_client: struct { client_id: ClientId },

    // Search operations
    update_search: struct { input: []const u8, client_id: ClientId },
    search_down: TogglePayload,
    search_up: TogglePayload,
    search_toggle_whole_word: TogglePayload,

    // Layout override
    store_layout_from_plugin: struct { layout_data: []u8 },
    override_layout: struct { client_id: ClientId },
    override_layout_complete: struct { client_id: ClientId },

    // Plugin pane creation
    new_tiled_plugin_pane: PluginPanePayload,
    new_floating_plugin_pane: PluginPanePayload,
    new_in_place_plugin_pane: PluginPanePayload,
    start_or_reload_plugin_pane: PluginPanePayload,
    add_plugin: struct { client_id: ClientId, plugin_id: u32 },
    update_plugin_loading_stage: struct { plugin_id: u32 },
    start_plugin_loading_indication: struct { plugin_id: u32 },
    progress_plugin_loading_offset: struct { plugin_id: u32 },
    request_state_update_for_plugins,
    launch_or_focus_plugin: PluginPanePayload,
    launch_plugin: PluginPanePayload,

    // Pane suppression
    suppress_pane: struct { pane_id: PaneId, client_id: ClientId },
    unsuppress_pane: struct { pane_id: PaneId, should_float: bool },
    unsuppress_or_expand_pane: struct { pane_id: PaneId, should_float: bool },

    // Pane/tab renaming by specific identifiers
    rename_pane: struct { pane_id: PaneId, name: []const u8 },
    rename_active_pane: struct { name: []const u8, client_id: ClientId },
    rename_tab: struct { tab_id: usize, name: []const u8 },

    // Plugin permissions
    request_plugin_permissions: struct { plugin_id: u32 },

    // Break pane operations (split to new tab or side)
    break_pane: struct { client_id: ClientId },
    break_pane_right: TogglePayload,
    break_pane_left: TogglePayload,

    // Session management
    update_session_infos: TogglePayload,
    replace_pane: struct { pane_id: PaneId, client_id: ClientId },
    rename_session: struct { name: []const u8, client_id: ClientId },
    list_clients_metadata: struct { client_id: ClientId },

    // Reconfigure styling/keybindings
    reconfigure: struct { client_id: ClientId },

    // Command/terminal pane operations
    rerun_command_pane: struct { pane_id: u32 },
    resize_pane_with_id: struct { pane_id: PaneId },
    write_to_pane_id: struct { pane_id: PaneId, bytes: []const u8 },
    write_key_to_pane_id: struct { pane_id: PaneId, bytes: []const u8 },
    copy_text_to_clipboard: struct { text: []const u8, plugin_id: u32 },

    // Plugin-initiated terminal pane creation (openFile / openTerminal)
    new_terminal_pane_from_plugin: struct { command: ?[]const u8, cwd: ?[]const u8 },

    // Directory change operation — write OSC 7 to the active pane
    change_host_directory: struct { cwd: []const u8 },

    // Direct pane-by-pane scroll/resize/move operations
    move_pane_with_pane_id: struct { pane_id: PaneId },
    move_pane_with_pane_id_in_direction: struct { pane_id: PaneId },
    clear_screen_for_pane_id: struct { pane_id: PaneId },
    scroll_up_in_pane_id: struct { pane_id: PaneId },
    scroll_down_in_pane_id: struct { pane_id: PaneId },
    scroll_to_top_in_pane_id: struct { pane_id: PaneId },
    scroll_to_bottom_in_pane_id: struct { pane_id: PaneId },
    page_scroll_up_in_pane_id: struct { pane_id: PaneId },
    page_scroll_down_in_pane_id: struct { pane_id: PaneId },
    toggle_pane_id_fullscreen: struct { pane_id: PaneId },
    toggle_pane_embed_or_eject_for_pane_id: struct { pane_id: PaneId },

    // Tab operations by index
    close_tab_with_index: struct { tab_index: usize },
    break_panes_to_new_tab: struct { pane_ids: []const u32, client_id: ClientId },
    break_panes_to_tab_with_index: struct { pane_ids: []const u32, tab_index: usize, client_id: ClientId },

    // Plugin interactions
    list_clients_to_plugin: struct { plugin_id: u32, client_id: ClientId },
    toggle_pane_pinned: TogglePayload,
    set_floating_pane_pinned: struct { pane_id: PaneId, pinned: bool },
    stack_panes: struct { pane_ids: []const u32, client_id: ClientId },
    change_floating_panes_coordinates: struct { client_id: ClientId },

    // Multi-pane group operations
    group_and_ungroup_panes: struct { client_id: ClientId },
    highlight_and_unhighlight_panes: struct { client_id: ClientId },
    float_multiple_panes: struct { pane_ids: []const u32, client_id: ClientId },
    embed_multiple_panes: struct { pane_ids: []const u32, client_id: ClientId },
    toggle_pane_in_group: TogglePayload,
    toggle_group_marking: TogglePayload,

    // Session/mouse/keyboard operations
    session_sharing_status_change: struct { sharing: bool },
    set_mouse_selection_support: struct { pane_id: PaneId, supported: bool },
    intercept_key_presses: struct { plugin_id: u32, client_id: ClientId },
    clear_key_presses_intercepts: struct { client_id: ClientId },
    replace_pane_with_existing_pane: struct { old_pane_id: PaneId, new_pane_id: PaneId, suppress: bool },

    // Watcher client operations (follow-mode)
    /// `cols`/`rows` are only used to bring up a session that has not spawned
    /// its PTY yet (read-only web viewer on a headless session). Merely
    /// attaching does not add the watcher to `clients`; a later
    /// `terminal_resize` (read-only viewers may still resize) does, so it then
    /// participates in `recomputeScreenSize` like any other client.
    add_watcher_client: struct { client_id: ClientId, cols: usize = 0, rows: usize = 0 },
    remove_watcher_client: struct { client_id: ClientId },
    set_followed_client: struct { client_id: ClientId },
    watcher_terminal_resize: struct { client_id: ClientId },
    clear_mouse_help_text: struct { client_id: ClientId },

    // Session switching (multi-session support)
    switch_session: struct { session_id: usize, name: []const u8 = "" },

    // Available layouts update
    update_available_layouts: TogglePayload,

    // Plugin regex highlight operations
    set_plugin_regex_highlights: struct { pane_id: PaneId, plugin_id: u32 },
    clear_plugin_highlights: struct { pane_id: PaneId, plugin_id: u32 },
    clear_all_plugin_highlights: struct { plugin_id: u32 },

    // Pane render subscriptions
    subscribe_to_pane_renders: struct {
        client_id: ClientId,
        pane_ids: []const PaneId = &.{},
        scrollback: ?u32 = null,
        ansi: bool = false,
    },
    notify_pane_closed_to_subscribers: struct { pane_id: PaneId },

    // Desktop notifications
    desktop_notification_response: struct { bytes: []const u8, client_id: ClientId },
    plugin_subscribed_to_ansi_pane_contents: struct { subscribed: bool },
    update_background_plugin_subscriptions: struct { plugin_id: u32, client_id: ClientId },
    post_message_to_plugin: struct { plugin_url: []const u8, message: []const u8 },
    broadcast_mode_update: struct { mode: []const u8 },

    // Pane-id-targeted scroll/resize variants (CLI-driven)
    scroll_up_with_pane_id: struct { pane_id: PaneId },
    scroll_down_with_pane_id: struct { pane_id: PaneId },
    scroll_to_top_with_pane_id: struct { pane_id: PaneId },
    scroll_to_bottom_with_pane_id: struct { pane_id: PaneId },
    page_scroll_up_with_pane_id: struct { pane_id: PaneId },
    page_scroll_down_with_pane_id: struct { pane_id: PaneId },
    half_page_scroll_up_with_pane_id: struct { pane_id: PaneId },
    half_page_scroll_down_with_pane_id: struct { pane_id: PaneId },
    resize_with_pane_id: struct {
        pane_id: PaneId,
        resize: utils.data.Resize = .increase,
        direction: ?utils.data.Direction = null,
    },
    move_pane_with_pane_id_cli: struct {
        pane_id: PaneId,
        direction: ?utils.data.Direction = null,
    },
    move_pane_backwards_with_pane_id: struct { pane_id: PaneId },
    clear_screen_with_pane_id: struct { pane_id: PaneId },
    toggle_fullscreen_with_pane_id: struct { pane_id: PaneId },
    toggle_pane_embed_or_floating_with_pane_id: struct { pane_id: PaneId },
    close_focus_with_pane_id: struct { pane_id: PaneId },
    rename_pane_with_pane_id: struct { pane_id: PaneId, name: []const u8 },
    undo_rename_pane_with_pane_id: struct { pane_id: PaneId },
    toggle_pane_pinned_with_pane_id: struct { pane_id: PaneId },
    focus_pane_with_pane_id: struct { pane_id: PaneId },

    // Tab-id-targeted operations (CLI-driven)
    undo_rename_tab_with_tab_id: struct { tab_id: usize },
    toggle_active_sync_tab_with_tab_id: struct { tab_id: usize },
    toggle_floating_panes_with_tab_id: struct { tab_id: usize },
    previous_swap_layout_with_tab_id: struct { tab_id: usize },
    next_swap_layout_with_tab_id: struct { tab_id: usize },
    move_tab_with_tab_id: struct {
        tab_id: usize,
        direction: utils.data.Direction = .right,
    },
};

pub const PluginRenderPayload = struct {
    plugin_id: u32,
    output: []const u8,
};

pub const PtyBytesPayload = struct { tab_id: u32, pane_id: u32, bytes: []const u8 };
pub const NewPaneScreenPayload = struct {
    pane_id: PaneId,
    tab_id: usize,
    direction: ?utils.data.Direction = null,
    /// Command to run in the new pane (e.g. from `zeg run`). Null = default shell.
    command: ?[]const u8 = null,
    /// Pane title (`zeg run --name`). Owned by the screen thread when set.
    pane_name: ?[]const u8 = null,
    /// Working directory for the new pane's process.
    cwd: ?[]const u8 = null,
    /// Close the pane when its command exits (`--close-on-exit`).
    close_on_exit: bool = false,
    /// If set, a CLI client is blocked on this pane's exit (`zeg run --block-*`).
    blocked_client_id: ?u16 = null,
    /// Unblock condition for the blocked client (null = unblock on any exit).
    unblock_condition: ?utils.data.UnblockCondition = null,
    /// For `new_stacked_pane`: stable layout role to stack on (e.g. editor).
    /// Owned by the screen thread when set.
    target_role: ?[]const u8 = null,
    /// Terminal pane that issued an edit request (from `ZEG_PANE_ID`). Used
    /// to stack beside the explorer when the target role is unavailable.
    source_pane_id: ?u32 = null,
    /// Absolute file path for `zeg edit` panes. The screen thread focuses an
    /// existing pane that already edits this file, or records it on the new
    /// pane. Owned by the screen thread when set.
    open_path: ?[]const u8 = null,
    /// Stable role to register for the new pane (e.g. `explorer`). Also
    /// exported as `ZEG_PANE_ROLE` to the pane's process; owned by the screen
    /// thread when set.
    pane_role: ?[]const u8 = null,
};
pub const EditFileScreenPayload = struct {
    file_path: []const u8,
    line_number: ?usize = null,
    cwd: ?[]const u8 = null,
    direction: ?utils.data.Direction = null,
    floating: bool = false,
    in_place: bool = false,
    close_replaced_pane: bool = false,
};
pub const ResizeScreenPayload = struct { client_id: ClientId, cols: usize, rows: usize };
pub const ResizePanePayload = struct { client_id: ClientId, resize: utils.data.Resize, direction: ?utils.data.Direction };
pub const SwitchFocusPayload = struct { client_id: ClientId };
pub const MoveFocusPayload = struct { client_id: ClientId };
pub const MovePaneScreenPayload = struct { client_id: ClientId };
pub const ClearScreenPayload = struct { client_id: ClientId };
pub const DumpScreenPayload = struct {
    path: ?[]const u8 = null,
    client_id: ClientId = 0,
    ansi: bool = false,
    /// Dump a specific pane (cross-tab). Null = active pane of active tab.
    pane_id: ?u32 = null,
    /// Include scrollback (lines above the viewport) in the dump.
    include_scrollback: bool = false,
};
pub const DumpLayoutPayload = struct { path: ?[]const u8 = null, client_id: ClientId = 0 };
pub const ScrollPayload = struct { client_id: ClientId };
pub const ScrollAtPayload = struct { position: Position, client_id: ClientId };
pub const TogglePayload = struct { client_id: ClientId };
pub const CloseFocusPayload = struct { client_id: ClientId };
pub const GoToTabPayload = struct { client_id: ClientId };
pub const GoToTabIndexPayload = struct { client_id: ClientId, tab_index: usize };
pub const CloseTabPayload = struct { client_id: ClientId };
pub const GoToTabByIdPayload = struct { client_id: ClientId, tab_id: usize };
pub const GoToTabByNamePayload = struct { client_id: ClientId, name: []const u8, create: bool };
pub const NewTabScreenPayload = struct {
    client_id: ClientId,
    tab_name: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    /// KDL layout to apply to the new tab (null = single default pane).
    layout_kdl: ?[]const u8 = null,
    /// Command to run in the new tab's first pane (`new-tab -- <CMD>`).
    command: ?[]const u8 = null,
    /// Close that pane when its command exits.
    close_on_exit: bool = false,
    /// CLI client to unblock when the first pane exits (`--block-until-*`).
    blocked_client_id: ?u16 = null,
    unblock_condition: ?utils.data.UnblockCondition = null,
};
pub const MoveTabScreenPayload = struct { client_id: ClientId, direction: utils.data.Direction };
pub const SwitchModePayload = struct { client_id: ClientId, mode: utils.data.InputMode };
pub const WritePayload = struct { client_id: ClientId, bytes: []const u8, key: ?utils.data.KeyWithModifier = null, free_after_use: bool = false };
pub const WriteCharsPayload = struct { client_id: ClientId, chars: []const u8, free_after_use: bool = false };
pub const PastePayload = struct {
    client_id: ClientId,
    chars: []const u8,
    /// Paste into a specific pane (cross-tab). Null = active pane.
    pane_id: ?u32 = null,
    /// The route thread handed us ownership of `chars`.
    free_after_use: bool = false,
};
pub const SearchPayload = struct { client_id: ClientId, direction: utils.data.Direction };
pub const SearchInputPayload = struct { client_id: ClientId, input: []const u8 };
pub const SearchToggleOptionPayload = struct { client_id: ClientId, option: SearchToggleOption };
pub const SearchToggleOption = enum(u8) { case_sensitivity, whole_word, regex };
pub const WriteCharacterPayload = struct { client_id: ClientId, bytes: []const u8, key: ?utils.data.KeyWithModifier = null };
pub const TabNameInputPayload = struct { client_id: ClientId, input: []const u8 };
pub const PaneNameInputPayload = struct { client_id: ClientId, input: []const u8 };
pub const FocusPayload = struct { client_id: ClientId };

pub const MouseEventPayload = struct {
    client_id: ClientId,
    event_kind: []const u8,
    x: usize,
    y: usize,
    left: bool = false,
    right: bool = false,
    middle: bool = false,
    wheel_up: bool = false,
    wheel_down: bool = false,
};

/// Which edge(s) of a pane frame border are being dragged for mouse resize.
pub const PaneEdge = enum {
    top,
    bottom,
    left,
    right,
    top_left,
    top_right,
    bottom_left,
    bottom_right,
};

/// State tracked during a mouse-driven pane resize drag.
pub const PaneResizeState = struct {
    pane_id: u32,
    edge: PaneEdge,
    start_x: usize,
    start_y: usize,
};

/// State tracked during a floating pane resize or move drag.
pub const FloatingPaneDrag = struct {
    pane_id: u32,
    mode: enum { resize, move },
    edge: PaneEdge, // meaningful for resize; unused for move
    start_x: usize,
    start_y: usize,
};

pub const SetThemePayload = struct {
    client_id: ClientId,
    theme: enum { dark, light, toggle },
};

pub const SetPaneColorPayload = struct {
    client_id: ClientId,
    pane_id: u32,
    fg: ?[]const u8,
    bg: ?[]const u8,
};

const TabManager = @import("tab/tab_manager.zig").TabManager;
const LayoutApplier = @import("tab/layout_applier.zig").LayoutApplier;
const TerminalPane = @import("panes/terminal_pane.zig").TerminalPane;
const grid_mod = @import("panes/grid.zig");
const TerminalCharacter = @import("panes/terminal_character.zig").TerminalCharacter;
const AnsiCode = @import("panes/terminal_character.zig").AnsiCode;
const Selection = @import("panes/selection.zig").Selection;
const link_detector = @import("panes/link_detector.zig");
const Output = @import("output/mod.zig").Output;
const serializeStyles = @import("output/mod.zig").serializeStyles;
const TiledPaneGrid = @import("panes/tiled_panes/mod.zig").TiledPaneGrid;
const tiled_panes_mod = @import("panes/tiled_panes/mod.zig");
const PluginPane = @import("panes/plugin_pane.zig").PluginPane;
const Pane = @import("panes/pane.zig").Pane;
const ui_components = @import("ui/components/mod.zig");
const PaneFrame = ui_components.PaneFrame;
const TabBar = @import("ui/components/mod.zig").TabBar;
const StatusBar = @import("ui/components/mod.zig").StatusBar;
const Tab = @import("tab/tab_manager.zig").Tab;
const MAX_PANES_PER_TAB = @import("tab/tab_manager.zig").MAX_PANES_PER_TAB;
const MAX_FLOATING_PANES_PER_TAB = @import("tab/tab_manager.zig").MAX_FLOATING_PANES_PER_TAB;
const MAX_TABS = @import("tab/tab_manager.zig").MAX_TABS;

/// Result of findPaneAtScreenPos — identifies the pane at a screen position
/// and the content-local coordinates within that pane's text area.
pub const PaneAtScreenPos = struct {
    rect: TiledPaneGrid.PaneRect,
    has_frame: bool,
    content_x: usize,
    content_y: usize,
    /// True when the screen position falls on the frame border (not in
    /// content). Used so callers can distinguish "on the first content
    /// row" (content_y == 0, on_frame == false) from "on the top frame
    /// border" (content_y == 0, on_frame == true).
    on_frame: bool = false,
};

/// A detected link under the mouse, in combined-buffer coordinates.
const LinkHit = struct {
    pane_id: u32,
    /// Combined-buffer row index of the logical line's first physical row.
    line_start_row: usize,
    /// Link cell range in the concatenated logical-line cells.
    span: link_detector.Span,
};

/// Physical rows of one logical line (a soft-wrapped terminal line), clipped to
/// the pane's column count.
const LogicalLineRows = struct {
    allocator: std.mem.Allocator,
    start_row: usize,
    parts: [][]const TerminalCharacter,
    /// Offset of the queried row in concatenated logical-line cells.
    row_offset: usize,
    /// Cell count of the queried row in the logical line.
    row_len: usize,

    fn deinit(self: *LogicalLineRows) void {
        self.allocator.free(self.parts);
    }
};

/// True when `row_idx` is part of a logical line split over multiple physical
/// rows by soft wrapping. Hard newlines start a canonical row and are not
/// joined, so unrelated lines can never merge into one URL.
fn logicalLineIsWrapped(tp: *const TerminalPane, row_idx: usize) bool {
    const total_rows = tp.grid.lines_above.items.len + tp.grid.viewport.items.len;
    if (row_idx >= total_rows) return false;
    const row = tp.grid.rowAtCombined(row_idx) orelse return false;
    if (!row.is_canonical) return true;
    if (row_idx + 1 < total_rows) {
        if (tp.grid.rowAtCombined(row_idx + 1)) |next| return !next.is_canonical;
    }
    return false;
}

/// Collect every physical row of the soft-wrapped logical line containing
/// combined row `row_idx`, plus the offset of `row_idx` within it.
fn collectLogicalLine(
    allocator: std.mem.Allocator,
    tp: *const TerminalPane,
    row_idx: usize,
) !LogicalLineRows {
    const total_rows = tp.grid.lines_above.items.len + tp.grid.viewport.items.len;
    if (row_idx >= total_rows) return error.RowOutOfRange;

    var start = row_idx;
    while (start > 0) {
        const cur = tp.grid.rowAtCombined(start) orelse break;
        if (cur.is_canonical) break;
        start -= 1;
    }

    var end = row_idx;
    while (end + 1 < total_rows) {
        const next = tp.grid.rowAtCombined(end + 1) orelse break;
        if (next.is_canonical) break;
        end += 1;
    }

    const parts = try allocator.alloc([]const TerminalCharacter, end - start + 1);
    errdefer allocator.free(parts);

    var running: usize = 0;
    var row_offset: usize = 0;
    var row_len: usize = 0;
    var i = start;
    while (i <= end) : (i += 1) {
        const row = tp.grid.rowAtCombined(i) orelse return error.RowOutOfRange;
        const cells = row.chars.items[0..@min(row.chars.items.len, tp.grid.cols)];
        if (i == row_idx) {
            row_offset = running;
            row_len = cells.len;
        }
        parts[i - start] = cells;
        running += cells.len;
    }

    return .{
        .allocator = allocator,
        .start_row = start,
        .parts = parts,
        .row_offset = row_offset,
        .row_len = row_len,
    };
}

/// Copy the full text of a clicked link, joining every wrapped row of its
/// logical line. Caller owns the result.
fn linkTextForHit(allocator: std.mem.Allocator, tp: *const TerminalPane, hit: LinkHit) ![]u8 {
    var line_rows = try collectLogicalLine(allocator, tp, hit.line_start_row);
    defer line_rows.deinit();
    var line = link_detector.Line.init(line_rows.parts);
    return link_detector.spanTextLine(allocator, &line, hit.span);
}

/// True when this server runs in an SSH session and the user has not supplied
/// a custom opener. Linux/macOS `xdg-open`/`open` would target the server, not
/// the machine the user is typing on, so the click handler copies the URL to
/// the client's clipboard instead.
fn isSshWithoutUrlCommand() bool {
    const ssh = std.c.getenv("SSH_CONNECTION") != null or
        std.c.getenv("SSH_TTY") != null or
        std.c.getenv("SSH_CLIENT") != null;
    if (!ssh) return false;
    const cmd = std.c.getenv("ZEG_OPEN_URL_COMMAND") orelse return true;
    return std.mem.span(cmd).len == 0;
}

/// Find the HTTP(S)/mailto/email link at the mouse position inside a terminal
/// pane. Frame borders and panes that negotiated mouse reporting are ignored:
/// an application that owns the mouse should receive the click instead.
fn linkHitForPane(tp: *TerminalPane, info: PaneAtScreenPos) ?LinkHit {
    if (info.on_frame or tp.mouse_reporting) return null;
    const avail_rows = if (info.has_frame and info.rect.rows > 2) info.rect.rows - 2 else info.rect.rows;
    const total_rows = tp.grid.lines_above.items.len + tp.grid.viewport.items.len;
    if (total_rows == 0) return null;
    const scroll = tp.scroll_offset;
    const start_at = if (total_rows > avail_rows) (total_rows - avail_rows) -| scroll else 0;
    const combined_y = start_at +| info.content_y;
    const clamped_y = @min(combined_y, total_rows -| 1);
    const clamped_x = @min(info.content_x, tp.grid.cols -| 1);
    const row = tp.grid.rowAtCombined(clamped_y) orelse return null;
    const cells = row.chars.items[0..@min(row.chars.items.len, tp.grid.cols)];

    if (!logicalLineIsWrapped(tp, clamped_y)) {
        const span = link_detector.scanAt(cells, clamped_x) orelse return null;
        return .{ .pane_id = tp.id, .line_start_row = clamped_y, .span = span };
    }

    var line_rows = collectLogicalLine(tp.allocator, tp, clamped_y) catch return null;
    defer line_rows.deinit();
    if (clamped_x >= line_rows.row_len) return null;
    var line = link_detector.Line.init(line_rows.parts);
    const span = link_detector.scanAtLine(&line, line_rows.row_offset + clamped_x) orelse return null;
    return .{ .pane_id = tp.id, .line_start_row = line_rows.start_row, .span = span };
}

/// Copy a link with a terminal style overlay. Returns null when the row has no
/// links, so the caller can render the grid slice directly without allocating.
fn linkStyledRow(
    allocator: std.mem.Allocator,
    tp: *const TerminalPane,
    row: usize,
    chars: []const TerminalCharacter,
    hovered: ?LinkHit,
) !?[]TerminalCharacter {
    var spans_buf: [link_detector.max_spans_per_row]link_detector.Span = undefined;
    var line_start_row = row;
    var row_offset: usize = 0;
    var row_len = chars.len;
    var spans: []const link_detector.Span = undefined;

    if (logicalLineIsWrapped(tp, row)) {
        var line_rows = try collectLogicalLine(allocator, tp, row);
        defer line_rows.deinit();
        line_start_row = line_rows.start_row;
        row_offset = line_rows.row_offset;
        row_len = @min(chars.len, line_rows.row_len);
        if (row_len == 0) return null;
        var line = link_detector.Line.init(line_rows.parts);
        spans = link_detector.scanLine(&line, &spans_buf);
    } else {
        spans = link_detector.scan(chars, &spans_buf);
    }
    if (spans.len == 0) return null;

    const row_end = row_offset + row_len;
    var modified: ?[]TerminalCharacter = null;
    errdefer if (modified) |m| allocator.free(m);

    for (spans) |span| {
        if (span.end <= row_offset or span.start >= row_end) continue;
        const local_start = @max(span.start, row_offset) - row_offset;
        const local_end = @min(span.end, row_end) - row_offset;
        if (local_start >= local_end or local_start >= chars.len) continue;
        const end = @min(local_end, chars.len);
        if (local_start >= end) continue;
        if (modified == null) modified = try allocator.dupe(TerminalCharacter, chars);
        const is_hovered = if (hovered) |h|
            h.pane_id == tp.id and h.line_start_row == line_start_row and
                h.span.start == span.start and h.span.end == span.end
        else
            false;
        for (modified.?[local_start..end]) |*ch| {
            ch.styles.underline = AnsiCode{ .on = {} };
            ch.styles.foreground = AnsiCode{ .named_color = .bright_cyan };
            if (is_hovered) {
                ch.styles.reverse = AnsiCode{ .on = {} };
                ch.styles.bold = AnsiCode{ .on = {} };
            }
        }
    }
    return modified;
}

/// Find a pane at the given 0-based terminal screen coordinates.
/// Checks floating panes first (higher z-order, overlaid on top),
/// then tiled panes (lower z-order). Returns null if no pane exists.
fn findPaneAtScreenPos(tab: *Tab, x: usize, y: usize, pane_y_offset: usize) ?PaneAtScreenPos {
    // Check floating panes first (higher z-order, rendered on top of tiled
    // grid). Iterate in reverse draw order: panes are appended and drawn
    // front-to-back, so the LAST pane is the topmost one and must win the
    // hit test when several overlap.
    var fi = tab.floating_grid.panes.items.len;
    const fullscreen_float = tab.floating_grid.visibleFullscreenIndex();
    while (fi > 0) {
        fi -= 1;
        if (fullscreen_float) |fsi| {
            if (fi != fsi) continue;
        }
        const fp = &tab.floating_grid.panes.items[fi];
        if (!fp.visible) continue;
        const pane_top = fp.y + pane_y_offset;
        const pane_bottom = pane_top + fp.rows;
        if (y < pane_top or y >= pane_bottom) continue;
        const pane_left = fp.x;
        const pane_right = pane_left + fp.cols;
        if (x < pane_left or x >= pane_right) continue;

        const has_frame = true;
        const fx: usize = 1;
        const fy: usize = 1;
        const content_cols = if (fp.cols > 2) fp.cols - 2 else 1;
        const content_rows = if (fp.rows > 2) fp.rows - 2 else 1;

        const on_frame = has_frame and (x < pane_left + fx or
            x >= pane_left + fx + content_cols or
            y < pane_top + fy or
            y >= pane_top + fy + content_rows);

        const content_x = if (x >= pane_left + fx)
            @min(x - (pane_left + fx), content_cols -| 1)
        else
            0;
        const content_y = if (y >= pane_top + fy)
            @min(y - (pane_top + fy), content_rows -| 1)
        else
            0;

        return .{
            .rect = .{
                .pane = Pane{ .terminal = &fp.pane },
                .x = fp.x,
                .y = fp.y,
                .cols = fp.cols,
                .rows = fp.rows,
                .borderless = false,
            },
            .has_frame = true,
            .content_x = content_x,
            .content_y = content_y,
            .on_frame = on_frame,
        };
    }

    // Check tiled panes (lower z-order)
    var rects: [MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
    const rect_count = tab.tiled_grid.collectPaneRects(&rects);

    for (rects[0..rect_count]) |rect| {
        const pane_top = rect.y + pane_y_offset;
        const pane_bottom = pane_top + rect.rows;
        if (y < pane_top or y >= pane_bottom) continue;

        const pane_left = rect.x;
        const pane_right = pane_left + rect.cols;
        if (x < pane_left or x >= pane_right) continue;

        const has_frame = tab.tiled_grid.framesVisible() and !rect.borderless;
        const fx: usize = if (has_frame) 1 else 0;
        const fy: usize = if (has_frame) 1 else 0;
        const content_cols = if (has_frame and rect.cols > 2) rect.cols - 2 else rect.cols;
        const content_rows = if (has_frame and rect.rows > 2) rect.rows - 2 else rect.rows;

        const on_frame = has_frame and (x < pane_left + fx or
            x >= pane_left + fx + content_cols or
            y < pane_top + fy or
            y >= pane_top + fy + content_rows);

        const content_x = if (x >= pane_left + fx)
            @min(x - (pane_left + fx), content_cols -| 1)
        else
            0;
        const content_y = if (y >= pane_top + fy)
            @min(y - (pane_top + fy), content_rows -| 1)
        else
            0;

        return .{ .rect = rect, .has_frame = has_frame, .content_x = content_x, .content_y = content_y, .on_frame = on_frame };
    }

    return null;
}

/// Encode a mouse event as the byte sequence the application expects, using
/// 0-based pane-content-relative coordinates `cx`/`cy`.
///
/// `tracking` selects which events are forwarded (1000 normal, 1002 button
/// motion, 1003 any motion) and `mode` the wire encoding (1006 SGR, 1005
/// UTF-8, else legacy X10). Returns null when the mode does not subscribe to
/// this event. Mirrors zeg's `Grid::mouse_event_signal`.
fn encodeMouseEvent(
    allocator: std.mem.Allocator,
    tracking: grid_mod.MouseTracking,
    mode: grid_mod.MouseMode,
    m: MouseEventPayload,
    cx: usize,
    cy: usize,
) ?[]u8 {
    const is_motion = std.mem.eql(u8, m.event_kind, "motion");
    const is_release = std.mem.eql(u8, m.event_kind, "release") or
        std.mem.eql(u8, m.event_kind, "release_left") or
        std.mem.eql(u8, m.event_kind, "release_right") or
        std.mem.eql(u8, m.event_kind, "release_middle");
    const emit = switch (tracking) {
        .off => false,
        .any_event => true,
        .normal, .button_event => if (is_motion)
            (tracking == .button_event and (m.left or m.right or m.middle or m.wheel_up or m.wheel_down))
        else
            true,
    };
    if (!emit) return null;

    const col: usize = cx + 1;
    const row: usize = cy + 1;

    if (mode == .sgr) {
        var value: u8 = 3; // no buttons down
        // Wheel must win over the button flags: some producers set both, and a
        // scroll forwarded as a click would be useless.
        if (m.wheel_up) value = 64 else if (m.wheel_down) value = 65 else if (m.left) value = 0 else if (m.middle) value = 1 else if (m.right) value = 2;
        if (is_motion) value +%= 32;
        const suffix: u8 = if (is_release) 'm' else 'M';
        return std.fmt.allocPrint(allocator, "\x1b[<{d};{d};{d}{c}", .{ value, col, row, suffix }) catch null;
    }

    // Legacy X10 / UTF-8 encoding: ESC [ M <cb> <cx> <cy>.
    var value: u8 = 35; // no buttons down
    if (is_release) {
        value = 35;
    } else if (m.wheel_up) value = 68 else if (m.wheel_down) value = 69 else if (m.left) value = 32 else if (m.middle) value = 33 else if (m.right) value = 34;
    if (is_motion) value +%= 32;
    if (mode == .utf8) {
        const cpos: usize = col + 32;
        const rpos: usize = row + 32;
        const c1: u8 = @intCast(0xC0 + cpos / 64);
        const c2: u8 = @intCast(0x80 + (cpos & 63));
        const r1: u8 = @intCast(0xC0 + rpos / 64);
        const r2: u8 = @intCast(0x80 + (rpos & 63));
        return std.fmt.allocPrint(allocator, "\x1b[M{c}{c}{c}{c}{c}", .{ value, c1, c2, r1, r2 }) catch null;
    }
    const cb: u8 = value;
    const cxx: u8 = @intCast(@min(col + 32, 255));
    const cyy: u8 = @intCast(@min(row + 32, 255));
    return std.fmt.allocPrint(allocator, "\x1b[M{c}{c}{c}", .{ cb, cxx, cyy }) catch null;
}

/// Determine which pane frame edge the mouse position is on.
/// Returns null if the position is not exactly on a frame border.
fn mapMouseToPaneEdge(
    x: usize,
    y: usize,
    pane_top: usize,
    pane_left: usize,
    pane_cols: usize,
    pane_rows: usize,
) ?PaneEdge {
    const pane_right = pane_left +| pane_cols -| 1;
    const pane_bottom = pane_top +| pane_rows -| 1;

    const on_left = x == pane_left;
    const on_right = x == pane_right;
    const on_top = y == pane_top;
    const on_bottom = y == pane_bottom;

    if (on_left and on_top) return .top_left;
    if (on_right and on_top) return .top_right;
    if (on_left and on_bottom) return .bottom_left;
    if (on_right and on_bottom) return .bottom_right;
    if (on_top) return .top;
    if (on_bottom) return .bottom;
    if (on_left) return .left;
    if (on_right) return .right;

    return null;
}

/// Screen thread — manages tabs, panes, and rendering.
/// Parse a boolean option value (`true/false/1/0/yes/no/on/off`).
fn parseOptionBool(value: []const u8) ?bool {
    if (std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "1") or
        std.mem.eql(u8, value, "yes") or std.mem.eql(u8, value, "on")) return true;
    if (std.mem.eql(u8, value, "false") or std.mem.eql(u8, value, "0") or
        std.mem.eql(u8, value, "no") or std.mem.eql(u8, value, "off")) return false;
    return null;
}

pub const ScreenThread = struct {
    allocator: std.mem.Allocator,
    bus: Bus(ScreenInstruction),
    running: bool,
    tab_manager: TabManager,
    mode: utils.data.InputMode,
    clients: std.AutoHashMap(ClientId, ClientState),
    next_client_id: u16,
    next_plugin_id: u32,
    plugin_output_cache: std.AutoHashMap(u32, []const u8),
    plugin_pane_map: std.AutoHashMap(u32, *PluginPane),
    rows: usize = 24,
    cols: usize = 80,
    pixel_rows: usize = 0,
    pixel_cols: usize = 0,
    host_theme: ?[]const u8 = null,
    /// Terminal foreground color (#RRGGBB) from OSC 10 query.
    host_fg_color: ?[]const u8 = null,
    /// Terminal background color (#RRGGBB) from OSC 11 query.
    host_bg_color: ?[]const u8 = null,
    /// Full UI styling of the theme selected in the config file (zeg theme
    /// format). Drives pane frame border colors.
    theme: ?utils.data.Styling = null,
    /// Dark/light variants from `theme_dark` / `theme_light`; selected based on
    /// the host terminal's background.
    theme_dark: ?utils.data.Styling = null,
    theme_light: ?utils.data.Styling = null,
    /// Chrome palette used by the server-rendered tab bar and status bar.
    /// Set from the `Ctrl+y` picker (or a matching config theme).
    ui_palette: ui_components.themes.Palette = ui_components.themes.DEFAULT_PALETTE,
    /// Index of the active built-in theme in `themes.builtin`, or null when
    /// the active theme came from the user's config.
    ui_theme_index: ?usize = null,

    // Infrastructure state for stub implementations
    pane_frame_colors: std.AutoHashMap(u32, FrameColorOverride),
    pane_groups: std.AutoHashMap(u32, PaneGroup),
    stacked_panes: std.AutoHashMap(u32, std.ArrayList(u32)),
    next_group_id: u32,
    watcher_clients: std.AutoHashMap(ClientId, void),
    followed_client: ?ClientId,
    plugin_key_intercepts: std.AutoHashMap(u32, u16),
    pane_regex_highlights: std.AutoHashMap(u32, []const u8),
    /// CLI clients subscribed to pane render updates (`zeg subscribe`).
    render_subscribers: std.AutoHashMap(ClientId, RenderSubscription),
    /// CLI clients blocked on a pane's exit (`zeg run --block-until-*`).
    blocked_clients: std.AutoHashMap(u32, BlockedClient),
    suppressed_panes: std.AutoHashMap(u32, SuppressedPaneInfo),
    desktop_notification_callbacks: std.AutoHashMap(u32, void),
    pinned_panes: std.AutoHashMap(u32, void),
    pane_colors: std.AutoHashMap(u32, PaneColorOverride),
    ansi_content_subscribers: bool,
    mouse_selection_support: std.AutoHashMap(u32, void),
    plugin_loading_stages: std.AutoHashMap(u32, u32),
    background_plugin_subscriptions: std.AutoHashMap(u32, ClientId),
    /// Last plugin that called `register_link_plugin` (the link plugin).
    link_plugin_id: ?u32 = null,
    pending_layout_override: ?[]u8,
    /// Whether the left mouse button is currently held (for drag selection).
    mouse_left_held: bool = false,
    /// Whether mouse reporting is enabled on the clients' host terminals
    /// (`mouse_mode` config / `ToggleMouseMode`).
    mouse_mode_active: bool = true,

    /// Sticky Ctrl/Alt armed from the web status bar. Display-only; the
    /// browser applies them to the next key message and clears them.
    web_sticky_ctrl: bool = false,
    web_sticky_alt: bool = false,
    web_sticky_shift: bool = false,
    /// `copy_command` from the config: pipe selected text to this command.
    /// Owned by the screen thread.
    copy_command: ?[]u8 = null,
    /// `copy_on_select` (default true): copy a mouse selection on release.
    copy_on_select: bool = true,
    /// `copy_clipboard "primary"` — forward the selection as the primary
    /// selection instead of the system clipboard (x11/wayland).
    copy_clipboard_primary: bool = false,
    /// Tab spans of the stacked frames drawn in the last render, so a click on
    /// a tab can focus that pane.
    stack_tabs: ui_components.StackTabSink = .{},
    /// `exited_sessions_limit` — how many EXITED sessions to keep on disk for
    /// resurrection (0-99, default 10).
    exited_sessions_limit: usize = utils.sessions.DEFAULT_EXITED_SESSIONS_LIMIT,
    /// Transient status-bar message shown after a copy (e.g. "Text piped to
    /// external command"), valid until `copy_hint_until_ms`.
    copy_hint: ?[]const u8 = null,
    copy_hint_until_ms: i64 = 0,
    /// Transient status-bar message for non-copy notices (e.g. "pane limit
    /// reached"), valid until `status_hint_until_ms`. Unlike `copy_hint`, it
    /// takes priority over the mode's key hints so it is visible in Pane mode.
    status_hint: ?[]const u8 = null,
    status_hint_until_ms: i64 = 0,
    /// Secondary-menu title flash after an unbound key: two fast on/off
    /// cycles from `menu_flash_start_ms` until `menu_title_flash_until_ms`.
    /// The hint timer wakes the screen at every phase boundary.
    menu_flash_start_ms: i64 = 0,
    menu_title_flash_until_ms: i64 = 0,
    /// After a click on the ` CTRL + ` prefix the left mode menu stays
    /// expanded (full names, right side yielding) until this monotonic
    /// deadline.
    status_main_expanded_until_ms: i64 = 0,
    /// After a click on the collapsed `ALT +` token the right-side hints stay
    /// expanded until this monotonic deadline. The two expansions are mutually
    /// exclusive (the hint timer wakes the screen at the deadline).
    status_alt_expanded_until_ms: i64 = 0,
    /// Clickable spans recorded by the most recent status-bar render. Used by
    /// the mouse handler to turn bottom-line clicks into key chords.
    status_menu_layout: ui_components.MenuLayout = .{},
    /// Fingerprint of the last status-bar inputs that were rendered. While
    /// unchanged, the bar and its clickable layout are left untouched.
    status_cache_hash: u64 = 0,
    status_cache_valid: bool = false,
    /// Rate-limit counter for auto-scroll during mouse drag at pane edges.
    mouse_scroll_cooldown: u8 = 0,
    /// Throttle counter for hover re-render — decrements on each motion
    /// event; triggers `renderToBus()` when it reaches zero.
    mouse_hover_cooldown: u8 = 0,
    /// Double-click detection for word selection: a second left press on the
    /// same pane/cell within this window selects the whole word.
    mouse_click_count: u8 = 0,
    mouse_last_click_ms: i64 = 0,
    mouse_last_click_x: usize = 0,
    mouse_last_click_y: usize = 0,
    mouse_last_click_pane_id: u32 = 0,
    /// True while a double-click word selection is active; drag motion must not
    /// replace it with a character range.
    mouse_word_select: bool = false,
    /// Position where the mouse was pressed (combined buffer coords),
    /// used to defer selection creation until the first drag motion.
    mouse_press_x: usize = 0,
    mouse_press_y: usize = 0,
    /// Current mouse screen position (0-based), updated on every mouse event.
    /// Used for hover detection during pane frame rendering and tab bar clicks.
    mouse_screen_x: usize = 0,
    mouse_screen_y: usize = 0,
    /// Whether `mouse_screen_x/y` reflect a real event (the initial 0,0 is not
    /// a hover position and must not highlight a link on the first frame).
    mouse_has_position: bool = false,
    /// Flash countdown for tab bar (0 = off, >0 = odd frames show inverse).
    /// Managed by the break_pane handler's blocking animation loop.
    tab_flash_count: u8 = 0,
    /// Timestamp (milliseconds) of the last mouse motion event.
    /// Border hover color is shown only within 1 second of the last movement.
    mouse_last_move_ms: i64 = 0,

    /// Pane where the press originated — motion events on
    /// other panes are ignored during a drag.
    mouse_press_pane_id: u32 = 0,
    /// Set when a left/right press cycled a stacked pane's title bar.
    /// The matching release is swallowed so it doesn't repaint the whole
    /// frame a second time (seen as a title/index flicker).
    stack_title_click_active: bool = false,
    /// Scroll offset saved on press, restored on release so the pane
    /// returns to its original position after drag auto-scroll.
    mouse_press_scroll_offset: usize = 0,
    /// Active pane resize operation via mouse drag.
    /// Some while dragging a pane frame border; None otherwise.
    mouse_resize_state: ?PaneResizeState = null,
    floating_drag_state: ?FloatingPaneDrag = null,
    /// Set to true by handlers that create/show floating panes (e.g. w/e keys)
    /// so that the subsequent SwitchToMode "Normal" does not hide them.
    suppress_floating_hide: bool = false,
    /// Current session name, used for save/load on switch_session.
    session_name: ?[]const u8 = null,
    /// Cosmetic session title (display name), rendered as `name: title`.
    /// Never used for addressing; the socket/id is always `session_name`.
    session_title: ?[]const u8 = null,
    /// Screen-thread start time (epoch seconds). Used to tell a pre-existing
    /// `session.json` (written before this server started) from one this
    /// process wrote after a detach: the former is restored on a same-name
    /// `switch_session`, the latter is not.
    start_time: i64 = 0,
    /// True once this screen has handled a `switch_session` (i.e. decided
    /// whether to restore or keep its panes). Guards against re-restoring and
    /// wiping running panes on a later same-name `switch_session`.
    session_settled: bool = false,
    /// Index into session_names pool for picking the next auto-generated name.
    session_name_index: usize = 0,
    /// Accumulated text for inline rename (tab/pane name editing).
    /// Built up character-by-character as the user types in rename_tab/rename_pane mode.
    rename_input: std.ArrayList(u8),
    /// True while the rename-style prompt is the PANE menu's `e` export prompt
    /// ("Export to: <file>") instead of a pane rename. Reuses `rename_input`.
    export_pending: bool = false,
    /// Session launch directory (`default_cwd` from the config, or the cwd
    /// `zeg` was started in). Relative export paths fall back to it when the
    /// pane's own cwd is unknown. Owned by the screen thread.
    default_cwd: ?[]u8 = null,
    /// Backing storage for dynamically built status hints (e.g. the export
    /// path). `status_hint` may point into this buffer.
    status_hint_buf: [4608]u8 = undefined,
    /// The screen only renders on events, so a helper thread wakes it when a
    /// transient status/copy hint expires. Joined before `run()` returns.
    hint_timer: ?std.Thread = null,
    hint_timer_stop: std.atomic.Value(bool) = .init(false),
    hint_deadline_ms: std.atomic.Value(i64) = .init(0),
    /// Accumulated text for search query input in enter_search mode.
    search_buffer: std.ArrayList(u8),
    /// In-memory clipboard: the last text copied by zeg (mouse selection,
    /// copy-mode yank) or handed over by a pane application via OSC 52.
    /// `Ctrl+v` pastes it into the focused pane (see `pasteFromClipboard`),
    /// so a copy keeps working even when the host terminal drops OSC 52.
    clipboard_buffer: std.ArrayList(u8),
    /// Saved pane title to restore when exiting search mode.
    saved_pane_title: ?[]const u8 = null,
    /// Set to true when the last pane exits and all clients disconnect.
    /// On the next client reconnect (terminal_resize), the screen will
    /// lazily spawn a new PTY shell for the active pane.
    needs_pty_spawn: bool = false,
    /// KDL layout for the initial tab (new sessions started with
    /// `-l/--layout`). Applied in run(); owned.
    initial_layout: ?[]const u8 = null,
    /// Panes created by `initial_layout` whose PTY must be spawned on the
    /// first client resize (so shells start at the real terminal size).
    pending_layout_spawns: std.ArrayList(PendingPaneSpawn) = .empty,
    /// Set by tab-switch handlers to request a full-screen clear before the
    /// next render. Prevents ghost content from the previous tab from
    /// persisting between the old tab's last render and the new tab's first.
    clear_screen_on_next_render: bool = false,
    /// True while the event loop is draining a burst of already-queued
    /// instructions. PTY output is parsed immediately but rendered once at the
    /// end of the burst, so a full-screen app that writes many small chunks per
    /// frame does not trigger one full-screen repaint (and JSON frame) per read.
    batch_mode: bool = false,
    batch_pending_render: bool = false,
    /// Last bytes written for the two chrome rows (tab bar at row 1, status bar
    /// at the last row), plus the geometry they were rendered for.
    ///
    /// Pane content changes on nearly every frame while a full-screen app
    /// streams (pi's thinking output, vim redraws) but the chrome usually does
    /// not. Re-emitting `CUP` + `EL` + the whole bar per frame makes those rows
    /// visibly clear and repaint on terminals that do not implement
    /// synchronized output (DECSET 2026) — read as a flickering status bar
    /// while pi streams. Identical rows are skipped entirely: a row that is
    /// never written cannot flicker.
    chrome_cache: ChromeCache = .{},
    /// Persistent VTE render buffer. Its capacity is retained across frames so
    /// a full-screen app streaming frames does not re-grow (and re-free) a
    /// fresh buffer on every render. Cleared at the start of each render.
    render_output: Output = undefined,
    /// Shared screen size (`cols`/`rows`) of the last frame. Only used to
    /// decide whether the rows below a shrunken shared screen still need
    /// erasing.
    last_frame_cols: usize = 0,
    last_frame_rows: usize = 0,
    /// Whether the host terminal's cursor was shown by the previous frame.
    /// Kept for state introspection; frames hide the cursor at their start and
    /// re-show it only when the focused pane's cursor is actually visible.
    cursor_shown: bool = false,
    /// Whether cursor blinking (`CSI ?12h`) has been configured once for this
    /// session. Toggling visibility per frame must not re-send `?12h`, or the
    /// terminal resets the blink phase on every frame.
    cursor_blink_enabled: bool = false,

    /// Per-row cache for pane content rows (key = pane id + display row,
    /// value = the exact bytes emitted for that row, including its CUP/style
    /// sequence). Unchanged rows are skipped so streaming in one pane no
    /// longer repaints the other panes, and scrolling only sends the rows whose
    /// content actually changed. Cleared whenever geometry, client count, tab
    /// layout, fullscreen or floating-pane visibility changes; also cleared on
    /// every client resize so a dropped frame cannot leave a stale row on one
    /// client.
    pane_row_cache: std.AutoHashMap(u64, []u8) = undefined,
    pane_row_cache_fingerprint: u64 = 0,
    pane_row_cache_valid: bool = false,
    /// Cached chrome rows, so an unchanged tab/status bar is not rewritten.
    const ChromeCache = struct {
        tab_bar: std.ArrayList(u8) = .empty,
        status_bar: std.ArrayList(u8) = .empty,
        /// Geometry the cached rows were rendered for; a resize must repaint.
        cols: usize = 0,
        rows: usize = 0,
        /// Attached-client count when the cache was filled: a client that
        /// joins at an unchanged geometry has a blank screen of its own.
        clients: usize = 0,
        /// False until a frame has been delivered at least once.
        valid: bool = false,

        fn deinit(self: *ChromeCache, allocator: std.mem.Allocator) void {
            self.tab_bar.deinit(allocator);
            self.status_bar.deinit(allocator);
        }
    };

    const ClientState = struct {
        cols: usize = 80,
        rows: usize = 24,
        /// Set from `.add_client`; enables the status bar's sticky CTRL/ALT
        /// toggles that mobile web clients need.
        is_web: bool = false,
    };

    /// A pane created from the initial layout whose PTY is not spawned yet.
    const PendingPaneSpawn = struct {
        pane_id: u32,
        command: ?[]const u8 = null,
        cwd: ?[]const u8 = null,
        role: ?[]const u8 = null,
    };

    /// Milliseconds from `CLOCK_MONOTONIC` — the clock for every in-process
    /// timing decision (hint expiry, mouse hover, debounce). Never use
    /// `CLOCK_REALTIME` for those: WSL2 resyncs the wall clock after suspend,
    /// which would make hints expire instantly or never (see
    /// docs/windows-wsl.md).
    fn monotonicMs() i64 {
        var ts: extern struct { tv_sec: i64, tv_nsec: i64 } = undefined;
        _ = std.c.clock_gettime(.MONOTONIC, @ptrCast(&ts));
        return ts.tv_sec * 1000 + @divTrunc(ts.tv_nsec, 1000000);
    }

    /// Parse #RRGGBB hex string into (R, G, B).
    fn hexToRgb(hex: []const u8) ?[3]u8 {
        if (hex.len < 7 or hex[0] != '#') return null;
        const r = std.fmt.parseInt(u8, hex[1..3], 16) catch return null;
        const g = std.fmt.parseInt(u8, hex[3..5], 16) catch return null;
        const b = std.fmt.parseInt(u8, hex[5..7], 16) catch return null;
        return .{ r, g, b };
    }

    /// Convert a theme palette color to an ANSI 256 index.
    fn paletteColorToAnsi(color: utils.data.PaletteColor) u8 {
        return switch (color) {
            .eight_bit => |idx| idx,
            .rgb => |c| rgbToAnsi256(c.r, c.g, c.b),
        };
    }

    /// Nearest xterm-256 color (6×6×6 cube).
    fn rgbToAnsi256(r: u8, g: u8, b: u8) u8 {
        const ri: u8 = @intCast(@min(5, (@as(u16, r) * 5 + 127) / 255));
        const gi: u8 = @intCast(@min(5, (@as(u16, g) * 5 + 127) / 255));
        const bi: u8 = @intCast(@min(5, (@as(u16, b) * 5 + 127) / 255));
        return 16 + 36 * ri + 6 * gi + bi;
    }

    /// ANSI 256-color index for the active pane border (focus).
    /// A configured theme's `frame_selected` wins over the host-background
    /// heuristic.
    fn focusBorderColor(self: *const ScreenThread) u8 {
        if (self.theme) |styling| return paletteColorToAnsi(styling.frame_selected.base);
        const bg = self.host_bg_color orelse return 11; // bright yellow (dark-bg default)
        const rgb = hexToRgb(bg) orelse return 11;
        // Relative luminance (ITU-R BT.601): 0.299R + 0.587G + 0.114B
        // Use u32 to avoid overflow — max value is 255*299 + 255*587 + 255*114 = 255*1000 = 255000
        const lum = @as(u32, rgb[0]) * 299 + @as(u32, rgb[1]) * 587 + @as(u32, rgb[2]) * 114;
        if (lum > 50000) return 94; // dark yellow for light bg
        return 11; // bright yellow for dark bg
    }

    /// ANSI 256-color index for the pane border hover highlight.
    fn hoverBorderColor(self: *const ScreenThread) u8 {
        if (self.theme) |styling| return paletteColorToAnsi(styling.frame_highlight.base);
        const bg = self.host_bg_color orelse return 216; // light orange (dark-bg default)
        const rgb = hexToRgb(bg) orelse return 216;
        const lum = @as(u32, rgb[0]) * 299 + @as(u32, rgb[1]) * 587 + @as(u32, rgb[2]) * 114;
        if (lum > 50000) return 100; // dark yellow for light bg hover
        return 216; // light orange for dark bg
    }

    /// ANSI 256-color index for an unfocused pane border, or null when the
    /// theme does not define `frame_unselected`.
    fn inactiveBorderColor(self: *const ScreenThread) ?u8 {
        if (self.theme) |styling| {
            if (styling.frame_unselected) |fu| return paletteColorToAnsi(fu.base);
        }
        return null;
    }

    /// Pick the theme variant matching the host terminal background.
    fn selectThemeForHost(self: *ScreenThread) void {
        const want_light = if (self.host_theme) |ht| std.mem.eql(u8, ht, "light") else false;
        if (want_light) {
            if (self.theme_light) |t| {
                self.theme = t;
                return;
            }
        } else if (self.theme_dark) |t| {
            self.theme = t;
            return;
        }
        // fall back to the theme selected by `theme` (already in self.theme if set)
    }

    /// Apply config-file values that affect screen behaviour: initial frame
    /// visibility, starting input mode and the selected theme styling.
    pub fn applyRuntimeConfig(self: *ScreenThread, rt: *const utils.input.config.RuntimeConfig) void {
        if (rt.pane_frames) |pf| self.tab_manager.pane_frames = pf;
        if (rt.default_mode) |m| self.mode = m;
        if (rt.mouse_mode) |m| {
            self.mouse_mode_active = m;
            // `mouse_mode false` disables pane mouse interaction, so start
            // with frames hidden too (restored when the mouse is on).
            self.tab_manager.force_frames_off = !m;
            for (self.tab_manager.tabs.items) |*t| {
                t.tiled_grid.force_frames_off = !m;
            }
        }
        self.theme = rt.theme;
        self.theme_dark = rt.theme_dark;
        self.theme_light = rt.theme_light;
        self.selectThemeForHost();

        // A theme name matching a built-in (from `theme "..."` or the theme
        // persisted by the Ctrl+y picker) selects both its chrome palette and
        // its pane-frame styling.
        var matched_builtin = false;
        if (rt.theme_name) |name| {
            if (ui_components.themes.indexOfName(name)) |idx| {
                const t = ui_components.themes.builtin[idx];
                self.ui_theme_index = idx;
                self.ui_palette = t.palette;
                self.theme = t.styling;
                matched_builtin = true;
            }
        }

        // No theme resolved from the config: fall back to the built-in
        // default. Without this, `self.theme` stays null and pane borders use
        // the host-color heuristic instead of the default theme's frame color,
        // so they only turn green after the picker reapplies it.
        if (!matched_builtin and self.theme == null) {
            const t = ui_components.themes.builtin[0];
            self.theme = t.styling;
            self.ui_palette = t.palette;
            if (self.ui_theme_index == null) self.ui_theme_index = 0;
        }
        utils.envs.setUiColors(self.ui_palette.fg, self.ui_palette.dim_fg);

        // Clipboard behavior: `copy_command` pipes the selection to an
        // external program; `copy_on_select` (default true) copies on mouse
        // release. On macOS the unset case falls back to `pbcopy` (see
        // `platformCopyCommand`) so Cmd+V works in Terminal.app.
        if (self.copy_command) |old| self.allocator.free(old);
        self.copy_command = if (rt.copy_command) |c| self.allocator.dupe(u8, c) catch null else null;
        utils.envs.setCopyCommand(self.effectiveCopyCommand());
        if (rt.copy_on_select) |c| self.copy_on_select = c;
        self.copy_clipboard_primary = rt.copy_clipboard_primary;

        // Session launch directory: relative export paths fall back to it when
        // the pane's shell has not reported a cwd via OSC 7.
        if (self.default_cwd) |old| self.allocator.free(old);
        self.default_cwd = if (rt.default_cwd) |c| self.allocator.dupe(u8, c) catch null else null;

        self.exited_sessions_limit = rt.exited_sessions_limit;
    }

    pub fn init(allocator: std.mem.Allocator, bus: Bus(ScreenInstruction), session_name: ?[]const u8) ScreenThread {
        return ScreenThread{
            .allocator = allocator,
            .bus = bus,
            .running = false,
            .tab_manager = TabManager.init(allocator),
            .mode = .normal,
            // Duplicate the session name (derived from the server socket path) so
            // deinit can unconditionally free it. A null name falls back to the
            // random-name pool inside run().
            .session_name = if (session_name) |n| allocator.dupe(u8, n) catch null else null,
            .start_time = utils.sessions.nowSeconds(),
            .clients = std.AutoHashMap(ClientId, ClientState).init(allocator),
            .next_client_id = 1,
            .next_plugin_id = 1,
            .plugin_output_cache = std.AutoHashMap(u32, []const u8).init(allocator),
            .plugin_pane_map = std.AutoHashMap(u32, *PluginPane).init(allocator),
            .pane_frame_colors = std.AutoHashMap(u32, FrameColorOverride).init(allocator),
            .pane_groups = std.AutoHashMap(u32, PaneGroup).init(allocator),
            .stacked_panes = std.AutoHashMap(u32, std.ArrayList(u32)).init(allocator),
            .next_group_id = 1,
            .watcher_clients = std.AutoHashMap(ClientId, void).init(allocator),
            .followed_client = null,
            .plugin_key_intercepts = std.AutoHashMap(u32, u16).init(allocator),
            .pane_regex_highlights = std.AutoHashMap(u32, []const u8).init(allocator),
            .render_subscribers = std.AutoHashMap(ClientId, RenderSubscription).init(allocator),
            .blocked_clients = std.AutoHashMap(u32, BlockedClient).init(allocator),
            .suppressed_panes = std.AutoHashMap(u32, SuppressedPaneInfo).init(allocator),
            .desktop_notification_callbacks = std.AutoHashMap(u32, void).init(allocator),
            .pinned_panes = std.AutoHashMap(u32, void).init(allocator),
            .pane_colors = std.AutoHashMap(u32, PaneColorOverride).init(allocator),
            .ansi_content_subscribers = false,
            .mouse_selection_support = std.AutoHashMap(u32, void).init(allocator),
            .plugin_loading_stages = std.AutoHashMap(u32, u32).init(allocator),
            .background_plugin_subscriptions = std.AutoHashMap(u32, ClientId).init(allocator),
            .rename_input = .empty,
            .search_buffer = .empty,
            .clipboard_buffer = .empty,
            .pane_row_cache = std.AutoHashMap(u64, []u8).init(allocator),
            .render_output = Output.init(allocator),
            .pending_layout_override = null,
        };
    }

    pub fn deinit(self: *ScreenThread) void {
        self.tab_manager.deinit();
        self.clients.deinit();
        var cache_iter = self.plugin_output_cache.valueIterator();
        while (cache_iter.next()) |v| self.allocator.free(v.*);
        self.plugin_output_cache.deinit();
        self.plugin_pane_map.deinit();

        // Free infrastructure state
        {
            var f_iter = self.pane_frame_colors.valueIterator();
            while (f_iter.next()) |v| {
                self.allocator.free(v.color);
                if (v.text) |t| self.allocator.free(t);
            }
        }
        self.pane_frame_colors.deinit();
        {
            var g_iter = self.pane_groups.valueIterator();
            while (g_iter.next()) |g| g.pane_ids.deinit(self.allocator);
        }
        self.pane_groups.deinit();
        {
            var s_iter = self.stacked_panes.valueIterator();
            while (s_iter.next()) |sl| sl.deinit(self.allocator);
        }
        self.stacked_panes.deinit();
        self.watcher_clients.deinit();
        self.plugin_key_intercepts.deinit();
        {
            var h_iter = self.pane_regex_highlights.valueIterator();
            while (h_iter.next()) |pat| self.allocator.free(pat.*);
        }
        self.pane_regex_highlights.deinit();
        {
            var sub_iter = self.render_subscribers.iterator();
            while (sub_iter.next()) |entry| {
                entry.value_ptr.pane_ids.deinit(self.allocator);
                entry.value_ptr.previous_hashes.deinit();
            }
        }
        self.render_subscribers.deinit();
        self.blocked_clients.deinit();
        self.suppressed_panes.deinit();
        self.desktop_notification_callbacks.deinit();
        {
            var c_iter = self.pane_colors.valueIterator();
            while (c_iter.next()) |c| {
                if (c.fg) |s| self.allocator.free(s);
                if (c.bg) |s| self.allocator.free(s);
            }
        }
        self.pane_colors.deinit();
        self.pinned_panes.deinit();
        self.mouse_selection_support.deinit();
        if (self.pending_layout_override) |d| self.allocator.free(d);
        self.plugin_loading_stages.deinit();
        self.background_plugin_subscriptions.deinit();
        self.rename_input.deinit(self.allocator);
        self.search_buffer.deinit(self.allocator);
        self.clipboard_buffer.deinit(self.allocator);
        self.clearPaneRowCacheEntries();
        self.pane_row_cache.deinit();
        self.chrome_cache.deinit(self.allocator);
        self.render_output.deinit();
        if (self.default_cwd) |c| self.allocator.free(c);
        self.stopHintTimer();
        if (self.saved_pane_title) |t| self.allocator.free(t);
        if (self.host_theme) |ht| self.allocator.free(ht);
        if (self.host_fg_color) |c| self.allocator.free(c);
        if (self.host_bg_color) |c| self.allocator.free(c);
        if (self.session_name) |sn| self.allocator.free(sn);
        if (self.session_title) |st| self.allocator.free(st);
        if (self.copy_command) |c| self.allocator.free(c);
        if (self.initial_layout) |k| self.allocator.free(k);
        for (self.pending_layout_spawns.items) |ps| {
            if (ps.command) |c| self.allocator.free(c);
            if (ps.cwd) |c| self.allocator.free(c);
            if (ps.role) |r| self.allocator.free(r);
        }
        self.pending_layout_spawns.deinit(self.allocator);
    }

    /// Returns the current session name, generating a random one from the
    /// name pool if none has been set (e.g. allocation failed). Never returns
    /// "default" — every session gets a unique random name.
    fn getSessionName(self: *ScreenThread) []const u8 {
        if (self.session_name) |n| return n;
        const name = utils.session_names.getName(self.session_name_index);
        self.session_name_index += 1;
        return name;
    }

    /// Set the KDL layout applied to this session's initial tab.
    pub fn setInitialLayout(self: *ScreenThread, kdl: []const u8) void {
        if (self.initial_layout) |old| self.allocator.free(old);
        self.initial_layout = self.allocator.dupe(u8, kdl) catch null;
    }

    const LayoutApplyMode = enum { runtime, startup };

    /// Build the active tab's content area from a KDL layout.
    ///
    /// Only tiled terminal panes in the content area are created:
    /// tab-bar/status-bar entries, `floating_panes`, `swap_*` and
    /// `tab_template` are ignored by `LayoutApplier` (zeg always draws its
    /// built-in chrome).
    ///
    /// `runtime`: remove the default pane and spawn every layout pane
    /// immediately (plugin `override_layout`).
    /// `startup`: used by run() for new sessions; PTY spawning is deferred to
    /// the first client resize so shells start with the real terminal size.
    fn applyLayoutToActiveTab(self: *ScreenThread, kdl: []const u8, mode: LayoutApplyMode) !void {
        const tab = self.tab_manager.activeTab() orelse return;

        // The layout replaces the whole tiled tree, so the default pane from
        // newTabWithPane() is dropped together with it (`adoptTree`). Its PTY
        // still has to be closed when the panes were already spawned.
        const had_default_pane = tab.tiled_grid.getPane(1) != null;

        var applier = LayoutApplier.init(tab, self.allocator, self.tab_manager.next_pane_id);
        defer applier.deinit();
        applier.applyLayout(kdl) catch return;
        self.tab_manager.next_pane_id = applier.next_pane_id;

        // An empty/unsupported layout must not leave the tab pane-less.
        if (applier.created_panes == 0) return;

        if (had_default_pane and mode == .runtime) {
            _ = self.bus.senders.sendToPty(.{ .close_pane = .{ .pane_id = 1 } }) catch {};
        }
        tab.active_pane_id = tab.tiled_grid.focused_pane_id;

        switch (mode) {
            .runtime => {
                var rects: [MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
                const rect_count = tab.tiled_grid.collectPaneRects(&rects);
                for (rects[0..rect_count]) |rect| {
                    const pane_id = rect.pane.id();
                    if (pane_id == 1) continue;
                    if (rect.pane != .terminal) continue;
                    const spec = applier.specFor(pane_id);
                    // The PTY thread frees these after forking; the applier
                    // still owns its own copies (freed in deinit).
                    const cmd = if (spec) |s|
                        (if (s.command) |c| self.allocator.dupe(u8, c) catch null else null)
                    else
                        null;
                    const cwd = if (spec) |s|
                        (if (s.cwd) |c| self.allocator.dupe(u8, c) catch null else null)
                    else
                        null;
                    const role = if (spec) |s|
                        (if (s.role) |r| self.allocator.dupe(u8, r) catch null else null)
                    else
                        null;
                    _ = self.bus.senders.sendToPty(.{ .new_pane = .{
                        .pane_id = pane_id,
                        .tab_id = tab.id,
                        .pid = 0,
                        .fd = -1,
                        .command = cmd,
                        .cwd = cwd,
                        .command_owned = cmd != null,
                        .cwd_owned = cwd != null,
                        .pane_role = role,
                        .pane_role_owned = role != null,
                        .cols = @intCast(rect.cols),
                        .rows = @intCast(rect.rows),
                    } }) catch {
                        if (cmd) |c| self.allocator.free(c);
                        if (cwd) |c| self.allocator.free(c);
                        if (role) |r| self.allocator.free(r);
                    };
                }
                try self.renderToBus();
            },
            .startup => {
                // Hand commands/cwds to the deferred spawn list.
                for (applier.spawn_specs.items) |spec| {
                    const cmd = if (spec.command) |c| self.allocator.dupe(u8, c) catch null else null;
                    const cwd = if (spec.cwd) |c| self.allocator.dupe(u8, c) catch null else null;
                    const role = if (spec.role) |r| self.allocator.dupe(u8, r) catch null else null;
                    self.pending_layout_spawns.append(self.allocator, .{
                        .pane_id = spec.pane_id,
                        .command = cmd,
                        .cwd = cwd,
                        .role = role,
                    }) catch {
                        if (cmd) |c| self.allocator.free(c);
                        if (cwd) |c| self.allocator.free(c);
                        if (role) |r| self.allocator.free(r);
                    };
                }
            },
        }
    }

    /// Main event loop.
    pub fn run(self: *ScreenThread) void {
        self.running = true;
        defer self.running = false;
        // Stop/join the hint-expiry helper before the bus channels are
        // deinitialised by the server.
        defer self.stopHintTimer();

        // Create the initial tab (chrome-adjusted height)
        const init_pane_rows = if (24 > CHROME_HEIGHT) 24 - CHROME_HEIGHT else 1;
        self.tab_manager.newTabWithPane(80, init_pane_rows, "") catch {};

        // New session started with `-l/--layout`:
        // build the content area from that layout instead of the single
        // default pane. The chrome (tab bar / status bar) stays built-in.
        if (self.initial_layout) |kdl| {
            self.applyLayoutToActiveTab(kdl, .startup) catch {};
        }

        // Set the initial session name. When the server was started with a
        // session-specific socket (e.g. /tmp/zeg/<name>.sock), the derived name
        // from init() is used — this is the session's real identity, so saved
        // data lands under the same name `list-sessions`/`da`/`delete-session`
        // operate on. Only fall back to the random name pool when no name was
        // provided (e.g. a bare `zeg server`).
        if (self.session_name == null) {
            const initial_name = utils.session_names.getName(self.session_name_index);
            self.session_name_index += 1;
            self.session_name = self.allocator.dupe(u8, initial_name) catch null;
        }

        // Defer the PTY shell spawn to the first terminal_resize (when a
        // client connects). This avoids the shell starting while the grid
        // still has default (80×22) dimensions, and prevents an extra
        // SIGWINCH-triggered prompt redraw that produces a blank line.
        self.needs_pty_spawn = true;

        // No default plugins are preloaded. The chrome (tab bar, status bar,
        // compact bar) is drawn natively by `ui/components`, so the zeg
        // `tab-bar` / `status-bar` / `compact-bar` plugins were only ever
        // instantiated to have their (unused) output land in
        // `plugin_output_cache`. They stay available for on-demand loading —
        // `zeg plugin tab-bar`, a KDL layout with a plugin pane, or a config
        // alias — and are loaded from the binary's embedded images only then.
        // Dropping the eager load removes three WASM instances, their VMs and
        // their bus subscribers from every session's startup path.

        while (self.running) {
            const instr = self.bus.recv() orelse break;
            self.batch_mode = true;
            self.batch_pending_render = false;
            self.handle(instr) catch {};
            // Drain the burst that is already queued before paying for a
            // render. cmatrix/other full-screen apps deliver each frame as
            // several 4 KB PTY reads; rendering after every read amplified one
            // frame into many full-screen frames and let the instruction queue
            // (and the client's outbound queue) grow without bound. The time
            // budget also bounds work when the producer is continuously faster
            // than the renderer.
            const batch_start = monotonicMs();
            var drained: usize = 0;
            while (self.running and drained < 1024) : (drained += 1) {
                const next = self.bus.tryRecv() orelse break;
                self.handle(next) catch {};
                if (monotonicMs() - batch_start >= 16) break;
            }
            self.batch_mode = false;
            if (self.batch_pending_render) {
                self.batch_pending_render = false;
                self.renderToBus() catch {};
            }
        }
    }

    /// Dispatch a single ScreenInstruction.
    fn handle(self: *ScreenThread, instr: ScreenInstruction) !void {
        switch (instr) {
            .pty_bytes => |p| {
                // Process PTY output through the VTE parser.
                // These bytes come from the reader thread (child process stdout).
                // Find the tab that owns this pane — it may not be the active tab.
                const tab = self.tab_manager.getTabByPaneId(p.pane_id) orelse {
                    self.allocator.free(p.bytes);
                    return;
                };
                var syncing = false;
                var clipboard: ?[]u8 = null;
                var download_file: ?[]u8 = null;
                var terminal_responses: ?[]u8 = null;
                if (tab.getPane(p.pane_id)) |pane| {
                    pane.processBytes(p.bytes);
                    if (pane.is_help_overlay) pane.scrollToTop();
                    syncing = pane.grid.sync_output;
                    // Drain terminal query replies (DA/DSR/OSC colour queries)
                    // so apps that ask the terminal stay responsive — plain
                    // `vi` starts with DCS/CPR/DA/OSC queries.
                    terminal_responses = pane.grid.takeResponses();
                    // Drain OSC 52 set-clipboard text (if any) so the screen
                    // can forward it to the client's real terminal.
                    if (pane.grid.pending_clipboard_update) |c| {
                        clipboard = c;
                        pane.grid.pending_clipboard_update = null;
                    }
                    if (pane.grid.pending_download_request) |d| {
                        download_file = d;
                        pane.grid.pending_download_request = null;
                    }
                }
                self.allocator.free(p.bytes);
                if (terminal_responses) |responses| {
                    if (self.bus.senders.to_pty != null) {
                        _ = self.bus.senders.sendToPty(.{ .write_to_pane_id = .{
                            .pane_id = p.pane_id,
                            .bytes = responses,
                            .free_after_use = true,
                        } }) catch {
                            self.allocator.free(responses);
                        };
                    } else {
                        self.allocator.free(responses);
                    }
                }
                if (clipboard) |text| {
                    defer self.allocator.free(text);
                    // Apps can put styled text into OSC 52 as well; the
                    // clipboard receives visible text only (same rule as
                    // selection copies).
                    if (clipboardPlainText(self.allocator, text)) |plain| {
                        defer self.allocator.free(plain);
                        if (plain.len > 0) {
                            // Mirror app-initiated copies into the in-memory
                            // clipboard too, so Ctrl+v can paste text copied by
                            // the pane application itself (e.g. `y` in vim to
                            // OSC 52) without a round-trip through the host.
                            self.storeClipboard(plain);
                            self.forwardClipboardToOuterTerminal(plain, 'c');
                        }
                    } else |_| {}
                }
                if (download_file) |path| {
                    _ = self.bus.senders.sendToServer(.{ .download_file = .{ .path = path } }) catch {
                        self.allocator.free(path);
                    };
                }
                // Only render if this pane belongs to the active tab.
                // Background tab output is kept in the grid but doesn't
                // trigger a render until the user switches to that tab.
                // `CSI ? 2026 h` starts a synchronized-output frame: keep the
                // grid updated but hold the render until the matching
                // `? 2026 l`, otherwise clients see partial, flickering frames.
                if (tab.position == self.tab_manager.active_tab_idx and !syncing) {
                    if (self.batch_mode) {
                        self.batch_pending_render = true;
                    } else {
                        self.renderToBus() catch {};
                    }
                }
            },
            .plugin_render_output => |p| {
                // Cache plugin render output for display in the rendering pipeline.
                // Update PluginPane's render cache FIRST (it dupes), then store
                // the original in the output cache. This avoids use-after-free
                // if the output cache put fails (which would free p.output).
                if (self.plugin_pane_map.get(p.plugin_id)) |pp| {
                    pp.setRenderOutput(p.output);
                }
                if (self.plugin_output_cache.getPtr(p.plugin_id)) |old| self.allocator.free(old.*);
                self.plugin_output_cache.put(p.plugin_id, if (p.output.len > 0) p.output else &.{}) catch {
                    if (p.output.len > 0) self.allocator.free(p.output);
                };
            },
            .render => {
                // Skip rendering when the screen has no PTY yet
                // (needs_pty_spawn is true before first terminal_resize).
                // The initial render at default dimensions (80x22) would flash
                // chrome without content and be immediately overwritten by the
                // terminal_resize handler, causing a visible double-draw.
                if (!self.needs_pty_spawn) {
                    try self.renderToBus();
                }
            },
            .render_to_clients => {
                try self.renderToBus();
            },
            .new_pane => |p| {
                defer if (p.open_path) |path| self.allocator.free(path);
                if (self.tab_manager.activeTab()) |tab| {
                    if (self.paneLimitReached(tab)) {
                        // The payload owns command/cwd/name/role; nothing will
                        // consume them on the rejected path.
                        if (p.command) |c| self.allocator.free(c);
                        if (p.cwd) |c| self.allocator.free(c);
                        if (p.pane_name) |n| self.allocator.free(n);
                        if (p.pane_role) |role| self.allocator.free(role);
                        return;
                    }
                    const old_tab_id = tab.id;
                    const old_pane_id = tab.active_pane_id;
                    tab.exitFullscreen();
                    self.suppress_floating_hide = true;
                    const pane_id = self.tab_manager.allocatePaneId();
                    const pane = self.allocator.create(TerminalPane) catch return;
                    const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
                    pane.* = TerminalPane.init(self.allocator, pane_id, self.cols, pane_rows) catch return;
                    if (p.open_path) |path| pane.setOpenedFile(path);
                    // Remember the directory the pane was spawned in so relative
                    // export paths resolve against it until OSC 7 updates it.
                    if (p.cwd) |cwd| pane.grid.setCwd(cwd);
                    // Command panes (`zeg run`, layouts) hold open on exit by
                    // default; `--close-on-exit` opts into auto-closing.
                    pane.is_command_pane = p.command != null;
                    pane.close_on_exit = p.close_on_exit;
                    if (p.pane_name) |nm| {
                        pane.setTitle(nm);
                        self.allocator.free(nm);
                    }
                    // Register a CLI client blocked on this pane's exit.
                    if (p.blocked_client_id) |bcid| {
                        self.blocked_clients.put(pane_id, .{
                            .client_id = bcid,
                            .condition = p.unblock_condition orelse .on_any_exit,
                        }) catch {};
                    }
                    const dir: ?@import("thread_bus.zig").Direction = if (p.direction) |d|
                        @fromBackingInt(@intCast(@backingInt(d)))
                    else
                        null;
                    tab.newPane(pane, dir) catch {
                        if (p.pane_role) |role| self.allocator.free(role);
                        return;
                    };
                    self.settleModeAfterFocusChange(old_tab_id, old_pane_id, 0);
                    // Runtime-spawned panes (the Ctrl+e explorer) can register a
                    // stable role, mirroring layout `role="..."` panes.
                    if (p.pane_role) |role| tab.setRole(role, pane_id);
                    // Recompute BSP layout so the new pane node gets its position/size.
                    // Without this, the new leaf retains its default cols=0/rows=0.
                    tab.resize(self.cols, pane_rows);
                    // Notify ALL panes' PTY child processes of their new dimensions.
                    // tab.resize() recalculates BSP layout and resizes every pane's
                    // grid, but the shells inside existing panes don't know the
                    // terminal size changed. Without SIGWINCH, the shells keep
                    // writing output for the old (larger) terminal, causing ghost
                    // prompts and blank lines to appear in the rendered output.
                    {
                        var rects_buf: [MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
                        const rect_count = tab.tiled_grid.collectPaneRects(&rects_buf);
                        for (rects_buf[0..rect_count]) |rect| {
                            const fadj: usize = if (tab.tiled_grid.framesVisible() and !rect.borderless) 2 else 0;
                            const pc = if (rect.cols > fadj) rect.cols - fadj else 1;
                            const pr = if (rect.rows > fadj) rect.rows - fadj else 1;
                            _ = self.bus.senders.sendToPty(.{ .resize_pane = .{
                                .pane_id = rect.pane.id(),
                                .cols = @intCast(pc),
                                .rows = @intCast(pr),
                            } }) catch {};
                        }
                    }
                    // Pass the actual per-pane content dimensions to forkpty so the
                    // shell's initial prompt fits the pane width without wrapping.
                    // `command`/`cwd` come from `zeg run` / layouts — null means
                    // spawn the default shell.
                    if (tab.getPane(pane_id)) |tp| {
                        _ = self.bus.senders.sendToPty(.{
                            .new_pane = .{
                                .pane_id = pane_id,
                                .tab_id = tab.id,
                                .pid = 0,
                                .fd = -1,
                                .cols = @intCast(tp.grid.cols),
                                .rows = @intCast(tp.grid.rows),
                                .command = p.command,
                                .cwd = p.cwd,
                                // Ownership transfers to the PTY thread, which
                                // frees them after forking.
                                .command_owned = p.command != null,
                                .cwd_owned = p.cwd != null,
                                .pane_role = p.pane_role,
                                .pane_role_owned = p.pane_role != null,
                            },
                        }) catch {};
                    }
                }
                self.renderToBus() catch {};
            },
            .edit_file => |p| {
                if (self.tab_manager.activeTab()) |tab| {
                    if (self.paneLimitReached(tab)) return;
                    const old_tab_id = tab.id;
                    const old_pane_id = tab.active_pane_id;
                    tab.exitFullscreen();
                    self.suppress_floating_hide = true;
                    const pane_id = self.tab_manager.allocatePaneId();
                    const pane = self.allocator.create(TerminalPane) catch return;
                    const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
                    pane.* = TerminalPane.init(self.allocator, pane_id, self.cols, pane_rows) catch return;
                    pane.setOpenedFile(p.file_path);
                    if (p.cwd) |cwd| pane.grid.setCwd(cwd);
                    const dir: ?@import("thread_bus.zig").Direction = if (p.direction) |d|
                        @fromBackingInt(@intCast(@backingInt(d)))
                    else
                        null;
                    tab.newPane(pane, dir) catch return;
                    self.settleModeAfterFocusChange(old_tab_id, old_pane_id, 0);
                    // Recompute BSP layout so the new pane gets its position/size.
                    tab.resize(self.cols, pane_rows);
                    // Notify ALL panes' PTY child processes of their new dimensions.
                    {
                        var rects_buf: [MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
                        const rect_count = tab.tiled_grid.collectPaneRects(&rects_buf);
                        for (rects_buf[0..rect_count]) |rect| {
                            const fadj: usize = if (tab.tiled_grid.framesVisible() and !rect.borderless) 2 else 0;
                            const pc = if (rect.cols > fadj) rect.cols - fadj else 1;
                            const pr = if (rect.rows > fadj) rect.rows - fadj else 1;
                            _ = self.bus.senders.sendToPty(.{ .resize_pane = .{
                                .pane_id = rect.pane.id(),
                                .cols = @intCast(pc),
                                .rows = @intCast(pr),
                            } }) catch {};
                        }
                    }
                    // Build the editor command string; the PTY thread takes
                    // ownership and frees it after forking (`command_owned`).
                    const editor = getEditorCommand();
                    const cmd_str = if (p.line_number) |ln|
                        std.fmt.allocPrint(self.allocator, "{s} +{d} {s}", .{ editor, ln, p.file_path }) catch return
                    else
                        std.fmt.allocPrint(self.allocator, "{s} {s}", .{ editor, p.file_path }) catch return;
                    if (tab.getPane(pane_id)) |tp| {
                        _ = self.bus.senders.sendToPty(.{ .new_pane = .{
                            .pane_id = pane_id,
                            .tab_id = tab.id,
                            .pid = 0,
                            .fd = -1,
                            .command = cmd_str,
                            .cwd = p.cwd,
                            .cols = @intCast(tp.grid.cols),
                            .rows = @intCast(tp.grid.rows),
                            .command_owned = true,
                            .cwd_owned = p.cwd != null,
                        } }) catch {};
                    }
                }
                self.renderToBus() catch {};
            },
            .new_stacked_pane => |p| {
                defer if (p.target_role) |r| self.allocator.free(r);
                defer if (p.pane_name) |nm| self.allocator.free(nm);
                defer if (p.open_path) |path| self.allocator.free(path);
                if (self.tab_manager.activeTab()) |tab| {
                    if (self.paneLimitReached(tab)) return;
                    // Opening a file that is already being edited: reveal its
                    // pane (switching tabs if needed) instead of stacking a
                    // duplicate editor.
                    if (p.open_path) |path| {
                        if (self.findPaneEditingFile(path)) |existing| {
                            self.focusPaneById(existing);
                            return;
                        }
                    }
                    // Target resolution: the layout role wins; otherwise stack
                    // beside the explorer (right first, then left); with no
                    // horizontal neighbour split to the right. Never stack
                    // below/above the explorer.
                    const role_target: ?u32 = if (p.target_role) |role| tab.paneIdForRole(role) else null;
                    const source_id: ?u32 = p.source_pane_id orelse tab.active_pane_id;
                    var stack_target: ?u32 = role_target;
                    if (stack_target == null) {
                        if (adjacentPaneId(tab, source_id, true)) |id| {
                            stack_target = id;
                        } else if (adjacentPaneId(tab, source_id, false)) |id| {
                            stack_target = id;
                        }
                    }
                    const old_tab_id = tab.id;
                    const old_pane_id = tab.active_pane_id;
                    self.suppress_floating_hide = true;
                    const pane_id = self.tab_manager.allocatePaneId();
                    const pane = self.allocator.create(TerminalPane) catch return;
                    const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
                    pane.* = try TerminalPane.init(self.allocator, pane_id, self.cols, pane_rows);
                    if (p.cwd) |cwd| pane.grid.setCwd(cwd);
                    pane.is_command_pane = p.command != null;
                    pane.close_on_exit = p.close_on_exit;
                    if (p.open_path) |path| pane.setOpenedFile(path);
                    if (p.blocked_client_id) |bcid| {
                        self.blocked_clients.put(pane_id, .{
                            .client_id = bcid,
                            .condition = p.unblock_condition orelse .on_any_exit,
                        }) catch {};
                    }
                    if (p.pane_name) |nm| pane.setTitle(nm);
                    if (stack_target) |tid| {
                        try tab.newStackedPaneAt(tid, pane);
                    } else {
                        // No horizontal neighbour: open a normal split on the
                        // explorer's right instead of stacking below/above it.
                        if (source_id) |sid| {
                            if (tab.tiled_grid.containsPane(sid) and tab.tiled_grid.isVisiblePane(sid)) {
                                tab.setActivePane(sid);
                            }
                        }
                        try tab.newPane(pane, .right);
                    }
                    self.settleModeAfterFocusChange(old_tab_id, old_pane_id, 0);
                    // Recompute BSP layout for all panes
                    tab.resize(self.cols, pane_rows);
                    // Notify ALL panes' PTY child processes of their new dimensions
                    {
                        var rects_buf: [MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
                        const rect_count = tab.tiled_grid.collectPaneRects(&rects_buf);
                        for (rects_buf[0..rect_count]) |rect| {
                            const fadj: usize = if (tab.tiled_grid.framesVisible() and !rect.borderless) 2 else 0;
                            const pc = if (rect.cols > fadj) rect.cols - fadj else 1;
                            const pr = if (rect.rows > fadj) rect.rows - fadj else 1;
                            _ = self.bus.senders.sendToPty(.{ .resize_pane = .{
                                .pane_id = rect.pane.id(),
                                .cols = @intCast(pc),
                                .rows = @intCast(pr),
                            } }) catch {};
                        }
                    }
                    if (tab.getPane(pane_id)) |tp| {
                        _ = self.bus.senders.sendToPty(.{
                            .new_pane = .{
                                .pane_id = pane_id,
                                .tab_id = tab.id,
                                .pid = 0,
                                .fd = -1,
                                .cols = @intCast(tp.grid.cols),
                                .rows = @intCast(tp.grid.rows),
                                .command = p.command,
                                .cwd = p.cwd,
                                // Ownership transfers to the PTY thread, which
                                // frees both after forking.
                                .command_owned = p.command != null,
                                .cwd_owned = p.cwd != null,
                            },
                        }) catch {};
                    }
                }
                self.renderToBus() catch {};
            },
            .new_terminal_pane_from_plugin => |p| {
                if (self.tab_manager.activeTab()) |tab| {
                    const old_tab_id = tab.id;
                    const old_pane_id = tab.active_pane_id;
                    const pane_id = self.tab_manager.allocatePaneId();
                    const pane = self.allocator.create(TerminalPane) catch return;
                    const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
                    pane.* = TerminalPane.init(self.allocator, pane_id, self.cols, pane_rows) catch return;
                    tab.newPane(pane, null) catch return;
                    self.settleModeAfterFocusChange(old_tab_id, old_pane_id, 0);
                    tab.resize(self.cols, pane_rows);
                    // Notify ALL panes' PTYs about their new dimensions.
                    {
                        var rects_buf: [MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
                        const rect_count = tab.tiled_grid.collectPaneRects(&rects_buf);
                        for (rects_buf[0..rect_count]) |rect| {
                            const fadj: usize = if (tab.tiled_grid.framesVisible() and !rect.borderless) 2 else 0;
                            const pc = if (rect.cols > fadj) rect.cols - fadj else 1;
                            const pr = if (rect.rows > fadj) rect.rows - fadj else 1;
                            _ = self.bus.senders.sendToPty(.{ .resize_pane = .{
                                .pane_id = rect.pane.id(),
                                .cols = @intCast(pc),
                                .rows = @intCast(pr),
                            } }) catch {};
                        }
                    }
                    if (tab.getPane(pane_id)) |tp| {
                        _ = self.bus.senders.sendToPty(.{ .new_pane = .{
                            .pane_id = pane_id,
                            .tab_id = tab.id,
                            .pid = 0,
                            .fd = -1,
                            .command = p.command,
                            .cwd = p.cwd,
                            .cols = @intCast(tp.grid.cols),
                            .rows = @intCast(tp.grid.rows),
                            .command_owned = p.command != null,
                            .cwd_owned = p.cwd != null,
                        } }) catch {};
                    }
                }
                self.renderToBus() catch {};
            },
            .resize => |p| {
                utils.logging.log(.debug, "screen", "resize client={d} cols={d} rows={d}", .{ p.client_id, p.cols, p.rows });
                // A client may have dropped frames while its debounced resize
                // was pending (or re-asserted its size after dropping an
                // oversized frame). With row diffing, the server cannot assume
                // the client received the previous rows: repaint everything.
                self.invalidateFrameCaches();
                // Record this client's size, then fit the shared screen to the
                // smallest attached terminal so every client shows the whole
                // frame (extra space on larger terminals stays blank).
                const known_client = self.clients.contains(p.client_id);
                const cid = self.getOrCreateClient(p.client_id);
                // A new client assumes mouse reporting is on; sync it with the
                // session's runtime mode (config `mouse_mode false` or a
                // previous ToggleMouseMode) so native selection keeps working.
                if (!known_client and !self.mouse_mode_active) {
                    _ = self.bus.senders.sendToServer(.{ .broadcast_mouse_mode = false }) catch {};
                }
                if (self.clients.getPtr(cid)) |state| {
                    state.cols = p.cols;
                    state.rows = p.rows;
                }
                _ = self.recomputeScreenSize();
                if (self.needs_pty_spawn) self.spawnDeferredPty();
                // Web terminals reflow their buffer as soon as the browser
                // changes width/height: the old frame is re-wrapped into extra
                // rows, which leaves the status bar above the tab bar and makes
                // absolute click coordinates miss. A clean full repaint
                // (inside the synchronized-output block) removes those
                // artifacts. It is needed for *every* web resize, not only when
                // the shared (min-across-clients) size changed: another, smaller
                // client can keep that size unchanged while this browser's own
                // terminal already reflowed.
                if (self.clients.getPtr(cid)) |state| {
                    if (state.is_web) self.clear_screen_on_next_render = true;
                }
                // Re-render at the new size so the client sees the correct layout
                self.renderToBus() catch {};
            },
            .resize_pane => |p| {
                if (self.tab_manager.activeTab()) |tab| {
                    if (p.direction) |d| {
                        var dir: @import("thread_bus.zig").Direction = @fromBackingInt(@intCast(@backingInt(d)));
                        // If resize is "decrease", invert the direction so the split
                        // boundary moves opposite — shrinking the focused pane instead of growing it
                        if (p.resize == .decrease) {
                            dir = switch (dir) {
                                .left => .right,
                                .right => .left,
                                .up => .down,
                                .down => .up,
                                .stacked => .stacked,
                            };
                        }
                        tab.resizeFocusedPane(dir, 0.05);
                    } else {
                        const rt: TiledPaneGrid.ResizeType = @fromBackingInt(@intCast(@backingInt(p.resize)));
                        tab.resizeFocusedPaneAll(rt, 0.05);
                    }
                    // Recompute BSP layout so leaf nodes get updated x/y/cols/rows
                    const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
                    tab.resize(self.cols, pane_rows);
                    self.sendPtyResizeToAllPanes(tab);
                }
                self.renderToBus() catch {};
            },
            .switch_focus => |p| {
                _ = self.getOrCreateClient(p.client_id);
                self.renderToBus() catch {};
            },
            // Navigation menus (PANE/RESIZE/MOVE/TAB/TMUX) survive a focus
            // move so repeated h/j/k/l keeps working; pane-bound menus such as
            // SCROLL/SEARCH/COPY do not (see settleModeAfterFocusChange).
            .move_focus_left => |p| {
                if (self.tab_manager.activeTab()) |tab| {
                    const old_tab_id = tab.id;
                    const old_pane_id = tab.active_pane_id;
                    tab.exitFullscreen();
                    tab.moveFocus(.left);
                    self.settleModeAfterFocusChange(old_tab_id, old_pane_id, p.client_id);
                }
                self.renderToBus() catch {};
            },
            .move_focus_down => |p| {
                if (self.tab_manager.activeTab()) |tab| {
                    const old_tab_id = tab.id;
                    const old_pane_id = tab.active_pane_id;
                    tab.exitFullscreen();
                    tab.moveFocus(.down);
                    self.settleModeAfterFocusChange(old_tab_id, old_pane_id, p.client_id);
                }
                self.renderToBus() catch {};
            },
            .move_focus_up => |p| {
                if (self.tab_manager.activeTab()) |tab| {
                    const old_tab_id = tab.id;
                    const old_pane_id = tab.active_pane_id;
                    tab.exitFullscreen();
                    tab.moveFocus(.up);
                    self.settleModeAfterFocusChange(old_tab_id, old_pane_id, p.client_id);
                }
                self.renderToBus() catch {};
            },
            .move_focus_right => |p| {
                if (self.tab_manager.activeTab()) |tab| {
                    const old_tab_id = tab.id;
                    const old_pane_id = tab.active_pane_id;
                    tab.exitFullscreen();
                    tab.moveFocus(.right);
                    self.settleModeAfterFocusChange(old_tab_id, old_pane_id, p.client_id);
                }
                self.renderToBus() catch {};
            },
            .move_focus_left_or_previous_tab => |p| {
                if (self.tab_manager.activeTab()) |tab| {
                    const old_tab_id = tab.id;
                    const old_pane_id = tab.active_pane_id;
                    tab.exitFullscreen();
                    if (!tab.moveFocusDirectional(.left)) {
                        self.tab_manager.previousTab();
                    }
                    self.settleModeAfterFocusChange(old_tab_id, old_pane_id, p.client_id);
                }
                self.renderToBus() catch {};
            },
            .move_focus_right_or_next_tab => |p| {
                if (self.tab_manager.activeTab()) |tab| {
                    const old_tab_id = tab.id;
                    const old_pane_id = tab.active_pane_id;
                    tab.exitFullscreen();
                    if (!tab.moveFocusDirectional(.right)) {
                        self.tab_manager.nextTab();
                    }
                    self.settleModeAfterFocusChange(old_tab_id, old_pane_id, p.client_id);
                }
                self.renderToBus() catch {};
            },
            .move_pane => |p| {
                // Generic move_pane with direction in payload
                _ = p;
                // Direction routed via routeAction.move_pane directs to move_pane_* variants
            },
            .move_pane_up => {
                if (self.tab_manager.activeTab()) |tab| {
                    tab.exitFullscreen();
                    tab.movePane(.up);
                    const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
                    tab.resize(self.cols, pane_rows);
                    self.sendPtyResizeToAllPanes(tab);
                }
                self.renderToBus() catch {};
            },
            .move_pane_down => {
                if (self.tab_manager.activeTab()) |tab| {
                    tab.exitFullscreen();
                    tab.movePane(.down);
                    const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
                    tab.resize(self.cols, pane_rows);
                    self.sendPtyResizeToAllPanes(tab);
                }
                self.renderToBus() catch {};
            },
            .move_pane_right => {
                if (self.tab_manager.activeTab()) |tab| {
                    tab.exitFullscreen();
                    tab.movePane(.right);
                    const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
                    tab.resize(self.cols, pane_rows);
                    self.sendPtyResizeToAllPanes(tab);
                }
                self.renderToBus() catch {};
            },
            .move_pane_left => {
                if (self.tab_manager.activeTab()) |tab| {
                    tab.exitFullscreen();
                    tab.movePane(.left);
                    const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
                    tab.resize(self.cols, pane_rows);
                    self.sendPtyResizeToAllPanes(tab);
                }
                self.renderToBus() catch {};
            },
            .move_pane_backwards => {
                if (self.tab_manager.activeTab()) |tab| {
                    tab.exitFullscreen();
                    tab.focusPrevious();
                }
                self.renderToBus() catch {};
            },
            .exit => {
                self.running = false;
            },
            .clear_screen => {
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.getActivePane()) |pane| pane.clear();
                }
            },
            .dump_screen => |d| {
                // Resolve target pane: explicit id (cross-tab) or active pane.
                const target_pane: ?*TerminalPane = if (d.pane_id) |pid|
                    (if (self.tab_manager.getTabByPaneId(pid)) |tab| tab.getPane(pid) else null)
                else if (self.tab_manager.activeTab()) |tab| tab.getActivePane() else null;
                const pane = target_pane orelse {
                    // The route thread deliberately skipped its unblock for
                    // dump actions (the screen usually answers), so report the
                    // error and unblock here instead of leaving the CLI hung.
                    self.reportDumpError(d.client_id, "dump-screen: pane not found");
                    return;
                };

                var buf: std.ArrayList(u8) = .empty;
                defer buf.deinit(self.allocator);
                if (d.include_scrollback) {
                    // Append the scrollback (lines above the viewport) first.
                    for (pane.grid.lines_above.items) |*row| {
                        if (d.ansi) {
                            const line = pane.grid.rowAnsiText(self.allocator, row) catch return;
                            defer self.allocator.free(line);
                            buf.appendSlice(self.allocator, line) catch return;
                        } else {
                            appendRowPlainText(&buf, self.allocator, row) catch return;
                        }
                        buf.append(self.allocator, '\n') catch return;
                    }
                }
                if (d.ansi) {
                    for (pane.grid.viewport.items) |*row| {
                        const line = pane.grid.rowAnsiText(self.allocator, row) catch return;
                        defer self.allocator.free(line);
                        buf.appendSlice(self.allocator, line) catch return;
                        buf.append(self.allocator, '\n') catch return;
                    }
                } else {
                    const text = pane.grid.getViewportText(self.allocator) catch return;
                    defer self.allocator.free(text);
                    buf.appendSlice(self.allocator, text) catch return;
                }
                // No path = print to the CLI client's stdout (zeg behaviour).
                if (d.path) |path| {
                    writeFile(path, buf.items);
                    _ = self.bus.senders.sendToServer(.{ .unblock_input_thread = .{ .client_id = d.client_id } }) catch {};
                } else {
                    const pa = self.allocator;
                    const out = pa.dupe(u8, buf.items) catch return;
                    _ = self.bus.senders.sendToServer(.{ .query_response = .{ .client_id = d.client_id, .data = out } }) catch {
                        pa.free(out);
                        return;
                    };
                    _ = self.bus.senders.sendToServer(.{ .unblock_input_thread = .{ .client_id = d.client_id } }) catch {};
                }
            },
            .dump_layout => |q| {
                const tab = self.tab_manager.activeTab() orelse {
                    self.reportDumpError(q.client_id, "dump-layout: no active tab");
                    return;
                };
                const layout_path = q.path;
                var rects: [MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
                const rect_count = tab.tiled_grid.collectPaneRects(&rects);
                var buf: [4096]u8 = undefined;
                var pos: usize = 0;
                const W = struct {
                    fn append(dst: []u8, start: usize, comptime fmt: []const u8, args: anytype) !usize {
                        const slice = try std.fmt.bufPrint(dst[start..], fmt, args);
                        return start + slice.len;
                    }
                };
                pos = try W.append(&buf, pos, "Tab: {s} (#{d}, position {d})\n", .{ tab.name, tab.id, tab.position });
                pos = try W.append(&buf, pos, "Frames: {s}\n", .{if (tab.tiled_grid.framesVisible()) "on" else "off"});
                pos = try W.append(&buf, pos, "Fullscreen: {s}\n", .{if (tab.tiled_grid.fullscreen_pane_id != null or tab.floating_grid.isAnyFullscreen()) "yes" else "no"});
                pos = try W.append(&buf, pos, "Tiled panes: {d}\n", .{rect_count});
                for (rects[0..rect_count]) |r| {
                    const pane_id: u32 = switch (r.pane) {
                        .terminal => |tp| tp.id,
                        .plugin => |pp| pp.id(),
                    };
                    const pane_title: []const u8 = switch (r.pane) {
                        .terminal => |tp| tp.title,
                        .plugin => |pp| pp.pane_title,
                    };
                    pos = try W.append(&buf, pos, "  Pane #{d} \"{s}\" {d}x{d} @({d},{d})\n", .{
                        pane_id, pane_title, r.cols, r.rows, r.x, r.y,
                    });
                }
                pos = try W.append(&buf, pos, "Floating panes: {d}\n", .{tab.floating_grid.panes.items.len});
                for (tab.floating_grid.panes.items) |fp| {
                    pos = try W.append(&buf, pos, "  @({d},{d}) {d}x{d} visible={}\n", .{
                        fp.x, fp.y, fp.cols, fp.rows, fp.visible,
                    });
                }
                if (layout_path) |path| {
                    writeFile(path, buf[0..pos]);
                    _ = self.bus.senders.sendToServer(.{ .unblock_input_thread = .{ .client_id = q.client_id } }) catch {};
                } else {
                    const pa = self.allocator;
                    const out = pa.dupe(u8, buf[0..pos]) catch return;
                    _ = self.bus.senders.sendToServer(.{ .query_response = .{ .client_id = q.client_id, .data = out } }) catch {
                        pa.free(out);
                        return;
                    };
                    _ = self.bus.senders.sendToServer(.{ .unblock_input_thread = .{ .client_id = q.client_id } }) catch {};
                }
            },
            .scroll_up => {
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.getActivePane()) |pane| pane.scrollUp(1);
                    self.renderToBus() catch {};
                }
            },
            .scroll_down => |p| {
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.getActivePane()) |pane| {
                        pane.scrollDown(1);
                        _ = self.maybeLeaveScrollModeAtBottom(pane, p.client_id);
                    }
                    self.renderToBus() catch {};
                }
            },
            .scroll_up_at => |s| {
                const count: usize = if (s.position.line > 0) @intCast(s.position.line) else 1;
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.getActivePane()) |pane| pane.scrollUp(count);
                    self.renderToBus() catch {};
                }
            },
            .scroll_down_at => |s| {
                const count: usize = if (s.position.line > 0) @intCast(s.position.line) else 1;
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.getActivePane()) |pane| {
                        pane.scrollDown(count);
                        _ = self.maybeLeaveScrollModeAtBottom(pane, s.client_id);
                    }
                    self.renderToBus() catch {};
                }
            },
            .scroll_to_top => {
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.getActivePane()) |pane| pane.scrollUp(pane.grid.lines_above.items.len);
                    self.renderToBus() catch {};
                }
            },
            .scroll_to_bottom => |p| {
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.getActivePane()) |pane| {
                        pane.scrollToBottom();
                        _ = self.maybeLeaveScrollModeAtBottom(pane, p.client_id);
                    }
                    self.renderToBus() catch {};
                }
            },
            .page_scroll_up => {
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.getActivePane()) |pane| pane.scrollUp(10);
                    self.renderToBus() catch {};
                }
            },
            .page_scroll_down => |p| {
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.getActivePane()) |pane| {
                        pane.scrollDown(10);
                        _ = self.maybeLeaveScrollModeAtBottom(pane, p.client_id);
                    }
                    self.renderToBus() catch {};
                }
            },
            .half_page_scroll_up => {
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.getActivePane()) |pane| pane.scrollUp(self.rows / 2);
                    self.renderToBus() catch {};
                }
            },
            .half_page_scroll_down => |p| {
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.getActivePane()) |pane| {
                        pane.scrollDown(self.rows / 2);
                        _ = self.maybeLeaveScrollModeAtBottom(pane, p.client_id);
                    }
                    self.renderToBus() catch {};
                }
            },
            .copy_mode_move_cursor => |p| {
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.getActivePane()) |pane| {
                        switch (p.direction) {
                            .up => pane.copyCursorMoveY(-1),
                            .down => pane.copyCursorMoveY(1),
                            .left => pane.copyCursorMoveX(-1),
                            .right => pane.copyCursorMoveX(1),
                            .stacked => {},
                        }
                        pane.copyCursorEnsureVisible();
                        if (pane.selection) |*sel| {
                            if (sel.active and pane.copy_cursor != null) {
                                sel.update(pane.copy_cursor.?.x, pane.copy_cursor.?.y);
                            }
                        }
                        self.renderToBus() catch {};
                    }
                }
            },
            .copy_mode_toggle_select => |p| {
                _ = p;
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.getActivePane()) |pane| {
                        if (pane.copy_cursor) |cc| {
                            if (pane.selection) |*sel| {
                                if (sel.active) {
                                    sel.clear();
                                } else {
                                    pane.selection = Selection.init(cc.x, cc.y);
                                }
                            } else {
                                pane.selection = Selection.init(cc.x, cc.y);
                            }
                        }
                        self.renderToBus() catch {};
                    }
                }
            },
            .copy_mode_yank => |p| {
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.getActivePane()) |pane| {
                        if (pane.selection) |*sel| {
                            if (sel.active) {
                                const text = sel.getSelectedText(&pane.grid, self.allocator) catch return;
                                defer self.allocator.free(text);
                                if (text.len > 0) self.copySelectionText(text);
                            }
                        }
                        pane.selection = null;
                        pane.copyCursorClear();
                        // Leaving COPY is a screen-initiated mode change: publish
                        // it to the route thread's keybind lookup and the clients,
                        // otherwise the next Enter/`Ctrl+v` would still be
                        // resolved as COPY bindings (Enter = SwitchToMode, `Ctrl v`
                        // = unbound) and get swallowed — the user had to press
                        // Enter repeatedly before the pane saw it.
                        self.setModeFromScreen(.normal, p.client_id);
                        self.renderToBus() catch {};
                    }
                }
            },
            .paste_clipboard => |p| {
                _ = p;
                self.pasteFromClipboard();
            },
            .toggle_focus_fullscreen => {
                if (self.tab_manager.activeTab()) |tab| {
                    const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
                    tab.toggleFullscreen(self.cols, pane_rows);
                    self.sendPtyResizeToAllPanes(tab);
                    self.sendPtyResizeToFloatingPanes(tab);
                }
                self.renderToBus() catch {};
            },
            .toggle_pane_frames => {
                if (self.tab_manager.activeTab()) |tab| {
                    tab.toggleFrames();
                    // Frame visibility changes the content area (2 cells/rows),
                    // so recompute the layout and tell the PTYs their new size.
                    const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
                    tab.resize(self.cols, pane_rows);
                    self.sendPtyResizeToAllPanes(tab);
                }
                self.renderToBus() catch {};
            },
            .toggle_active_sync_tab => {
                if (self.tab_manager.activeTab()) |tab| {
                    tab.synced = !tab.synced;
                    if (tab.synced) {
                        const sync_name = std.fmt.allocPrint(self.allocator, "{s} (sync)", .{tab.name}) catch return;
                        tab.setName(sync_name);
                    } else {
                        if (std.mem.endsWith(u8, tab.name, " (sync)")) {
                            const base = tab.name[0 .. tab.name.len - " (sync)".len];
                            tab.setName(base);
                        }
                    }
                }
                self.renderToBus() catch {};
            },
            .toggle_explorer => {
                const tab = self.tab_manager.activeTab() orelse return;
                if (tab.paneIdForRole(EXPLORER_ROLE)) |pid| {
                    if (tab.active_pane_id == pid) {
                        // Focused explorer: hide it again. Never close the
                        // tab's only pane (that would end the session).
                        if (tab.totalPaneCount() <= 1) {
                            self.showStatusHint(" Explorer is the only pane ");
                            return;
                        }
                        if (tab.floating_grid.getIndexByPaneId(pid)) |fi| {
                            tab.floating_grid.closePane(fi);
                            tab.refocusAfterFloatingPaneClosed(pid);
                        } else {
                            tab.exitFullscreen();
                            tab.tiled_grid.closePane(pid);
                            if (tab.active_pane_id == pid) {
                                tab.active_pane_id = tab.tiled_grid.focused_pane_id;
                            }
                            self.refreshTiledAfterPaneClose(tab);
                        }
                        _ = self.bus.senders.sendToPty(.{ .close_pane = .{ .pane_id = pid } }) catch {};
                    } else {
                        // Focus the existing explorer, promoting it when it is
                        // a hidden stack sibling.
                        const old_tab_id = tab.id;
                        const old_pane_id = tab.active_pane_id;
                        tab.setActivePane(pid);
                        tab.tiled_grid.ensureFocusedPaneVisible();
                        self.settleModeAfterFocusChange(old_tab_id, old_pane_id, 0);
                    }
                    self.renderToBus() catch {};
                    return;
                }

                // No explorer in this tab yet. Refuse early (before
                // allocating the payload) when the tab is already full.
                if (self.paneLimitReached(tab)) return;
                // Give `zeg edit --stacked --target-role editor` a pane to
                // stack on so Enter in the explorer opens files even without
                // an IDE-style layout.
                if (tab.paneIdForRole("editor") == null) {
                    if (tab.active_pane_id) |pid| tab.setRole("editor", pid);
                }
                const cwd = if (tab.getActivePane()) |pane|
                    (if (pane.grid.cwd) |c| c else null)
                else
                    null;
                const command = explorerCommandAlloc(self.allocator) orelse return;
                const pane_name = self.allocator.dupe(u8, "explorer") catch {
                    self.allocator.free(command);
                    return;
                };
                const cwd_owned: ?[]u8 = if (cwd) |c| (self.allocator.dupe(u8, c) catch null) else null;
                const role = self.allocator.dupe(u8, EXPLORER_ROLE) catch {
                    self.allocator.free(command);
                    self.allocator.free(pane_name);
                    if (cwd_owned) |c| self.allocator.free(c);
                    return;
                };
                // Reuse the regular tiled-pane path (layout recompute, PTY
                // spawn, resizes); it takes ownership of command/cwd/name/role.
                try self.handle(.{ .new_pane = .{
                    .pane_id = .{ .terminal = 0 },
                    .tab_id = tab.id,
                    .direction = .right,
                    .command = command,
                    .pane_name = pane_name,
                    .cwd = cwd_owned,
                    .close_on_exit = true,
                    .pane_role = role,
                } });
            },
            .pane_exit => |p| {
                const pid = p.pane_id;
                _ = self.bus.senders.sendToPty(.{ .close_pane = .{ .pane_id = pid } }) catch {};
                // A CLI client may be blocked on this pane's exit — notify it
                // when the unblock condition is met, then remove the entry.
                if (self.blocked_clients.fetchRemove(pid)) |blocked| {
                    const b = blocked.value;
                    const exit_status = p.exit_status orelse -1;
                    const cond = b.condition orelse .on_any_exit;
                    if (cond.isMet(exit_status)) {
                        _ = self.bus.senders.sendToServer(.{ .blocked_pane_exit = .{
                            .client_id = b.client_id,
                            .exit_code = exit_status,
                        } }) catch {};
                    } else {
                        // Condition not met — unblock anyway with the exit code
                        // so the CLI client doesn't hang forever.
                        _ = self.bus.senders.sendToServer(.{ .blocked_pane_exit = .{
                            .client_id = b.client_id,
                            .exit_code = exit_status,
                        } }) catch {};
                    }
                }
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    // Command pane that should be held: keep the pane visible with
                    // an exit notice (zeg default). `--close-on-exit` panes and
                    // plain shells fall through to the close path below.
                    if (tab.getPane(pid)) |pane| {
                        if (pane.is_command_pane and !pane.close_on_exit) {
                            pane.writeExitNotice(p.exit_status);
                            self.renderToBus() catch {};
                            return;
                        }
                    }
                    // Floating pane: shell exit fully removes the pane so a fresh
                    // one is spawned next time toggle_floating_panes is used.
                    if (tab.floating_grid.getIndexByPaneId(pid)) |fi| {
                        tab.floating_grid.closePane(fi);
                        tab.refocusAfterFloatingPaneClosed(pid);
                        self.renderToBus() catch {};
                        return;
                    }
                    if (self.tab_manager.tabs.items.len <= 1 and tab.tiled_grid.pane_count <= 1) {
                        // Last pane in last tab: clear the pane's grid so
                        // exit messages are never visible, then kill the session.
                        // The PTY process is already dead (pane_exit from reader
                        // thread). The server sends exit(normal) to all connected
                        // clients (restoring their terminals) and shuts down, so
                        // zeg ls will not show a dead session.
                        if (tab.getPane(pid)) |pane| pane.clear();
                        _ = self.bus.senders.sendToServer(.kill_session) catch {};
                        return;
                    } else {
                        const old_tab_id = tab.id;
                        const old_pane_id = tab.active_pane_id;
                        const is_last_in_tab = tab.tiled_grid.pane_count <= 1;
                        tab.tiled_grid.closePane(pid);
                        if (is_last_in_tab) {
                            self.tab_manager.removeTabByPaneId(pid);
                            if (self.tab_manager.activeTab()) |active_tab| {
                                self.resizeTabAndNotify(active_tab);
                            }
                        } else {
                            if (tab.active_pane_id == pid) {
                                tab.active_pane_id = tab.tiled_grid.focused_pane_id;
                            }
                            self.refreshTiledAfterPaneClose(tab);
                        }
                        self.settleModeAfterFocusChange(old_tab_id, old_pane_id, 0);
                    }
                }
                self.renderToBus() catch {};
            },
            .close_focus => {
                if (self.tab_manager.activeTab()) |tab| {
                    const pane_id = tab.active_pane_id;
                    // Floating pane: close it from the floating grid.
                    if (pane_id) |pid| {
                        if (tab.floating_grid.getIndexByPaneId(pid)) |fi| {
                            tab.floating_grid.closePane(fi);
                            tab.refocusAfterFloatingPaneClosed(pid);
                            _ = self.bus.senders.sendToPty(.{ .close_pane = .{
                                .pane_id = pid,
                            } }) catch {};
                            self.renderToBus() catch {};
                            return;
                        }
                    }
                    if (tab.tiled_grid.pane_count <= 1) {
                        // Last pane — quit instead of closing
                        _ = self.bus.senders.sendToServer(.kill_session) catch {};
                        return;
                    }
                    const old_pane_id = tab.active_pane_id;
                    tab.exitFullscreen();
                    tab.closeFocusedPane();
                    if (pane_id) |pid| {
                        _ = self.bus.senders.sendToPty(.{ .close_pane = .{
                            .pane_id = pid,
                        } }) catch {};
                    }
                    self.settleModeAfterFocusChange(tab.id, old_pane_id, 0);
                    self.refreshTiledAfterPaneClose(tab);
                }
                self.renderToBus() catch {};
            },
            // Tab navigation from the TAB menu keeps that menu open so h/l and
            // the tab-number keys keep cycling; from a pane-bound mode
            // (SCROLL/SEARCH/...) the switch lands in NORMAL.
            .go_to_next_tab => |p| {
                const old_tab_id = if (self.tab_manager.activeTab()) |tab| tab.id else null;
                const old_pane_id = if (self.tab_manager.activeTab()) |tab| tab.active_pane_id else null;
                self.tab_manager.nextTab();
                self.resizeActiveTabIfNeeded();
                self.settleModeAfterFocusChange(old_tab_id, old_pane_id, p.client_id);
                self.clear_screen_on_next_render = true;
                self.renderToBus() catch {};
            },
            .go_to_previous_tab => |p| {
                const old_tab_id = if (self.tab_manager.activeTab()) |tab| tab.id else null;
                const old_pane_id = if (self.tab_manager.activeTab()) |tab| tab.active_pane_id else null;
                self.tab_manager.previousTab();
                self.resizeActiveTabIfNeeded();
                self.settleModeAfterFocusChange(old_tab_id, old_pane_id, p.client_id);
                self.clear_screen_on_next_render = true;
                self.renderToBus() catch {};
            },
            .go_to_tab => |p| {
                const old_tab_id = if (self.tab_manager.activeTab()) |tab| tab.id else null;
                const old_pane_id = if (self.tab_manager.activeTab()) |tab| tab.active_pane_id else null;
                self.tab_manager.switchTab(p.tab_index);
                self.resizeActiveTabIfNeeded();
                self.settleModeAfterFocusChange(old_tab_id, old_pane_id, p.client_id);
                self.clear_screen_on_next_render = true;
                self.renderToBus() catch {};
            },
            .go_to_tab_by_id => |p| {
                const old_tab_id = if (self.tab_manager.activeTab()) |tab| tab.id else null;
                const old_pane_id = if (self.tab_manager.activeTab()) |tab| tab.active_pane_id else null;
                self.tab_manager.switchTabById(p.tab_id);
                self.resizeActiveTabIfNeeded();
                self.settleModeAfterFocusChange(old_tab_id, old_pane_id, p.client_id);
                self.clear_screen_on_next_render = true;
                self.renderToBus() catch {};
            },
            .go_to_tab_name => |p| {
                // Owned by the producer (route/server/plugin host).
                defer if (p.name.len > 0) self.allocator.free(p.name);
                const old_tab_id = if (self.tab_manager.activeTab()) |tab| tab.id else null;
                const old_pane_id = if (self.tab_manager.activeTab()) |tab| tab.active_pane_id else null;
                self.tab_manager.switchTabByName(p.name, p.create) catch {};
                self.resizeActiveTabIfNeeded();
                self.settleModeAfterFocusChange(old_tab_id, old_pane_id, p.client_id);
                self.clear_screen_on_next_render = true;
                self.renderToBus() catch {};
            },
            .toggle_tab => |p| {
                // Toggle to the previously focused tab. TAB mode stays open so
                // the menu keeps cycling; pane-bound modes return to NORMAL.
                const old_tab_id = if (self.tab_manager.activeTab()) |tab| tab.id else null;
                const old_pane_id = if (self.tab_manager.activeTab()) |tab| tab.active_pane_id else null;
                _ = self.tab_manager.toggleTab();
                self.resizeActiveTabIfNeeded();
                self.settleModeAfterFocusChange(old_tab_id, old_pane_id, p.client_id);
                self.clear_screen_on_next_render = true;
                self.renderToBus() catch {};
            },
            .close_tab => |p| {
                if (self.tab_manager.tabs.items.len <= 1) {
                    // Last tab — quit instead of closing
                    _ = self.bus.senders.sendToServer(.kill_session) catch {};
                    return;
                }
                const old_tab_id = if (self.tab_manager.activeTab()) |tab| tab.id else null;
                const old_pane_id = if (self.tab_manager.activeTab()) |tab| tab.active_pane_id else null;
                // Stop this tab's PTY panes before closeActiveTab() frees them.
                if (self.tab_manager.activeTab()) |tab| self.closeTabPanes(tab);
                self.tab_manager.closeActiveTab();
                self.resizeActiveTabIfNeeded();
                self.settleModeAfterFocusChange(old_tab_id, old_pane_id, p.client_id);
                self.clear_screen_on_next_render = true;
                self.renderToBus() catch {};
            },
            .new_tab => |p| {
                // `tab_name` is owned by the sender (route/server); Tab.init
                // makes its own copy.
                defer if (p.tab_name) |n| self.allocator.free(n);
                if (self.tabLimitReached()) {
                    if (p.layout_kdl) |kdl| self.allocator.free(kdl);
                    return;
                }
                const old_tab_id = if (self.tab_manager.activeTab()) |tab| tab.id else null;
                const old_pane_id = if (self.tab_manager.activeTab()) |tab| tab.active_pane_id else null;
                const tab_name = p.tab_name orelse "";
                const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
                self.tab_manager.newTabWithPane(self.cols, pane_rows, tab_name) catch {};
                self.settleModeAfterFocusChange(old_tab_id, old_pane_id, p.client_id);
                self.clear_screen_on_next_render = true;
                if (self.tab_manager.activeTab()) |tab| {
                    if (p.layout_kdl) |kdl| {
                        // Layout-driven tab: apply the KDL pane tree over the fresh
                        // tab. The layout replaces the whole tree, so the default
                        // pane created above disappears with it; its PTY (spawned
                        // only if the tab was already resized) is closed below.
                        defer self.allocator.free(kdl);
                        const default_pane_id: ?u32 = if (tab.tiled_grid.getPane(1) != null) 1 else null;
                        var applier = LayoutApplier.init(tab, self.allocator, self.tab_manager.next_pane_id);
                        applier.applyLayout(kdl) catch {
                            applier.deinit();
                            self.renderToBus() catch {};
                            return;
                        };
                        self.tab_manager.next_pane_id = applier.next_pane_id;
                        applier.deinit();

                        if (default_pane_id) |default_pid| {
                            _ = self.bus.senders.sendToPty(.{ .close_pane = .{ .pane_id = default_pid } }) catch {};
                            tab.tiled_grid.closePane(default_pid);
                        }
                        tab.active_pane_id = tab.tiled_grid.focused_pane_id;

                        // Spawn PTY processes for all layout-created terminal panes.
                        var rects: [MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
                        const rect_count2 = tab.tiled_grid.collectPaneRects(&rects);
                        for (rects[0..rect_count2]) |rect| {
                            const rect_pane_id = rect.pane.id();
                            if (rect.pane != .terminal) continue;
                            _ = self.bus.senders.sendToPty(.{ .new_pane = .{
                                .pane_id = rect_pane_id,
                                .tab_id = tab.id,
                                .pid = 0,
                                .fd = -1,
                                .cols = @intCast(rect.cols -| 2),
                                .rows = @intCast(rect.rows -| 2),
                            } }) catch {};
                        }
                    } else if (tab.getActivePane()) |pane| {
                        pane.is_command_pane = p.command != null;
                        pane.close_on_exit = p.close_on_exit;
                        if (p.cwd) |cwd| pane.grid.setCwd(cwd);
                        if (p.blocked_client_id) |bcid| {
                            self.blocked_clients.put(pane.id, .{
                                .client_id = bcid,
                                .condition = p.unblock_condition orelse .on_any_exit,
                            }) catch {};
                        }
                        // Pass actual pane dimensions to forkpty so the shell's
                        // initial prompt uses the correct width from the start.
                        _ = self.bus.senders.sendToPty(.{ .new_pane = .{
                            .pane_id = pane.id,
                            .tab_id = tab.id,
                            .pid = 0,
                            .fd = -1,
                            .cols = @intCast(pane.grid.cols),
                            .rows = @intCast(pane.grid.rows),
                            .command = p.command,
                            .cwd = p.cwd,
                            .command_owned = p.command != null,
                            .cwd_owned = p.cwd != null,
                        } }) catch {};
                    }
                }
                self.renderToBus() catch {};
            },
            .move_tab => |p| {
                if (self.tab_manager.tabCount() > 1) {
                    const dir: @import("thread_bus.zig").Direction = @fromBackingInt(@intCast(@backingInt(p.direction)));
                    self.tab_manager.moveTab(dir);
                }
            },
            .detach => {
                // A plugin/CLI detach leaves the session running, so drop any
                // menu mode first (same reason as route.zig's detach action):
                // the next attach must start from NORMAL instead of resuming
                // the SESSION menu, where a plain `d` would detach again.
                self.setModeFromScreen(.normal, 0);
                _ = self.bus.senders.sendToServer(.{ .detach_session = .{ .client_ids = &.{} } }) catch {};
            },
            .quit => {
                self.running = false;
            },
            .switch_to_mode => |p| {
                const prev_mode = self.mode;
                // Confirming the search prompt with no text cannot search for
                // anything, so it stays in the scrollback browser: an empty
                // query lands in SCROLL, not SEARCH. The route thread already
                // published `.search` (shared_mode + client update) when the
                // Enter key was dispatched, so both are corrected here — the
                // next keystroke and the bottom bar must use SCROLL.
                var target = p.mode;
                if (target == .search and prev_mode == .enter_search) {
                    target = self.resolveSearchConfirm(target, prev_mode, p.client_id);
                }
                self.mode = target;

                // Search input buffer management — must run BEFORE rename init
                // so that leaving search mode restores the pane title before
                // rename mode reads it (otherwise 🔍 leaks into the rename buffer).
                if (self.mode == .enter_search) {
                    if (prev_mode != .enter_search) {
                        // Entering enter_search: start with empty buffer
                        self.search_buffer.clearRetainingCapacity();
                    }
                } else if (prev_mode == .enter_search) {
                    if (self.mode == .search) {
                        // Confirmed: apply buffer to active pane's search
                        self.applySearchBufferToActivePane();
                        self.renderToBus() catch {};
                    }
                    // Leaving enter_search: clear buffer
                    self.search_buffer.clearRetainingCapacity();
                    // Restore saved title if we had been in search mode before
                    // re-entering enter_search (e.g. .search → s → enter_search → Esc)
                    if (self.mode != .search) {
                        if (self.saved_pane_title) |t| {
                            if (self.tab_manager.activeTab()) |tab| {
                                if (tab.getActivePane()) |pane| {
                                    pane.setTitle(t);
                                    pane.search_state.active = false;
                                    pane.search_state.results.clearRetainingCapacity();
                                    self.renderToBus() catch {};
                                }
                            }
                            self.allocator.free(t);
                            self.saved_pane_title = null;
                        }
                    }
                } else if (prev_mode == .search and self.mode != .search and self.mode != .enter_search) {
                    // Leaving search mode: restore saved pane title and clear highlights
                    if (self.saved_pane_title) |t| {
                        if (self.tab_manager.activeTab()) |tab| {
                            if (tab.getActivePane()) |pane| {
                                pane.setTitle(t);
                                pane.search_state.active = false;
                                pane.search_state.results.clearRetainingCapacity();
                                self.renderToBus() catch {};
                            }
                        }
                        self.allocator.free(t);
                        self.saved_pane_title = null;
                    }
                }

                // Rename input buffer management
                if (self.mode == .rename_tab or self.mode == .rename_pane or self.mode == .session_title) {
                    if (prev_mode != .rename_tab and prev_mode != .rename_pane and prev_mode != .session_title) {
                        // Entering rename mode: initialize buffer with current name.
                        self.export_pending = false;
                        self.rename_input.clearRetainingCapacity();
                        if (self.mode == .session_title) {
                            if (self.session_title) |title| {
                                self.rename_input.appendSlice(self.allocator, title) catch {};
                            }
                        } else if (self.mode == .rename_tab) {
                            if (self.tab_manager.activeTab()) |tab| {
                                self.rename_input.appendSlice(self.allocator, tab.name) catch {};
                            }
                        } else {
                            if (self.tab_manager.activeTab()) |tab| {
                                if (tab.getActivePane()) |pane| {
                                    self.rename_input.appendSlice(self.allocator, pane.title) catch {};
                                }
                            }
                        }
                    }
                } else if (prev_mode == .rename_tab or prev_mode == .rename_pane or prev_mode == .session_title) {
                    // Leaving rename mode: clear buffer and the export flag
                    self.rename_input.clearRetainingCapacity();
                    self.export_pending = false;
                }

                if (self.mode == .copy and prev_mode != .copy) {
                    if (self.tab_manager.activeTab()) |tab| {
                        if (tab.getActivePane()) |pane| {
                            // Start at the top-left of the visible window so the
                            // reversed cursor is immediately visible.
                            pane.copyCursorInit();
                        }
                    }
                }
                if (prev_mode == .copy and self.mode != .copy) {
                    if (self.tab_manager.activeTab()) |tab| {
                        if (tab.getActivePane()) |pane| {
                            pane.copyCursorClear();
                            pane.selection = null;
                        }
                    }
                }
                // When leaving pane mode for normal mode (ESC), hide floating
                // panes so the user returns to the tiled grid cleanly.
                // Skip when the mode switch was triggered by an action that
                // creates/shows floating panes (e.g. w/e keys) — those set
                // suppress_floating_hide to prevent the immediate hide.
                if (prev_mode == .pane and self.mode == .normal and !self.suppress_floating_hide) {
                    if (self.tab_manager.activeTab()) |tab| {
                        tab.hideFloatingPanes();
                    }
                }
                self.suppress_floating_hide = false;
                // Notify plugins so status bar updates mode indicator + keybind hints.
                const mode_str = std.fmt.allocPrint(self.allocator, "mode:{s}", .{@tagName(self.mode)}) catch {
                    self.renderToBus() catch {};
                    return;
                };
                defer self.allocator.free(mode_str);
                var plugin_iter = self.plugin_pane_map.keyIterator();
                while (plugin_iter.next()) |plugin_id| {
                    const per_plugin = self.allocator.dupe(u8, mode_str) catch continue;
                    _ = self.bus.senders.sendToPlugin(.{ .update = .{
                        .plugin_id = plugin_id.*,
                        .bytes = per_plugin,
                        .should_free = true,
                    } }) catch {
                        self.allocator.free(per_plugin);
                    };
                }
                self.renderToBus() catch {};
            },
            .write => |w| {
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.synced) {
                        // Sync mode: broadcast input to all terminal panes in the tab.
                        var rects_buf: [MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
                        const rect_count = tab.tiled_grid.collectPaneRects(&rects_buf);
                        for (rects_buf[0..rect_count]) |rect| {
                            switch (rect.pane) {
                                .terminal => |tp| {
                                    tp.scrollToBottom();
                                    // Each PTY write crosses another channel and is
                                    // freed there, so give every pane its own copy.
                                    const copy = self.allocator.dupe(u8, w.bytes) catch continue;
                                    _ = self.bus.senders.sendToPty(.{ .write_to_pane_id = .{
                                        .pane_id = tp.id,
                                        .bytes = copy,
                                        .free_after_use = true,
                                    } }) catch {
                                        self.allocator.free(copy);
                                    };
                                },
                                .plugin => {},
                            }
                        }
                    } else if (tab.getActivePane()) |pane| {
                        pane.scrollToBottom();
                        const result = self.bus.senders.sendToPty(.{ .write_to_pane_id = .{
                            .pane_id = pane.id,
                            .bytes = w.bytes,
                            .free_after_use = w.free_after_use,
                        } });
                        if (result) |_| {} else |_| {}
                    }
                    // In the synced branch the bytes were only referenced by
                    // the per-pane copies; release the route-owned original.
                    if (tab.synced and w.free_after_use) self.allocator.free(w.bytes);
                }
            },
            .write_chars => |w| {
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.synced) {
                        var rects_buf: [MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
                        const rect_count = tab.tiled_grid.collectPaneRects(&rects_buf);
                        for (rects_buf[0..rect_count]) |rect| {
                            switch (rect.pane) {
                                .terminal => |tp| {
                                    tp.scrollToBottom();
                                    const copy = self.allocator.dupe(u8, w.chars) catch continue;
                                    _ = self.bus.senders.sendToPty(.{ .write_to_pane_id = .{
                                        .pane_id = tp.id,
                                        .bytes = copy,
                                        .free_after_use = true,
                                    } }) catch {
                                        self.allocator.free(copy);
                                    };
                                },
                                .plugin => {},
                            }
                        }
                    } else if (tab.getActivePane()) |pane| {
                        pane.scrollToBottom();
                        if (self.allocator.dupe(u8, w.chars)) |copy| {
                            _ = self.bus.senders.sendToPty(.{ .write_to_pane_id = .{
                                .pane_id = pane.id,
                                .bytes = copy,
                                .free_after_use = true,
                            } }) catch {
                                self.allocator.free(copy);
                            };
                        } else |_| {}
                    }
                }
                if (w.free_after_use) self.allocator.free(w.chars);
            },
            .paste => |p| {
                // Forward the pasted text to the target pane(s). When the pane's
                // application enabled bracketed paste (`CSI ? 2004 h`), wrap the
                // content in ESC[200~ ... ESC[201~ so multi-line pastes are not
                // executed line by line.
                if (p.pane_id) |target_pid| {
                    if (self.tab_manager.getTabByPaneId(target_pid)) |tab| {
                        if (tab.getPane(target_pid)) |tp| {
                            self.sendPasteToPane(tp, p.chars);
                        }
                    }
                } else if (self.tab_manager.activeTab()) |tab| {
                    if (tab.synced) {
                        var rects_buf: [MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
                        const rect_count = tab.tiled_grid.collectPaneRects(&rects_buf);
                        for (rects_buf[0..rect_count]) |rect| {
                            switch (rect.pane) {
                                .terminal => |tp| self.sendPasteToPane(tp, p.chars),
                                .plugin => {},
                            }
                        }
                    } else if (tab.getActivePane()) |pane| {
                        self.sendPasteToPane(pane, p.chars);
                    }
                }
                if (p.free_after_use) self.allocator.free(p.chars);
            },
            .search => |s| {
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.getActivePane()) |pane| {
                        if (pane.search_state.active) {
                            switch (s.direction) {
                                .down, .right => pane.search_state.nextResult(),
                                .up, .left => pane.search_state.previousResult(),
                                .stacked => {},
                            }
                            if (pane.search_state.getCurrentResult()) |result| {
                                pane.scrollToSearchResult(result);
                            }
                            if (self.mode == .search) {
                                self.updateSearchTitle(pane);
                                self.renderToBus() catch {};
                            }
                        }
                    }
                }
            },
            .search_input => |p| {
                // Owned by the route/server side (shared allocator); copied into the
                // search buffer below. Empty payloads may be static literals.
                defer if (p.input.len > 0) self.allocator.free(p.input);
                if (self.mode == .enter_search) {
                    // Buffer mode: accumulate characters; stop blinking on input.
                    // Ignore empty payloads and drop control characters /
                    // escape sequences: only printable text belongs in the
                    // single-line search prompt.
                    if (p.input.len > 0) {
                        utils.data.appendPrintableInput(&self.search_buffer, self.allocator, p.input);
                    }
                    self.renderToBus() catch {};
                } else {
                    // Incremental mode: apply characters directly to pane search.
                    if (self.tab_manager.activeTab()) |tab| {
                        if (tab.getActivePane()) |pane| {
                            pane.search_state.setQuery(p.input, &pane.grid) catch {};
                            if (pane.search_state.getCurrentResult()) |result| {
                                pane.scrollToSearchResult(result);
                            }
                        }
                    }
                }
            },
            .search_toggle_option => |p| {
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.getActivePane()) |pane| {
                        switch (p.option) {
                            .case_sensitivity => pane.search_state.case_sensitive = !pane.search_state.case_sensitive,
                            .whole_word => {
                                if (pane.search_state.regex_available) {
                                    pane.search_state.whole_word = !pane.search_state.whole_word;
                                    if (pane.search_state.whole_word) {
                                        pane.search_state.regex = false;
                                    }
                                }
                            },
                            .regex => {
                                if (pane.search_state.regex_available) {
                                    pane.search_state.regex = !pane.search_state.regex;
                                    if (pane.search_state.regex) {
                                        pane.search_state.whole_word = false;
                                    }
                                }
                            },
                        }
                        // Re-run search with toggled option
                        pane.search_state.reRunSearch(&pane.grid);
                        if (self.mode == .search) {
                            self.updateSearchTitle(pane);
                            self.renderToBus() catch {};
                        }
                    }
                }
            },
            .toggle_mouse_mode => {
                self.applyMouseMode(!self.mouse_mode_active);
            },
            .expand_status_main => self.expandStatusMain(),
            .expand_status_hints => self.expandStatusHints(),
            .cycle_status_expansion => self.cycleStatusExpansion(),
            .collapse_status_expansion => self.collapseStatusExpansion(),
            .set_config_option => |p| {
                defer self.allocator.free(p.key);
                defer self.allocator.free(p.value);
                self.applyRuntimeOption(p.key, p.value);
            },
            .tab_name_input => |p| {
                // Append to the rename buffer for inline editing (capped at
                // MAX_TITLE_CHARS); Enter commits the name.
                defer if (p.input.len > 0) self.allocator.free(p.input);
                utils.data.appendTitle(&self.rename_input, self.allocator, p.input);
                self.renderToBus() catch {};
            },
            .undo_rename_tab => {
                if (self.tab_manager.activeTab()) |tab| tab.undoRename();
                self.rename_input.clearRetainingCapacity();
                self.renderToBus() catch {};
            },
            .pane_name_input => |p| {
                // Append to the rename buffer for inline editing (capped at
                // MAX_TITLE_CHARS); Enter commits the name. In export mode the
                // buffer holds a file path instead, so it allows longer input
                // and ignores control characters.
                defer if (p.input.len > 0) self.allocator.free(p.input);
                if (self.mode == .rename_pane and self.export_pending) {
                    // Normal inline editing: typed characters are appended to
                    // the suggested name (Backspace deletes the last one).
                    appendExportFileName(&self.rename_input, self.allocator, p.input);
                } else {
                    utils.data.appendTitle(&self.rename_input, self.allocator, p.input);
                }
                self.renderToBus() catch {};
            },
            .start_pane_export => {
                // The PANE menu's `e` binding switched to rename_pane first so
                // the typed text reuses the inline input buffer; here we mark
                // the prompt as an export prompt and clear the pane title that
                // the mode transition pre-filled.
                if (self.mode == .rename_pane) {
                    self.export_pending = true;
                    self.rename_input.clearRetainingCapacity();
                    // Suggest "<pane title>.txt"; the user can edit it (typed
                    // characters append, Backspace deletes) or accept it with
                    // Enter.
                    if (self.tab_manager.activeTab()) |tab| {
                        if (tab.getActivePane()) |pane| {
                            if (defaultExportFileName(self.allocator, pane.title, pane.id)) |name| {
                                defer self.allocator.free(name);
                                appendExportFileName(&self.rename_input, self.allocator, name);
                            } else |_| {}
                        }
                    }
                    self.renderToBus() catch {};
                }
            },
            .session_title_input => |p| {
                // Append to the session-title buffer (SESSION menu `t`), capped
                // at MAX_TITLE_CHARS characters. Owned by this thread.
                defer self.allocator.free(p.input);
                utils.data.appendTitle(&self.rename_input, self.allocator, p.input);
                self.renderToBus() catch {};
            },
            .session_title => |p| {
                // Take ownership of the chrome display title from the server.
                if (self.session_title) |old| self.allocator.free(old);
                self.session_title = if (p.title.len > 0) p.title else blk: {
                    self.allocator.free(p.title);
                    break :blk null;
                };
                self.renderToBus() catch {};
            },
            .show_status_hint => |p| {
                defer if (p.text.len > 0) self.allocator.free(p.text);
                self.showStatusHintCopyFor(p.duration_ms, p.text);
            },
            .undo_rename_pane => {
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.getActivePane()) |pane| pane.undoRename();
                }
            },
            .rename_terminal_pane => |p| {
                // `name` is owned by the producer (route/server/plugin host).
                defer if (p.name.len > 0) self.allocator.free(p.name);
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.getPane(p.pane_id)) |pane| pane.setTitle(p.name);
                }
            },
            .new_floating_pane => |p| {
                defer if (p.open_path) |path| self.allocator.free(path);
                if (self.tab_manager.activeTab()) |tab| {
                    if (self.paneLimitReached(tab)) return;
                    const old_tab_id = tab.id;
                    const old_pane_id = tab.active_pane_id;
                    if (tab.floating_grid.normalPaneCount() >= MAX_FLOATING_PANES_PER_TAB) {
                        // The hint alone is not actionable when the existing
                        // floating panes are hidden: reveal them too, so the
                        // user actually sees the panes blocking the new one
                        // (and can close one). showFloatingPanes() also
                        // moves focus onto a floating pane, which keeps the
                        // renderer's hideUnpinned() from hiding them again.
                        if (!tab.areFloatingPanesVisible()) tab.showFloatingPanes();
                        // The keybinding ends with SwitchToMode "Normal", which
                        // would hide the panes we just revealed (PANE mode).
                        self.suppress_floating_hide = true;
                        self.showStatusHint(" Floating pane limit reached: max 4 per tab ");
                        return;
                    }
                    // Ctrl+Alt+F explicitly creates a floating pane, so reveal
                    // any hidden old floating panes too: the new pane is then
                    // added (and drawn) on top of the full floating set.
                    tab.floating_grid.showAll();
                    const pane_id = self.tab_manager.allocatePaneId();
                    const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
                    var fcols: usize = @min(@max(self.cols * 60 / 100, 20), 120);
                    var frows: usize = @min(@max(pane_rows * 60 / 100, 5), 32);
                    var base_fx: usize = (self.cols -| fcols) / 2;
                    var base_fy: usize = (pane_rows -| frows) / 2;
                    // Explicit geometry (`zeg run --floating --width/--height/--x/--y`)
                    // overrides the centered default.
                    if (p.coordinates) |c| {
                        if (c.width) |w| fcols = @min(coordToSize(w, self.cols), self.cols);
                        if (c.height) |h| frows = @min(coordToSize(h, pane_rows), pane_rows);
                        if (c.x) |x| base_fx = @min(coordToSize(x, self.cols), self.cols -| fcols);
                        if (c.y) |y| base_fy = @min(coordToSize(y, pane_rows), pane_rows -| frows);
                    }
                    fcols = @max(fcols, 3);
                    frows = @max(frows, 3);
                    // Cascade each new floating pane down/right so several
                    // panes stay distinguishable instead of exactly
                    // overlapping. Use 2 cells on a normal-sized window when
                    // there is room for the maximum number of floating panes
                    // at that spacing; in small windows fall back to 1 cell so
                    // the panes do not drift off-screen. Clamp so the pane
                    // remains fully on screen.
                    const avail_x = self.cols -| fcols;
                    const avail_y = pane_rows -| frows;
                    const small_window = self.cols < 80 or self.rows < 18;
                    const cascade_step: usize = if (!small_window and avail_x >= 6 and avail_y >= 6) 2 else 1;
                    const cascade = tab.floating_grid.panes.items.len *| cascade_step;
                    const fx = @min(base_fx +| cascade, self.cols -| fcols);
                    const fy = @min(base_fy +| cascade, pane_rows -| frows);
                    // Save old pane's mode before transferring focus.
                    // Remember the tiled pane to return to when floating panes
                    // are hidden; do not overwrite it with another float.
                    if (tab.active_pane_id) |prev| {
                        if (tab.tiled_grid.containsPane(prev)) tab.previous_active_pane_id = prev;
                    }
                    tab.newFloatingPane(fcols, frows, fx, fy, pane_id) catch return;
                    if (p.coordinates) |c| {
                        if (c.pinned) |pinned| {
                            if (tab.floating_grid.getIndexByPaneId(pane_id)) |fi| {
                                tab.floating_grid.setPinned(fi, pinned);
                            }
                        }
                    }
                    if (tab.getPane(pane_id)) |tp| {
                        tp.is_command_pane = p.command != null;
                        tp.close_on_exit = p.close_on_exit;
                        if (p.cwd) |cwd| tp.grid.setCwd(cwd);
                        if (p.blocked_client_id) |bcid| {
                            self.blocked_clients.put(pane_id, .{
                                .client_id = bcid,
                                .condition = p.unblock_condition orelse .on_any_exit,
                            }) catch {};
                        }
                        if (p.pane_name) |nm| {
                            tp.setTitle(nm);
                            self.allocator.free(nm);
                        }
                        if (p.open_path) |path| tp.setOpenedFile(path);
                    }
                    // Focus via setActivePane so the new pane is at the top of
                    // the z-order (append already puts it last; this keeps the
                    // "focus = raise" invariant in one place).
                    tab.setActivePane(pane_id);
                    self.settleModeAfterFocusChange(old_tab_id, old_pane_id, p.client_id);
                    _ = self.bus.senders.sendToPty(.{ .new_pane = .{
                        .pane_id = pane_id,
                        .tab_id = tab.id,
                        .pid = 0,
                        .fd = -1,
                        .cols = @intCast(fcols -| 2),
                        .rows = @intCast(frows -| 2),
                        .command = p.command,
                        .cwd = p.cwd,
                        .command_owned = p.command != null,
                        .cwd_owned = p.cwd != null,
                    } }) catch {};
                }
                self.suppress_floating_hide = true;
                self.renderToBus() catch {};
            },
            .toggle_floating_panes => {
                if (self.tab_manager.activeTab()) |tab| {
                    // Cycling existing floating panes adds none; only refuse
                    // when this press would create a brand-new floating pane.
                    if (tab.floating_grid.panes.items.len == 0 and self.paneLimitReached(tab)) return;
                    const old_tab_id = tab.id;
                    const old_pane_id = tab.active_pane_id;
                    const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
                    const pid = self.tab_manager.allocatePaneId();
                    if (tab.cycleFloatingPanes(self.cols, pane_rows, pid)) |npid| {
                        self.spawnFloatingPanePty(tab, npid);
                    }
                    self.settleModeAfterFocusChange(old_tab_id, old_pane_id, 0);
                }
                // Prevent the subsequent SwitchToMode "Normal" from hiding
                // the floating pane we just created (keybinding: w→{ToggleFloatingPanes; SwitchToMode "Normal"}).
                self.suppress_floating_hide = true;
                self.renderToBus() catch {};
            },
            .show_floating_panes => |p| {
                const tab = if (p.tab_id) |tid| self.tab_manager.getTabById(tid) else self.tab_manager.activeTab();
                if (tab) |t| t.showFloatingPanes();
                self.renderToBus() catch {};
            },
            .hide_floating_panes => |p| {
                const tab = if (p.tab_id) |tid| self.tab_manager.getTabById(tid) else self.tab_manager.activeTab();
                if (tab) |t| t.hideFloatingPanes();
                self.renderToBus() catch {};
            },
            .toggle_floating_visibility => |p| {
                const tab = if (p.tab_id) |tid| self.tab_manager.getTabById(tid) else self.tab_manager.activeTab();
                if (tab) |t| {
                    // Ctrl+F with no floating panes creates one (like Alt+F).
                    if (t.floating_grid.panes.items.len == 0 and self.paneLimitReached(t)) return;
                    const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
                    const pid = self.tab_manager.allocatePaneId();
                    if (t.toggleFloatingVisibility(self.cols, pane_rows, pid)) |npid| {
                        self.spawnFloatingPanePty(t, npid);
                    }
                }
                self.renderToBus() catch {};
            },
            .toggle_floating_tile => |p| {
                const tab = if (p.tab_id) |tid| self.tab_manager.getTabById(tid) else self.tab_manager.activeTab();
                if (tab) |t| {
                    const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
                    if (t.toggleFloatingTile(self.cols, pane_rows)) {
                        self.sendPtyResizeToFloatingPanes(t);
                    }
                }
                self.renderToBus() catch {};
            },
            .toggle_pane_embed_or_floating => {
                if (self.tab_manager.activeTab()) |tab| {
                    tab.exitFullscreen();
                    tab.toggleEmbedOrFloating();
                    self.resizeTabAndNotify(tab);
                }
                self.suppress_floating_hide = true;
                self.renderToBus() catch {};
            },
            .write_character => |w| {
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.synced) {
                        var rects_buf: [MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
                        const rect_count = tab.tiled_grid.collectPaneRects(&rects_buf);
                        for (rects_buf[0..rect_count]) |rect| {
                            switch (rect.pane) {
                                .terminal => |tp| {
                                    tp.scrollToBottom();
                                    _ = self.bus.senders.sendToPty(.{ .write_to_pane_id = .{
                                        .pane_id = tp.id,
                                        .bytes = w.bytes,
                                    } }) catch {};
                                },
                                .plugin => {},
                            }
                        }
                    } else if (tab.getActivePane()) |pane| {
                        pane.scrollToBottom();
                        _ = self.bus.senders.sendToPty(.{ .write_to_pane_id = .{
                            .pane_id = pane.id,
                            .bytes = w.bytes,
                        } }) catch {};
                    }
                }
            },
            .focus_next_pane => |p| {
                if (self.tab_manager.activeTab()) |tab| {
                    const old_tab_id = tab.id;
                    const old_pane_id = tab.active_pane_id;
                    tab.exitFullscreen();
                    // Alt+P cycles normal (tiled) panes. Hide any floating
                    // panes first so focus visibly returns to the tiled area.
                    if (tab.areFloatingPanesVisible()) tab.hideFloatingPanes();
                    tab.focusNext();
                    self.settleModeAfterFocusChange(old_tab_id, old_pane_id, p.client_id);
                }
                self.renderToBus() catch {};
            },
            .focus_previous_pane => |p| {
                if (self.tab_manager.activeTab()) |tab| {
                    const old_tab_id = tab.id;
                    const old_pane_id = tab.active_pane_id;
                    tab.exitFullscreen();
                    tab.focusPrevious();
                    self.settleModeAfterFocusChange(old_tab_id, old_pane_id, p.client_id);
                }
                self.renderToBus() catch {};
            },
            .focus_next_in_stack => |p| {
                if (self.tab_manager.activeTab()) |tab| {
                    const old_tab_id = tab.id;
                    const old_pane_id = tab.active_pane_id;
                    _ = tab.focusNextInStack();
                    self.settleModeAfterFocusChange(old_tab_id, old_pane_id, p.client_id);
                }
                self.renderToBus() catch {};
            },
            .focus_previous_in_stack => |p| {
                if (self.tab_manager.activeTab()) |tab| {
                    const old_tab_id = tab.id;
                    const old_pane_id = tab.active_pane_id;
                    _ = tab.focusPreviousInStack();
                    self.settleModeAfterFocusChange(old_tab_id, old_pane_id, p.client_id);
                }
                self.renderToBus() catch {};
            },
            .add_red_pane_frame_color_override => |p| {
                for (p.pane_ids) |pid| {
                    const text_owned = if (p.text.len > 0) self.allocator.dupe(u8, p.text) catch return else null;
                    self.pane_frame_colors.put(pid, .{ .color = "red", .text = text_owned }) catch {
                        if (text_owned) |t| self.allocator.free(t);
                    };
                }
            },
            .add_highlight_pane_frame_color_override => |p| {
                for (p.pane_ids) |pid| {
                    const text_owned = if (p.text.len > 0) self.allocator.dupe(u8, p.text) catch return else null;
                    self.pane_frame_colors.put(pid, .{ .color = "yellow", .text = text_owned }) catch {
                        if (text_owned) |t| self.allocator.free(t);
                    };
                }
            },
            .clear_pane_frame_color_override => |p| {
                for (p.pane_ids) |pid| {
                    if (self.pane_frame_colors.getPtr(pid)) |entry| {
                        self.allocator.free(entry.color);
                        if (entry.text) |t| self.allocator.free(t);
                    }
                    _ = self.pane_frame_colors.remove(pid);
                }
            },
            .serialize_layout_for_resurrection => {
                self.saveSessionToDisk();
            },
            .set_tab_bell_flash => |p| {
                // Bell flash is rendered by status-bar plugin when it observes tab activity
                _ = p;
            },

            // Input mode / dialog actions
            .copy => {
                // Clipboard copy — copy selection text to system clipboard
                const tab = self.tab_manager.activeTab() orelse return;
                const pane = tab.getActivePane() orelse return;
                const sel = if (pane.selection) |*s| s else return;
                if (!sel.active) return;

                const text = sel.getSelectedText(&pane.grid, self.allocator) catch return;
                defer self.allocator.free(text);

                if (text.len == 0) return;

                self.copySelectionText(text);

                // Clear the selection after copying
                pane.selection = null;
                self.renderToBus() catch {};
            },
            .show_help => |p| {
                _ = p;
                self.showHelpPane();
            },
            .escape => |p| {
                _ = p;
                self.handleEscape();
            },
            .flash_menu_title => {
                const now = monotonicMs();
                self.menu_flash_start_ms = now;
                self.menu_title_flash_until_ms = now + MENU_FLASH_DURATION_MS;
                self.refreshHintDeadline();
                self.renderToBus() catch {};
            },
            .confirm => |p| {
                if (self.mode == .session_title) {
                    const typed = self.rename_input.toOwnedSlice(self.allocator) catch return;
                    // Empty input clears the title (chrome falls back to the
                    // bare session name); otherwise cap at MAX_TITLE_CHARS.
                    const capped = utils.data.truncateTitle(std.mem.trim(u8, typed, " "));
                    const title = self.allocator.dupe(u8, capped) catch {
                        self.allocator.free(typed);
                        self.mode = .session;
                        self.renderToBus() catch {};
                        return;
                    };
                    self.allocator.free(typed);
                    self.mode = .normal;
                    // Ownership passes to the server, which echoes it back for
                    // the chrome (single owner, so nothing is freed twice).
                    _ = self.bus.senders.sendToServer(.{ .set_session_title = .{ .title = title } }) catch {
                        self.allocator.free(title);
                    };
                    self.renderToBus() catch {};
                } else if (self.mode == .rename_tab) {
                    const name = self.rename_input.toOwnedSlice(self.allocator) catch return;
                    if (name.len > 0) {
                        if (self.tab_manager.activeTab()) |tab| tab.setName(utils.data.truncateTitle(name));
                    }
                    self.allocator.free(name);
                    // Confirming a tab rename leaves the TAB menu and returns
                    // to NORMAL (matching the route thread's mode transition).
                    self.mode = .normal;
                    self.renderToBus() catch {};
                } else if (self.mode == .rename_pane and self.export_pending) {
                    self.finishPaneExport();
                } else if (self.mode == .rename_pane) {
                    const name = self.rename_input.toOwnedSlice(self.allocator) catch return;
                    if (name.len > 0) {
                        if (self.tab_manager.activeTab()) |tab| {
                            if (tab.getActivePane()) |pane| pane.setTitle(utils.data.truncateTitle(name));
                        }
                    }
                    self.allocator.free(name);
                    self.mode = .pane;
                    self.renderToBus() catch {};
                } else if (self.mode == .enter_search) {
                    // A config that uses `Confirm;` in the search prompt instead
                    // of `SwitchToMode "Search"` must behave like Enter: apply
                    // the query and enter SEARCH, or stay in SCROLL when the
                    // query is empty.
                    self.mode = self.resolveSearchConfirm(.search, .enter_search, p.client_id);
                    if (self.mode == .search) self.applySearchBufferToActivePane();
                    self.search_buffer.clearRetainingCapacity();
                    self.renderToBus() catch {};
                } else {
                    self.mode = utils.data.InputMode.normal;
                    self.renderToBus() catch {};
                }
            },
            .deny => {
                self.rename_input.clearRetainingCapacity();
                self.export_pending = false;
                self.mode = utils.data.InputMode.normal;
                self.renderToBus() catch {};
            },
            .rename_backspace => {
                if (self.mode == .enter_search) {
                    if (self.search_buffer.items.len > 0) {
                        var end = self.search_buffer.items.len - 1;
                        if (end > 0) {
                            while (end > 0 and self.search_buffer.items[end] & 0xC0 == 0x80) {
                                end -= 1;
                            }
                        }
                        self.search_buffer.shrinkRetainingCapacity(end);
                    }
                } else {
                    if (self.rename_input.items.len > 0) {
                        // Remove last UTF-8 codepoint (handle multi-byte chars)
                        var end = self.rename_input.items.len - 1;
                        if (end > 0) {
                            while (end > 0 and self.rename_input.items[end] & 0xC0 == 0x80) {
                                end -= 1;
                            }
                        }
                        self.rename_input.shrinkRetainingCapacity(end);
                    }
                }
                self.renderToBus() catch {};
            },

            // Layout swap actions — toggle root split direction
            .previous_swap_layout => {
                if (self.tab_manager.activeTab()) |tab| tab.swapLayout();
            },
            .next_swap_layout => {
                if (self.tab_manager.activeTab()) |tab| tab.swapLayout();
            },

            // Close a specific terminal pane by ID
            .close_terminal_pane => |p| {
                if (self.tab_manager.activeTab()) |tab| {
                    const old_pane_id = tab.active_pane_id;
                    if (tab.active_pane_id == p.pane_id) {
                        tab.closeFocusedPane();
                    } else {
                        tab.closeFocusedPane(); // fallback
                    }
                    _ = self.bus.senders.sendToPty(.{ .close_pane = .{
                        .pane_id = p.pane_id,
                    } }) catch {};
                    self.settleModeAfterFocusChange(tab.id, old_pane_id, p.client_id);
                    self.refreshTiledAfterPaneClose(tab);
                    self.renderToBus() catch {};
                }
            },

            // Borderless pane toggling
            .toggle_pane_borderless => |p| {
                if (self.tab_manager.activeTab()) |tab| {
                    tab.tiled_grid.togglePaneBorderless(p.pane_id);
                }
            },
            .set_pane_borderless => |p| {
                if (self.tab_manager.activeTab()) |tab| {
                    tab.tiled_grid.setPaneBorderless(p.pane_id, p.borderless);
                }
            },

            // Focus a specific pane by ID
            .focus_pane_with_id => |p| {
                var changed = false;
                if (self.tab_manager.activeTab()) |tab| {
                    const old_tab_id = tab.id;
                    const old_pane_id = tab.active_pane_id;
                    tab.setActivePane(p.pane_id);
                    self.settleModeAfterFocusChange(old_tab_id, old_pane_id, p.client_id);
                    changed = true;
                }
                // Repaint so the hardware cursor moves to the newly focused
                // pane without waiting for unrelated PTY output.
                if (changed) self.renderToBus() catch {};
            },

            .apply_kdl_layout => |kdl_bytes| {
                defer self.allocator.free(kdl_bytes);
                self.applyLayoutToActiveTab(kdl_bytes, .runtime) catch {};
            },

            // IPC queries — use Stringify.valueAlloc for JSON serialization
            .query_tab_names => |q| {
                const TabSummary = struct { id: usize, position: usize, name: []const u8, active: bool };
                var summaries: [64]TabSummary = undefined;
                var count: usize = 0;
                const active_id = if (self.tab_manager.activeTab()) |t| t.id else 0;
                for (self.tab_manager.tabs.items) |*t| {
                    if (count >= summaries.len) break;
                    summaries[count] = .{ .id = t.id, .position = t.position, .name = t.name, .active = t.id == active_id };
                    count += 1;
                }
                const data = std.json.Stringify.valueAlloc(self.allocator, summaries[0..count], .{}) catch return;
                _ = self.bus.senders.sendToServer(.{ .query_response = .{ .client_id = q.client_id, .data = data } }) catch {
                    self.allocator.free(data);
                };
                _ = self.bus.senders.sendToServer(.{ .unblock_input_thread = .{ .client_id = q.client_id } }) catch {};
            },
            .list_tabs => |q| {
                const TabInfo = struct {
                    id: usize,
                    position: usize,
                    name: []const u8,
                    active: bool,
                    is_fullscreen_active: bool,
                    is_sync_panes_active: bool,
                    are_floating_panes_visible: bool,
                    tiled_panes_count: usize,
                    floating_panes_count: usize,
                    viewport_rows: usize,
                    viewport_columns: usize,
                    selectable_tiled_panes_count: usize,
                    selectable_floating_panes_count: usize,
                };
                var infos: [64]TabInfo = undefined;
                var count: usize = 0;
                const active_id = if (self.tab_manager.activeTab()) |t| t.id else 0;
                for (self.tab_manager.tabs.items) |*t| {
                    if (count >= infos.len) break;
                    var rects: [MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
                    const rect_count = t.tiled_grid.collectPaneRects(&rects);
                    infos[count] = .{
                        .id = t.id,
                        .position = t.position,
                        .name = t.name,
                        .active = t.id == active_id,
                        .is_fullscreen_active = t.tiled_grid.fullscreen_pane_id != null or t.floating_grid.isAnyFullscreen(),
                        .is_sync_panes_active = t.synced,
                        .are_floating_panes_visible = t.floating_grid.isAnyVisible(),
                        .tiled_panes_count = rect_count,
                        .floating_panes_count = t.floating_grid.panes.items.len,
                        .viewport_rows = self.rows -| CHROME_HEIGHT,
                        .viewport_columns = self.cols,
                        .selectable_tiled_panes_count = rect_count,
                        .selectable_floating_panes_count = t.floating_grid.panes.items.len,
                    };
                    count += 1;
                }

                if (q.output_json) {
                    const data = std.json.Stringify.valueAlloc(self.allocator, infos[0..count], .{ .whitespace = .indent_2 }) catch return;
                    _ = self.bus.senders.sendToServer(.{ .query_response = .{ .client_id = q.client_id, .data = data } }) catch {
                        self.allocator.free(data);
                    };
                } else {
                    // Plain-text table, column selection mirrors `zeg action list-tabs`
                    const show_all = q.show_all;
                    const show_state = q.show_state or show_all;
                    const show_dimensions = q.show_dimensions or show_all;
                    const show_panes = q.show_panes or show_all;
                    _ = q.show_layout; // layout name not tracked yet — column omitted
                    var buf: std.ArrayList(u8) = .empty;
                    defer buf.deinit(self.allocator);

                    try buf.appendSlice(self.allocator, "TAB_ID  POSITION  NAME");
                    if (show_state) try buf.appendSlice(self.allocator, "  ACTIVE  FULLSCREEN  SYNC  FLOATS_VIS");
                    if (show_dimensions) try buf.appendSlice(self.allocator, "  ROWS  COLS");
                    if (show_panes) try buf.appendSlice(self.allocator, "  TILED  FLOATING");
                    try buf.append(self.allocator, '\n');

                    for (infos[0..count]) |ti| {
                        try buf.print(self.allocator, "{d}  {d}  {s}", .{ ti.id, ti.position, ti.name });
                        if (show_state) {
                            try buf.print(self.allocator, "  {s}  {s}  {s}  {s}", .{
                                if (ti.active) "true" else "false",
                                if (ti.is_fullscreen_active) "true" else "false",
                                if (ti.is_sync_panes_active) "true" else "false",
                                if (ti.are_floating_panes_visible) "true" else "false",
                            });
                        }
                        if (show_dimensions) {
                            try buf.print(self.allocator, "  {d}  {d}", .{ ti.viewport_rows, ti.viewport_columns });
                        }
                        if (show_panes) {
                            try buf.print(self.allocator, "  {d}  {d}", .{ ti.tiled_panes_count, ti.floating_panes_count });
                        }
                        try buf.append(self.allocator, '\n');
                    }
                    const data = try buf.toOwnedSlice(self.allocator);
                    _ = self.bus.senders.sendToServer(.{ .query_response = .{ .client_id = q.client_id, .data = data } }) catch {
                        self.allocator.free(data);
                    };
                }
                _ = self.bus.senders.sendToServer(.{ .unblock_input_thread = .{ .client_id = q.client_id } }) catch {};
            },
            .list_panes => |q| {
                const PaneEntry = struct {
                    id: u32,
                    is_plugin: bool,
                    is_focused: bool,
                    is_fullscreen: bool,
                    is_floating: bool,
                    is_suppressed: bool,
                    title: []const u8,
                    exited: bool,
                    exit_status: ?i32,
                    is_held: bool,
                    pane_x: usize,
                    pane_content_x: usize,
                    pane_y: usize,
                    pane_content_y: usize,
                    pane_rows: usize,
                    pane_content_rows: usize,
                    pane_columns: usize,
                    pane_content_columns: usize,
                    terminal_command: ?[]const u8,
                    plugin_url: ?[]const u8,
                    is_selectable: bool,
                    tab_id: usize,
                    tab_position: usize,
                    tab_name: []const u8,
                    pane_command: ?[]const u8,
                    pane_cwd: ?[]const u8,
                };
                var panes: [128]PaneEntry = undefined;
                var count: usize = 0;
                const active_id = if (self.tab_manager.activeTab()) |t| t.id else 0;
                for (self.tab_manager.tabs.items) |*t| {
                    if (count >= panes.len) break;
                    const is_active_tab = t.id == active_id;
                    // Tiled panes
                    var rects: [MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
                    const rect_count = t.tiled_grid.collectPaneRects(&rects);
                    for (rects[0..rect_count]) |*r| {
                        if (count >= panes.len) break;
                        const p_id: u32 = r.pane.id();
                        const is_terminal = r.pane == .terminal;
                        const p_title: []const u8 = switch (r.pane) {
                            .terminal => |tp| tp.title,
                            .plugin => |pp| pp.pane_title,
                        };
                        const fadj: usize = if (t.tiled_grid.framesVisible() and !r.borderless) 2 else 0;
                        panes[count] = .{
                            .id = p_id,
                            .is_plugin = !is_terminal,
                            .is_focused = is_active_tab and t.active_pane_id != null and t.active_pane_id.? == p_id,
                            .is_fullscreen = t.tiled_grid.fullscreen_pane_id == p_id,
                            .is_floating = false,
                            .is_suppressed = false,
                            .title = p_title,
                            .exited = false,
                            .exit_status = null,
                            .is_held = false,
                            .pane_x = r.x,
                            .pane_content_x = r.x +| 1,
                            .pane_y = r.y +| 1,
                            .pane_content_y = r.y +| 1,
                            .pane_rows = r.rows,
                            .pane_content_rows = if (r.rows > fadj) r.rows - fadj else r.rows,
                            .pane_columns = r.cols,
                            .pane_content_columns = if (r.cols > fadj) r.cols - fadj else r.cols,
                            .terminal_command = null,
                            .plugin_url = null,
                            .is_selectable = true,
                            .tab_id = t.id,
                            .tab_position = t.position,
                            .tab_name = t.name,
                            .pane_command = null,
                            .pane_cwd = null,
                        };
                        count += 1;
                    }
                    // Floating panes
                    for (t.floating_grid.panes.items) |*fp| {
                        if (count >= panes.len) break;
                        const p_id: u32 = fp.pane.id;
                        const fadj: usize = 2;
                        panes[count] = .{
                            .id = p_id,
                            .is_plugin = false,
                            .is_focused = is_active_tab and t.active_pane_id != null and t.active_pane_id.? == p_id,
                            .is_fullscreen = fp.fullscreen,
                            .is_floating = true,
                            .is_suppressed = !fp.visible,
                            .title = fp.pane.title,
                            .exited = false,
                            .exit_status = null,
                            .is_held = false,
                            .pane_x = fp.x,
                            .pane_content_x = fp.x +| 1,
                            .pane_y = fp.y +| 1,
                            .pane_content_y = fp.y +| 1,
                            .pane_rows = fp.rows,
                            .pane_content_rows = if (fp.rows > fadj) fp.rows - fadj else fp.rows,
                            .pane_columns = fp.cols,
                            .pane_content_columns = if (fp.cols > fadj) fp.cols - fadj else fp.cols,
                            .terminal_command = null,
                            .plugin_url = null,
                            .is_selectable = true,
                            .tab_id = t.id,
                            .tab_position = t.position,
                            .tab_name = t.name,
                            .pane_command = null,
                            .pane_cwd = null,
                        };
                        count += 1;
                    }
                }

                if (q.output_json) {
                    const data = std.json.Stringify.valueAlloc(self.allocator, panes[0..count], .{ .whitespace = .indent_2 }) catch return;
                    _ = self.bus.senders.sendToServer(.{ .query_response = .{ .client_id = q.client_id, .data = data } }) catch {
                        self.allocator.free(data);
                    };
                } else {
                    // Plain-text table mirroring `zeg action list-panes` columns
                    const show_all = q.show_all;
                    const show_tab = q.show_tab or show_all;
                    const show_command = q.show_command or show_all;
                    const show_state = q.show_state or show_all;
                    const show_geometry = q.show_geometry or show_all;
                    var buf: std.ArrayList(u8) = .empty;
                    defer buf.deinit(self.allocator);

                    var header: std.ArrayList([]const u8) = .empty;
                    defer header.deinit(self.allocator);
                    if (show_tab) {
                        try header.append(self.allocator, "TAB_ID");
                        try header.append(self.allocator, "TAB_NAME");
                    }
                    try header.append(self.allocator, "PANE_ID");
                    try header.append(self.allocator, "TYPE");
                    try header.append(self.allocator, "TITLE");
                    if (show_command) {
                        try header.append(self.allocator, "COMMAND");
                        try header.append(self.allocator, "CWD");
                    }
                    if (show_state) {
                        try header.append(self.allocator, "FOCUSED");
                        try header.append(self.allocator, "FLOATING");
                        try header.append(self.allocator, "EXITED");
                    }
                    if (show_geometry) {
                        try header.append(self.allocator, "X");
                        try header.append(self.allocator, "Y");
                        try header.append(self.allocator, "ROWS");
                        try header.append(self.allocator, "COLS");
                    }
                    // `std.mem.join` returns an owned allocation; copy it into
                    // `buf` and free it (leaking it would leak once per query).
                    const header_line = std.mem.join(self.allocator, "  ", header.items) catch return;
                    defer self.allocator.free(header_line);
                    try buf.appendSlice(self.allocator, header_line);
                    try buf.append(self.allocator, '\n');

                    for (panes[0..count]) |pe| {
                        if (show_tab) {
                            try buf.print(self.allocator, "{d}  {s}  ", .{ pe.tab_id, pe.tab_name });
                        }
                        try buf.print(self.allocator, "{d}  {s}  {s}", .{
                            pe.id,
                            if (pe.is_plugin) "plugin" else "terminal",
                            pe.title,
                        });
                        if (show_command) {
                            try buf.print(self.allocator, "  {s}  {s}", .{
                                pe.pane_command orelse pe.terminal_command orelse pe.plugin_url orelse "-",
                                pe.pane_cwd orelse "-",
                            });
                        }
                        if (show_state) {
                            try buf.print(self.allocator, "  {s}  {s}  {s}", .{
                                if (pe.is_focused) "true" else "false",
                                if (pe.is_floating) "true" else "false",
                                if (pe.exited) "true" else "false",
                            });
                        }
                        if (show_geometry) {
                            try buf.print(self.allocator, "  {d}  {d}  {d}  {d}", .{
                                pe.pane_x, pe.pane_y, pe.pane_rows, pe.pane_columns,
                            });
                        }
                        try buf.append(self.allocator, '\n');
                    }
                    const data = try buf.toOwnedSlice(self.allocator);
                    _ = self.bus.senders.sendToServer(.{ .query_response = .{ .client_id = q.client_id, .data = data } }) catch {
                        self.allocator.free(data);
                    };
                }
                _ = self.bus.senders.sendToServer(.{ .unblock_input_thread = .{ .client_id = q.client_id } }) catch {};
            },
            .list_clients => |q| {
                const ClientSummary = struct { id: ClientId, cols: usize, rows: usize };
                var clients: [64]ClientSummary = undefined;
                var count: usize = 0;
                var iter = self.clients.iterator();
                while (iter.next()) |entry| {
                    if (count >= clients.len) break;
                    clients[count] = .{ .id = entry.key_ptr.*, .cols = entry.value_ptr.cols, .rows = entry.value_ptr.rows };
                    count += 1;
                }
                const data = std.json.Stringify.valueAlloc(self.allocator, clients[0..count], .{}) catch return;
                _ = self.bus.senders.sendToServer(.{ .query_response = .{ .client_id = q.client_id, .data = data } }) catch {
                    self.allocator.free(data);
                };
                _ = self.bus.senders.sendToServer(.{ .unblock_input_thread = .{ .client_id = q.client_id } }) catch {};
            },
            .current_tab_info => |q| {
                if (self.tab_manager.activeTab()) |tab| {
                    const info = struct {
                        id: usize,
                        position: usize,
                        name: []const u8,
                        active: bool,
                        pane_count: usize,
                        floating_pane_count: usize,
                        is_fullscreen_active: bool,
                        is_sync_panes_active: bool,
                        are_floating_panes_visible: bool,
                    }{
                        .id = tab.id,
                        .position = tab.position,
                        .name = tab.name,
                        .active = true,
                        .pane_count = tab.tiled_grid.pane_count,
                        .floating_pane_count = tab.floating_grid.panes.items.len,
                        .is_fullscreen_active = tab.tiled_grid.fullscreen_pane_id != null or tab.floating_grid.isAnyFullscreen(),
                        .is_sync_panes_active = tab.synced,
                        .are_floating_panes_visible = tab.floating_grid.isAnyVisible(),
                    };
                    const data = std.json.Stringify.valueAlloc(self.allocator, info, .{ .whitespace = .indent_2 }) catch return;
                    _ = self.bus.senders.sendToServer(.{ .query_response = .{ .client_id = q.client_id, .data = data } }) catch {
                        self.allocator.free(data);
                    };
                } else {
                    const data = std.json.Stringify.valueAlloc(self.allocator, "{}", .{}) catch return;
                    _ = self.bus.senders.sendToServer(.{ .query_response = .{ .client_id = q.client_id, .data = data } }) catch {
                        self.allocator.free(data);
                    };
                }
                _ = self.bus.senders.sendToServer(.{ .unblock_input_thread = .{ .client_id = q.client_id } }) catch {};
            },
            .are_floating_panes_visible => |q| {
                const tab = if (q.tab_id) |tid| self.tab_manager.getTabById(tid) else self.tab_manager.activeTab();
                const visible = if (tab) |t|
                    t.floating_grid.isAnyVisible()
                else
                    false;
                const resp = struct { visible: bool }{ .visible = visible };
                const data = std.json.Stringify.valueAlloc(self.allocator, resp, .{}) catch return;
                _ = self.bus.senders.sendToServer(.{ .query_response = .{ .client_id = q.client_id, .data = data } }) catch {
                    self.allocator.free(data);
                };
                _ = self.bus.senders.sendToServer(.{ .unblock_input_thread = .{ .client_id = q.client_id } }) catch {};
            },

            // Mouse event — handle text selection or forward to PTY
            .mouse_event => |m| {
                // With `mouse_mode false` the client turns host mouse reporting
                // off, so the terminal handles selection natively and normally
                // no events arrive. Ignore injected/stale ones: chrome clicks
                // are disabled too, otherwise the terminal would have to keep
                // reporting and native selection would stop working.
                if (!self.mouse_mode_active) return;

                // Release events must always reset drag state, even if the
                // mouse is outside any pane or on a frame border.
                if (std.mem.eql(u8, m.event_kind, "release")) {
                    // A selection drag ends: copy from the pane where the press
                    // started, even when the pointer is released outside it
                    // (common for small floating panes). Floating drag/resize is
                    // applied live by the motion handlers, so it must not be
                    // treated as a selection.
                    const had_selection = self.mouse_left_held and self.mouse_press_pane_id != 0;
                    const had_floating_drag = self.floating_drag_state != null;
                    const had_resize = self.mouse_resize_state != null;
                    self.mouse_left_held = false;
                    self.mouse_word_select = false;
                    self.mouse_scroll_cooldown = 0;
                    self.mouse_resize_state = null;
                    self.floating_drag_state = null;
                    // A stacked-pane title click already re-rendered on the
                    // press; swallow the matching release so the whole frame
                    // is not painted a second time (title/index flicker).
                    if (self.stack_title_click_active) {
                        self.stack_title_click_active = false;
                        return;
                    }
                    if (had_selection and !had_floating_drag and !had_resize) {
                        if (self.tab_manager.activeTab()) |tab| {
                            if (tab.getPane(self.mouse_press_pane_id)) |tp| {
                                tp.scroll_offset = self.mouse_press_scroll_offset;
                                self.copyMouseSelection(tp);
                                self.renderToBus() catch {};
                            }
                        }
                        self.mouse_press_pane_id = 0;
                        return;
                    }
                } else if (std.mem.eql(u8, m.event_kind, "press")) {
                    // A new press ends any pending title click; motion events
                    // between press and release must not clear it.
                    self.stack_title_click_active = false;
                }
                // Track mouse position and motion time for hover detection
                self.mouse_screen_x = m.x -| 1;
                self.mouse_screen_y = m.y -| 1;
                self.mouse_has_position = true;
                self.mouse_last_move_ms = monotonicMs();
                if (self.tab_manager.activeTab()) |tab| {
                    // Terminal SGR mouse coordinates are 1-based; convert to
                    // 0-based for internal pane layout math.
                    const scr_x = m.x -| 1;
                    const scr_y = m.y -| 1;
                    const pane_y_offset: usize = 1; // skip tab bar (row 0 in 0-based)

                    // Tab bar mouse clicks (row 0)
                    if (scr_y == 0) {
                        if (std.mem.eql(u8, m.event_kind, "press") and m.left) {
                            var tab_names = std.ArrayList([]const u8).empty;
                            defer tab_names.deinit(self.allocator);
                            for (self.tab_manager.tabs.items) |*t| {
                                tab_names.append(self.allocator, t.name) catch {};
                            }
                            // Match the rendered tab bar layout (see renderToBus):
                            // fullscreen pane appends "(FULLSCREEN)" to the tab name.
                            var fs_title: ?[]const u8 = null;
                            defer if (fs_title) |t| self.allocator.free(t);
                            if (tab.tiled_grid.fullscreen_pane_id != null and
                                self.tab_manager.active_tab_idx < tab_names.items.len)
                            {
                                const idx = self.tab_manager.active_tab_idx;
                                fs_title = std.fmt.allocPrint(self.allocator, "{s} (FULLSCREEN)", .{tab_names.items[idx]}) catch null;
                                if (fs_title) |t| tab_names.items[idx] = t;
                            }
                            const tb = TabBar{
                                .tabs = tab_names.items,
                                .active_idx = self.tab_manager.active_tab_idx,
                                .session_name = self.getSessionName(),
                                .session_title = self.session_title,
                            };
                            if (tb.tabIndexAtCol(scr_x, self.cols)) |clicked_idx| {
                                if (clicked_idx != self.tab_manager.active_tab_idx) {
                                    const old_tab_id = if (self.tab_manager.activeTab()) |t| t.id else null;
                                    const old_pane_id = if (self.tab_manager.activeTab()) |t| t.active_pane_id else null;
                                    self.tab_manager.switchTab(clicked_idx);
                                    self.resizeActiveTabIfNeeded();
                                    self.settleModeAfterFocusChange(old_tab_id, old_pane_id, m.client_id);
                                    self.clear_screen_on_next_render = true;
                                    self.renderToBus() catch {};
                                }
                            }
                        } else if (m.wheel_up) {
                            const next = @min(self.tab_manager.active_tab_idx + 1, self.tab_manager.tabs.items.len -| 1);
                            if (next != self.tab_manager.active_tab_idx) {
                                const old_tab_id = if (self.tab_manager.activeTab()) |t| t.id else null;
                                const old_pane_id = if (self.tab_manager.activeTab()) |t| t.active_pane_id else null;
                                self.tab_manager.switchTab(next);
                                self.resizeActiveTabIfNeeded();
                                self.settleModeAfterFocusChange(old_tab_id, old_pane_id, m.client_id);
                                self.clear_screen_on_next_render = true;
                                self.renderToBus() catch {};
                            }
                        } else if (m.wheel_down) {
                            const prev = self.tab_manager.active_tab_idx -| 1;
                            if (prev != self.tab_manager.active_tab_idx) {
                                const old_tab_id = if (self.tab_manager.activeTab()) |t| t.id else null;
                                const old_pane_id = if (self.tab_manager.activeTab()) |t| t.active_pane_id else null;
                                self.tab_manager.switchTab(prev);
                                self.resizeActiveTabIfNeeded();
                                self.settleModeAfterFocusChange(old_tab_id, old_pane_id, m.client_id);
                                self.clear_screen_on_next_render = true;
                                self.renderToBus() catch {};
                            }
                        }
                        return;
                    }

                    // Status bar (bottom row): clickable mode tiles and
                    // keybinding hints. Clicks are translated into the key
                    // chord the menu advertises and routed through the normal
                    // keybinding dispatcher (see ServerInstruction.status_bar_menu).
                    if (scr_y == self.rows -| 1) {
                        if (std.mem.eql(u8, m.event_kind, "press") and m.left) {
                            if (self.status_menu_layout.hit(scr_x)) |hit| {
                                switch (hit.target) {
                                    .key => |key| {
                                        // A menu click performs its action
                                        // immediately and ends any transient
                                        // ` CTRL + ` / ` ALT + ` expansion.
                                        self.collapseStatusExpansion();
                                        self.bus.senders.sendToServer(.{ .status_bar_menu = .{
                                            .client_id = m.client_id,
                                            .mode = @intCast(@backingInt(self.mode)),
                                            .key = key,
                                        } }) catch {};
                                    },
                                    .theme => |index| {
                                        // Apply the theme immediately, then leave
                                        // the picker through the same key path as
                                        // pressing Esc.
                                        self.collapseStatusExpansion();
                                        self.handle(.{ .set_ui_theme = .{
                                            .client_id = m.client_id,
                                            .index = index,
                                        } }) catch {};
                                        self.bus.senders.sendToServer(.{ .status_bar_menu = .{
                                            .client_id = m.client_id,
                                            .mode = @intCast(@backingInt(self.mode)),
                                            .key = "Esc",
                                        } }) catch {};
                                    },
                                    .expand_main => self.expandStatusMain(),
                                    .expand_alt => self.expandStatusHints(),
                                    // The `] SWITCH` menu tile: advance the
                                    // NORMAL -> CTRL -> ALT preview, exactly
                                    // like the `Ctrl+]` key.
                                    .cycle_menu => self.cycleStatusExpansion(),
                                    // The `q x2 DETACH` tile: detach only the
                                    // client that clicked (a double-tap is a
                                    // gesture, not a key, so it cannot be
                                    // routed through the keybinding table).
                                    // Leave NORMAL behind like route's detach,
                                    // because the session outlives clients.
                                    .detach => {
                                        self.collapseStatusExpansion();
                                        self.setModeFromScreen(.normal, m.client_id);
                                        _ = self.bus.senders.sendToServer(.{ .detach_client = m.client_id }) catch {};
                                    },
                                }
                            }
                        }
                        // The status bar owns this row: wheel/right/release
                        // events must not fall through to a pane underneath.
                        return;
                    }

                    const pane_info = findPaneAtScreenPos(tab, scr_x, scr_y, pane_y_offset);
                    if (pane_info) |info| {
                        // Pin toggle on floating pane title bar (top frame border)
                        // "[+]" or "[ ]" appears at the start of the title, at
                        // pane_left + 2 (after "┌─") through pane_left + 4 ("]").
                        if (info.on_frame and std.mem.eql(u8, m.event_kind, "press") and m.left) {
                            if (scr_y == info.rect.y + pane_y_offset) {
                                if (tab.floating_grid.getIndexByPaneId(info.rect.pane.id())) |fi| {
                                    if (scr_x >= info.rect.x + 2 and scr_x <= info.rect.x + 4) {
                                        const new_pinned = !tab.floating_grid.isPinned(fi);
                                        tab.floating_grid.setPinned(fi, new_pinned);
                                        if (new_pinned) {
                                            self.pinned_panes.put(info.rect.pane.id(), {}) catch {};
                                        } else {
                                            _ = self.pinned_panes.remove(info.rect.pane.id());
                                        }
                                        self.renderToBus() catch {};
                                        return;
                                    }
                                }
                            }
                        }

                        // Stacked pane title bar: clicking a tab focuses that
                        // pane; clicking the bar itself (filler dashes, `…`)
                        // advances to the next pane, like the old cycle
                        // behaviour.
                        if ((m.left or m.right) and
                            std.mem.eql(u8, m.event_kind, "press") and
                            scr_y == info.rect.y + pane_y_offset and
                            info.has_frame and
                            tab.tiled_grid.isVisiblePane(info.rect.pane.id()))
                        {
                            if (tab.tiled_grid.getStackInfo(info.rect.pane.id()) != null) {
                                const visible_id = info.rect.pane.id();
                                // Every pane of the stack has its own tab:
                                // clicking one focuses that pane. The spans come
                                // from the frame currently on screen (rebuilt on
                                // every render).
                                if (self.stack_tabs.hit(visible_id, scr_x)) |span| {
                                    const old_tab_id = tab.id;
                                    const old_pane_id = tab.active_pane_id;
                                    if (tab.focusStackIndex(visible_id, span.index)) {
                                        self.settleModeAfterFocusChange(old_tab_id, old_pane_id, m.client_id);
                                        self.stack_title_click_active = true;
                                        self.renderToBus() catch {};
                                    }
                                    return;
                                }
                                // Off the tabs (filler dashes, `…`): clicking
                                // the bar still cycles through the stack.
                                {
                                    const old_tab_id = tab.id;
                                    const old_pane_id = tab.active_pane_id;
                                    if (m.left) _ = tab.cycleStackById(visible_id, true);
                                    self.settleModeAfterFocusChange(old_tab_id, old_pane_id, m.client_id);
                                }
                                self.stack_title_click_active = true;
                                self.renderToBus() catch {};
                                return;
                            }
                        }

                        // Floating pane drag (resize or move) in progress
                        if (self.floating_drag_state != null) {
                            if (std.mem.eql(u8, m.event_kind, "motion")) {
                                self.handleFloatingDragMotion(tab, m, scr_x, scr_y) catch {};
                                return;
                            }
                            if (std.mem.eql(u8, m.event_kind, "release")) {
                                self.handleFloatingDragRelease(tab);
                                return;
                            }
                            return;
                        }

                        // Floating pane: frame border click starts resize, title bar starts move
                        if (std.mem.eql(u8, m.event_kind, "press") and m.left and info.on_frame) {
                            if (tab.floating_grid.getIndexByPaneId(info.rect.pane.id())) |_| {
                                self.tryStartFloatingPaneDrag(tab, info, scr_x, scr_y);
                                return;
                            }
                        }

                        // If we are in the middle of a mouse-driven resize, all
                        // motion and release events are handled by the resize
                        // state machine — intercept before the per-pane switch.
                        if (self.mouse_resize_state != null) {
                            if (std.mem.eql(u8, m.event_kind, "motion")) {
                                self.handleResizeMotion(tab, m, scr_x, scr_y) catch {};
                                return;
                            }
                            if (std.mem.eql(u8, m.event_kind, "release")) {
                                self.handleResizeRelease(tab);
                                return;
                            }
                            return;
                        }

                        // Frame border left-click starts a mouse resize drag.
                        if (std.mem.eql(u8, m.event_kind, "press") and m.left and info.on_frame) {
                            self.tryStartPaneResize(info, scr_x, scr_y);
                            return;
                        }

                        switch (info.rect.pane) {
                            .terminal => |pane_hit| {
                                var tp: *TerminalPane = pane_hit;
                                // If the application requested mouse events, encode
                                // and forward this one (using pane-content-relative
                                // coordinates). Events the negotiated tracking mode
                                // does not want fall through to our own handling.
                                if (tp.mouse_reporting) {
                                    const pressed_pane_id = tp.id;
                                    const focus_pane = std.mem.eql(u8, m.event_kind, "press") and m.left;
                                    if (self.encodeMouseEventForPane(tp, m, info.content_x, info.content_y)) |seq| {
                                        // Ownership of `seq` transfers to the PTY
                                        // thread, which frees it after writing —
                                        // freeing here would be a use-after-free.
                                        _ = self.bus.senders.sendToPty(.{ .write_to_pane_id = .{ .pane_id = pressed_pane_id, .bytes = seq, .free_after_use = true } }) catch {
                                            self.allocator.free(seq);
                                        };
                                        // Mouse-reporting apps (the file tree, vim,
                                        // etc.) still need click-to-focus: otherwise
                                        // keyboard input keeps going to the previous
                                        // pane after they are clicked.
                                        if (focus_pane) {
                                            const old_tab_id = tab.id;
                                            const old_pane_id = tab.active_pane_id;
                                            tab.setActivePane(pressed_pane_id);
                                            self.settleModeAfterFocusChange(old_tab_id, old_pane_id, m.client_id);
                                            self.renderToBus() catch {};
                                        }
                                        return;
                                    }
                                    if (!(m.wheel_up or m.wheel_down)) {
                                        if (focus_pane) {
                                            const old_tab_id = tab.id;
                                            const old_pane_id = tab.active_pane_id;
                                            tab.setActivePane(pressed_pane_id);
                                            self.settleModeAfterFocusChange(old_tab_id, old_pane_id, m.client_id);
                                            self.renderToBus() catch {};
                                        }
                                        return;
                                    }
                                }

                                // Alternate-screen (full-screen) apps scroll
                                // their own viewport on the wheel; we forward
                                // the wheel as arrow keys instead of moving our
                                // (non-existent) scrollback.
                                if (m.wheel_up or m.wheel_down) {
                                    if (tp.alt_screen_active) {
                                        self.fauxScrollAltScreen(tp, m.wheel_up, 3);
                                        return;
                                    }
                                    // Wheeling up over a pane opens the scroll
                                    // menu (bottom bar + scroll keys), exactly
                                    // like pressing the mode key.
                                    const entered = self.enterScrollModeFromWheel(m.wheel_up, m.client_id);
                                    // Normal scroll speed when wheel is over pane
                                    // content or frame border. Only repaint when the
                                    // view actually moved: at the top/bottom (or
                                    // with no scrollback) there is nothing to show,
                                    // and a full-frame repaint would just reposition
                                    // the host cursor (visible flicker).
                                    const before = tp.scroll_offset;
                                    if (m.wheel_up) tp.scrollUp(3);
                                    if (m.wheel_down) tp.scrollDown(3);
                                    const left_scroll = if (m.wheel_down) self.maybeLeaveScrollModeAtBottom(tp, m.client_id) else false;
                                    if (entered or left_scroll or tp.scroll_offset != before) self.renderToBus() catch {};
                                    return;
                                }

                                // Plain left-click on a detected URL/email opens
                                // it with the system default handler. Links are
                                // only active when the application has not taken
                                // over mouse reporting (checked above).
                                if (std.mem.eql(u8, m.event_kind, "press") and m.left) {
                                    if (linkHitForPane(tp, info)) |hit| {
                                        if (self.openLink(tp, hit, m.client_id)) return;
                                    }
                                }

                                // Text selection handling
                                if (std.mem.eql(u8, m.event_kind, "press") and m.left) {
                                    // Frame-border clicks are intercepted above.
                                    // Focus the pane under mouse. Navigation menus
                                    // (Pane/Resize/...) stay open; pane-bound modes
                                    // (Scroll/Search/Copy) end in NORMAL.
                                    const pressed_pane_id = tp.id;
                                    const old_tab_id = tab.id;
                                    const old_pane_id = tab.active_pane_id;
                                    tab.setActivePane(pressed_pane_id);
                                    self.settleModeAfterFocusChange(old_tab_id, old_pane_id, m.client_id);
                                    // Focus may raise a floating pane, which moves the
                                    // FloatingPane struct in the grid array. Re-fetch
                                    // the pointer before touching the grid/selection
                                    // (the old pointer is now dangling).
                                    tp = tab.getPane(pressed_pane_id) orelse return;
                                    // Calculate combined buffer position
                                    const total_rows = tp.grid.lines_above.items.len + tp.grid.viewport.items.len;
                                    const avail_rows = if (info.has_frame and info.rect.rows > 2) info.rect.rows - 2 else info.rect.rows;
                                    const scroll = tp.scroll_offset;
                                    const start_at = if (total_rows > avail_rows) (total_rows - avail_rows) -| scroll else 0;
                                    const combined_y = start_at +| info.content_y;
                                    const clamped_y = @min(combined_y, total_rows -| 1);
                                    // Clamp x to grid row bounds
                                    // Rows store no trailing padding, so clamp to the
                                    // pane's column count rather than to the row's
                                    // content width: clicking blank space still maps
                                    // to the clicked column.
                                    const clamped_x = @min(info.content_x, tp.grid.cols -| 1);
                                    // Defer selection creation until the mouse actually
                                    // moves — a click without drag should not select.
                                    self.mouse_press_x = clamped_x;
                                    self.mouse_press_y = clamped_y;
                                    self.mouse_press_pane_id = pressed_pane_id;
                                    self.mouse_press_scroll_offset = tp.scroll_offset;
                                    self.mouse_left_held = true;
                                    // Clear any previous selection and re-render.
                                    tp.selection = null;

                                    // Double-click: select the whole word. A word is
                                    // a run between whitespace/punctuation, including
                                    // CJK/fullwidth punctuation, so a Chinese clause
                                    // between `，。！？` is selected as one unit.
                                    self.mouse_word_select = false;
                                    if (self.recordClickForWordSelect(pressed_pane_id, clamped_x, clamped_y, monotonicMs())) {
                                        if (Selection.wordBoundsAt(&tp.grid, clamped_x, clamped_y)) |range| {
                                            var word_sel = Selection.init(range.start, clamped_y);
                                            word_sel.update(range.end, clamped_y);
                                            tp.selection = word_sel;
                                            self.mouse_word_select = true;
                                        }
                                    } else if (self.mouse_click_count >= 3) {
                                        // A triple click starts a fresh sequence.
                                        self.mouse_click_count = 0;
                                    }
                                    self.renderToBus() catch {};
                                } else if (std.mem.eql(u8, m.event_kind, "motion") and self.mouse_left_held) {
                                    // Double-click already selected the whole word;
                                    // dragging must not replace it with a character
                                    // range (release still copies it).
                                    if (self.mouse_word_select) return;
                                    // Ignore motion on the frame border or on a
                                    // different pane than the one we pressed on.
                                    if (info.on_frame) return;
                                    if (info.rect.pane.id() != self.mouse_press_pane_id) return;
                                    // Create the selection on first drag motion.
                                    if (tp.selection == null) {
                                        tp.selection = Selection.init(self.mouse_press_x, self.mouse_press_y);
                                    }
                                    if (tp.selection) |*sel| {
                                        if (sel.active) {
                                            const total_rows = tp.grid.lines_above.items.len + tp.grid.viewport.items.len;
                                            const avail_rows = if (info.has_frame and info.rect.rows > 2) info.rect.rows - 2 else info.rect.rows;

                                            // Auto-scroll when dragging near pane edges.
                                            // Scroll-up only fires when there is actual scrollback
                                            // content (scroll_offset < lines_above.items.len) — this
                                            // prevents meaningless scrolling on short pages.
                                            if (info.content_y == 0 or info.content_y >= avail_rows -| 1) {
                                                if (self.mouse_scroll_cooldown == 0) {
                                                    if (info.content_y == 0 and tp.scroll_offset < tp.grid.lines_above.items.len) {
                                                        tp.scrollUp(1);
                                                        self.mouse_scroll_cooldown = 4;
                                                    } else if (info.content_y >= avail_rows -| 1 and tp.scroll_offset > 0) {
                                                        tp.scrollDown(1);
                                                        self.mouse_scroll_cooldown = 4;
                                                    }
                                                } else {
                                                    self.mouse_scroll_cooldown -= 1;
                                                }
                                            } else {
                                                self.mouse_scroll_cooldown = 0;
                                            }

                                            // Recalculate combined buffer position AFTER potential scroll
                                            const start_at = if (total_rows > avail_rows) (total_rows - avail_rows) -| tp.scroll_offset else 0;
                                            const combined_y = start_at +| info.content_y;
                                            const clamped_y = @min(combined_y, total_rows -| 1);
                                            const clamped_x = @min(info.content_x, tp.grid.cols -| 1);
                                            sel.update(clamped_x, clamped_y);
                                            self.renderToBus() catch {};
                                        }
                                    }
                                } else if (std.mem.eql(u8, m.event_kind, "release")) {
                                    self.mouse_left_held = false;
                                    self.mouse_scroll_cooldown = 0;
                                    // Restore the pane's original scroll position
                                    // so the terminal cursor stays aligned with the
                                    // visible viewport after drag auto-scroll.
                                    tp.scroll_offset = self.mouse_press_scroll_offset;
                                    // A completed drag copies the selection and
                                    // clears it (matches zeg's copy-on-select).
                                    self.copyMouseSelection(tp);
                                    self.renderToBus() catch {};
                                } else if (std.mem.eql(u8, m.event_kind, "motion")) {
                                    // Pure hover motion (no button held) — trigger
                                    // throttled re-render for pane border color update.
                                    if (self.mouse_hover_cooldown == 0) {
                                        self.mouse_hover_cooldown = 3;
                                        self.renderToBus() catch {};
                                    } else {
                                        self.mouse_hover_cooldown -= 1;
                                    }
                                }
                            },
                            .plugin => {
                                // Plugin panes receive mouse events through the
                                // plugin API, not by writing SGR bytes to a PTY.
                            },
                        }
                    } else {
                        // Mouse outside any pane — handle active resize.
                        if (self.mouse_resize_state != null) {
                            if (std.mem.eql(u8, m.event_kind, "motion")) {
                                self.handleResizeMotion(tab, m, scr_x, scr_y) catch {};
                                return;
                            }
                            if (std.mem.eql(u8, m.event_kind, "release")) {
                                self.handleResizeRelease(tab);
                                return;
                            }
                        }
                        if (m.wheel_up or m.wheel_down) {
                            // Chrome area (tab bar, status bar) — scroll active pane
                            // at 1.5x speed so the user can scroll faster without
                            // having to aim precisely at the pane content area.
                            if (tab.getActivePane()) |tp| {
                                if (tp.alt_screen_active) {
                                    self.fauxScrollAltScreen(tp, m.wheel_up, 4);
                                } else {
                                    const entered = self.enterScrollModeFromWheel(m.wheel_up, m.client_id);
                                    const before = tp.scroll_offset;
                                    if (m.wheel_up) tp.scrollUp(4);
                                    if (m.wheel_down) tp.scrollDown(4);
                                    const left_scroll = if (m.wheel_down) self.maybeLeaveScrollModeAtBottom(tp, m.client_id) else false;
                                    if (entered or left_scroll or tp.scroll_offset != before) self.renderToBus() catch {};
                                }
                            }
                            return;
                        }
                        if (std.mem.eql(u8, m.event_kind, "motion")) {
                            // Mouse moved to outside any pane — re-render to clear any
                            // hover-highlighted pane border from the previous position.
                            if (self.mouse_hover_cooldown == 0) {
                                self.mouse_hover_cooldown = 3;
                                self.renderToBus() catch {};
                            } else {
                                self.mouse_hover_cooldown -= 1;
                            }
                            return;
                        }
                        // Mouse outside any pane — ignore other events.
                        return;
                    }
                }
            },

            // Theme switching
            .set_theme => |t| {
                const msg = std.fmt.allocPrint(self.allocator, "theme:{s}", .{@tagName(t.theme)}) catch return;
                defer self.allocator.free(msg);
                var plugin_iter = self.plugin_pane_map.keyIterator();
                while (plugin_iter.next()) |plugin_id| {
                    // The plugin thread consumes this asynchronously, so give
                    // each message its own copy (freed by the receiver).
                    const owned = self.allocator.dupe(u8, msg) catch continue;
                    _ = self.bus.senders.sendToPlugin(.{ .update = .{
                        .plugin_id = plugin_id.*,
                        .bytes = owned,
                        .should_free = true,
                    } }) catch self.allocator.free(owned);
                }
            },

            // Apply a built-in UI theme selected from the Ctrl+y picker and
            // remember it so the next server start reuses it.
            .set_web_sticky_modifiers => |p| {
                _ = p.client_id;
                if (self.web_sticky_ctrl == p.ctrl and self.web_sticky_alt == p.alt and self.web_sticky_shift == p.shift) return;
                self.web_sticky_ctrl = p.ctrl;
                self.web_sticky_alt = p.alt;
                self.web_sticky_shift = p.shift;
                self.renderToBus() catch {};
            },
            .set_ui_theme => |p| {
                if (ui_components.themes.byIndex(p.index)) |t| {
                    self.theme = t.styling;
                    self.ui_palette = t.palette;
                    self.ui_theme_index = p.index;
                    utils.envs.setUiColors(self.ui_palette.fg, self.ui_palette.dim_fg);
                    utils.input.config.writeThemeState(self.allocator, t.name);
                    self.renderToBus() catch {};
                }
            },

            // Pane color override — cache and notify plugins
            .set_pane_color => |p| {
                // Store color overrides for the pane (take ownership of string data)
                if (self.pane_colors.getPtr(p.pane_id)) |existing| {
                    if (existing.fg) |s| self.allocator.free(s);
                    if (existing.bg) |s| self.allocator.free(s);
                    existing.* = .{ .fg = p.fg, .bg = p.bg };
                } else {
                    self.pane_colors.put(p.pane_id, .{ .fg = p.fg, .bg = p.bg }) catch {
                        if (p.fg) |s| self.allocator.free(s);
                        if (p.bg) |s| self.allocator.free(s);
                    };
                }
                // Notify plugins about the color change
                var plugin_iter = self.plugin_pane_map.keyIterator();
                while (plugin_iter.next()) |plugin_id| {
                    _ = self.bus.senders.sendToPlugin(.{ .update = .{
                        .plugin_id = plugin_id.*,
                        .bytes = "pane:color",
                    } }) catch {};
                }
            },

            // Session operations
            .save_session => {
                self.saveSessionToDisk();
            },
            .dump_layout_to_plugin => |p| {
                // Build a simple JSON layout description and send to plugin
                const tab = if (p.tab_index) |ti| self.tab_manager.getTabById(ti) else self.tab_manager.activeTab();
                if (tab) |_| {
                    _ = self.bus.senders.sendToPlugin(.{ .update = .{
                        .plugin_id = p.plugin_id,
                        .bytes = "layout:dumped",
                    } }) catch {};
                }
            },
            .get_focused_pane_info => |p| {
                const focused = if (self.tab_manager.activeTab()) |tab| blk: {
                    break :blk .{ .tab = tab, .pane = tab.getActivePane() orelse return };
                } else return;
                const info = struct { id: u32, tab_id: usize, title: []const u8, cols: usize, rows: usize }{
                    .id = focused.pane.id,
                    .tab_id = focused.tab.id,
                    .title = focused.pane.title,
                    .cols = self.cols,
                    .rows = self.rows,
                };
                // Send to server thread (CLI client path)
                if (p.client_id != 0) {
                    const data = std.json.Stringify.valueAlloc(self.allocator, info, .{}) catch return;
                    _ = self.bus.senders.sendToServer(.{ .query_response = .{ .client_id = p.client_id, .data = data } }) catch {
                        self.allocator.free(data);
                    };
                }
                // Send to plugin thread for the requesting plugin
                if (self.plugin_pane_map.contains(p.plugin_id)) {
                    const plugin_data = std.json.Stringify.valueAlloc(self.allocator, info, .{}) catch return;
                    _ = self.bus.senders.sendToPlugin(.{ .query_response = .{
                        .plugin_id = p.plugin_id,
                        .data = plugin_data,
                    } }) catch {
                        self.allocator.free(plugin_data);
                    };
                }
            },
            .get_pane_info => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    if (tab.getPane(pid)) |pane| {
                        const info = struct { id: u32, title: []const u8 }{
                            .id = pid,
                            .title = pane.title,
                        };
                        const data = std.json.Stringify.valueAlloc(self.allocator, info, .{}) catch return;
                        _ = self.bus.senders.sendToServer(.{ .query_response = .{ .client_id = 0, .data = data } }) catch {
                            self.allocator.free(data);
                        };
                    }
                }
            },
            .get_tab_info => |p| {
                if (self.tab_manager.getTabById(p.tab_id)) |tab| {
                    const info = struct { id: usize, name: []const u8 }{
                        .id = tab.id,
                        .name = tab.name,
                    };
                    const data = std.json.Stringify.valueAlloc(self.allocator, info, .{}) catch return;
                    _ = self.bus.senders.sendToServer(.{ .query_response = .{ .client_id = 0, .data = data } }) catch {
                        self.allocator.free(data);
                    };
                }
            },
            .get_pane_scrollback => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    if (tab.getPane(pid)) |pane| {
                        const text = pane.grid.getViewportText(self.allocator) catch return;
                        defer self.allocator.free(text);
                        const resp = struct { scrollback: []const u8 }{ .scrollback = text };
                        const data = std.json.Stringify.valueAlloc(self.allocator, resp, .{}) catch return;
                        _ = self.bus.senders.sendToServer(.{ .query_response = .{ .client_id = p.client_id, .data = data } }) catch {
                            self.allocator.free(data);
                        };
                    }
                }
            },

            // Scroll operations
            .clear_scroll => {
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.getActivePane()) |pane| pane.scrollToBottom();
                }
            },
            .set_selectable => |p| {
                _ = p;
            },
            .register_link_plugin => |p| {
                self.link_plugin_id = p.plugin_id;
            },
            .show_plugin_cursor => |p| {
                _ = self.bus.senders.sendToPlugin(.{ .update = .{
                    .plugin_id = p.plugin_id,
                    .bytes = "cursor:show",
                } }) catch {};
            },

            // Pane lifecycle
            .close_pane => |p| {
                // Close a specific pane by ID — find its tab and close it
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    const old_tab_id = tab.id;
                    const old_pane_id = tab.active_pane_id;
                    tab.exitFullscreen();
                    tab.tiled_grid.closePane(pid);
                    if (tab.active_pane_id == pid) {
                        tab.active_pane_id = tab.tiled_grid.focused_pane_id;
                    }
                    _ = self.bus.senders.sendToPty(.{ .close_pane = .{
                        .pane_id = pid,
                    } }) catch {};
                    self.settleModeAfterFocusChange(old_tab_id, old_pane_id, 0);
                    self.refreshTiledAfterPaneClose(tab);
                    self.renderToBus() catch {};
                }
            },
            .hold_pane => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                // Hold pane: prevent auto-close when process exits
                if (p.run_command) {
                    // If we should rerun the command, close and reopen
                    _ = self.bus.senders.sendToPty(.{ .close_pane = .{ .pane_id = pid } }) catch {};
                    _ = self.bus.senders.sendToPty(.{ .new_pane = .{ .pane_id = pid, .tab_id = 0, .pid = 0, .fd = -1 } }) catch {};
                }
                if (p.exit_status) |status| {
                    // Record the exit status in the pane
                    if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                        if (tab.getPane(pid)) |pane| {
                            pane.setTitle("(held)");
                        }
                    }
                    _ = status;
                }
            },
            .update_pane_name => |p| {
                // Update the active pane's display name
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.getActivePane()) |pane| pane.setTitle(p.name);
                }
            },

            // Layout operations
            .apply_layout => |p| {
                _ = p;
                // Apply stored layout to active tab (layout data set via override_layout)
                self.renderToBus() catch {};
            },

            // Tab operations
            .update_tab_name => |p| {
                defer if (p.name.len > 0) self.allocator.free(p.name);
                if (self.tab_manager.activeTab()) |tab| tab.setName(p.name);
            },
            .move_tab_left => {
                if (self.tab_manager.tabCount() > 1) self.tab_manager.moveTab(.left);
            },
            .move_tab_right => {
                if (self.tab_manager.tabCount() > 1) self.tab_manager.moveTab(.right);
            },
            .close_tab_with_id => |p| {
                const old_tab_id = if (self.tab_manager.activeTab()) |tab| tab.id else null;
                const old_pane_id = if (self.tab_manager.activeTab()) |tab| tab.active_pane_id else null;
                self.tab_manager.switchTabById(p.tab_id);
                // switchTabById only switches if the id was found.
                // If the active tab's id matches and it is not the last tab,
                // close it and stop its PTY panes.
                if (self.tab_manager.tabs.items.len > 1 and
                    self.tab_manager.tabs.items[self.tab_manager.active_tab_idx].id == p.tab_id)
                {
                    if (self.tab_manager.activeTab()) |tab| self.closeTabPanes(tab);
                    self.tab_manager.closeActiveTab();
                    self.resizeActiveTabIfNeeded();
                }
                self.settleModeAfterFocusChange(old_tab_id, old_pane_id, 0);
            },
            .rename_tab_with_id => |p| {
                defer if (p.name.len > 0) self.allocator.free(p.name);
                if (self.tab_manager.getTabById(p.tab_id)) |tab| tab.setName(p.name);
            },
            .break_panes_to_tab_with_id => |p| {
                defer self.allocator.free(p.pane_ids);
                if (self.tabLimitReached()) return;
                if (self.tab_manager.breakFocusedPaneToNewTab() != null) self.resizeAllTabsAndNotify();
            },

            // Terminal-level settings
            .terminal_resize => |p| {
                // Client-supplied (a web client can send any JSON): a 0x0 or
                // absurd size would make every `cols - 1` in the grid wrap.
                // Force a full repaint for the same reason as `.resize`.
                self.invalidateFrameCaches();
                self.cols = clampTerminalDim(p.cols, MAX_TERMINAL_COLS);
                self.rows = clampTerminalDim(p.rows, MAX_TERMINAL_ROWS);
                const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
                for (self.tab_manager.tabs.items) |*tab| {
                    tab.tiled_grid.resizeAll(self.cols, pane_rows);
                    tab.resizeFloatingPanes(self.cols, self.rows);
                }
            },
            .terminal_pixel_dimensions => |p| {
                self.pixel_cols = p.cols;
                self.pixel_rows = p.rows;
            },
            .terminal_background_color => |hex| {
                if (self.host_bg_color) |old| self.allocator.free(old);
                self.host_bg_color = hex;
                var plugin_iter = self.plugin_pane_map.keyIterator();
                while (plugin_iter.next()) |plugin_id| {
                    _ = self.bus.senders.sendToPlugin(.{ .update = .{
                        .plugin_id = plugin_id.*,
                        .bytes = "color:background",
                    } }) catch {};
                }
            },
            .terminal_foreground_color => |hex| {
                if (self.host_fg_color) |old| self.allocator.free(old);
                self.host_fg_color = hex;
                var plugin_iter = self.plugin_pane_map.keyIterator();
                while (plugin_iter.next()) |plugin_id| {
                    _ = self.bus.senders.sendToPlugin(.{ .update = .{
                        .plugin_id = plugin_id.*,
                        .bytes = "color:foreground",
                    } }) catch {};
                }
            },
            .terminal_color_registers => {
                var plugin_iter = self.plugin_pane_map.keyIterator();
                while (plugin_iter.next()) |plugin_id| {
                    _ = self.bus.senders.sendToPlugin(.{ .update = .{
                        .plugin_id = plugin_id.*,
                        .bytes = "color:registers",
                    } }) catch {};
                }
            },

            // Host query forwarding — send OSC query to the active pane
            .forward_host_query => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                // Write a query probe to the pane to trigger a response from the host terminal
                const query = "\x1b]7;?\x1b\\";
                _ = self.bus.senders.sendToPty(.{ .write_to_pane_id = .{
                    .pane_id = pid,
                    .bytes = query,
                } }) catch {};
            },
            .forwarded_reply_from_host => |p| {
                // Forward host query reply to the plugin that requested it (via token)
                self.allocator.free(p.reply_bytes);
            },
            .resume_pane_after_forward => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    tab.tiled_grid.focused_pane_id = pid;
                    tab.active_pane_id = pid;
                }
            },

            // Host terminal theme
            .host_terminal_theme_changed => |p| {
                // Store the host terminal theme and propagate to plugins
                if (self.host_theme) |ht| self.allocator.free(ht);
                self.host_theme = self.allocator.dupe(u8, p.mode) catch null;
                // Re-pick theme_dark/theme_light for the new hue.
                self.selectThemeForHost();
                var plugin_iter = self.plugin_pane_map.keyIterator();
                while (plugin_iter.next()) |plugin_id| {
                    _ = self.bus.senders.sendToPlugin(.{ .update = .{
                        .plugin_id = plugin_id.*,
                        .bytes = "theme:host",
                    } }) catch {};
                }
            },
            .set_dark_theme => {
                var plugin_iter = self.plugin_pane_map.keyIterator();
                while (plugin_iter.next()) |plugin_id| {
                    _ = self.bus.senders.sendToPlugin(.{ .update = .{
                        .plugin_id = plugin_id.*,
                        .bytes = "theme:dark",
                    } }) catch {};
                }
            },
            .set_light_theme => {
                var plugin_iter = self.plugin_pane_map.keyIterator();
                while (plugin_iter.next()) |plugin_id| {
                    _ = self.bus.senders.sendToPlugin(.{ .update = .{
                        .plugin_id = plugin_id.*,
                        .bytes = "theme:light",
                    } }) catch {};
                }
            },
            .toggle_theme => {
                var plugin_iter = self.plugin_pane_map.keyIterator();
                while (plugin_iter.next()) |plugin_id| {
                    _ = self.bus.senders.sendToPlugin(.{ .update = .{
                        .plugin_id = plugin_id.*,
                        .bytes = "theme:toggle",
                    } }) catch {};
                }
            },

            // Input mode changes
            .change_mode => |p| {
                const new_mode: utils.data.InputMode = @fromBackingInt(@intCast(p.mode));
                self.mode = new_mode;
                // Notify plugins so status bar updates mode indicator + keybind hints.
                // Each plugin gets its own heap copy (freed by plugin thread on dispatch).
                const mode_str = std.fmt.allocPrint(self.allocator, "mode:{s}", .{@tagName(self.mode)}) catch return;
                var plugin_iter = self.plugin_pane_map.keyIterator();
                while (plugin_iter.next()) |plugin_id| {
                    const per_plugin = self.allocator.dupe(u8, mode_str) catch continue;
                    _ = self.bus.senders.sendToPlugin(.{ .update = .{
                        .plugin_id = plugin_id.*,
                        .bytes = per_plugin,
                        .should_free = true,
                    } }) catch {
                        self.allocator.free(per_plugin);
                    };
                }
                self.allocator.free(mode_str);
            },
            .change_mode_for_all_clients => |p| {
                const new_mode: utils.data.InputMode = @fromBackingInt(@intCast(p.mode));
                self.mode = new_mode;
                const mode_str = std.fmt.allocPrint(self.allocator, "mode:{s}", .{@tagName(self.mode)}) catch return;
                var plugin_iter = self.plugin_pane_map.keyIterator();
                while (plugin_iter.next()) |plugin_id| {
                    const per_plugin = self.allocator.dupe(u8, mode_str) catch continue;
                    _ = self.bus.senders.sendToPlugin(.{ .update = .{
                        .plugin_id = plugin_id.*,
                        .bytes = per_plugin,
                        .should_free = true,
                    } }) catch {
                        self.allocator.free(per_plugin);
                    };
                }
                self.allocator.free(mode_str);
            },

            // Client lifecycle
            .add_client => |p| {
                const cid = self.getOrCreateClient(p.client_id);
                if (self.clients.getPtr(cid)) |state| state.is_web = p.is_web_client;
                // A newly attached terminal starts with cursor blinking
                // disabled (client CLEAR_TERM_ATTRS sends ?12l), so configure
                // it again on this client's first frame.
                self.cursor_blink_enabled = false;
            },
            .remove_client => |p| {
                _ = self.clients.remove(p.client_id);
                // Drop any `zeg subscribe` state owned by this client.
                if (self.render_subscribers.fetchRemove(p.client_id)) |old| {
                    var old_sub = old.value;
                    old_sub.pane_ids.deinit(self.allocator);
                    old_sub.previous_hashes.deinit();
                }
                // A client left: re-fit the shared screen to the remaining
                // clients (a larger remaining terminal gets its space back).
                _ = self.recomputeScreenSize();
                self.renderToBus() catch {};
            },

            // Search operations
            .update_search => |p| {
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.getActivePane()) |pane| {
                        pane.search_state.setQuery(p.input, &pane.grid) catch {};
                    }
                }
            },
            .search_down => {
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.getActivePane()) |pane| {
                        if (pane.search_state.active) {
                            pane.search_state.nextResult();
                            if (pane.search_state.getCurrentResult()) |result| {
                                pane.scrollToSearchResult(result);
                            }
                        }
                    }
                }
            },
            .search_up => {
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.getActivePane()) |pane| {
                        if (pane.search_state.active) {
                            pane.search_state.previousResult();
                            if (pane.search_state.getCurrentResult()) |result| {
                                pane.scrollToSearchResult(result);
                            }
                        }
                    }
                }
            },
            .search_toggle_whole_word => {
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.getActivePane()) |pane| {
                        pane.search_state.case_sensitive = !pane.search_state.case_sensitive;
                    }
                }
            },

            // Layout override
            .store_layout_from_plugin => |p| {
                if (self.pending_layout_override) |old| self.allocator.free(old);
                self.pending_layout_override = p.layout_data;
            },
            .override_layout => {
                const data = self.pending_layout_override orelse {
                    return;
                };
                if (self.tab_manager.activeTab()) |tab| {
                    const had_default_pane = tab.tiled_grid.getPane(1) != null;
                    var applier = LayoutApplier.init(tab, self.allocator, self.tab_manager.next_pane_id);
                    applier.applyLayout(data) catch {
                        return;
                    };
                    self.tab_manager.next_pane_id = applier.next_pane_id;
                    applier.deinit();

                    // The layout replaced the whole tiled tree, so the default
                    // pane from newTabWithPane() is gone with it; only its PTY
                    // still has to be closed.
                    if (had_default_pane) {
                        _ = self.bus.senders.sendToPty(.{ .close_pane = .{ .pane_id = 1 } }) catch {};
                    }
                    tab.active_pane_id = tab.tiled_grid.focused_pane_id;

                    // Tell PTY to spawn processes for all layout-created panes
                    var rects: [MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
                    const rect_count = tab.tiled_grid.collectPaneRects(&rects);
                    for (rects[0..rect_count]) |rect| {
                        const rect_pane_id = rect.pane.id();
                        if (rect_pane_id == 1) continue;
                        if (rect.pane != .terminal) continue;
                        _ = self.bus.senders.sendToPty(.{ .new_pane = .{
                            .pane_id = rect_pane_id,
                            .tab_id = tab.id,
                            .pid = 0,
                            .fd = -1,
                            .cols = @intCast(rect.cols),
                            .rows = @intCast(rect.rows),
                        } }) catch {};
                    }
                    try self.renderToBus();
                }
            },
            .override_layout_complete => {
                if (self.pending_layout_override) |data| {
                    self.allocator.free(data);
                    self.pending_layout_override = null;
                }
                self.renderToBus() catch {};
            },

            // Plugin pane creation
            .new_tiled_plugin_pane => |p| {
                self.handlePluginLoad("new_tiled_plugin_pane", p);
            },
            .new_floating_plugin_pane => |p| {
                self.handlePluginLoad("new_floating_plugin_pane", p);
            },
            .new_in_place_plugin_pane => |p| {
                self.handlePluginLoad("new_in_place_plugin_pane", p);
            },
            .start_or_reload_plugin_pane => |p| {
                self.handlePluginLoad("start_or_reload_plugin_pane", p);
            },
            .add_plugin => |p| {
                // Add an already-loaded plugin as a pane in the active tab
                const pp = self.allocator.create(PluginPane) catch return;
                pp.* = PluginPane.init(p.plugin_id, "", self.allocator);
                self.plugin_pane_map.put(p.plugin_id, pp) catch {
                    pp.deinit();
                    self.allocator.destroy(pp);
                    return;
                };
                if (self.tab_manager.activeTab()) |tab| {
                    tab.newPaneFromUnion(Pane{ .plugin = pp }, null) catch {
                        _ = self.plugin_pane_map.remove(p.plugin_id);
                        pp.deinit();
                        self.allocator.destroy(pp);
                    };
                }
            },
            .update_plugin_loading_stage => |p| {
                self.plugin_loading_stages.put(p.plugin_id, 0) catch {};
            },
            .start_plugin_loading_indication => |p| {
                self.plugin_loading_stages.put(p.plugin_id, 1) catch {};
                _ = self.bus.senders.sendToPlugin(.{ .update = .{
                    .plugin_id = p.plugin_id,
                    .bytes = "loading_start",
                } }) catch {};
            },
            .progress_plugin_loading_offset => |p| {
                self.plugin_loading_stages.put(p.plugin_id, p.plugin_id) catch {};
            },
            .request_state_update_for_plugins => {
                // Send current mode and basic state to all plugins
                const state = std.fmt.allocPrint(
                    self.allocator,
                    "{s}",
                    .{@tagName(self.mode)},
                ) catch return;
                defer self.allocator.free(state);
                var plugin_iter = self.plugin_pane_map.keyIterator();
                while (plugin_iter.next()) |plugin_id| {
                    const owned = self.allocator.dupe(u8, state) catch continue;
                    _ = self.bus.senders.sendToPlugin(.{ .update = .{
                        .plugin_id = plugin_id.*,
                        .bytes = owned,
                        .should_free = true,
                    } }) catch self.allocator.free(owned);
                }
            },
            .launch_or_focus_plugin => |p| {
                self.handlePluginLoad("launch_or_focus_plugin", p);
            },
            .launch_plugin => |p| {
                self.handlePluginLoad("launch_plugin", p);
            },

            // Pane suppression
            .suppress_pane => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                // Close pane to suppress; full suppress needs pane tracking state
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    tab.tiled_grid.closePane(pid);
                    if (tab.active_pane_id == pid) {
                        tab.active_pane_id = tab.tiled_grid.focused_pane_id;
                    }
                    _ = self.bus.senders.sendToPty(.{ .close_pane = .{ .pane_id = pid } }) catch {};
                    self.refreshTiledAfterPaneClose(tab);
                }
            },
            .unsuppress_pane => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                // Try to restore from suppressed_panes cache
                if (self.suppressed_panes.getPtr(pid)) |info| {
                    _ = self.bus.senders.sendToPty(.{ .new_pane = .{ .pane_id = pid, .tab_id = @intCast(info.tab_id), .pid = 0, .fd = -1 } }) catch {};
                    _ = self.suppressed_panes.remove(pid);
                }
                _ = p.should_float;
            },
            .unsuppress_or_expand_pane => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.suppressed_panes.getPtr(pid)) |info| {
                    _ = self.bus.senders.sendToPty(.{ .new_pane = .{ .pane_id = pid, .tab_id = @intCast(info.tab_id), .pid = 0, .fd = -1 } }) catch {};
                    _ = self.suppressed_panes.remove(pid);
                }
                _ = p.should_float;
            },

            // Pane/tab renaming by ID
            .rename_pane => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    if (tab.getPane(pid)) |pane| pane.setTitle(p.name);
                }
            },
            .rename_active_pane => |p| {
                defer if (p.name.len > 0) self.allocator.free(p.name);
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.getActivePane()) |pane| pane.setTitle(p.name);
                }
            },
            .rename_tab => |p| {
                defer if (p.name.len > 0) self.allocator.free(p.name);
                if (self.tab_manager.getTabById(p.tab_id)) |tab| tab.setName(p.name);
            },

            // Plugin permissions
            .request_plugin_permissions => |p| {
                _ = self.bus.senders.sendToPlugin(.{ .update = .{
                    .plugin_id = p.plugin_id,
                    .bytes = "permissions:request",
                } }) catch {};
            },

            // Break pane operations
            .break_pane => {
                if (self.tabLimitReached()) return;
                if (self.tab_manager.breakFocusedPaneToNewTab()) |_| {
                    self.resizeAllTabsAndNotify();
                } else {
                    // Only one pane in tab — flash title inverse 3 times
                    var count: u8 = 6;
                    while (count > 0) : (count -= 1) {
                        self.tab_flash_count = count;
                        self.renderToBus() catch {};
                        _ = C.usleep(150_000); // 150ms
                    }
                    self.tab_flash_count = 0;
                }
            },
            .break_pane_right => {
                if (self.tabLimitReached()) return;
                if (self.tab_manager.breakFocusedPaneToNewTab() != null) self.resizeAllTabsAndNotify();
            },
            .break_pane_left => {
                if (self.tabLimitReached()) return;
                if (self.tab_manager.breakFocusedPaneToNewTab() != null) self.resizeAllTabsAndNotify();
            },

            // Session management
            .switch_session => |p| {
                // The sender (route thread or plugin host) owns `name`; the
                // screen keeps its own copy in `self.session_name`.
                defer if (p.name.len > 0) self.allocator.free(p.name);
                const pa_session = std.heap.page_allocator;
                const data_dir = utils.sessions.getSessionRootDir(pa_session) catch return;
                defer pa_session.free(data_dir);
                const session_name = if (p.name.len > 0) p.name else blk: {
                    const n = utils.session_names.getName(self.session_name_index);
                    self.session_name_index += 1;
                    break :blk n;
                };
                // The name is client/plugin supplied and later becomes
                // `<sessions>/<name>/session.json` when the session is saved.
                if (!utils.sessions.isValidSessionName(session_name)) {
                    utils.logging.log(.warn, "screen", "switch_session: invalid session name", .{});
                    return;
                }

                // Is there a saved session.json that predates this server? If so,
                // a same-name `switch_session` must restore it (the server was
                // just spawned by `zeg -s <name>`), instead of treating the
                // freshly created empty session as "already active".
                const pre_json_path = std.fmt.allocPrint(pa_session, "{s}/sessions/{s}/session.json", .{ data_dir, session_name }) catch null;
                const preexisting = if (pre_json_path) |jp| blk: {
                    defer pa_session.free(jp);
                    const m = utils.sessions.fileMtimeSeconds(jp) orelse break :blk false;
                    break :blk m < self.start_time;
                } else false;

                var restoring_own = false;
                if (self.session_name) |cur| {
                    if (std.mem.eql(u8, cur, session_name)) {
                        if (!preexisting or self.session_settled) {
                            utils.logging.log(.debug, "screen", "switch_session '{s}': already active, keeping running panes", .{session_name});
                            self.session_settled = true;
                            self.saveSessionToDisk();
                            return;
                        }
                        restoring_own = true;
                        utils.logging.log(.info, "screen", "switch_session '{s}': restoring pre-existing session from disk", .{session_name});
                    } else {
                        utils.logging.log(.info, "screen", "switch_session '{s}' (current '{s}'): closing all panes and restoring from disk", .{ session_name, cur });
                    }
                } else {
                    utils.logging.log(.info, "screen", "switch_session '{s}': no current session, restoring from disk", .{session_name});
                }

                // Save current session state to disk before switching. Skip this
                // when restoring our own pre-existing session, otherwise the
                // save would overwrite the state we are about to load.
                if (!restoring_own) self.saveSessionToDisk();

                // Try to restore saved session state from disk
                const restored = session_serialization.loadSession(session_name, data_dir) catch blk: {
                    break :blk null;
                };

                // Clear plugin output cache
                {
                    var cache_iter = self.plugin_output_cache.valueIterator();
                    while (cache_iter.next()) |v| self.allocator.free(v.*);
                }
                self.plugin_output_cache.deinit();
                self.plugin_output_cache = std.AutoHashMap(u32, []const u8).init(self.allocator);

                // Clear plugin pane map
                {
                    var pane_iter = self.plugin_pane_map.valueIterator();
                    while (pane_iter.next()) |pp| pp.*.deinit();
                }
                self.plugin_pane_map.deinit();
                self.plugin_pane_map = std.AutoHashMap(u32, *PluginPane).init(self.allocator);

                // Close all old PTY processes before destroying tabs.
                // Otherwise the reader threads keep running, sending output to
                // freed grids (use-after-free) and orphaning child processes.
                {
                    const tabs = self.tab_manager.tabs.items;
                    for (tabs) |*tab| {
                        var rects_buf: [MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
                        const rc = tab.tiled_grid.collectPaneRects(&rects_buf);
                        for (rects_buf[0..rc]) |rect| {
                            _ = self.bus.senders.sendToPty(.{ .close_pane = .{ .pane_id = rect.pane.id() } }) catch {};
                        }
                    }
                }

                // Reset tab manager — closes all PTY FDs, child processes get SIGHUP
                // Save next_pane_id to avoid colliding with stale pane_exit messages
                // from old reader threads whose FDs were just closed.
                const saved_pane_id = self.tab_manager.next_pane_id;
                self.tab_manager.deinit();
                self.tab_manager = TabManager.init(self.allocator);
                self.tab_manager.next_pane_id = saved_pane_id;

                const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;

                if (restored) |r| {
                    // Create tabs from the restored session data, restoring all panes.
                    // Pane creation order: (1) build the BSP tree, (2) resize to compute
                    // correct content-area dimensions, (3) send PTY new_pane with those
                    // dimensions. Sending new_pane before resize would give the PTY the
                    // full terminal size, then resize_pane would trigger an ioctl change
                    // and the shell would reprint its prompt — causing an extra blank
                    // line and duplicate prompt on every command.
                    for (r.tabs) |tab_data| {
                        const tab_name = if (tab_data.name.len > 0) tab_data.name else "";
                        self.tab_manager.newTabWithPane(self.cols, pane_rows, tab_name) catch continue;

                        if (self.tab_manager.activeTab()) |tab| {
                            // Phase 1 — rebuild the exact BSP tree from the
                            // saved pane rectangles (pre-order). `newTabWithPane`
                            // already created the first pane; reuse it for the
                            // first leaf so the split directions and ratios
                            // match the original layout instead of alternating.
                            var new_pane_ids: [MAX_PANES_PER_TAB]u32 = undefined;
                            var new_pane_count: usize = 0;
                            var tiled_ids: [MAX_PANES_PER_TAB]u32 = undefined;
                            var tiled_id_count: usize = 0;
                            var tiled_saved: [MAX_PANES_PER_TAB]session_serialization.SerializedPane = undefined;
                            var tiled_count: usize = 0;
                            // Hidden stacked panes recreated below (for scrollback
                            // restore and PTY spawn).
                            var hidden_ids: [128]u32 = undefined;
                            var hidden_saved: [128]session_serialization.SerializedPane = undefined;
                            var hidden_count: usize = 0;
                            for (tab_data.panes) |saved_pane| {
                                if (saved_pane.is_plugin or saved_pane.is_floating) continue;
                                if (tiled_count < tiled_saved.len) {
                                    tiled_saved[tiled_count] = saved_pane;
                                    tiled_count += 1;
                                }
                            }
                            if (tiled_count > 0) {
                                const first_pane = tab.getActivePane();
                                if (tiled_panes_mod.buildTreeShape(self.allocator, tiled_saved[0..tiled_count]) catch null) |shape| {
                                    for (shape.leaves, 0..) |leaf, i| {
                                        if (i == 0) {
                                            // Spawned later via `tab.getActivePane()`.
                                            if (first_pane) |fp| {
                                                leaf.pane = Pane{ .terminal = fp };
                                                tiled_ids[tiled_id_count] = fp.id;
                                                tiled_id_count += 1;
                                            }
                                            continue;
                                        }
                                        const pane_id = self.tab_manager.allocatePaneId();
                                        const pane = self.allocator.create(TerminalPane) catch break;
                                        pane.* = TerminalPane.init(self.allocator, pane_id, self.cols, pane_rows) catch {
                                            self.allocator.destroy(pane);
                                            break;
                                        };
                                        leaf.pane = Pane{ .terminal = pane };
                                        if (tiled_saved[i].title.len > 0) pane.setTitle(tiled_saved[i].title);
                                        if (new_pane_count < new_pane_ids.len) {
                                            new_pane_ids[new_pane_count] = pane_id;
                                            new_pane_count += 1;
                                        }
                                        if (tiled_id_count < tiled_ids.len) {
                                            tiled_ids[tiled_id_count] = pane_id;
                                            tiled_id_count += 1;
                                        }
                                    }
                                    // Install the reconstructed tree. The old root is
                                    // a single leaf whose pane is reused above, so
                                    // free the node without touching the pane.
                                    const old_root = tab.tiled_grid.root;
                                    tab.tiled_grid.root = shape.root;
                                    tab.tiled_grid.pane_count = shape.leaves.len;

                                    // Rebuild each leaf's stack from the saved
                                    // hidden panes (creation order) + stack_head.
                                    // Must run before `shape.leaves` is freed.
                                    for (shape.leaves, 0..) |leaf, i| {
                                        if (i >= tiled_count) break;
                                        const saved = tiled_saved[i];
                                        if (saved.stack.len == 0) continue;
                                        var stack_list: std.ArrayList(Pane) = .empty;
                                        for (saved.stack) |hp| {
                                            if (hp.is_plugin) continue; // stacked plugins are not restored
                                            const hidden_id = self.tab_manager.allocatePaneId();
                                            const hidden_pane = self.allocator.create(TerminalPane) catch break;
                                            hidden_pane.* = TerminalPane.init(self.allocator, hidden_id, self.cols, pane_rows) catch {
                                                self.allocator.destroy(hidden_pane);
                                                break;
                                            };
                                            if (hp.title.len > 0) hidden_pane.setTitle(hp.title);
                                            stack_list.append(self.allocator, Pane{ .terminal = hidden_pane }) catch {
                                                hidden_pane.deinit();
                                                self.allocator.destroy(hidden_pane);
                                                break;
                                            };
                                            if (hidden_count < hidden_ids.len) {
                                                hidden_ids[hidden_count] = hidden_id;
                                                hidden_saved[hidden_count] = hp;
                                                hidden_count += 1;
                                            }
                                        }
                                        leaf.stack = stack_list;
                                        leaf.stack_head = saved.stack_head;
                                        tab.tiled_grid.pane_count += stack_list.items.len;
                                    }

                                    self.allocator.free(shape.leaves);
                                    if (old_root) |old| self.allocator.destroy(old);
                                    if (first_pane) |fp| {
                                        tab.tiled_grid.focused_pane_id = fp.id;
                                        tab.active_pane_id = fp.id;
                                    }
                                    // Apply the first pane's saved title too.
                                    if (first_pane) |fp| {
                                        if (tiled_saved[0].title.len > 0) fp.setTitle(tiled_saved[0].title);
                                    }
                                    // Restore stable roles after the pane ids
                                    // have been recreated.
                                    for (tiled_saved[0..tiled_count], 0..) |sp, i| {
                                        if (i >= tiled_id_count) break;
                                        if (sp.role) |role| tab.setRole(role, tiled_ids[i]);
                                    }
                                }
                            }

                            // Phase 2 — create floating panes
                            var fp_ids: [MAX_FLOATING_PANES_PER_TAB]u32 = undefined;
                            var fp_count: usize = 0;
                            var floating_saved: [MAX_FLOATING_PANES_PER_TAB]session_serialization.SerializedPane = undefined;
                            for (tab_data.panes) |saved_pane| {
                                if (!saved_pane.is_floating or saved_pane.is_plugin) continue;
                                const fp_id = self.tab_manager.allocatePaneId();
                                tab.newFloatingPane(saved_pane.cols, saved_pane.rows, saved_pane.x, saved_pane.y, fp_id) catch continue;
                                if (fp_count < fp_ids.len) {
                                    fp_ids[fp_count] = fp_id;
                                    floating_saved[fp_count] = saved_pane;
                                    fp_count += 1;
                                }
                            }

                            for (hidden_saved[0..hidden_count], 0..) |sp, i| {
                                if (sp.role) |role| tab.setRole(role, hidden_ids[i]);
                            }
                            for (floating_saved[0..fp_count], 0..) |sp, i| {
                                if (sp.role) |role| tab.setRole(role, fp_ids[i]);
                            }

                            // Phase 3 — resize to compute correct content-area dimensions
                            // for every pane. Must happen BEFORE PTY new_pane so the shell
                            // starts with the correct terminal size (no ioctl resize after
                            // spawn → no duplicate prompt).
                            tab.resize(self.cols, pane_rows);

                            // Seed each pane's grid with its saved rows (scrollback
                            // + viewport) now that dimensions are final, before the
                            // shells start, so resurrected panes show their previous
                            // output aligned above the fresh prompt.
                            for (tiled_saved[0..tiled_count], 0..) |sp, i| {
                                if (i >= tiled_id_count) break;
                                if (sp.scrollback) |sb| {
                                    utils.logging.log(.info, "screen", "resurrect pane {d}: restore {d} bytes of content", .{ tiled_ids[i], sb.len });
                                    if (tab.getPane(tiled_ids[i])) |tp| tp.restoreText(sb);
                                }
                            }
                            for (hidden_saved[0..hidden_count], 0..) |sp, i| {
                                if (sp.scrollback) |sb| {
                                    utils.logging.log(.info, "screen", "resurrect stacked pane {d}: restore {d} bytes of content", .{ hidden_ids[i], sb.len });
                                    if (tab.getPane(hidden_ids[i])) |tp| tp.restoreText(sb);
                                }
                            }
                            for (floating_saved[0..fp_count], 0..) |sp, i| {
                                if (sp.scrollback) |sb| {
                                    utils.logging.log(.info, "screen", "resurrect floating pane {d}: restore {d} bytes of content", .{ fp_ids[i], sb.len });
                                    if (tab.getPane(fp_ids[i])) |tp| tp.restoreText(sb);
                                }
                            }

                            // Phase 4 — spawn PTY for every pane with correct dimensions
                            if (tab.getActivePane()) |first| {
                                _ = self.bus.senders.sendToPty(.{ .new_pane = .{
                                    .pane_id = first.id,
                                    .tab_id = tab.id,
                                    .pid = 0,
                                    .fd = -1,
                                    .cols = @intCast(first.grid.cols),
                                    .rows = @intCast(first.grid.rows),
                                } }) catch {};
                            }
                            for (new_pane_ids[0..new_pane_count]) |pid| {
                                if (tab.getPane(pid)) |tp| {
                                    _ = self.bus.senders.sendToPty(.{ .new_pane = .{
                                        .pane_id = pid,
                                        .tab_id = tab.id,
                                        .pid = 0,
                                        .fd = -1,
                                        .cols = @intCast(tp.grid.cols),
                                        .rows = @intCast(tp.grid.rows),
                                    } }) catch {};
                                }
                            }
                            for (hidden_ids[0..hidden_count]) |pid| {
                                if (tab.getPane(pid)) |tp| {
                                    _ = self.bus.senders.sendToPty(.{ .new_pane = .{
                                        .pane_id = pid,
                                        .tab_id = tab.id,
                                        .pid = 0,
                                        .fd = -1,
                                        .cols = @intCast(tp.grid.cols),
                                        .rows = @intCast(tp.grid.rows),
                                    } }) catch {};
                                }
                            }
                            for (fp_ids[0..fp_count]) |fpid| {
                                if (tab.getPane(fpid)) |tp| {
                                    _ = self.bus.senders.sendToPty(.{ .new_pane = .{
                                        .pane_id = fpid,
                                        .tab_id = tab.id,
                                        .pid = 0,
                                        .fd = -1,
                                        .cols = @intCast(tp.grid.cols),
                                        .rows = @intCast(tp.grid.rows),
                                    } }) catch {};
                                }
                            }
                        }
                    }
                    // Free the loaded session data (page_allocator owned)
                    {
                        const pa2 = std.heap.page_allocator;
                        pa2.free(r.name);
                        if (r.version.len > 0) pa2.free(r.version);
                        for (r.tabs) |t| {
                            pa2.free(t.name);
                            for (t.panes) |pn| {
                                if (pn.title.len > 0) pa2.free(pn.title);
                                if (pn.scrollback) |sb| pa2.free(sb);
                                // Hidden stacked panes are one level deep.
                                for (pn.stack) |sp| {
                                    if (sp.title.len > 0) pa2.free(sp.title);
                                    if (sp.scrollback) |sb| pa2.free(sb);
                                }
                                if (pn.stack.len > 0) pa2.free(pn.stack);
                            }
                            pa2.free(t.panes);
                        }
                        pa2.free(r.tabs);
                    }
                } else {
                    // No saved session — create a single default tab
                    self.tab_manager.newTabWithPane(self.cols, pane_rows, "") catch {};
                    // Notify PTY about the new pane (single default tab)
                    if (self.tab_manager.activeTab()) |tab| {
                        if (tab.getActivePane()) |pane| {
                            _ = self.bus.senders.sendToPty(.{ .new_pane = .{
                                .pane_id = pane.id,
                                .tab_id = tab.id,
                                .pid = 0,
                                .fd = -1,
                                .cols = @intCast(pane.grid.cols),
                                .rows = @intCast(pane.grid.rows),
                            } }) catch {};
                        }
                    }
                }
                // Clear the lazy-PTY-spawn flag: we just sent new_pane for the
                // new tab's pane. If needs_pty_spawn stays true, a subsequent
                // resize (from a reconnecting client) would send a redundant
                // new_pane — creating a second shell behind the same pane.
                self.needs_pty_spawn = false;

                // Update the session name for future saveSessionToDisk calls
                // (dupe because p.name may point into channel memory that gets reused)
                if (self.session_name) |sn| self.allocator.free(sn);
                if (self.session_title) |st| self.allocator.free(st);
                self.session_name = self.allocator.dupe(u8, session_name) catch null;
                self.session_settled = true;

                self.renderToBus() catch {};
            },
            .update_session_infos => {
                var plugin_iter = self.plugin_pane_map.keyIterator();
                while (plugin_iter.next()) |plugin_id| {
                    _ = self.bus.senders.sendToPlugin(.{ .update = .{
                        .plugin_id = plugin_id.*,
                        .bytes = "session:update",
                    } }) catch {};
                }
            },
            .replace_pane => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                // Close the pane; PTY will handle new pane creation on its side
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    tab.tiled_grid.closePane(pid);
                    if (tab.active_pane_id == pid) {
                        tab.active_pane_id = tab.tiled_grid.focused_pane_id;
                    }
                    _ = self.bus.senders.sendToPty(.{ .close_pane = .{ .pane_id = pid } }) catch {};
                    self.refreshTiledAfterPaneClose(tab);
                }
            },
            .rename_session => |p| {
                // Owned by the plugin host (shared allocator). Notify all plugins
                // with their own copies, which they free after processing.
                defer if (p.name.len > 0) self.allocator.free(p.name);
                var plugin_iter = self.plugin_pane_map.keyIterator();
                while (plugin_iter.next()) |plugin_id| {
                    const owned = self.allocator.dupe(u8, p.name) catch continue;
                    _ = self.bus.senders.sendToPlugin(.{ .update = .{
                        .plugin_id = plugin_id.*,
                        .bytes = owned,
                        .should_free = true,
                    } }) catch self.allocator.free(owned);
                }
            },
            .list_clients_metadata => |p| {
                const data = std.json.Stringify.valueAlloc(self.allocator, .{}, .{}) catch return;
                _ = self.bus.senders.sendToServer(.{ .query_response = .{ .client_id = p.client_id, .data = data } }) catch {
                    self.allocator.free(data);
                };
            },

            // Reload configuration
            .reconfigure => {
                var plugin_iter = self.plugin_pane_map.keyIterator();
                while (plugin_iter.next()) |plugin_id| {
                    _ = self.bus.senders.sendToPlugin(.{ .update = .{
                        .plugin_id = plugin_id.*,
                        .bytes = "config:reload",
                    } }) catch {};
                }
            },

            // Command/terminal pane operations
            .rerun_command_pane => |p| {
                _ = self.bus.senders.sendToPty(.{ .close_pane = .{ .pane_id = p.pane_id } }) catch {};
                _ = self.bus.senders.sendToPty(.{ .new_pane = .{
                    .pane_id = p.pane_id,
                    .tab_id = 0,
                    .pid = 0,
                    .fd = -1,
                } }) catch {};
            },
            .resize_pane_with_id => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    tab.tiled_grid.focused_pane_id = pid;
                    tab.active_pane_id = pid;
                    const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
                    tab.tiled_grid.resizeAll(self.cols, pane_rows);
                }
            },
            .write_to_pane_id => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.getPane(pid)) |tp| tp.scrollToBottom();
                }
                // The plugin host allocated these bytes with the shared allocator;
                // hand ownership to the PTY writer (it frees after writing).
                _ = self.bus.senders.sendToPty(.{ .write_to_pane_id = .{
                    .pane_id = pid,
                    .bytes = p.bytes,
                    .free_after_use = true,
                } }) catch self.allocator.free(p.bytes);
            },
            .write_key_to_pane_id => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.getPane(pid)) |tp| tp.scrollToBottom();
                }
                _ = self.bus.senders.sendToPty(.{ .write_to_pane_id = .{
                    .pane_id = pid,
                    .bytes = p.bytes,
                    .free_after_use = true,
                } }) catch self.allocator.free(p.bytes);
            },
            .copy_text_to_clipboard => |p| {
                self.copySelectionText(p.text);
                self.allocator.free(p.text);
                self.renderToBus() catch {};
            },
            .change_host_directory => |p| {
                // `cwd` is owned by the plugin host.
                defer self.allocator.free(p.cwd);
                // Write OSC 7 escape sequence to tell the active terminal
                // about a CWD change (used by file browser plugins).
                if (self.tab_manager.activeTab()) |tab| {
                    const pane_id = tab.active_pane_id orelse return;
                    // OSC 7: ESC ] 7 ; file://localhost/PATH ST
                    const osc7 = std.fmt.allocPrint(self.allocator, "\x1b]7;file://localhost/{s}\x1b\\", .{p.cwd}) catch return;
                    // Ownership transfers to the PTY thread (shared allocator).
                    _ = self.bus.senders.sendToPty(.{ .write_to_pane_id = .{
                        .pane_id = pane_id,
                        .bytes = osc7,
                        .free_after_use = true,
                    } }) catch {
                        self.allocator.free(osc7);
                    };
                }
            },

            // Direct pane-by-pane operations
            .move_pane_with_pane_id => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    tab.tiled_grid.focused_pane_id = pid;
                    tab.active_pane_id = pid;
                }
            },
            .move_pane_with_pane_id_in_direction => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    tab.tiled_grid.focused_pane_id = pid;
                    tab.active_pane_id = pid;
                }
            },
            .clear_screen_for_pane_id => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    if (tab.getPane(pid)) |pane| pane.clear();
                }
            },
            .scroll_up_in_pane_id => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    if (tab.getPane(pid)) |pane| pane.scrollUp(1);
                    self.renderToBus() catch {};
                }
            },
            .scroll_down_in_pane_id => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    if (tab.getPane(pid)) |pane| pane.scrollDown(1);
                }
            },
            .scroll_to_top_in_pane_id => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    if (tab.getPane(pid)) |pane| pane.scrollUp(pane.grid.lines_above.items.len);
                }
            },
            .scroll_to_bottom_in_pane_id => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    if (tab.getPane(pid)) |pane| pane.scrollToBottom();
                }
            },
            .page_scroll_up_in_pane_id => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    if (tab.getPane(pid)) |pane| pane.scrollUp(10);
                }
            },
            .page_scroll_down_in_pane_id => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    if (tab.getPane(pid)) |pane| pane.scrollDown(10);
                }
            },
            .toggle_pane_id_fullscreen => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    tab.tiled_grid.focused_pane_id = pid;
                    tab.active_pane_id = pid;
                    const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
                    tab.toggleFullscreen(self.cols, pane_rows);
                    self.sendPtyResizeToAllPanes(tab);
                    self.sendPtyResizeToFloatingPanes(tab);
                }
            },
            .toggle_pane_embed_or_eject_for_pane_id => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    tab.tiled_grid.focused_pane_id = pid;
                    tab.active_pane_id = pid;
                    tab.toggleEmbedOrFloating();
                    self.resizeTabAndNotify(tab);
                }
            },

            // Tab operations by index
            .close_tab_with_index => |p| {
                if (p.tab_index < self.tab_manager.tabCount() and self.tab_manager.tabCount() > 1) {
                    self.tab_manager.switchTab(p.tab_index);
                    if (self.tab_manager.activeTab()) |tab| self.closeTabPanes(tab);
                    self.tab_manager.closeActiveTab();
                    self.resizeActiveTabIfNeeded();
                }
            },
            .break_panes_to_new_tab => |p| {
                defer self.allocator.free(p.pane_ids);
                if (self.tabLimitReached()) return;
                // Approximate multi-pane break by breaking focused pane to new tab
                if (p.pane_ids.len > 0) {
                    for (p.pane_ids) |pid| {
                        if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                            tab.tiled_grid.focused_pane_id = pid;
                            tab.active_pane_id = pid;
                            _ = self.tab_manager.breakFocusedPaneToNewTab();
                        }
                    }
                } else {
                    _ = self.tab_manager.breakFocusedPaneToNewTab();
                }
                // Both the source tab (pane removed) and the new tab changed layout.
                self.resizeAllTabsAndNotify();
            },
            .break_panes_to_tab_with_index => |p| {
                defer self.allocator.free(p.pane_ids);
                // Move focused pane to the specified tab index
                if (p.tab_index < self.tab_manager.tabCount()) {
                    if (self.tab_manager.breakFocusedPaneToNewTab() != null) self.resizeAllTabsAndNotify();
                }
            },

            // Plugin interactions
            .list_clients_to_plugin => |p| {
                const count = self.clients.count();
                const msg = std.fmt.allocPrint(self.allocator, "clients:{d}", .{count}) catch return;
                // Transfer ownership to the plugin thread (it frees with
                // `should_free`); the message is consumed asynchronously.
                _ = self.bus.senders.sendToPlugin(.{ .update = .{
                    .plugin_id = p.plugin_id,
                    .bytes = msg,
                    .should_free = true,
                } }) catch self.allocator.free(msg);
            },
            .toggle_pane_pinned => {
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.getActivePane()) |pane| {
                        const new_pinned = !self.pinned_panes.contains(pane.id);
                        if (new_pinned) {
                            self.pinned_panes.put(pane.id, {}) catch {};
                        } else {
                            _ = self.pinned_panes.remove(pane.id);
                        }
                        // Sync with FloatingPane.pinned if this pane is floating
                        if (tab.floating_grid.getIndexByPaneId(pane.id)) |fi| {
                            tab.floating_grid.setPinned(fi, new_pinned);
                        }
                    }
                }
                // Prevent the subsequent SwitchToMode "Normal" from hiding
                // the floating pane (keybinding: i→{TogglePanePinned; SwitchToMode "Normal"}).
                self.suppress_floating_hide = true;
                self.renderToBus() catch {};
            },
            .set_floating_pane_pinned => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (p.pinned) {
                    self.pinned_panes.put(pid, {}) catch {};
                } else {
                    _ = self.pinned_panes.remove(pid);
                }
                // Sync with FloatingPane.pinned
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.floating_grid.getIndexByPaneId(pid)) |fi| {
                        tab.floating_grid.setPinned(fi, p.pinned);
                    }
                }
            },
            .stack_panes => |p| {
                // `pane_ids` is owned by the producer (plugin host / route).
                defer self.allocator.free(p.pane_ids);
                // Store stacked pane IDs for later toggle
                if (p.pane_ids.len > 0) {
                    var list: std.ArrayList(u32) = .empty;
                    for (p.pane_ids) |pid| list.append(self.allocator, pid) catch {};
                    self.stacked_panes.put(p.pane_ids[0], list) catch list.deinit(self.allocator);
                }
            },
            .change_floating_panes_coordinates => |p| {
                // Floating pane coordinate changes are handled by the plugin
                // via changeFloatingPanesCoordinates host function
                _ = p;
                self.renderToBus() catch {};
            },

            // Multi-pane group operations
            .group_and_ungroup_panes => |p| {
                // Create a new group with the active pane
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.getActivePane()) |pane| {
                        var pane_list: std.ArrayList(u32) = .empty;
                        pane_list.append(self.allocator, pane.id) catch {};
                        self.pane_groups.put(self.next_group_id, .{
                            .group_id = self.next_group_id,
                            .pane_ids = pane_list,
                            .highlighted = false,
                        }) catch pane_list.deinit(self.allocator);
                        self.next_group_id += 1;
                    }
                }
                _ = p.client_id;
            },
            .highlight_and_unhighlight_panes => |p| {
                // Toggle highlight on all groups
                var g_iter = self.pane_groups.valueIterator();
                while (g_iter.next()) |g| g.highlighted = !g.highlighted;
                _ = p.client_id;
            },
            .float_multiple_panes => |p| {
                defer self.allocator.free(p.pane_ids);
                // Float each pane in the list
                for (p.pane_ids) |pid| {
                    if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                        tab.tiled_grid.focused_pane_id = pid;
                        tab.active_pane_id = pid;
                        tab.toggleEmbedOrFloating();
                        self.resizeTabAndNotify(tab);
                    }
                }
            },
            .embed_multiple_panes => |p| {
                defer self.allocator.free(p.pane_ids);
                // Embed each pane in the list
                for (p.pane_ids) |pid| {
                    if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                        tab.tiled_grid.focused_pane_id = pid;
                        tab.active_pane_id = pid;
                        tab.toggleEmbedOrFloating();
                        self.resizeTabAndNotify(tab);
                    }
                }
            },
            .toggle_pane_in_group => {
                if (self.tab_manager.activeTab()) |tab| {
                    if (tab.getActivePane()) |pane| {
                        var g_iter = self.pane_groups.valueIterator();
                        while (g_iter.next()) |g| {
                            // Toggle current pane in group
                            const existing = for (g.pane_ids.items) |pid| {
                                if (pid == pane.id) break true;
                            } else false;
                            if (existing) {
                                // Remove from group
                                if (std.mem.indexOfScalar(u32, g.pane_ids.items, pane.id)) |idx| {
                                    _ = g.pane_ids.swapRemove(idx);
                                }
                            } else {
                                g.pane_ids.append(self.allocator, pane.id) catch {};
                            }
                        }
                    }
                }
            },
            .toggle_group_marking => {
                // Toggle marking state on all groups
                var g_iter = self.pane_groups.valueIterator();
                while (g_iter.next()) |g| g.highlighted = !g.highlighted;
            },

            // Session/mouse/keyboard operations
            .session_sharing_status_change => |p| {
                const msg = if (p.sharing) "sharing:active" else "sharing:inactive";
                var plugin_iter = self.plugin_pane_map.keyIterator();
                while (plugin_iter.next()) |plugin_id| {
                    _ = self.bus.senders.sendToPlugin(.{ .update = .{
                        .plugin_id = plugin_id.*,
                        .bytes = msg,
                    } }) catch {};
                }
            },
            .set_mouse_selection_support => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (p.supported) {
                    self.mouse_selection_support.put(pid, {}) catch {};
                } else {
                    _ = self.mouse_selection_support.remove(pid);
                }
            },
            .intercept_key_presses => |p| {
                self.plugin_key_intercepts.put(p.plugin_id, p.client_id) catch {};
            },
            .clear_key_presses_intercepts => |p| {
                // Remove all intercept entries for this client
                var keys_to_remove: std.ArrayList(u32) = .empty;
                defer keys_to_remove.deinit(self.allocator);
                var k_iter = self.plugin_key_intercepts.keyIterator();
                while (k_iter.next()) |plugin_id| {
                    if (self.plugin_key_intercepts.get(plugin_id.*)) |cid| {
                        if (cid == p.client_id) {
                            keys_to_remove.append(self.allocator, plugin_id.*) catch {};
                        }
                    }
                }
                for (keys_to_remove.items) |pid| _ = self.plugin_key_intercepts.remove(pid);
            },
            .replace_pane_with_existing_pane => |p| {
                const old_pid: u32 = switch (p.old_pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                _ = p.new_pane_id;
                if (self.tab_manager.getTabByPaneId(old_pid)) |tab| {
                    tab.tiled_grid.closePane(old_pid);
                    if (tab.active_pane_id == old_pid) {
                        tab.active_pane_id = tab.tiled_grid.focused_pane_id;
                    }
                    _ = self.bus.senders.sendToPty(.{ .close_pane = .{ .pane_id = old_pid } }) catch {};
                    self.refreshTiledAfterPaneClose(tab);
                }
                _ = p.suppress;
            },

            // Watcher client operations
            .add_watcher_client => |p| {
                self.registerWatcher(p.client_id, p.cols, p.rows);
            },
            .remove_watcher_client => |p| {
                _ = self.watcher_clients.remove(p.client_id);
            },
            .set_followed_client => |p| {
                self.followed_client = p.client_id;
            },
            .watcher_terminal_resize => |p| {
                // Forward resize to the followed client's terminal
                if (self.followed_client) |fc| {
                    if (self.clients.getPtr(fc)) |client| {
                        _ = self.bus.senders.sendToPty(.{ .resize = .{
                            .tab_id = 0,
                            .cols = client.cols,
                            .rows = client.rows,
                        } }) catch {};
                    }
                }
                _ = p.client_id;
            },
            .clear_mouse_help_text => |p| {
                // Clear mouse help text notification for this client
                _ = self.bus.senders.sendToServer(.{ .clear_mouse_help_text = p.client_id }) catch {};
            },

            // Available layouts
            .update_available_layouts => {
                var plugin_iter = self.plugin_pane_map.keyIterator();
                while (plugin_iter.next()) |plugin_id| {
                    _ = self.bus.senders.sendToPlugin(.{ .update = .{
                        .plugin_id = plugin_id.*,
                        .bytes = "layout:update",
                    } }) catch {};
                }
            },

            // Plugin regex highlight operations
            .set_plugin_regex_highlights => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                const pattern = std.fmt.allocPrint(self.allocator, "plugin:{d}", .{p.plugin_id}) catch return;
                // Clean up old pattern if exists
                if (self.pane_regex_highlights.getPtr(pid)) |old| self.allocator.free(old.*);
                self.pane_regex_highlights.put(pid, pattern) catch self.allocator.free(pattern);
            },
            .clear_plugin_highlights => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.pane_regex_highlights.getPtr(pid)) |entry| {
                    self.allocator.free(entry.*);
                    _ = self.pane_regex_highlights.remove(pid);
                }
            },
            .clear_all_plugin_highlights => |p| {
                // Remove all regex highlights for this plugin
                var keys_to_remove: std.ArrayList(u32) = .empty;
                defer keys_to_remove.deinit(self.allocator);
                var h_iter = self.pane_regex_highlights.keyIterator();
                while (h_iter.next()) |pid| {
                    keys_to_remove.append(self.allocator, pid.*) catch {};
                }
                for (keys_to_remove.items) |pid| {
                    if (self.pane_regex_highlights.getPtr(pid)) |entry| {
                        self.allocator.free(entry.*);
                    }
                    _ = self.pane_regex_highlights.remove(pid);
                }
                _ = p.plugin_id;
            },

            // Deliver pipe data to a matching plugin (URL substring match).
            .cli_pipe_to_plugin => |p| {
                defer {
                    self.allocator.free(p.plugin);
                    if (p.payload.len > 0) self.allocator.free(p.payload);
                }
                if (p.plugin.len == 0) return;
                var iter = self.plugin_pane_map.iterator();
                var matched = false;
                while (iter.next()) |entry| {
                    const pp = entry.value_ptr.*;
                    if (pp.url.len > 0 and std.mem.indexOf(u8, pp.url, p.plugin) != null) {
                        matched = true;
                        const payload_dup = self.allocator.dupe(u8, p.payload) catch break;
                        _ = self.bus.senders.sendToPlugin(.{ .update = .{
                            .plugin_id = entry.key_ptr.*,
                            .bytes = payload_dup,
                            .should_free = true,
                        } }) catch {
                            self.allocator.free(payload_dup);
                        };
                    }
                }
                if (!matched) {
                    utils.logging.log(.warn, "screen", "pipe: no plugin pane matches '{s}'", .{p.plugin});
                }
            },

            // Pane render subscriptions
            .subscribe_to_pane_renders => |p| {
                // Dupe the pane IDs — the JSON parse arena is freed after dispatch.
                var sub = RenderSubscription{
                    .pane_ids = .empty,
                    .scrollback = p.scrollback,
                    .ansi = p.ansi,
                    .has_scrollback = p.scrollback != null,
                    .previous_hashes = std.AutoHashMap(u32, u64).init(self.allocator),
                };
                for (p.pane_ids) |pid| {
                    // Validate now: a pane that does not exist gets an error
                    // (cli exits 2) instead of being watched and immediately
                    // reported closed later.
                    const exists = switch (pid) {
                        .terminal => |id| findTerminalPane(self, id) != null,
                        .plugin => |id| blk: {
                            for (self.tab_manager.tabs.items) |*t| {
                                if (t.getPaneAny(id) != null) break :blk true;
                            }
                            break :blk false;
                        },
                    };
                    if (!exists) {
                        const label = switch (pid) {
                            .terminal => |id| std.fmt.allocPrint(self.allocator, "Pane terminal_{d} not found", .{id}),
                            .plugin => |id| std.fmt.allocPrint(self.allocator, "Pane plugin_{d} not found", .{id}),
                        } catch continue;
                        const lines = self.allocator.alloc([]const u8, 1) catch {
                            self.allocator.free(label);
                            continue;
                        };
                        lines[0] = label;
                        _ = self.bus.senders.sendToServer(.{ .log_error = .{
                            .client_id = p.client_id,
                            .lines = lines,
                        } }) catch {
                            self.allocator.free(label);
                            self.allocator.free(lines);
                        };
                        continue;
                    }
                    sub.pane_ids.append(self.allocator, pid) catch {};
                }
                // The route thread dupe'd these for us — free after copying.
                if (p.pane_ids.len > 0) self.allocator.free(p.pane_ids);
                // Every requested pane was unknown: the client already got a
                // log_error (and exits), so don't register an empty (= "all")
                // subscription.
                if (p.pane_ids.len > 0 and sub.pane_ids.items.len == 0) {
                    sub.pane_ids.deinit(self.allocator);
                    sub.previous_hashes.deinit();
                    return;
                }
                if (self.render_subscribers.fetchRemove(p.client_id)) |old| {
                    var old_sub = old.value;
                    old_sub.pane_ids.deinit(self.allocator);
                    old_sub.previous_hashes.deinit();
                }
                self.render_subscribers.put(p.client_id, sub) catch {
                    sub.pane_ids.deinit(self.allocator);
                    sub.previous_hashes.deinit();
                    return;
                };
                // Send an immediate snapshot so the CLI client gets content right away.
                self.notifyRenderSubscribers(true);
            },
            .notify_pane_closed_to_subscribers => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                var dead: std.ArrayList(ClientId) = .empty;
                defer dead.deinit(self.allocator);
                var s_iter = self.render_subscribers.iterator();
                while (s_iter.next()) |entry| {
                    const sub = entry.value_ptr;
                    var removed = false;
                    var i: usize = 0;
                    while (i < sub.pane_ids.items.len) {
                        const id: u32 = switch (sub.pane_ids.items[i]) {
                            .terminal => |n| n,
                            .plugin => |n| n,
                        };
                        if (id == pid) {
                            _ = sub.pane_ids.orderedRemove(i);
                            _ = sub.previous_hashes.remove(pid);
                            removed = true;
                        } else {
                            i += 1;
                        }
                    }
                    if (!removed) continue;
                    _ = self.bus.senders.sendToServer(.{ .subscribed_pane_closed = .{
                        .client_id = entry.key_ptr.*,
                        .pane_id = pid,
                    } }) catch {};
                    if (sub.pane_ids.items.len == 0) dead.append(self.allocator, entry.key_ptr.*) catch {};
                }
                for (dead.items) |cid| {
                    if (self.render_subscribers.fetchRemove(cid)) |old| {
                        var old_sub = old.value;
                        old_sub.pane_ids.deinit(self.allocator);
                        old_sub.previous_hashes.deinit();
                    }
                }
            },

            // Desktop notifications
            .desktop_notification_response => |p| {
                defer self.allocator.free(p.bytes);
                // Forward notification callback to all plugins
                var plugin_iter = self.plugin_pane_map.keyIterator();
                while (plugin_iter.next()) |plugin_id| {
                    _ = self.bus.senders.sendToPlugin(.{ .update = .{
                        .plugin_id = plugin_id.*,
                        .bytes = self.allocator.dupe(u8, p.bytes) catch continue,
                    } }) catch {};
                }
            },
            .plugin_subscribed_to_ansi_pane_contents => |p| {
                self.ansi_content_subscribers = p.subscribed;
            },
            .update_background_plugin_subscriptions => |p| {
                self.background_plugin_subscriptions.put(p.plugin_id, p.client_id) catch {};
            },
            .post_message_to_plugin => |p| {
                // Free plugin_url (not forwarded, allocated by sender with the shared allocator)
                if (p.plugin_url.len > 0) self.allocator.free(p.plugin_url);
                // Broadcast message to all plugins — dupe for each so they own their copy
                var plugin_iter = self.plugin_pane_map.keyIterator();
                while (plugin_iter.next()) |plugin_id| {
                    const msg_copy = self.allocator.dupe(u8, p.message) catch continue;
                    _ = self.bus.senders.sendToPlugin(.{ .update = .{
                        .plugin_id = plugin_id.*,
                        .bytes = msg_copy,
                        .should_free = true,
                    } }) catch {
                        self.allocator.free(msg_copy);
                    };
                }
                // Free the original message allocation
                if (p.message.len > 0) self.allocator.free(p.message);
            },
            .broadcast_mode_update => {
                const state = std.fmt.allocPrint(self.allocator, "mode:{s}", .{@tagName(self.mode)}) catch return;
                defer self.allocator.free(state);
                var plugin_iter = self.plugin_pane_map.keyIterator();
                while (plugin_iter.next()) |plugin_id| {
                    const owned = self.allocator.dupe(u8, state) catch continue;
                    _ = self.bus.senders.sendToPlugin(.{ .update = .{
                        .plugin_id = plugin_id.*,
                        .bytes = owned,
                        .should_free = true,
                    } }) catch self.allocator.free(owned);
                }
            },

            // Pane-id-targeted scroll/resize variants (CLI)
            .scroll_up_with_pane_id => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    if (tab.getPane(pid)) |pane| pane.scrollUp(1);
                }
            },
            .scroll_down_with_pane_id => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    if (tab.getPane(pid)) |pane| pane.scrollDown(1);
                }
            },
            .scroll_to_top_with_pane_id => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    if (tab.getPane(pid)) |pane| pane.scrollUp(pane.grid.lines_above.items.len);
                }
            },
            .scroll_to_bottom_with_pane_id => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    if (tab.getPane(pid)) |pane| pane.scrollToBottom();
                }
            },
            .page_scroll_up_with_pane_id => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    if (tab.getPane(pid)) |pane| pane.scrollUp(10);
                }
            },
            .page_scroll_down_with_pane_id => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    if (tab.getPane(pid)) |pane| pane.scrollDown(10);
                }
            },
            .half_page_scroll_up_with_pane_id => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    if (tab.getPane(pid)) |pane| pane.scrollUp(self.rows / 2);
                }
            },
            .half_page_scroll_down_with_pane_id => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    if (tab.getPane(pid)) |pane| pane.scrollDown(self.rows / 2);
                }
            },
            .resize_with_pane_id => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    tab.tiled_grid.focused_pane_id = pid;
                    tab.active_pane_id = pid;
                    if (p.direction) |d| {
                        var dir: @import("thread_bus.zig").Direction = @fromBackingInt(@intCast(@backingInt(d)));
                        // "decrease" shrinks the target pane (invert boundary move)
                        if (p.resize == .decrease) {
                            dir = switch (dir) {
                                .left => .right,
                                .right => .left,
                                .up => .down,
                                .down => .up,
                                .stacked => .stacked,
                            };
                        }
                        tab.resizeFocusedPane(dir, 0.05);
                    } else {
                        const rt: TiledPaneGrid.ResizeType = @fromBackingInt(@intCast(@backingInt(p.resize)));
                        tab.resizeFocusedPaneAll(rt, 0.05);
                    }
                    const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
                    tab.resize(self.cols, pane_rows);
                    self.sendPtyResizeToAllPanes(tab);
                }
            },
            .move_pane_with_pane_id_cli => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    tab.tiled_grid.focused_pane_id = pid;
                    tab.active_pane_id = pid;
                    if (p.direction) |d| {
                        tab.exitFullscreen();
                        const dir: @import("thread_bus.zig").Direction = @fromBackingInt(@intCast(@backingInt(d)));
                        tab.movePane(dir);
                        const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
                        tab.resize(self.cols, pane_rows);
                        self.sendPtyResizeToAllPanes(tab);
                    }
                }
            },
            .move_pane_backwards_with_pane_id => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    tab.tiled_grid.focused_pane_id = pid;
                    tab.active_pane_id = pid;
                    tab.focusPrevious();
                }
            },
            .clear_screen_with_pane_id => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    if (tab.getPane(pid)) |pane| pane.clear();
                }
            },
            .toggle_fullscreen_with_pane_id => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    tab.tiled_grid.focused_pane_id = pid;
                    tab.active_pane_id = pid;
                    const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
                    tab.toggleFullscreen(self.cols, pane_rows);
                    self.sendPtyResizeToAllPanes(tab);
                    self.sendPtyResizeToFloatingPanes(tab);
                }
            },
            .toggle_pane_embed_or_floating_with_pane_id => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    tab.tiled_grid.focused_pane_id = pid;
                    tab.active_pane_id = pid;
                    tab.toggleEmbedOrFloating();
                    self.resizeTabAndNotify(tab);
                }
            },
            .close_focus_with_pane_id => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    const old_tab_id = tab.id;
                    const old_pane_id = tab.active_pane_id;
                    tab.exitFullscreen();
                    tab.tiled_grid.closePane(pid);
                    if (tab.active_pane_id == pid) {
                        tab.active_pane_id = tab.tiled_grid.focused_pane_id;
                    }
                    _ = self.bus.senders.sendToPty(.{ .close_pane = .{ .pane_id = pid } }) catch {};
                    self.settleModeAfterFocusChange(old_tab_id, old_pane_id, 0);
                    self.refreshTiledAfterPaneClose(tab);
                    self.renderToBus() catch {};
                }
            },
            .rename_pane_with_pane_id => |p| {
                defer if (p.name.len > 0) self.allocator.free(p.name);
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    if (tab.getPane(pid)) |pane| pane.setTitle(p.name);
                }
            },
            .undo_rename_pane_with_pane_id => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.tab_manager.getTabByPaneId(pid)) |tab| {
                    if (tab.getPane(pid)) |pane| pane.undoRename();
                }
            },
            .toggle_pane_pinned_with_pane_id => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (self.pinned_panes.contains(pid)) {
                    _ = self.pinned_panes.remove(pid);
                } else {
                    self.pinned_panes.put(pid, {}) catch {};
                }
            },
            .focus_pane_with_pane_id => |p| {
                const pid: u32 = switch (p.pane_id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                // Switch to the pane's tab and focus it (tiled or floating).
                if (self.tab_manager.getTabByPaneId(pid)) |target| {
                    const tid = target.id;
                    const old_tab_id = if (self.tab_manager.activeTab()) |t| t.id else null;
                    const old_pane_id = if (self.tab_manager.activeTab()) |t| t.active_pane_id else null;
                    self.tab_manager.switchTabById(tid);
                    if (self.tab_manager.getTabById(tid)) |t| {
                        if (t.tiled_grid.containsPane(pid)) {
                            t.setActivePane(pid);
                        } else if (t.floating_grid.getIndexByPaneId(pid)) |_| {
                            // Also raises the floating pane to the top.
                            t.setActivePane(pid);
                        }
                    }
                    self.settleModeAfterFocusChange(old_tab_id, old_pane_id, 0);
                    self.clear_screen_on_next_render = true;
                    self.renderToBus() catch {};
                }
            },

            // Tab-id-targeted operations (CLI)
            .undo_rename_tab_with_tab_id => |p| {
                if (self.tab_manager.getTabById(p.tab_id)) |tab| tab.undoRename();
            },
            .toggle_active_sync_tab_with_tab_id => |p| {
                if (self.tab_manager.getTabById(p.tab_id)) |tab| tab.synced = !tab.synced;
            },
            .toggle_floating_panes_with_tab_id => |p| {
                if (self.tab_manager.getTabById(p.tab_id)) |tab| {
                    const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
                    const pid = self.tab_manager.allocatePaneId();
                    if (tab.cycleFloatingPanes(self.cols, pane_rows, pid)) |npid| {
                        self.spawnFloatingPanePty(tab, npid);
                    }
                }
            },
            .previous_swap_layout_with_tab_id => |p| {
                if (self.tab_manager.getTabById(p.tab_id)) |tab| tab.swapLayout();
            },
            .next_swap_layout_with_tab_id => |p| {
                if (self.tab_manager.getTabById(p.tab_id)) |tab| tab.swapLayout();
            },
            .move_tab_with_tab_id => |p| {
                // Switch to the target tab, then move it in the requested direction.
                if (self.tab_manager.tabCount() > 1) {
                    self.tab_manager.switchTabById(p.tab_id);
                    const dir: @import("thread_bus.zig").Direction = @fromBackingInt(@intCast(@backingInt(p.direction)));
                    self.tab_manager.moveTab(dir);
                }
            },
        }
    }

    /// Handle a plugin load instruction: generate plugin_id, send to plugin thread.
    /// Strings are duplicated to outlive the IPC message arena.
    /// The original p.file_path and p.configuration pointers (from the server thread)
    /// are freed here after duplication.
    fn handlePluginLoad(self: *ScreenThread, _: []const u8, p: PluginPanePayload) void {
        // The producer (route thread, plugin host or the server's plugin-action
        // dispatcher) allocated these with the shared allocator and handed ownership
        // over; the copies we keep are made below.
        defer {
            if (p.file_path.len > 0) self.allocator.free(p.file_path);
            if (p.configuration.len > 0) self.allocator.free(p.configuration);
            if (p.pane_name) |nm| {
                if (nm.len > 0) self.allocator.free(nm);
            }
        }
        const plugin_id = self.next_plugin_id;
        self.next_plugin_id += 1;
        const file_path = self.allocator.dupe(u8, p.file_path) catch return;
        const config = if (p.configuration.len > 0)
            self.allocator.dupe(u8, p.configuration) catch {
                self.allocator.free(file_path);
                return;
            }
        else
            "";
        if (self.bus.senders.to_plugin) |sender| {
            sender.send(.{ .load = .{
                .plugin_id = plugin_id,
                .file_path = file_path,
                .configuration = config,
            } }) catch {
                self.allocator.free(file_path);
                if (config.len > 0) self.allocator.free(config);
            };
        } else {
            // No plugin channel — file_path/config would leak.
            self.allocator.free(file_path);
            if (config.len > 0) self.allocator.free(config);
        }

        // Create a PluginPane and insert it into the BSP layout
        const pane_title = p.pane_name orelse file_path;
        const pp = self.allocator.create(PluginPane) catch return;
        pp.* = PluginPane.init(plugin_id, pane_title, self.allocator);
        // Record the plugin's source URL for `zeg pipe --plugin` matching.
        pp.url = self.allocator.dupe(u8, p.file_path) catch "";
        self.plugin_pane_map.put(plugin_id, pp) catch {
            pp.deinit();
            self.allocator.destroy(pp);
        };
        if (self.tab_manager.activeTab()) |tab| {
            tab.newPaneFromUnion(Pane{ .plugin = pp }, null) catch {};
        }
    }

    /// Encode a mouse event as an SGR / legacy mouse report for the PTY of
    /// `tp`, using 0-based pane-content-relative coordinates `cx`/`cy`.
    /// Returns null when the pane's negotiated tracking mode does not want
    /// this event (e.g. plain motion in normal mode).
    fn encodeMouseEventForPane(self: *ScreenThread, tp: *TerminalPane, m: MouseEventPayload, cx: usize, cy: usize) ?[]u8 {
        return encodeMouseEvent(self.allocator, tp.mouse_tracking, tp.mouse_mode, m, cx, cy);
    }

    /// Zeg's "faux scrolling": an alternate-screen pane has no scrollback
    /// of its own (the full-screen app owns the viewport), so a mouse-wheel
    /// event that the app did not subscribe to is translated into `count`
    /// up/down arrow presses for the app to handle itself. This is what makes
    /// the wheel scroll nano, pagers and other TUIs. When the app enabled
    /// application-cursor-keys mode (DECCKM) the arrows must use SS3 (`ESC O`)
    /// rather than CSI (`ESC [`), matching zeg's input adjustment.
    fn fauxScrollAltScreen(self: *ScreenThread, tp: *TerminalPane, up: bool, count: usize) void {
        const seq: []const u8 = if (tp.grid.app_cursor_keys)
            (if (up) "\x1bOA" else "\x1bOB")
        else if (up) "\x1b[A" else "\x1b[B";
        var i: usize = 0;
        while (i < count) : (i += 1) {
            // Separate writes so a future cursor-keys adjustment sees each key.
            _ = self.bus.senders.sendToPty(.{ .write_to_pane_id = .{ .pane_id = tp.id, .bytes = seq } }) catch {};
        }
    }

    /// Plain text for the clipboard: ANSI escape sequences (colours,
    /// background, cursor control, OSC titles/hyperlinks, ...) and other
    /// control characters are removed; newlines and tabs are kept. Selection
    /// text from the grid is already plain, but plugin/app copy requests may
    /// carry styled text. Caller owns the returned slice.
    fn clipboardPlainText(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(allocator);
        utils.data.appendPasteText(&buf, allocator, text);
        return buf.toOwnedSlice(allocator);
    }

    /// True when this server runs on a host reached over SSH. A configured
    /// `copy_command` then only updates the server host's clipboard, so copy
    /// operations must also emit OSC 52 for the user's local terminal.
    fn isSshSession() bool {
        return std.c.getenv("SSH_CONNECTION") != null or std.c.getenv("SSH_TTY") != null;
    }

    /// Clipboard command used when the user did not configure `copy_command`.
    ///
    /// OSC 52 is the portable default, but macOS Terminal.app does not
    /// implement it: copies silently leave the system pasteboard untouched,
    /// so Cmd+V pastes stale content. `pbcopy` ships with macOS and sets the
    /// pasteboard directly, which matches what zellij users configure via
    /// `copy_command "pbcopy"`. Other platforms keep OSC 52 only, like zellij.
    fn platformCopyCommand() ?[]const u8 {
        return if (builtin.os.tag == .macos) "pbcopy" else null;
    }

    /// Resolve the command that receives copied text: the configured
    /// `copy_command`, or the platform default when it is unset/empty.
    /// `implicit` reports the fallback so callers can also send OSC 52 and
    /// word the status hint accordingly.
    fn resolveCopyCommand(configured: ?[]const u8) struct { command: ?[]const u8, implicit: bool } {
        if (configured) |cmd| {
            if (cmd.len > 0) return .{ .command = cmd, .implicit = false };
        }
        if (platformCopyCommand()) |cmd| return .{ .command = cmd, .implicit = true };
        return .{ .command = null, .implicit = false };
    }

    /// Command exported to child TUIs (`ZEG_COPY_COMMAND`, used by the file
    /// tree to copy paths). Null leaves OSC 52 as the only mechanism.
    fn effectiveCopyCommand(self: *const ScreenThread) ?[]const u8 {
        return resolveCopyCommand(self.copy_command).command;
    }

    /// Replace the in-memory clipboard with `text` (truncated to
    /// `MAX_CLIPBOARD_BYTES`). Allocation failures leave the old buffer
    /// intact, so a failed store never breaks the copy path.
    fn storeClipboard(self: *ScreenThread, text: []const u8) void {
        const capped = text[0..@min(text.len, MAX_CLIPBOARD_BYTES)];
        self.clipboard_buffer.clearRetainingCapacity();
        self.clipboard_buffer.appendSlice(self.allocator, capped) catch {};
    }

    /// Paste the in-memory clipboard into the focused pane (`Ctrl+v`). The
    /// text goes through `sendPasteToPane`, so bracketed-paste mode and the
    /// visible-text-only filter apply exactly as for terminal-native pastes.
    /// An empty buffer shows a status hint instead of silently doing nothing.
    fn pasteFromClipboard(self: *ScreenThread) void {
        if (self.clipboard_buffer.items.len == 0) {
            self.showStatusHint(" Clipboard is empty ");
            return;
        }
        const tab = self.tab_manager.activeTab() orelse return;
        if (tab.synced) {
            var rects_buf: [MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
            const rect_count = tab.tiled_grid.collectPaneRects(&rects_buf);
            for (rects_buf[0..rect_count]) |rect| {
                switch (rect.pane) {
                    .terminal => |tp| self.sendPasteToPane(tp, self.clipboard_buffer.items),
                    .plugin => {},
                }
            }
            self.renderToBus() catch {};
            return;
        }
        const pane = tab.getActivePane() orelse return;
        // `sendPasteToPane` jumps the pane to the tail of its output (that is
        // where the pasted text and the cursor are). Repaint right away so the
        // view moves even when the application inside the pane does not echo
        // the paste (TUI apps, bracketed paste into vim, ...) — after a yank
        // the view is deliberately left scrolled up.
        self.sendPasteToPane(pane, self.clipboard_buffer.items);
        self.renderToBus() catch {};
    }

    /// Copy `text` using the configured (or platform-default) clipboard
    /// command and/or OSC 52, and flash the matching status-bar hint for ~2s.
    ///
    /// OSC 52 is sent whenever no command is used, when the command is only
    /// the platform fallback (macOS `pbcopy`, so web clients still get the
    /// text), over SSH (the command can only update the *server's* clipboard)
    /// and whenever a web client is attached (the browser only understands
    /// OSC 52).
    fn copySelectionText(self: *ScreenThread, text: []const u8) void {
        if (text.len == 0) return;
        // Copy plain text only: strip ANSI styles/control sequences and other
        // control characters before handing the text to `copy_command`, OSC 52
        // or the client. Selection text from the grid is already plain; this
        // also covers plugin/app copy requests that carry styled text.
        const plain = clipboardPlainText(self.allocator, text) catch return;
        defer self.allocator.free(plain);
        if (plain.len == 0) return;
        // Keep the copied text in memory as well: Ctrl+v pastes it back into
        // any pane even when the host terminal ignores OSC 52 or the copy only
        // went to `copy_command`.
        self.storeClipboard(plain);
        const selection: u8 = if (self.copy_clipboard_primary) 'p' else 'c';
        const resolved = resolveCopyCommand(self.copy_command);
        if (resolved.command) |cmd| copyToCommand(cmd, plain);
        const send_osc52 = resolved.command == null or
            resolved.implicit or
            isSshSession() or
            self.hasWebClient();
        if (send_osc52) {
            // Forward the selection to the client's terminal via OSC 52. This
            // is what makes the copy land on the machine the user is typing
            // on — also over SSH, where a local command would only set the
            // *server's* clipboard. Web clients decode it in the browser and
            // never see a native clipboard command.
            self.forwardClipboardToOuterTerminal(plain, selection);
            self.copy_hint = if (resolved.command == null and self.copy_clipboard_primary)
                " Text copied to selection "
            else
                " Text copied to system clipboard ";
        } else {
            self.copy_hint = " Text piped to external command ";
        }
        self.copy_hint_until_ms = monotonicMs() + 2000;
    }

    /// Track a left-button press and report whether it is a double-click:
    /// same pane and cell as the previous press, within 400 ms.
    fn recordClickForWordSelect(self: *ScreenThread, pane_id: u32, x: usize, y: usize, now_ms: i64) bool {
        const same_click = self.mouse_last_click_pane_id == pane_id and
            self.mouse_last_click_x == x and
            self.mouse_last_click_y == y and
            now_ms -| self.mouse_last_click_ms <= 400;
        self.mouse_click_count = if (same_click) @min(self.mouse_click_count + 1, 3) else 1;
        self.mouse_last_click_pane_id = pane_id;
        self.mouse_last_click_x = x;
        self.mouse_last_click_y = y;
        self.mouse_last_click_ms = now_ms;
        return self.mouse_click_count == 2;
    }

    /// True while COPY mode is extending a selection (`v`/`Space` started it).
    ///
    /// Drives the status bar's `v` hint: while a selection is active that tile
    /// is labelled `Selecting` and its title takes the selected background, so
    /// the menu shows that a second press would clear the selection (and `y`
    /// would yank it).
    fn copySelectionActive(self: *ScreenThread) bool {
        if (self.mode != .copy) return false;
        const tab = self.tab_manager.activeTab() orelse return false;
        const pane = tab.getActivePane() orelse return false;
        const sel = if (pane.selection) |*s| s else return false;
        return sel.active;
    }

    /// Copy the pane's active mouse selection (if any) and clear it. Called on
    /// left-button release so a drag-to-select copies, matching zeg.
    fn copyMouseSelection(self: *ScreenThread, tp: *TerminalPane) void {
        if (!self.copy_on_select) return;
        const sel = if (tp.selection) |*s| s else return;
        if (!sel.active) return;
        const text = sel.getSelectedText(&tp.grid, self.allocator) catch return;
        defer self.allocator.free(text);
        self.copySelectionText(text);
        tp.selection = null;
    }

    /// Ask the registered link plugin to open a clicked link. The plugin then
    /// calls the host `open_url` import, keeping the system opener policy in
    /// one place. Returns false when the plugin is gone or the event could not
    /// be encoded, so the caller can fall back to opening it directly.
    fn sendHighlightClick(self: *ScreenThread, plugin_id: u32, pane_id: u32, url: []const u8) bool {
        var pb_buf = std.ArrayList(u8).empty;
        defer pb_buf.deinit(self.allocator);
        var w = utils.plugin_api.pb.encode.Writer{ .buf = &pb_buf, .allocator = self.allocator };
        utils.plugin_api.pb.codec.encodeEvent(&w, .{ .highlight_clicked = .{
            .pane_id = .{ .terminal = pane_id },
            .pattern = "url",
            .matched_string = url,
            .context = &.{},
        } }) catch return false;

        const owned = self.allocator.dupe(u8, pb_buf.items) catch return false;
        _ = self.bus.senders.sendToPlugin(.{ .update = .{
            .plugin_id = plugin_id,
            .bytes = owned,
            .should_free = true,
        } }) catch {
            self.allocator.free(owned);
            return false;
        };
        return true;
    }

    /// Hand a clicked link to the background-jobs thread, which opens it with
    /// the OS default handler (`open` / `xdg-open`). Returns false when the
    /// row vanished (e.g. scrollback changed between hit-test and click).
    fn openLink(self: *ScreenThread, tp: *TerminalPane, hit: LinkHit, client_id: ClientId) bool {
        const raw = linkTextForHit(self.allocator, tp, hit) catch return false;
        var url = raw;
        if (hit.span.kind == .email) {
            url = std.fmt.allocPrint(self.allocator, "mailto:{s}", .{raw}) catch {
                self.allocator.free(raw);
                return false;
            };
            self.allocator.free(raw);
        }

        // A web client must open the link in its own browser, not on the
        // server. The gateway forwards ServerToClientMsg as JSON; the page
        // handles `open_url` with window.open.
        if (self.clients.get(client_id)) |state| {
            if (state.is_web) {
                _ = self.bus.senders.sendToServer(.{ .open_url_to_client = .{
                    .client_id = client_id,
                    .url = url,
                } }) catch {
                    self.allocator.free(url);
                    return false;
                };
                return true;
            }
        }

        // Plain native client over SSH: there is no way to execute a browser
        // on the client machine. Copy the URL through OSC 52 (which the local
        // terminal handles) and tell the user to paste it. A configured
        // ZEG_OPEN_URL_COMMAND takes precedence and reaches the plugin/background
        // path below.
        if (isSshWithoutUrlCommand()) {
            self.forwardClipboardToClient(client_id, url, 'c');
            self.showStatusHint(" SSH: URL copied to local clipboard ");
            self.allocator.free(url);
            return true;
        }

        if (self.link_plugin_id) |plugin_id| {
            if (self.plugin_pane_map.contains(plugin_id)) {
                if (self.sendHighlightClick(plugin_id, tp.id, url)) {
                    self.allocator.free(url);
                    return true;
                }
            }
        }

        _ = self.bus.senders.sendToBackgroundJobs(.{ .open_url = .{ .url = url } }) catch {
            self.allocator.free(url);
            return false;
        };
        return true;
    }

    /// Write a paste to a pane, wrapping it in bracketed-paste markers when
    /// the pane's application requested bracketed paste mode.
    fn sendPasteToPane(self: *ScreenThread, tp: *TerminalPane, content: []const u8) void {
        tp.scrollToBottom();
        // Pasted text can carry ANSI styling (colours, background) as well as
        // cursor/OSC/DCS control sequences — e.g. when copying from a coloured
        // terminal. Paste only the visible text: keep newlines/tabs and drop
        // every escape sequence and control character.
        var filtered: std.ArrayList(u8) = .empty;
        defer filtered.deinit(self.allocator);
        utils.data.appendPasteText(&filtered, self.allocator, content);
        if (filtered.items.len == 0) return;
        // `content` may point into the caller's message; the PTY consumes the
        // bytes asynchronously, so hand it an owned copy.
        const copy = self.allocator.dupe(u8, filtered.items) catch return;
        if (tp.bracketed_paste) {
            _ = self.bus.senders.sendToPty(.{ .write_to_pane_id = .{ .pane_id = tp.id, .bytes = "\x1b[200~" } }) catch {};
            _ = self.bus.senders.sendToPty(.{ .write_to_pane_id = .{ .pane_id = tp.id, .bytes = copy, .free_after_use = true } }) catch {
                self.allocator.free(copy);
            };
            _ = self.bus.senders.sendToPty(.{ .write_to_pane_id = .{ .pane_id = tp.id, .bytes = "\x1b[201~" } }) catch {};
        } else {
            _ = self.bus.senders.sendToPty(.{ .write_to_pane_id = .{ .pane_id = tp.id, .bytes = copy, .free_after_use = true } }) catch {
                self.allocator.free(copy);
            };
        }
    }

    /// Re-layout tiled panes and notify their PTYs after a tiled pane was
    /// closed. `TiledPaneGrid.closePane` promotes the survivor but the caller
    /// still has to repaint the whole tab: without this, the closed pane's
    /// cells stay on screen until the terminal is resized.
    fn refreshTiledAfterPaneClose(self: *ScreenThread, tab: *Tab) void {
        const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
        tab.resize(self.cols, pane_rows);
        self.sendPtyResizeToAllPanes(tab);
        self.clear_screen_on_next_render = true;
    }

    /// Re-layout one tab and tell all of its panes (tiled and floating) their
    /// new content size. Any operation that adds, removes, or moves panes
    /// changes the size of the surviving panes; without this their PTY child
    /// processes never receive SIGWINCH and keep drawing at the old size until
    /// an unrelated terminal resize or new pane happens.
    fn resizeTabAndNotify(self: *ScreenThread, tab: *Tab) void {
        const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
        tab.resize(self.cols, pane_rows);
        self.sendPtyResizeToAllPanes(tab);
        self.sendPtyResizeToFloatingPanes(tab);
    }

    /// Re-layout and notify every tab. Used after moving a pane between tabs
    /// (break-pane), where both the source and destination layouts changed.
    fn resizeAllTabsAndNotify(self: *ScreenThread) void {
        const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
        for (self.tab_manager.tabs.items) |*tab| {
            tab.resize(self.cols, pane_rows);
            self.sendPtyResizeToAllPanes(tab);
            self.sendPtyResizeToFloatingPanes(tab);
        }
    }

    /// Send PTY resize signals to all panes so shells know their new dimensions.
    ///
    /// A fullscreen tiled pane is rendered at the full content area even though
    /// its BSP rect stays at the original size; its PTY must get the fullscreen
    /// dimensions too, otherwise full-screen TUIs (file-tree, vim, ...) keep
    /// drawing only their old sub-area until the next resize.
    fn sendPtyResizeToAllPanes(self: *ScreenThread, tab: *Tab) void {
        var rects_buf: [MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
        const rect_count = tab.tiled_grid.collectPaneRects(&rects_buf);
        const content_rows = self.rows -| CHROME_HEIGHT;
        const fullscreen_id = tab.tiled_grid.fullscreen_pane_id;
        for (rects_buf[0..rect_count]) |rect| {
            const has_frame = tab.tiled_grid.framesVisible() and !rect.borderless;
            const fadj: usize = if (has_frame) 2 else 0;
            const is_fullscreen = fullscreen_id != null and fullscreen_id.? == rect.pane.id();
            const area_cols = if (is_fullscreen) self.cols else rect.cols;
            const area_rows = if (is_fullscreen) content_rows else rect.rows;
            const pc = if (area_cols > fadj) area_cols - fadj else 1;
            const pr = if (area_rows > fadj) area_rows - fadj else 1;
            _ = self.bus.senders.sendToPty(.{ .resize_pane = .{
                .pane_id = rect.pane.id(),
                .cols = @intCast(pc),
                .rows = @intCast(pr),
            } }) catch {};
        }
    }

    /// Send every floating pane's content size to its PTY (used after Alt+A
    /// tiles/restores the floating panes).
    fn sendPtyResizeToFloatingPanes(self: *ScreenThread, tab: *Tab) void {
        for (tab.floating_grid.panes.items) |*fp| {
            _ = self.bus.senders.sendToPty(.{ .resize_pane = .{
                .pane_id = fp.pane.id,
                .cols = @intCast(if (fp.cols > 2) fp.cols - 2 else 1),
                .rows = @intCast(if (fp.rows > 2) fp.rows - 2 else 1),
            } }) catch {};
        }
    }

    /// Start a mouse-driven pane resize when the user clicks on a frame border.
    fn tryStartPaneResize(self: *ScreenThread, info: PaneAtScreenPos, scr_x: usize, scr_y: usize) void {
        const rect = info.rect;
        const pane_y_offset: usize = 1;
        const pane_top = rect.y + pane_y_offset;
        const pane_left = rect.x;

        const edge = mapMouseToPaneEdge(scr_x, scr_y, pane_top, pane_left, rect.cols, rect.rows) orelse return;

        const tab = self.tab_manager.activeTab() orelse return;
        if (tab.tiled_grid.pane_count <= 1) return;

        tab.setActivePane(rect.pane.id());
        self.mouse_resize_state = .{
            .pane_id = rect.pane.id(),
            .edge = edge,
            .start_x = scr_x,
            .start_y = scr_y,
        };
        self.renderToBus() catch {};
    }

    /// Handle mouse motion during an active resize drag.
    fn handleResizeMotion(self: *ScreenThread, tab: *Tab, m: MouseEventPayload, scr_x: usize, scr_y: usize) !void {
        const state = self.mouse_resize_state orelse return;

        const delta_x: i64 = @as(i64, @intCast(scr_x)) - @as(i64, @intCast(state.start_x));
        const delta_y: i64 = @as(i64, @intCast(scr_y)) - @as(i64, @intCast(state.start_y));

        var h_delta: i64 = 0;
        var v_delta: i64 = 0;

        switch (state.edge) {
            .left, .top_left, .bottom_left => h_delta = -delta_x,
            .right, .top_right, .bottom_right => h_delta = delta_x,
            .top, .bottom => {},
        }
        switch (state.edge) {
            .top, .top_left, .top_right => v_delta = -delta_y,
            .bottom, .bottom_left, .bottom_right => v_delta = delta_y,
            .left, .right => {},
        }

        if (h_delta == 0 and v_delta == 0) return;

        const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
        tab.tiled_grid.resizePaneByMouseDelta(state.pane_id, h_delta, v_delta, self.cols, pane_rows);
        tab.resize(self.cols, pane_rows);
        self.sendPtyResizeToAllPanes(tab);

        // Update the start position so deltas accumulate incrementally.
        if (self.mouse_resize_state) |*rs| {
            rs.start_x = scr_x;
            rs.start_y = scr_y;
        }

        _ = m; // unused in handler, but kept for symmetry
        self.renderToBus() catch {};
    }

    /// Handle mouse release during an active resize drag.
    fn handleResizeRelease(self: *ScreenThread, tab: *Tab) void {
        _ = tab;
        self.mouse_resize_state = null;
        self.renderToBus() catch {};
    }

    /// Start a floating pane drag — resize if on a non-title border, move if on
    /// the top frame row (title bar).
    fn tryStartFloatingPaneDrag(self: *ScreenThread, tab: *Tab, info: PaneAtScreenPos, scr_x: usize, scr_y: usize) void {
        const rect = info.rect;
        const pane_y_offset: usize = 1;
        const pane_top = rect.y + pane_y_offset;
        const pane_left = rect.x;

        const edge = mapMouseToPaneEdge(scr_x, scr_y, pane_top, pane_left, rect.cols, rect.rows) orelse return;

        const is_title_bar = edge == .top;
        self.floating_drag_state = .{
            .pane_id = rect.pane.id(),
            .mode = if (is_title_bar) .move else .resize,
            .edge = edge,
            .start_x = scr_x,
            .start_y = scr_y,
        };

        // Focus the floating pane on click
        tab.setActivePane(rect.pane.id());
        self.renderToBus() catch {};
    }

    /// Handle mouse motion during a floating pane drag.
    fn handleFloatingDragMotion(self: *ScreenThread, tab: *Tab, m: MouseEventPayload, scr_x: usize, scr_y: usize) !void {
        const state = self.floating_drag_state orelse return;
        const fi = tab.floating_grid.getIndexByPaneId(state.pane_id) orelse return;
        const fp = &tab.floating_grid.panes.items[fi];

        const delta_x: i64 = @as(i64, @intCast(scr_x)) - @as(i64, @intCast(state.start_x));
        const delta_y: i64 = @as(i64, @intCast(scr_y)) - @as(i64, @intCast(state.start_y));

        switch (state.mode) {
            .move => {
                // Move: adjust x/y by delta, clamp so the entire pane stays
                // inside the tab's content area. The top row is the tab bar and
                // the bottom row is the status bar (CHROME_HEIGHT rows in
                // total), so the pane's frame must end above the status bar;
                // overshooting also makes text wrap and leaves "shadows".
                const content_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
                const new_x = @max(0, @as(i64, @intCast(fp.x)) + delta_x);
                const new_y = @max(0, @as(i64, @intCast(fp.y)) + delta_y);
                const max_x = @as(i64, @intCast(self.cols -| fp.cols));
                const max_y = @as(i64, @intCast(content_rows -| fp.rows));
                fp.x = @intCast(@min(new_x, max_x));
                fp.y = @intCast(@min(new_y, max_y));
            },
            .resize => {
                // Resize: compute new position and size from edge drag.
                // For left/top edges, fp.x/fp.y must also change (not just cols/rows).
                const min_cols: i64 = 10;
                const min_rows: i64 = 3;
                // Tab bar (top) and status bar (bottom) are chrome: a resize
                // drag must keep the whole frame inside the content area.
                const content_rows: i64 = @intCast(if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1);
                const content_cols: i64 = @intCast(self.cols);

                // Desired left/right/top/bottom edges (0-based content coords)
                var left = @as(i64, @intCast(fp.x));
                var right = left + @as(i64, @intCast(fp.cols));
                var top = @as(i64, @intCast(fp.y));
                var bottom = top + @as(i64, @intCast(fp.rows));

                switch (state.edge) {
                    .left, .top_left, .bottom_left => {
                        left += delta_x;
                    },
                    .right, .top_right, .bottom_right => {
                        right += delta_x;
                    },
                    .top, .bottom => {},
                }
                switch (state.edge) {
                    .top, .top_left, .top_right => {
                        top += delta_y;
                    },
                    .bottom, .bottom_left, .bottom_right => {
                        bottom += delta_y;
                    },
                    .left, .right => {},
                }

                // Enforce minimum size: if an edge is dragged past minimum,
                // push the opposite edge out instead of shrinking further.
                if (right - left < min_cols) {
                    switch (state.edge) {
                        .left, .top_left, .bottom_left => left = right - min_cols,
                        .right, .top_right, .bottom_right => right = left + min_cols,
                        else => right = left + min_cols,
                    }
                }
                if (bottom - top < min_rows) {
                    switch (state.edge) {
                        .top, .top_left, .top_right => top = bottom - min_rows,
                        .bottom, .bottom_left, .bottom_right => bottom = top + min_rows,
                        else => bottom = top + min_rows,
                    }
                }

                // Clamp to the content area (never the tab bar or status bar).
                const max_left = @max(0, content_cols - min_cols);
                const max_top = @max(0, content_rows - min_rows);
                left = @min(@max(left, 0), max_left);
                top = @min(@max(top, 0), max_top);
                right = @min(@max(right, left + min_cols), content_cols);
                bottom = @min(@max(bottom, top + min_rows), content_rows);

                fp.x = @intCast(left);
                fp.y = @intCast(top);
                const new_cols: usize = @intCast(right - left);
                const new_rows: usize = @intCast(bottom - top);
                tab.floating_grid.resizePane(fi, new_cols, new_rows);

                // Notify PTY of new dimensions
                _ = self.bus.senders.sendToPty(.{ .resize_pane = .{
                    .pane_id = state.pane_id,
                    .cols = @intCast(new_cols -| 2),
                    .rows = @intCast(new_rows -| 2),
                } }) catch {};
            },
        }

        // Update start position for incremental delta accumulation
        self.floating_drag_state.?.start_x = scr_x;
        self.floating_drag_state.?.start_y = scr_y;
        _ = m;
        self.renderToBus() catch {};
    }

    /// Handle mouse release during a floating pane drag.
    fn handleFloatingDragRelease(self: *ScreenThread, tab: *Tab) void {
        _ = tab;
        self.floating_drag_state = null;
        self.renderToBus() catch {};
    }

    /// Update the pane title to show search indicator "🔍 query [opts] [n/N] or [M]".
    /// Shows `[r]` for regex, `[cw]` for options when regex is off.
    /// When a match is selected: "🔍 query [opts] [n/M]"
    /// When no match selected but results exist: "🔍 query [opts] [M]"
    /// When no results: "🔍 query [opts]"
    fn updateSearchTitle(self: *ScreenThread, pane: *TerminalPane) void {
        const total = pane.search_state.results.items.len;
        var opt_buf: [4]u8 = undefined;
        var opt_len: usize = 0;

        // Options are ordered "cw" (case-sensitive before whole-word), as
        // documented above; regex takes the place of whole-word since the two
        // are mutually exclusive.
        if (pane.search_state.case_sensitive) {
            opt_buf[opt_len] = 'c';
            opt_len += 1;
        }
        if (pane.search_state.whole_word) {
            opt_buf[opt_len] = 'w';
            opt_len += 1;
        } else if (pane.search_state.regex) {
            opt_buf[opt_len] = 'r';
            opt_len += 1;
        }

        const search_title = if (total > 0 and pane.search_state.selected)
            if (opt_len > 0)
                std.fmt.allocPrint(self.allocator, " 🔍 {s} [{s}] [{d}/{d}]", .{
                    pane.search_state.query, opt_buf[0..opt_len], pane.search_state.current_result + 1, total,
                }) catch return
            else
                std.fmt.allocPrint(self.allocator, " 🔍 {s} [{d}/{d}]", .{
                    pane.search_state.query, pane.search_state.current_result + 1, total,
                }) catch return
        else if (total > 0)
            if (opt_len > 0)
                std.fmt.allocPrint(self.allocator, " 🔍 {s} [{s}] [{d}]", .{
                    pane.search_state.query, opt_buf[0..opt_len], total,
                }) catch return
            else
                std.fmt.allocPrint(self.allocator, " 🔍 {s} [{d}]", .{
                    pane.search_state.query, total,
                }) catch return
        else if (opt_len > 0)
            std.fmt.allocPrint(self.allocator, " 🔍 {s} [{s}]", .{
                pane.search_state.query, opt_buf[0..opt_len],
            }) catch return
        else
            std.fmt.allocPrint(self.allocator, " 🔍 {s}", .{pane.search_state.query}) catch return;
        defer self.allocator.free(search_title);
        pane.setTitle(search_title);
    }

    /// If the pane has an active search, return a modified copy of `chars`
    /// with search match text highlighted (white foreground for all matches,
    /// orange foreground for the current match). Caller must free the returned
    /// slice. Returns null if no matches on this row.
    fn highlightSearchRow(self: *ScreenThread, chars: []const TerminalCharacter, pane: *const TerminalPane, row_idx: usize) !?[]TerminalCharacter {
        if (!pane.search_state.active) return null;
        // Check if any match or the current match is on this row
        var has_match = false;
        for (pane.search_state.results.items) |r| {
            if (r.line == row_idx) {
                has_match = true;
                break;
            }
        }
        if (!has_match) return null;

        var modified = try self.allocator.dupe(TerminalCharacter, chars);
        errdefer self.allocator.free(modified);

        const current = pane.search_state.getCurrentResult();

        for (pane.search_state.results.items, 0..) |r, i| {
            if (r.line != row_idx) continue;
            if (r.start_col >= modified.len) continue;
            const end_col = @min(r.start_col + r.length, modified.len);
            const is_cur = current != null and i == pane.search_state.current_result;
            for (modified[r.start_col..end_col]) |*ch| {
                if (is_cur) {
                    ch.styles.background = AnsiCode{ .color_index = 202 };
                    ch.styles.foreground = AnsiCode{ .color_index = 15 };
                } else {
                    // Explicit dark-gray background instead of reverse video
                    // (reverse rendered as a light gray, too faint).
                    ch.styles.background = AnsiCode{ .color_index = 238 };
                    ch.styles.foreground = AnsiCode{ .color_index = 15 };
                }
            }
        }
        return modified;
    }

    /// Resolve the mode for "confirmed the search prompt".
    ///
    /// An empty query (or whitespace only) cannot search for anything, so it
    /// stays in the scrollback browser: SCROLL instead of SEARCH. The route
    /// thread already published `.search` (shared_mode + client update) when
    /// the Enter key was dispatched, so a corrected mode is published again here
    /// — the next keystroke and the bottom bar must use SCROLL.
    fn resolveSearchConfirm(
        self: *ScreenThread,
        requested: utils.data.InputMode,
        prev_mode: utils.data.InputMode,
        client_id: ClientId,
    ) utils.data.InputMode {
        if (requested != .search or prev_mode != .enter_search) return requested;
        if (std.mem.trim(u8, self.search_buffer.items, " \t").len > 0) return requested;
        if (self.bus.senders.shared_mode) |sm| {
            sm.store(@intCast(@backingInt(utils.data.InputMode.scroll)), .monotonic);
        }
        _ = self.bus.senders.sendToServer(.{ .change_mode = .{
            .client_id = client_id,
            .mode = @intCast(@backingInt(utils.data.InputMode.scroll)),
        } }) catch {};
        return .scroll;
    }

    /// Apply the typed search query to the active pane and mark its title with
    /// the search indicator. No-op for an empty buffer.
    fn applySearchBufferToActivePane(self: *ScreenThread) void {
        const tab = self.tab_manager.activeTab() orelse return;
        const pane = tab.getActivePane() orelse return;
        if (self.search_buffer.items.len == 0) return;
        pane.search_state.setQuery(self.search_buffer.items, &pane.grid) catch {};
        // Save original title and show search indicator (no match selected yet).
        if (self.saved_pane_title == null) {
            self.saved_pane_title = self.allocator.dupe(u8, pane.title) catch null;
        }
        self.updateSearchTitle(pane);
    }

    /// Tell every loaded plugin about the current input mode (`mode:<name>`).
    ///
    /// Plugin-backed bars (and any other subscriber) use it to re-render the
    /// mode indicator and that mode's keybinding hints. Each plugin gets its
    /// own heap copy, which the plugin thread frees after dispatch.
    fn notifyPluginsOfMode(self: *ScreenThread) void {
        const mode_str = std.fmt.allocPrint(self.allocator, "mode:{s}", .{@tagName(self.mode)}) catch return;
        defer self.allocator.free(mode_str);
        var plugin_iter = self.plugin_pane_map.keyIterator();
        while (plugin_iter.next()) |plugin_id| {
            const per_plugin = self.allocator.dupe(u8, mode_str) catch continue;
            _ = self.bus.senders.sendToPlugin(.{ .update = .{
                .plugin_id = plugin_id.*,
                .bytes = per_plugin,
                .should_free = true,
            } }) catch {
                self.allocator.free(per_plugin);
            };
        }
    }

    /// Switch modes from the screen side (mouse gestures, focus changes).
    ///
    /// Key-driven mode switches go through the route thread, which owns the
    /// authoritative mode for keybind lookup; a screen-initiated switch has to
    /// publish the same state so the next keystroke resolves against the new
    /// mode. Without this the bottom bar would still show the old menu (the
    /// bar re-renders from `self.mode`) and `j`/`k` would still be typed into
    /// the pane instead of scrolling:
    ///   * `shared_mode` — the atomic the route thread reads per message,
    ///   * `change_mode` → clients — bottom bar and local client mode,
    ///   * plugins — `mode:<name>` so plugin bars re-render their menu.
    fn setModeFromScreen(self: *ScreenThread, new_mode: utils.data.InputMode, client_id: ClientId) void {
        if (self.mode == new_mode) return;
        self.mode = new_mode;
        if (self.bus.senders.shared_mode) |sm| {
            sm.store(@intCast(@backingInt(new_mode)), .monotonic);
        }
        _ = self.bus.senders.sendToServer(.{ .change_mode = .{
            .client_id = client_id,
            .mode = @intCast(@backingInt(new_mode)),
        } }) catch {};
        self.notifyPluginsOfMode();
    }

    /// Modes that drive focus/tab navigation themselves. They stay open across
    /// focus changes so repeated h/j/k/l (or h/l in TAB) keeps working.
    fn modeOwnsFocusNavigation(mode: utils.data.InputMode) bool {
        return switch (mode) {
            .pane, .resize, .move, .tab, .tmux => true,
            else => false,
        };
    }

    /// Modes that belong to the pane that currently has focus (browsing,
    /// search, copy, inline text prompts). They must never leak into the next
    /// pane: switching from a SCROLL pane to a normal pane has to restore
    /// NORMAL input so ordinary keys are not swallowed as search/scroll
    /// commands.
    fn modeIsPaneBound(mode: utils.data.InputMode) bool {
        return switch (mode) {
            .scroll, .search, .enter_search, .copy, .rename_tab, .rename_pane, .session_title => true,
            else => false,
        };
    }

    fn restoreSavedPaneTitle(self: *ScreenThread, pane: ?*TerminalPane) void {
        if (self.saved_pane_title) |t| {
            if (pane) |p| {
                p.setTitle(t);
                p.search_state.active = false;
                p.search_state.results.clearRetainingCapacity();
            }
            self.allocator.free(t);
            self.saved_pane_title = null;
        }
    }

    /// Drop the state tied to the pane losing focus (search title/highlights,
    /// copy cursor/selection, inline rename buffers).
    fn clearPaneBoundModeState(self: *ScreenThread, old_pane_id: ?u32) void {
        switch (self.mode) {
            .search, .enter_search => {
                const old_pane = if (old_pane_id) |pid| findTerminalPane(self, pid) else null;
                self.restoreSavedPaneTitle(old_pane);
                self.search_buffer.clearRetainingCapacity();
            },
            .copy => {
                if (old_pane_id) |pid| {
                    if (findTerminalPane(self, pid)) |pane| {
                        pane.copyCursorClear();
                        pane.selection = null;
                    }
                }
            },
            .rename_tab, .rename_pane, .session_title => {
                self.rename_input.clearRetainingCapacity();
                self.export_pending = false;
            },
            else => {},
        }
    }

    /// Converge the input mode after focus moved from
    /// (`old_tab_id`, `old_pane_id`) to the current active pane/tab.
    ///
    /// Focus/tab navigation menus stay open. Pane-bound modes (SCROLL/SEARCH/
    /// COPY/rename) are cleaned up and return to top-level NORMAL instead of
    /// following focus into an ordinary pane.
    fn settleModeAfterFocusChange(
        self: *ScreenThread,
        old_tab_id: ?usize,
        old_pane_id: ?u32,
        client_id: ClientId,
    ) void {
        const active = self.tab_manager.activeTab();
        const new_tab_id: ?usize = if (active) |tab| tab.id else null;
        const new_pane_id: ?u32 = if (active) |tab| tab.active_pane_id else null;
        if (old_tab_id == new_tab_id and old_pane_id == new_pane_id) return;
        if (modeOwnsFocusNavigation(self.mode)) return;
        if (!modeIsPaneBound(self.mode)) return;
        self.clearPaneBoundModeState(old_pane_id);
        self.setModeFromScreen(.normal, client_id);
    }

    /// The mouse wheel scrolled a pane: enter SCROLL mode so the bottom bar
    /// switches to the SEARCH/SCROLL secondary menu and its keys work.
    ///
    /// The wheel is how most people start browsing scrollback, so it behaves
    /// like the mode key (tmux's mouse copy-mode). Two rules keep it
    /// predictable:
    ///   * only from NORMAL — scrolling while PANE/TAB/RESIZE/MOVE is up keeps
    ///     that menu, since those modes also drive the pane with the wheel;
    ///   * only upwards — wheeling *down* at the tail of the output must not
    ///     trap the user in a browse menu.
    /// SCROLL/SEARCH/COPY/TMUX are left alone (they already are browsing modes).
    ///
    /// Returns true when the mode changed, so the caller repaints even if the
    /// scroll offset did not move (no scrollback yet): the bar must switch to
    /// the scroll menu regardless.
    fn enterScrollModeFromWheel(self: *ScreenThread, wheel_up: bool, client_id: ClientId) bool {
        if (!wheel_up or self.mode != .normal) return false;
        self.setModeFromScreen(.scroll, client_id);
        return true;
    }

    /// Scrolling back to the live output ends SCROLL automatically: there is
    /// nothing left to browse, so return to NORMAL (and publish it to the
    /// route/clients like any other screen-initiated mode switch).
    ///
    /// SEARCH deliberately stays unchanged: its match highlights/title belong
    /// to the search session until the user exits it explicitly.
    fn maybeLeaveScrollModeAtBottom(
        self: *ScreenThread,
        pane: *TerminalPane,
        client_id: ClientId,
    ) bool {
        if (self.mode != .scroll or pane.scroll_offset != 0) return false;
        self.setModeFromScreen(.normal, client_id);
        return true;
    }

    /// If the active tab's dimensions don't match the current terminal
    /// dimensions, resize it. Catches edge cases where terminal_resize
    /// didn't reach all tabs (e.g. race on connect, tab created after last resize).
    fn resizeActiveTabIfNeeded(self: *ScreenThread) void {
        const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
        if (self.tab_manager.activeTab()) |tab| {
            if (tab.tiled_grid.cols != self.cols or tab.tiled_grid.rows != pane_rows) {
                tab.resize(self.cols, pane_rows);
                tab.resizeFloatingPanes(self.cols, self.rows);
                self.sendPtyResizeToAllPanes(tab);
                self.sendPtyResizeToFloatingPanes(tab);
            }
        }
    }

    /// Register a watcher (read-only web viewer). Attaching alone does not make
    /// it a sized client: its dimensions only seed a session that has not
    /// spawned its PTY yet. A later `terminal_resize` from the same client goes
    /// through `.resize` and makes it a normal sized client (read-only viewers
    /// may resize, they just cannot type).
    fn registerWatcher(self: *ScreenThread, client_id: ClientId, cols: usize, rows: usize) void {
        self.watcher_clients.put(client_id, {}) catch {};
        self.cursor_blink_enabled = false;
        if (self.needs_pty_spawn and cols > 0 and rows > 0) {
            self.applyScreenSize(cols, rows);
            self.spawnDeferredPty();
        }
        self.renderToBus() catch {};
    }

    /// Spawn the PTY that was deferred until a terminal size was known (first
    /// client resize or read-only watcher attach on a headless session).
    fn spawnDeferredPty(self: *ScreenThread) void {
        self.needs_pty_spawn = false;
        if (self.pending_layout_spawns.items.len > 0) {
            // New session started from a layout: spawn every layout
            // pane now that the client's real size is known.
            if (self.tab_manager.activeTab()) |tab| {
                for (self.pending_layout_spawns.items) |ps| {
                    const pane = tab.getPane(ps.pane_id) orelse {
                        if (ps.command) |c| self.allocator.free(c);
                        if (ps.cwd) |c| self.allocator.free(c);
                        if (ps.role) |r| self.allocator.free(r);
                        continue;
                    };
                    // Ownership of command/cwd/role moves to the PTY
                    // thread, which frees them after forking.
                    _ = self.bus.senders.sendToPty(.{ .new_pane = .{
                        .pane_id = ps.pane_id,
                        .tab_id = tab.id,
                        .pid = 0,
                        .fd = -1,
                        .command = ps.command,
                        .cwd = ps.cwd,
                        .command_owned = ps.command != null,
                        .cwd_owned = ps.cwd != null,
                        .pane_role = ps.role,
                        .pane_role_owned = ps.role != null,
                        .cols = @intCast(pane.grid.cols),
                        .rows = @intCast(pane.grid.rows),
                    } }) catch {
                        if (ps.command) |c| self.allocator.free(c);
                        if (ps.cwd) |c| self.allocator.free(c);
                        if (ps.role) |r| self.allocator.free(r);
                    };
                }
                self.pending_layout_spawns.clearRetainingCapacity();
            }
        } else if (self.tab_manager.activeTab()) |tab| {
            // Spawn a PTY for the first pane in the active tab.
            // This handles two cases:
            // (1) First client connect — switch_session may or may not
            //     follow (zeg a without a session name skips it).
            // (2) Pane exit recovery — last pane exited, reconnect
            //     spawns a fresh shell.
            // When switch_session DOES run, it destroys this tab before
            // the PTY shell can output anything visible; the redundant
            // spawn is harmless and the grid is thrown away.
            if (tab.getActivePane()) |pane| {
                _ = self.bus.senders.sendToPty(.{ .new_pane = .{
                    .pane_id = pane.id,
                    .tab_id = tab.id,
                    .pid = 0,
                    .fd = -1,
                    .cols = @intCast(pane.grid.cols),
                    .rows = @intCast(pane.grid.rows),
                } }) catch {};
            }
        }
        self.clear_screen_on_next_render = true;
    }

    /// Resize the active tab/panes to `cols`×`rows` and tell their PTYs.
    fn applyScreenSize(self: *ScreenThread, cols_in: usize, rows_in: usize) void {
        const cols = clampTerminalDim(cols_in, MAX_TERMINAL_COLS);
        const rows = clampTerminalDim(rows_in, MAX_TERMINAL_ROWS);
        self.cols = cols;
        self.rows = rows;
        const pane_rows = if (rows > CHROME_HEIGHT) rows - CHROME_HEIGHT else 1;
        if (self.tab_manager.activeTab()) |tab| {
            tab.resize(cols, pane_rows);
            self.sendPtyResizeToAllPanes(tab);
        } else {
            _ = self.bus.senders.sendToPty(.{ .resize = .{
                .tab_id = 0,
                .cols = @intCast(cols),
                .rows = @intCast(pane_rows),
            } }) catch {};
        }
    }

    /// Recompute the shared screen size as the minimum across all connected
    /// clients, so every attached terminal can display the whole frame. Called
    /// when a client attaches, resizes, or leaves. Returns true when the size
    /// changed (and the layout was resized).
    fn recomputeScreenSize(self: *ScreenThread) bool {
        var min_cols: usize = 0;
        var min_rows: usize = 0;
        var it = self.clients.iterator();
        while (it.next()) |entry| {
            const c = entry.value_ptr.cols;
            const r = entry.value_ptr.rows;
            if (c == 0 or r == 0) continue;
            if (min_cols == 0 or c < min_cols) min_cols = c;
            if (min_rows == 0 or r < min_rows) min_rows = r;
        }
        if (min_cols == 0 or min_rows == 0) return false; // no clients
        if (min_cols == self.cols and min_rows == self.rows) return false;
        self.applyScreenSize(min_cols, min_rows);
        return true;
    }

    /// Cancel search mode and notify all plugins (used by mouse tab switch).
    fn cancelSearchMode(self: *ScreenThread) void {
        if (self.mode != .search and self.mode != .enter_search) return;

        // Restore saved pane title and clear search highlights
        if (self.saved_pane_title) |t| {
            if (self.tab_manager.activeTab()) |tab| {
                if (tab.getActivePane()) |pane| {
                    pane.setTitle(t);
                    pane.search_state.active = false;
                    pane.search_state.results.clearRetainingCapacity();
                }
            }
            self.allocator.free(t);
            self.saved_pane_title = null;
        }

        self.mode = .normal;

        // Notify all plugins (status bar etc.)
        const mode_str = std.fmt.allocPrint(self.allocator, "mode:{s}", .{@tagName(self.mode)}) catch return;
        var plugin_iter = self.plugin_pane_map.keyIterator();
        while (plugin_iter.next()) |plugin_id| {
            const per_plugin = self.allocator.dupe(u8, mode_str) catch continue;
            _ = self.bus.senders.sendToPlugin(.{ .update = .{
                .plugin_id = plugin_id.*,
                .bytes = per_plugin,
                .should_free = true,
            } }) catch {
                self.allocator.free(per_plugin);
            };
        }
        self.allocator.free(mode_str);
    }

    /// Append a single floating-pane content row to `buf`.
    ///
    /// `row_chars` is the grid row (may be empty), `clear_cols` is the number
    /// of display cells to cover, and `(y, x)` is the 0-indexed top-left cell
    /// of the content area. The row is positioned with CUP, SGR is reset,
    /// characters are written (wide-char aware) and the remainder is padded
    /// with spaces.
    ///
    /// No erase-to-end-of-line (`\x1b[K`) is emitted: the tiled panes were
    /// already drawn earlier in the same frame and are not redrawn, so erasing
    /// to the terminal edge deleted their borders to the right of the floating
    /// popup. See the rationale at the floating render site.
    fn appendFloatingContentRow(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, row_chars: []const TerminalCharacter, y: usize, x: usize, clear_cols: usize) !void {
        if (clear_cols == 0) return;

        const cup = try std.fmt.allocPrint(allocator, "\x1b[{d};{d}H\x1b[0m", .{ y + 1, x + 1 });
        defer allocator.free(cup);
        try buf.appendSlice(allocator, cup);

        // Emit the row's characters with their styles (colors, reverse video
        // for selections/search, ...), tracking display cells so wide chars
        // are never split at the right edge.
        var cells: usize = 0;
        const max_cells = @min(row_chars.len, clear_cols);
        var prev_styles: ?@import("panes/terminal_character.zig").CharacterStyles = null;
        var i: usize = 0;
        while (i < max_cells) : (i += 1) {
            const ch = row_chars[i];
            if (ch.width == 0) continue;
            const w: usize = ch.width;
            if (cells + w > clear_cols) break;
            const need_styles = if (prev_styles) |ps| !ps.eql(ch.styles) else true;
            if (need_styles) {
                try serializeStyles(buf, allocator, &ch.styles);
                prev_styles = ch.styles;
            }
            var enc: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(ch.character, &enc) catch continue;
            try buf.appendSlice(allocator, enc[0..len]);
            cells += w;
        }

        // Pad the remainder with default-styled spaces so the floating pane
        // stays opaque without touching cells outside its own borders. Reset
        // SGR first so an active background does not bleed into the padding.
        if (cells < clear_cols) {
            if (prev_styles != null) try buf.appendSlice(allocator, "\x1b[0m");
            while (cells < clear_cols) : (cells += 1) try buf.append(allocator, ' ');
        }
    }

    /// OSC 52 set-clipboard targeted at one client. Used for SSH link clicks:
    /// only the clicking terminal should receive the sequence.
    fn forwardClipboardToClient(self: *ScreenThread, client_id: ClientId, text: []const u8, selection: u8) void {
        const encoder = std.base64.standard.Encoder;
        const b64_len = encoder.calcSize(text.len);
        const b64 = self.allocator.alloc(u8, b64_len) catch return;
        defer self.allocator.free(b64);
        _ = encoder.encode(b64, text);
        const seq = std.fmt.allocPrint(self.allocator, "\x1b]52;{c};{s}\x1b\\", .{ selection, b64 }) catch return;
        _ = self.bus.senders.sendToServer(.{ .render = .{ .client_id = client_id, .content = seq } }) catch {
            self.allocator.free(seq);
        };
    }

    /// Forward text set by the child via OSC 52 to the outer terminal as an
    /// OSC 52 sequence. Doing it at the client boundary (instead of calling
    /// pbcopy here) means the *user's* terminal sets its own clipboard, which
    /// also works for remote/SSH clients.
    /// Forward `text` to the outer terminal as an OSC 52 set-clipboard
    /// sequence. `selection` is the OSC 52 selection character: 'c'
    /// (clipboard) or 'p' (primary).
    fn forwardClipboardToOuterTerminal(self: *ScreenThread, text: []const u8, selection: u8) void {
        const encoder = std.base64.standard.Encoder;
        const b64_len = encoder.calcSize(text.len);
        const b64 = self.allocator.alloc(u8, b64_len) catch return;
        defer self.allocator.free(b64);
        _ = encoder.encode(b64, text);
        // Match zeg: terminate with ST (ESC \) rather than BEL; some
        // terminals only accept the ST form.
        const seq = std.fmt.allocPrint(self.allocator, "\x1b]52;{c};{s}\x1b\\", .{ selection, b64 }) catch return;
        // `render_to_all_clients` takes ownership and frees with the same allocator.
        _ = self.bus.senders.sendToServer(.{ .render_to_all_clients = .{ .content = seq } }) catch {
            self.allocator.free(seq);
        };
    }

    /// Stop the PTY processes of every pane in `tab` (called just before the
    /// tab is freed). Per-pane close is used instead of a tab-id broadcast so
    /// panes moved out of the tab by break-pane are not killed.
    fn closeTabPanes(self: *ScreenThread, tab: *Tab) void {
        var ids: [MAX_PANES_PER_TAB]u32 = undefined;
        const n = tab.collectPaneIds(&ids);
        for (ids[0..n]) |pid| {
            _ = self.bus.senders.sendToPty(.{ .close_pane = .{ .pane_id = pid } }) catch {};
        }
    }

    /// Spawn the PTY for a newly created floating pane (pane_id comes from
    /// Tab.cycleFloatingPanes / Tab.toggleFloatingVisibility).
    fn spawnFloatingPanePty(self: *ScreenThread, tab: *Tab, pane_id: u32) void {
        const idx = tab.floating_grid.getIndexByPaneId(pane_id) orelse return;
        const fp = &tab.floating_grid.panes.items[idx];
        _ = self.bus.senders.sendToPty(.{ .new_pane = .{
            .pane_id = pane_id,
            .tab_id = tab.id,
            .pid = 0,
            .fd = -1,
            .cols = @intCast(fp.cols -| 2),
            .rows = @intCast(fp.rows -| 2),
        } }) catch {};
    }

    /// Show a transient message on the status bar (visible in every mode that
    /// is not a text-input mode), then repaint.
    fn showStatusHint(self: *ScreenThread, msg: []const u8) void {
        self.status_hint = msg;
        self.status_hint_until_ms = monotonicMs() + 2500;
        self.refreshHintDeadline();
        self.renderToBus() catch {};
    }

    /// Like `showStatusHint`, but formats into `status_hint_buf`. Used for
    /// messages that include runtime data (e.g. the export path).
    fn showStatusHintFmt(self: *ScreenThread, comptime fmt: []const u8, args: anytype) void {
        self.showStatusHintFmtFor(2500, fmt, args);
    }

    /// Copy an owned/borrowed message into the status buffer and show it for
    /// `duration_ms`. Used for client-requested notices (remote downloads)
    /// whose text is not a static literal.
    fn showStatusHintCopyFor(self: *ScreenThread, duration_ms: u32, msg: []const u8) void {
        const cap = self.status_hint_buf.len;
        const n = @min(msg.len, cap);
        for (msg[0..n], 0..) |c, i| {
            self.status_hint_buf[i] = if (c < 0x20 or c == 0x7f) ' ' else c;
        }
        if (msg.len > n and n >= 3) {
            @memcpy(self.status_hint_buf[n - 3 .. n], "...");
        }
        self.status_hint = self.status_hint_buf[0..n];
        self.status_hint_until_ms = monotonicMs() + @as(i64, duration_ms);
        self.refreshHintDeadline();
        self.renderToBus() catch {};
    }

    fn showStatusHintFmtFor(self: *ScreenThread, duration_ms: i64, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.bufPrint(&self.status_hint_buf, fmt, args) catch blk: {
            // The buffer is large enough for any practical path; fall back to
            // a generic message instead of showing nothing.
            break :blk " Exported (path too long to display) ";
        };
        self.status_hint = msg;
        self.status_hint_until_ms = monotonicMs() + duration_ms;
        self.refreshHintDeadline();
        self.renderToBus() catch {};
    }

    /// Expand the left ` CTRL + ` mode menu for `STATUS_EXPAND_MS`: it gets
    /// the whole first line and the right-side ` ALT + ` hints yield. Clicking
    /// the prefix or pressing `Ctrl +` again closes the preview.
    fn expandStatusMain(self: *ScreenThread) void {
        const now = monotonicMs();
        if (now < self.status_main_expanded_until_ms) {
            self.collapseStatusExpansion();
            return;
        }
        self.status_main_expanded_until_ms = now + STATUS_EXPAND_MS;
        self.status_alt_expanded_until_ms = 0;
        self.refreshHintDeadline();
        self.renderToBus() catch {};
    }

    /// Expand the right-side ` ALT + ` hints for `STATUS_EXPAND_MS`: they get
    /// their columns and the left menu yields. Clicking the token or pressing
    /// `Alt +` again closes the preview.
    fn expandStatusHints(self: *ScreenThread) void {
        const now = monotonicMs();
        if (now < self.status_alt_expanded_until_ms) {
            self.collapseStatusExpansion();
            return;
        }
        self.status_alt_expanded_until_ms = now + STATUS_EXPAND_MS;
        self.status_main_expanded_until_ms = 0;
        self.refreshHintDeadline();
        self.renderToBus() catch {};
    }

    /// `Ctrl ]`: cycle NORMAL -> CTRL (left menu expanded) -> ALT (right
    /// hints expanded) -> NORMAL. Each step restarts the 3-second preview.
    ///
    /// Disabled while a web client is attached: that bar always carries the
    /// ` ALT +│ SHIFT +│ TAB│ ESC` action tokens instead of the ALT hints, so
    /// rotating the CTRL menu and the ALT hints would only make the bar jump
    /// (and the `] SWITCH` tile is not drawn for web clients either).
    fn cycleStatusExpansion(self: *ScreenThread) void {
        if (self.hasWebClient()) return;
        const now = monotonicMs();
        if (now < self.status_main_expanded_until_ms) {
            // CTRL -> ALT.
            self.status_main_expanded_until_ms = 0;
            self.status_alt_expanded_until_ms = now + STATUS_EXPAND_MS;
        } else if (now < self.status_alt_expanded_until_ms) {
            // ALT -> NORMAL.
            self.status_main_expanded_until_ms = 0;
            self.status_alt_expanded_until_ms = 0;
        } else {
            // NORMAL -> CTRL.
            self.status_main_expanded_until_ms = now + STATUS_EXPAND_MS;
            self.status_alt_expanded_until_ms = 0;
        }
        self.refreshHintDeadline();
        self.renderToBus() catch {};
    }

    /// End a transient status-bar expansion immediately (any menu click or key
    /// press does this). No-op when nothing is expanded, so the per-key
    /// collapse instruction costs no repaint.
    fn collapseStatusExpansion(self: *ScreenThread) void {
        if (self.status_main_expanded_until_ms == 0 and self.status_alt_expanded_until_ms == 0) return;
        self.status_main_expanded_until_ms = 0;
        self.status_alt_expanded_until_ms = 0;
        self.refreshHintDeadline();
        self.renderToBus() catch {};
    }

    /// Wake the screen when the active transient hint expires. The screen only
    /// renders in response to events, so without this the status bar would
    /// keep showing e.g. "Exported to …" until the next keypress. The
    /// transient ` CTRL + ` / ` ALT + ` previews share the same timer.
    fn refreshHintDeadline(self: *ScreenThread) void {
        var deadline: i64 = 0;
        if (self.status_hint != null) deadline = self.status_hint_until_ms;
        if (self.copy_hint != null) {
            if (deadline == 0 or self.copy_hint_until_ms < deadline) deadline = self.copy_hint_until_ms;
        }
        const now = monotonicMs();
        const flash_deadline = menuFlashNextDeadline(self.menu_flash_start_ms, self.menu_title_flash_until_ms, now);
        if (flash_deadline != 0) {
            if (deadline == 0 or flash_deadline < deadline) deadline = flash_deadline;
        }
        if (self.status_main_expanded_until_ms != 0) {
            if (deadline == 0 or self.status_main_expanded_until_ms < deadline) deadline = self.status_main_expanded_until_ms;
        }
        if (self.status_alt_expanded_until_ms != 0) {
            if (deadline == 0 or self.status_alt_expanded_until_ms < deadline) deadline = self.status_alt_expanded_until_ms;
        }
        self.hint_deadline_ms.store(deadline, .release);
        if (deadline != 0) self.ensureHintTimer();
    }

    fn ensureHintTimer(self: *ScreenThread) void {
        if (self.hint_timer != null) return;
        self.hint_timer = std.Thread.spawn(.{}, hintTimerMain, .{self}) catch null;
    }

    fn hintTimerMain(self: *ScreenThread) void {
        while (!self.hint_timer_stop.load(.acquire)) {
            _ = C.usleep(100_000); // 100ms
            const deadline = self.hint_deadline_ms.load(.acquire);
            if (deadline == 0 or monotonicMs() < deadline) continue;
            if (self.hint_deadline_ms.cmpxchgStrong(deadline, 0, .acq_rel, .acquire) != null) continue;
            self.bus.senders.sendToScreen(.render) catch {};
        }
    }

    fn stopHintTimer(self: *ScreenThread) void {
        self.hint_timer_stop.store(true, .release);
        if (self.hint_timer) |t| {
            t.join();
            self.hint_timer = null;
        }
    }

    /// Handle Enter in the PANE menu's `e` export prompt: write the focused
    /// pane's full content to the typed path and report the result in the
    /// status bar for a few seconds.
    fn finishPaneExport(self: *ScreenThread) void {
        const raw = std.mem.trim(u8, self.rename_input.items, " \t\r\n");
        self.export_pending = false;
        // Confirming leaves the prompt but keeps the PANE menu (like rename).
        self.mode = .pane;

        if (raw.len == 0) {
            self.rename_input.clearRetainingCapacity();
            self.showStatusHint(" Export cancelled: empty file name ");
            return;
        }
        if (!hasExportNameBody(raw)) {
            self.rename_input.clearRetainingCapacity();
            self.showStatusHint(" Export cancelled: file name needs a letter or digit ");
            return;
        }

        const tab = self.tab_manager.activeTab() orelse {
            self.rename_input.clearRetainingCapacity();
            self.showStatusHint(" Export failed: no active tab ");
            return;
        };
        const pane = tab.getActivePane() orelse {
            self.rename_input.clearRetainingCapacity();
            self.showStatusHint(" Export failed: focused pane has no text content ");
            return;
        };

        const path = resolveExportPath(
            self.allocator,
            pane.grid.cwd,
            self.default_cwd,
            homeDir(),
            raw,
        ) catch |err| {
            self.rename_input.clearRetainingCapacity();
            switch (err) {
                error.EmptyFileName => self.showStatusHint(" Export cancelled: empty file name "),
                error.NoBaseDir => self.showStatusHint(" Export failed: no directory to resolve the path against "),
                else => self.showStatusHintFmt(" Export failed: {s} ", .{@errorName(err)}),
            }
            return;
        };
        defer self.allocator.free(path);

        var content: std.ArrayList(u8) = .empty;
        defer content.deinit(self.allocator);
        collectPaneText(self.allocator, &pane.grid, &content) catch |err| {
            self.rename_input.clearRetainingCapacity();
            self.showStatusHintFmt(" Export failed: {s} ", .{@errorName(err)});
            return;
        };

        self.rename_input.clearRetainingCapacity();
        writeExportFile(path, content.items) catch |err| {
            self.showStatusHintFmtFor(4000, " Export failed ({s}): {s} ", .{ @errorName(err), path });
            return;
        };
        // Report how much was written; alternate-screen (TUI) panes have no
        // terminal scrollback, so say that the visible screen is all we have.
        const line_count = std.mem.count(u8, content.items, "\n");
        if (pane.grid.use_alt_screen) {
            self.showStatusHintFmtFor(4000, " Exported {d} lines (TUI: visible screen only) to {s} ", .{ line_count, path });
        } else {
            self.showStatusHintFmtFor(4000, " Exported {d} lines to {s} ", .{ line_count, path });
        }
    }

    /// Delete a Help floating pane and its PTY.
    fn closeHelpPane(self: *ScreenThread, tab: *Tab, pane_id: u32) void {
        if (tab.floating_grid.getIndexByPaneId(pane_id)) |fi| {
            tab.floating_grid.closePane(fi);
        }
        tab.refocusAfterFloatingPaneClosed(pane_id);
        _ = self.bus.senders.sendToPty(.{ .close_pane = .{ .pane_id = pane_id } }) catch {};
    }

    /// Help is transient: any Help pane that is not the visible focused pane of
    /// the active tab is deleted. This covers focus changes, tab switches and
    /// any other path that moves focus away from it.
    fn closeUnfocusedHelpPanes(self: *ScreenThread, active_tab: *Tab) void {
        for (self.tab_manager.tabs.items) |*t| {
            var i: usize = 0;
            while (i < t.floating_grid.panes.items.len) {
                const fp = &t.floating_grid.panes.items[i];
                if (!fp.is_help) {
                    i += 1;
                    continue;
                }
                const focused_here = t == active_tab and
                    t.active_pane_id != null and
                    t.active_pane_id.? == fp.pane.id and
                    fp.visible;
                if (focused_here) {
                    i += 1;
                    continue;
                }
                self.closeHelpPane(t, fp.pane.id);
                // swapRemove moved the last element into this index; inspect it.
            }
        }
    }

    /// NORMAL Esc: hide the focused floating pane; when a tiled (or plugin)
    /// pane has focus, pass the Escape byte through unchanged.
    fn handleEscape(self: *ScreenThread) void {
        const tab = self.tab_manager.activeTab() orelse return;
        if (tab.active_pane_id) |pid| {
            if (tab.floating_grid.getIndexByPaneId(pid)) |fi| {
                if (tab.floating_grid.panes.items[fi].is_help) {
                    self.closeHelpPane(tab, pid);
                    self.suppress_floating_hide = true;
                    self.renderToBus() catch {};
                    return;
                }
            }
        }
        if (tab.hideFocusedFloatingPane()) {
            self.suppress_floating_hide = true;
            self.renderToBus() catch {};
            return;
        }
        if (tab.synced) {
            var rects: [MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
            const count = tab.tiled_grid.collectPaneRects(&rects);
            for (rects[0..count]) |rect| {
                switch (rect.pane) {
                    .terminal => |tp| {
                        tp.scrollToBottom();
                        _ = self.bus.senders.sendToPty(.{ .write_to_pane_id = .{
                            .pane_id = tp.id,
                            .bytes = "\x1b",
                        } }) catch {};
                    },
                    .plugin => {},
                }
            }
            return;
        }
        if (tab.getActivePane()) |pane| {
            pane.scrollToBottom();
            _ = self.bus.senders.sendToPty(.{ .write_to_pane_id = .{
                .pane_id = pane.id,
                .bytes = "\x1b",
            } }) catch {};
        }
    }

    /// Open/focus the transient Help floating pane. It shows `zeg --help`
    /// followed by an idle `sleep` (no shell prompt), does not count toward
    /// the four normal floating panes, and is skipped by Alt+A arrange.
    fn showHelpPane(self: *ScreenThread) void {
        const tab = self.tab_manager.activeTab() orelse return;
        if (tab.floating_grid.findHelpIndex()) |idx| {
            tab.floating_grid.panes.items[idx].visible = true;
            tab.setActivePane(tab.floating_grid.panes.items[idx].pane.id);
            self.suppress_floating_hide = true;
            self.renderToBus() catch {};
            return;
        }
        if (self.paneLimitReached(tab)) return;

        const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
        const fcols = @min(@max(self.cols * 80 / 100, 20), self.cols);
        const frows = @min(@max(pane_rows * 80 / 100, 5), pane_rows);
        if (fcols < 3 or frows < 3) return;
        const fx = (self.cols -| fcols) / 2;
        const fy = (pane_rows -| frows) / 2;
        const pane_id = self.tab_manager.allocatePaneId();
        const old_tab_id = tab.id;
        const old_pane_id = tab.active_pane_id;

        if (tab.active_pane_id) |prev| {
            if (tab.tiled_grid.containsPane(prev)) tab.previous_active_pane_id = prev;
        }
        tab.newHelpFloatingPane(fcols, frows, fx, fy, pane_id) catch return;

        const command = helpCommandAlloc(self.allocator) orelse {
            if (tab.floating_grid.getIndexByPaneId(pane_id)) |fi| {
                tab.floating_grid.closePane(fi);
                tab.refocusAfterFloatingPaneClosed(pane_id);
            }
            self.renderToBus() catch {};
            return;
        };
        if (tab.getPane(pane_id)) |tp| {
            tp.is_command_pane = true;
            tp.close_on_exit = true;
            tp.is_help_overlay = true;
            tp.setTitle("Help");
        } else {
            self.allocator.free(command);
            if (tab.floating_grid.getIndexByPaneId(pane_id)) |fi| {
                tab.floating_grid.closePane(fi);
                tab.refocusAfterFloatingPaneClosed(pane_id);
            }
            self.renderToBus() catch {};
            return;
        }
        tab.setActivePane(pane_id);
        self.settleModeAfterFocusChange(old_tab_id, old_pane_id, 0);
        self.bus.senders.sendToPty(.{ .new_pane = .{
            .pane_id = pane_id,
            .tab_id = tab.id,
            .pid = 0,
            .fd = -1,
            .cols = @intCast(fcols -| 2),
            .rows = @intCast(frows -| 2),
            .command = command,
            .cwd = null,
            .command_owned = true,
            .cwd_owned = false,
        } }) catch {
            self.allocator.free(command);
            if (tab.floating_grid.getIndexByPaneId(pane_id)) |fi| {
                tab.floating_grid.closePane(fi);
                tab.refocusAfterFloatingPaneClosed(pane_id);
            }
            self.renderToBus() catch {};
            return;
        };
        self.suppress_floating_hide = true;
        self.renderToBus() catch {};
    }

    /// Returns true (and shows a hint) when `tab` already has the maximum
    /// number of panes, so the caller must refuse to create another one.
    fn paneLimitReached(self: *ScreenThread, tab: *Tab) bool {
        if (tab.totalPaneCount() < MAX_PANES_PER_TAB) return false;
        self.showStatusHintFmt(" Pane limit reached: max {d} panes per tab ", .{MAX_PANES_PER_TAB});
        return true;
    }

    /// Pane (in any tab) that already edits `path`, or null.
    fn findPaneEditingFile(self: *ScreenThread, path: []const u8) ?u32 {
        for (self.tab_manager.tabs.items) |*tab| {
            var ids: [MAX_PANES_PER_TAB]u32 = undefined;
            const count = tab.collectPaneIds(&ids);
            for (ids[0..count]) |pane_id| {
                const pane = tab.getPane(pane_id) orelse continue;
                if (pane.opened_file.len > 0 and std.mem.eql(u8, pane.opened_file, path)) return pane_id;
            }
        }
        return null;
    }

    /// Switch to `pane_id`'s tab and focus it. Hidden stacked panes are
    /// promoted by `syncActivePane` on the next render.
    fn focusPaneById(self: *ScreenThread, pane_id: u32) void {
        const target = self.tab_manager.getTabByPaneId(pane_id) orelse return;
        const tab_id = target.id;
        const old_tab_id = if (self.tab_manager.activeTab()) |t| t.id else null;
        const old_pane_id = if (self.tab_manager.activeTab()) |t| t.active_pane_id else null;
        self.tab_manager.switchTabById(tab_id);
        if (self.tab_manager.getTabById(tab_id)) |tab| {
            if (tab.tiled_grid.containsPane(pane_id) or tab.floating_grid.getIndexByPaneId(pane_id) != null) {
                tab.setActivePane(pane_id);
            }
        }
        self.settleModeAfterFocusChange(old_tab_id, old_pane_id, 0);
        self.clear_screen_on_next_render = true;
        self.renderToBus() catch {};
    }

    /// Visible tiled pane directly to the right/left of `source_id` (shared
    /// vertical band and touching edge). Used as the editor placement fallback
    /// when the layout has no `editor` role.
    fn adjacentPaneId(tab: *Tab, source_id: ?u32, right: bool) ?u32 {
        const src_id = source_id orelse tab.active_pane_id orelse tab.tiled_grid.focused_pane_id orelse return null;
        var rects: [MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
        const count = tab.tiled_grid.collectPaneRects(&rects);
        var source_rect: ?TiledPaneGrid.PaneRect = null;
        for (rects[0..count]) |rect| {
            if (rect.pane.id() == src_id) {
                source_rect = rect;
                break;
            }
        }
        const src = source_rect orelse return null;
        for (rects[0..count]) |rect| {
            const id = rect.pane.id();
            if (id == src_id) continue;
            if (!tab.tiled_grid.isVisiblePane(id)) continue;
            const overlaps = rect.y < src.y + src.rows and src.y < rect.y + rect.rows;
            if (!overlaps) continue;
            if (right) {
                if (rect.x == src.x + src.cols) return id;
            } else if (rect.x + rect.cols == src.x) return id;
        }
        return null;
    }

    /// Returns true (and shows a hint) when the session already has the
    /// maximum number of tabs.
    fn tabLimitReached(self: *ScreenThread) bool {
        if (self.tab_manager.tabCount() < MAX_TABS) return false;
        self.showStatusHintFmt(" Tab limit reached: max {d} tabs ", .{MAX_TABS});
        return true;
    }

    /// Stacked title bar description for `pane_id`, or null when the pane is
    /// not part of a stack with siblings. `indicator_buf`/`titles_buf` are
    /// caller-provided scratch space so the returned slices stay valid while
    /// the frame is rendered.
    fn stackedTitleBar(
        tab: *Tab,
        pane_id: u32,
        indicator_buf: []u8,
        titles_buf: [][]const u8,
    ) ?ui_components.StackTitleBar {
        const info = tab.tiled_grid.getStackTitles(pane_id, titles_buf) orelse return null;
        // Index/total indicator, delimited by the same `│` that separates the
        // tabs: flush against the `╔═` border, one space before the `[`.
        const indicator = std.fmt.bufPrint(indicator_buf, "│ [{d}/{d}]", .{ info.focused + 1, info.count }) catch "│";
        return .{
            .indicator = indicator,
            .titles = titles_buf[0..info.count],
            .focused = info.focused,
            .visible_id = pane_id,
        };
    }

    /// Append the `j/k` stack-cycle hint to a pane frame's right-aligned
    /// suffix (combining with an existing suffix such as `SCROLL: n/M`).
    /// Shown while Pane (secondary-menu) mode is active and the stacked group
    /// has focus, so the user sees how to switch within the stack.
    fn appendStackCycleHint(self: *ScreenThread, suffix: *?[]const u8) !void {
        const hint = "j/k";
        if (suffix.*) |old| {
            const combined = try std.fmt.allocPrint(self.allocator, "{s}  {s}", .{ old, hint });
            self.allocator.free(old);
            suffix.* = combined;
        } else {
            suffix.* = try self.allocator.dupe(u8, hint);
        }
    }

    /// End the Alt+A floating arrangement as soon as focus is back on a normal
    /// (tiled) pane. `floating_tiled` forces the arranged floating panes to
    /// stay drawn even without focus, so every path that focuses a tiled pane
    /// — keyboard focus moves, mouse clicks, CLI/plugin `focus-pane`, closing a
    /// floating pane, tab switches — has to end the arrangement. Reconciling
    /// here (once per frame) covers all of them instead of patching each focus
    /// path.
    fn reconcileFloatingTile(self: *ScreenThread, tab: *Tab) void {
        if (!tab.floating_tiled or !tab.floating_tile_armed) return;
        const active = tab.active_pane_id orelse return;
        if (!tab.tiled_grid.containsPane(active)) return;
        if (tab.endFloatingTile()) self.sendPtyResizeToFloatingPanes(tab);
    }

    /// Free all cached pane-row byte slices while keeping the map capacity.
    fn clearPaneRowCacheEntries(self: *ScreenThread) void {
        var it = self.pane_row_cache.valueIterator();
        while (it.next()) |v| self.allocator.free(v.*);
        self.pane_row_cache.clearRetainingCapacity();
    }

    /// Drop both pane-row and chrome caches so the next frame is a full
    /// repaint. Called when a client reports a size (including a same-size
    /// re-assert after dropped frames): the server cannot know which earlier
    /// frames a slow/resizing client dropped, so every row must be re-sent.
    fn invalidateFrameCaches(self: *ScreenThread) void {
        self.clearPaneRowCacheEntries();
        self.pane_row_cache_valid = false;
        self.pane_row_cache_fingerprint = 0;
        self.chrome_cache.valid = false;
    }

    fn rowCacheKey(pane_id: u32, display_row: usize) u64 {
        return (@as(u64, pane_id) << 32) | @as(u64, @intCast(display_row & 0xffff_ffff));
    }

    /// Compare the just-rendered row bytes at `output.buffer.items[start..]`
    /// with the cached copy and either drop the new bytes (identical) or
    /// replace the cache entry with them.
    fn finishCachedRow(self: *ScreenThread, output: *Output, start: usize, key: u64) !void {
        const rendered = output.buffer.items[start..];
        if (self.pane_row_cache.getPtr(key)) |slot| {
            if (std.mem.eql(u8, slot.*, rendered)) {
                output.buffer.shrinkRetainingCapacity(start);
                return;
            }
            const copy = try self.allocator.dupe(u8, rendered);
            self.allocator.free(slot.*);
            slot.* = copy;
            return;
        }
        const copy = try self.allocator.dupe(u8, rendered);
        errdefer self.allocator.free(copy);
        try self.pane_row_cache.put(key, copy);
    }

    fn writeCachedRow(
        self: *ScreenThread,
        output: *Output,
        key: u64,
        chars: ?[]const TerminalCharacter,
        row: usize,
        col_start: usize,
        row_cols: usize,
    ) !void {
        const start = output.buffer.items.len;
        if (chars) |c| {
            try output.writeRow(c, row, col_start, row_cols);
        } else {
            try output.writeBlankRow(row, col_start, row_cols);
        }
        try self.finishCachedRow(output, start, key);
    }

    /// Show the host cursor (and configure blinking once). Frames hide the
    /// cursor first so row serialization cannot drag a visible cursor around a
    /// slow terminal; every frame therefore has to re-show it explicitly.
    fn writeShowCursor(self: *ScreenThread, output: *Output) !void {
        if (!self.cursor_blink_enabled) {
            try output.write("\x1b[?25h\x1b[?12h");
            self.cursor_blink_enabled = true;
        } else {
            try output.write("\x1b[?25h");
        }
        self.cursor_shown = true;
    }

    /// Number of clients that receive the shared render, including read-only
    /// watchers (they are absent from `clients`, which only tracks sized
    /// clients, but still have a terminal screen that must be painted when
    /// they attach).
    fn renderClientCount(self: *ScreenThread) usize {
        return self.clients.count() + self.watcher_clients.count();
    }

    fn hashFrameInt(h: *std.hash.Wyhash, value: usize) void {
        var v = value;
        h.update(std.mem.asBytes(&v));
    }

    fn hashFrameBool(h: *std.hash.Wyhash, value: bool) void {
        h.update(&[_]u8{@intFromBool(value)});
    }

    fn hashFrameOptId(h: *std.hash.Wyhash, value: ?u32) void {
        if (value) |id| {
            hashFrameBool(h, true);
            var v: u32 = id;
            h.update(std.mem.asBytes(&v));
        } else {
            hashFrameBool(h, false);
        }
    }

    /// Cheap fingerprint of everything that changes where a pane row lives or
    /// what may be painted over it. Content changes are detected by comparing
    /// the serialized row bytes; this fingerprint only drives full invalidation
    /// for layout/geometry/overlay changes that could leave stale pixels.
    fn paneRowLayoutFingerprint(
        self: *ScreenThread,
        tab: *Tab,
        rects: []const TiledPaneGrid.PaneRect,
    ) u64 {
        var h = std.hash.Wyhash.init(0);
        hashFrameInt(&h, self.cols);
        hashFrameInt(&h, self.rows);
        hashFrameInt(&h, self.renderClientCount());
        hashFrameInt(&h, self.tab_manager.active_tab_idx);
        hashFrameInt(&h, tab.id);
        hashFrameOptId(&h, tab.tiled_grid.fullscreen_pane_id);
        hashFrameOptId(&h, tab.active_pane_id);
        hashFrameBool(&h, tab.tiled_grid.framesVisible());
        hashFrameBool(&h, tab.floating_tiled);
        hashFrameBool(&h, tab.floating_tile_armed);
        hashFrameInt(&h, tab.tiled_grid.pane_count);
        hashFrameInt(&h, rects.len);
        for (rects) |rect| {
            hashFrameInt(&h, rect.pane.id());
            hashFrameInt(&h, rect.x);
            hashFrameInt(&h, rect.y);
            hashFrameInt(&h, rect.cols);
            hashFrameInt(&h, rect.rows);
            hashFrameBool(&h, rect.borderless);
            hashFrameBool(&h, tab.tiled_grid.isVisiblePane(rect.pane.id()));
            hashFrameBool(&h, switch (rect.pane) {
                .terminal => true,
                .plugin => false,
            });
        }
        hashFrameInt(&h, tab.floating_grid.panes.items.len);
        for (tab.floating_grid.panes.items) |fp| {
            hashFrameInt(&h, fp.pane.id);
            hashFrameInt(&h, fp.x);
            hashFrameInt(&h, fp.y);
            hashFrameInt(&h, fp.cols);
            hashFrameInt(&h, fp.rows);
            hashFrameBool(&h, fp.visible);
            hashFrameBool(&h, fp.pinned);
            hashFrameBool(&h, fp.fullscreen);
            hashFrameBool(&h, fp.is_help);
        }
        return h.final();
    }

    /// Render the current state and send to server.
    fn renderToBus(self: *ScreenThread) !void {
        self.batch_pending_render = false;
        const tab = self.tab_manager.activeTab() orelse return;
        // Focus paths that only update the grids (stacked title-tab clicks,
        // tab switches after such a click, plugin requests) must not leave the
        // cursor parked on the previously focused pane.
        tab.syncActivePane();
        const render_now_ms = monotonicMs();
        if (self.menu_title_flash_until_ms != 0 and render_now_ms >= self.menu_title_flash_until_ms) {
            self.menu_flash_start_ms = 0;
            self.menu_title_flash_until_ms = 0;
        }
        // A clicked ` CTRL + ` / ` ALT + ` toggle expands its side of the
        // bar for a few seconds; the next render after the deadline collapses
        // it back.
        if (self.status_main_expanded_until_ms != 0 and render_now_ms >= self.status_main_expanded_until_ms) {
            self.status_main_expanded_until_ms = 0;
        }
        if (self.status_alt_expanded_until_ms != 0 and render_now_ms >= self.status_alt_expanded_until_ms) {
            self.status_alt_expanded_until_ms = 0;
        }
        // The Help overlay is transient: as soon as it loses focus (or its tab
        // becomes inactive), delete it instead of leaving it hidden.
        self.closeUnfocusedHelpPanes(tab);
        // A stale/fullscreen id must never make the renderer draw a hidden
        // stacked sibling full-screen: retarget it to the visible focus, or
        // leave fullscreen when no visible pane remains.
        if (tab.tiled_grid.fullscreen_pane_id) |fs_id| {
            if (!tab.tiled_grid.containsPane(fs_id) or !tab.tiled_grid.isVisiblePane(fs_id)) {
                if (tab.tiled_grid.focused_pane_id) |fid| {
                    if (tab.tiled_grid.isVisiblePane(fid)) {
                        tab.tiled_grid.fullscreen_pane_id = fid;
                    } else {
                        tab.tiled_grid.exitFullscreen();
                    }
                } else {
                    tab.tiled_grid.exitFullscreen();
                }
            }
        }
        const cols = self.cols;
        const rows = self.rows;
        const pane_y_offset: usize = 1; // skip tab bar at terminal row 1
        const pane_area_rows = rows -| CHROME_HEIGHT;

        // A fullscreen floating pane only owns the screen while it is the
        // active pane; restore its saved geometry as soon as focus moves away
        // (including pinned panes, which would otherwise cover everything).
        if (tab.floating_grid.restoreInactiveFullscreen(tab.active_pane_id, cols, pane_area_rows)) {
            self.sendPtyResizeToFloatingPanes(tab);
        }

        // Alt+A arrangement yields to normal panes: focusing a tiled pane hides
        // the arranged floating panes again.
        self.reconcileFloatingTile(tab);

        // Tab spans of stacked frames are rebuilt below; clicks use the spans
        // of the frame currently on screen.
        self.stack_tabs.clear();

        // Retire an expired copy hint so the status bar returns to normal.
        if (self.copy_hint != null and monotonicMs() >= self.copy_hint_until_ms) {
            self.copy_hint = null;
        }
        if (self.status_hint != null and monotonicMs() >= self.status_hint_until_ms) {
            self.status_hint = null;
        }
        // Keep the helper thread's wakeup in sync with whatever hint remains
        // (or disarm it when both have expired).
        self.refreshHintDeadline();

        // Publish the active chrome palette for the tab/status bar renderers.
        ui_components.setActivePalette(self.ui_palette);

        var output = &self.render_output;
        output.reset();
        // Captured before the clear branch consumes the flag: a full-screen
        // clear wipes every row on the host terminal, so the row cache must
        // repaint everything from scratch.
        const frame_was_cleared = self.clear_screen_on_next_render;

        // Whether the two chrome rows must be rewritten this frame. A row whose
        // bytes did not change is skipped (see `chrome_cache`): the tab bar and
        // the status bar are otherwise cleared and repainted on every frame,
        // which flickers on terminals without synchronized output while a
        // full-screen app (pi) streams content.
        var chrome_dirty = !self.chrome_cache.valid or
            self.chrome_cache.cols != cols or
            self.chrome_cache.rows != rows or
            self.chrome_cache.clients != self.renderClientCount();

        // Hide the host cursor before emitting any row bytes. Serialization
        // uses CUP + text writes per row; on a slow link (SSH) the terminal
        // applies those bytes as they arrive, so a visible cursor would be
        // dragged across every row of the frame. The frame's final cursor CUP
        // below restores the right visibility state.
        try output.write("\x1b[?25l");
        self.cursor_shown = false;

        // Wrap the whole frame in synchronized output (DECSET 2026) so terminals
        // that support it present the pane content and the chrome (tab/status
        // bar) atomically. Without this the status bar can be seen clearing and
        // redrawing while a busy full-screen app streams frames. Terminals
        // without support ignore the sequence.
        try output.write("\x1b[?2026h");

        // Mouse border hover: only show within 1 second of last motion
        const ms_since_move = monotonicMs() -| self.mouse_last_move_ms;

        // Clear the full screen on tab switches so the previous tab's content
        // doesn't persist as ghost artifacts between the old render and the
        // new tab's first render frame.
        // Also reset cursor to home so subsequent CUP sequences produce
        // consistent positioning even if the terminal already has content.
        if (self.clear_screen_on_next_render) {
            try output.write("\x1b[2J\x1b[H");
            self.clear_screen_on_next_render = false;
            // Full clear: forget the tracked cursor state so it is re-shown.
            self.cursor_shown = false;
            chrome_dirty = true;
        } else if (rows > 0 and (rows < self.last_frame_rows or cols < self.last_frame_cols)) {
            // Erase everything below the shared (min-across-clients) screen.
            // The frame only redraws rows 0..rows-1, so when a smaller client
            // joins or shrinks the shared size, a larger terminal would keep
            // the previous frame's content in the extra rows below. A rendered
            // pane row blanks only its own cells (never to the physical EOL,
            // see `serializeRow`), so the chrome rows and everything to the
            // right of the last pane are left too. Reset SGR first so the erase
            // uses the default background. Start the erase at the last row
            // rather than `rows + 1`: that row is redrawn right below anyway,
            // and a CUP past the bottom is clamped by most terminals but makes
            // some of them scroll — never address a cell that does not exist.
            //
            // Emitted only when the shared size actually shrank: erasing from
            // the last row wipes the status bar, so doing it on every frame
            // would repaint the bar constantly (and undo the chrome cache).
            var clear_buf: [32]u8 = undefined;
            const clear_seq = std.fmt.bufPrint(&clear_buf, "\x1b[0m\x1b[{d};1H\x1b[0J", .{@max(rows, 1)}) catch "";
            if (clear_seq.len > 0) try output.write(clear_seq);
            chrome_dirty = true;
        }

        // Occlusion-aware hover target: floating panes sit on top, so the
        // topmost visible floating pane under the cursor wins; otherwise the
        // tiled pane under it. Hide unpinned floating panes first so a stale
        // `visible` flag cannot steal hover from the tiled pane behind.
        {
            const fg = &tab.floating_grid;
            // While Alt+A's tiled arrangement is active, keep the tiled floats
            // visible even if focus is on a tiled pane.
            if (!tab.floating_tiled) {
                if (tab.active_pane_id) |active_id| {
                    if (fg.getIndexByPaneId(active_id) == null) fg.hideUnpinned();
                } else {
                    fg.hideUnpinned();
                }
            }
        }
        const hover_info: ?PaneAtScreenPos = if (self.mouse_has_position)
            findPaneAtScreenPos(tab, self.mouse_screen_x, self.mouse_screen_y, pane_y_offset)
        else
            null;
        const hover_pane_id: ?u32 = if (hover_info) |info| info.rect.pane.id() else null;
        const hovered_link: ?LinkHit = if (hover_info) |info| switch (info.rect.pane) {
            .terminal => |tp| linkHitForPane(tp, info),
            .plugin => null,
        } else null;

        // Render tiled panes at their BSP layout positions
        var rects: [MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
        const rect_count = tab.tiled_grid.collectPaneRects(&rects);

        // Pane row cache is only valid for the exact layout it was painted
        // for. Geometry/client/tab/fullscreen/floating changes invalidate it;
        // content changes are caught by comparing the serialized row bytes.
        const frame_fingerprint = self.paneRowLayoutFingerprint(tab, rects[0..rect_count]);
        if (frame_was_cleared or !self.pane_row_cache_valid or self.pane_row_cache_fingerprint != frame_fingerprint) {
            self.clearPaneRowCacheEntries();
            self.pane_row_cache_fingerprint = frame_fingerprint;
            self.pane_row_cache_valid = true;
        }

        // Track whether active pane has a frame for cursor positioning
        var active_has_frame = false;

        if (tab.tiled_grid.fullscreen_pane_id) |fs_id| {
            // Fullscreen: render only the fullscreen pane at full terminal size
            for (rects[0..rect_count]) |rect| {
                if (rect.pane.id() == fs_id) {
                    const pane_id = rect.pane.id();
                    const has_frame = tab.tiled_grid.framesVisible() and !rect.borderless;
                    const fx: usize = if (has_frame) 1 else 0;
                    const fy: usize = if (has_frame) 1 else 0;
                    const content_rows = rows -| CHROME_HEIGHT;
                    const avail_cols = if (has_frame and cols > 2) cols - 2 else if (has_frame) 0 else cols;
                    const avail_rows = if (has_frame and content_rows > 2) content_rows - 2 else if (has_frame) 0 else content_rows;
                    active_has_frame = has_frame;
                    switch (rect.pane) {
                        .terminal => |tp| {
                            const above = &tp.grid.lines_above;
                            const vp = &tp.grid.viewport;
                            const total_rows = above.items.len + vp.items.len;
                            const scroll = tp.scroll_offset;
                            const start_at = if (total_rows > avail_rows) (total_rows - avail_rows) -| scroll else 0;
                            var display_row: usize = 0;
                            while (display_row < avail_rows) : (display_row += 1) {
                                const idx = start_at + display_row;
                                if (idx >= total_rows) {
                                    // Not enough scrollback content — erase the
                                    // remaining rows so old content (status bar
                                    // text, previous frame content) doesn't
                                    // persist as ghost artifacts in the pane.
                                    try self.writeCachedRow(output, rowCacheKey(pane_id, display_row), null, display_row + pane_y_offset + fy, fx, avail_cols);
                                    continue;
                                }
                                const grid_row = if (idx < above.items.len) &above.items[idx] else &vp.items[idx - above.items.len];
                                if (grid_row.isBlank(avail_cols)) {
                                    try self.writeCachedRow(output, rowCacheKey(pane_id, display_row), null, display_row + pane_y_offset + fy, fx, avail_cols);
                                    continue;
                                }
                                const disp_cols = @min(grid_row.chars.items.len, avail_cols);
                                const chars_slice = grid_row.chars.items[0..disp_cols];

                                // Apply copy mode cursor/selection highlighting
                                const show_selection = tp.selection != null and tp.selection.?.active;
                                if (self.mode == .copy or show_selection) {
                                    const has_cursor = if (self.mode == .copy and tp.copy_cursor != null) tp.copy_cursor.?.y == idx else false;
                                    const in_sel = if (tp.selection) |s| s.active and idx >= @min(s.start.y, s.end.y) and idx <= @max(s.start.y, s.end.y) else false;
                                    if (has_cursor or in_sel) {
                                        var modified = try self.allocator.dupe(TerminalCharacter, chars_slice);
                                        if (self.mode == .copy and has_cursor and tp.copy_cursor.?.x < modified.len) {
                                            modified[tp.copy_cursor.?.x].styles.reverse = AnsiCode{ .on = {} };
                                        }
                                        if (in_sel) {
                                            const s = tp.selection.?;
                                            const sel_min_x = @min(s.start.x, s.end.x);
                                            const sel_max_x = @max(s.start.x, s.end.x);
                                            for (modified, 0..) |*ch, ci| {
                                                if (idx == @min(s.start.y, s.end.y) and ci < sel_min_x) continue;
                                                if (idx == @max(s.start.y, s.end.y) and ci > sel_max_x) continue;
                                                ch.styles.reverse = AnsiCode{ .on = {} };
                                            }
                                        }
                                        try self.writeCachedRow(output, rowCacheKey(pane_id, display_row), modified, display_row + pane_y_offset + fy, fx, avail_cols);
                                        self.allocator.free(modified);
                                        continue;
                                    }
                                }
                                if (try self.highlightSearchRow(chars_slice, tp, idx)) |h_chars| {
                                    try self.writeCachedRow(output, rowCacheKey(pane_id, display_row), h_chars, display_row + pane_y_offset + fy, fx, avail_cols);
                                    self.allocator.free(h_chars);
                                } else if (try linkStyledRow(self.allocator, tp, idx, chars_slice, hovered_link)) |l_chars| {
                                    try self.writeCachedRow(output, rowCacheKey(pane_id, display_row), l_chars, display_row + pane_y_offset + fy, fx, avail_cols);
                                    self.allocator.free(l_chars);
                                } else {
                                    try self.writeCachedRow(output, rowCacheKey(pane_id, display_row), chars_slice, display_row + pane_y_offset + fy, fx, avail_cols);
                                }
                            }
                        },
                        .plugin => |pp| {
                            if (pp.render_cache) |cache| {
                                var i: usize = 0;
                                var row_off: usize = 0;
                                while (row_off < avail_rows and i < cache.len) : (row_off += 1) {
                                    const end = @min(i + avail_cols, cache.len);
                                    var chars: [256]TerminalCharacter = undefined;
                                    const n = @min(end - i, chars.len);
                                    for (0..n) |j| {
                                        chars[j] = .{ .character = @intCast(cache[i + j]), .width = 1 };
                                    }
                                    if (n > 0) {
                                        try self.writeCachedRow(output, rowCacheKey(pane_id, row_off), chars[0..n], row_off + pane_y_offset + fy, fx, avail_cols);
                                    }
                                    i += n;
                                }
                            }
                        },
                    }

                    // Reset SGR attributes after content rendering so that
                    // frame border characters are never rendered with leaked
                    // reverse video (selection highlighting) from the last
                    // selected content row.
                    try output.write("\x1b[0m");

                    if (has_frame) {
                        var suffix_alloc: ?[]const u8 = null;
                        defer if (suffix_alloc) |s| self.allocator.free(s);
                        var indicator_buf: [64]u8 = undefined;
                        var titles_buf: [tiled_panes_mod.MAX_PANES_PER_TAB][]const u8 = undefined;
                        const stack_bar = stackedTitleBar(tab, pane_id, &indicator_buf, &titles_buf);
                        const title = switch (rect.pane) {
                            .terminal => |tp| blk: {
                                const above_len = tp.grid.lines_above.items.len;
                                const vp_len = tp.grid.viewport.items.len;
                                const total_rows = above_len + vp_len;
                                if (tp.scroll_offset > 0 and total_rows > avail_rows) {
                                    suffix_alloc = try std.fmt.allocPrint(self.allocator, "SCROLL: {d}/{d}", .{
                                        tp.scroll_offset, total_rows - avail_rows,
                                    });
                                }
                                break :blk if (tp.title.len > 0) tp.title else "zeg";
                            },
                            .plugin => |pp| if (pp.pane_title.len > 0) pp.pane_title else "plugin",
                        };
                        if (stack_bar != null and self.mode == .pane and tab.active_pane_id == pane_id) {
                            try self.appendStackCycleHint(&suffix_alloc);
                        }
                        const border_color: ?u8 = self.focusBorderColor();
                        try PaneFrame.renderFrame(output, 0, pane_y_offset, cols, content_rows, title, stack_bar, suffix_alloc, self.cols, self.rows, border_color, &self.stack_tabs);
                    }
                    break;
                }
            }
        } else {
            // Normal mode: render each pane at its BSP-computed position,
            // with (1,1) frame offset when borders are enabled.
            for (rects[0..rect_count]) |rect| {
                // A stack node yields its visible pane plus its hidden siblings,
                // all sharing the same rect. Only the visible one may be drawn,
                // otherwise the hidden panes overdraw it (title and content).
                if (!tab.tiled_grid.isVisiblePane(rect.pane.id())) continue;
                const pane_id = rect.pane.id();
                const has_frame = tab.tiled_grid.framesVisible() and !rect.borderless;
                const fx: usize = if (has_frame) 1 else 0;
                const fy: usize = if (has_frame) 1 else 0;
                // When framed, the border consumes 2 cols/rows. If the pane is
                // only 2 cols/rows tall, there is no space left for content —
                // assigning the full rect size would render content over the
                // bottom/right border and into the status bar.
                const avail_cols = if (has_frame and rect.cols > 2) rect.cols - 2 else if (has_frame) 0 else rect.cols;
                const avail_rows = if (has_frame and rect.rows > 2) rect.rows - 2 else if (has_frame) 0 else rect.rows;

                // Track if active pane has a frame for cursor positioning
                if (tab.active_pane_id == rect.pane.id()) active_has_frame = has_frame;

                switch (rect.pane) {
                    .terminal => |tp| {
                        const above = &tp.grid.lines_above;
                        const vp = &tp.grid.viewport;
                        const total_rows = above.items.len + vp.items.len;
                        const scroll = tp.scroll_offset;
                        const start_at = if (total_rows > avail_rows) (total_rows - avail_rows) -| scroll else 0;
                        var display_row: usize = 0;
                        while (display_row < avail_rows) : (display_row += 1) {
                            const idx = start_at + display_row;
                            if (idx >= total_rows) {
                                try self.writeCachedRow(output, rowCacheKey(pane_id, display_row), null, rect.y + display_row + pane_y_offset + fy, rect.x + fx, avail_cols);
                                continue;
                            }
                            const grid_row = if (idx < above.items.len) &above.items[idx] else &vp.items[idx - above.items.len];
                            if (grid_row.isBlank(avail_cols)) {
                                try self.writeCachedRow(output, rowCacheKey(pane_id, display_row), null, rect.y + display_row + pane_y_offset + fy, rect.x + fx, avail_cols);
                                continue;
                            }
                            const disp_cols = @min(grid_row.chars.items.len, avail_cols);
                            const chars_slice = grid_row.chars.items[0..disp_cols];

                            // Apply copy mode cursor/selection highlighting
                            const show_selection = tp.selection != null and tp.selection.?.active;
                            if (self.mode == .copy or show_selection) {
                                const has_cursor = if (self.mode == .copy and tp.copy_cursor != null) tp.copy_cursor.?.y == idx else false;
                                const in_sel = if (tp.selection) |s| s.active and idx >= @min(s.start.y, s.end.y) and idx <= @max(s.start.y, s.end.y) else false;
                                if (has_cursor or in_sel) {
                                    var modified = try self.allocator.dupe(TerminalCharacter, chars_slice);
                                    if (self.mode == .copy and has_cursor and tp.copy_cursor.?.x < modified.len) {
                                        modified[tp.copy_cursor.?.x].styles.reverse = AnsiCode{ .on = {} };
                                    }
                                    if (in_sel) {
                                        const s = tp.selection.?;
                                        const sel_min_x = @min(s.start.x, s.end.x);
                                        const sel_max_x = @max(s.start.x, s.end.x);
                                        for (modified, 0..) |*ch, ci| {
                                            if (idx == @min(s.start.y, s.end.y) and ci < sel_min_x) continue;
                                            if (idx == @max(s.start.y, s.end.y) and ci > sel_max_x) continue;
                                            ch.styles.reverse = AnsiCode{ .on = {} };
                                        }
                                    }
                                    try self.writeCachedRow(output, rowCacheKey(pane_id, display_row), modified, rect.y + display_row + pane_y_offset + fy, rect.x + fx, avail_cols);
                                    self.allocator.free(modified);
                                    continue;
                                }
                            }
                            if (try self.highlightSearchRow(chars_slice, tp, idx)) |h_chars| {
                                try self.writeCachedRow(output, rowCacheKey(pane_id, display_row), h_chars, rect.y + display_row + pane_y_offset + fy, rect.x + fx, avail_cols);
                                self.allocator.free(h_chars);
                            } else if (try linkStyledRow(self.allocator, tp, idx, chars_slice, hovered_link)) |l_chars| {
                                try self.writeCachedRow(output, rowCacheKey(pane_id, display_row), l_chars, rect.y + display_row + pane_y_offset + fy, rect.x + fx, avail_cols);
                                self.allocator.free(l_chars);
                            } else {
                                try self.writeCachedRow(output, rowCacheKey(pane_id, display_row), chars_slice, rect.y + display_row + pane_y_offset + fy, rect.x + fx, avail_cols);
                            }
                        }
                    },
                    .plugin => |pp| {
                        if (pp.render_cache) |cache| {
                            var i: usize = 0;
                            var row_off: usize = 0;
                            while (row_off < avail_rows and i < cache.len) : (row_off += 1) {
                                const end = @min(i + avail_cols, cache.len);
                                var chars: [256]TerminalCharacter = undefined;
                                const n = @min(end - i, chars.len);
                                for (0..n) |j| {
                                    chars[j] = .{ .character = @intCast(cache[i + j]), .width = 1 };
                                }
                                if (n > 0) {
                                    try self.writeCachedRow(output, rowCacheKey(pane_id, row_off), chars[0..n], rect.y + row_off + pane_y_offset + fy, rect.x + fx, avail_cols);
                                }
                                i += n;
                            }
                        }
                    },
                }

                // Reset SGR attributes before frame rendering to avoid
                // reverse video (selection) leaking into the frame border.
                try output.write("\x1b[0m");

                // Draw pane frame border if enabled and pane is not borderless
                if (has_frame) {
                    var suffix_alloc: ?[]const u8 = null;
                    defer if (suffix_alloc) |s| self.allocator.free(s);
                    var indicator_buf: [64]u8 = undefined;
                    var titles_buf: [tiled_panes_mod.MAX_PANES_PER_TAB][]const u8 = undefined;
                    const stack_bar = stackedTitleBar(tab, pane_id, &indicator_buf, &titles_buf);
                    const title = switch (rect.pane) {
                        .terminal => |tp| blk: {
                            const above_len = tp.grid.lines_above.items.len;
                            const vp_len = tp.grid.viewport.items.len;
                            const total_rows = above_len + vp_len;
                            if (tp.scroll_offset > 0 and total_rows > avail_rows) {
                                suffix_alloc = try std.fmt.allocPrint(self.allocator, "SCROLL: {d}/{d}", .{
                                    tp.scroll_offset, total_rows - avail_rows,
                                });
                            }
                            break :blk if (tp.title.len > 0) tp.title else "zeg";
                        },
                        .plugin => |pp| if (pp.pane_title.len > 0) pp.pane_title else "plugin",
                    };
                    if (stack_bar != null and self.mode == .pane and tab.active_pane_id == pane_id) {
                        try self.appendStackCycleHint(&suffix_alloc);
                    }
                    const border_color: ?u8 = blk: {
                        if (tab.active_pane_id == rect.pane.id()) break :blk self.focusBorderColor();
                        if (ms_since_move < 1000 and hover_pane_id != null and hover_pane_id.? == rect.pane.id())
                            break :blk self.hoverBorderColor();
                        break :blk self.inactiveBorderColor();
                    };
                    try PaneFrame.renderFrame(output, rect.x, rect.y + pane_y_offset, rect.cols, rect.rows, title, stack_bar, suffix_alloc, self.cols, self.rows, border_color, &self.stack_tabs);
                }
            }
        }

        // Render visible floating panes on top of tiled pane content
        // Each floating pane gets a frame with a Pin [ ] / [+] indicator.
        // Unpinned floating panes are hidden when focus moves elsewhere.
        {
            const floating_grid = &tab.floating_grid;
            // A fullscreen floating pane covers the whole content area; do not
            // draw other floating panes (even pinned ones) on top of it.
            const fullscreen_float = floating_grid.visibleFullscreenIndex();
            // Unpinned floating panes were already hidden before the tiled
            // render (so the occlusion-aware hover target is correct).
            for (floating_grid.panes.items, 0..) |*fp, fp_index| {
                if (fullscreen_float) |fsi| {
                    if (fp_index != fsi) continue;
                }
                if (!fp.visible) continue;
                const pane = &fp.pane;
                const pane_cols = @min(fp.cols, cols);
                const pane_rows = @min(fp.rows, rows);
                if (pane_cols < 4 or pane_rows < 3) continue;

                const is_pinned = self.pinned_panes.contains(pane.id);

                // Frame position and content area (offset by 1 for border)
                const content_x = fp.x + 1;
                const content_y = fp.y + pane_y_offset + 1;
                const content_cols = pane_cols -| 2;
                const content_rows = pane_rows -| 2;

                // Render content rows inside frame with scroll support.
                //
                // The floating pane is opaque: every cell inside its frame is
                // overwritten (characters followed by space padding), so
                // tiled-pane content never bleeds through. Crucially we must
                // NOT use `\x1b[K` (erase-to-end-of-line) here: the tiled
                // panes were already drawn this frame and will not be drawn
                // again, so erasing to the end of the terminal line wiped the
                // tiled-pane borders sitting to the right of the popup. That
                // is why blank floating rows made the surrounding borders
                // disappear while rows with text (which never cleared) showed
                // them again.
                {
                    const above = &pane.grid.lines_above;
                    const vp = &pane.grid.viewport;
                    const total_rows = above.items.len + vp.items.len;
                    const scroll = pane.scroll_offset;
                    const start_at = if (total_rows > content_rows) (total_rows - content_rows) -| scroll else 0;

                    // Clamp the clear width to the terminal so we never write
                    // past the right edge of the screen.
                    const clear_cols: usize = if (content_x < cols) @min(content_cols, cols - content_x) else 0;

                    var display_row: usize = 0;
                    while (display_row < content_rows) : (display_row += 1) {
                        const y = content_y + display_row;
                        if (y >= rows) break;
                        if (clear_cols == 0) continue;

                        const idx = start_at + display_row;
                        const row_chars: []const TerminalCharacter = if (idx < total_rows) blk: {
                            const grid_row = if (idx < above.items.len) &above.items[idx] else &vp.items[idx - above.items.len];
                            break :blk grid_row.chars.items;
                        } else &[_]TerminalCharacter{};

                        // Selection / copy-mode cursor / search highlighting,
                        // matching the tiled renderer. `appendFloatingContentRow`
                        // serializes styles, including reverse video.
                        var modified: ?[]TerminalCharacter = null;
                        defer if (modified) |m| self.allocator.free(m);
                        var chars: []const TerminalCharacter = row_chars;
                        const show_selection = pane.selection != null and pane.selection.?.active;
                        if (self.mode == .copy or show_selection) {
                            const has_cursor = if (self.mode == .copy and pane.copy_cursor != null) pane.copy_cursor.?.y == idx else false;
                            const in_sel = if (pane.selection) |s| s.active and idx >= @min(s.start.y, s.end.y) and idx <= @max(s.start.y, s.end.y) else false;
                            if (has_cursor or in_sel) {
                                const buf = try self.allocator.dupe(TerminalCharacter, row_chars);
                                modified = buf;
                                if (self.mode == .copy and has_cursor and pane.copy_cursor.?.x < buf.len) {
                                    buf[pane.copy_cursor.?.x].styles.reverse = AnsiCode{ .on = {} };
                                }
                                if (in_sel) {
                                    const s = pane.selection.?;
                                    const sel_min_x = @min(s.start.x, s.end.x);
                                    const sel_max_x = @max(s.start.x, s.end.x);
                                    for (buf, 0..) |*ch, ci| {
                                        if (idx == @min(s.start.y, s.end.y) and ci < sel_min_x) continue;
                                        if (idx == @max(s.start.y, s.end.y) and ci > sel_max_x) continue;
                                        ch.styles.reverse = AnsiCode{ .on = {} };
                                    }
                                }
                                chars = buf;
                            }
                        }
                        var search_applied = false;
                        if (try self.highlightSearchRow(chars, pane, idx)) |h| {
                            if (modified) |m| self.allocator.free(m);
                            modified = h;
                            chars = h;
                            search_applied = true;
                        }
                        if (!search_applied) {
                            if (try linkStyledRow(self.allocator, pane, idx, chars, hovered_link)) |l| {
                                if (modified) |m| self.allocator.free(m);
                                modified = l;
                                chars = l;
                            }
                        }
                        // Never elide a floating row through the pane-row
                        // cache. Tiled pane frames (and changed content rows,
                        // plus lower floating panes) are painted earlier in
                        // the same frame; if the cached floating row were
                        // skipped, those borders/content would remain visible
                        // inside the popup. Repaint every visible content row
                        // so the floating pane stays opaque.
                        try appendFloatingContentRow(&output.buffer, output.allocator, chars, y, content_x, clear_cols);
                    }
                }

                // Build title: "[+] bash" or "[ ] bash"
                const pin_label = if (is_pinned) "[+]" else "[ ]";
                const pane_title = if (pane.title.len > 0) pane.title else "zeg";
                const frame_title = try std.fmt.allocPrint(self.allocator, "{s} {s}", .{ pin_label, pane_title });
                defer self.allocator.free(frame_title);

                // Scroll suffix: right-aligned when scrolled
                var scroll_suffix: ?[]const u8 = null;
                var scroll_suffix_alloc: ?[]const u8 = null;
                defer if (scroll_suffix_alloc) |s| self.allocator.free(s);
                {
                    const above_len = pane.grid.lines_above.items.len;
                    const vp_len = pane.grid.viewport.items.len;
                    const total_rows = above_len + vp_len;
                    if (pane.scroll_offset > 0 and total_rows > content_rows) {
                        scroll_suffix_alloc = try std.fmt.allocPrint(self.allocator, "SCROLL: {d}/{d}", .{
                            pane.scroll_offset, total_rows -| content_rows,
                        });
                        scroll_suffix = scroll_suffix_alloc;
                    }
                }

                const border_color: ?u8 = if (tab.active_pane_id == pane.id)
                    self.focusBorderColor()
                else if (is_pinned)
                    self.focusBorderColor()
                else if (ms_since_move < 1000 and hover_pane_id != null and hover_pane_id.? == pane.id)
                    self.hoverBorderColor()
                else
                    self.inactiveBorderColor();
                try PaneFrame.renderFrame(output, fp.x, fp.y + pane_y_offset, pane_cols, pane_rows, frame_title, null, scroll_suffix, self.cols, self.rows, border_color, null);
            }
        }

        // Tab bar at the top row
        {
            var tab_names = std.ArrayList([]const u8).empty;
            defer tab_names.deinit(self.allocator);
            for (self.tab_manager.tabs.items) |*t| {
                tab_names.append(self.allocator, t.name) catch {};
            }

            // If the active tab has a fullscreen pane, append (FULLSCREEN)
            var fullscreen_title: ?[]const u8 = null;
            if ((tab.tiled_grid.fullscreen_pane_id != null or tab.floating_grid.isAnyFullscreen()) and
                self.tab_manager.active_tab_idx < tab_names.items.len)
            {
                const idx = self.tab_manager.active_tab_idx;
                fullscreen_title = try std.fmt.allocPrint(self.allocator, "{s} (FULLSCREEN)", .{tab_names.items[idx]});
                tab_names.items[idx] = fullscreen_title.?;
            }

            var tab_bar = TabBar{
                .tabs = tab_names.items,
                .active_idx = self.tab_manager.active_tab_idx,
                .session_name = self.getSessionName(),
                .session_title = self.session_title,
                .flash_inverse = self.tab_flash_count > 0 and self.tab_flash_count % 2 == 1,
            };
            const row_start = output.buffer.items.len;
            try tab_bar.renderToOutput(output, cols);
            // Same row as the previous frame? Drop it again: rewriting an
            // unchanged row is pure repaint churn (see `chrome_cache`).
            const rendered = output.buffer.items[row_start..];
            if (!chrome_dirty and std.mem.eql(u8, rendered, self.chrome_cache.tab_bar.items)) {
                output.buffer.shrinkRetainingCapacity(row_start);
            } else {
                cacheRow(&self.chrome_cache.tab_bar, self.allocator, rendered);
            }

            if (fullscreen_title) |s| self.allocator.free(s);
        }

        // Status bar at the bottom
        var status_cursor_col: ?usize = null;
        {
            // Resolve once per frame: the sticky-modifier fields below each
            // checked the whole client map independently.
            const has_web = self.hasWebClient();
            var status_bar = StatusBar{
                .mode = @tagName(self.mode),
                .tab_name = tab.name,
                .session_name = self.getSessionName(),
                .rename_input = self.rename_input.items,
                .export_input = self.mode == .rename_pane and self.export_pending,
                .search_buffer = self.search_buffer.items,
                .has_floating_panes = tab.floating_grid.isAnyVisible(),
                // COPY mode marks its `v` hint while a selection is being
                // extended (`v`/`Space`): the title reads `Selecting`.
                .copy_selecting = self.copySelectionActive(),
                .active_theme = self.ui_theme_index,
                .copy_hint = self.copy_hint,
                .status_hint = self.status_hint,
                .mouse_mode_active = self.mouse_mode_active,
                .frames_active = tab.tiled_grid.framesVisible(),
                .tab_synced = tab.synced,
                .flash_title = menuFlashOn(self.menu_flash_start_ms, self.menu_title_flash_until_ms, render_now_ms),
                // Sticky modifier toggles are only meaningful for web clients
                // (soft keyboards have no Ctrl/Alt keys).
                .sticky_ctrl = self.web_sticky_ctrl and has_web,
                .sticky_alt = self.web_sticky_alt and has_web,
                .sticky_shift = self.web_sticky_shift and has_web,
                .sticky_modifiers_available = has_web,
                // A click on the ` CTRL + ` prefix / collapsed `ALT +` token
                // expands that side of the bar for a few seconds (see
                // STATUS_EXPAND_MS).
                .main_expanded = render_now_ms < self.status_main_expanded_until_ms,
                .alt_expanded = render_now_ms < self.status_alt_expanded_until_ms,
                .menu_layout = &self.status_menu_layout,
            };
            const bar_hash = status_bar.stateHash(cols);
            if (!chrome_dirty and self.status_cache_valid and self.status_cache_hash == bar_hash) {
                // Same inputs at the same geometry: the row and the clickable
                // layout are already published. Skip serializing the bar
                // entirely (this is hot during full-screen app streaming).
                status_cursor_col = status_bar.inputCursorColumn(cols);
            } else {
                const row_start = output.buffer.items.len;
                status_cursor_col = try status_bar.renderToOutput(output, rows, cols);
                // Skipping the write keeps every clickable span published (the
                // layout was just rebuilt above) while leaving the row untouched.
                const rendered = output.buffer.items[row_start..];
                if (!chrome_dirty and std.mem.eql(u8, rendered, self.chrome_cache.status_bar.items)) {
                    output.buffer.shrinkRetainingCapacity(row_start);
                } else {
                    cacheRow(&self.chrome_cache.status_bar, self.allocator, rendered);
                }
                self.status_cache_hash = bar_hash;
                self.status_cache_valid = true;
            }
        }

        // Position cursor at the active terminal pane's cursor position,
        // with (1,1) frame offset when the pane has a border.
        // When scroll_offset > 0, translate the cursor from viewport-native
        // coordinates into combined-buffer space, then back to the visual
        // row within the current viewport window. If the cursor falls outside
        // the visible range, hide it at (0,0) behind the chrome.
        // Fall back to the default chrome-relative position if the active pane
        // is a plugin or can't be found (unlikely during normal operation).
        {
            var cursor_row: usize = pane_y_offset;
            var cursor_col: usize = 0;
            // Set when the focused terminal pane's app has hidden the cursor
            // via DECTCEM (`CSI ? 25 l`), e.g. pi draws its own cursor.
            var active_cursor_hidden: bool = false;
            const cfx: usize = if (active_has_frame) 1 else 0;
            const cfy: usize = if (active_has_frame) 1 else 0;
            // Fullscreen draws exactly one tiled pane: follow that pane, even
            // if `active_pane_id` is stale. A visible floating pane still owns
            // the cursor (fullscreen only applies to the tiled grid).
            const cursor_pane_id: ?u32 = blk: {
                const active = tab.active_pane_id orelse break :blk null;
                if (tab.floating_grid.getIndexByPaneId(active)) |fi| {
                    if (tab.floating_grid.panes.items[fi].visible) break :blk active;
                }
                if (tab.tiled_grid.fullscreen_pane_id) |fs_id| {
                    if (tab.tiled_grid.containsPane(fs_id) and tab.tiled_grid.isVisiblePane(fs_id)) break :blk fs_id;
                }
                break :blk active;
            };
            if (cursor_pane_id) |active_id| {
                // Check tiled grid panes first
                var found: bool = false;
                for (rects[0..rect_count]) |rect| {
                    // Hidden stacked siblings share the node's rect; never
                    // compute the cursor from one of them.
                    if (!tab.tiled_grid.isVisiblePane(rect.pane.id())) continue;
                    if (rect.pane.id() == active_id) {
                        found = true;
                        // In fullscreen, the pane spans the full content area
                        const is_fs = tab.tiled_grid.fullscreen_pane_id != null;
                        const pane_y: usize = if (is_fs) 0 else rect.y;
                        const pane_x: usize = if (is_fs) 0 else rect.x;
                        const pane_rows: usize = if (is_fs) rows -| CHROME_HEIGHT else rect.rows;
                        if (rect.pane == .terminal) {
                            const tp = rect.pane.terminal;
                            // While the pane is scrolled, hide the cursor: it
                            // lives at the bottom of the scrollback and would
                            // otherwise be repositioned/shown inside the offset
                            // view, jumping and flickering as the view scrolls.
                            if (tp.cursor_hidden or tp.scroll_offset > 0) active_cursor_hidden = true;
                            const cursor_avail_rows = if (active_has_frame and pane_rows > 2) pane_rows - 2 else pane_rows;
                            if (tp.scroll_offset > 0) {
                                const above = &tp.grid.lines_above;
                                const vp = &tp.grid.viewport;
                                const cursor_total_rows = above.items.len + vp.items.len;
                                const cursor_start_at = if (cursor_total_rows > cursor_avail_rows) (cursor_total_rows - cursor_avail_rows) -| tp.scroll_offset else 0;
                                const cursor_combined = above.items.len + tp.grid.cursor.y;
                                if (cursor_combined >= cursor_start_at and cursor_combined < cursor_start_at + cursor_avail_rows) {
                                    cursor_row = pane_y + pane_y_offset + cfy + (cursor_combined - cursor_start_at);
                                    cursor_col = pane_x + cfx;
                                    if (tp.grid.cursor.x < tp.grid.cols) {
                                        const c = tp.grid.viewport.items[tp.grid.cursor.y].cell(tp.grid.cursor.x);
                                        cursor_col = pane_x + (if (c.width == 0 and c.character == ' ')
                                            tp.grid.cursor.x + 1 + cfx
                                        else
                                            tp.grid.cursor.x + cfx);
                                    }
                                } else {
                                    // Cursor is scrolled out of the visible
                                    // window: hide the host cursor instead of
                                    // parking it at an off-screen row (which
                                    // terminals clamp and then blink there,
                                    // causing the flicker seen while scrolling).
                                    active_cursor_hidden = true;
                                }
                            } else {
                                cursor_row = pane_y + pane_y_offset + cfy + tp.grid.cursor.y;
                                cursor_col = pane_x + cfx;
                                if (tp.grid.cursor.x < tp.grid.cols) {
                                    const c = tp.grid.viewport.items[tp.grid.cursor.y].cell(tp.grid.cursor.x);
                                    cursor_col = pane_x + (if (c.width == 0 and c.character == ' ')
                                        tp.grid.cursor.x + 1 + cfx
                                    else
                                        tp.grid.cursor.x + cfx);
                                }
                            }
                        } else {
                            cursor_row = pane_y + pane_y_offset + cfy;
                            cursor_col = pane_x + cfx;
                        }
                        break;
                    }
                }
                // If not found in tiled grid, check floating panes
                if (!found) {
                    for (tab.floating_grid.panes.items) |*fp| {
                        if (!fp.visible) continue;
                        if (fp.pane.id == active_id) {
                            // Floating panes always have a frame
                            const f_cfx: usize = 1;
                            const f_cfy: usize = 1;
                            const fp_rows = fp.rows;
                            if (fp.pane.pid > 0 or true) { // terminal pane
                                const tp = &fp.pane;
                                // Hide the cursor while scrolled (see the tiled
                                // case above).
                                if (tp.cursor_hidden or tp.scroll_offset > 0) active_cursor_hidden = true;
                                const cursor_avail_rows = if (fp_rows > 2) fp_rows - 2 else fp_rows;
                                if (tp.scroll_offset > 0) {
                                    const above = &tp.grid.lines_above;
                                    const vp = &tp.grid.viewport;
                                    const cursor_total_rows = above.items.len + vp.items.len;
                                    const cursor_start_at = if (cursor_total_rows > cursor_avail_rows) (cursor_total_rows - cursor_avail_rows) -| tp.scroll_offset else 0;
                                    const cursor_combined = above.items.len + tp.grid.cursor.y;
                                    if (cursor_combined >= cursor_start_at and cursor_combined < cursor_start_at + cursor_avail_rows) {
                                        cursor_row = fp.y + pane_y_offset + f_cfy + (cursor_combined - cursor_start_at);
                                        cursor_col = fp.x + f_cfx;
                                        if (tp.grid.cursor.x < tp.grid.cols) {
                                            const c = tp.grid.viewport.items[tp.grid.cursor.y].cell(tp.grid.cursor.x);
                                            cursor_col = fp.x + (if (c.width == 0 and c.character == ' ')
                                                tp.grid.cursor.x + 1 + f_cfx
                                            else
                                                tp.grid.cursor.x + f_cfx);
                                        }
                                    } else {
                                        // Cursor scrolled out of view: hide it
                                        // (see the tiled-pane case above).
                                        active_cursor_hidden = true;
                                    }
                                } else {
                                    cursor_row = fp.y + pane_y_offset + f_cfy + tp.grid.cursor.y;
                                    cursor_col = fp.x + f_cfx;
                                    if (tp.grid.cursor.x < tp.grid.cols) {
                                        const c = tp.grid.viewport.items[tp.grid.cursor.y].cell(tp.grid.cursor.x);
                                        cursor_col = fp.x + (if (c.width == 0 and c.character == ' ')
                                            tp.grid.cursor.x + 1 + f_cfx
                                        else
                                            tp.grid.cursor.x + f_cfx);
                                    }
                                }
                            }
                            break;
                        }
                    }
                }
            }
            // While the user types into the status-bar input (rename / search),
            // move the terminal's own cursor to the insertion point so it blinks
            // there, and keep it out of the pane so there is no competing blink.
            const text_input_mode = self.mode == .rename_tab or
                self.mode == .rename_pane or self.mode == .session_title or
                self.mode == .enter_search;
            if (text_input_mode) {
                if (status_cursor_col) |col| {
                    var cup_buf: [16]u8 = undefined;
                    const cup_seq = std.fmt.bufPrint(&cup_buf, "\x1b[{d};{d}H", .{ rows, col + 1 }) catch "";
                    if (cup_seq.len > 0) try output.write(cup_seq);
                    try self.writeShowCursor(output);
                } else {
                    try output.write("\x1b[?25l");
                    self.cursor_shown = false;
                }
            } else {
                // Park the host cursor on the focused pane's cell even when the
                // app hid it (pi, vim, nano draw their own). Terminals anchor
                // IME composition (and `CSI 6n` replies) to their cursor:
                // skipping the CUP left it wherever the last chrome write put
                // it — the status bar fills the bottom row and ends with
                // `\x1b[0K`, so it stopped at the bottom-right cell in
                // wrap-pending state. Every IME preview character typed there
                // wrapped and scrolled the whole window up a line, which in
                // turn cancelled the composition, so composing Chinese in pi
                // crept the window upward. `?25l` still hides the block.
                var cup_buf: [16]u8 = undefined;
                const cup_seq = std.fmt.bufPrint(&cup_buf, "\x1b[{d};{d}H", .{ cursor_row + 1, cursor_col + 1 }) catch "";
                if (cup_seq.len > 0) try output.write(cup_seq);
                if (active_cursor_hidden) {
                    // The focused app hid its cursor; keep the block hidden so a
                    // stray blinking square does not appear on its input line.
                    // The CUP above still docks the host cursor on the caret.
                    try output.write("\x1b[?25l");
                    self.cursor_shown = false;
                } else {
                    // Frames hide the cursor at the start, so always re-show
                    // it here. `writeShowCursor` only sends `?12h` once to
                    // avoid resetting the blink phase on every repaint.
                    try self.writeShowCursor(output);
                }
            }
        }

        try output.write("\x1b[?2026l");

        if (output.buffer.items.len > 0) {
            // Only build an owned copy when somebody will receive it; without a
            // server sender the payload would be allocated and never freed.
            //
            // The frame's geometry travels with it: a client whose terminal is
            // smaller (the window shrank a moment ago, or the shared size still
            // reflects the old size) must drop it instead of painting it — a
            // full-width row wraps in a narrower terminal, spilling the pane's
            // bottom border and the status bar into the row below.
            if (self.bus.senders.to_server) |sender| {
                const content = try self.allocator.dupe(u8, output.buffer.items);
                sender.send(.{ .render_to_all_clients = .{
                    .content = content,
                    .cols = @intCast(@min(cols, std.math.maxInt(u16))),
                    .rows = @intCast(@min(rows, std.math.maxInt(u16))),
                } }) catch {
                    self.allocator.free(content);
                };
            }
        }

        // The frame is on its way: remember what the chrome rows now show (and
        // at which geometry), so the next frame can skip identical chrome.
        self.chrome_cache.cols = cols;
        self.chrome_cache.rows = rows;
        self.chrome_cache.clients = self.renderClientCount();
        self.chrome_cache.valid = true;
        self.last_frame_cols = cols;
        self.last_frame_rows = rows;

        // Stream pane contents to `zeg subscribe` clients (no-op when none).
        self.notifyRenderSubscribers(false);
    }

    /// Report an error to a CLI client waiting on `dump-screen`/`dump-layout`
    /// and unblock it (those actions skip the route thread's normal unblock).
    fn reportDumpError(self: *ScreenThread, client_id: ClientId, message: []const u8) void {
        const pa = self.allocator;
        const msg = pa.dupe(u8, message) catch return;
        const lines = pa.alloc([]const u8, 1) catch {
            pa.free(msg);
            return;
        };
        lines[0] = msg;
        _ = self.bus.senders.sendToServer(.{ .log_error = .{
            .client_id = client_id,
            .lines = lines,
        } }) catch {
            pa.free(msg);
            pa.free(lines);
        };
        _ = self.bus.senders.sendToServer(.{ .unblock_input_thread = .{ .client_id = client_id } }) catch {};
    }

    /// Apply `mouse_mode` at runtime. Disabling mouse mode turns host mouse
    /// reporting off (restoring the terminal's native selection), stops pane
    /// content events and hides pane frames. Re-enable with Ctrl+u; the web
    /// page shows an "Enable mouse" button for the same purpose.
    fn applyMouseMode(self: *ScreenThread, active: bool) void {
        self.mouse_mode_active = active;
        self.tab_manager.force_frames_off = !active;
        const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
        for (self.tab_manager.tabs.items) |*t| {
            t.tiled_grid.force_frames_off = self.tab_manager.force_frames_off;
            t.resize(self.cols, pane_rows);
            self.sendPtyResizeToAllPanes(t);
        }
        // Tell every client to enable/disable mouse reporting on its host
        // terminal.
        _ = self.bus.senders.sendToServer(.{
            .broadcast_mouse_mode = active,
        }) catch {};
        self.renderToBus() catch {};
    }

    /// Runtime-only options set by `zeg options`. Nothing is written to the
    /// config file; values live until the session server exits.
    fn applyRuntimeOption(self: *ScreenThread, key: []const u8, value: []const u8) void {
        if (std.mem.eql(u8, key, "theme")) {
            const idx = ui_components.themes.indexOfName(value) orelse return;
            const t = ui_components.themes.builtin[idx];
            self.theme = t.styling;
            self.ui_palette = t.palette;
            self.ui_theme_index = idx;
            utils.envs.setUiColors(self.ui_palette.fg, self.ui_palette.dim_fg);
            // Deliberately do NOT write theme state to disk for `zeg options`.
            self.renderToBus() catch {};
        } else if (std.mem.eql(u8, key, "mouse_mode")) {
            const active = parseOptionBool(value) orelse return;
            self.applyMouseMode(active);
        } else if (std.mem.eql(u8, key, "pane_frames")) {
            const show = parseOptionBool(value) orelse return;
            self.tab_manager.pane_frames = show;
            const pane_rows = if (self.rows > CHROME_HEIGHT) self.rows - CHROME_HEIGHT else 1;
            for (self.tab_manager.tabs.items) |*t| {
                t.tiled_grid.show_frames = show;
                t.resize(self.cols, pane_rows);
                self.sendPtyResizeToAllPanes(t);
            }
            self.renderToBus() catch {};
        } else if (std.mem.eql(u8, key, "copy_on_select")) {
            if (parseOptionBool(value)) |enabled| self.copy_on_select = enabled;
        } else if (std.mem.eql(u8, key, "copy_clipboard")) {
            if (std.mem.eql(u8, value, "primary")) {
                self.copy_clipboard_primary = true;
            } else if (std.mem.eql(u8, value, "system")) {
                self.copy_clipboard_primary = false;
            }
        } else if (std.mem.eql(u8, key, "copy_command")) {
            if (self.copy_command) |old| self.allocator.free(old);
            self.copy_command = if (value.len > 0) self.allocator.dupe(u8, value) catch null else null;
            // Empty clears back to the platform default (macOS: pbcopy).
            utils.envs.setCopyCommand(self.effectiveCopyCommand());
        }
    }

    /// Stream pane contents to subscribed CLI clients (`zeg subscribe`).
    ///
    /// Mirrors zeg's `deliver_subscriber_updates_from_map`: pane contents are
    /// looked up across *all* tabs, unchanged viewports are only re-sent on the
    /// initial delivery (subsequent updates are diffed against the last hash),
    /// scrollback is only included with the initial snapshot, and panes that no
    /// longer exist produce a `subscribed_pane_closed` event (or an error for an
    /// unknown pane at subscribe time) so the CLI client can exit.
    fn notifyRenderSubscribers(self: *ScreenThread, is_initial: bool) void {
        if (self.render_subscribers.count() == 0) return;

        var dead_clients: std.ArrayList(ClientId) = .empty;
        defer dead_clients.deinit(self.allocator);

        var sub_iter = self.render_subscribers.iterator();
        while (sub_iter.next()) |entry| {
            const client_id = entry.key_ptr.*;
            const sub = entry.value_ptr;

            // Target panes: explicit subscription, or every terminal pane of the
            // active tab when the CLI asked for "all panes".
            var pane_ids: std.ArrayList(PaneId) = .empty;
            defer pane_ids.deinit(self.allocator);
            if (sub.pane_ids.items.len > 0) {
                for (sub.pane_ids.items) |pid| pane_ids.append(self.allocator, pid) catch {};
            } else if (self.tab_manager.activeTab()) |tab| {
                var rects: [MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
                const rect_count = tab.tiled_grid.collectPaneRects(&rects);
                for (rects[0..rect_count]) |*r| {
                    if (r.pane == .terminal) pane_ids.append(self.allocator, .{ .terminal = r.pane.id() }) catch {};
                }
                for (tab.floating_grid.panes.items) |*fp| {
                    pane_ids.append(self.allocator, .{ .terminal = fp.pane.id }) catch {};
                }
            }

            var closed_panes: std.ArrayList(u32) = .empty;
            defer closed_panes.deinit(self.allocator);

            for (pane_ids.items) |pid| {
                const pane_id: u32 = switch (pid) {
                    .terminal => |id| id,
                    // Plugin pane contents are rendered from the plugin's own
                    // render buffer; text extraction is not implemented yet, so
                    // they are kept subscribed but never updated.
                    .plugin => continue,
                };
                const tp = findTerminalPane(self, pane_id) orelse {
                    if (is_initial) {
                        const msg = std.fmt.allocPrint(self.allocator, "Pane terminal_{d} not found", .{pane_id}) catch continue;
                        const lines = self.allocator.alloc([]const u8, 1) catch {
                            self.allocator.free(msg);
                            continue;
                        };
                        lines[0] = msg;
                        _ = self.bus.senders.sendToServer(.{ .log_error = .{
                            .client_id = client_id,
                            .lines = lines,
                        } }) catch {
                            self.allocator.free(msg);
                            self.allocator.free(lines);
                        };
                    } else {
                        closed_panes.append(self.allocator, pane_id) catch {};
                    }
                    continue;
                };

                // Viewport rows: styled (--ansi) or plain.
                var viewport_lines: std.ArrayList([]const u8) = .empty;
                defer viewport_lines.deinit(self.allocator);
                var hash = std.hash.Wyhash.init(0);
                for (tp.grid.viewport.items) |*row| {
                    const line = if (sub.ansi)
                        tp.grid.rowAnsiText(self.allocator, row) catch break
                    else
                        tp.grid.rowPlainText(self.allocator, row) catch break;
                    hash.update(line);
                    hash.update(&[_]u8{0});
                    viewport_lines.append(self.allocator, line) catch {
                        self.allocator.free(line);
                        break;
                    };
                }
                const new_hash = hash.final();

                // Only re-send when the rendered viewport actually changed.
                if (!is_initial) {
                    const prev = sub.previous_hashes.get(pane_id);
                    if (prev != null and prev.? == new_hash) continue;
                }

                // Scrollback only accompanies the initial snapshot (zeg sends
                // `scrollback: None` for later updates). `0` means "all".
                var scrollback_lines: std.ArrayList([]const u8) = .empty;
                defer scrollback_lines.deinit(self.allocator);
                if (is_initial and sub.scrollback != null) {
                    const above = &tp.grid.lines_above;
                    const n = sub.scrollback.?;
                    const start: usize = if (n == 0 or above.items.len <= n) 0 else above.items.len - n;
                    for (above.items[start..]) |*row| {
                        const line = if (sub.ansi)
                            tp.grid.rowAnsiText(self.allocator, row) catch break
                        else
                            tp.grid.rowPlainText(self.allocator, row) catch break;
                        scrollback_lines.append(self.allocator, line) catch {
                            self.allocator.free(line);
                            break;
                        };
                    }
                }

                const vp = viewport_lines.toOwnedSlice(self.allocator) catch &.{};
                const sb = scrollback_lines.toOwnedSlice(self.allocator) catch &.{};
                _ = self.bus.senders.sendToServer(.{ .pane_render_update = .{
                    .client_id = client_id,
                    .pane_id = pane_id,
                    .viewport = vp,
                    .scrollback = sb,
                    .has_scrollback = sub.has_scrollback,
                    .is_initial = is_initial,
                } }) catch {
                    for (vp) |line| self.allocator.free(line);
                    self.allocator.free(vp);
                    for (sb) |line| self.allocator.free(line);
                    self.allocator.free(sb);
                    continue;
                };
                sub.previous_hashes.put(pane_id, new_hash) catch {};
            }

            // Drop panes that vanished since the last snapshot.
            for (closed_panes.items) |closed_pid| {
                var i: usize = 0;
                while (i < sub.pane_ids.items.len) {
                    const id: u32 = switch (sub.pane_ids.items[i]) {
                        .terminal => |n| n,
                        .plugin => |n| n,
                    };
                    if (id == closed_pid) {
                        _ = sub.pane_ids.orderedRemove(i);
                        _ = sub.previous_hashes.remove(closed_pid);
                    } else i += 1;
                }
                _ = self.bus.senders.sendToServer(.{ .subscribed_pane_closed = .{
                    .client_id = client_id,
                    .pane_id = closed_pid,
                } }) catch {};
            }
            if (sub.pane_ids.items.len == 0 and (is_initial or closed_panes.items.len > 0)) {
                // A subscription with no remaining panes (either an explicit
                // "all panes" watch whose tab is gone, or all watched panes
                // closed) has nothing left to stream.
                if (closed_panes.items.len > 0) dead_clients.append(self.allocator, client_id) catch {};
            }
        }

        for (dead_clients.items) |cid| {
            if (self.render_subscribers.fetchRemove(cid)) |old| {
                var old_sub = old.value;
                old_sub.pane_ids.deinit(self.allocator);
                old_sub.previous_hashes.deinit();
            }
        }
    }

    /// Serialize the current session layout and save to disk.
    fn saveSessionToDisk(self: *ScreenThread) void {
        const pa = std.heap.page_allocator; // temporary allocations
        const data_dir = utils.sessions.getSessionRootDir(pa) catch return;
        defer pa.free(data_dir);

        var tabs_list: std.ArrayList(SerializedTab) = .empty;
        errdefer tabs_list.deinit(pa);

        for (self.tab_manager.tabs.items) |*tab| {
            var panes: std.ArrayList(session_serialization.SerializedPane) = .empty;
            errdefer panes.deinit(pa);

            tab.tiled_grid.collectSessionPanes(pa, &panes) catch {};
            tab.floating_grid.collectSessionPanes(pa, &panes) catch {};

            // Persist stable layout roles alongside the pane geometry. The
            // role map itself is not part of the pane grid.
            for (panes.items) |*pn| {
                const pane_id: u32 = switch (pn.id) {
                    .terminal => |id| id,
                    .plugin => |id| id,
                };
                if (tab.roleForPane(pane_id)) |role| {
                    pn.role = pa.dupe(u8, role) catch null;
                }
            }

            tabs_list.append(pa, .{
                .position = @intCast(tab.position),
                .name = pa.dupe(u8, tab.name) catch continue,
                .panes = panes.toOwnedSlice(pa) catch continue,
                .is_sync_active = tab.synced,
            }) catch {};
        }

        const session = SerializedSession{
            .name = self.getSessionName(),
            .tabs = tabs_list.items,
            .version = "0.1.0",
        };

        session_serialization.saveSession(session, data_dir) catch {};

        // Keep only the newest `exited_sessions_limit` EXITED sessions. Live
        // sessions are skipped by the pruner.
        utils.sessions.pruneExitedSessions(self.exited_sessions_limit);

        // Free tab names and pane slices allocated during serialization
        for (tabs_list.items) |st| {
            pa.free(st.name);
            for (st.panes) |pn| {
                if (pn.title.len > 0) pa.free(pn.title);
                if (pn.role) |role| pa.free(role);
                if (pn.scrollback) |sb| pa.free(sb);
            }
            pa.free(st.panes);
        }
        tabs_list.deinit(pa);
    }

    /// Whether at least one attached client is the web terminal. The status
    /// bar only shows the sticky CTRL/ALT toggles in that case.
    fn hasWebClient(self: *ScreenThread) bool {
        var it = self.clients.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.is_web) return true;
        }
        return false;
    }

    /// Register a new client.
    pub fn getOrCreateClient(self: *ScreenThread, client_id: ClientId) ClientId {
        if (!self.clients.contains(client_id)) {
            self.clients.put(client_id, .{}) catch {};
            if (client_id >= self.next_client_id) {
                self.next_client_id = client_id + 1;
            }
            // A fresh terminal starts blank: the cached chrome must not be
            // skipped for it, even when the shared size does not change.
            self.chrome_cache.valid = false;
        }
        return client_id;
    }
};

test "zeg server screen ScreenInstruction 构造" {
    const instr: ScreenInstruction = .exit;
    try std.testing.expect(instr == .exit);
}

test "zeg server screen ScreenInstruction Render" {
    const instr: ScreenInstruction = .render;
    try std.testing.expect(instr == .render);
}

test "zeg server screen ScreenThread init/deinit" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();

    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&ch, .{}), "test");
    defer st.deinit();
    try std.testing.expect(!st.running);
}

test "zeg server screen ScreenThread 创建初始标签页" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();

    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&ch, .{}), "test");
    defer st.deinit();

    const thread = try std.Thread.spawn(.{}, struct {
        fn run(thread_self: *ScreenThread) void {
            thread_self.run();
        }
    }.run, .{&st});

    ch.send(.exit) catch {};
    thread.join();
    try std.testing.expect(!st.running);
}

test "zeg server screen add_watcher_client 无客户端时用 watcher 尺寸启动" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();

    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&ch, .{}), "watch-test");
    defer st.deinit();

    // Simulate a headless session: initial tab exists, PTY spawn deferred.
    st.tab_manager.newTabWithPane(80, 22, "") catch {};
    st.needs_pty_spawn = true;
    st.registerWatcher(7, 100, 30);

    // The watcher is registered but does not count as a sized client.
    try std.testing.expect(st.watcher_clients.contains(7));
    try std.testing.expect(!st.clients.contains(7));
    // ...yet its size seeded the session so the deferred PTY could start.
    try std.testing.expect(!st.needs_pty_spawn);
    try std.testing.expectEqual(@as(usize, 100), st.cols);
    try std.testing.expectEqual(@as(usize, 30), st.rows);
}

test "zeg server screen 双击检测 同格同窗400ms内" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();

    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&ch, .{}), "click-test");
    defer st.deinit();

    try std.testing.expect(!st.recordClickForWordSelect(1, 5, 5, 1000));
    try std.testing.expect(st.recordClickForWordSelect(1, 5, 5, 1200));
    // Different cell, pane, or too slow: not a double-click.
    try std.testing.expect(!st.recordClickForWordSelect(1, 5, 6, 1400));
    try std.testing.expect(!st.recordClickForWordSelect(2, 5, 6, 1500));
    try std.testing.expect(!st.recordClickForWordSelect(2, 5, 6, 2500));
}

test "zeg server screen ScreenThread 客户端注册" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();

    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&ch, .{}), "test");
    defer st.deinit();

    const id = st.getOrCreateClient(42);
    try std.testing.expectEqual(@as(ClientId, 42), id);
    try std.testing.expect(st.clients.contains(42));
}

test "zeg server screen listPanes 输出 JSON" {
    const tbus = @import("thread_bus.zig");
    const ServerInstruction = tbus.ServerInstruction;
    var screen_ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer screen_ch.deinit();
    var server_ch = tbus.Channel(ServerInstruction).init(std.testing.allocator);
    defer server_ch.deinit();

    const senders = tbus.ThreadSenders{
        .to_server = tbus.SenderWithContext(ServerInstruction).init(&server_ch),
    };
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&screen_ch, senders), "test");
    defer st.deinit();

    const thread = try std.Thread.spawn(.{}, struct {
        fn run(thread_self: *ScreenThread) void {
            thread_self.run();
        }
    }.run, .{&st});

    // The screen thread creates an initial tab with one pane on startup.
    try screen_ch.send(.{ .list_panes = .{
        .client_id = 7,
        .output_json = true,
    } });

    // Expect a query_response with a JSON array of panes, then unblock.
    const instr = server_ch.receive() orelse return error.TestUnexpectedResult;
    switch (instr) {
        .query_response => |q| {
            try std.testing.expectEqual(@as(ClientId, 7), q.client_id);
            try std.testing.expect(std.mem.startsWith(u8, q.data, "["));
            try std.testing.expect(std.mem.indexOf(u8, q.data, "\"id\"") != null);
            std.testing.allocator.free(q.data);
        },
        else => return error.TestUnexpectedResult,
    }
    if (server_ch.receive() == null) return error.TestUnexpectedResult; // unblock_input_thread
    screen_ch.send(.exit) catch {};
    thread.join();
}

test "zeg server screen listTabs 输出表头" {
    const tbus = @import("thread_bus.zig");
    const ServerInstruction = tbus.ServerInstruction;
    var screen_ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer screen_ch.deinit();
    var server_ch = tbus.Channel(ServerInstruction).init(std.testing.allocator);
    defer server_ch.deinit();

    const senders = tbus.ThreadSenders{
        .to_server = tbus.SenderWithContext(ServerInstruction).init(&server_ch),
    };
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&screen_ch, senders), "test");
    defer st.deinit();

    const thread = try std.Thread.spawn(.{}, struct {
        fn run(thread_self: *ScreenThread) void {
            thread_self.run();
        }
    }.run, .{&st});

    try screen_ch.send(.{ .list_tabs = .{
        .client_id = 7,
        .show_all = true,
    } });

    // Table output is allocated with self.allocator (testing allocator in tests).
    const instr = server_ch.receive() orelse return error.TestUnexpectedResult;
    switch (instr) {
        .query_response => |q| {
            try std.testing.expect(std.mem.startsWith(u8, q.data, "TAB_ID"));
            std.testing.allocator.free(q.data);
        },
        else => return error.TestUnexpectedResult,
    }
    if (server_ch.receive() == null) return error.TestUnexpectedResult; // unblock_input_thread
    screen_ch.send(.exit) catch {};
    thread.join();
}

test "zeg server screen floating content row 空白行不擦除右侧边框" {
    const allocator = std.testing.allocator;
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);

    var row = [_]TerminalCharacter{
        .{ .character = 'h', .width = 1 },
        .{ .character = 'i', .width = 1 },
    };
    // Text row: "hi" + 6 padding spaces to cover 8 content cells.
    try ScreenThread.appendFloatingContentRow(&buf, allocator, &row, 0, 2, 8);
    // Must never emit erase-to-end-of-line: the tiled panes were already
    // drawn this frame, so `\x1b[K` would wipe the borders to the right of
    // the floating popup (the reported intermittent-missing-border bug).
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "\x1b[K") == null);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "\x1b[0K") == null);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "hi") != null);
    try std.testing.expect(std.mem.endsWith(u8, buf.items, "      "));

    // Empty/blank row is padded to the full content width, still without any
    // erase sequence.
    buf.clearRetainingCapacity();
    try ScreenThread.appendFloatingContentRow(&buf, allocator, &[_]TerminalCharacter{}, 1, 2, 5);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "\x1b[K") == null);
    try std.testing.expect(std.mem.endsWith(u8, buf.items, "     "));
}

test "zeg server screen floating content row 宽字符不越界" {
    const allocator = std.testing.allocator;
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);

    var row = [_]TerminalCharacter{
        .{ .character = '世', .width = 2 },
    };
    // Wide char occupies 2 cells; 3 cells available => one padding space.
    try ScreenThread.appendFloatingContentRow(&buf, allocator, &row, 0, 0, 3);
    try std.testing.expect(std.mem.endsWith(u8, buf.items, " "));
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "世") != null);

    // A wide char that would overflow a 1-cell area is dropped entirely and
    // replaced by a space.
    buf.clearRetainingCapacity();
    try ScreenThread.appendFloatingContentRow(&buf, allocator, &row, 0, 0, 1);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "世") == null);
    try std.testing.expect(std.mem.endsWith(u8, buf.items, " "));
}

test "zeg server screen mouse SGR 编码按键与释放" {
    const a = std.testing.allocator;
    const press: MouseEventPayload = .{ .client_id = 0, .event_kind = "press", .x = 5, .y = 5, .left = true };

    const p = encodeMouseEvent(a, .normal, .sgr, press, 0, 0).?;
    defer a.free(p);
    try std.testing.expectEqualStrings("\x1b[<0;1;1M", p);

    const rel: MouseEventPayload = .{ .client_id = 0, .event_kind = "release", .x = 5, .y = 5, .left = true };
    const r = encodeMouseEvent(a, .normal, .sgr, rel, 4, 2).?;
    defer a.free(r);
    try std.testing.expectEqualStrings("\x1b[<0;5;3m", r);

    const wheel: MouseEventPayload = .{ .client_id = 0, .event_kind = "press", .x = 1, .y = 1, .wheel_up = true };
    const w = encodeMouseEvent(a, .normal, .sgr, wheel, 0, 0).?;
    defer a.free(w);
    try std.testing.expectEqualStrings("\x1b[<64;1;1M", w);
}

test "zeg server screen mouse-reporting pane 点击聚焦" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&ch, .{}), "test");
    defer st.deinit();
    try st.tab_manager.newTabWithPane(80, 24, "");
    const tab = st.tab_manager.activeTab().?;
    const first_id = tab.getActivePane().?.id;

    const second = try std.testing.allocator.create(TerminalPane);
    second.* = try TerminalPane.init(std.testing.allocator, 2, 80, 24);
    try tab.newPane(second, .right);
    tab.resize(80, 24);
    // Use a tracking mode that does not emit an event, so this test exercises
    // the click-to-focus path without owning a PTY writer allocation.
    second.mouse_reporting = true;
    second.mouse_tracking = .off;
    second.mouse_mode = .no_encoding;
    tab.setActivePane(first_id);

    var rects: [MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
    const count = tab.tiled_grid.collectPaneRects(&rects);
    var second_rect: ?TiledPaneGrid.PaneRect = null;
    for (rects[0..count]) |rect| {
        if (rect.pane.id() == 2) second_rect = rect;
    }
    const rect = second_rect orelse return error.TestUnexpectedResult;

    try st.handle(.{ .mouse_event = .{
        .client_id = 0,
        .event_kind = "press",
        .x = rect.x + 2,
        .y = rect.y + 3,
        .left = true,
    } });
    try std.testing.expectEqual(@as(?u32, 2), tab.active_pane_id);
}

test "zeg server screen scroll 模式 copy_on_select false 时选区可由 Copy 动作复制" {
    const tbus = @import("thread_bus.zig");
    const ServerInstruction = tbus.ServerInstruction;
    var screen_ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer screen_ch.deinit();
    var server_ch = tbus.Channel(ServerInstruction).init(std.testing.allocator);
    defer server_ch.deinit();
    const senders = tbus.ThreadSenders{
        .to_server = tbus.SenderWithContext(ServerInstruction).init(&server_ch),
    };
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&screen_ch, senders), "test");
    defer st.deinit();
    // Copy-on-release is the portable default; opting out is explicit.
    try std.testing.expect(st.copy_on_select);
    try st.tab_manager.newTabWithPane(80, 24, "");
    const tab = st.tab_manager.activeTab().?;
    tab.resize(80, 24);
    const pane = tab.getActivePane().?;
    pane.processBytes("hello world\r\n");

    // The `copy_on_select false` workflow: dragging keeps the selection, and
    // the user copies it with the configured Copy key (Alt+c).
    st.copy_on_select = false;
    st.mode = .scroll;

    var rects: [MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
    const count = tab.tiled_grid.collectPaneRects(&rects);
    try std.testing.expect(count > 0);
    const rect = rects[0];

    try st.handle(.{ .mouse_event = .{ .client_id = 0, .event_kind = "press", .x = rect.x + 2, .y = rect.y + 3, .left = true } });
    try st.handle(.{ .mouse_event = .{ .client_id = 0, .event_kind = "motion", .x = rect.x + 12, .y = rect.y + 3, .left = true } });
    try st.handle(.{ .mouse_event = .{ .client_id = 0, .event_kind = "release", .x = rect.x + 12, .y = rect.y + 3, .left = true } });

    try std.testing.expect(pane.selection != null);
    try std.testing.expect(pane.selection.?.active);

    try st.handle(.{ .copy = .{ .client_id = 0 } });
    try std.testing.expect(std.mem.indexOf(u8, st.clipboard_buffer.items, "hello") != null);

    // The OSC 52 sequence is handed to the server thread, which owns and
    // frees it. Drain that channel so the test allocator sees the same
    // ownership transfer.
    server_ch.close();
    while (server_ch.receive()) |msg| tbus.freeServerInstruction(std.testing.allocator, msg);
}

test "zeg server screen 状态栏菜单展开与折叠" {
    const tbus = @import("thread_bus.zig");
    const ServerInstruction = tbus.ServerInstruction;
    var screen_ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer screen_ch.deinit();
    var server_ch = tbus.Channel(ServerInstruction).init(std.testing.allocator);
    defer server_ch.deinit();
    var shared = std.atomic.Value(u8).init(@backingInt(utils.data.InputMode.normal));
    const senders = tbus.ThreadSenders{
        .to_server = tbus.SenderWithContext(ServerInstruction).init(&server_ch),
        .shared_mode = &shared,
    };
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&screen_ch, senders), "test");
    defer st.deinit();
    try st.tab_manager.newTabWithPane(80, 24, "");
    const tab = st.tab_manager.activeTab().?;
    tab.resize(80, 24);

    // `Alt +`: the right-side hints are expanded for 3 seconds.
    try st.handle(.expand_status_hints);
    try std.testing.expect(st.status_alt_expanded_until_ms != 0);
    try std.testing.expectEqual(@as(i64, 0), st.status_main_expanded_until_ms);

    // `Ctrl +`: the left menu expands and the right side collapses again.
    try st.handle(.expand_status_main);
    try std.testing.expect(st.status_main_expanded_until_ms != 0);
    try std.testing.expectEqual(@as(i64, 0), st.status_alt_expanded_until_ms);

    // `Ctrl ]`: NORMAL -> CTRL -> ALT -> NORMAL.
    try st.handle(.collapse_status_expansion);
    try st.handle(.cycle_status_expansion);
    try std.testing.expect(st.status_main_expanded_until_ms != 0);
    try std.testing.expectEqual(@as(i64, 0), st.status_alt_expanded_until_ms);
    try st.handle(.cycle_status_expansion);
    try std.testing.expectEqual(@as(i64, 0), st.status_main_expanded_until_ms);
    try std.testing.expect(st.status_alt_expanded_until_ms != 0);
    try st.handle(.cycle_status_expansion);
    try std.testing.expectEqual(@as(i64, 0), st.status_main_expanded_until_ms);
    try std.testing.expectEqual(@as(i64, 0), st.status_alt_expanded_until_ms);

    // Any key press or menu click collapses the preview immediately.
    try st.handle(.collapse_status_expansion);
    try std.testing.expectEqual(@as(i64, 0), st.status_main_expanded_until_ms);
    try std.testing.expectEqual(@as(i64, 0), st.status_alt_expanded_until_ms);

    // Pressing the same expander again toggles the preview closed.
    try st.handle(.expand_status_main);
    try st.handle(.expand_status_main);
    try std.testing.expectEqual(@as(i64, 0), st.status_main_expanded_until_ms);

    // Once the deadline has passed, the next render collapses again.
    try st.handle(.expand_status_hints);
    st.status_alt_expanded_until_ms = 1;
    try st.renderToBus();
    try std.testing.expectEqual(@as(i64, 0), st.status_alt_expanded_until_ms);

    // Free the rendered frames the screen handed to the server thread.
    server_ch.close();
    while (server_ch.receive()) |msg| tbus.freeServerInstruction(std.testing.allocator, msg);
}

test "zeg server screen web 客户端禁用 Ctrl+] 状态栏切换" {
    const tbus = @import("thread_bus.zig");
    const ServerInstruction = tbus.ServerInstruction;
    var screen_ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer screen_ch.deinit();
    var server_ch = tbus.Channel(ServerInstruction).init(std.testing.allocator);
    defer server_ch.deinit();
    var shared = std.atomic.Value(u8).init(@backingInt(utils.data.InputMode.normal));
    const senders = tbus.ThreadSenders{
        .to_server = tbus.SenderWithContext(ServerInstruction).init(&server_ch),
        .shared_mode = &shared,
    };
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&screen_ch, senders), "test");
    defer st.deinit();
    try st.tab_manager.newTabWithPane(80, 24, "");
    const tab = st.tab_manager.activeTab().?;
    tab.resize(80, 24);

    // A web client is attached: the bar shows the ALT/SHIFT/TAB/ESC tokens, so
    // `Ctrl ]` must not rotate the CTRL/ALT preview (nor restart its 3-second
    // hide timer) — the `] SWITCH` tile is not drawn for that client either.
    try st.handle(.{ .add_client = .{ .client_id = 1, .is_web_client = true, .tab_position = null } });
    try st.handle(.cycle_status_expansion);
    try std.testing.expectEqual(@as(i64, 0), st.status_main_expanded_until_ms);
    try std.testing.expectEqual(@as(i64, 0), st.status_alt_expanded_until_ms);
    try st.handle(.cycle_status_expansion);
    try std.testing.expectEqual(@as(i64, 0), st.status_main_expanded_until_ms);
    try std.testing.expectEqual(@as(i64, 0), st.status_alt_expanded_until_ms);

    // Without the web client the same action still cycles.
    try st.handle(.{ .remove_client = .{ .client_id = 1 } });
    try st.handle(.cycle_status_expansion);
    try std.testing.expect(st.status_main_expanded_until_ms != 0);

    // Free the rendered frames the screen handed to the server thread.
    server_ch.close();
    while (server_ch.receive()) |msg| tbus.freeServerInstruction(std.testing.allocator, msg);
}

test "zeg server screen 滚轮上滚进入 SCROLL 模式" {
    const tbus = @import("thread_bus.zig");
    const ServerInstruction = tbus.ServerInstruction;
    var screen_ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer screen_ch.deinit();
    var server_ch = tbus.Channel(ServerInstruction).init(std.testing.allocator);
    defer server_ch.deinit();
    var shared = std.atomic.Value(u8).init(@backingInt(utils.data.InputMode.normal));
    const senders = tbus.ThreadSenders{
        .to_server = tbus.SenderWithContext(ServerInstruction).init(&server_ch),
        .shared_mode = &shared,
    };
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&screen_ch, senders), "test");
    defer st.deinit();
    try st.tab_manager.newTabWithPane(80, 24, "");
    const tab = st.tab_manager.activeTab().?;
    tab.resize(80, 24);
    const pane = tab.getActivePane().?;
    // Scrollback content is required for the offset to move.
    var i: usize = 0;
    while (i < 40) : (i += 1) pane.processBytes("line\r\n");
    try std.testing.expectEqual(utils.data.InputMode.normal, st.mode);

    var rects: [MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
    const count = tab.tiled_grid.collectPaneRects(&rects);
    try std.testing.expect(count > 0);
    const rect = rects[0];

    // Wheel up over the pane: the scroll menu opens (status bar + scroll
    // keys) and the shared mode the route thread reads follows along.
    try st.handle(.{ .mouse_event = .{ .client_id = 0, .event_kind = "press", .x = rect.x + 2, .y = rect.y + 3, .wheel_up = true } });
    try std.testing.expectEqual(utils.data.InputMode.scroll, st.mode);
    try std.testing.expectEqual(@as(u8, @backingInt(utils.data.InputMode.scroll)), shared.load(.monotonic));
    try std.testing.expect(pane.scroll_offset > 0);

    // The status bar switches to the SCROLL menu.
    try std.testing.expectEqualStrings("scroll", @tagName(utils.data.InputMode.scroll));

    // Wheeling down does not open the menu from NORMAL …
    st.mode = .normal;
    shared.store(@backingInt(utils.data.InputMode.normal), .monotonic);
    try st.handle(.{ .mouse_event = .{ .client_id = 0, .event_kind = "press", .x = rect.x + 2, .y = rect.y + 3, .wheel_down = true } });
    try std.testing.expectEqual(utils.data.InputMode.normal, st.mode);

    // … and a non-NORMAL menu (PANE) is not replaced by the wheel.
    st.mode = .pane;
    try st.handle(.{ .mouse_event = .{ .client_id = 0, .event_kind = "press", .x = rect.x + 2, .y = rect.y + 3, .wheel_up = true } });
    try std.testing.expectEqual(utils.data.InputMode.pane, st.mode);

    server_ch.close();
    while (server_ch.receive()) |msg| tbus.freeServerInstruction(std.testing.allocator, msg);
}

test "zeg server screen SCROLL 滚动到底自动回 NORMAL 而 SEARCH 保持不变" {
    const tbus = @import("thread_bus.zig");
    const ServerInstruction = tbus.ServerInstruction;
    var screen_ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer screen_ch.deinit();
    var server_ch = tbus.Channel(ServerInstruction).init(std.testing.allocator);
    defer server_ch.deinit();
    var shared = std.atomic.Value(u8).init(@backingInt(utils.data.InputMode.normal));
    const senders = tbus.ThreadSenders{
        .to_server = tbus.SenderWithContext(ServerInstruction).init(&server_ch),
        .shared_mode = &shared,
    };
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&screen_ch, senders), "scroll-bottom");
    defer st.deinit();
    try st.tab_manager.newTabWithPane(80, 24, "");
    const tab = st.tab_manager.activeTab().?;
    tab.resize(80, 24);
    const pane = tab.getActivePane().?;
    var i: usize = 0;
    while (i < 60) : (i += 1) pane.processBytes("line\r\n");

    // Keyboard line scroll: one line above the bottom + one line down lands
    // in NORMAL, and the shared mode the route thread reads follows.
    st.mode = .scroll;
    shared.store(@backingInt(utils.data.InputMode.scroll), .monotonic);
    pane.scrollUp(1);
    try st.handle(.{ .scroll_down = .{ .client_id = 0 } });
    try std.testing.expectEqual(@as(usize, 0), pane.scroll_offset);
    try std.testing.expectEqual(utils.data.InputMode.normal, st.mode);
    try std.testing.expectEqual(@as(u8, @backingInt(utils.data.InputMode.normal)), shared.load(.monotonic));

    // Page / half-page / scroll-to-bottom all leave SCROLL on reaching the tail.
    st.mode = .scroll;
    pane.scrollUp(5);
    try st.handle(.{ .page_scroll_down = .{ .client_id = 0 } });
    try std.testing.expectEqual(utils.data.InputMode.normal, st.mode);

    st.mode = .scroll;
    pane.scrollUp(5);
    try st.handle(.{ .half_page_scroll_down = .{ .client_id = 0 } });
    try std.testing.expectEqual(utils.data.InputMode.normal, st.mode);

    st.mode = .scroll;
    pane.scrollUp(20);
    try st.handle(.{ .scroll_to_bottom = .{ .client_id = 0 } });
    try std.testing.expectEqual(@as(usize, 0), pane.scroll_offset);
    try std.testing.expectEqual(utils.data.InputMode.normal, st.mode);

    // Wheel down in SCROLL also returns to NORMAL at the bottom.
    var rects: [MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
    const count = tab.tiled_grid.collectPaneRects(&rects);
    try std.testing.expect(count > 0);
    const rect = rects[0];
    st.mode = .scroll;
    shared.store(@backingInt(utils.data.InputMode.scroll), .monotonic);
    pane.scrollUp(2);
    try st.handle(.{ .mouse_event = .{ .client_id = 0, .event_kind = "press", .x = rect.x + 2, .y = rect.y + 3, .wheel_down = true } });
    try std.testing.expectEqual(@as(usize, 0), pane.scroll_offset);
    try std.testing.expectEqual(utils.data.InputMode.normal, st.mode);

    // SEARCH keeps its mode and highlights even when scrolled to the bottom.
    st.mode = .search;
    shared.store(@backingInt(utils.data.InputMode.search), .monotonic);
    pane.scrollUp(1);
    try st.handle(.{ .scroll_down = .{ .client_id = 0 } });
    try std.testing.expectEqual(@as(usize, 0), pane.scroll_offset);
    try std.testing.expectEqual(utils.data.InputMode.search, st.mode);
    try std.testing.expectEqual(@as(u8, @backingInt(utils.data.InputMode.search)), shared.load(.monotonic));

    pane.scrollUp(2);
    try st.handle(.{ .mouse_event = .{ .client_id = 0, .event_kind = "press", .x = rect.x + 2, .y = rect.y + 3, .wheel_down = true } });
    try std.testing.expectEqual(@as(usize, 0), pane.scroll_offset);
    try std.testing.expectEqual(utils.data.InputMode.search, st.mode);

    server_ch.close();
    while (server_ch.receive()) |msg| tbus.freeServerInstruction(std.testing.allocator, msg);
}

test "zeg server screen 空搜索文本确认时进入 SCROLL 而非 SEARCH" {
    const tbus = @import("thread_bus.zig");
    const ServerInstruction = tbus.ServerInstruction;
    var screen_ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer screen_ch.deinit();
    var server_ch = tbus.Channel(ServerInstruction).init(std.testing.allocator);
    defer server_ch.deinit();
    var shared = std.atomic.Value(u8).init(@backingInt(utils.data.InputMode.normal));
    const senders = tbus.ThreadSenders{
        .to_server = tbus.SenderWithContext(ServerInstruction).init(&server_ch),
        .shared_mode = &shared,
    };
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&screen_ch, senders), "test");
    defer st.deinit();
    try st.tab_manager.newTabWithPane(80, 24, "");
    st.tab_manager.activeTab().?.resize(80, 24);

    // Ctrl+s → ENTER_SEARCH (buffer empty), Enter → SEARCH is requested.
    try st.handle(.{ .switch_to_mode = .{ .client_id = 0, .mode = .enter_search } });
    try std.testing.expectEqual(utils.data.InputMode.enter_search, st.mode);
    try st.handle(.{ .switch_to_mode = .{ .client_id = 0, .mode = .search } });
    try std.testing.expectEqual(utils.data.InputMode.scroll, st.mode);
    // The route thread's keybind lookup must follow, or `j`/`k` would be typed
    // into the pane instead of scrolling.
    try std.testing.expectEqual(@as(u8, @backingInt(utils.data.InputMode.scroll)), shared.load(.monotonic));

    // Whitespace only is still an empty query.
    st.mode = .enter_search;
    st.search_buffer.clearRetainingCapacity();
    try st.search_buffer.appendSlice(std.testing.allocator, "   ");
    try st.handle(.{ .switch_to_mode = .{ .client_id = 0, .mode = .search } });
    try std.testing.expectEqual(utils.data.InputMode.scroll, st.mode);

    // A real query still enters SEARCH.
    st.mode = .enter_search;
    st.search_buffer.clearRetainingCapacity();
    try st.search_buffer.appendSlice(std.testing.allocator, "needle");
    try st.handle(.{ .switch_to_mode = .{ .client_id = 0, .mode = .search } });
    try std.testing.expectEqual(utils.data.InputMode.search, st.mode);

    // `Confirm;` in the search prompt follows the same rule as Enter.
    st.mode = .enter_search;
    st.search_buffer.clearRetainingCapacity();
    try st.handle(.{ .confirm = .{ .client_id = 0 } });
    try std.testing.expectEqual(utils.data.InputMode.scroll, st.mode);

    st.mode = .enter_search;
    try st.search_buffer.appendSlice(std.testing.allocator, "needle");
    try st.handle(.{ .confirm = .{ .client_id = 0 } });
    try std.testing.expectEqual(utils.data.InputMode.search, st.mode);

    server_ch.close();
    while (server_ch.receive()) |msg| tbus.freeServerInstruction(std.testing.allocator, msg);
}

test "zeg server screen detach 指令先回到 NORMAL 模式" {
    const tbus = @import("thread_bus.zig");
    const ServerInstruction = tbus.ServerInstruction;
    var screen_ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer screen_ch.deinit();
    var server_ch = tbus.Channel(ServerInstruction).init(std.testing.allocator);
    defer server_ch.deinit();
    var shared = std.atomic.Value(u8).init(@backingInt(utils.data.InputMode.normal));
    const senders = tbus.ThreadSenders{
        .to_server = tbus.SenderWithContext(ServerInstruction).init(&server_ch),
        .shared_mode = &shared,
    };
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&screen_ch, senders), "test");
    defer st.deinit();
    try st.tab_manager.newTabWithPane(80, 24, "");
    st.tab_manager.activeTab().?.resize(80, 24);

    // Plugin/CLI detach while the SESSION menu is up (`detach()` host call).
    try st.handle(.{ .switch_to_mode = .{ .client_id = 0, .mode = .session } });
    try std.testing.expectEqual(utils.data.InputMode.session, st.mode);
    try st.handle(.detach);

    // The session survives the detach, so the mode the next attach resumes must
    // be NORMAL — not SESSION, where a plain `d` would detach again.
    try std.testing.expectEqual(utils.data.InputMode.normal, st.mode);
    try std.testing.expectEqual(@as(u8, @backingInt(utils.data.InputMode.normal)), shared.load(.monotonic));

    server_ch.close();
    while (server_ch.receive()) |msg| tbus.freeServerInstruction(std.testing.allocator, msg);
}

test "zeg server screen copy 模式起选后状态栏 v 提示为 Selecting" {
    const tbus = @import("thread_bus.zig");
    const ServerInstruction = tbus.ServerInstruction;
    const PtyInstruction = tbus.PtyInstruction;
    var screen_ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer screen_ch.deinit();
    var server_ch = tbus.Channel(ServerInstruction).init(std.testing.allocator);
    defer server_ch.deinit();
    var pty_ch = tbus.Channel(PtyInstruction).init(std.testing.allocator);
    defer pty_ch.deinit();
    var shared = std.atomic.Value(u8).init(@backingInt(utils.data.InputMode.normal));
    const senders = tbus.ThreadSenders{
        .to_server = tbus.SenderWithContext(ServerInstruction).init(&server_ch),
        .to_pty = tbus.SenderWithContext(PtyInstruction).init(&pty_ch),
        .shared_mode = &shared,
    };
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&screen_ch, senders), "test");
    defer st.deinit();
    try st.tab_manager.newTabWithPane(80, 24, "");
    const tab = st.tab_manager.activeTab().?;
    tab.resize(80, 24);
    const pane = tab.getActivePane().?;

    // Outside COPY mode there is no `v` state to report.
    try std.testing.expect(!st.copySelectionActive());

    // COPY mode without a selection: the hint stays `Select`.
    st.mode = .copy;
    try std.testing.expect(!st.copySelectionActive());

    // `v` / `Space` starts a selection → the hint becomes `Selecting`.
    pane.copyCursorInit();
    try st.handle(.{ .copy_mode_toggle_select = .{ .client_id = 0 } });
    try std.testing.expect(st.copySelectionActive());

    // Pressing it again clears the selection and the hint returns to `Select`.
    try st.handle(.{ .copy_mode_toggle_select = .{ .client_id = 0 } });
    try std.testing.expect(!st.copySelectionActive());

    // A selection left on the pane must not leak the highlighted hint into
    // other modes (the bar switches to their menu instead).
    try st.handle(.{ .copy_mode_toggle_select = .{ .client_id = 0 } });
    try std.testing.expect(st.copySelectionActive());
    st.mode = .scroll;
    try std.testing.expect(!st.copySelectionActive());

    pty_ch.close();
    while (pty_ch.receive()) |msg| switch (msg) {
        .write_to_pane_id => |w| if (w.free_after_use) std.testing.allocator.free(w.bytes),
        else => {},
    };
    server_ch.close();
    while (server_ch.receive()) |msg| tbus.freeServerInstruction(std.testing.allocator, msg);
}

test "zeg server screen yank 后模式已同步到 route 且粘贴跳到底部" {
    const tbus = @import("thread_bus.zig");
    const ServerInstruction = tbus.ServerInstruction;
    const PtyInstruction = tbus.PtyInstruction;
    var screen_ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer screen_ch.deinit();
    var server_ch = tbus.Channel(ServerInstruction).init(std.testing.allocator);
    defer server_ch.deinit();
    var pty_ch = tbus.Channel(PtyInstruction).init(std.testing.allocator);
    defer pty_ch.deinit();
    var shared = std.atomic.Value(u8).init(@backingInt(utils.data.InputMode.normal));
    const senders = tbus.ThreadSenders{
        .to_server = tbus.SenderWithContext(ServerInstruction).init(&server_ch),
        .to_pty = tbus.SenderWithContext(PtyInstruction).init(&pty_ch),
        .shared_mode = &shared,
    };
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&screen_ch, senders), "test");
    defer st.deinit();
    try st.tab_manager.newTabWithPane(80, 24, "");
    const tab = st.tab_manager.activeTab().?;
    tab.resize(80, 24);
    const pane = tab.getActivePane().?;
    var i: usize = 0;
    while (i < 60) : (i += 1) pane.processBytes("line\r\n");

    // COPY mode, scrolled up: `y` leaves the view where it is but hands the
    // mode back to NORMAL — and that must reach the route thread, otherwise the
    // next Enter/Ctrl+v is still resolved as a COPY binding and gets swallowed.
    st.mode = .copy;
    shared.store(@backingInt(utils.data.InputMode.copy), .monotonic);
    pane.scrollUp(5);
    pane.copyCursorInit();
    try st.handle(.{ .copy_mode_yank = .{ .client_id = 0 } });
    try std.testing.expectEqual(utils.data.InputMode.normal, st.mode);
    try std.testing.expectEqual(@as(u8, @backingInt(utils.data.InputMode.normal)), shared.load(.monotonic));
    try std.testing.expect(pane.scroll_offset > 0);

    // Alt+v / Ctrl+v right after a yank jumps to the tail of the output (where
    // the cursor and the pasted text are).
    st.clipboard_buffer.clearRetainingCapacity();
    try st.clipboard_buffer.appendSlice(std.testing.allocator, "pasted");
    try st.handle(.{ .paste_clipboard = .{ .client_id = 0 } });
    try std.testing.expectEqual(@as(usize, 0), pane.scroll_offset);

    // `sendPasteToPane` hands the bytes to the PTY thread, which owns and frees
    // them; drain that channel so the test allocator sees the same transfer.
    pty_ch.close();
    while (pty_ch.receive()) |msg| switch (msg) {
        .write_to_pane_id => |w| if (w.free_after_use) std.testing.allocator.free(w.bytes),
        else => {},
    };

    server_ch.close();
    while (server_ch.receive()) |msg| tbus.freeServerInstruction(std.testing.allocator, msg);
}

test "zeg server screen mouse 运动事件按 tracking 过滤" {
    const a = std.testing.allocator;
    const move: MouseEventPayload = .{ .client_id = 0, .event_kind = "motion", .x = 3, .y = 3 };

    // Normal tracking (1000) does not want plain motion.
    try std.testing.expect(encodeMouseEvent(a, .normal, .sgr, move, 0, 0) == null);
    // Button-event tracking (1002) with no button held: also not wanted.
    try std.testing.expect(encodeMouseEvent(a, .button_event, .sgr, move, 0, 0) == null);
    // Any-event tracking (1003): motion is forwarded.
    const m = encodeMouseEvent(a, .any_event, .sgr, move, 0, 0).?;
    defer a.free(m);
    try std.testing.expectEqualStrings("\x1b[<35;1;1M", m);

    // Button-event tracking with the left button held -> drag motion (32).
    const drag: MouseEventPayload = .{ .client_id = 0, .event_kind = "motion", .x = 3, .y = 3, .left = true };
    const d = encodeMouseEvent(a, .button_event, .sgr, drag, 1, 1).?;
    defer a.free(d);
    try std.testing.expectEqualStrings("\x1b[<32;2;2M", d);
}

test "zeg server screen findPaneAtScreenPos 浮窗顶层优先且不遮挡时回落到 tiled" {
    const alloc = std.testing.allocator;
    var tab = try Tab.init(alloc, 1, 0, "hit");
    defer tab.deinit();

    // Two tiled panes side by side in an 80x22 content area.
    const t1 = try alloc.create(TerminalPane);
    t1.* = try TerminalPane.init(alloc, 1, 40, 22);
    try tab.newPane(t1, null);
    const t2 = try alloc.create(TerminalPane);
    t2.* = try TerminalPane.init(alloc, 2, 40, 22);
    try tab.newPane(t2, .right);
    tab.resize(80, 22);

    // Two overlapping floating panes: (5,5) drawn first, (6,6) drawn on top.
    try tab.newFloatingPane(40, 10, 5, 5, 100);
    try tab.newFloatingPane(40, 10, 6, 6, 101);

    // Inside both: the topmost (last drawn) floating pane wins.
    const both = findPaneAtScreenPos(&tab, 10, 10, 1).?;
    try std.testing.expectEqual(@as(u32, 101), both.rect.pane.id());

    // Inside only the first floating pane: it still wins over the tiled panes.
    const first_only = findPaneAtScreenPos(&tab, 5, 6, 1).?;
    try std.testing.expectEqual(@as(u32, 100), first_only.rect.pane.id());

    // Outside the floating rects: a tiled pane is returned, not a float.
    const tiled = findPaneAtScreenPos(&tab, 1, 1, 1).?;
    try std.testing.expect(tiled.rect.pane.id() == 1 or tiled.rect.pane.id() == 2);

    // Focusing the lower floating pane raises it above the other one.
    tab.setActivePane(100);
    const raised = findPaneAtScreenPos(&tab, 10, 10, 1).?;
    try std.testing.expectEqual(@as(u32, 100), raised.rect.pane.id());
    try std.testing.expectEqual(@as(u32, 100), tab.floating_grid.panes.items[1].pane.id);
    try std.testing.expectEqual(@as(?usize, 1), tab.floating_grid.focused_index);
}

test "zeg server screen appendFloatingContentRow 保留样式且不使用 0K" {
    const alloc = std.testing.allocator;
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);

    const plain = [_]TerminalCharacter{.{ .character = 'A', .styles = .{} }};
    try ScreenThread.appendFloatingContentRow(&buf, alloc, &plain, 0, 0, 4);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "A") != null);
    // Must not erase to end-of-line (that would wipe tiled borders to the right).
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "\x1b[0K") == null);
    // Padding keeps the floating pane opaque.
    try std.testing.expect(std.mem.endsWith(u8, buf.items, "   "));

    buf.clearRetainingCapacity();
    const reverse = [_]TerminalCharacter{.{
        .character = 'B',
        .styles = .{ .reverse = AnsiCode{ .on = {} } },
    }};
    try ScreenThread.appendFloatingContentRow(&buf, alloc, &reverse, 0, 0, 1);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "\x1b[7m") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "B") != null);
}

test "zeg server screen resolveExportPath 相对/绝对/~/回退目录" {
    const allocator = std.testing.allocator;

    const rel = try resolveExportPath(allocator, "/work/pane", "/launch", "/home/u", "out.txt");
    defer allocator.free(rel);
    try std.testing.expectEqualStrings("/work/pane/out.txt", rel);

    const abs = try resolveExportPath(allocator, "/work/pane", null, "/home/u", "/tmp/x.txt");
    defer allocator.free(abs);
    try std.testing.expectEqualStrings("/tmp/x.txt", abs);

    const home_rel = try resolveExportPath(allocator, "/work/pane", null, "/home/u", "~/Desktop/x.txt");
    defer allocator.free(home_rel);
    try std.testing.expectEqualStrings("/home/u/Desktop/x.txt", home_rel);

    // No pane cwd: the session launch directory is used first, then $HOME.
    const fallback = try resolveExportPath(allocator, null, "/launch", "/home/u", "notes.txt");
    defer allocator.free(fallback);
    try std.testing.expectEqualStrings("/launch/notes.txt", fallback);

    const by_home = try resolveExportPath(allocator, null, null, "/home/u", "notes.txt");
    defer allocator.free(by_home);
    try std.testing.expectEqualStrings("/home/u/notes.txt", by_home);

    try std.testing.expectError(error.EmptyFileName, resolveExportPath(allocator, "/p", null, "/h", "   "));
    try std.testing.expectError(error.NoBaseDir, resolveExportPath(allocator, null, null, null, "x"));
}

test "zeg server screen collectPaneText 包含内容并裁掉尾部空行" {
    const Grid = @import("panes/grid.zig").Grid;
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 20, 5);
    defer grid.deinit();
    grid.processString("hello\r\nworld\r\n");

    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try collectPaneText(allocator, &grid, &buf);
    try std.testing.expectEqualStrings("hello\nworld\n", buf.items);
}

test "zeg server screen 客户端下载提示写入状态栏" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&ch, .{}), "test");
    defer st.deinit();
    try st.tab_manager.newTabWithPane(80, 10, "");

    const text = try st.allocator.dupe(u8, " Download saved: /tmp/report.log ");
    try st.handle(.{ .show_status_hint = .{ .text = text, .duration_ms = 6000 } });
    try std.testing.expect(st.status_hint != null);
    try std.testing.expectEqualStrings(" Download saved: /tmp/report.log ", st.status_hint.?);
}

test "zeg server screen 导出当前 pane 内容到文件并显示提示" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&ch, .{}), "test");
    defer st.deinit();

    try st.tab_manager.newTabWithPane(80, 10, "");
    const pane = st.tab_manager.activeTab().?.getActivePane().?;
    pane.grid.setCwd("/tmp");
    pane.grid.processString("export-line-1\r\nexport-line-2\r\n");

    var name_buf: [96]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "zeg-export-test-{d}.txt", .{ScreenThread.monotonicMs()});

    st.mode = .rename_pane;
    st.export_pending = true;
    try st.rename_input.appendSlice(st.allocator, name);
    st.finishPaneExport();

    // The relative path resolved against the pane's cwd and the pane content
    // was written there.
    const path = try std.fmt.allocPrint(std.testing.allocator, "/tmp/{s}", .{name});
    defer std.testing.allocator.free(path);
    const z = try std.testing.allocator.dupeSentinel(u8, path, 0);
    defer std.testing.allocator.free(z);
    const fd = C.open(z, 0, @as(u32, 0)); // O_RDONLY
    try std.testing.expect(fd >= 0);
    var read_buf: [4096]u8 = undefined;
    const n = C.read(fd, &read_buf, read_buf.len);
    _ = C.close(fd);
    defer _ = C.unlink(z);
    try std.testing.expect(n > 0);
    const content = read_buf[0..@intCast(n)];
    try std.testing.expect(std.mem.indexOf(u8, content, "export-line-1") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "export-line-2") != null);

    // The prompt closed, the PANE menu stays active, and the status bar shows
    // the exported path.
    try std.testing.expect(!st.export_pending);
    try std.testing.expect(st.mode == .pane);
    try std.testing.expect(st.status_hint != null);
    try std.testing.expect(std.mem.indexOf(u8, st.status_hint.?, name) != null);
}

test "zeg server screen 文本输入框过滤控制字符与转义序列" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&ch, .{}), "test");
    defer st.deinit();
    try st.tab_manager.newTabWithPane(80, 10, "");

    // Rename pane: arrow key sequence, Tab and DEL must not leak into the name.
    st.mode = .rename_pane;
    try st.handle(.{ .pane_name_input = .{ .client_id = 1, .input = try std.testing.allocator.dupe(u8, "ab\x1b[Ac\td") } });
    try std.testing.expectEqualStrings("abcd", st.rename_input.items);

    // enter_search: same filtering for the search prompt.
    st.mode = .enter_search;
    st.search_buffer.clearRetainingCapacity();
    try st.handle(.{ .search_input = .{ .client_id = 1, .input = try std.testing.allocator.dupe(u8, "he\x1b[Dllo\t\x7f!") } });
    try std.testing.expectEqualStrings("hello!", st.search_buffer.items);
}

test "zeg server screen defaultExportFileName 以标题为基础并加 .txt" {
    const allocator = std.testing.allocator;

    const plain = try defaultExportFileName(allocator, "build logs", 3);
    defer allocator.free(plain);
    try std.testing.expectEqualStrings("build logs.txt", plain);

    // Path-hostile characters collapse into a single dash.
    const unsafe = try defaultExportFileName(allocator, "a/b:c?d", 3);
    defer allocator.free(unsafe);
    try std.testing.expectEqualStrings("a-b-c-d.txt", unsafe);

    // A title that already ends in .txt is not doubled.
    const already = try defaultExportFileName(allocator, "notes.txt", 3);
    defer allocator.free(already);
    try std.testing.expectEqualStrings("notes.txt", already);
    const upper = try defaultExportFileName(allocator, "NOTES.TXT", 3);
    defer allocator.free(upper);
    try std.testing.expectEqualStrings("NOTES.TXT", upper);

    // Empty title falls back to the pane id.
    const empty = try defaultExportFileName(allocator, "   ", 7);
    defer allocator.free(empty);
    try std.testing.expectEqualStrings("pane-7.txt", empty);
}

test "zeg server screen start_pane_export 预填标题文件名" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&ch, .{}), "test");
    defer st.deinit();

    try st.tab_manager.newTabWithPane(80, 10, "");
    const pane = st.tab_manager.activeTab().?.getActivePane().?;
    pane.setTitle("build: logs");

    st.mode = .rename_pane;
    try st.handle(.{ .start_pane_export = .{ .client_id = 1 } });
    try std.testing.expect(st.export_pending);
    try std.testing.expectEqualStrings("build- logs.txt", st.rename_input.items);

    // Normal inline editing: typed characters are appended to the suggestion.
    try st.handle(.{ .pane_name_input = .{ .client_id = 1, .input = try std.testing.allocator.dupe(u8, "x") } });
    try std.testing.expectEqualStrings("build- logs.txtx", st.rename_input.items);

    // Backspace deletes the last character of the suggestion.
    st.mode = .rename_pane;
    try st.handle(.{ .start_pane_export = .{ .client_id = 1 } });
    try st.handle(.{ .rename_backspace = .{ .client_id = 1 } });
    try std.testing.expectEqualStrings("build- logs.tx", st.rename_input.items);
}

test "zeg server screen 导出包含滚动区历史" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&ch, .{}), "test");
    defer st.deinit();

    try st.tab_manager.newTabWithPane(80, 5, "");
    const pane = st.tab_manager.activeTab().?.getActivePane().?;
    pane.grid.setCwd("/tmp");

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(st.allocator);
    var i: usize = 1;
    while (i <= 30) : (i += 1) {
        try output.print(st.allocator, "line {d}\r\n", .{i});
    }
    pane.grid.processString(output.items);
    try std.testing.expect(pane.grid.lines_above.items.len > 0);

    var name_buf: [96]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "zeg-export-scroll-{d}.txt", .{ScreenThread.monotonicMs()});
    st.mode = .rename_pane;
    st.export_pending = true;
    try st.rename_input.appendSlice(st.allocator, name);
    st.finishPaneExport();

    const path = try std.fmt.allocPrint(std.testing.allocator, "/tmp/{s}", .{name});
    defer std.testing.allocator.free(path);
    const z = try std.testing.allocator.dupeSentinel(u8, path, 0);
    defer std.testing.allocator.free(z);
    const fd = C.open(z, 0, @as(u32, 0)); // O_RDONLY
    try std.testing.expect(fd >= 0);
    var read_buf: [8192]u8 = undefined;
    const n = C.read(fd, &read_buf, read_buf.len);
    _ = C.close(fd);
    defer _ = C.unlink(z);
    try std.testing.expect(n > 0);
    const content = read_buf[0..@intCast(n)];
    try std.testing.expect(std.mem.indexOf(u8, content, "line 1\r\n") != null or std.mem.indexOf(u8, content, "line 1\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "line 30") != null);
    // All 30 printed lines made it into the file (plus a trailing newline).
    try std.testing.expectEqual(@as(usize, 30), std.mem.count(u8, content, "\n") - @intFromBool(content.len == 0));
}

test "zeg server screen appendExportFileName 只保留安全文件名字符" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    appendExportFileName(
        &buf,
        std.testing.allocator,
        "a\\b]c:d*e?f\"g<h>i|j{k}l(m)n'o~p/q.txt\t\x1b[A",
    );
    try std.testing.expectEqualStrings("abcdefghijkl(m)nopq.txt", buf.items);
}

test "zeg server screen hasExportNameBody 拒绝纯标点名称" {
    try std.testing.expect(hasExportNameBody("abc"));
    try std.testing.expect(hasExportNameBody("中文"));
    try std.testing.expect(hasExportNameBody("a-"));
    try std.testing.expect(!hasExportNameBody("]"));
    try std.testing.expect(!hasExportNameBody("._-~/"));
    try std.testing.expect(!hasExportNameBody("    "));
}

test "zeg server screen 纯标点导出名取消且不写文件" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&ch, .{}), "test");
    defer st.deinit();
    try st.tab_manager.newTabWithPane(80, 10, "");
    const pane = st.tab_manager.activeTab().?.getActivePane().?;
    pane.grid.setCwd("/tmp");

    st.mode = .rename_pane;
    st.export_pending = true;
    try st.rename_input.appendSlice(st.allocator, "\\]\\");
    st.finishPaneExport();

    try std.testing.expect(st.status_hint != null);
    try std.testing.expect(std.mem.indexOf(u8, st.status_hint.?, "needs a letter or digit") != null);
    try std.testing.expect(!st.export_pending);
    try std.testing.expect(st.mode == .pane);
}

test "zeg server screen Ctrl+Alt+f 新浮动窗格每次偏移 2 格" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&ch, .{}), "test");
    defer st.deinit();
    try st.tab_manager.newTabWithPane(80, 24, "");
    const tab = st.tab_manager.activeTab().?;

    try st.handle(.{ .new_floating_pane = .{ .client_id = 1 } });
    try std.testing.expectEqual(@as(usize, 1), tab.floating_grid.panes.items.len);
    const first = tab.floating_grid.panes.items[0];

    try st.handle(.{ .new_floating_pane = .{ .client_id = 1 } });
    try st.handle(.{ .new_floating_pane = .{ .client_id = 1 } });
    try std.testing.expectEqual(@as(usize, 3), tab.floating_grid.panes.items.len);

    // Second pane is 2 cells down/right of the first, third another 2.
    try std.testing.expectEqual(first.x + 2, tab.floating_grid.panes.items[1].x);
    try std.testing.expectEqual(first.y + 2, tab.floating_grid.panes.items[1].y);
    try std.testing.expectEqual(first.x + 4, tab.floating_grid.panes.items[2].x);
    try std.testing.expectEqual(first.y + 4, tab.floating_grid.panes.items[2].y);
}

test "zeg server screen 相邻窗格进程退出后扩展的窗格收到 PTY resize" {
    const tbus = @import("thread_bus.zig");
    const ServerInstruction = tbus.ServerInstruction;
    const PtyInstruction = tbus.PtyInstruction;
    var screen_ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer screen_ch.deinit();
    var server_ch = tbus.Channel(ServerInstruction).init(std.testing.allocator);
    defer server_ch.deinit();
    var pty_ch = tbus.Channel(PtyInstruction).init(std.testing.allocator);
    defer pty_ch.deinit();
    var shared = std.atomic.Value(u8).init(@backingInt(utils.data.InputMode.normal));
    const senders = tbus.ThreadSenders{
        .to_server = tbus.SenderWithContext(ServerInstruction).init(&server_ch),
        .to_pty = tbus.SenderWithContext(PtyInstruction).init(&pty_ch),
        .shared_mode = &shared,
    };
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&screen_ch, senders), "pane-exit-resize");
    defer st.deinit();
    st.cols = 80;
    st.rows = 24;
    try st.tab_manager.newTabWithPane(80, 24 - CHROME_HEIGHT, "");
    const tab = st.tab_manager.activeTab().?;
    const first = tab.getActivePane().?.id;
    const second = st.tab_manager.allocatePaneId();
    const survivor = try std.testing.allocator.create(TerminalPane);
    survivor.* = try TerminalPane.init(std.testing.allocator, second, 40, 24 - CHROME_HEIGHT);
    try tab.newPane(survivor, .right);
    tab.resize(80, 24 - CHROME_HEIGHT);

    // The left pane's shell exits: the survivor expands to the full width.
    try st.handle(.{ .pane_exit = .{ .pane_id = first, .exit_status = 0 } });

    const frames = tab.tiled_grid.framesVisible();
    const want_cols: u16 = if (frames) 78 else 80;
    const want_rows: u16 = if (frames) 20 else 22;
    var found = false;
    pty_ch.close();
    while (pty_ch.receive()) |msg| switch (msg) {
        .resize_pane => |p| {
            if (p.pane_id == second and p.cols == want_cols and p.rows == want_rows) found = true;
        },
        else => {},
    };
    try std.testing.expect(found);
    const pane = tab.getPane(second).?;
    try std.testing.expectEqual(@as(usize, want_cols), pane.grid.cols);
    try std.testing.expectEqual(@as(usize, want_rows), pane.grid.rows);

    server_ch.close();
    while (server_ch.receive()) |msg| tbus.freeServerInstruction(std.testing.allocator, msg);
}

test "zeg server screen 浮动窗格进程退出后焦点留在其余浮动窗格" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&ch, .{}), "test");
    defer st.deinit();
    try st.tab_manager.newTabWithPane(80, 24, "");
    const tab = st.tab_manager.activeTab().?;
    const tiled_id = tab.tiled_grid.focused_pane_id orelse return error.TestUnexpectedResult;

    try st.handle(.{ .new_floating_pane = .{ .client_id = 1 } });
    try st.handle(.{ .new_floating_pane = .{ .client_id = 1 } });
    try st.handle(.{ .new_floating_pane = .{ .client_id = 1 } });
    const ids = [3]u32{
        tab.floating_grid.panes.items[0].pane.id,
        tab.floating_grid.panes.items[1].pane.id,
        tab.floating_grid.panes.items[2].pane.id,
    };
    try std.testing.expectEqual(@as(?u32, ids[2]), tab.active_pane_id);

    // Topmost float exits: focus goes to the next visible float, and the
    // remaining floats stay visible.
    try st.handle(.{ .pane_exit = .{ .pane_id = ids[2], .exit_status = 0 } });
    try std.testing.expectEqual(@as(?u32, ids[1]), tab.active_pane_id);
    try std.testing.expect(tab.areFloatingPanesVisible());

    try st.handle(.{ .pane_exit = .{ .pane_id = ids[1], .exit_status = 0 } });
    try std.testing.expectEqual(@as(?u32, ids[0]), tab.active_pane_id);

    // Last float is gone: only now fall back to the normal pane.
    try st.handle(.{ .pane_exit = .{ .pane_id = ids[0], .exit_status = 0 } });
    try std.testing.expectEqual(@as(?u32, tiled_id), tab.active_pane_id);
    try std.testing.expect(!tab.areFloatingPanesVisible());
}

test "zeg server screen Alt+a 平铺后焦点回到普通窗格会隐藏浮动窗格" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&ch, .{}), "test");
    defer st.deinit();
    try st.tab_manager.newTabWithPane(80, 24, "");
    const tab = st.tab_manager.activeTab().?;

    try st.handle(.{ .new_floating_pane = .{ .client_id = 1 } });
    try st.handle(.{ .new_floating_pane = .{ .client_id = 1 } });
    try std.testing.expectEqual(@as(usize, 2), tab.floating_grid.panes.items.len);
    const tiled_id = tab.tiled_grid.focused_pane_id orelse return error.TestUnexpectedResult;
    const original_x = tab.floating_grid.panes.items[0].x;

    // Alt+a: arrange the two floats 2x2 over the tab; they stay visible even
    // though a floating pane has focus. The fill order starts at top-right.
    try st.handle(.{ .toggle_floating_tile = .{ .client_id = 1 } });
    try std.testing.expect(tab.floating_tiled);
    try std.testing.expect(tab.areFloatingPanesVisible());
    try std.testing.expectEqual(@as(usize, 40), tab.floating_grid.panes.items[0].x);
    try std.testing.expectEqual(@as(usize, 0), tab.floating_grid.panes.items[0].y);

    // Focusing a normal pane ends the arrangement on the next render: the
    // floats are hidden again and their original geometry is back.
    tab.setActivePane(tiled_id);
    try st.renderToBus();
    try std.testing.expect(!tab.floating_tiled);
    try std.testing.expect(!tab.areFloatingPanesVisible());
    try std.testing.expectEqual(original_x, tab.floating_grid.panes.items[0].x);

    // The same happens for a keyboard focus move (Alt+h) while arranged.
    try st.handle(.{ .toggle_floating_tile = .{ .client_id = 1 } });
    tab.showFloatingPanes();
    try st.handle(.{ .toggle_floating_tile = .{ .client_id = 1 } });
    try std.testing.expect(tab.floating_tiled);
    try st.handle(.{ .move_focus_left = .{ .client_id = 1 } });
    try std.testing.expect(!tab.floating_tiled);
    try std.testing.expect(!tab.areFloatingPanesVisible());
}

test "zeg server screen 切换焦点时滚动与搜索模式回到普通模式" {
    const tbus = @import("thread_bus.zig");
    const ServerInstruction = tbus.ServerInstruction;
    var screen_ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer screen_ch.deinit();
    var server_ch = tbus.Channel(ServerInstruction).init(std.testing.allocator);
    defer server_ch.deinit();
    var shared = std.atomic.Value(u8).init(@backingInt(utils.data.InputMode.normal));
    const senders = tbus.ThreadSenders{
        .to_server = tbus.SenderWithContext(ServerInstruction).init(&server_ch),
        .shared_mode = &shared,
    };
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&screen_ch, senders), "focus-mode");
    defer st.deinit();
    st.cols = 80;
    st.rows = 24;
    try st.tab_manager.newTabWithPane(80, 24 - CHROME_HEIGHT, "");
    const tab = st.tab_manager.activeTab().?;
    const left_id = tab.active_pane_id.?;
    const right_id = st.tab_manager.allocatePaneId();
    const right = try std.testing.allocator.create(TerminalPane);
    right.* = try TerminalPane.init(std.testing.allocator, right_id, 40, 24 - CHROME_HEIGHT);
    try tab.newPane(right, .right);
    tab.resize(80, 24 - CHROME_HEIGHT);
    tab.tiled_grid.focused_pane_id = left_id;
    tab.active_pane_id = left_id;

    // PANE mode is a navigation menu: moving focus keeps it open.
    st.mode = .pane;
    shared.store(@backingInt(utils.data.InputMode.pane), .monotonic);
    try st.handle(.{ .move_focus_right = .{ .client_id = 1 } });
    try std.testing.expectEqual(@as(?u32, right_id), tab.active_pane_id);
    try std.testing.expectEqual(utils.data.InputMode.pane, st.mode);
    try std.testing.expectEqual(@backingInt(utils.data.InputMode.pane), shared.load(.monotonic));

    // SCROLL is bound to the pane losing focus: the ordinary neighbour must
    // receive NORMAL keys instead of having s/d/u swallowed as scroll/search.
    try st.handle(.{ .move_focus_left = .{ .client_id = 1 } });
    st.mode = .scroll;
    shared.store(@backingInt(utils.data.InputMode.scroll), .monotonic);
    try st.handle(.{ .move_focus_right = .{ .client_id = 1 } });
    try std.testing.expectEqual(@as(?u32, right_id), tab.active_pane_id);
    try std.testing.expectEqual(utils.data.InputMode.normal, st.mode);
    try std.testing.expectEqual(@backingInt(utils.data.InputMode.normal), shared.load(.monotonic));

    // SEARCH leaves its title/highlights/dirty buffer on the old pane only.
    try st.handle(.{ .move_focus_left = .{ .client_id = 1 } });
    const left_pane = tab.getPane(left_id).?;
    const original_title = try std.testing.allocator.dupe(u8, left_pane.title);
    defer std.testing.allocator.free(original_title);
    st.saved_pane_title = try std.testing.allocator.dupe(u8, left_pane.title);
    left_pane.search_state.active = true;
    left_pane.setTitle("search title");
    st.mode = .search;
    shared.store(@backingInt(utils.data.InputMode.search), .monotonic);
    try st.handle(.{ .move_focus_right = .{ .client_id = 1 } });
    try std.testing.expectEqual(@as(?u32, right_id), tab.active_pane_id);
    try std.testing.expectEqual(utils.data.InputMode.normal, st.mode);
    try std.testing.expect(st.saved_pane_title == null);
    try std.testing.expect(!left_pane.search_state.active);
    try std.testing.expectEqualStrings(original_title, left_pane.title);

    // Switching tabs from SCROLL also lands in NORMAL.
    try st.tab_manager.newTabWithPane(80, 24 - CHROME_HEIGHT, "second");
    st.mode = .scroll;
    shared.store(@backingInt(utils.data.InputMode.scroll), .monotonic);
    try st.handle(.{ .go_to_previous_tab = .{ .client_id = 1 } });
    try std.testing.expectEqual(utils.data.InputMode.normal, st.mode);
    try std.testing.expectEqual(@backingInt(utils.data.InputMode.normal), shared.load(.monotonic));

    server_ch.close();
    while (server_ch.receive()) |msg| tbus.freeServerInstruction(std.testing.allocator, msg);
}

test "zeg server screen 小窗口中新浮动窗格每次偏移 1 格" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&ch, .{}), "test");
    defer st.deinit();
    // A tight window: the 60%-default floating pane leaves less than 6 rows
    // of cascade room, so successive panes should step by 1 cell.
    st.cols = 60;
    st.rows = 12;
    try st.tab_manager.newTabWithPane(60, 10, "");
    const tab = st.tab_manager.activeTab().?;

    try st.handle(.{ .new_floating_pane = .{ .client_id = 1 } });
    try st.handle(.{ .new_floating_pane = .{ .client_id = 1 } });
    try std.testing.expectEqual(@as(usize, 2), tab.floating_grid.panes.items.len);
    try std.testing.expectEqual(tab.floating_grid.panes.items[0].x + 1, tab.floating_grid.panes.items[1].x);
    try std.testing.expectEqual(tab.floating_grid.panes.items[0].y + 1, tab.floating_grid.panes.items[1].y);
}

test "zeg server screen 浮动窗格达上限且全部隐藏时 Ctrl+Alt+f 重新显示它们" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&ch, .{}), "test");
    defer st.deinit();
    try st.tab_manager.newTabWithPane(80, 24, "");
    const tab = st.tab_manager.activeTab().?;

    var i: usize = 0;
    while (i < MAX_FLOATING_PANES_PER_TAB) : (i += 1) {
        try st.handle(.{ .new_floating_pane = .{ .client_id = 1 } });
    }
    try std.testing.expectEqual(@as(usize, MAX_FLOATING_PANES_PER_TAB), tab.floating_grid.panes.items.len);

    // Hide them all (Ctrl+F, or leaving PANE mode), then ask for one more:
    // the limit hint must reveal the existing panes, otherwise it refers to
    // something the user cannot see.
    tab.hideFloatingPanes();
    try std.testing.expect(!tab.areFloatingPanesVisible());

    try st.handle(.{ .new_floating_pane = .{ .client_id = 1 } });
    try std.testing.expectEqual(@as(usize, MAX_FLOATING_PANES_PER_TAB), tab.floating_grid.panes.items.len);
    try std.testing.expect(st.status_hint != null);
    try std.testing.expect(std.mem.indexOf(u8, st.status_hint.?, "limit reached") != null);
    try std.testing.expect(tab.areFloatingPanesVisible());
    for (tab.floating_grid.panes.items) |fp| try std.testing.expect(fp.visible);
}

test "zeg server screen web sticky modifiers 状态" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&ch, .{}), "test");
    defer st.deinit();
    try st.tab_manager.newTabWithPane(80, 24, "");

    // A native client alone never enables the web-only toggles.
    try st.handle(.{ .add_client = .{ .client_id = 1, .is_web_client = false, .tab_position = null } });
    try std.testing.expect(!st.hasWebClient());

    try st.handle(.{ .add_client = .{ .client_id = 2, .is_web_client = true, .tab_position = null } });
    try std.testing.expect(st.hasWebClient());

    try st.handle(.{ .set_web_sticky_modifiers = .{ .client_id = 2, .ctrl = true, .alt = false } });
    try std.testing.expect(st.web_sticky_ctrl);
    try std.testing.expect(!st.web_sticky_alt);
    try std.testing.expect(!st.web_sticky_shift);

    try st.handle(.{ .set_web_sticky_modifiers = .{ .client_id = 2, .ctrl = false, .alt = true } });
    try std.testing.expect(!st.web_sticky_ctrl);
    try std.testing.expect(st.web_sticky_alt);

    try st.handle(.{ .set_web_sticky_modifiers = .{ .client_id = 2, .ctrl = false, .alt = false, .shift = true } });
    try std.testing.expect(!st.web_sticky_ctrl);
    try std.testing.expect(!st.web_sticky_alt);
    try std.testing.expect(st.web_sticky_shift);
}

test "zeg server screen new_stacked_pane target_role 指定 editor" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&ch, .{}), "test");
    defer st.deinit();
    try st.tab_manager.newTabWithPane(80, 24, "");
    const tab = st.tab_manager.activeTab().?;
    const editor_id = tab.getActivePane().?.id;
    tab.setRole("editor", editor_id);

    const role = try std.testing.allocator.dupe(u8, "editor");
    try st.handle(.{ .new_stacked_pane = .{
        .pane_id = .{ .terminal = 0 },
        .tab_id = 0,
        .target_role = role,
    } });

    try std.testing.expectEqual(@as(usize, 2), tab.totalPaneCount());
    try std.testing.expectEqual(@as(?u32, editor_id), tab.paneIdForRole("editor"));
    const node = tab.tiled_grid.root.?.findById(editor_id).?;
    try std.testing.expectEqual(@as(usize, 1), node.stack.?.items.len);
    try std.testing.expectEqual(editor_id, node.stack.?.items[0].id());
}

test "zeg server screen new_stacked_pane 无 editor role 时堆叠到右侧相邻 pane" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&ch, .{}), "adj-right");
    defer st.deinit();
    st.cols = 80;
    st.rows = 24;
    try st.tab_manager.newTabWithPane(80, 24 - CHROME_HEIGHT, "");
    const tab = st.tab_manager.activeTab().?;
    const left_id = tab.getActivePane().?.id;
    const right_id = st.tab_manager.allocatePaneId();
    const right = try std.testing.allocator.create(TerminalPane);
    right.* = try TerminalPane.init(std.testing.allocator, right_id, 40, 24 - CHROME_HEIGHT);
    try tab.newPane(right, .right);
    tab.resize(80, 24 - CHROME_HEIGHT);
    tab.setActivePane(left_id);

    const role = try std.testing.allocator.dupe(u8, "editor");
    try st.handle(.{ .new_stacked_pane = .{
        .pane_id = .{ .terminal = 0 },
        .tab_id = 0,
        .target_role = role,
        .source_pane_id = left_id,
    } });

    // The editor stacks onto the right neighbour, not onto the explorer.
    try std.testing.expectEqual(@as(usize, 3), tab.totalPaneCount());
    const right_node = tab.tiled_grid.root.?.findById(right_id).?;
    try std.testing.expect(right_node.stack != null);
    try std.testing.expectEqual(@as(usize, 1), right_node.stack.?.items.len);
    const left_node = tab.tiled_grid.root.?.findById(left_id).?;
    try std.testing.expect(left_node.stack == null);
}

test "zeg server screen new_stacked_pane 无相邻 pane 时在右侧创建" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&ch, .{}), "split-right");
    defer st.deinit();
    st.cols = 80;
    st.rows = 24;
    try st.tab_manager.newTabWithPane(80, 24 - CHROME_HEIGHT, "");
    const tab = st.tab_manager.activeTab().?;
    const source_id = tab.getActivePane().?.id;

    const role = try std.testing.allocator.dupe(u8, "editor");
    try st.handle(.{ .new_stacked_pane = .{
        .pane_id = .{ .terminal = 0 },
        .tab_id = 0,
        .target_role = role,
        .source_pane_id = source_id,
    } });

    try std.testing.expectEqual(@as(usize, 2), tab.totalPaneCount());
    var rects: [MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
    const count = tab.tiled_grid.collectPaneRects(&rects);
    try std.testing.expectEqual(@as(usize, 2), count);
    const source_rect = if (rects[0].pane.id() == source_id) rects[0] else rects[1];
    const new_rect = if (rects[0].pane.id() == source_id) rects[1] else rects[0];
    // Side by side on the right, never above/below.
    try std.testing.expectEqual(source_rect.x + source_rect.cols, new_rect.x);
    try std.testing.expectEqual(source_rect.y, new_rect.y);
    try std.testing.expectEqual(source_rect.rows, new_rect.rows);
    try std.testing.expect(tab.tiled_grid.root.?.findById(new_rect.pane.id()).?.stack == null);
}

test "zeg server screen new_stacked_pane 无右侧 pane 时堆叠到左侧" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&ch, .{}), "adj-left");
    defer st.deinit();
    st.cols = 80;
    st.rows = 24;
    try st.tab_manager.newTabWithPane(80, 24 - CHROME_HEIGHT, "");
    const tab = st.tab_manager.activeTab().?;
    const left_id = tab.getActivePane().?.id;
    const right_id = st.tab_manager.allocatePaneId();
    const right = try std.testing.allocator.create(TerminalPane);
    right.* = try TerminalPane.init(std.testing.allocator, right_id, 40, 24 - CHROME_HEIGHT);
    try tab.newPane(right, .right);
    tab.resize(80, 24 - CHROME_HEIGHT);

    const role = try std.testing.allocator.dupe(u8, "editor");
    try st.handle(.{ .new_stacked_pane = .{
        .pane_id = .{ .terminal = 0 },
        .tab_id = 0,
        .target_role = role,
        .source_pane_id = right_id,
    } });

    try std.testing.expectEqual(@as(usize, 3), tab.totalPaneCount());
    const left_node = tab.tiled_grid.root.?.findById(left_id).?;
    try std.testing.expect(left_node.stack != null);
    try std.testing.expectEqual(@as(usize, 1), left_node.stack.?.items.len);
    const right_node = tab.tiled_grid.root.?.findById(right_id).?;
    try std.testing.expect(right_node.stack == null);
}

test "zeg server screen new_stacked_pane 已打开文件时聚焦现有 pane" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&ch, .{}), "already-open");
    defer st.deinit();
    st.cols = 80;
    st.rows = 24;
    try st.tab_manager.newTabWithPane(80, 24 - CHROME_HEIGHT, "");
    const tab = st.tab_manager.activeTab().?;
    const editor_id = tab.getActivePane().?.id;
    tab.getActivePane().?.setOpenedFile("/tmp/already-open.txt");
    const other = try std.testing.allocator.create(TerminalPane);
    other.* = try TerminalPane.init(std.testing.allocator, 2, 40, 24 - CHROME_HEIGHT);
    try tab.newPane(other, .right);
    tab.resize(80, 24 - CHROME_HEIGHT);
    tab.setActivePane(2);

    const path = try std.testing.allocator.dupe(u8, "/tmp/already-open.txt");
    try st.handle(.{ .new_stacked_pane = .{
        .pane_id = .{ .terminal = 0 },
        .tab_id = 0,
        .source_pane_id = 2,
        .open_path = path,
    } });

    // No second editor is spawned; the existing pane is focused again.
    try std.testing.expectEqual(@as(usize, 2), tab.totalPaneCount());
    try std.testing.expectEqual(@as(?u32, editor_id), tab.active_pane_id);
}

test "zeg server screen 堆叠标题栏 tab 模式收集点击区间" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&ch, .{}), "test");
    defer st.deinit();
    try st.tab_manager.newTabWithPane(80, 24, "");
    const tab = st.tab_manager.activeTab().?;

    for ([_]u32{ 2, 3 }) |id| {
        const p = try std.testing.allocator.create(TerminalPane);
        p.* = try TerminalPane.init(std.testing.allocator, id, 80, 20);
        try tab.newStackedPane(p);
    }
    try std.testing.expectEqual(@as(usize, 3), tab.tiled_grid.getStackInfo(3).?.total);

    // Every pane of the stack gets a clickable tab span.
    try st.renderToBus();
    try std.testing.expectEqual(@as(usize, 3), st.stack_tabs.len);
    for (st.stack_tabs.spans[0..st.stack_tabs.len], 0..) |span, idx| {
        // Spans are tagged with the visible pane so clicks can be matched to
        // the stack they belong to.
        try std.testing.expectEqual(@as(u32, 3), span.visible_id);
        try std.testing.expectEqual(idx, span.index);
        try std.testing.expect(span.start < span.end);
    }
    // Clicking the first tab focuses the first-created pane. The tab's
    // active pane must follow so the host cursor is repositioned there.
    const first = st.stack_tabs.spans[0];
    const hit = st.stack_tabs.hit(3, first.start).?;
    try std.testing.expect(tab.focusStackIndex(3, hit.index));
    try std.testing.expectEqual(@as(u32, 1), tab.tiled_grid.focused_pane_id.?);
    try std.testing.expectEqual(@as(?u32, 1), tab.active_pane_id);

    // Even if a focus path only touched the grid (the old behaviour), the
    // next render repairs the active pane, so the cursor is not left on the
    // now-hidden stacked sibling.
    st.renderToBus() catch {};
    try std.testing.expect(tab.tiled_grid.focusStackIndex(1, 2));
    try std.testing.expectEqual(@as(u32, 3), tab.tiled_grid.focused_pane_id.?);
    try std.testing.expectEqual(@as(?u32, 1), tab.active_pane_id);
    st.renderToBus() catch {};
    try std.testing.expectEqual(@as(?u32, 3), tab.active_pane_id);
}

/// Last CUP (`CSI row;col H`) in a rendered frame: the host cursor position
/// written by `renderToBus` after pane content and chrome.
const CursorCup = struct { row: usize, col: usize };

fn lastCursorCup(bytes: []const u8) ?CursorCup {
    var result: ?CursorCup = null;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, bytes, i, "\x1b[")) |start| {
        var j = start + 2;
        var row: usize = 0;
        var rd: usize = 0;
        while (j < bytes.len and bytes[j] >= '0' and bytes[j] <= '9') : (j += 1) {
            row = row * 10 + (bytes[j] - '0');
            rd += 1;
        }
        if (rd > 0 and j < bytes.len and bytes[j] == ';') {
            j += 1;
            var col: usize = 0;
            var cd: usize = 0;
            while (j < bytes.len and bytes[j] >= '0' and bytes[j] <= '9') : (j += 1) {
                col = col * 10 + (bytes[j] - '0');
                cd += 1;
            }
            if (cd > 0 and j < bytes.len and bytes[j] == 'H') {
                result = .{ .row = row, .col = col };
            }
        }
        i = start + 2;
    }
    return result;
}

/// Render once and return the bytes the screen would send to clients.
fn renderOnceCapture(st: *ScreenThread, server_ch: anytype) ![]const u8 {
    try st.renderToBus();
    switch (server_ch.receive() orelse return error.TestUnexpectedResult) {
        .render_to_all_clients => |p| return p.content,
        else => return error.TestUnexpectedResult,
    }
}

test "zeg server screen 隐藏光标的窗格仍把宿主光标停在窗格光标处" {
    const tbus = @import("thread_bus.zig");
    const ServerInstruction = tbus.ServerInstruction;
    var screen_ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer screen_ch.deinit();
    var server_ch = tbus.Channel(ServerInstruction).init(std.testing.allocator);
    defer server_ch.deinit();
    const senders = tbus.ThreadSenders{
        .to_server = tbus.SenderWithContext(ServerInstruction).init(&server_ch),
    };
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&screen_ch, senders), "cursor-hidden");
    defer st.deinit();

    try st.tab_manager.newTabWithPane(80, 22, "");
    const tab = st.tab_manager.activeTab().?;
    const tp = tab.getPane(tab.active_pane_id.?).?;
    tp.processBytes("pi> ");

    // A full-screen app (pi, vim, nano) draws its own cursor and hides the
    // host one. The frame must still dock the host cursor on the pane's cell:
    // terminals anchor IME composition (and `CSI 6n` replies) to their cursor.
    // Leaving it at the end of the status bar — the bottom-right cell, in
    // wrap-pending state — made every IME preview character wrap and scroll
    // the whole window up a line, which cancelled the composition.
    const visible_cup = blk: {
        const content = try renderOnceCapture(&st, &server_ch);
        defer std.testing.allocator.free(content);
        break :blk lastCursorCup(content) orelse return error.TestUnexpectedResult;
    };
    tp.processBytes("\x1b[?25l");
    try std.testing.expect(tp.cursor_hidden);
    const content = try renderOnceCapture(&st, &server_ch);
    defer std.testing.allocator.free(content);
    const hidden_cup = lastCursorCup(content) orelse return error.TestUnexpectedResult;
    // Hiding the block must not move the host cursor elsewhere...
    try std.testing.expectEqual(visible_cup.row, hidden_cup.row);
    try std.testing.expectEqual(visible_cup.col, hidden_cup.col);
    // ...and the parked cell is inside the pane, never the status bar's row.
    try std.testing.expect(hidden_cup.row < st.rows);
    // The block itself stays hidden, so it never blinks over the app's own.
    try std.testing.expect(std.mem.endsWith(u8, content, "\x1b[?25l\x1b[?2026l"));
}

test "zeg server screen 堆叠焦点陈旧时光标跟随可见窗格" {
    const tbus = @import("thread_bus.zig");
    const ServerInstruction = tbus.ServerInstruction;
    var screen_ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer screen_ch.deinit();
    var server_ch = tbus.Channel(ServerInstruction).init(std.testing.allocator);
    defer server_ch.deinit();
    const senders = tbus.ThreadSenders{
        .to_server = tbus.SenderWithContext(ServerInstruction).init(&server_ch),
    };
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&screen_ch, senders), "cursor-stack");
    defer st.deinit();

    try st.tab_manager.newTabWithPane(80, 22, "");
    const tab = st.tab_manager.activeTab().?;
    const p2 = try std.testing.allocator.create(TerminalPane);
    p2.* = try TerminalPane.init(std.testing.allocator, 2, 40, 22);
    try tab.newPane(p2, .right);
    const p3 = try std.testing.allocator.create(TerminalPane);
    p3.* = try TerminalPane.init(std.testing.allocator, 3, 40, 22);
    try tab.newStackedPane(p3);
    tab.resize(80, 22);

    // Distinct cursor columns so a wrong pane is unmistakable.
    p2.grid.processString("h"); // cursor.x = 1 (hidden sibling)
    p3.grid.processString("visible"); // cursor.x = 7 (visible/focused)

    // (a) Active pane is visible but the grid focus is stale on the hidden
    // sibling. Fullscreen must target the visible pane, not the hidden one.
    tab.active_pane_id = 3;
    tab.tiled_grid.focused_pane_id = 2;
    tab.toggleFullscreen(80, 22);
    try std.testing.expectEqual(@as(usize, 3), tab.tiled_grid.focused_pane_id.?);
    try std.testing.expectEqual(@as(?u32, 3), tab.active_pane_id);
    try std.testing.expectEqual(@as(?u32, 3), tab.tiled_grid.fullscreen_pane_id);
    {
        const content = try renderOnceCapture(&st, &server_ch);
        defer std.testing.allocator.free(content);
        const cup = lastCursorCup(content) orelse return error.TestUnexpectedResult;
        // Fullscreen: content origin (0, 1), frame offset 1, CUP is 1-based.
        try std.testing.expectEqual(p3.grid.cursor.y + 3, cup.row);
        try std.testing.expectEqual(p3.grid.cursor.x + 2, cup.col);
    }

    // (b) Both ids stale and pointing at the hidden sibling: sync promotes it
    // instead of leaving the cursor on an invisible pane.
    tab.exitFullscreen();
    tab.active_pane_id = 2;
    tab.tiled_grid.focused_pane_id = 2;
    {
        const content = try renderOnceCapture(&st, &server_ch);
        defer std.testing.allocator.free(content);
        try std.testing.expectEqual(@as(?u32, 2), tab.active_pane_id);
        try std.testing.expectEqual(@as(u32, 2), tab.tiled_grid.focused_pane_id.?);
        try std.testing.expect(tab.tiled_grid.isVisiblePane(2));
        try std.testing.expect(!tab.tiled_grid.isVisiblePane(3));

        const rects = blk: {
            var buf: [MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
            const n = tab.tiled_grid.collectPaneRects(&buf);
            for (buf[0..n]) |r| if (r.pane.id() == 2) break :blk r;
            return error.TestUnexpectedResult;
        };
        const cup = lastCursorCup(content) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(rects.y + p2.grid.cursor.y + 3, cup.row);
        try std.testing.expectEqual(rects.x + p2.grid.cursor.x + 2, cup.col);
    }
}

test "zeg server screen 布局预设 quad 生成 2x2 并替换默认窗格" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&ch, .{}), "test");
    defer st.deinit();
    try st.tab_manager.newTabWithPane(80, 24, "");
    const tab = st.tab_manager.activeTab().?;

    // Runtime mode: the layout replaces the tree and spawns the panes.
    try st.applyLayoutToActiveTab(utils.layout_presets.quad_kdl, .runtime);

    // The default pane from newTabWithPane() is gone with the old tree.
    try std.testing.expect(tab.tiled_grid.getPane(1) == null);

    var rects: [MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
    const count = tab.tiled_grid.collectPaneRects(&rects);
    try std.testing.expectEqual(@as(usize, 4), count);
    // Geometry is computed when the tree is adopted (no client resize needed).
    for (rects[0..count]) |rect| try std.testing.expect(rect.cols > 0 and rect.rows > 0);
    // Two rows of two columns: [[top-left, top-right], [bottom-left, bottom-right]].
    try std.testing.expectEqual(rects[0].y, rects[1].y);
    try std.testing.expect(rects[0].x < rects[1].x);
    try std.testing.expectEqual(rects[2].y, rects[3].y);
    try std.testing.expect(rects[2].x < rects[3].x);
    try std.testing.expect(rects[2].y > rects[0].y);
    try std.testing.expectEqual(rects[0].x, rects[2].x);
    try std.testing.expectEqual(rects[0].cols, rects[2].cols);
}

test "zeg server screen 窗口略小但仍有空间时浮动窗格偏移 1 格" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&ch, .{}), "test");
    defer st.deinit();
    // 70x16: cascade room would allow 2 cells, but the window itself is below
    // the "normal size" threshold (80x18), so use the compact 1-cell step.
    st.cols = 70;
    st.rows = 16;
    try st.tab_manager.newTabWithPane(70, 14, "");
    const tab = st.tab_manager.activeTab().?;

    try st.handle(.{ .new_floating_pane = .{ .client_id = 1 } });
    try st.handle(.{ .new_floating_pane = .{ .client_id = 1 } });
    try std.testing.expectEqual(@as(usize, 2), tab.floating_grid.panes.items.len);
    try std.testing.expectEqual(tab.floating_grid.panes.items[0].x + 1, tab.floating_grid.panes.items[1].x);
    try std.testing.expectEqual(tab.floating_grid.panes.items[0].y + 1, tab.floating_grid.panes.items[1].y);
}

test "zeg server screen 拖动浮动窗格边框不越过状态栏" {
    const tbus = @import("thread_bus.zig");
    var ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer ch.deinit();
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&ch, .{}), "float-drag");
    defer st.deinit();

    st.cols = 80;
    st.rows = 24;
    try st.tab_manager.newTabWithPane(80, 24 - CHROME_HEIGHT, "");
    const tab = st.tab_manager.activeTab().?;
    try tab.newFloatingPane(20, 5, 5, 2, 99);
    const fp0 = &tab.floating_grid.panes.items[0];
    try std.testing.expectEqual(@as(usize, 2), fp0.y);

    // A press on the title bar (top frame row) starts a move drag.
    const info = PaneAtScreenPos{
        .rect = .{
            .pane = .{ .terminal = &fp0.pane },
            .x = fp0.x,
            .y = fp0.y,
            .cols = fp0.cols,
            .rows = fp0.rows,
        },
        .has_frame = true,
        .content_x = 0,
        .content_y = 0,
        .on_frame = true,
    };
    st.tryStartFloatingPaneDrag(tab, info, fp0.x + 10, fp0.y + 1);
    try std.testing.expect(st.floating_drag_state != null);
    try std.testing.expect(st.floating_drag_state.?.mode == .move);

    // Move drag: dragging far down stops with the frame's last row on the last
    // content row, one row above the status bar.
    const start_y = tab.floating_grid.panes.items[0].y + 1;
    try st.handleFloatingDragMotion(tab, .{ .client_id = 1, .event_kind = "motion", .x = 15, .y = 200 }, 15, 200);
    const fp = &tab.floating_grid.panes.items[tab.floating_grid.getIndexByPaneId(99).?];
    try std.testing.expectEqual(st.rows - CHROME_HEIGHT, fp.y + fp.rows);

    // Resize drag from the bottom edge obeys the same bound.
    st.floating_drag_state = .{ .pane_id = 99, .mode = .resize, .edge = .bottom, .start_x = 10, .start_y = start_y };
    try st.handleFloatingDragMotion(tab, .{ .client_id = 1, .event_kind = "motion", .x = 10, .y = 500 }, 10, 500);
    const fp2 = &tab.floating_grid.panes.items[tab.floating_grid.getIndexByPaneId(99).?];
    try std.testing.expect(fp2.y + fp2.rows <= st.rows - CHROME_HEIGHT);
}

test "zeg server screen link hit-test finds http link" {
    const alloc = std.testing.allocator;
    var pane = try TerminalPane.init(alloc, 7, 80, 24);
    defer pane.deinit();
    pane.processBytes("see https://example.com/x?y=1. bye");

    const info: PaneAtScreenPos = .{
        .rect = .{ .pane = .{ .terminal = &pane }, .x = 0, .y = 0, .cols = 80, .rows = 24, .borderless = true },
        .has_frame = false,
        .content_x = 8,
        .content_y = 0,
    };
    const hit = linkHitForPane(&pane, info) orelse return error.TestExpectedNonNull;
    const row = pane.grid.rowAtCombined(hit.line_start_row).?;
    const text = try link_detector.spanText(alloc, row.chars.items, hit.span);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("https://example.com/x?y=1", text);

    // Outside the link and on a frame border there is no hit.
    var outside = info;
    outside.content_x = 2;
    try std.testing.expect(linkHitForPane(&pane, outside) == null);
    var frame = info;
    frame.on_frame = true;
    try std.testing.expect(linkHitForPane(&pane, frame) == null);
}

test "zeg server screen link style underlines and hovers" {
    const alloc = std.testing.allocator;
    var pane = try TerminalPane.init(alloc, 3, 80, 24);
    defer pane.deinit();
    var cells: [64]TerminalCharacter = undefined;
    const text = "go https://a.io now";
    for (text, 0..) |c, i| cells[i] = .{ .character = c, .width = 1 };

    var spans: [link_detector.max_spans_per_row]link_detector.Span = undefined;
    const found = link_detector.scan(cells[0..text.len], &spans);
    try std.testing.expectEqual(@as(usize, 1), found.len);
    const hovered: LinkHit = .{ .pane_id = 3, .line_start_row = 4, .span = found[0] };

    const styled = (try linkStyledRow(alloc, &pane, 4, cells[0..text.len], hovered)) orelse return error.TestExpectedNonNull;
    defer alloc.free(styled);
    try std.testing.expect(styled[found[0].start].styles.underline != null);
    try std.testing.expect(styled[found[0].start].styles.reverse != null);
    try std.testing.expect(styled[0].styles.underline == null);

    const unhovered = (try linkStyledRow(alloc, &pane, 5, cells[0..text.len], hovered)) orelse return error.TestExpectedNonNull;
    defer alloc.free(unhovered);
    try std.testing.expect(unhovered[found[0].start].styles.underline != null);
    try std.testing.expect(unhovered[found[0].start].styles.reverse == null);
}

test "zeg server screen link spans soft-wrapped rows" {
    const alloc = std.testing.allocator;
    var pane = try TerminalPane.init(alloc, 9, 10, 6);
    defer pane.deinit();
    pane.processBytes("https://example.com/long");

    // The 24-char URL wraps over three rows; only the first starts a logical line.
    try std.testing.expect(pane.grid.viewport.items.len >= 3);
    try std.testing.expect(pane.grid.viewport.items[1].is_canonical == false);
    try std.testing.expect(pane.grid.viewport.items[2].is_canonical == false);

    const info: PaneAtScreenPos = .{
        .rect = .{ .pane = .{ .terminal = &pane }, .x = 0, .y = 0, .cols = 10, .rows = 6, .borderless = true },
        .has_frame = false,
        .content_x = 3,
        .content_y = 1,
    };
    const hit = linkHitForPane(&pane, info) orelse return error.TestExpectedNonNull;
    try std.testing.expectEqual(@as(usize, 0), hit.line_start_row);
    const text = try linkTextForHit(alloc, &pane, hit);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("https://example.com/long", text);

    // Clicking a later wrapped row resolves to the same full URL.
    var later = info;
    later.content_y = 2;
    later.content_x = 1;
    const hit2 = linkHitForPane(&pane, later) orelse return error.TestExpectedNonNull;
    try std.testing.expectEqual(hit.line_start_row, hit2.line_start_row);
    try std.testing.expectEqual(hit.span.start, hit2.span.start);
    try std.testing.expectEqual(hit.span.end, hit2.span.end);

    // Every row of the logical line is highlighted (and hovers) together.
    for (0..3) |row_idx| {
        const row = pane.grid.rowAtCombined(row_idx).?;
        const cells = row.chars.items[0..@min(row.chars.items.len, pane.grid.cols)];
        const styled = (try linkStyledRow(alloc, &pane, row_idx, cells, hit)) orelse return error.TestExpectedNonNull;
        defer alloc.free(styled);
        try std.testing.expect(styled.len > 0);
        for (styled) |ch| {
            try std.testing.expect(ch.styles.underline != null);
            try std.testing.expect(ch.styles.foreground != null);
            try std.testing.expect(ch.styles.reverse != null);
            try std.testing.expect(ch.styles.bold != null);
        }
    }

    // A hard newline still ends the link; the next canonical row is not joined.
    var plain = try TerminalPane.init(alloc, 10, 40, 4);
    defer plain.deinit();
    plain.processBytes("https://example.com/a\nmore");
    try std.testing.expect(plain.grid.viewport.items[1].is_canonical);
    var probe: PaneAtScreenPos = .{
        .rect = .{ .pane = .{ .terminal = &plain }, .x = 0, .y = 0, .cols = 40, .rows = 4, .borderless = true },
        .has_frame = false,
        .content_x = 1,
        .content_y = 1,
    };
    try std.testing.expect(linkHitForPane(&plain, probe) == null);
    probe.content_y = 0;
    probe.content_x = 9;
    const hit3 = linkHitForPane(&plain, probe) orelse return error.TestExpectedNonNull;
    const text3 = try linkTextForHit(alloc, &plain, hit3);
    defer alloc.free(text3);
    try std.testing.expectEqualStrings("https://example.com/a", text3);
}

test "zeg server screen web 客户端 resize 总是请求整屏重绘" {
    const tbus = @import("thread_bus.zig");
    const ServerInstruction = tbus.ServerInstruction;
    var screen_ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer screen_ch.deinit();
    var server_ch = tbus.Channel(ServerInstruction).init(std.testing.allocator);
    defer server_ch.deinit();
    const senders = tbus.ThreadSenders{
        .to_server = tbus.SenderWithContext(ServerInstruction).init(&server_ch),
    };
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&screen_ch, senders), "web-resize");
    defer st.deinit();
    try st.tab_manager.newTabWithPane(80, 24, "");

    // Every `.resize` renders exactly once; report whether that frame asked
    // the client for a clean full repaint. `receive` blocks, so exactly one
    // message is taken per resize.
    const Frames = struct {
        fn clearedByResize(ch: anytype) !bool {
            const msg = ch.receive() orelse return error.TestUnexpectedResult;
            return switch (msg) {
                .render_to_all_clients => |p| blk: {
                    defer std.testing.allocator.free(p.content);
                    break :blk std.mem.indexOf(u8, p.content, "\x1b[2J") != null;
                },
                else => error.TestUnexpectedResult,
            };
        }
    };

    // First web resize: the shared size follows the browser, and the client
    // gets a full repaint because its own buffer reflowed.
    try st.handle(.{ .add_client = .{ .client_id = 7, .is_web_client = true, .tab_position = null } });
    try st.handle(.{ .resize = .{ .client_id = 7, .cols = 82, .rows = 26 } });
    try std.testing.expectEqual(@as(usize, 82), st.cols);
    try std.testing.expect(try Frames.clearedByResize(&server_ch));

    // A smaller native client now pins the shared size. A later web resize
    // leaves it unchanged, yet the browser still reflowed its buffer: it must
    // still get the clean repaint, otherwise the status bar stays above the
    // tab bar and clicks no longer line up with the frame.
    try st.handle(.{ .add_client = .{ .client_id = 1, .is_web_client = false, .tab_position = null } });
    try st.handle(.{ .resize = .{ .client_id = 1, .cols = 78, .rows = 22 } });
    try std.testing.expectEqual(@as(usize, 78), st.cols);
    _ = try Frames.clearedByResize(&server_ch);
    try st.handle(.{ .resize = .{ .client_id = 7, .cols = 84, .rows = 28 } });
    try std.testing.expectEqual(@as(usize, 78), st.cols);
    try std.testing.expect(try Frames.clearedByResize(&server_ch));

    // Native clients keep the cheap repaint: their terminal does not reflow.
    try st.handle(.{ .resize = .{ .client_id = 1, .cols = 76, .rows = 21 } });
    try std.testing.expect(!try Frames.clearedByResize(&server_ch));
}

test "zeg server screen shellQuoteAlloc 单引号转义" {
    const q = try shellQuoteAlloc(std.testing.allocator, "a b'c");
    defer std.testing.allocator.free(q);
    try std.testing.expectEqualStrings("'a b'\\''c'", q);
}

test "zeg server screen explorerCommandAlloc 生成 file-tree 命令" {
    const cmd = explorerCommandAlloc(std.testing.allocator) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(cmd);
    try std.testing.expect(std.mem.endsWith(u8, cmd, " file-tree --root . --target-role editor"));
    try std.testing.expect(std.mem.indexOf(u8, cmd, "zeg") != null);
    // The executable is quoted, so the `sh -c` pane command survives spaces.
    try std.testing.expect(cmd.len > 0 and cmd[0] == '\'');
}

test "zeg server screen clipboardPlainText 复制时过滤 ANSI 样式" {
    const out = try ScreenThread.clipboardPlainText(
        std.testing.allocator,
        "\x1b[31mred\x1b[0m \x1b[48;5;236mBG\x1b[49m\n\x1b]8;;http://example.com\x1b\\link\x1b]8;;\x1b\\ \x1b[2Jend\t!",
    );
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("red BG\nlink end\t!", out);
}

test "zeg server screen resolveCopyCommand 显式配置优先，macOS 缺省 pbcopy" {
    // An explicit `copy_command` always wins and is never implicit.
    const explicit = ScreenThread.resolveCopyCommand("xclip -selection clipboard");
    try std.testing.expectEqualStrings("xclip -selection clipboard", explicit.command.?);
    try std.testing.expect(!explicit.implicit);

    // An empty value is treated like an unset one (`zeg options copy_command ""`).
    const cleared = ScreenThread.resolveCopyCommand("");
    const unset = ScreenThread.resolveCopyCommand(null);
    try std.testing.expectEqual(cleared.implicit, unset.implicit);
    if (@import("builtin").os.tag == .macos) {
        try std.testing.expectEqualStrings("pbcopy", unset.command.?);
        try std.testing.expect(unset.implicit);
        try std.testing.expectEqualStrings("pbcopy", cleared.command.?);
    } else {
        try std.testing.expect(unset.command == null);
        try std.testing.expect(cleared.command == null);
    }
}

test "zeg server screen 全屏时按全屏尺寸通知 PTY" {
    const tbus = @import("thread_bus.zig");
    const ServerInstruction = tbus.ServerInstruction;
    const PtyInstruction = tbus.PtyInstruction;
    var screen_ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer screen_ch.deinit();
    var server_ch = tbus.Channel(ServerInstruction).init(std.testing.allocator);
    defer server_ch.deinit();
    var pty_ch = tbus.Channel(PtyInstruction).init(std.testing.allocator);
    defer pty_ch.deinit();
    var shared = std.atomic.Value(u8).init(@backingInt(utils.data.InputMode.normal));
    const senders = tbus.ThreadSenders{
        .to_server = tbus.SenderWithContext(ServerInstruction).init(&server_ch),
        .to_pty = tbus.SenderWithContext(PtyInstruction).init(&pty_ch),
        .shared_mode = &shared,
    };
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&screen_ch, senders), "fullscreen-pty");
    defer st.deinit();
    st.cols = 80;
    st.rows = 24;
    try st.tab_manager.newTabWithPane(80, 22, "");
    const tab = st.tab_manager.activeTab().?;
    const first = tab.active_pane_id.?;
    const second = try std.testing.allocator.create(TerminalPane);
    second.* = try TerminalPane.init(std.testing.allocator, 2, 80, 22);
    try tab.newPane(second, .right);
    tab.resize(80, 22);
    tab.tiled_grid.focused_pane_id = first;
    tab.active_pane_id = first;

    try st.handle(.{ .toggle_focus_fullscreen = .{ .client_id = 0 } });

    const frames = tab.tiled_grid.framesVisible();
    const want_cols: u16 = if (frames) 78 else 80;
    const want_rows: u16 = if (frames) 20 else 22;
    // The pane's grid must match the PTY: resizing only the PTY makes the
    // file-tree write full-width rows into a narrow grid, wrapping the bottom
    // hint line into several rows.
    const fullscreen_pane = tab.getPane(first).?;
    try std.testing.expectEqual(@as(usize, want_cols), fullscreen_pane.grid.cols);
    try std.testing.expectEqual(@as(usize, want_rows), fullscreen_pane.grid.rows);

    var found = false;
    pty_ch.close();
    while (pty_ch.receive()) |msg| switch (msg) {
        .resize_pane => |p| {
            if (p.pane_id == first) {
                found = true;
                try std.testing.expectEqual(want_cols, p.cols);
                try std.testing.expectEqual(want_rows, p.rows);
            }
        },
        else => {},
    };
    try std.testing.expect(found);

    server_ch.close();
    while (server_ch.receive()) |msg| tbus.freeServerInstruction(std.testing.allocator, msg);
}

test "zeg server screen 二级菜单标题 800ms 内快速闪烁两次" {
    const start: i64 = 1000;
    const until: i64 = start + MENU_FLASH_DURATION_MS;
    // ON 0..200, OFF 200..400, ON 400..600, OFF 600..800.
    try std.testing.expect(menuFlashOn(start, until, start));
    try std.testing.expect(menuFlashOn(start, until, start + 199));
    try std.testing.expect(!menuFlashOn(start, until, start + 200));
    try std.testing.expect(!menuFlashOn(start, until, start + 399));
    try std.testing.expect(menuFlashOn(start, until, start + 400));
    try std.testing.expect(menuFlashOn(start, until, start + 599));
    try std.testing.expect(!menuFlashOn(start, until, start + 600));
    try std.testing.expect(!menuFlashOn(start, until, until));

    try std.testing.expectEqual(start + 200, menuFlashNextDeadline(start, until, start));
    try std.testing.expectEqual(start + 400, menuFlashNextDeadline(start, until, start + 200));
    try std.testing.expectEqual(start + 600, menuFlashNextDeadline(start, until, start + 400));
    try std.testing.expectEqual(until, menuFlashNextDeadline(start, until, start + 600));
    try std.testing.expectEqual(@as(i64, 0), menuFlashNextDeadline(start, until, until));
}

test "zeg server screen 客户端上报的终端尺寸被限幅" {
    try std.testing.expectEqual(@as(usize, 1), clampTerminalDim(0, MAX_TERMINAL_COLS));
    try std.testing.expectEqual(@as(usize, 80), clampTerminalDim(80, MAX_TERMINAL_COLS));
    try std.testing.expectEqual(MAX_TERMINAL_COLS, clampTerminalDim(1 << 20, MAX_TERMINAL_COLS));
    try std.testing.expectEqual(@as(usize, 1), clampTerminalDim(0, MAX_TERMINAL_ROWS));
    try std.testing.expectEqual(MAX_TERMINAL_ROWS, clampTerminalDim(1 << 20, MAX_TERMINAL_ROWS));
}

test "zeg server screen 窗格滚动时不重画未变化的装饰栏" {
    const tbus = @import("thread_bus.zig");
    const ServerInstruction = tbus.ServerInstruction;
    var screen_ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer screen_ch.deinit();
    var server_ch = tbus.Channel(ServerInstruction).init(std.testing.allocator);
    defer server_ch.deinit();
    const senders = tbus.ThreadSenders{
        .to_server = tbus.SenderWithContext(ServerInstruction).init(&server_ch),
    };
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&screen_ch, senders), "chrome-cache");
    defer st.deinit();

    // Default screen 80x24 with a 22-row content area: the chrome rows are 1
    // (tab bar) and 24 (status bar).
    try st.tab_manager.newTabWithPane(80, 22, "");
    const tab = st.tab_manager.activeTab().?;
    const tp = tab.getPane(tab.active_pane_id.?).?;
    tp.processBytes("pi> ");

    // Frames render once per input event, so drop anything still queued from
    // the setup: `renderFresh` renders and returns *that* frame.
    const bar_row = "\x1b[24;1H";

    {
        const content = try renderFresh(&st, &server_ch);
        defer std.testing.allocator.free(content);
        try std.testing.expect(std.mem.indexOf(u8, content, "\x1b[1;1H") != null);
        try std.testing.expect(std.mem.indexOf(u8, content, bar_row) != null);
    }

    // A streaming app (pi's thinking output) changes the pane and nothing
    // else. Repainting the chrome rows would clear and redraw the status bar
    // on every frame — the flicker seen on terminals without DECSET 2026.
    for (0..3) |_| {
        tp.processBytes("thinking about the next step\r\n");
        const content = try renderFresh(&st, &server_ch);
        defer std.testing.allocator.free(content);
        try std.testing.expect(std.mem.indexOf(u8, content, bar_row) == null);
        try std.testing.expect(std.mem.indexOf(u8, content, "\x1b[1;1H") == null);
        // The pane itself is still repainted, in one synchronized block, with
        // the host cursor docked on the pane.
        try std.testing.expect(std.mem.indexOf(u8, content, "thinking about") != null);
        try std.testing.expect(std.mem.startsWith(u8, content, "\x1b[?25l\x1b[?2026h"));
        try std.testing.expect(std.mem.endsWith(u8, content, "\x1b[?2026l"));
    }

    // A real status-bar change (here: the input mode) repaints that row.
    st.mode = .pane;
    {
        const content = try renderFresh(&st, &server_ch);
        defer std.testing.allocator.free(content);
        try std.testing.expect(std.mem.indexOf(u8, content, bar_row) != null);
    }
    // ...and then goes back to being left alone, while the tab bar stays
    // untouched throughout.
    {
        const content = try renderFresh(&st, &server_ch);
        defer std.testing.allocator.free(content);
        try std.testing.expect(std.mem.indexOf(u8, content, bar_row) == null);
        try std.testing.expect(std.mem.indexOf(u8, content, "\x1b[1;1H") == null);
    }

    // A resize changes the bar layout: never serve it from the cache.
    st.rows = 26;
    st.cols = 100;
    {
        const content = try renderFresh(&st, &server_ch);
        defer std.testing.allocator.free(content);
        try std.testing.expect(std.mem.indexOf(u8, content, "\x1b[26;1H") != null);
        try std.testing.expect(std.mem.indexOf(u8, content, "\x1b[1;1H") != null);
    }

    // A client joining has a blank terminal of its own, so the cached chrome is
    // dropped even when the shared size does not change.
    _ = st.getOrCreateClient(7);
    {
        const content = try renderFresh(&st, &server_ch);
        defer std.testing.allocator.free(content);
        try std.testing.expect(std.mem.indexOf(u8, content, "\x1b[26;1H") != null);
    }
}

/// Render one frame and return it, discarding frames that the setup queued
/// earlier (a capture would otherwise return the oldest one and read stale
/// chrome state).
fn renderFresh(st: *ScreenThread, server_ch: anytype) ![]const u8 {
    const tbus = @import("thread_bus.zig");
    try st.renderToBus();
    // Sentinels separate "frames still queued" from the frame just rendered.
    try server_ch.send(.{ .broadcast_mouse_mode = true });
    var last: ?[]const u8 = null;
    while (server_ch.receive()) |msg| {
        if (msg == .broadcast_mouse_mode) break;
        switch (msg) {
            .render_to_all_clients => |p| {
                if (last) |prev| std.testing.allocator.free(prev);
                last = p.content;
            },
            else => tbus.freeServerInstruction(std.testing.allocator, msg),
        }
    }
    return last orelse error.TestUnexpectedResult;
}

test "zeg server screen 广播帧携带渲染尺寸" {
    // The client needs the geometry the frame was laid out for: a frame that is
    // bigger than the host terminal must be dropped instead of painted (it
    // would wrap the pane's bottom border and the status bar onto the row
    // below, see `ClientSession.shouldDropFrame`).
    const tbus = @import("thread_bus.zig");
    const ServerInstruction = tbus.ServerInstruction;
    var screen_ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer screen_ch.deinit();
    var server_ch = tbus.Channel(ServerInstruction).init(std.testing.allocator);
    defer server_ch.deinit();
    const senders = tbus.ThreadSenders{
        .to_server = tbus.SenderWithContext(ServerInstruction).init(&server_ch),
    };
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&screen_ch, senders), "frame-geometry");
    defer st.deinit();

    try st.tab_manager.newTabWithPane(80, 22, "");
    const tab = st.tab_manager.activeTab().?;
    tab.getPane(tab.active_pane_id.?).?.processBytes("pi> thinking\r\n");

    try st.renderToBus();
    try server_ch.send(.{ .broadcast_mouse_mode = true });

    var cols: usize = 0;
    var rows: usize = 0;
    var frames: usize = 0;
    while (server_ch.receive()) |msg| {
        if (msg == .broadcast_mouse_mode) break;
        switch (msg) {
            .render_to_all_clients => |p| {
                defer std.testing.allocator.free(p.content);
                cols = p.cols;
                rows = p.rows;
                frames += 1;
            },
            else => tbus.freeServerInstruction(std.testing.allocator, msg),
        }
    }
    try std.testing.expectEqual(@as(usize, 1), frames);
    try std.testing.expectEqual(@as(usize, 80), cols);
    try std.testing.expectEqual(@as(usize, 24), rows);
}

test "zeg server screen 分屏时左窗格不擦到行尾" {
    const tbus = @import("thread_bus.zig");
    const ServerInstruction = tbus.ServerInstruction;
    var screen_ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer screen_ch.deinit();
    var server_ch = tbus.Channel(ServerInstruction).init(std.testing.allocator);
    defer server_ch.deinit();
    const senders = tbus.ThreadSenders{
        .to_server = tbus.SenderWithContext(ServerInstruction).init(&server_ch),
    };
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&screen_ch, senders), "no-eol-erase");
    defer st.deinit();
    st.cols = 80;
    st.rows = 24;
    try st.tab_manager.newTabWithPane(80, 24 - CHROME_HEIGHT, "");
    const tab = st.tab_manager.activeTab().?;
    const left_id = tab.getActivePane().?.id;
    const right_id = st.tab_manager.allocatePaneId();
    const right = try std.testing.allocator.create(TerminalPane);
    right.* = try TerminalPane.init(std.testing.allocator, right_id, 40, 24 - CHROME_HEIGHT);
    try tab.newPane(right, .right);
    tab.resize(80, 24 - CHROME_HEIGHT);
    // Both panes hold text, so every content row is serialized.
    tab.getPane(left_id).?.processBytes("left pane streaming output\r\n");
    tab.getPane(right_id).?.processBytes("right pane streaming output\r\n");

    const frame = try renderFresh(&st, &server_ch);
    defer std.testing.allocator.free(frame);

    // Erase-in-line may only start at the terminal's last column: that is the
    // rightmost pane, whose content (and own right border) ends at the screen
    // edge. Anywhere else it would wipe this pane's right border plus the whole
    // neighbouring pane row, which is then repainted in the same frame — the
    // flicker seen on terminals that do not buffer a frame (no DECSET 2026)
    // while a full-screen app streams.
    var inside_erase: usize = 0;
    var edge_erase: usize = 0;
    var row: usize = 0;
    var col: usize = 0;
    var i: usize = 0;
    while (i < frame.len) {
        if (frame[i] == 0x1b and i + 1 < frame.len and frame[i + 1] == '[') {
            var j = i + 2;
            while (j < frame.len and (frame[j] >= '0' and frame[j] <= '9' or frame[j] == ';' or frame[j] == '?')) : (j += 1) {}
            if (j >= frame.len) break;
            const final = frame[j];
            const body = frame[i + 2 .. j];
            if (final == 'H' or final == 'f' or final == 'G') {
                var nums = std.mem.splitScalar(u8, body, ';');
                const first = std.fmt.parseInt(usize, nums.first(), 10) catch 1;
                const second = if (nums.next()) |s| std.fmt.parseInt(usize, s, 10) catch 1 else 1;
                if (final == 'G') {
                    col = (if (first == 0) 1 else first) - 1;
                } else {
                    row = (if (first == 0) 1 else first) - 1;
                    col = (if (second == 0) 1 else second) - 1;
                }
            } else if (final == 'K') {
                // The two chrome rows (tab bar, status bar) own the full terminal
                // width and clear it before repainting; only the pane rows have to
                // stay inside their own columns.
                const is_chrome_row = row == 0 or row == st.rows - 1;
                if (col + 1 >= st.cols) {
                    edge_erase += 1;
                } else if (!is_chrome_row) {
                    inside_erase += 1;
                }
                col = st.cols - 1;
            }
            i = j + 1;
            continue;
        }
        if (frame[i] == '\r') {
            col = 0;
        } else if (frame[i] == '\n') {
            row = @min(row + 1, st.rows - 1);
        } else if (frame[i] >= 0x20 and frame[i] != 0x7f) {
            // Printable byte (UTF-8 continuation bytes count as part of the
            // preceding character and do not move the cursor).
            if (frame[i] & 0xC0 != 0x80 and col + 1 < st.cols) col += 1;
        }
        i += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), inside_erase);
    // Only the chrome rows still clear their whole line (they own it).
    try std.testing.expect(edge_erase > 0);
}

test "zeg server screen 帧内隐藏宿主光标避免慢链路拖动" {
    const tbus = @import("thread_bus.zig");
    const ServerInstruction = tbus.ServerInstruction;
    var screen_ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer screen_ch.deinit();
    var server_ch = tbus.Channel(ServerInstruction).init(std.testing.allocator);
    defer server_ch.deinit();
    const senders = tbus.ThreadSenders{
        .to_server = tbus.SenderWithContext(ServerInstruction).init(&server_ch),
    };
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&screen_ch, senders), "cursor-frame");
    defer st.deinit();

    try st.tab_manager.newTabWithPane(80, 22, "");
    const tab = st.tab_manager.activeTab().?;
    tab.getPane(tab.active_pane_id.?).?.processBytes("hello\r\n");

    const frame = try renderFresh(&st, &server_ch);
    defer std.testing.allocator.free(frame);
    // Hide before any row CUP/text so a slow link cannot drag a visible cursor
    // through the frame; restore only after the final CUP.
    try std.testing.expect(std.mem.startsWith(u8, frame, "\x1b[?25l\x1b[?2026h"));
    const show_pos = std.mem.indexOf(u8, frame, "\x1b[?25h") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("\x1b[?25h\x1b[?12h\x1b[?2026l", frame[show_pos..]);

    // The next frame hides/shows again but must not re-send ?12h (which would
    // reset the terminal's blink phase on every repaint).
    const frame2 = try renderFresh(&st, &server_ch);
    defer std.testing.allocator.free(frame2);
    try std.testing.expect(std.mem.startsWith(u8, frame2, "\x1b[?25l\x1b[?2026h"));
    try std.testing.expect(std.mem.indexOf(u8, frame2, "\x1b[?12h") == null);
    const show2 = std.mem.indexOf(u8, frame2, "\x1b[?25h") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("\x1b[?25h\x1b[?2026l", frame2[show2..]);

    // App-hidden cursor: frame stays hidden at both ends (never ?25h).
    tab.getPane(tab.active_pane_id.?).?.processBytes("\x1b[?25l");
    const hidden = try renderFresh(&st, &server_ch);
    defer std.testing.allocator.free(hidden);
    try std.testing.expect(std.mem.startsWith(u8, hidden, "\x1b[?25l\x1b[?2026h"));
    try std.testing.expect(std.mem.indexOf(u8, hidden, "\x1b[?25h") == null);
    try std.testing.expect(std.mem.endsWith(u8, hidden, "\x1b[?25l\x1b[?2026l"));
}

test "zeg server screen 未变化的窗格内容行不重画" {
    const tbus = @import("thread_bus.zig");
    const ServerInstruction = tbus.ServerInstruction;
    var screen_ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer screen_ch.deinit();
    var server_ch = tbus.Channel(ServerInstruction).init(std.testing.allocator);
    defer server_ch.deinit();
    const senders = tbus.ThreadSenders{
        .to_server = tbus.SenderWithContext(ServerInstruction).init(&server_ch),
    };
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&screen_ch, senders), "pane-row-cache");
    defer st.deinit();
    st.cols = 80;
    st.rows = 24;
    try st.tab_manager.newTabWithPane(80, 24 - CHROME_HEIGHT, "");
    const tab = st.tab_manager.activeTab().?;
    const left_id = tab.getActivePane().?.id;
    const right_id = st.tab_manager.allocatePaneId();
    const right = try std.testing.allocator.create(TerminalPane);
    right.* = try TerminalPane.init(std.testing.allocator, right_id, 40, 24 - CHROME_HEIGHT);
    try tab.newPane(right, .right);
    tab.resize(80, 24 - CHROME_HEIGHT);
    tab.getPane(left_id).?.processBytes("LEFT_ALPHA\r\n");
    tab.getPane(right_id).?.processBytes("RIGHT_STABLE\r\n");

    const frame1 = try renderFresh(&st, &server_ch);
    defer std.testing.allocator.free(frame1);
    try std.testing.expect(std.mem.indexOf(u8, frame1, "LEFT_ALPHA") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame1, "RIGHT_STABLE") != null);

    // Only the left pane changes: its rows are emitted, the unchanged right
    // pane content row is skipped (its border/title still repaints).
    tab.getPane(left_id).?.processBytes("LEFT_BETA\r\n");
    const frame2 = try renderFresh(&st, &server_ch);
    defer std.testing.allocator.free(frame2);
    try std.testing.expect(std.mem.indexOf(u8, frame2, "LEFT_BETA") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame2, "RIGHT_STABLE") == null);

    // A client joining has a blank screen: cache must be dropped so every row
    // is painted for it even though geometry did not change.
    _ = st.getOrCreateClient(7);
    const frame3 = try renderFresh(&st, &server_ch);
    defer std.testing.allocator.free(frame3);
    try std.testing.expect(std.mem.indexOf(u8, frame3, "LEFT_BETA") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame3, "RIGHT_STABLE") != null);

    // Same-size resize/re-assert (client dropped frames) invalidates too.
    st.invalidateFrameCaches();
    const frame4 = try renderFresh(&st, &server_ch);
    defer std.testing.allocator.free(frame4);
    try std.testing.expect(std.mem.indexOf(u8, frame4, "RIGHT_STABLE") != null);

    // Fullscreen entry/exit changes the layout fingerprint: leaving fullscreen
    // must repaint the normal layout instead of serving stale cached rows.
    tab.toggleFullscreen(80, 24 - CHROME_HEIGHT);
    const fs_frame = try renderFresh(&st, &server_ch);
    defer std.testing.allocator.free(fs_frame);
    tab.toggleFullscreen(80, 24 - CHROME_HEIGHT);
    const back = try renderFresh(&st, &server_ch);
    defer std.testing.allocator.free(back);
    try std.testing.expect(std.mem.indexOf(u8, back, "LEFT_BETA") != null);
    try std.testing.expect(std.mem.indexOf(u8, back, "RIGHT_STABLE") != null);
}

test "zeg server screen 浮动窗格内容行每帧重画避免下方边框透出" {
    const tbus = @import("thread_bus.zig");
    const ServerInstruction = tbus.ServerInstruction;
    var screen_ch = tbus.Channel(ScreenInstruction).init(std.testing.allocator);
    defer screen_ch.deinit();
    var server_ch = tbus.Channel(ServerInstruction).init(std.testing.allocator);
    defer server_ch.deinit();
    const senders = tbus.ThreadSenders{
        .to_server = tbus.SenderWithContext(ServerInstruction).init(&server_ch),
    };
    var st = ScreenThread.init(std.testing.allocator, Bus(ScreenInstruction).init(&screen_ch, senders), "float-opaque");
    defer st.deinit();
    st.cols = 80;
    st.rows = 24;
    try st.tab_manager.newTabWithPane(80, 24 - CHROME_HEIGHT, "");
    const tab = st.tab_manager.activeTab().?;
    const tiled_id = tab.getActivePane().?.id;

    // Floating pane overlapping the tiled pane, focused so the renderer keeps
    // the unpinned popup visible.
    const float_id = st.tab_manager.allocatePaneId();
    try tab.newFloatingPane(40, 10, 5, 2, float_id);
    tab.active_pane_id = float_id;
    const float_pane = &tab.floating_grid.panes.items[0].pane;
    float_pane.processBytes("FLOAT_KEEP\r\n");

    tab.getPane(tiled_id).?.processBytes("TILED_ONE\r\n");
    const frame1 = try renderFresh(&st, &server_ch);
    defer std.testing.allocator.free(frame1);
    try std.testing.expect(std.mem.indexOf(u8, frame1, "FLOAT_KEEP") != null);

    // Tiled pane frames are repainted every frame (and changed content rows
    // are re-emitted) before the popup. With the floating content unchanged,
    // the cached row would be skipped and the tiled borders/content would show
    // inside the floating pane; it must be re-emitted every frame.
    tab.getPane(tiled_id).?.processBytes("TILED_TWO\r\n");
    const frame2 = try renderFresh(&st, &server_ch);
    defer std.testing.allocator.free(frame2);
    try std.testing.expect(std.mem.indexOf(u8, frame2, "TILED_TWO") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame2, "FLOAT_KEEP") != null);
}
