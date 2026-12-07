/// Clap-compatible `zeg action <SUBCOMMAND> [FLAGS] [ARGS]` parser.
///
/// zeg's `action` command is a clap subcommand enum, e.g.
///
///     zeg action new-pane --block-until-exit-success --name build -- cargo build
///     zeg action go-to-tab 2
///     zeg action write-chars "hello" --pane-id terminal_1
///
/// This module accepts the same spelling (kebab-case subcommand + long flags),
/// while `main.parseCliAction` keeps supporting the older/internal
/// `name:value` colon syntax as a fallback.
///
/// Supported flags are the union used by the actions below. Unsupported
/// subcommands return `null`, so the caller can fall back instead of silently
/// sending a `no_op`.
const std = @import("std");
const ipc = @import("ipc/mod.zig");
const data = @import("data.zig");
const keybinds = @import("input/keybinds.zig");

const Action = ipc.Action;
const PaneId = data.PaneId;
const Direction = data.Direction;

pub const ParseError = error{
    UnknownOption,
    MissingArgument,
    InvalidArgument,
    UnsupportedAction,
};

// ---------------------------------------------------------------------------
// Token parsing
// ---------------------------------------------------------------------------

/// Parsed action arguments: flags (long names), positionals before `--` and
/// everything after `--` (the command for `new-pane`/`new-tab`/`pipe`).
const Parsed = struct {
    flags: std.StringHashMapUnmanaged([]const u8) = .empty,
    positionals: std.ArrayList([]const u8) = .empty,
    rest: []const []const u8 = &.{},

    fn deinit(self: *Parsed, allocator: std.mem.Allocator) void {
        self.flags.deinit(allocator);
        self.positionals.deinit(allocator);
    }

    fn has(self: *const Parsed, name: []const u8) bool {
        if (self.flags.get(name)) |v| {
            // `--flag=false` counts as absent.
            if (std.mem.eql(u8, v, "false") or std.mem.eql(u8, v, "0")) return false;
            return true;
        }
        return false;
    }

    fn get(self: *const Parsed, name: []const u8) ?[]const u8 {
        return self.flags.get(name);
    }
};

/// Long flags that take a value. Everything else in `knownFlags` is boolean.
/// `layout`/`borderless`/`pinned` are handled specially in `parseTokens`.
fn flagTakesValue(name: []const u8) bool {
    const value_flags = [_][]const u8{
        "pane-id",      "tab-id",       "direction",     "cwd",
        "name",         "line-number",  "x",             "y",
        "width",        "height",       "layout",        "layout-string",
        "layout-dir",   "configuration", "payload",      "args",
        "plugin",       "plugin-configuration", "plugin-cwd", "plugin-title",
        "path",         "fg",           "bg",            "initial-plugin",
        "id",           "mode",         "tab-position",  "cwd",
        "target-role",
    };
    for (value_flags) |f| {
        if (std.mem.eql(u8, name, f)) return true;
    }
    return false;
}

/// Every long flag accepted by the parser (values for boolean flags are
/// ignored). Anything else is an error so typos don't silently no-op.
fn isKnownFlag(name: []const u8) bool {
    if (flagTakesValue(name)) return true;
    const bool_flags = [_][]const u8{
        "floating",              "in-place",              "close-replaced-pane",
        "close-on-exit",         "start-suspended",       "near-current-pane",
        "stacked",               "blocking",              "block-until-exit-success",
        "block-until-exit-failure", "block-until-exit",   "block-until-closes",
        "full",                  "ansi",                  "create",
        "json",                  "all",                   "tab",
        "command",               "state",                 "geometry",
        "dimensions",            "panes",                 "force-launch-plugin",
        "skip-plugin-cache",     "skip-cache",            "floating-plugin",
        "in-place-plugin",       "move-to-focused-tab",   "reset",
        "borderless",            "pinned",
    };
    for (bool_flags) |f| {
        if (std.mem.eql(u8, name, f)) return true;
    }
    return false;
}

fn shortFlagName(subcommand: []const u8, short: []const u8) ?[]const u8 {
    if (short.len != 1) return null;
    const c = short[0];
    // Query/output actions use zeg's per-subcommand short flags (they
    // collide with the generic pane flags, e.g. `-t` is --tab for
    // list-panes but --tab-id elsewhere, and `-f` is --full for dump-screen).
    if (std.mem.eql(u8, subcommand, "list-panes")) {
        return switch (c) {
            't' => "tab",
            'c' => "command",
            's' => "state",
            'g' => "geometry",
            'a' => "all",
            'j' => "json",
            else => genericShortFlag(c),
        };
    }
    if (std.mem.eql(u8, subcommand, "list-tabs")) {
        return switch (c) {
            's' => "state",
            'd' => "dimensions",
            'p' => "panes",
            'l' => "layout",
            'a' => "all",
            'j' => "json",
            else => genericShortFlag(c),
        };
    }
    if (std.mem.eql(u8, subcommand, "dump-screen")) {
        return switch (c) {
            'f' => "full",
            'a' => "ansi",
            else => genericShortFlag(c),
        };
    }
    if (std.mem.eql(u8, subcommand, "pipe")) {
        return switch (c) {
            'n' => "name",
            'a' => "args",
            'p' => "plugin",
            'c' => "plugin-configuration",
            'l' => "force-launch-plugin",
            's' => "skip-plugin-cache",
            'f' => "floating-plugin",
            'i' => "in-place-plugin",
            'w' => "plugin-cwd",
            't' => "plugin-title",
            else => genericShortFlag(c),
        };
    }
    if (std.mem.eql(u8, subcommand, "new-pane")) {
        // zeg's `new-pane` uses -b for --blocking, unlike `zeg run`
        // (-b = --borderless).
        return switch (c) {
            'b' => "blocking",
            'c' => "close-on-exit",
            's' => "start-suspended",
            else => genericShortFlag(c),
        };
    }
    if (std.mem.eql(u8, subcommand, "new-tab")) {
        return switch (c) {
            'c' => "cwd",
            'l' => "layout",
            else => genericShortFlag(c),
        };
    }
    return genericShortFlag(c);
}

fn genericShortFlag(c: u8) ?[]const u8 {
    return switch (c) {
        'p' => "pane-id",
        'd' => "direction",
        'n' => "name",
        'f' => "floating",
        'i' => "in-place",
        'x' => "x",
        'y' => "y",
        'b' => "borderless",
        'l' => "line-number",
        't' => "tab-id",
        'r' => "reset",
        'a' => "all",
        'j' => "json",
        else => null,
    };
}

/// Flags that accept an explicit boolean value but may also be given bare
/// (`--pinned`, `--borderless=true`, `--floating-plugin true`).
fn isOptionalBoolFlag(name: []const u8) bool {
    const optional = [_][]const u8{
        "pinned", "borderless", "floating-plugin", "in-place-plugin",
    };
    for (optional) |f| {
        if (std.mem.eql(u8, name, f)) return true;
    }
    return false;
}

fn parseBoolLiteral(v: []const u8) ?bool {
    if (std.mem.eql(u8, v, "true") or std.mem.eql(u8, v, "1")) return true;
    if (std.mem.eql(u8, v, "false") or std.mem.eql(u8, v, "0")) return false;
    return null;
}

/// Tokenize `args` into flags/positionals/rest.
fn parseTokens(allocator: std.mem.Allocator, subcommand: []const u8, args: []const []const u8) !Parsed {
    var out = Parsed{};
    errdefer out.deinit(allocator);

    // `--layout` is a value flag for the layout actions and a boolean for
    // `list-tabs` (`-l/--layout` includes layout info).
    const layout_flag_takes_value = !std.mem.eql(u8, subcommand, "list-tabs");

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const tok = args[i];
        if (std.mem.eql(u8, tok, "--")) {
            out.rest = args[i + 1 ..];
            break;
        }
        if (std.mem.startsWith(u8, tok, "--")) {
            const eq = std.mem.indexOfScalar(u8, tok, '=');
            const name = if (eq) |e| tok[2..e] else tok[2..];
            const inline_val: ?[]const u8 = if (eq) |e| tok[e + 1 ..] else null;
            if (!isKnownFlag(name)) return ParseError.UnknownOption;

            const takes_value = if (std.mem.eql(u8, name, "layout"))
                layout_flag_takes_value // `-l/--layout` is boolean for list-tabs
            else if (isOptionalBoolFlag(name))
                false
            else
                flagTakesValue(name);
            if (takes_value) {
                const v = inline_val orelse blk: {
                    if (i + 1 >= args.len) return ParseError.MissingArgument;
                    i += 1;
                    break :blk args[i];
                };
                try out.flags.put(allocator, name, v);
            } else if (isOptionalBoolFlag(name)) {
                // `--pinned`/`--borderless` may be used bare or with a value.
                const v = inline_val orelse blk: {
                    if (i + 1 < args.len) {
                        if (parseBoolLiteral(args[i + 1]) != null) {
                            i += 1;
                            break :blk args[i];
                        }
                    }
                    break :blk "true";
                };
                try out.flags.put(allocator, name, v);
            } else {
                try out.flags.put(allocator, name, inline_val orelse "true");
            }
            continue;
        }
        if (tok.len > 1 and tok[0] == '-') {
            const name = shortFlagName(subcommand, tok[1..]) orelse return ParseError.UnknownOption;
            if (std.mem.eql(u8, name, "layout") and !layout_flag_takes_value) {
                try out.flags.put(allocator, name, "true");
                continue;
            }
            if (flagTakesValue(name)) {
                if (i + 1 >= args.len) return ParseError.MissingArgument;
                i += 1;
                try out.flags.put(allocator, name, args[i]);
            } else if (isOptionalBoolFlag(name)) {
                if (i + 1 < args.len and parseBoolLiteral(args[i + 1]) != null) {
                    i += 1;
                    try out.flags.put(allocator, name, args[i]);
                } else {
                    try out.flags.put(allocator, name, "true");
                }
            } else {
                try out.flags.put(allocator, name, "true");
            }
            continue;
        }
        try out.positionals.append(allocator, tok);
    }
    return out;
}

// ---------------------------------------------------------------------------
// Value parsing helpers
// ---------------------------------------------------------------------------

/// Parse `terminal_1`, `plugin_2` or a bare integer.
pub fn parsePaneId(value: []const u8) ?PaneId {
    if (std.mem.startsWith(u8, value, "terminal_")) {
        const n = std.fmt.parseInt(u32, value["terminal_".len..], 10) catch return null;
        return .{ .terminal = n };
    }
    if (std.mem.startsWith(u8, value, "plugin_")) {
        const n = std.fmt.parseInt(u32, value["plugin_".len..], 10) catch return null;
        return .{ .plugin = n };
    }
    const n = std.fmt.parseInt(u32, value, 10) catch return null;
    return .{ .terminal = n };
}

fn parseDirection(value: []const u8) ?Direction {
    if (std.mem.eql(u8, value, "left")) return .left;
    if (std.mem.eql(u8, value, "right")) return .right;
    if (std.mem.eql(u8, value, "up")) return .up;
    if (std.mem.eql(u8, value, "down")) return .down;
    return null;
}

fn parseInputMode(value: []const u8) ?data.InputMode {
    // zeg accepts lower-case and CamelCase (`entersearch`, `EnterSearch`,
    // `Entersearch`, ...); compare in lower case. The internal snake_case
    // spellings are accepted too.
    var buf: [16]u8 = undefined;
    if (value.len > buf.len) return null;
    const mode = blk: {
        for (value, 0..) |ch, i| buf[i] = std.ascii.toLower(ch);
        break :blk buf[0..value.len];
    };
    if (std.mem.eql(u8, mode, "normal")) return .normal;
    if (std.mem.eql(u8, mode, "locked")) return .locked;
    if (std.mem.eql(u8, mode, "resize")) return .resize;
    if (std.mem.eql(u8, mode, "pane")) return .pane;
    if (std.mem.eql(u8, mode, "tab")) return .tab;
    if (std.mem.eql(u8, mode, "scroll")) return .scroll;
    if (std.mem.eql(u8, mode, "entersearch") or std.mem.eql(u8, mode, "enter_search")) return .enter_search;
    if (std.mem.eql(u8, mode, "search")) return .search;
    if (std.mem.eql(u8, mode, "renametab") or std.mem.eql(u8, mode, "rename_tab")) return .rename_tab;
    if (std.mem.eql(u8, mode, "renamepane") or std.mem.eql(u8, mode, "rename_pane")) return .rename_pane;
    if (std.mem.eql(u8, mode, "session")) return .session;
    if (std.mem.eql(u8, mode, "move")) return .move;
    if (std.mem.eql(u8, mode, "prompt")) return .prompt;
    if (std.mem.eql(u8, mode, "tmux")) return .tmux;
    return null;
}

fn positional(p: *const Parsed, index: usize) ?[]const u8 {
    if (index >= p.positionals.items.len) return null;
    return p.positionals.items[index];
}

fn requiredPositional(p: *const Parsed, index: usize) ParseError![]const u8 {
    return positional(p, index) orelse ParseError.MissingArgument;
}

fn paneIdFlag(p: *const Parsed) ParseError!?PaneId {
    const raw = p.get("pane-id") orelse return null;
    return parsePaneId(raw) orelse ParseError.InvalidArgument;
}

fn tabIdFlag(p: *const Parsed) ParseError!?usize {
    const raw = p.get("tab-id") orelse return null;
    return std.fmt.parseInt(usize, raw, 10) catch ParseError.InvalidArgument;
}

fn directionFlag(p: *const Parsed) ParseError!?Direction {
    const raw = p.get("direction") orelse return null;
    return parseDirection(raw) orelse ParseError.InvalidArgument;
}

// ---------------------------------------------------------------------------
// Key serialization (send-keys)
// ---------------------------------------------------------------------------

/// Serialize one key description (e.g. `Enter`, `Ctrl a`, `Alt Shift b`) into
/// terminal bytes. Kitty keyboard protocol encoding is not implemented; plain
/// xterm sequences are used instead.
pub fn keyStringToBytes(allocator: std.mem.Allocator, key_str: []const u8) ![]u8 {
    const key = keybinds.Keybinds.keyFromString(key_str);
    const ctrl = key.key_modifiers.contains(.ctrl);
    const alt = key.key_modifiers.contains(.alt);
    const shift = key.key_modifiers.contains(.shift);

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    if (alt) try buf.append(allocator, 0x1b);

    switch (key.bare_key) {
        .char => |c| {
            if (ctrl and c >= 'a' and c <= 'z') {
                try buf.append(allocator, @intCast(c - 'a' + 1));
            } else if (ctrl and c == ' ') {
                try buf.append(allocator, 0);
            } else if (shift and c >= 'a' and c <= 'z') {
                try buf.append(allocator, @intCast(c - 'a' + 'A'));
            } else {
                var tmp: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(c, &tmp) catch 0;
                try buf.appendSlice(allocator, tmp[0..len]);
            }
        },
        .enter => try buf.append(allocator, '\r'),
        .tab => {
            if (shift) try buf.appendSlice(allocator, "\x1b[Z") else try buf.append(allocator, '\t');
        },
        .esc => try buf.append(allocator, 0x1b),
        .backspace => try buf.append(allocator, 0x7f),
        .delete => try buf.appendSlice(allocator, "\x1b[3~"),
        .insert => try buf.appendSlice(allocator, "\x1b[2~"),
        .home => try buf.appendSlice(allocator, "\x1b[H"),
        .end => try buf.appendSlice(allocator, "\x1b[F"),
        .page_up => try buf.appendSlice(allocator, "\x1b[5~"),
        .page_down => try buf.appendSlice(allocator, "\x1b[6~"),
        .left => try buf.appendSlice(allocator, "\x1b[D"),
        .right => try buf.appendSlice(allocator, "\x1b[C"),
        .up => try buf.appendSlice(allocator, "\x1b[A"),
        .down => try buf.appendSlice(allocator, "\x1b[B"),
        .f => |n| {
            if (n >= 1 and n <= 4) {
                const seq = switch (n) {
                    1 => "\x1bOP",
                    2 => "\x1bOQ",
                    3 => "\x1bOR",
                    else => "\x1bOS",
                };
                try buf.appendSlice(allocator, seq);
            } else {
                const seq = try std.fmt.allocPrint(allocator, "\x1b[{d}~", .{@as(u32, n) + 10});
                defer allocator.free(seq);
                try buf.appendSlice(allocator, seq);
            }
        },
        else => {},
    }
    return buf.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Action mapping
// ---------------------------------------------------------------------------

/// Parse a clap-style `zeg action` invocation.
/// Returns `null` when `args` does not start with a supported subcommand
/// (the caller then falls back to the colon syntax).
pub fn parse(allocator: std.mem.Allocator, args: []const []const u8) !?Action {
    if (args.len == 0) return null;
    const sub = args[0];
    var p = parseTokens(allocator, sub, args[1..]) catch |err| return err;
    defer p.deinit(allocator);

    if (std.mem.eql(u8, sub, "write")) {
        const bytes = try requiredPositional(&p, 0);
        if (try paneIdFlag(&p)) |pid| return Action{ .write_to_pane_id = .{ .pane_id = pid, .bytes = bytes } };
        return Action{ .write = .{ .bytes = bytes } };
    }
    if (std.mem.eql(u8, sub, "write-chars")) {
        const chars = try requiredPositional(&p, 0);
        if (try paneIdFlag(&p)) |pid| return Action{ .write_chars_to_pane_id = .{ .pane_id = pid, .chars = chars } };
        return Action{ .write_chars = .{ .chars = chars } };
    }
    if (std.mem.eql(u8, sub, "paste")) {
        const chars = try requiredPositional(&p, 0);
        return Action{ .paste = .{ .chars = chars, .pane_id = try paneIdFlag(&p) } };
    }
    if (std.mem.eql(u8, sub, "send-keys")) {
        // Each positional is one key description ("Ctrl a", "Enter", ...).
        var all: std.ArrayList(u8) = .empty;
        defer all.deinit(allocator);
        for (p.positionals.items) |key_str| {
            const bytes = keyStringToBytes(allocator, key_str) catch continue;
            defer allocator.free(bytes);
            try all.appendSlice(allocator, bytes);
        }
        const bytes = try allocator.dupe(u8, all.items);
        if (try paneIdFlag(&p)) |pid| return Action{ .write_to_pane_id = .{ .pane_id = pid, .bytes = bytes } };
        return Action{ .write = .{ .bytes = bytes } };
    }
    if (std.mem.eql(u8, sub, "resize")) {
        const resize_str = try requiredPositional(&p, 0);
        const resize: data.Resize = if (std.mem.eql(u8, resize_str, "increase"))
            .increase
        else if (std.mem.eql(u8, resize_str, "decrease"))
            .decrease
        else
            return ParseError.InvalidArgument;
        const dir = if (positional(&p, 1)) |d| (parseDirection(d) orelse return ParseError.InvalidArgument) else null;
        if (try paneIdFlag(&p)) |pid| {
            return Action{ .resize_by_pane_id = .{ .pane_id = pid, .resize = resize, .direction = dir } };
        }
        return Action{ .resize = .{ .resize = resize, .direction = dir } };
    }
    if (std.mem.eql(u8, sub, "focus-next-pane")) return Action.focus_next_pane;
    if (std.mem.eql(u8, sub, "focus-previous-pane")) return Action.focus_previous_pane;
    if (std.mem.eql(u8, sub, "focus-pane-id")) {
        const raw = try requiredPositional(&p, 0);
        const pid = parsePaneId(raw) orelse return ParseError.InvalidArgument;
        return Action{ .focus_pane_by_pane_id = .{ .pane_id = pid } };
    }
    if (std.mem.eql(u8, sub, "move-focus") or std.mem.eql(u8, sub, "move-focus-or-tab")) {
        const raw = p.get("direction") orelse try requiredPositional(&p, 0);
        const dir = parseDirection(raw) orelse return ParseError.InvalidArgument;
        if (std.mem.eql(u8, sub, "move-focus")) return Action{ .move_focus = .{ .direction = dir } };
        return Action{ .move_focus_or_tab = .{ .direction = dir } };
    }
    if (std.mem.eql(u8, sub, "move-pane")) {
        const raw = p.get("direction") orelse positional(&p, 0);
        const dir: ?Direction = if (raw) |r| (parseDirection(r) orelse return ParseError.InvalidArgument) else null;
        if (try paneIdFlag(&p)) |pid| {
            return Action{ .move_pane_by_pane_id = .{ .pane_id = pid, .direction = dir } };
        }
        return Action{ .move_pane = .{ .direction = dir } };
    }
    if (std.mem.eql(u8, sub, "move-pane-backwards")) {
        if (try paneIdFlag(&p)) |pid| return Action{ .move_pane_backwards_by_pane_id = .{ .pane_id = pid } };
        return Action.move_pane_backwards;
    }
    if (std.mem.eql(u8, sub, "clear")) {
        if (try paneIdFlag(&p)) |pid| return Action{ .clear_screen_by_pane_id = .{ .pane_id = pid } };
        return Action.clear_screen;
    }
    if (std.mem.eql(u8, sub, "dump-screen")) {
        const path = positional(&p, 0) orelse p.get("path");
        return Action{ .dump_screen = .{
            .file_path = path,
            .include_scrollback = p.has("full"),
            .pane_id = try paneIdFlag(&p),
            .dump_to_stdout = path == null,
            .ansi = p.has("ansi"),
        } };
    }
    if (std.mem.eql(u8, sub, "dump-layout")) return Action.dump_layout;
    if (std.mem.eql(u8, sub, "save-session")) return Action.save_session;
    // Scrolling actions: with --pane-id they target that pane (without moving
    // focus), otherwise they act on the focused pane.
    const ScrollKind = enum { up, down, to_top, to_bottom, page_up, page_down, half_up, half_down };
    const scroll_kinds = [_]struct { name: []const u8, kind: ScrollKind }{
        .{ .name = "scroll-up", .kind = .up },
        .{ .name = "scroll-down", .kind = .down },
        .{ .name = "scroll-to-top", .kind = .to_top },
        .{ .name = "scroll-to-bottom", .kind = .to_bottom },
        .{ .name = "page-scroll-up", .kind = .page_up },
        .{ .name = "page-scroll-down", .kind = .page_down },
        .{ .name = "half-page-scroll-up", .kind = .half_up },
        .{ .name = "half-page-scroll-down", .kind = .half_down },
    };
    for (scroll_kinds) |sk| {
        if (!std.mem.eql(u8, sub, sk.name)) continue;
        const pid = try paneIdFlag(&p);
        return switch (sk.kind) {
            .up => if (pid) |id| Action{ .scroll_up_by_pane_id = .{ .pane_id = id } } else Action.scroll_up,
            .down => if (pid) |id| Action{ .scroll_down_by_pane_id = .{ .pane_id = id } } else Action.scroll_down,
            .to_top => if (pid) |id| Action{ .scroll_to_top_by_pane_id = .{ .pane_id = id } } else Action.scroll_to_top,
            .to_bottom => if (pid) |id| Action{ .scroll_to_bottom_by_pane_id = .{ .pane_id = id } } else Action.scroll_to_bottom,
            .page_up => if (pid) |id| Action{ .page_scroll_up_by_pane_id = .{ .pane_id = id } } else Action.page_scroll_up,
            .page_down => if (pid) |id| Action{ .page_scroll_down_by_pane_id = .{ .pane_id = id } } else Action.page_scroll_down,
            .half_up => if (pid) |id| Action{ .half_page_scroll_up_by_pane_id = .{ .pane_id = id } } else Action.half_page_scroll_up,
            .half_down => if (pid) |id| Action{ .half_page_scroll_down_by_pane_id = .{ .pane_id = id } } else Action.half_page_scroll_down,
        };
    }
    if (std.mem.eql(u8, sub, "toggle-fullscreen")) {
        if (try paneIdFlag(&p)) |pid| return Action{ .toggle_fullscreen_by_pane_id = .{ .pane_id = pid } };
        return Action.toggle_focus_fullscreen;
    }
    if (std.mem.eql(u8, sub, "toggle-pane-frames")) return Action.toggle_pane_frames;
    if (std.mem.eql(u8, sub, "toggle-active-sync-tab")) {
        if (try tabIdFlag(&p)) |id| return Action{ .toggle_active_sync_tab_by_tab_id = .{ .id = id } };
        return Action.toggle_active_sync_tab;
    }
    if (std.mem.eql(u8, sub, "new-pane")) return try parseNewPane(allocator, &p);
    if (std.mem.eql(u8, sub, "edit")) return try parseEdit(allocator, &p);
    if (std.mem.eql(u8, sub, "switch-mode")) {
        const raw = p.get("mode") orelse try requiredPositional(&p, 0);
        return Action{ .switch_to_mode = .{ .input_mode = parseInputMode(raw) orelse return ParseError.InvalidArgument } };
    }
    if (std.mem.eql(u8, sub, "toggle-pane-embed-or-floating")) {
        if (try paneIdFlag(&p)) |pid| return Action{ .toggle_pane_embed_or_floating_by_pane_id = .{ .pane_id = pid } };
        return Action.toggle_pane_embed_or_floating;
    }
    if (std.mem.eql(u8, sub, "toggle-floating-panes")) {
        if (try tabIdFlag(&p)) |id| return Action{ .toggle_floating_panes_by_tab_id = .{ .id = id } };
        return Action.toggle_floating_panes;
    }
    if (std.mem.eql(u8, sub, "show-floating-panes")) return Action{ .show_floating_panes = .{ .tab_id = try tabIdFlag(&p) } };
    if (std.mem.eql(u8, sub, "hide-floating-panes")) return Action{ .hide_floating_panes = .{ .tab_id = try tabIdFlag(&p) } };
    if (std.mem.eql(u8, sub, "are-floating-panes-visible")) return Action{ .are_floating_panes_visible = .{ .tab_id = try tabIdFlag(&p) } };
    if (std.mem.eql(u8, sub, "close-pane")) {
        if (try paneIdFlag(&p)) |pid| return Action{ .close_focus_by_pane_id = .{ .pane_id = pid } };
        return Action.close_focus;
    }
    if (std.mem.eql(u8, sub, "rename-pane")) {
        const name = try requiredPositional(&p, 0);
        const pid = (try paneIdFlag(&p)) orelse return ParseError.MissingArgument; // --pane-id is required
        return Action{ .rename_pane_by_pane_id = .{ .pane_id = pid, .name = name } };
    }
    if (std.mem.eql(u8, sub, "undo-rename-pane")) {
        if (try paneIdFlag(&p)) |pid| return Action{ .undo_rename_pane_by_pane_id = .{ .pane_id = pid } };
        return Action.undo_rename_pane;
    }
    if (std.mem.eql(u8, sub, "go-to-next-tab")) return Action.go_to_next_tab;
    if (std.mem.eql(u8, sub, "go-to-previous-tab")) return Action.go_to_previous_tab;
    if (std.mem.eql(u8, sub, "close-tab")) {
        if (try tabIdFlag(&p)) |id| return Action{ .close_tab_by_id = .{ .id = id } };
        return Action.close_tab;
    }
    if (std.mem.eql(u8, sub, "go-to-tab")) {
        const raw = try requiredPositional(&p, 0);
        return Action{ .go_to_tab = .{ .index = std.fmt.parseInt(u32, raw, 10) catch return ParseError.InvalidArgument } };
    }
    if (std.mem.eql(u8, sub, "go-to-tab-by-id")) {
        const raw = try requiredPositional(&p, 0);
        return Action{ .go_to_tab_by_id = .{ .id = std.fmt.parseInt(u64, raw, 10) catch return ParseError.InvalidArgument } };
    }
    if (std.mem.eql(u8, sub, "close-tab-by-id")) {
        const raw = try requiredPositional(&p, 0);
        return Action{ .close_tab_by_id = .{ .id = std.fmt.parseInt(u64, raw, 10) catch return ParseError.InvalidArgument } };
    }
    if (std.mem.eql(u8, sub, "rename-tab-by-id")) {
        const id_raw = try requiredPositional(&p, 0);
        const name = try requiredPositional(&p, 1);
        return Action{ .rename_tab_by_id = .{
            .id = std.fmt.parseInt(u64, id_raw, 10) catch return ParseError.InvalidArgument,
            .name = name,
        } };
    }
    if (std.mem.eql(u8, sub, "go-to-tab-name")) {
        const name = try requiredPositional(&p, 0);
        return Action{ .go_to_tab_name = .{ .name = name, .create = p.has("create") } };
    }
    if (std.mem.eql(u8, sub, "rename-tab")) {
        const name = try requiredPositional(&p, 0);
        // Without --tab-id zeg starts an interactive rename; the CLI
        // protocol has no multi-action message, so require the tab id.
        const id = (try tabIdFlag(&p)) orelse return ParseError.MissingArgument;
        return Action{ .rename_tab_by_id = .{ .id = id, .name = name } };
    }
    if (std.mem.eql(u8, sub, "undo-rename-tab")) {
        if (try tabIdFlag(&p)) |id| return Action{ .undo_rename_tab_by_tab_id = .{ .id = id } };
        return Action.undo_rename_tab;
    }
    if (std.mem.eql(u8, sub, "new-tab")) {
        // zeg's layout/initial-plugin flags are not wired up in zeg yet:
        // fail loudly rather than silently creating a default tab.
        if (p.get("layout") != null or p.get("layout-string") != null or
            p.get("layout-dir") != null or p.get("initial-plugin") != null)
        {
            return ParseError.UnsupportedAction;
        }
        const command: ?[]const u8 = if (p.rest.len > 0) p.rest[0] else positional(&p, 0);
        const cmd_args: []const []const u8 = if (p.rest.len > 1) p.rest[1..] else &.{};
        var initial: []const ipc.common.CommandOrPlugin = &.{};
        if (command) |c| {
            const cmds = try allocator.alloc(ipc.common.CommandOrPlugin, 1);
            cmds[0] = .{ .command = .{
                .command = c,
                .args = cmd_args,
                .cwd = p.get("cwd"),
                .hold_on_close = !p.has("close-on-exit"),
            } };
            initial = cmds;
        }
        return Action{ .new_tab = .{
            .tab_name = p.get("name"),
            .cwd = p.get("cwd"),
            .should_change_focus_to_new_tab = true,
            .initial_panes = initial,
            .first_pane_unblock_condition = if (p.has("block-until-exit-success"))
                .on_exit_success
            else if (p.has("block-until-exit-failure"))
                .on_exit_failure
            else if (p.has("block-until-exit"))
                .on_any_exit
            else
                null,
        } };
    }
    if (std.mem.eql(u8, sub, "move-tab")) {
        const raw = p.get("direction") orelse try requiredPositional(&p, 0);
        const dir = parseDirection(raw) orelse return ParseError.InvalidArgument;
        if (try tabIdFlag(&p)) |id| return Action{ .move_tab_by_tab_id = .{ .id = id, .direction = dir } };
        return Action{ .move_tab = .{ .direction = dir } };
    }
    if (std.mem.eql(u8, sub, "previous-swap-layout")) {
        if (try tabIdFlag(&p)) |id| return Action{ .previous_swap_layout_by_tab_id = .{ .id = id } };
        return Action.previous_swap_layout;
    }
    if (std.mem.eql(u8, sub, "next-swap-layout")) {
        if (try tabIdFlag(&p)) |id| return Action{ .next_swap_layout_by_tab_id = .{ .id = id } };
        return Action.next_swap_layout;
    }
    if (std.mem.eql(u8, sub, "query-tab-names")) return Action.query_tab_names;
    if (std.mem.eql(u8, sub, "list-clients")) return Action.list_clients;
    if (std.mem.eql(u8, sub, "list-panes")) return Action{ .list_panes = .{
        .show_tab = p.has("tab"),
        .show_command = p.has("command"),
        .show_state = p.has("state"),
        .show_geometry = p.has("geometry"),
        .show_all = p.has("all"),
        .output_json = p.has("json"),
    } };
    if (std.mem.eql(u8, sub, "list-tabs")) return Action{ .list_tabs = .{
        .show_state = p.has("state"),
        .show_dimensions = p.has("dimensions"),
        .show_panes = p.has("panes"),
        .show_layout = p.has("layout"),
        .show_all = p.has("all"),
        .output_json = p.has("json"),
    } };
    if (std.mem.eql(u8, sub, "current-tab-info")) return Action{ .current_tab_info = .{ .output_json = p.has("json") } };
    if (std.mem.eql(u8, sub, "toggle-pane-pinned")) {
        if (try paneIdFlag(&p)) |pid| return Action{ .toggle_pane_pinned_by_pane_id = .{ .pane_id = pid } };
        return Action.toggle_pane_pinned;
    }
    if (std.mem.eql(u8, sub, "stack-panes")) {
        var ids: std.ArrayList(PaneId) = .empty;
        errdefer ids.deinit(allocator);
        const raw_ids = if (p.rest.len > 0) p.rest else p.positionals.items;
        for (raw_ids) |raw| {
            try ids.append(allocator, parsePaneId(raw) orelse return ParseError.InvalidArgument);
        }
        return Action{ .stack_panes = .{ .pane_ids = try ids.toOwnedSlice(allocator) } };
    }
    if (std.mem.eql(u8, sub, "toggle-pane-borderless")) {
        const raw = p.get("pane-id") orelse try requiredPositional(&p, 0);
        return Action{ .toggle_pane_borderless = .{ .pane_id = parsePaneId(raw) orelse return ParseError.InvalidArgument } };
    }
    if (std.mem.eql(u8, sub, "set-pane-borderless")) {
        const raw = p.get("pane-id") orelse try requiredPositional(&p, 0);
        const borderless = if (p.get("borderless")) |v| (parseBoolLiteral(v) orelse true) else true;
        return Action{ .set_pane_borderless = .{
            .pane_id = parsePaneId(raw) orelse return ParseError.InvalidArgument,
            .borderless = borderless,
        } };
    }
    if (std.mem.eql(u8, sub, "change-floating-pane-coordinates") or
        std.mem.eql(u8, sub, "edit-scrollback") or
        std.mem.eql(u8, sub, "override-layout"))
    {
        // These zeg actions have no zeg implementation yet. Error out
        // instead of silently sending a no-op (see `zeg help action`).
        return ParseError.UnsupportedAction;
    }
    if (std.mem.eql(u8, sub, "set-pane-color")) {
        const pid = (try paneIdFlag(&p)) orelse return ParseError.MissingArgument;
        // `--reset` clears the overrides (empty fg/bg = terminal defaults).
        if (p.has("reset")) return Action{ .set_pane_color = .{ .pane_id = pid, .fg = null, .bg = null } };
        return Action{ .set_pane_color = .{ .pane_id = pid, .fg = p.get("fg"), .bg = p.get("bg") } };
    }
    if (std.mem.eql(u8, sub, "detach")) return Action.detach;
    if (std.mem.eql(u8, sub, "set-dark-theme")) return Action.set_dark_theme;
    if (std.mem.eql(u8, sub, "set-light-theme")) return Action.set_light_theme;
    if (std.mem.eql(u8, sub, "toggle-theme")) return Action.toggle_theme;
    if (std.mem.eql(u8, sub, "toggle-explorer")) return Action.toggle_explorer;
    if (std.mem.eql(u8, sub, "rename-session")) {
        return Action{ .rename_session = .{ .name = try requiredPositional(&p, 0) } };
    }
    if (std.mem.eql(u8, sub, "switch-session")) {
        // Only the session name is implemented (each session has its own
        // socket); reject the remainder instead of dropping it silently.
        if (p.get("tab-position") != null or p.get("pane-id") != null or
            p.get("layout") != null or p.get("layout-string") != null or
            p.get("layout-dir") != null or p.get("cwd") != null)
        {
            return ParseError.UnsupportedAction;
        }
        return Action{ .switch_session = .{ .name = try requiredPositional(&p, 0) } };
    }
    if (std.mem.eql(u8, sub, "start-or-reload-plugin")) {
        const url = try requiredPositional(&p, 0);
        return Action{ .start_or_reload_plugin = .{ .plugin = try pluginRef(allocator, url, p.get("configuration"), null) } };
    }
    if (std.mem.eql(u8, sub, "launch-plugin") or std.mem.eql(u8, sub, "launch-or-focus-plugin")) {
        const url = try requiredPositional(&p, 0);
        const plugin = try pluginRef(allocator, url, p.get("configuration"), p.get("cwd"));
        if (std.mem.eql(u8, sub, "launch-plugin")) {
            return Action{ .launch_plugin = .{
                .plugin = plugin,
                .should_float = p.has("floating"),
                .should_open_in_place = p.has("in-place"),
                .close_replaced_pane = p.has("close-replaced-pane"),
                .skip_cache = p.has("skip-plugin-cache") or p.has("skip-cache"),
                .cwd = p.get("cwd"),
                .tab_id = try tabIdFlag(&p),
            } };
        }
        return Action{ .launch_or_focus_plugin = .{
            .plugin = plugin,
            .should_float = p.has("floating"),
            .move_to_focused_tab = p.has("move-to-focused-tab"),
            .should_open_in_place = p.has("in-place"),
            .close_replaced_pane = p.has("close-replaced-pane"),
            .skip_cache = p.has("skip-plugin-cache") or p.has("skip-cache"),
            .tab_id = try tabIdFlag(&p),
        } };
    }
    if (std.mem.eql(u8, sub, "pipe")) {
        const payload = p.get("payload") orelse
            (if (p.rest.len > 0) p.rest[0] else positional(&p, 0));
        const pipe_name = p.get("name");
        return Action{ .cli_pipe = .{
            .pipe_id = pipe_name orelse "",
            .name = pipe_name,
            .payload = payload,
            .args = parseConfigurationEntries(allocator, p.get("args")) catch &.{},
            .plugin = p.get("plugin"),
            .configuration = parseConfigurationEntries(allocator, p.get("plugin-configuration")) catch &.{},
            .launch_new = p.has("force-launch-plugin"),
            .skip_cache = p.has("skip-plugin-cache"),
            .floating = if (p.get("floating-plugin")) |v| parseBoolLiteral(v) else null,
            .in_place = if (p.get("in-place-plugin")) |v| parseBoolLiteral(v) else null,
            .cwd = p.get("plugin-cwd"),
            .pane_title = p.get("plugin-title"),
        } };
    }

    // Not a clap-style action we handle: let the caller fall back to the
    // colon syntax (`zeg action go_to_tab:2`).
    return null;
}

// ---------------------------------------------------------------------------
// Helpers for complex actions
// ---------------------------------------------------------------------------

fn coordFlag(p: *const Parsed, name: []const u8) !?ipc.common.FloatingCoordinate {
    const raw = p.get(name) orelse return null;
    if (std.mem.endsWith(u8, raw, "%")) {
        const pct = std.fmt.parseFloat(f32, raw[0 .. raw.len - 1]) catch return ParseError.InvalidArgument;
        return .{ .percent = pct };
    }
    return .{ .fixed = std.fmt.parseInt(u32, raw, 10) catch return ParseError.InvalidArgument };
}

fn parseConfigurationEntries(allocator: std.mem.Allocator, json: ?[]const u8) ![]const ipc.common.StringMapEntry {
    const js = json orelse return &.{};
    if (js.len == 0) return &.{};
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, js, .{}) catch return &.{};
    defer parsed.deinit();
    if (parsed.value != .object) return &.{};
    var entries: std.ArrayList(ipc.common.StringMapEntry) = .empty;
    var it = parsed.value.object.iterator();
    while (it.next()) |kv| {
        const key = try allocator.dupe(u8, kv.key_ptr.*);
        const value: []const u8 = switch (kv.value_ptr.*) {
            .string => |s| try allocator.dupe(u8, s),
            .integer => |n| try std.fmt.allocPrint(allocator, "{d}", .{n}),
            .float => |f| try std.fmt.allocPrint(allocator, "{d}", .{f}),
            .bool => |b| try allocator.dupe(u8, if (b) "true" else "false"),
            else => try allocator.dupe(u8, ""),
        };
        try entries.append(allocator, .{ .key = key, .value = value });
    }
    return entries.toOwnedSlice(allocator);
}

/// Build a RunPluginOrAlias from a location string (built-in tag, `file:` or
/// a URL). Aliases are resolved server-side.
fn pluginRef(
    allocator: std.mem.Allocator,
    location: []const u8,
    configuration: ?[]const u8,
    cwd: ?[]const u8,
) !ipc.common.RunPluginOrAlias {
    const is_http = std.mem.startsWith(u8, location, "https://") or std.mem.startsWith(u8, location, "http://");
    const is_file = std.mem.startsWith(u8, location, "file:");
    const config = try parseConfigurationEntries(allocator, configuration);
    return .{ .plugin = .{
        .location = .{
            .location_type = if (is_http)
                .remote
            else if (is_file)
                .file
            else
                .zeg,
            .file_path = if (is_file) location["file:".len..] else null,
            .zeg_tag = if (!is_http and !is_file) .{ .tag = location } else null,
            .remote_url = if (is_http) location else null,
        },
        .configuration = .{ .configuration = config },
        .initial_cwd = cwd,
    } };
}

fn parseNewPane(allocator: std.mem.Allocator, p: *const Parsed) ParseError!?Action {
    // `new-pane --plugin` is a zeg feature that zeg does not implement;
    // `launch-plugin`/`zeg plugin` are the supported entry points.
    if (p.get("plugin") != null) return ParseError.UnsupportedAction;
    const command: ?[]const u8 = if (p.rest.len > 0) p.rest[0] else positional(p, 0);
    const cmd_args: []const []const u8 = if (p.rest.len > 1) p.rest[1..] else &.{};
    const dir = try directionFlag(p);
    const run_cmd: ?ipc.common.RunCommandAction = if (command) |c| .{
        .command = c,
        .args = cmd_args,
        .cwd = p.get("cwd"),
        .direction = dir,
        .hold_on_close = !p.has("close-on-exit"),
        .hold_on_start = p.has("start-suspended"),
    } else null;
    const name = p.get("name");
    const near = p.has("near-current-pane");
    const tab_id = try tabIdFlag(p);
    const close_replaced = p.has("close-replaced-pane");
    var coords: ?ipc.common.FloatingPaneCoordinates = null;
    if (p.get("x") != null or p.get("y") != null or p.get("width") != null or p.get("height") != null or
        p.get("pinned") != null or p.get("borderless") != null)
    {
        coords = .{
            .x = try coordFlag(p, "x"),
            .y = try coordFlag(p, "y"),
            .width = try coordFlag(p, "width"),
            .height = try coordFlag(p, "height"),
            .pinned = if (p.get("pinned")) |v| (parseBoolLiteral(v) orelse true) else null,
            .borderless = if (p.get("borderless")) |v| (parseBoolLiteral(v) orelse true) else null,
        };
    }
    const blocking = p.has("blocking") or p.has("block-until-closes") or
        p.has("block-until-exit-success") or p.has("block-until-exit-failure") or p.has("block-until-exit");
    if (blocking) {
        return Action{ .new_blocking_pane = .{
            .placement = if (p.has("floating"))
                .{ .floating = coords orelse .{} }
            else if (p.has("in-place"))
                .{ .in_place = .{ .pane_id_to_replace = null, .close_replaced_pane = close_replaced, .borderless = if (coords) |c| c.borderless else null } }
            else if (p.has("stacked"))
                .{ .stacked_with_options = .{ .pane_id_to_stack_under = null, .borderless = if (coords) |c| c.borderless else null } }
            else
                .{ .tiled_with_options = .{ .direction = dir, .borderless = if (coords) |c| c.borderless else null } },
            .pane_name = name,
            .command = run_cmd,
            .unblock_condition = if (p.has("block-until-exit-success"))
                .on_exit_success
            else if (p.has("block-until-exit-failure"))
                .on_exit_failure
            else
                .on_any_exit,
            .near_current_pane = near,
            .tab_id = tab_id,
        } };
    }
    if (p.has("floating")) {
        return Action{ .new_floating_pane = .{
            .command = run_cmd,
            .pane_name = name,
            .coordinates = coords,
            .near_current_pane = near,
            .tab_id = tab_id,
        } };
    }
    if (p.has("in-place")) {
        return Action{ .new_in_place_pane = .{
            .command = run_cmd,
            .pane_name = name,
            .near_current_pane = near,
            .close_replaced_pane = close_replaced,
            .tab_id = tab_id,
        } };
    }
    if (p.has("stacked")) {
        return Action{ .new_stacked_pane = .{
            .command = run_cmd,
            .pane_name = name,
            .near_current_pane = near,
            .tab_id = tab_id,
        } };
    }
    _ = allocator;
    return Action{ .new_tiled_pane = .{
        .direction = dir,
        .command = run_cmd,
        .pane_name = name,
        .near_current_pane = near,
        .borderless = if (coords) |c| c.borderless else null,
        .tab_id = tab_id,
    } };
}

fn parseEdit(_: std.mem.Allocator, p: *const Parsed) ParseError!?Action {
    // `zeg edit` titles the pane "<Program>: <file>" (e.g. "Vim: x") and
    // zeg's edit action has no --name; reject it instead of ignoring it.
    if (p.get("name") != null) return ParseError.UnknownOption;
    const file = try requiredPositional(p, 0);
    const dir = try directionFlag(p);
    var coords: ?ipc.common.FloatingPaneCoordinates = null;
    if (p.get("x") != null or p.get("y") != null or p.get("width") != null or p.get("height") != null or
        p.get("pinned") != null or p.get("borderless") != null)
    {
        coords = .{
            .x = try coordFlag(p, "x"),
            .y = try coordFlag(p, "y"),
            .width = try coordFlag(p, "width"),
            .height = try coordFlag(p, "height"),
            .pinned = if (p.get("pinned")) |v| (parseBoolLiteral(v) orelse true) else null,
            .borderless = if (p.get("borderless")) |v| (parseBoolLiteral(v) orelse true) else null,
        };
    }
    return Action{ .edit_file = .{
        .payload = .{
            .file_to_open = file,
            .line_number = if (p.get("line-number")) |v| std.fmt.parseInt(u32, v, 10) catch return ParseError.InvalidArgument else null,
            .cwd = p.get("cwd"),
        },
        .direction = dir,
        .floating = p.has("floating"),
        .in_place = p.has("in-place") or p.has("stacked"),
        .close_replaced_pane = p.has("close-replaced-pane"),
        .start_suppressed = p.has("start-suspended"),
        .coordinates = coords,
        .near_current_pane = p.has("near-current-pane"),
        .tab_id = try tabIdFlag(p),
        .target_role = p.get("target-role"),
    } };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "zeg utils cli_action parse write-chars" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "write-chars", "hello" };
    const action = (try parse(allocator, &args)).?;
    try std.testing.expect(action == .write_chars);
    try std.testing.expectEqualStrings("hello", action.write_chars.chars);
}

test "zeg utils cli_action parse write-chars pane id" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "write-chars", "hello", "--pane-id", "terminal_3" };
    const action = (try parse(allocator, &args)).?;
    try std.testing.expect(action == .write_chars_to_pane_id);
    try std.testing.expectEqual(@as(u32, 3), action.write_chars_to_pane_id.pane_id.terminal);
}

test "zeg utils cli_action parse go-to-tab" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "go-to-tab", "2" };
    const action = (try parse(allocator, &args)).?;
    try std.testing.expectEqual(@as(u32, 2), action.go_to_tab.index);
}

test "zeg utils cli_action parse new-pane command after dashdash" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "new-pane", "--floating", "--name", "logs", "--", "tail", "-f", "/tmp/x" };
    const action = (try parse(allocator, &args)).?;
    try std.testing.expect(action == .new_floating_pane);
    try std.testing.expectEqualStrings("logs", action.new_floating_pane.pane_name.?);
    try std.testing.expectEqualStrings("tail", action.new_floating_pane.command.?.command);
    try std.testing.expectEqual(@as(usize, 2), action.new_floating_pane.command.?.args.len);
}

test "zeg utils cli_action parse list-panes json" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "list-panes", "--json", "--all" };
    const action = (try parse(allocator, &args)).?;
    try std.testing.expect(action.list_panes.output_json);
    try std.testing.expect(action.list_panes.show_all);
}

test "zeg utils cli_action parse send-keys" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "send-keys", "Ctrl", "a", "Enter" };
    const action = (try parse(allocator, &args)).?;
    defer allocator.free(action.write.bytes);
    try std.testing.expect(action == .write);
    try std.testing.expectEqual(@as(usize, 3), action.write.bytes.len);
}

test "zeg utils cli_action unknown subcommand returns null" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "not-an-action" };
    try std.testing.expect((try parse(allocator, &args)) == null);
}

test "zeg utils cli_action list-panes 短选项对应当前语义" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "list-panes", "-t", "-c", "-s", "-g", "-a", "-j" };
    const action = (try parse(allocator, &args)).?;
    try std.testing.expect(action.list_panes.show_tab);
    try std.testing.expect(action.list_panes.show_command);
    try std.testing.expect(action.list_panes.show_state);
    try std.testing.expect(action.list_panes.show_geometry);
    try std.testing.expect(action.list_panes.show_all);
    try std.testing.expect(action.list_panes.output_json);
}

test "zeg utils cli_action list-tabs 短选项对应当前语义" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "list-tabs", "-s", "-d", "-p", "-l", "-a", "-j" };
    const action = (try parse(allocator, &args)).?;
    try std.testing.expect(action.list_tabs.show_state);
    try std.testing.expect(action.list_tabs.show_dimensions);
    try std.testing.expect(action.list_tabs.show_panes);
    try std.testing.expect(action.list_tabs.show_layout);
    try std.testing.expect(action.list_tabs.show_all);
    try std.testing.expect(action.list_tabs.output_json);
}

test "zeg utils cli_action dump-screen 短选项 full/ansi" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "dump-screen", "-f", "-a", "--pane-id", "terminal_2" };
    const action = (try parse(allocator, &args)).?;
    try std.testing.expect(action.dump_screen.include_scrollback);
    try std.testing.expect(action.dump_screen.ansi);
    try std.testing.expectEqual(@as(u32, 2), action.dump_screen.pane_id.?.terminal);
}

test "zeg utils cli_action pipe 可选布尔值不吃 payload" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "pipe", "--floating-plugin", "true", "--name", "p", "--", "hello" };
    const action = (try parse(allocator, &args)).?;
    try std.testing.expect(action == .cli_pipe);
    try std.testing.expectEqual(@as(?bool, true), action.cli_pipe.floating);
    try std.testing.expectEqualStrings("hello", action.cli_pipe.payload.?);
}

test "zeg utils cli_action switch-mode 接受上游拼写" {
    const allocator = std.testing.allocator;
    const lower = [_][]const u8{ "switch-mode", "entersearch" };
    const camel = [_][]const u8{ "switch-mode", "EnterSearch" };
    const rename = [_][]const u8{ "switch-mode", "RenameTab" };
    try std.testing.expectEqual(data.InputMode.enter_search, (try parse(allocator, &lower)).?.switch_to_mode.input_mode);
    try std.testing.expectEqual(data.InputMode.enter_search, (try parse(allocator, &camel)).?.switch_to_mode.input_mode);
    try std.testing.expectEqual(data.InputMode.rename_tab, (try parse(allocator, &rename)).?.switch_to_mode.input_mode);
}

test "zeg utils cli_action 未实现动作报错而不是静默 no-op" {
    const allocator = std.testing.allocator;
    const cases = [_][]const []const u8{
        &.{ "change-floating-pane-coordinates", "--pane-id", "terminal_1", "--x", "1" },
        &.{ "edit-scrollback" },
        &.{ "override-layout", "--layout", "x.kdl" },
        &.{ "new-tab", "--layout", "x.kdl" },
        &.{ "new-pane", "--plugin", "file:/x.wasm" },
    };
    for (cases) |args| {
        try std.testing.expectError(ParseError.UnsupportedAction, parse(allocator, args));
    }
}

test "zeg utils cli_action edit 拒绝 --name" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "edit", "--name", "x", "file.txt" };
    try std.testing.expectError(ParseError.UnknownOption, parse(allocator, &args));
}

test "zeg utils cli_action new-pane 的 -b 表示 blocking" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "new-pane", "-b", "--", "true" };
    const action = (try parse(allocator, &args)).?;
    try std.testing.expect(action == .new_blocking_pane);
    try std.testing.expectEqualStrings("true", action.new_blocking_pane.command.?.command);
}

test "zeg utils cli_action set-pane-color --reset 清除颜色" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "set-pane-color", "--pane-id", "terminal_1", "--reset" };
    const action = (try parse(allocator, &args)).?;
    try std.testing.expect(action == .set_pane_color);
    try std.testing.expect(action.set_pane_color.fg == null);
    try std.testing.expect(action.set_pane_color.bg == null);
}

test "zeg utils cli_action switch-session 拒绝未实现的定位参数" {
    const allocator = std.testing.allocator;
    const ok = [_][]const u8{ "switch-session", "other" };
    try std.testing.expectEqualStrings("other", (try parse(allocator, &ok)).?.switch_session.name);
    const args = [_][]const u8{ "switch-session", "other", "--tab-position", "2" };
    try std.testing.expectError(ParseError.UnsupportedAction, parse(allocator, &args));
}

test "zeg utils cli_action pipe --payload 与位置参数均可" {
    const allocator = std.testing.allocator;
    const flag = [_][]const u8{ "pipe", "--name", "p", "--payload", "hello" };
    const a = (try parse(allocator, &flag)).?;
    try std.testing.expectEqualStrings("hello", a.cli_pipe.payload.?);

    const pos_args = [_][]const u8{ "pipe", "--name", "p", "--", "world" };
    const b = (try parse(allocator, &pos_args)).?;
    try std.testing.expectEqualStrings("world", b.cli_pipe.payload.?);
}
