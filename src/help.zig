/// `zeg --help` text and colouring helpers.
const std = @import("std");
const builtin = @import("builtin");
const utils = @import("utils");
const cli_posix = @import("cli_posix.zig");
const SIGINT = cli_posix.SIGINT;
const C = cli_posix.C;
const cli_output = @import("cli_output.zig");
const stdoutWriteAll = cli_output.stdoutWriteAll;
const VERSION = utils.consts.VERSION;

/// ANSI styling for `--help`: section headings, option tokens and <PLACEHOLDERS>.
pub const HELP_HEADING = "\x1b[1;36m";
pub const HELP_OPTION = "\x1b[1;33m";
pub const HELP_PLACEHOLDER = "\x1b[1;32m";
pub const HELP_RESET = "\x1b[0m";


pub fn helpColorEnabled() bool {
    if (C.isatty(1) == 0) return false;
    if (std.c.getenv("NO_COLOR") != null) return false;
    if (std.c.getenv("ZEG_NO_COLOR") != null) return false;
    if (std.c.getenv("CLICOLOR")) |v| {
        if (std.mem.eql(u8, std.mem.span(v), "0")) return false;
    }
    if (std.c.getenv("TERM")) |term| {
        if (std.mem.eql(u8, std.mem.span(term), "dumb")) return false;
    }
    return true;
}

pub fn isHelpHeading(line: []const u8) bool {
    if (line.len == 0 or line[0] == ' ' or line[0] == '\t') return false;
    return line[line.len - 1] == ':';
}

pub fn appendHelpLine(out: *std.ArrayList(u8), allocator: std.mem.Allocator, line: []const u8, first_line: bool) !void {
    if (isHelpHeading(line)) {
        try out.appendSlice(allocator, HELP_HEADING);
        try out.appendSlice(allocator, line);
        try out.appendSlice(allocator, HELP_RESET);
        return;
    }

    var i: usize = 0;
    if (first_line and std.mem.startsWith(u8, line, "zeg ")) {
        // Color the command name in the usage line (`zeg list-sessions`), but
        // leave the flags/placeholders after it for the token pass below.
        const after = line["zeg ".len..];
        const cmd_end = if (std.mem.indexOfScalar(u8, after, ' ')) |off|
            "zeg ".len + off
        else
            line.len;
        try out.appendSlice(allocator, HELP_HEADING);
        try out.appendSlice(allocator, line[0..cmd_end]);
        try out.appendSlice(allocator, HELP_RESET);
        i = cmd_end;
    }

    while (i < line.len) {
        if (line[i] == ' ' or line[i] == '\t') {
            try out.append(allocator, line[i]);
            i += 1;
            continue;
        }
        const start = i;
        while (i < line.len and line[i] != ' ' and line[i] != '\t') : (i += 1) {}
        const token = line[start..i];
        const bracket = token.len >= 2 and token[0] == '[' and token[token.len - 1] == ']';
        const is_placeholder = (token.len >= 2 and token[0] == '<' and token[token.len - 1] == '>') or
            (bracket and std.mem.indexOfScalar(u8, token, '-') == null);
        const is_option = (token.len >= 2 and token[0] == '-') or
            (bracket and std.mem.indexOfScalar(u8, token, '-') != null);
        if (is_placeholder) {
            try out.appendSlice(allocator, HELP_PLACEHOLDER);
            try out.appendSlice(allocator, token);
            try out.appendSlice(allocator, HELP_RESET);
        } else if (is_option) {
            try out.appendSlice(allocator, HELP_OPTION);
            try out.appendSlice(allocator, token);
            try out.appendSlice(allocator, HELP_RESET);
        } else {
            try out.appendSlice(allocator, token);
        }
    }
}

/// Style a complete help text. `color` is passed explicitly so tests can
/// verify both paths without changing the process terminal.
pub fn colorizeHelpAlloc(allocator: std.mem.Allocator, text: []const u8, color: bool) ![]u8 {
    if (!color) return allocator.dupe(u8, text);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var start: usize = 0;
    var line_index: usize = 0;
    while (start <= text.len) {
        const end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
        try appendHelpLine(&out, allocator, text[start..end], line_index == 0);
        if (end < text.len) try out.append(allocator, '\n');
        if (end == text.len) break;
        start = end + 1;
        line_index += 1;
    }
    return out.toOwnedSlice(allocator);
}

/// Write help text with ANSI styling when stdout is an interactive color
/// terminal (`NO_COLOR`, `ZEG_NO_COLOR`, `CLICOLOR=0` and `TERM=dumb` opt out).
pub fn printHelpText(text: []const u8) void {
    if (!helpColorEnabled()) {
        stdoutWriteAll(text);
        return;
    }
    const allocator = std.heap.page_allocator;
    const colored = colorizeHelpAlloc(allocator, text, true) catch {
        stdoutWriteAll(text);
        return;
    };
    defer allocator.free(colored);
    stdoutWriteAll(colored);
}

/// Canonical command name for an alias (e.g. "ls" -> "list-sessions").
pub fn canonicalCommand(name: []const u8) ?[]const u8 {
    const Entry = struct { alias: []const u8, canonical: []const u8 };
    const table = [_]Entry{
        .{ .alias = "ls", .canonical = "list-sessions" },
        .{ .alias = "l", .canonical = "list-sessions" },
        .{ .alias = "a", .canonical = "attach" },
        .{ .alias = "w", .canonical = "watch" },
        .{ .alias = "k", .canonical = "kill-session" },
        .{ .alias = "ka", .canonical = "kill-all-sessions" },
        .{ .alias = "d", .canonical = "delete-session" },
        .{ .alias = "da", .canonical = "delete-all-sessions" },
        .{ .alias = "r", .canonical = "run" },
        .{ .alias = "e", .canonical = "edit" },
        .{ .alias = "ft", .canonical = "file-tree" },
        .{ .alias = "ac", .canonical = "action" },
        .{ .alias = "sub", .canonical = "subscribe" },
        .{ .alias = "p", .canonical = "plugin" },
        .{ .alias = "la", .canonical = "list-aliases" },
        .{ .alias = "serve", .canonical = "server" },
        .{ .alias = "upgrade", .canonical = "update" },
        .{ .alias = "h", .canonical = "help" },
    };
    const canonical_names = [_][]const u8{
        "list-sessions",     "attach",         "watch",               "kill-session",
        "kill-all-sessions", "delete-session", "delete-all-sessions", "run",
        "edit",              "file-tree",      "action",              "subscribe",
        "plugin",            "pipe",           "list-aliases",        "options",
        "setup",             "server",         "web",                 "upload",
        "update",            "help",
    };
    for (canonical_names) |c| {
        if (std.mem.eql(u8, name, c)) return c;
    }
    for (table) |e| {
        if (std.mem.eql(u8, name, e.alias)) return e.canonical;
    }
    return null;
}

pub fn isKnownCommand(name: []const u8) bool {
    return canonicalCommand(name) != null;
}

/// Detailed help for a subcommand. Returns false for unknown commands.
pub fn printCommandHelp(name: []const u8) bool {
    const canonical = canonicalCommand(name) orelse return false;
    // `server` is auto-spawned infrastructure; only document it in debug
    // builds (release users never need to run it directly).
    if (comptime builtin.mode != .debug) {
        if (std.mem.eql(u8, canonical, "server")) return false;
    }
    const text: []const u8 = if (std.mem.eql(u8, canonical, "list-sessions"))
        \\zeg list-sessions [--short] [--no-formatting] [--reverse]
        \\
        \\  List saved and running sessions (aliases: ls, l). Running sessions
        \\  are tagged (attached) when a client is connected and (detached)
        \\  otherwise; saved sessions appear as EXITED.
        \\    --short, -s          Print only the session name
        \\    --no-formatting, -n  No colors, machine-readable
        \\    --reverse, -r        Oldest first (default: newest first)
        \\
        \\  'zeg list-sessions --short' is used by the shell completion.
        \\
    else if (std.mem.eql(u8, canonical, "attach"))
        \\zeg attach [NAME|<SHARE-URL>] [--create|-c] [--socket <PATH>] [-l <NAME|FILE>]
        \\           [--url <SHARE-URL>] [--token <TOKEN>] [--ca-cert <FILE>]
        \\           [--insecure] [--trust-remote]
        \\
        \\  Attach to a session (alias: a). With a NAME it attaches to
        \\  <socket-dir>/<NAME>.sock (default /tmp/zeg-<uid>/; override with
        \\  $ZEG_SOCKET_DIR or $XDG_RUNTIME_DIR); without a NAME it attaches
        \\  directly to a single detached (idle) session. When the only
        \\  session is attached to another client, or several are running, it
        \\  shows a picker instead of silently creating a new session (the
        \\  last entry creates a new session). EXITED sessions are not
        \\  offered. An explicit --socket always wins.
        \\  With -l/--layout (and no NAME/--socket) a new session with that
        \\  layout is created directly; the picker is skipped.
        \\
        \\  Remote session: give a share URL (or --url <URL>, or `--url -` to
        \\  read the URL from stdin), e.g.
        \\    zeg attach 'https://zeg.example.com/user/alice/?session=dev#token=...'
        \\  The token is taken from the URL fragment, or --token; --ca-cert
        \\  adds a private CA, --insecure disables certificate verification,
        \\  and --trust-remote disables the default OSC/DCS output filter.
        \\  In a remote session, pressing `d` in a file-tree pane downloads the
        \\  selected file into `<user Downloads>/zeg`. The status bar
        \\  briefly shows `Download saved: <absolute path>`,
        \\  `Already downloaded: <absolute path>`, or
        \\  `Download failed (<file>): <error>`.
        \\
        \\  Accepted but ignored: --index/-i, --background,
        \\  --force-run-commands, --remember, --forget.
        \\
    else if (std.mem.eql(u8, canonical, "watch"))
        \\zeg watch [NAME] [--socket <PATH>]
        \\
        \\  Watch a session read-only (alias: w). Pane contents are streamed
        \\  to stdout. With a NAME it targets <socket-dir>/<NAME>.sock
        \\  (default /tmp/zeg-<uid>/).
        \\
    else if (std.mem.eql(u8, canonical, "kill-session"))
        \\zeg kill-session [NAME] [--socket <PATH>] [-s <NAME>]
        \\
        \\  Kill a running session (alias: k).
        \\  With no NAME and no explicit --socket/-s target, lists the
        \\  running sessions: move with ↑/↓, press k to kill the focused
        \\  row. The last row is `Esc: cancel`. A list that becomes
        \\  empty (or is empty at start) exits automatically.
        \\  With --socket/-s, kills that explicit target.
        \\
    else if (std.mem.eql(u8, canonical, "kill-all-sessions"))
        \\zeg kill-all-sessions [--yes|-y]
        \\
        \\  Kill every running session (alias: ka). Requires --yes.
        \\
    else if (std.mem.eql(u8, canonical, "delete-session"))
        \\zeg delete-session [NAME] [--force|-f] [--socket <PATH>] [-s <NAME>]
        \\
        \\  Delete a session's saved data (alias: d). --force also deletes
        \\  a session that is still running.
        \\  With no NAME and no explicit --socket/-s target, lists live and
        \\  EXITED sessions: move with ↑/↓, press d to delete the focused
        \\  row. The last row is `Esc: cancel`. A list that becomes
        \\  empty (or is empty at start) exits automatically.
        \\
    else if (std.mem.eql(u8, canonical, "delete-all-sessions"))
        \\zeg delete-all-sessions [--yes|-y] [--force|-f]
        \\
        \\  Delete every saved session (alias: da). Requires --yes.
        \\
    else if (std.mem.eql(u8, canonical, "run"))
        \\zeg run [OPTIONS] -- <COMMAND> [ARGS...]
        \\
        \\  Run a command in a new pane (alias: r). The command runs through
        \\  the shell; the pane stays open after it exits unless
        \\  --close-on-exit is given. With a --block-* flag, zeg waits and
        \\  exits with the command's exit code.
        \\    -d, --direction <DIR>      left|right|up|down (tiled panes)
        \\    --cwd <DIR>                Working directory (default: client cwd)
        \\    -f, --floating             Open a floating pane
        \\    -i, --in-place             Open stacked over the current pane
        \\                               (zeg has no pane suspension yet, so
        \\                               --in-place is emulated with stacking)
        \\    --close-replaced-pane      With --in-place: accepted, but the
        \\                               covered pane is kept (stacked)
        \\    --stacked                  Open a stacked pane
        \\    -n, --name <NAME>          Pane title
        \\    -c, --close-on-exit        Close the pane when the command exits
        \\    -s, --start-suspended      Accepted; panes start immediately
        \\    -x/-y/--width/--height     Floating geometry (integer or N%)
        \\    --pinned[=true|false]      Keep a floating pane on top
        \\    -b, --borderless[=BOOL]    Accepted; panes are still drawn with
        \\                               frames (use `zeg action
        \\                               set-pane-borderless` on tiled panes)
        \\    --near-current-pane        Accepted; single-focus model, so the
        \\                               new pane still takes focus
        \\    --tab-id <ID>              Accepted; the pane is created in the
        \\                               active tab
        \\    --blocking, --block-until-closes
        \\                               Wait for the command to exit; the
        \\                               blocking pane closes on exit
        \\    --block-until-exit / --block-until-exit-success /
        \\    --block-until-exit-failure Wait for the command's exit and
        \\                               propagate its exit code
        \\  Conflicts: --floating with --in-place; --direction with
        \\  --in-place/--stacked; --x/--y/--width/--height/--pinned need
        \\  --floating; --close-replaced-pane needs --in-place.
        \\
    else if (std.mem.eql(u8, canonical, "edit"))
        \\zeg edit [OPTIONS] <FILE>
        \\
        \\  Open a file in $VISUAL / $EDITOR in a new pane (alias: e).
        \\    -d, --direction <DIR>  left|right|up|down
        \\    -l, --line-number <N>  Jump to a line (editor-specific syntax)
        \\    --cwd <DIR>            Working directory (default: client cwd)
        \\    -f, --floating         Open a floating pane
        \\    -i, --in-place         Open stacked over the current pane
        \\    --stacked              Alias for --in-place
        \\    --target-role <ROLE>   Stack on the pane with this layout role
        \\                           (e.g. editor); implies --stacked
        \\    --close-replaced-pane  With --in-place: accepted, but the
        \\                           covered pane is kept (stacked)
        \\    -x/-y/--width/--height/--pinned
        \\                           Floating geometry (integer or N%)
        \\    -b, --borderless[=BOOL]
        \\                           Accepted; panes are still drawn with
        \\                           frames
        \\    --near-current-pane    Accepted; no effect (see `zeg help run`)
        \\    --tab-id <ID>          Accepted; the pane is created in the
        \\                           active tab
        \\    -s, --start-suspended  Accepted; the editor starts immediately
        \\  File names are shell-quoted; known editors get the right
        \\  line-number syntax (+N or file:N). The pane title is
        \\  `<Program>: <FILE>` (e.g. `Vim: src/main.zig`). The pane
        \\  closes when the editor exits. Ctrl+x is not bound by zeg, so
        \\  editors such as nano receive it unchanged.
        \\
    else if (std.mem.eql(u8, canonical, "file-tree"))
        \\zeg file-tree [OPTIONS]
        \\
        \\  Built-in file-tree TUI. Must be run inside a zeg pane; it cannot
        \\  target a session with -s/--session or --socket.
        \\    --root <DIR>, -C <DIR>  Directory to browse (default: .)
        \\    --target-role <ROLE>    Stack opened files on this role
        \\                            (default: editor)
        \\    --no-quit               Ignore q/Ctrl+C/Esc; layout-created
        \\                            explorers use this automatically.
        \\  The first entry is `..` (parent directory; not limited to the start
        \\  cwd). Enter opens text files in the editor and makes directories the
        \\  tree root; non-text files copy their absolute path. `y` copies the
        \\  selected file/directory path to both the system clipboard and zeg's
        \\  in-memory clipboard (Ctrl+v). `d` downloads the selected regular file
        \\  through the web gateway: a web terminal downloads it in the browser;
        \\  `zeg attach --url` saves it into `<user Downloads>/zeg` and
        \\  shows `Download saved: <path>` / `Already downloaded` / `Download
        \\  failed` on the status bar. Right/l expands directories only;
        \\  Left/h collapses; Space toggles a directory (files are inert);
        \\  mouse double-click opens/copies. Manually launched explorers quit
        \\  with q/Esc/Ctrl+c; layout-created explorers ignore those keys.
        \\  The bottom hint line is always shown.
        \\
    else if (std.mem.eql(u8, canonical, "action"))
        \\zeg action <ACTION> [FLAGS] [-- ARGS...]
        \\
        \\  Send one action to the session on --socket (alias: ac).
        \\  Subcommands use zeg's kebab-case spelling.
        \\
        \\  PANES
        \\    new-pane [RUN-OPTS] -- <CMD>...  (RUN-OPTS: see `zeg help run`)
        \\    (for new-pane, -b means --blocking; `zeg run` uses -b for
        \\    --borderless)
        \\    edit FILE [-d DIR] [-l N] [-f|-i] [--cwd DIR] [--tab-id ID]
        \\    close-pane [--pane-id ID]      rename-pane NAME --pane-id ID
        \\    undo-rename-pane [--pane-id ID]
        \\    toggle-pane-pinned [--pane-id ID]
        \\    toggle-pane-borderless ID      set-pane-borderless ID [BOOL]
        \\    set-pane-color --pane-id ID [--fg COLOR] [--bg COLOR] [--reset]
        \\    clear [--pane-id ID]           stack-panes IDS...
        \\    write-chars TEXT [--pane-id ID]  write BYTES [--pane-id ID]
        \\    paste TEXT [--pane-id ID]      send-keys KEYS... [--pane-id ID]
        \\    copy                           copy the current mouse selection
        \\                                   (same as the `Copy` action)
        \\    resize increase|decrease [DIR] [--pane-id ID]
        \\    move-focus DIR                 move-focus-or-tab DIR
        \\    move-pane [DIR]                move-pane-backwards
        \\    focus-next-pane / focus-previous-pane / focus-pane-id ID
        \\    scroll-up/-down/-to-top/-to-bottom [--pane-id ID]
        \\    page-scroll-up/-down, half-page-scroll-up/-down [--pane-id ID]
        \\    toggle-fullscreen [--pane-id ID]   toggle-pane-frames
        \\    toggle-pane-embed-or-floating [--pane-id ID]
        \\    toggle-explorer                (Ctrl+e toggles the file-tree
        \\                                   explorer pane)
        \\
        \\  TABS
        \\    new-tab [--name NAME] [--cwd DIR] [--close-on-exit]
        \\            [--block-until-exit[-success|-failure]] -- <CMD>...
        \\    close-tab [--tab-id ID]        go-to-tab N
        \\    go-to-tab-name NAME [--create] go-to-tab-by-id ID
        \\    go-to-next-tab                 go-to-previous-tab
        \\    rename-tab NAME --tab-id ID    undo-rename-tab [--tab-id ID]
        \\    move-tab DIRECTION [--tab-id ID]
        \\    toggle-active-sync-tab [--tab-id ID]
        \\    previous-swap-layout / next-swap-layout [--tab-id ID]
        \\    query-tab-names                dump-layout / save-session
        \\
        \\  FLOATING PANES
        \\    toggle-floating-panes [--tab-id ID]
        \\    show-floating-panes / hide-floating-panes /
        \\    are-floating-panes-visible [--tab-id ID]
        \\
        \\  QUERIES (text, or structured output with --json)
        \\    list-panes [--tab] [--command] [--state] [--geometry] [--all]
        \\               [--json]
        \\    list-tabs [--state] [--dimensions] [--panes] [--layout]
        \\              [--all] [--json]
        \\    current-tab-info [--json]      list-clients
        \\    dump-screen [PATH] [--full] [--ansi] [--pane-id ID]
        \\
        \\  PLUGINS & SESSION
        \\    launch-plugin / launch-or-focus-plugin [-f|-i] URL
        \\        [--configuration JSON] [--skip-plugin-cache] [--tab-id ID]
        \\        [--close-replaced-pane] [--move-to-focused-tab]
        \\    start-or-reload-plugin URL [--configuration JSON]
        \\    pipe [--name N] [--payload DATA] [--plugin URL]
        \\         [--args JSON] [--plugin-configuration JSON]
        \\         [--force-launch-plugin] [--skip-plugin-cache]
        \\         [--floating-plugin BOOL] [--in-place-plugin BOOL]
        \\         [--plugin-cwd DIR] [--plugin-title TITLE]
        \\    switch-mode MODE               rename-session NAME
        \\    switch-session NAME            detach
        \\    set-dark-theme / set-light-theme / toggle-theme
        \\
        \\  MODE names: normal locked pane tab resize move scroll search
        \\  entersearch renametab renamepane session prompt tmux
        \\  Pane ids: terminal_1, plugin_2 or a bare integer (= terminal_N).
        \\  Actions without an explicit id target the focused pane/tab.
        \\  rename-pane/rename-tab require --pane-id/--tab-id (there is no
        \\  interactive rename over the CLI protocol).
        \\  close-tab-by-id/rename-tab-by-id are parsed but act on the
        \\  active tab.
        \\  The older `name:value` colon syntax (e.g. `go_to_tab:2`,
        \\  `write_chars:hi`, `run:ls`) is still accepted as a fallback.
        \\
        \\  Not implemented yet: edit-scrollback, new-pane --plugin,
        \\  new-tab --layout/--layout-string/--layout-dir/--initial-plugin,
        \\  change-floating-pane-coordinates, override-layout, and the
        \\  switch-session targeting flags (tab-position/pane-id/layout/cwd).
        \\  These report an error instead of silently doing nothing.
        \\
    else if (std.mem.eql(u8, canonical, "subscribe"))
        \\zeg subscribe [PANE_ID...] [--scrollback[=N]] [--ansi] [--format raw|json]
        \\
        \\  Stream pane render updates to stdout (alias: sub).
        \\  PANE_ID is terminal_1, plugin_2 or a bare integer. Without ids,
        \\  all panes of the active tab are followed.
        \\    -p, --pane-id <ID>     May be repeated
        \\    -s, --scrollback[=N]   Include scrollback with the initial
        \\                           snapshot (bare flag = all, N = last N)
        \\    --ansi                 Keep SGR styling
        \\    -f, --format raw|json  One JSON object per update
        \\  Only changed viewports are re-sent; a closed pane emits
        \\  `pane_closed` (JSON) and the client exits when all are gone.
        \\  Streaming plugin pane contents is not implemented yet.
        \\
    else if (std.mem.eql(u8, canonical, "plugin"))
        \\zeg plugin [OPTIONS] <NAME|file:/path.wasm|https://...>
        \\
        \\  Load a plugin into a new pane (alias: p). NAME may be a built-in
        \\  tag (tab-bar, status-bar, compact-bar, link, ...) or a config alias.
        \\    --configuration <JSON>      Plugin configuration (key/value)
        \\    --floating --in-place --cwd <DIR> --skip-cache
        \\
    else if (std.mem.eql(u8, canonical, "pipe"))
        \\zeg pipe (--pipe-id <ID> | --plugin <NAME>) [OPTIONS]
        \\
        \\  Send a message to a plugin pipe.
        \\    --payload <TEXT> --name <NAME> --cwd <DIR>
        \\    --floating --in-place
        \\    --configuration <JSON> --args <JSON>
        \\
    else if (std.mem.eql(u8, canonical, "list-aliases"))
        \\zeg list-aliases
        \\
        \\  Print plugin aliases from the config's `plugins { ... }` block
        \\  (alias: la), one per line.
        \\
    else if (std.mem.eql(u8, canonical, "options"))
        \\zeg options [--session NAME] [--socket <PATH>]
        \\            [--key <KEY> --value <VALUE> | <KEY> <VALUE>]
        \\
        \\  Change a runtime option in the current session (or in a session
        \\  started by this command, e.g. with --session NAME). The change is
        \\  temporary: it is NOT written to config.kdl and is lost when that
        \\  session server exits.
        \\
        \\  Supported options (only what zeg actually implements):
        \\    theme <name>          built-in UI theme (Default, Dracula, Synthwave, ...)
        \\    mouse_mode BOOL       enable/disable mouse reporting
        \\    pane_frames BOOL      show/hide pane frames
        \\    copy_on_select BOOL   copy mouse selection on release (default true)
        \\    copy_clipboard MODE   system|primary
        \\    copy_command CMD      external clipboard command (empty: default)
        \\    default_shell SHELL   shell used by new panes
        \\    default_cwd DIR       cwd used by new panes
        \\    BOOL = true|false|1|0|yes|no|on|off
        \\
        \\  Without arguments prints this option list and the available
        \\  built-in theme names.
        \\
    else if (std.mem.eql(u8, canonical, "setup"))
        \\zeg setup [OPTION]
        \\
        \\  Inspect or bootstrap the installation.
        \\    --dump-config                  Print the default config
        \\    --dump-plugins [DIR]           Copy built-in plugins to DIR
        \\    --generate-completion <SHELL>  bash|fish|zsh
        \\    --generate-auto-start <SHELL>  bash|fish|zsh
        \\    --check                        Resolved dirs + config validation
        \\    --no-create                    Do not create a missing config
        \\    --clean                        Start a session with defaults
        \\
        \\  Every form creates the user config file when it does not exist yet
        \\  (~/.config/zeg/config.kdl, or the --config / --config-dir path) and
        \\  prints its path on stderr. An existing file is never overwritten;
        \\  --no-create skips the check entirely (for scripts that only want
        \\  stdout, e.g. `zeg setup --dump-config`).
        \\
    else if (std.mem.eql(u8, canonical, "server"))
        \\zeg server (--socket <PATH> | -s <NAME>) [--layout <NAME|FILE>] [--no-daemon]
        \\
        \\  Run the IPC server. Normally spawned automatically by attach
        \\  or the other commands; --no-daemon keeps it in the foreground.
        \\  The server does not create a session: --socket (or -s NAME,
        \\  meaning <socket-dir>/<NAME>.sock) selects the session it serves,
        \\  and that session is created when a client attaches to it.
        \\  --layout <NAME|FILE> builds that new session's content area from
        \\  a built-in layout name (see `zeg --help`) or a KDL file (same
        \\  as `-l/--layout` on the client).
        \\
        \\  Diagnostics are written to
        \\  $TMPDIR/zeg-<uid>/zeg-log/zeg-<session>.log (per session, plus a
        \\  matching .stderr.log for daemon panics).
        \\  ZEG_LOG_LEVEL=trace|debug|info|warn|error|off sets verbosity
        \\  (default: info); ZEG_LOG_STDERR=1 also copies lines to stderr.
        \\
    else if (std.mem.eql(u8, canonical, "web"))
        \\zeg web (--login [--token <TOKEN>] [<NAME>]
        \\         | --logout [--forget]
        \\         | --status [--session <NAME>]
        \\         | --up | --down [--session <NAME>]
        \\         | --serve [--ip <ADDR>] [--port <PORT>] [--public-url <URL>]
        \\         | --create-token | --create-read-only-token | --list-tokens
        \\         | --revoke-token <NAME> | --revoke-all-tokens
        \\         | --install --frp-server <HOST> --frp-token <TOKEN> [options])
        \\
        \\  Use zeg from a web browser.
        \\
        \\  With a hosted account (the usual case):
        \\
        \\    zeg web --login     one-time: paste the token the portal shows;
        \\                        afterwards this machine stays connected
        \\    zeg web --status    where to open it, and which sessions are
        \\                        reachable
        \\    zeg web --up        in a session: let the browser reach it
        \\    zeg web --down      stop browser access to that session
        \\    zeg web --logout    go offline again
        \\
        \\  --login [--token <TOKEN>] [<NAME>]
        \\    Connect this machine and keep the tunnel running. The token is
        \\    asked for once (--token or $ZEG_TOKEN skips the prompt); later
        \\    runs reuse the saved login. <NAME> is optional and only checked
        \\    against the account. --dry-run checks the token without changing
        \\    anything. Sessions become reachable with `zeg web --up`.
        \\
        \\  --logout [--forget] [--dry-run]
        \\    Go offline: stop the tunnel and the web gateway and clear the
        \\    gateway state. Every local supervisor/gateway/frpc process for
        \\    this account is stopped, including stale ones whose pid file was
        \\    lost or overwritten; --dry-run lists what would be stopped.
        \\    The saved login is kept, so the next `zeg web --login` needs no
        \\    token. --forget deletes it as well (use it when the token was
        \\    revoked).
        \\
        \\  --status [--session <NAME>] [--public-url <URL>]
        \\    Read-only. Prints the page address and, for every running
        \\    session, whether the browser can reach it (with its link) or how
        \\    to enable it. The credential-derived portal address is shown only
        \\    while the tunnel is connected; after `--logout` the loopback
        \\    gateway is shown as `(not reachable)`.
        \\
        \\  --up / --down [--session <NAME>]
        \\    --up makes one session reachable and prints its page link;
        \\    --down makes it unreachable again. The session is --session
        \\    <NAME>, else the one you are in, else the only running one.
        \\
        \\  --serve [--ip <ADDR>] [--port <PORT>] [--public-url <URL>]
        \\          [--no-daemonize]
        \\    Run the local web gateway yourself (default 127.0.0.1:2010), for
        \\    example behind your own reverse proxy or on a LAN.
        \\      --ip/--port         where to listen (0.0.0.0 exposes it to the
        \\                          network)
        \\      --public-url <URL>  the address users open, e.g.
        \\                          https://zeg.example.com/user/alice
        \\      --no-daemonize      stay in the foreground
        \\
        \\  Tokens (self-hosted use and scripts):
        \\      zeg web --create-token [--token-name <NAME>]
        \\      zeg web --create-read-only-token [--token-name <NAME>]
        \\      zeg web --list-tokens | --revoke-token <NAME> |
        \\              --revoke-all-tokens
        \\    A new token is printed once; keep it somewhere safe. A read-only
        \\    token can watch a session but not type into it. These commands
        \\    only work on local files and never contact a server.
        \\
        \\  Files (web terminal):
        \\    The top-bar Upload button stores a file for the session; HTTP
        \\    endpoints live under <base>files/<session>/ (GET list/download,
        \\    PUT upload, DELETE; ?path=<abs> downloads a server-local file
        \\    from the file tree). Opening a download URL in a browser without
        \\    the portal session shows a "Sign in to download" page and
        \\    redirects to <portal>/login after 3 seconds; curl/API clients
        \\    keep receiving JSON errors. In a `zeg attach --url` terminal,
        \\    file-tree `d` saves locally and reports the path/error in the
        \\    status bar.
        \\
        \\  --install --frp-server <HOST> --frp-token <TOKEN> [options]
        \\    Self-hosted setup without the portal: install frpc and write its
        \\    tunnel config. --frp-mode http together with --frp-domain,
        \\    --frp-path, --frp-user and --frp-user-token sets up a
        \\    path-prefixed tunnel. --dry-run prints the plan and changes
        \\    nothing.
        \\
        \\  Settings (config.kdl):
        \\      web_bind_ip 127.0.0.1
        \\      web_bind_port 2010
        \\      web_public_url "https://zeg.example.com"
        \\      web_max_connections 3      # tabs per user, 0 = unlimited
        \\    Command-line flags take precedence.
        \\
        \\  To reach the page from another machine, put HTTPS in front of the
        \\  gateway (nginx or frp); see zeg/docs/zeg-web.md.
        \\
        \\
    else if (std.mem.eql(u8, canonical, "upload"))
        \\zeg upload <FILE> [<SHARE-URL>] [--url <URL>] [--token <TOKEN>]
        \\                   [--ca-cert <FILE>] [--insecure] [--session <NAME>]
        \\
        \\  Upload a local file to the session's web file store over the same
        \\  HTTP endpoint the browser Upload button uses. The remote file name is
        \\  the local basename. A share URL supplies the gateway, session and
        \\  token; when omitted, the current session is used (inside a session
        \\  pane, including `zeg attach --url`, $ZEG_SESSION_NAME selects it)
        \\  together with this machine's local gateway and session web token.
        \\
        \\  --url <URL>         Share URL (otherwise positional URL / current
        \\                      session)
        \\  --token <TOKEN>     Override the URL's token
        \\  --ca-cert <FILE>    Trust a private CA
        \\  --insecure          Disable certificate verification
        \\  --session <NAME>    Session to use when no URL is given
        \\
    else if (std.mem.eql(u8, canonical, "update"))
        \\zeg update [--check] [--force|-f] [--version <V>] [--from <URL|DIR>]
        \\
        \\  Replace this binary with a newer release (alias: upgrade; both
        \\  names behave identically). With no arguments the
        \\  latest version is read from the release feed and installed only
        \\  when it is newer than the running build, after its SHA-256 has
        \\  been checked against the feed's SHA256SUMS.
        \\
        \\  --check                 Only print current/latest; change nothing
        \\  --force, -f             Reinstall even when already up to date
        \\  --version, -V <V>       Install this version (also: positional V,
        \\                          alias: --to)
        \\  --from <URL|DIR>        Release feed root (http(s):// or a local
        \\                          directory; aliases: --base, --base-url).
        \\                          Default: $ZEG_RELEASE_BASE_URL, else
        \\                          https://zeg.joey.net.cn/releases
        \\
        \\  Feed layout (the packaging script's dist/ plus latest.txt):
        \\    latest.txt                        e.g. "0.1.1"
        \\    SHA256SUMS                        "<sha256>  <archive>" lines
        \\    zeg-<V>-<os>-<arch>.tar.gz        archive containing bin/zeg
        \\
        \\  The new binary is staged as <zeg>.new and swapped in with renames;
        \\  the previous one is kept as <zeg>.old (`mv <zeg>.old <zeg>` to roll
        \\  back). Running sessions keep the old process until it exits.
        \\
        \\  Downloads use the standard proxy variables - https_proxy /
        \\  HTTPS_PROXY / all_proxy / ALL_PROXY for TLS, http_proxy /
        \\  HTTP_PROXY for plain HTTP - including user:password@ credentials.
        \\  Install into a directory you can write to (e.g. ~/.local/bin) or
        \\  re-run with sudo.
        \\
    else if (std.mem.eql(u8, canonical, "help"))
        \\zeg help [SUBCOMMAND]
        \\
        \\  Print the general help, or the help of one subcommand
        \\  (alias: h).
        \\
    else
        return false;
    printHelpText(text);
    return true;
}

pub fn printHelp() void {
    var help_buf: [32 * 1024]u8 = undefined;
    const help_text = std.fmt.bufPrint(&help_buf,
        \\zeg {s} — A tiny terminal multiplexer, made with Zig and built for ease.
        \\
        \\USAGE:
        \\  zeg [OPTIONS] [SUBCOMMAND]
        \\  zeg help <SUBCOMMAND>            Help for one subcommand (alias: h)
        \\  zeg <SUBCOMMAND> --help
        \\
        \\GLOBAL OPTIONS:
        \\  -c, --config <FILE>              Use this configuration file
        \\      --config-dir <DIR>           Load config/themes from DIR
        \\      --data-dir <DIR>             Look for plugins in DIR
        \\  -n, -s, --session <NAME>         Session to create/attach
        \\      --socket <PATH>              Talk to the server on this socket
        \\  -l, --layout <NAME|FILE>         Layout for a NEW session (content
        \\                                   area only; see LAYOUTS below)
        \\      --clean                      Ignore user config, use defaults
        \\  -h, --help                       Print help
        \\  -V, --version                    Print version
        \\  -d, --debug                      Enable debug-level logging (same as
        \\                                   ZEG_LOG_LEVEL=debug)
        \\
        \\LAYOUTS (-l/--layout; new sessions only):
        \\  default     one full-area shell
        \\  ide         explorer | editor / (terminal + shell)
        \\  ide-bottom  editor on top, terminal below
        \\  vscode      explorer | editor over terminal
        \\  columns     three side-by-side panes
        \\  quad        2x2 grid
        \\  dashboard   editor on top, explorer + two panes below
        \\  <NAME|FILE> also accepts a .kdl file or
        \\              <config-dir>/layouts/<name>.kdl
        \\  split_direction: "vertical" = side-by-side columns,
        \\                   "horizontal" = stacked rows (zeg semantics);
        \\                   omitted = stacked. `size="50%"` sets a pane's share.
        \\  close_on_exit=true|false: close a `command` pane when the command
        \\                   exits (default false: keep it with an exit notice).
        \\  role="explorer|editor": stable target for the file tree and
        \\                   `zeg edit --target-role`.
        \\  command="zeg file-tree ..." is resolved to the running zeg
        \\                   executable, so `./zeg -l ide` works even when
        \\                   the launch directory is not in PATH. Layout
        \\                   explorers get `--no-quit` automatically.
        \\  Only tiled content panes are built: bar/plugin entries are
        \\  ignored (bars always stay built-in), as are floating panes,
        \\  swap layouts and borderless/focus (fixed `size=N` is ignored
        \\  too; use `size="N%"`).
        \\
        \\KEYBINDINGS (defaults; see zeg/docs/keyboard-shortcuts.md):
        \\  Ctrl+v                           Paste zeg's in-memory clipboard
        \\                                   into the focused pane (NORMAL).
        \\                                   This is PASTE, not copy.
        \\  Ctrl+c                           Not intercepted in NORMAL: sent to
        \\                                   the pane as ^C / SIGINT. Secondary
        \\                                   modes define their own Ctrl+c
        \\                                   actions.
        \\  Ctrl+e                           Toggle the file-tree explorer pane
        \\                                   (spawn right, focus, or close it)
        \\  Ctrl+f                           Toggle fullscreen for the focused
        \\                                   pane, tiled or floating (not shown
        \\                                   in the first menu)
        \\  Ctrl+]                           Cycle the status-bar preview:
        \\                                   NORMAL -> CTRL (left mode menu
        \\                                   expanded) -> ALT (right-hand
        \\                                   shortcuts expanded) -> NORMAL.
        \\                                   Each step lasts 3 seconds and the
        \\                                   next key or menu click ends it;
        \\                                   clicking the `] SWITCH` tile in the
        \\                                   first menu does the same. On legacy
        \\                                   terminals Ctrl+= arrives as the same
        \\                                   ^] byte, so it works there too.
        \\  Esc                              (NORMAL) Hide the focused floating
        \\                                   pane (Help is deleted); in tiled
        \\                                   panes Esc is passed through to the
        \\                                   application.
        \\  unbound key in a secondary menu  The menu title flashes twice and
        \\                                   the key is ignored.
        \\  Ctrl+q                           Toggle lock / unlock
        \\  Ctrl+q Ctrl+q                    Detach (double-tap within 400ms;
        \\                                   works on any terminal, incl. macOS
        \\                                   Terminal.app). The client exits but
        \\                                   the session and its pane processes
        \\                                   keep running; re-attach with
        \\                                   `zeg a <name>`. Ctrl+x is unbound
        \\                                   and reaches the pane.
        \\  q                                (SESSION mode) Quit zeg: end the
        \\                                   session and its pane processes,
        \\                                   including every other terminal
        \\                                   attached to it. It never detaches
        \\                                   first; `quit_detach_when_shared
        \\                                   true` in config.kdl opts into that.
        \\                                   Quitting is only offered there and
        \\                                   when the last pane/tab is closed.
        \\
        \\COPY / PASTE (clipboard; settings under CLIPBOARD below):
        \\  mouse drag                       Select text; releasing copies it
        \\                                   unless `copy_on_select false`.
        \\                                   `copy_on_select true` is the default
        \\                                   and the portable copy path.
        \\  no portable copy shortcut        Cmd+C is consumed by macOS
        \\                                   terminals, Ctrl+C is SIGINT and
        \\                                   Ctrl+V is the conventional paste
        \\                                   key; bind `Copy` to a key that
        \\                                   reaches zeg if you disable copy-on-
        \\                                   select.
        \\  Ctrl+s                           SCROLL menu (wheel up over a pane
        \\                                   opens it too). Scroll with j/k,
        \\                                   d/u (half page), l/h (page); s opens
        \\                                   the search prompt; Enter closes the
        \\                                   menu (Back). In SEARCH, n/p jump
        \\                                   between hits and Ctrl+s switches
        \\                                   back to SCROLL without moving the
        \\                                   view, so the match on screen can be
        \\                                   yanked.
        \\  v                                (SCROLL) enter COPY mode: the
        \\                                   reversed cursor starts at the
        \\                                   visible top-left, so the selection
        \\                                   origin is visible immediately
        \\  j/k/h/l or arrows                (COPY) move the cursor; it scrolls
        \\                                   the view when it leaves the window
        \\  Space or v                       (COPY) start / cancel the selection
        \\  y                                (COPY) yank: copy the selected text
        \\                                   and leave COPY mode, keeping the
        \\                                   view; the next Enter/typing or
        \\                                   paste jumps back to the tail
        \\  Esc / Enter / Ctrl+c             (COPY) leave COPY mode without
        \\                                   copying
        \\  Ctrl+v                           (NORMAL) paste zeg's in-memory
        \\                                   clipboard into the focused pane;
        \\                                   Ctrl+V is not a copy key.
        \\  Alt+c / Alt+v                    Optional pair, enabled by binding
        \\                                   Copy; Alt+v is added automatically:
        \\                                     bind "Alt c" {{ Copy; }}
        \\                                     bind "Alt v" {{ Paste; }}
        \\                                   Alt+c copies the current mouse
        \\                                   selection. In SCROLL/SEARCH,
        \\                                   Alt+v leaves the menu first and
        \\                                   then pastes.
        \\
        \\ALT / OPTION KEY (why Alt+… may type a character into the pane):
        \\  Alt+… arrives as ESC+char (7-bit Meta), so the terminal must send
        \\  Option/Alt as Meta. macOS terminals compose a character instead
        \\  by default (Option+f = "ƒ"), so Alt+f types "ƒ" into the shell
        \\  instead of triggering the binding. Check with `cat -v` inside a
        \\  pane: "^[f" = good, "ƒ" = the terminal is composing. Fix per
        \\  terminal:
        \\    Terminal.app  Profiles > Keyboard > "Use Option as Meta key"
        \\    iTerm2        Profiles > Keys > Left/Right Option = "Esc+"
        \\    kitty         macos_option_as_alt left,right
        \\    Ghostty       macos-option-as-alt = true
        \\    Alacritty     option_as_alt = "Both"
        \\    WezTerm       send_composed_key_when_left_alt_is_pressed = false
        \\  Terminals speaking the Kitty keyboard protocol report Alt
        \\  directly and need no setting; e.g. `\x1b[102;3u` is Alt+f.
        \\  Without any of this, use the Ctrl+… bindings instead (e.g.
        \\  Ctrl+f for fullscreen).
        \\
        \\WEB TERMINAL (browser page served by `zeg web --serve`):
        \\  On phones/tablets the soft keyboard has no modifiers. The
        \\  status bar's CTRL / ALT / SHIFT words are sticky: tap one to arm
        \\  it (highlighted), then press an on-screen key. The key is sent as
        \\  Ctrl/Alt/Shift (combined when several are armed) and the arm
        \\  clears; tap it again to disarm. Clicking, scrolling or pasting
        \\  also cancels the arm.
        \\  Locked mode shows `ALT + │ SHIFT + │ ESC`: ALT and SHIFT are
        \\  sticky, ESC sends Escape immediately (handy for vim). All three
        \\  are tappable even though `│` separates them, and the LOCKED name
        \\  is not highlighted for web clients. The `Ctrl+q x2 DETACH` tile is
        \\  left out entirely there (detaching stays on the keyboard and in
        \\  the SESSION menu). When the bar is narrow, ALT is hidden first,
        \\  then SHIFT; ESC stays last.
        \\
        \\TMUX MODE (tmux-compatible: Ctrl+b enters; Enter / Esc / Ctrl+b exits):
        \\  h/j/k/l or arrows                Move focus
        \\  o                                Next pane
        \\  " or %                           Split down / right
        \\  c                                New tab
        \\  ,                                Rename tab
        \\  n / p                            Next / previous tab
        \\  z                                Toggle fullscreen
        \\  x                                Close pane
        \\  [                                Enter scroll mode
        \\  d                                Detach
        \\  Ctrl+b                           Send Ctrl+b to the terminal,
        \\                                   then exit tmux mode
        \\
        \\SESSION MODE (Ctrl+o):
        \\  t                                Edit the session title
        \\  d                                Detach (session keeps running)
        \\  h                                Open Help in a floating pane; it
        \\                                   closes on Esc, Ctrl+C or losing focus.
        \\                                   It does not count toward the four normal
        \\                                   floating panes and is skipped by Alt+A.
        \\  q                                Quit zeg (ends the session; other
        \\                                   attached terminals are dropped too)
        \\  Enter / Esc                      Back to normal mode
        \\
        \\LINKS:
        \\  HTTP(S) URLs, mailto: links and bare email addresses in pane output
        \\  are underlined and clickable. A URL soft-wrapped onto following
        \\  terminal rows is detected and opened as one link; a hard newline
        \\  still ends it. Clicking opens the platform browser, or
        \\  ZEG_OPEN_URL_COMMAND; over SSH without a command the URL is copied
        \\  via OSC 52.
        \\
        \\ENVIRONMENT:
        \\  ZEG_LOG_LEVEL                    Log verbosity: trace|debug|info|warn|
        \\                                   error|off (default: info)
        \\  ZEG_LOG_STDERR                   Set to 1/true to also copy log lines
        \\                                   to stderr
        \\  NO_COLOR / ZEG_NO_COLOR          Disable ANSI colors in --help output
        \\  ZEG_OPEN_URL_COMMAND             Shell command used for clicked links
        \\                                   instead of the platform opener; `{{}}`
        \\                                   is replaced by the quoted URL (else
        \\                                   the URL is appended). Useful over SSH
        \\                                   with a local opening bridge.
        \\  Log file: $TMPDIR/zeg-<uid>/zeg-log/zeg-<session>.log
        \\                                   (daemon stderr/panics land in the
        \\                                   matching .stderr.log)
        \\
        \\CLIPBOARD (config options, not CLI flags):
        \\  Mouse-drag selects text; releasing it copies the selection and
        \\  clears it. By default the copied text is sent to your terminal as
        \\  an OSC 52 sequence, so it lands on the machine you are typing on
        \\  (this also works over SSH). On macOS `pbcopy` is used as the
        \\  default copy command as well, so Cmd+V works in Terminal.app
        \\  (which ignores OSC 52).
        \\  Every copy — mouse release, COPY-mode `y`, the `Copy` action and
        \\  OSC 52 from the pane application — is also kept in zeg's
        \\  in-memory clipboard (1 MiB cap); Ctrl+v pastes it back into the
        \\  focused pane, so copying one pane and pasting into another works
        \\  even when the host terminal drops OSC 52.
        \\    copy_on_select true            Copy the mouse selection when the
        \\                                   button is released (default).
        \\    copy_on_select false           Do not copy on mouse release;
        \\                                   then bind a key to `Copy` (e.g.
        \\                                   Alt+c). Alt+v is added as Paste
        \\                                   automatically; in SCROLL/SEARCH
        \\                                   it leaves the menu first.
        \\    copy_clipboard "primary"       Use the primary selection
        \\                                   instead of the system
        \\                                   clipboard (x11/wayland)
        \\    copy_command "pbcopy"          Replace the platform default
        \\                                   with an external command
        \\                                   (OSC 52 is still sent when it
        \\                                   reaches a different machine)
        \\    mouse_mode false               Turn host mouse reporting off so
        \\                                   the terminal selects text natively;
        \\                                   pane clicks/wheel and the chrome
        \\                                   MOUSE tile are disabled with it.
        \\                                   Re-enable with Ctrl+u (web: the
        \\                                   Enable mouse button at the top).
        \\                                   Toggle with Ctrl+u while enabled.
        \\  SSH note: `copy_command` runs on the machine hosting zeg (the
        \\  remote host), so it sets the *remote* clipboard. When you are
        \\  connected from another machine, leave `copy_command` unset so
        \\  OSC 52 reaches your local terminal; only set it if that terminal
        \\  does not support OSC 52.
        \\
        \\SESSION MANAGEMENT:
        \\  ls,l list-sessions               List sessions (--short,
        \\                                   --no-formatting, --reverse)
        \\  a,   attach [NAME|<URL>]         Attach (lists running sessions; URL = remote)
        \\  w,   watch [NAME]                Watch read-only
        \\  k,   kill-session [NAME]         Kill a session (no NAME: pick)
        \\  ka,  kill-all-sessions           Kill all sessions (--yes)
        \\  d,   delete-session [NAME]       Delete saved data (no NAME: pick;
        \\                                   --force deletes the current one)
        \\  da,  delete-all-sessions         Delete all saved data (--yes, --force)
        \\
        \\SESSION SELECTION (CLI commands):
        \\  Inside a pane, $ZEG_SESSION_NAME is used automatically.
        \\  Exactly one live session: commands target it.
        \\  Several: pass --session/-s NAME (a list is printed).
        \\  None: action/run/edit/plugin/pipe/subscribe/watch report
        \\  "no active sessions" and do NOT create one (zeg behavior).
        \\  Bare `zeg` lists every live (attached/detached) session and
        \\  lets you pick one: up/down or j/k move, Enter attaches,
        \\  digits jump, `n` starts a new session, Esc cancels.
        \\  `zeg k` / `zeg d` without a NAME use the same idea: ↑/↓
        \\  move, then k kills / d deletes the focused row, Esc exits.
        \\  With none running it creates a session using a name from
        \\  the built-in pool; "default" is never used.
        \\  With -l/--layout (and no NAME/--socket) bare `zeg` and
        \\  `zeg attach` skip the picker and create a new session
        \\  directly, because layouts only apply to new sessions.
        \\
        \\PANES & TABS:
        \\  r,   run [OPTIONS] -- CMD [ARGS] Run a command in a new pane
        \\  e,   edit [OPTIONS] FILE         Edit a file in a new pane
        \\  ft,  file-tree [OPTIONS]         Browse files; open in a stacked pane
        \\  ac,  action ACTION [FLAGS]       Send an action (see `zeg help action`)
        \\  sub, subscribe [PANE_ID...]      Stream pane renders
        \\  Limits: max 16 tabs per session, max 32 panes per tab
        \\
        \\PLUGINS & PIPES:
        \\  p,   plugin [OPTIONS] NAME       Load a plugin (tag/file:/https:)
        \\  pipe [OPTIONS]                   Send data to a plugin pipe
        \\  la,  list-aliases                List configured plugin aliases
        \\
        \\SETUP & DIAGNOSTICS:
        \\  setup [OPTION]                   Dump config/plugins,
        \\                                   generate completions, --check
        \\  options [KEY VALUE]              Change a runtime option
        \\  update [--check] [-f] [--from URL]
        \\                                   Self-update from the release feed
        \\                                   (alias: upgrade; --force/-f force;
        \\                                   --to/--base accepted)
        \\  web --status                     Print session/page URLs from the
        \\                                   running web gateway
        \\  web --serve [--port N]           Multi-session WS gateway (one port)
        \\  web --session NAME --up|--down   Enable/disable a session's web channel
        \\                                   (--up prints the portal URL only while
        \\                                   the tunnel is up, else 127.0.0.1;
        \\                                   an explicit --public-url always wins)
        \\  web --login [--token TOKEN]      Hosted tunnel: write config and run it
        \\  web --logout [--forget]          Disconnect the tunnel/gateway
        \\  web --install --frp-server HOST  Install frpc and write a tunnel config
        \\  web --create-token|--create-read-only-token|--list-tokens|
        \\      --revoke-token NAME|--revoke-all-tokens
        \\                                   Manage global login tokens
        \\  upload FILE [SHARE-URL]          Upload a local file to a session's
        \\                                   web file store (URL optional inside
        \\                                   a session pane; basename = remote name)
        \\
    , .{VERSION}) catch return;
    printHelpText(help_text);

    // `server` is infrastructure (attach/run/... spawn it automatically).
    // Debug builds also document internal subcommands and known gaps;
    // release builds show only the user-facing feature set.
    if (comptime builtin.mode == .debug) {
        printHelpText(
            \\SERVER (debug builds only):
            \\  server --socket <PATH>           Run the server for one session's
            \\                                   socket (auto-spawned normally);
            \\                                   never creates a session by itself
            \\
            \\
        );

        printHelpText(
            \\PARTIAL / ACCEPTED-BUT-INEFFECTIVE (see `zeg help <COMMAND>`):
            \\  attach --index/--background/--force-run-commands/--remember/--forget
            \\  run/edit --start-suspended (panes start immediately)
            \\  run/edit --tab-id/--near-current-pane (active tab keeps focus)
            \\  run/edit -b/--borderless (panes keep their frames)
            \\  run/edit --close-replaced-pane (in-place keeps the old pane)
            \\  action close-tab-by-id/rename-tab-by-id (act on the active tab)
            \\  web --timeout (accepted, unused)
            \\
        );
    }
}
