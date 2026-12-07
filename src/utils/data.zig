/// Core data types for the Zeg application.
///
/// used across utils, server, and client modules.

const std = @import("std");
const consts = @import("consts.zig");

// ---------------------------------------------------------------------------
// Identifiers
// ---------------------------------------------------------------------------

pub const ClientId = u16;

// ---------------------------------------------------------------------------
// UnblockCondition
// ---------------------------------------------------------------------------

pub const UnblockCondition = enum {
    on_exit_success,
    on_exit_failure,
    on_any_exit,

    pub fn isMet(self: UnblockCondition, exit_status: i32) bool {
        return switch (self) {
            .on_exit_success => exit_status == 0,
            .on_exit_failure => exit_status != 0,
            .on_any_exit => true,
        };
    }
};

// ---------------------------------------------------------------------------
// Direction
// ---------------------------------------------------------------------------

pub const Direction = enum {
    left,
    right,
    up,
    down,
    stacked,

    pub fn invert(self: Direction) Direction {
        return switch (self) {
            .left => .right,
            .right => .left,
            .up => .down,
            .down => .up,
            .stacked => .stacked,
        };
    }

    pub fn isHorizontal(self: Direction) bool {
        return self == .left or self == .right;
    }

    pub fn isVertical(self: Direction) bool {
        return self == .up or self == .down;
    }
};

// ---------------------------------------------------------------------------
// Resize / ResizeStrategy
// ---------------------------------------------------------------------------

pub const Resize = enum {
    increase,
    decrease,

    pub fn invert(self: Resize) Resize {
        return switch (self) {
            .increase => .decrease,
            .decrease => .increase,
        };
    }
};

pub const ResizeStrategy = struct {
    resize: Resize,
    direction: ?Direction,
    invert_on_boundaries: bool,

    pub fn init(resize: Resize, direction: ?Direction) ResizeStrategy {
        return .{
            .resize = resize,
            .direction = direction,
            .invert_on_boundaries = true,
        };
    }

    pub fn invert(self: ResizeStrategy) ResizeStrategy {
        const new_resize = self.resize.invert();
        const new_direction = if (self.direction) |d| d.invert() else null;
        return ResizeStrategy.init(new_resize, new_direction);
    }

    pub fn getResizeType(self: ResizeStrategy) Resize {
        return self.resize;
    }

    pub fn getDirection(self: ResizeStrategy) ?Direction {
        return self.direction;
    }

    pub fn isDirectionHorizontal(self: ResizeStrategy) bool {
        return self.direction == .left or self.direction == .right;
    }

    pub fn isDirectionVertical(self: ResizeStrategy) bool {
        return self.direction == .up or self.direction == .down;
    }

    pub fn resizeIncrease(self: ResizeStrategy) bool {
        return self.resize == .increase;
    }

    pub fn resizeDecrease(self: ResizeStrategy) bool {
        return self.resize == .decrease;
    }

    pub fn moveLeftBorderLeft(self: ResizeStrategy) bool {
        return self.resize == .increase and self.direction == .left;
    }

    pub fn moveLeftBorderRight(self: ResizeStrategy) bool {
        return self.resize == .decrease and self.direction == .left;
    }

    pub fn moveLowerBorderDown(self: ResizeStrategy) bool {
        return self.resize == .increase and self.direction == .down;
    }

    pub fn moveLowerBorderUp(self: ResizeStrategy) bool {
        return self.resize == .decrease and self.direction == .down;
    }

    pub fn moveUpperBorderUp(self: ResizeStrategy) bool {
        return self.resize == .increase and self.direction == .up;
    }

    pub fn moveUpperBorderDown(self: ResizeStrategy) bool {
        return self.resize == .decrease and self.direction == .up;
    }

    pub fn moveRightBorderRight(self: ResizeStrategy) bool {
        return self.resize == .increase and self.direction == .right;
    }

    pub fn moveRightBorderLeft(self: ResizeStrategy) bool {
        return self.resize == .decrease and self.direction == .right;
    }

    pub fn moveAllBordersOut(self: ResizeStrategy) bool {
        return self.resize == .increase and self.direction == null;
    }

    pub fn moveAllBordersIn(self: ResizeStrategy) bool {
        return self.resize == .decrease and self.direction == null;
    }
};

// ---------------------------------------------------------------------------
// Mouse
// ---------------------------------------------------------------------------

pub const Mouse = union(enum) {
    scroll_up: usize,
    scroll_down: usize,
    left_click: struct { line: isize, column: usize },
    right_click: struct { line: isize, column: usize },
    hold: struct { line: isize, column: usize },
    release: struct { line: isize, column: usize },
    hover: struct { line: isize, column: usize },

    pub fn position(self: Mouse) ?struct { usize, usize } {
        return switch (self) {
            .scroll_up, .scroll_down => null,
            .left_click => |p| .{ @intCast(p.line), p.column },
            .right_click => |p| .{ @intCast(p.line), p.column },
            .hold => |p| .{ @intCast(p.line), p.column },
            .release => |p| .{ @intCast(p.line), p.column },
            .hover => |p| .{ @intCast(p.line), p.column },
        };
    }
};

// ---------------------------------------------------------------------------
// FileMetadata
// ---------------------------------------------------------------------------

pub const FileMetadata = struct {
    is_dir: bool,
    is_file: bool,
    is_symlink: bool,
    len: u64,
};

// ---------------------------------------------------------------------------
// InputMode
// ---------------------------------------------------------------------------

pub const InputMode = enum {
    normal,
    locked,
    resize,
    pane,
    tab,
    scroll,
    enter_search,
    search,
    rename_tab,
    rename_pane,
    session,
    move,
    prompt,
    tmux,
    copy,
    theme,
    /// Inline prompt for editing the session *title* (SESSION menu `t`).
    /// Unlike the session name (the id / socket file), the title is a purely
    /// cosmetic display label.
    session_title,
};

/// Maximum number of characters (UTF-8 code points) in any user-visible title:
/// tab names, pane titles and the session title all share this limit.
pub const MAX_TITLE_CHARS: usize = 30;

/// Truncate `input` to its first `max_chars` UTF-8 code points. Invalid UTF-8
/// counts as one character per byte so a broken sequence can never produce a
/// partial code point.
pub fn truncateTitleN(input: []const u8, max_chars: usize) []const u8 {
    var chars: usize = 0;
    var i: usize = 0;
    while (i < input.len and chars < max_chars) : (chars += 1) {
        const seq_len = std.unicode.utf8ByteSequenceLength(input[i]) catch 1;
        i += @min(seq_len, input.len - i);
    }
    return input[0..i];
}

/// Truncate `input` to at most `MAX_TITLE_CHARS` characters.
pub fn truncateTitle(input: []const u8) []const u8 {
    return truncateTitleN(input, MAX_TITLE_CHARS);
}

/// Last `max_chars` UTF-8 code points of `input`.
pub fn truncateTitleRightN(input: []const u8, max_chars: usize) []const u8 {
    var start: usize = 0;
    var count: usize = 0;
    var i: usize = 0;
    while (i < input.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(input[i]) catch 1;
        i += @min(seq_len, input.len - i);
        count += 1;
        if (count > max_chars) {
            const drop_len = std.unicode.utf8ByteSequenceLength(input[start]) catch 1;
            start += @min(drop_len, input.len - start);
            count -= 1;
        }
    }
    return input[start..];
}

/// Elide the middle of an over-long title so both its start and its end stay
/// visible (`"Vim: /Users…/file_tree.zig"`), capped at `max_chars` code
/// points including the `…`. Pane titles use this so the file name survives
/// even when the directory prefix is long.
pub fn truncateTitleMiddleAlloc(
    allocator: std.mem.Allocator,
    input: []const u8,
    max_chars: usize,
) ![]u8 {
    const total = countTitleChars(input);
    if (total <= max_chars) return allocator.dupe(u8, input);
    if (max_chars == 0) return allocator.alloc(u8, 0);
    if (max_chars == 1) return allocator.dupe(u8, "…");

    const head_chars = (max_chars - 1) / 2;
    const tail_chars = max_chars - 1 - head_chars;
    const head = truncateTitleN(input, head_chars);
    const tail = truncateTitleRightN(input, tail_chars);
    const ellipsis = "…";

    const out = try allocator.alloc(u8, head.len + ellipsis.len + tail.len);
    @memcpy(out[0..head.len], head);
    @memcpy(out[head.len..][0..ellipsis.len], ellipsis);
    @memcpy(out[head.len + ellipsis.len ..], tail);
    return out;
}

/// Number of characters (UTF-8 code points; bytes for invalid sequences).
pub fn countTitleChars(input: []const u8) usize {
    var chars: usize = 0;
    var i: usize = 0;
    while (i < input.len) : (chars += 1) {
        const seq_len = std.unicode.utf8ByteSequenceLength(input[i]) catch 1;
        i += @min(seq_len, input.len - i);
    }
    return chars;
}

/// Append only printable text from `chunk` to `buf`. ASCII control characters
/// (Tab, CR/LF, ESC, DEL, ...) are dropped, and whole ANSI escape sequences
/// (CSI/OSC) are skipped so stray key sequences or coloured pasted text cannot
/// leak into single-line text inputs. Multi-byte UTF-8 is preserved.
pub fn appendPrintableInput(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, chunk: []const u8) void {
    var i: usize = 0;
    while (i < chunk.len) {
        const ch = chunk[i];
        if (ch == 0x1b) {
            // ESC [ ... final (CSI) — e.g. arrow/function keys.
            if (i + 1 < chunk.len and chunk[i + 1] == '[') {
                i += 2;
                while (i < chunk.len and !(chunk[i] >= 0x40 and chunk[i] <= 0x7e)) i += 1;
                if (i < chunk.len) i += 1;
                continue;
            }
            // ESC ] ... BEL or ST (OSC) — e.g. window title / hyperlinks.
            if (i + 1 < chunk.len and chunk[i + 1] == ']') {
                i += 2;
                while (i < chunk.len) {
                    if (chunk[i] == 0x07) {
                        i += 1;
                        break;
                    }
                    if (chunk[i] == 0x1b and i + 1 < chunk.len and chunk[i + 1] == '\\') {
                        i += 2;
                        break;
                    }
                    i += 1;
                }
                continue;
            }
            // Any other ESC + one byte (single-character sequence).
            i += @min(@as(usize, 2), chunk.len - i);
            continue;
        }
        if (ch < 0x20 or ch == 0x7f) {
            i += 1;
            continue;
        }
        buf.append(allocator, ch) catch return;
        i += 1;
    }
}

/// Skip one escape sequence starting at `start` (which must point at ESC).
/// Returns the index just past the sequence; an unterminated sequence
/// consumes the rest of the chunk.
fn skipEscapeSequence(chunk: []const u8, start: usize) usize {
    var i = start + 1;
    if (i >= chunk.len) return i;
    switch (chunk[i]) {
        '[' => {
            // CSI: parameter/intermediate bytes then a final byte 0x40..0x7E.
            i += 1;
            while (i < chunk.len and !(chunk[i] >= 0x40 and chunk[i] <= 0x7e)) i += 1;
            return if (i < chunk.len) i + 1 else i;
        },
        ']' => {
            // OSC: terminated by BEL or ST (ESC \).
            i += 1;
            while (i < chunk.len) {
                if (chunk[i] == 0x07) return i + 1;
                if (chunk[i] == 0x1b and i + 1 < chunk.len and chunk[i + 1] == '\\') return i + 2;
                i += 1;
            }
            return i;
        },
        'P', 'X', '^', '_' => {
            // DCS / SOS / PM / APC: terminated by ST.
            i += 1;
            while (i < chunk.len) {
                if (chunk[i] == 0x1b and i + 1 < chunk.len and chunk[i + 1] == '\\') return i + 2;
                i += 1;
            }
            return i;
        },
        // Charset / line-attribute designators: ESC + intermediate + final.
        '(', ')', '*', '+', '#', ' ' => return @min(i + 2, chunk.len),
        // Any other two-byte escape (ESC 7, ESC 8, ESC c, ...).
        else => return i + 1,
    }
}

/// Append the visible text of a pasted `chunk` to `buf`, dropping ANSI escape
/// sequences (SGR colours/background, cursor movement, OSC window titles and
/// hyperlinks, DCS, ...) and other control characters. Newlines and tabs are
/// kept — they are part of the actual text — and CRLF/CR is normalized to LF.
/// Invalid UTF-8 bytes are dropped. Multi-byte UTF-8 is preserved.
pub fn appendPasteText(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, chunk: []const u8) void {
    var i: usize = 0;
    while (i < chunk.len) {
        const ch = chunk[i];
        if (ch == 0x1b) {
            i = skipEscapeSequence(chunk, i);
            continue;
        }
        if (ch == '\r') {
            // Pasted text often uses CRLF; keep a single LF.
            if (i + 1 < chunk.len and chunk[i + 1] == '\n') i += 1;
            buf.append(allocator, '\n') catch return;
            i += 1;
            continue;
        }
        if (ch == '\n' or ch == '\t') {
            buf.append(allocator, ch) catch return;
            i += 1;
            continue;
        }
        if (ch < 0x20 or ch == 0x7f) {
            i += 1;
            continue;
        }
        if (ch >= 0x80) {
            const len = std.unicode.utf8ByteSequenceLength(ch) catch {
                i += 1;
                continue;
            };
            if (i + len > chunk.len) {
                i += 1;
                continue;
            }
            const cp = std.unicode.utf8Decode(chunk[i .. i + len]) catch {
                i += 1;
                continue;
            };
            // C1 controls (U+0080..U+009F) are control characters, not text.
            if (cp >= 0x80 and cp <= 0x9f) {
                i += len;
                continue;
            }
            buf.appendSlice(allocator, chunk[i .. i + len]) catch return;
            i += len;
            continue;
        }
        buf.append(allocator, ch) catch return;
        i += 1;
    }
}

/// Append typed characters to a title buffer (tab name, pane title or session
/// title), never exceeding `MAX_TITLE_CHARS` characters in total. Control
/// characters and escape sequences are ignored (see appendPrintableInput).
pub fn appendTitle(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, chunk: []const u8) void {
    const room = MAX_TITLE_CHARS -| countTitleChars(buf.items);
    if (room == 0) return;
    var filtered: std.ArrayList(u8) = .empty;
    defer filtered.deinit(allocator);
    appendPrintableInput(&filtered, allocator, chunk);
    const fitted = truncateTitleN(filtered.items, room);
    buf.appendSlice(allocator, fitted) catch {};
}

// ---------------------------------------------------------------------------
// BareKey
// ---------------------------------------------------------------------------

pub const BareKey = union(enum) {
    page_down,
    page_up,
    left,
    down,
    up,
    right,
    home,
    end,
    backspace,
    delete,
    insert,
    f: u8,
    char: u21,
    tab,
    esc,
    enter,
    caps_lock,
    scroll_lock,
    num_lock,
    print_screen,
    pause,
    menu,
    mouse_event: @import("input/mouse.zig").MouseEvent,
};

// ---------------------------------------------------------------------------
// KeyModifier
// ---------------------------------------------------------------------------

pub const KeyModifier = enum(u3) {
    ctrl,
    alt,
    shift,
    super,
    _,
};

// ---------------------------------------------------------------------------
// KeyWithModifier
// ---------------------------------------------------------------------------

pub const KeyWithModifier = struct {
    bare_key: BareKey,
    key_modifiers: std.EnumSet(KeyModifier),

    pub fn init(bare_key: BareKey) KeyWithModifier {
        return .{
            .bare_key = bare_key,
            .key_modifiers = std.EnumSet(KeyModifier).empty,
        };
    }

    pub fn initWithModifiers(bare_key: BareKey, modifiers: std.EnumSet(KeyModifier)) KeyWithModifier {
        return .{
            .bare_key = bare_key,
            .key_modifiers = modifiers,
        };
    }

    pub fn withShift(self: KeyWithModifier) KeyWithModifier {
        var copy = self;
        copy.key_modifiers.insert(.shift);
        return copy;
    }

    pub fn withAlt(self: KeyWithModifier) KeyWithModifier {
        var copy = self;
        copy.key_modifiers.insert(.alt);
        return copy;
    }

    pub fn withCtrl(self: KeyWithModifier) KeyWithModifier {
        var copy = self;
        copy.key_modifiers.insert(.ctrl);
        return copy;
    }

    /// Serialize this key as classic (non-Kitty) xterm input for a pane.
    ///
    /// The outer terminal may speak the Kitty keyboard protocol (zeg enables
    /// it), but the program inside a pane usually expects legacy bytes:
    /// forwarding `ESC[99;5u` verbatim would never reach the shell as Ctrl+C
    /// (0x03) and would not generate SIGINT. `buf` must hold at least 24
    /// bytes. Returns null for keys without a legacy representation
    /// (e.g. Super combinations or unmapped F-keys).
    pub fn legacyBytes(self: KeyWithModifier, buf: []u8) ?[]const u8 {
        if (buf.len < 8) return null;
        const ctrl = self.key_modifiers.contains(.ctrl);
        const alt = self.key_modifiers.contains(.alt);
        const shift = self.key_modifiers.contains(.shift);
        if (self.key_modifiers.contains(.super)) return null;

        var mod_num: u8 = 1; // xterm: 1 + shift(1) + alt(2) + ctrl(4)
        if (shift) mod_num += 1;
        if (alt) mod_num += 2;
        if (ctrl) mod_num += 4;

        switch (self.bare_key) {
            .char => |ch| {
                if (ctrl) {
                    const base: ?u8 = switch (ch) {
                        'a'...'z' => @intCast(ch - 'a' + 1),
                        'A'...'Z' => @intCast(ch - 'A' + 1),
                        '@', ' ', '2' => 0,
                        '[' => 0x1b,
                        '\\' => 0x1c,
                        ']' => 0x1d,
                        '^' => 0x1e,
                        '_' => 0x1f,
                        '?' => 0x7f,
                        else => null,
                    };
                    const b = base orelse return null;
                    if (alt) {
                        buf[0] = 0x1b;
                        buf[1] = b;
                        return buf[0..2];
                    }
                    buf[0] = b;
                    return buf[0..1];
                }

                // Shift on a letter arrives as the unshifted code point in the
                // Kitty protocol; apply it for the legacy byte stream.
                var out_ch: u21 = ch;
                if (shift and out_ch >= 'a' and out_ch <= 'z') out_ch -= 32;

                var off: usize = 0;
                if (alt) {
                    buf[0] = 0x1b;
                    off = 1;
                }
                if (buf.len < off + 4) return null;
                const n = std.unicode.utf8Encode(out_ch, buf[off..]) catch return null;
                return buf[0 .. off + n];
            },
            .tab => {
                if (ctrl) return null;
                if (shift) {
                    const seq = "\x1b[Z";
                    if (buf.len < seq.len) return null;
                    @memcpy(buf[0..seq.len], seq);
                    return buf[0..seq.len];
                }
                if (alt) {
                    buf[0] = 0x1b;
                    buf[1] = '\t';
                    return buf[0..2];
                }
                buf[0] = '\t';
                return buf[0..1];
            },
            .enter => {
                if (alt) {
                    buf[0] = 0x1b;
                    buf[1] = '\r';
                    return buf[0..2];
                }
                buf[0] = '\r';
                return buf[0..1];
            },
            .esc => {
                buf[0] = 0x1b;
                if (alt) {
                    buf[1] = 0x1b;
                    return buf[0..2];
                }
                return buf[0..1];
            },
            .backspace => {
                const b: u8 = if (ctrl) 0x08 else 0x7f;
                if (alt) {
                    buf[0] = 0x1b;
                    buf[1] = b;
                    return buf[0..2];
                }
                buf[0] = b;
                return buf[0..1];
            },
            .up, .down, .left, .right => {
                const final: u8 = switch (self.bare_key) {
                    .up => 'A',
                    .down => 'B',
                    .right => 'C',
                    .left => 'D',
                    else => unreachable,
                };
                return legacyCsiCursor(buf, final, mod_num);
            },
            .home, .end => {
                const final: u8 = if (self.bare_key == .home) 'H' else 'F';
                return legacyCsiCursor(buf, final, mod_num);
            },
            .insert, .delete, .page_up, .page_down => {
                const code: u8 = switch (self.bare_key) {
                    .insert => 2,
                    .delete => 3,
                    .page_up => 5,
                    .page_down => 6,
                    else => unreachable,
                };
                if (mod_num == 1) return std.fmt.bufPrint(buf, "\x1b[{d}~", .{code}) catch null;
                return std.fmt.bufPrint(buf, "\x1b[{d};{d}~", .{ code, mod_num }) catch null;
            },
            .f => |n| {
                if (n >= 1 and n <= 4) {
                    const final: u8 = 'P' + (n - 1);
                    if (mod_num == 1) {
                        buf[0] = 0x1b;
                        buf[1] = 'O';
                        buf[2] = final;
                        return buf[0..3];
                    }
                    return std.fmt.bufPrint(buf, "\x1b[1;{d}{c}", .{ mod_num, final }) catch null;
                }
                const code: u8 = switch (n) {
                    5 => 15,
                    6 => 17,
                    7 => 18,
                    8 => 19,
                    9 => 20,
                    10 => 21,
                    11 => 23,
                    12 => 24,
                    else => return null,
                };
                if (mod_num == 1) return std.fmt.bufPrint(buf, "\x1b[{d}~", .{code}) catch null;
                return std.fmt.bufPrint(buf, "\x1b[{d};{d}~", .{ code, mod_num }) catch null;
            },
            else => return null,
        }
    }

    pub fn withSuper(self: KeyWithModifier) KeyWithModifier {
        var copy = self;
        copy.key_modifiers.insert(.super);
        return copy;
    }

    pub fn hasNoModifiers(self: KeyWithModifier) bool {
        return self.key_modifiers.count() == 0;
    }

    pub fn hasModifiers(self: KeyWithModifier, modifiers: []const KeyModifier) bool {
        for (modifiers) |m| {
            if (!self.key_modifiers.contains(m)) return false;
        }
        return true;
    }

    pub fn hasOnlyModifiers(self: KeyWithModifier, modifiers: []const KeyModifier) bool {
        if (self.key_modifiers.count() != modifiers.len) return false;
        return self.hasModifiers(modifiers);
    }

    pub fn isKeyWithoutModifier(self: KeyWithModifier, key: BareKey) bool {
        return std.meta.eql(self.bare_key, key) and self.hasNoModifiers();
    }

    pub fn isKeyWithCtrlModifier(self: KeyWithModifier, key: BareKey) bool {
        return std.meta.eql(self.bare_key, key) and self.key_modifiers.contains(.ctrl);
    }

    pub fn isKeyWithAltModifier(self: KeyWithModifier, key: BareKey) bool {
        return std.meta.eql(self.bare_key, key) and self.key_modifiers.contains(.alt);
    }

    pub fn isKeyWithShiftModifier(self: KeyWithModifier, key: BareKey) bool {
        return std.meta.eql(self.bare_key, key) and self.key_modifiers.contains(.shift);
    }

    pub fn isKeyWithSuperModifier(self: KeyWithModifier, key: BareKey) bool {
        return std.meta.eql(self.bare_key, key) and self.key_modifiers.contains(.super);
    }

    pub fn isCancelKey(self: KeyWithModifier) bool {
        return std.meta.eql(self.bare_key, .esc);
    }

    /// Serialise key_modifiers as a simple integer bitmask for robust JSON.
    pub fn jsonStringify(self: KeyWithModifier, jws: anytype) !void {
        try jws.beginObject();
        try jws.objectField("bare_key");
        try jws.write(self.bare_key);
        try jws.objectField("key_modifiers");
        try jws.write(modifierBitmask(self.key_modifiers));
        try jws.endObject();
    }

    /// Parse from JSON where key_modifiers is an integer bitmask.
    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !KeyWithModifier {
        // Consume object begin
        _ = try source.next();

        var bare_key: BareKey = undefined;
        var mask: u4 = 0;
        var got_bare = false;

        while (true) {
            const name_token = try source.nextAlloc(allocator, .alloc_if_needed);
            if (name_token == .object_end) break;

            const name = switch (name_token) {
                .string, .allocated_string => |s| s,
                else => return error.UnexpectedToken,
            };

            if (std.mem.eql(u8, name, "bare_key")) {
                bare_key = try std.json.innerParse(BareKey, allocator, source, options);
                got_bare = true;
            } else if (std.mem.eql(u8, name, "key_modifiers")) {
                mask = try std.json.innerParse(u4, allocator, source, options);
            } else {
                // Skip unknown field
                _ = try std.json.innerParse(std.json.Value, allocator, source, options);
            }
        }

        if (!got_bare) return error.MissingField;
        return KeyWithModifier{
            .bare_key = bare_key,
            .key_modifiers = modifierEnumSet(mask),
        };
    }

    /// Explicit equality for use as AutoHashMap key.
    pub fn eql(self: KeyWithModifier, other: KeyWithModifier) bool {
        if (!std.meta.eql(self.bare_key, other.bare_key)) return false;
        const self_mask = modifierBitmask(self.key_modifiers);
        const other_mask = modifierBitmask(other.key_modifiers);
        return self_mask == other_mask;
    }

    /// Explicit hash for use as AutoHashMap key.
    pub fn hash(self: KeyWithModifier) u32 {
        var h: u32 = 0;
        // Hash the bare_key tag + active payload
        switch (self.bare_key) {
            .f => |n| {
                h ^= @intCast(@as(u32, 0x9e3779b9) *% (@as(u32, @intCast(n)) +% 1));
            },
            .char => |c| {
                h ^= @intCast(@as(u32, 0x9e3779b9) *% (@as(u32, @intCast(c)) +% 1));
            },
            .mouse_event => |m| {
                // Hash a few distinguishing fields
                var mh: u32 = 0;
                mh +%= @intCast(@intFromEnum(m.event_type));
                if (m.left) mh +%= 1;
                if (m.right) mh +%= 2;
                if (m.middle) mh +%= 4;
                h ^= mh;
            },
            else => {
                // For unit variants, hash the enum tag
                const tag: u32 = @intCast(@intFromEnum(self.bare_key));
                h ^= @as(u32, 0x9e3779b9) *% (tag +% 1);
            },
        }
        // Combine with modifier bitmask
        h +%= modifierBitmask(self.key_modifiers);
        return h;
    }
};

/// Convert modifier EnumSet to integer bitmask.
fn modifierBitmask(mods: std.EnumSet(KeyModifier)) u4 {
    var mask: u4 = 0;
    if (mods.contains(.ctrl))  mask |= 1;
    if (mods.contains(.alt))   mask |= 2;
    if (mods.contains(.shift)) mask |= 4;
    if (mods.contains(.super)) mask |= 8;
    return mask;
}

/// Convert integer bitmask back to EnumSet.
fn modifierEnumSet(mask: u4) std.EnumSet(KeyModifier) {
    var mods = std.EnumSet(KeyModifier).empty;
    if (mask & 1 != 0) mods.insert(.ctrl);
    if (mask & 2 != 0) mods.insert(.alt);
    if (mask & 4 != 0) mods.insert(.shift);
    if (mask & 8 != 0) mods.insert(.super);
    return mods;
}

// ---------------------------------------------------------------------------
// ThemeHue
// ---------------------------------------------------------------------------

pub const ThemeHue = enum {
    light,
    dark,
};

// ---------------------------------------------------------------------------
// PaletteColor
// ---------------------------------------------------------------------------

pub const PaletteColor = union(enum) {
    rgb: struct { r: u8, g: u8, b: u8 },
    eight_bit: u8,

    pub fn asRgb(self: PaletteColor) struct { r: u8, g: u8, b: u8 } {
        return switch (self) {
            .rgb => |c| .{ .r = c.r, .g = c.g, .b = c.b },
            .eight_bit => |idx| blk: {
                const rgb = eightbitToRgb(idx);
                break :blk .{ .r = rgb.r, .g = rgb.g, .b = rgb.b };
            },
        };
    }
};

fn eightbitToRgb(idx: u8) struct { r: u8, g: u8, b: u8 } {
    return switch (idx) {
        0...15 => .{ .r = idx, .g = idx, .b = idx }, // system colors mapped by palette
        16...231 => blk: {
            const v = idx - 16;
            break :blk .{
                .r = @intCast(if (v / 36 == 0) 0 else 55 + (v / 36) * 40),
                .g = @intCast(if ((v % 36) / 6 == 0) 0 else 55 + ((v % 36) / 6) * 40),
                .b = @intCast(if (v % 6 == 0) 0 else 55 + (v % 6) * 40),
            };
        },
        232...255 => blk: {
            const gray: u8 = @intCast(8 + (idx - 232) * 10);
            break :blk .{ .r = gray, .g = gray, .b = gray };
        },
    };
}

// ---------------------------------------------------------------------------
// PaletteSource
// ---------------------------------------------------------------------------

pub const PaletteSource = enum {
    default,
    xresources,
};

// ---------------------------------------------------------------------------
// Palette
// ---------------------------------------------------------------------------

pub const Palette = struct {
    source: PaletteSource = .default,
    theme_hue: ThemeHue = .dark,
    fg: PaletteColor = .{ .eight_bit = 15 },
    bg: PaletteColor = .{ .eight_bit = 0 },
    black: PaletteColor = .{ .eight_bit = 0 },
    red: PaletteColor = .{ .eight_bit = 1 },
    green: PaletteColor = .{ .eight_bit = 2 },
    yellow: PaletteColor = .{ .eight_bit = 3 },
    blue: PaletteColor = .{ .eight_bit = 4 },
    magenta: PaletteColor = .{ .eight_bit = 5 },
    cyan: PaletteColor = .{ .eight_bit = 6 },
    white: PaletteColor = .{ .eight_bit = 7 },
    orange: PaletteColor = .{ .eight_bit = 9 },
    gray: PaletteColor = .{ .eight_bit = 8 },
    purple: PaletteColor = .{ .eight_bit = 13 },
    gold: PaletteColor = .{ .eight_bit = 11 },
    silver: PaletteColor = .{ .eight_bit = 7 },
    pink: PaletteColor = .{ .eight_bit = 13 },
    brown: PaletteColor = .{ .eight_bit = 3 },
};

// ---------------------------------------------------------------------------
// HighlightLayer, HighlightStyle, RegexHighlight
// ---------------------------------------------------------------------------

pub const HighlightLayer = enum {
    hint,
    tool,
    action_feedback,
};

pub const HighlightStyle = union(enum) {
    none,
    emphasis0,
    emphasis1,
    emphasis2,
    emphasis3,
    background_emphasis0,
    background_emphasis1,
    background_emphasis2,
    background_emphasis3,
    custom_rgb: struct { fg: ?struct { u8, u8, u8 }, bg: ?struct { u8, u8, u8 } },
    custom_index: struct { fg: ?u8, bg: ?u8 },
};

pub const RegexHighlight = struct {
    pattern: []const u8,
    style: HighlightStyle,
    layer: HighlightLayer,
    on_hover: bool = false,
    bold: bool = false,
    italic: bool = false,
    underline: bool = false,
    tooltip_text: ?[]const u8 = null,
};

// ---------------------------------------------------------------------------
// StyleDeclaration
// ---------------------------------------------------------------------------

pub const StyleDeclaration = struct {
    base: PaletteColor = .{ .eight_bit = 0 },
    background: PaletteColor = .{ .eight_bit = 0 },
    emphasis_0: PaletteColor = .{ .eight_bit = 0 },
    emphasis_1: PaletteColor = .{ .eight_bit = 0 },
    emphasis_2: PaletteColor = .{ .eight_bit = 0 },
    emphasis_3: PaletteColor = .{ .eight_bit = 0 },
};

// ---------------------------------------------------------------------------
// Coloration
// ---------------------------------------------------------------------------

pub const Coloration = union(enum) {
    no_styling,
    styled: StyleDeclaration,

    pub fn withFallback(self: Coloration, fallback: StyleDeclaration) StyleDeclaration {
        return switch (self) {
            .no_styling => fallback,
            .styled => |s| s,
        };
    }
};

// ---------------------------------------------------------------------------
// MultiplayerColors
// ---------------------------------------------------------------------------

pub const MultiplayerColors = struct {
    player_1: PaletteColor = .{ .eight_bit = 5 },
    player_2: PaletteColor = .{ .eight_bit = 4 },
    player_3: PaletteColor = .{ .eight_bit = 13 },
    player_4: PaletteColor = .{ .eight_bit = 3 },
    player_5: PaletteColor = .{ .eight_bit = 6 },
    player_6: PaletteColor = .{ .eight_bit = 11 },
    player_7: PaletteColor = .{ .eight_bit = 1 },
    player_8: PaletteColor = .{ .eight_bit = 7 },
    player_9: PaletteColor = .{ .eight_bit = 13 },
    player_10: PaletteColor = .{ .eight_bit = 3 },
};

// ---------------------------------------------------------------------------
// Styling
// ---------------------------------------------------------------------------

pub const Styling = struct {
    text_unselected: StyleDeclaration = .{},
    text_selected: StyleDeclaration = .{},
    ribbon_unselected: StyleDeclaration = .{},
    ribbon_selected: StyleDeclaration = .{},
    table_title: StyleDeclaration = .{},
    table_cell_unselected: StyleDeclaration = .{},
    table_cell_selected: StyleDeclaration = .{},
    list_unselected: StyleDeclaration = .{},
    list_selected: StyleDeclaration = .{},
    frame_unselected: ?StyleDeclaration = null,
    frame_selected: StyleDeclaration = .{},
    frame_highlight: StyleDeclaration = .{},
    exit_code_success: StyleDeclaration = .{},
    exit_code_error: StyleDeclaration = .{},
    multiplayer_user_colors: MultiplayerColors = .{},
};

// ---------------------------------------------------------------------------
// Style
// ---------------------------------------------------------------------------

pub const Style = struct {
    colors: Styling = .{},
    rounded_corners: bool = false,
    hide_session_name: bool = false,
};

/// Default UI styling shipped with zeg (used for theme sections that are
/// not overridden). Mirrors `DEFAULT_STYLES` from the upstream Rust utils' data.rs.
pub const DEFAULT_STYLES: Styling = .{
    .text_unselected = .{
        .base = .{ .eight_bit = 245 }, // BRIGHT_GRAY
        .emphasis_0 = .{ .eight_bit = 166 }, // ORANGE
        .emphasis_1 = .{ .eight_bit = 51 }, // CYAN
        .emphasis_2 = .{ .eight_bit = 154 }, // GREEN
        .emphasis_3 = .{ .eight_bit = 201 }, // MAGENTA
        .background = .{ .eight_bit = 238 }, // GRAY
    },
    .text_selected = .{
        .base = .{ .eight_bit = 245 },
        .emphasis_0 = .{ .eight_bit = 166 },
        .emphasis_1 = .{ .eight_bit = 51 },
        .emphasis_2 = .{ .eight_bit = 154 },
        .emphasis_3 = .{ .eight_bit = 201 },
        .background = .{ .eight_bit = 238 },
    },
    .ribbon_unselected = .{
        .base = .{ .eight_bit = 16 }, // BLACK
        .emphasis_0 = .{ .eight_bit = 124 }, // RED
        .emphasis_1 = .{ .eight_bit = 255 }, // WHITE
        .emphasis_2 = .{ .eight_bit = 45 }, // BLUE
        .emphasis_3 = .{ .eight_bit = 201 },
        .background = .{ .eight_bit = 238 },
    },
    .ribbon_selected = .{
        .base = .{ .eight_bit = 16 },
        .emphasis_0 = .{ .eight_bit = 124 },
        .emphasis_1 = .{ .eight_bit = 166 },
        .emphasis_2 = .{ .eight_bit = 201 },
        .emphasis_3 = .{ .eight_bit = 45 },
        .background = .{ .eight_bit = 154 },
    },
    .table_title = .{
        .base = .{ .eight_bit = 154 },
        .emphasis_0 = .{ .eight_bit = 166 },
        .emphasis_1 = .{ .eight_bit = 51 },
        .emphasis_2 = .{ .eight_bit = 154 },
        .emphasis_3 = .{ .eight_bit = 201 },
        .background = .{ .eight_bit = 238 },
    },
    .table_cell_unselected = .{
        .base = .{ .eight_bit = 245 },
        .emphasis_0 = .{ .eight_bit = 166 },
        .emphasis_1 = .{ .eight_bit = 51 },
        .emphasis_2 = .{ .eight_bit = 154 },
        .emphasis_3 = .{ .eight_bit = 201 },
        .background = .{ .eight_bit = 238 },
    },
    .table_cell_selected = .{
        .base = .{ .eight_bit = 154 },
        .emphasis_0 = .{ .eight_bit = 166 },
        .emphasis_1 = .{ .eight_bit = 51 },
        .emphasis_2 = .{ .eight_bit = 124 },
        .emphasis_3 = .{ .eight_bit = 201 },
        .background = .{ .eight_bit = 238 },
    },
    .list_unselected = .{
        .base = .{ .eight_bit = 245 },
        .emphasis_0 = .{ .eight_bit = 166 },
        .emphasis_1 = .{ .eight_bit = 51 },
        .emphasis_2 = .{ .eight_bit = 154 },
        .emphasis_3 = .{ .eight_bit = 201 },
        .background = .{ .eight_bit = 238 },
    },
    .list_selected = .{
        .base = .{ .eight_bit = 154 },
        .emphasis_0 = .{ .eight_bit = 166 },
        .emphasis_1 = .{ .eight_bit = 51 },
        .emphasis_2 = .{ .eight_bit = 124 },
        .emphasis_3 = .{ .eight_bit = 201 },
        .background = .{ .eight_bit = 238 },
    },
    .frame_unselected = null,
    .frame_selected = .{
        .base = .{ .eight_bit = 154 }, // GREEN
        .emphasis_0 = .{ .eight_bit = 166 },
        .emphasis_1 = .{ .eight_bit = 51 },
        .emphasis_2 = .{ .eight_bit = 201 },
        .emphasis_3 = .{ .eight_bit = 215 }, // BROWN
        .background = .{ .eight_bit = 238 },
    },
    .frame_highlight = .{
        .base = .{ .eight_bit = 166 }, // ORANGE
        .emphasis_0 = .{ .eight_bit = 201 },
        .emphasis_1 = .{ .eight_bit = 99 }, // PURPLE
        .emphasis_2 = .{ .eight_bit = 166 },
        .emphasis_3 = .{ .eight_bit = 166 },
        .background = .{ .eight_bit = 238 },
    },
    .exit_code_success = .{
        .base = .{ .eight_bit = 154 },
        .emphasis_0 = .{ .eight_bit = 51 },
        .emphasis_1 = .{ .eight_bit = 16 },
        .emphasis_2 = .{ .eight_bit = 201 },
        .emphasis_3 = .{ .eight_bit = 45 },
        .background = .{ .eight_bit = 238 },
    },
    .exit_code_error = .{
        .base = .{ .eight_bit = 124 },
        .emphasis_0 = .{ .eight_bit = 226 }, // YELLOW
        .emphasis_1 = .{ .eight_bit = 136 }, // GOLD
        .emphasis_2 = .{ .eight_bit = 245 }, // SILVER
        .emphasis_3 = .{ .eight_bit = 99 }, // PURPLE
        .background = .{ .eight_bit = 238 },
    },
    .multiplayer_user_colors = .{
        .player_1 = .{ .eight_bit = 201 },
        .player_2 = .{ .eight_bit = 45 },
        .player_3 = .{ .eight_bit = 99 },
        .player_4 = .{ .eight_bit = 226 },
        .player_5 = .{ .eight_bit = 51 },
        .player_6 = .{ .eight_bit = 136 },
        .player_7 = .{ .eight_bit = 124 },
        .player_8 = .{ .eight_bit = 245 },
        .player_9 = .{ .eight_bit = 207 }, // PINK
        .player_10 = .{ .eight_bit = 215 }, // BROWN
    },
};

/// A theme entry: a full set of UI styles (zeg's `Theme { palette: Styling }`).
pub const Theme = struct {
    sourced_from_external_file: bool = false,
    styling: Styling = DEFAULT_STYLES,
};

/// Convert an older palette-based theme into the full Styling representation.
/// Mirrors `impl From<Palette> for Styling` in the upstream Rust utils' data.rs.
pub fn stylingFromPalette(palette: Palette) Styling {
    const fg = switch (palette.theme_hue) {
        .light => palette.black,
        .dark => palette.white,
    };
    const bg = switch (palette.theme_hue) {
        .light => palette.white,
        .dark => palette.black,
    };
    return .{
        .text_unselected = .{
            .base = fg,
            .emphasis_0 = palette.orange,
            .emphasis_1 = palette.cyan,
            .emphasis_2 = palette.green,
            .emphasis_3 = palette.magenta,
            .background = bg,
        },
        .text_selected = .{
            .base = fg,
            .emphasis_0 = palette.orange,
            .emphasis_1 = palette.cyan,
            .emphasis_2 = palette.green,
            .emphasis_3 = palette.magenta,
            .background = palette.bg,
        },
        .ribbon_unselected = .{
            .base = palette.black,
            .emphasis_0 = palette.red,
            .emphasis_1 = palette.white,
            .emphasis_2 = palette.blue,
            .emphasis_3 = palette.magenta,
            .background = palette.fg,
        },
        .ribbon_selected = .{
            .base = palette.black,
            .emphasis_0 = palette.red,
            .emphasis_1 = palette.orange,
            .emphasis_2 = palette.magenta,
            .emphasis_3 = palette.blue,
            .background = palette.green,
        },
        .table_title = .{
            .base = palette.green,
            .emphasis_0 = palette.orange,
            .emphasis_1 = palette.cyan,
            .emphasis_2 = palette.green,
            .emphasis_3 = palette.magenta,
            .background = palette.gray,
        },
        .table_cell_unselected = .{
            .base = fg,
            .emphasis_0 = palette.orange,
            .emphasis_1 = palette.cyan,
            .emphasis_2 = palette.green,
            .emphasis_3 = palette.magenta,
            .background = palette.black,
        },
        .table_cell_selected = .{
            .base = fg,
            .emphasis_0 = palette.orange,
            .emphasis_1 = palette.cyan,
            .emphasis_2 = palette.green,
            .emphasis_3 = palette.magenta,
            .background = palette.bg,
        },
        .list_unselected = .{
            .base = palette.white,
            .emphasis_0 = palette.orange,
            .emphasis_1 = palette.cyan,
            .emphasis_2 = palette.green,
            .emphasis_3 = palette.magenta,
            .background = palette.black,
        },
        .list_selected = .{
            .base = palette.white,
            .emphasis_0 = palette.orange,
            .emphasis_1 = palette.cyan,
            .emphasis_2 = palette.green,
            .emphasis_3 = palette.magenta,
            .background = palette.bg,
        },
        .frame_unselected = null,
        .frame_selected = .{
            .base = palette.green,
            .emphasis_0 = palette.orange,
            .emphasis_1 = palette.cyan,
            .emphasis_2 = palette.magenta,
            .emphasis_3 = palette.brown,
            .background = .{ .eight_bit = 0 },
        },
        .frame_highlight = .{
            .base = palette.orange,
            .emphasis_0 = palette.magenta,
            .emphasis_1 = palette.purple,
            .emphasis_2 = palette.orange,
            .emphasis_3 = palette.orange,
            .background = .{ .eight_bit = 0 },
        },
        .exit_code_success = .{
            .base = palette.green,
            .emphasis_0 = palette.cyan,
            .emphasis_1 = palette.black,
            .emphasis_2 = palette.magenta,
            .emphasis_3 = palette.blue,
            .background = .{ .eight_bit = 0 },
        },
        .exit_code_error = .{
            .base = palette.red,
            .emphasis_0 = palette.yellow,
            .emphasis_1 = palette.gold,
            .emphasis_2 = palette.silver,
            .emphasis_3 = palette.purple,
            .background = .{ .eight_bit = 0 },
        },
        .multiplayer_user_colors = .{
            .player_1 = palette.magenta,
            .player_2 = palette.blue,
            .player_3 = palette.purple,
            .player_4 = palette.yellow,
            .player_5 = palette.cyan,
            .player_6 = palette.gold,
            .player_7 = palette.red,
            .player_8 = palette.silver,
            .player_9 = palette.pink,
            .player_10 = palette.brown,
        },
    };
}

// ---------------------------------------------------------------------------
// Event (subset — full type populated in later steps)
// ---------------------------------------------------------------------------

pub const Event = union(enum) {
    mode_update: ModeInfo,
    key: KeyWithModifier,
    mouse: Mouse,
    timer: f64,
    copy_to_clipboard: CopyDestination,
    system_clipboard_failure,
    input_received,
    visible: bool,
    permission_request_result: PermissionStatus,
    pane_closed: PaneId,
};

// ---------------------------------------------------------------------------
// Permission
// ---------------------------------------------------------------------------

pub const PermissionType = enum {
    read_application_state,
    change_application_state,
    open_files,
    run_commands,
    open_terminals_or_plugins,
    write_to_stdin,
    web_access,
    read_cli_pipes,
    message_and_launch_other_plugins,
    reconfigure,
    full_hd_access,
    start_web_server,
    intercept_input,
    read_pane_contents,
    run_actions_as_user,
    write_to_clipboard,
    read_session_environment_variables,
};

pub const PluginPermission = struct {
    name: []const u8,
    permissions: []const PermissionType,
};

// ---------------------------------------------------------------------------
// PermissionStatus, CopyDestination
// ---------------------------------------------------------------------------

pub const PermissionStatus = enum {
    granted,
    denied,
};

pub const CopyDestination = enum {
    system_clipboard,
    selection,
};

// ---------------------------------------------------------------------------
// PaneId
// ---------------------------------------------------------------------------

pub const PaneId = union(enum) {
    terminal: u32,
    plugin: u32,
};

// ---------------------------------------------------------------------------
// EventType (discriminant of Event)
// ---------------------------------------------------------------------------

pub const EventType = enum {
    mode_update,
    key,
    mouse,
    timer,
    copy_to_clipboard,
    system_clipboard_failure,
    input_received,
    visible,
    permission_request_result,
    pane_closed,
};

// ---------------------------------------------------------------------------
// ModeInfo
// ---------------------------------------------------------------------------

pub const ModeInfo = struct {
    mode: InputMode = .normal,
    base_mode: ?InputMode = null,
    style: Style = .{},
    capabilities: PluginCapabilities = .{},
    session_name: ?[]const u8 = null,
    editor: ?[]const u8 = null,
    shell: ?[]const u8 = null,
};

// ---------------------------------------------------------------------------
// PluginCapabilities
// ---------------------------------------------------------------------------

pub const PluginCapabilities = struct {};

// ---------------------------------------------------------------------------
// SessionInfo, PluginInfo
// ---------------------------------------------------------------------------

pub const SessionInfo = struct {
    name: []const u8,
};

pub const PluginInfo = struct {
    name: []const u8,
    description: []const u8 = "",
};

// ---------------------------------------------------------------------------
// TabInfo — tab metadata
// ---------------------------------------------------------------------------

pub const TabInfo = struct {
    position: usize,
    name: []const u8,
    active: bool,
    are_floating_panes_visible: bool,
    client_id: ?ClientId,
};

// ---------------------------------------------------------------------------
// PaneManifest — pane list for serialization
// ---------------------------------------------------------------------------

pub const PaneManifest = struct {
    panes: []const PaneInfo,
};

// ---------------------------------------------------------------------------
// PaneInfo — pane geometry metadata
// ---------------------------------------------------------------------------

pub const PaneInfo = struct {
    id: PaneId,
    x: usize,
    y: usize,
    width: usize,
    height: usize,
    is_focused: bool,
    is_fullscreen: bool,
};

// ---------------------------------------------------------------------------
// Helper functions
// ---------------------------------------------------------------------------

pub fn clientIdToColors(client_id: ClientId, colors: MultiplayerColors) ?struct { PaletteColor, PaletteColor } {
    const black = PaletteColor{ .eight_bit = consts.BLACK };
    return switch (client_id) {
        1 => .{ colors.player_1, black },
        2 => .{ colors.player_2, black },
        3 => .{ colors.player_3, black },
        4 => .{ colors.player_4, black },
        5 => .{ colors.player_5, black },
        6 => .{ colors.player_6, black },
        7 => .{ colors.player_7, black },
        8 => .{ colors.player_8, black },
        9 => .{ colors.player_9, black },
        10 => .{ colors.player_10, black },
        else => null,
    };
}

pub fn singleClientColor(colors: Palette) struct { PaletteColor, PaletteColor } {
    return .{ colors.green, colors.black };
}

// ---------------------------------------------------------------------------
// WebSharing
// ---------------------------------------------------------------------------

pub const WebSharing = enum {
    enabled,
    disabled,
};

// ---------------------------------------------------------------------------
// FileToOpen — file to open in editor
// ---------------------------------------------------------------------------

pub const FileToOpen = struct {
    path: []const u8,
    line_number: ?usize,
};

// ---------------------------------------------------------------------------
// LayoutInfo
// ---------------------------------------------------------------------------

pub const LayoutInfo = union(enum) {
    installed: []const u8,
    default_layout: []const u8,
};

pub const LayoutWithError = struct {
    layout: ?LayoutInfo,
    err: ?[]const u8,
};

// ---------------------------------------------------------------------------
// ConnectToSession
// ---------------------------------------------------------------------------

pub const ConnectToSession = struct {
    max_panes: ?usize,
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "zeg utils data UnblockCondition 条件判断" {
    try std.testing.expect(UnblockCondition.on_exit_success.isMet(0));
    try std.testing.expect(!UnblockCondition.on_exit_success.isMet(1));
    try std.testing.expect(UnblockCondition.on_exit_failure.isMet(1));
    try std.testing.expect(!UnblockCondition.on_exit_failure.isMet(0));
    try std.testing.expect(UnblockCondition.on_any_exit.isMet(0));
    try std.testing.expect(UnblockCondition.on_any_exit.isMet(1));
}

test "zeg utils data Direction 翻转正确" {
    try std.testing.expectEqual(Direction.right, Direction.left.invert());
    try std.testing.expectEqual(Direction.left, Direction.right.invert());
    try std.testing.expectEqual(Direction.down, Direction.up.invert());
    try std.testing.expectEqual(Direction.up, Direction.down.invert());
    try std.testing.expect(Direction.left.isHorizontal());
    try std.testing.expect(Direction.right.isHorizontal());
    try std.testing.expect(!Direction.up.isHorizontal());
    try std.testing.expect(Direction.up.isVertical());
}

test "zeg utils data Resize 翻转正确" {
    try std.testing.expectEqual(Resize.decrease, Resize.increase.invert());
    try std.testing.expectEqual(Resize.increase, Resize.decrease.invert());
}

test "zeg utils data ResizeStrategy 边界判断" {
    const s = ResizeStrategy.init(.increase, .left);
    try std.testing.expect(s.moveLeftBorderLeft());
    try std.testing.expect(!s.moveLeftBorderRight());
    try std.testing.expect(!s.moveRightBorderRight());
}

test "zeg utils data Direction isHorizontal/isVertical" {
    try std.testing.expect(Direction.left.isHorizontal());
    try std.testing.expect(!Direction.left.isVertical());
    try std.testing.expect(Direction.up.isVertical());
    try std.testing.expect(!Direction.up.isHorizontal());
}

test "zeg utils data ClientId 类型正确" {
    const id: ClientId = 42;
    try std.testing.expectEqual(@as(ClientId, 42), id);
}

test "zeg utils data PaletteColor eightbit 解析" {
    const c = PaletteColor{ .eight_bit = 5 };
    const rgb = c.asRgb();
    _ = rgb;
}

test "zeg utils data clientIdToColors 颜色分配" {
    const colors = MultiplayerColors{};
    const result = clientIdToColors(1, colors);
    try std.testing.expect(result != null);
    const result2 = clientIdToColors(42, colors);
    try std.testing.expect(result2 == null);
}

test "zeg utils data KeyWithModifier JSON 空修饰符" {
    const key = KeyWithModifier.init(BareKey{ .char = 'a' });
    const json = try std.json.Stringify.valueAlloc(std.testing.allocator, key, .{});
    defer std.testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(KeyWithModifier, std.testing.allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expect(std.meta.eql(key, parsed.value));
}

test "zeg utils data KeyWithModifier JSON Ctrl修饰符" {
    var mods = std.EnumSet(KeyModifier).empty;
    mods.insert(.ctrl);
    const key = KeyWithModifier.initWithModifiers(BareKey{ .char = 'p' }, mods);
    const json = try std.json.Stringify.valueAlloc(std.testing.allocator, key, .{});
    defer std.testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(KeyWithModifier, std.testing.allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expect(std.meta.eql(key, parsed.value));
}

test "zeg utils data KeyWithModifier JSON 多修饰符" {
    var mods = std.EnumSet(KeyModifier).empty;
    mods.insert(.ctrl);
    mods.insert(.alt);
    mods.insert(.shift);
    const key = KeyWithModifier.initWithModifiers(BareKey{ .char = 'x' }, mods);
    const json = try std.json.Stringify.valueAlloc(std.testing.allocator, key, .{});
    defer std.testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(KeyWithModifier, std.testing.allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expect(std.meta.eql(key, parsed.value));
}

test "zeg utils data KeyWithModifier JSON F键" {
    const key = KeyWithModifier.init(BareKey{ .f = 1 });
    const json = try std.json.Stringify.valueAlloc(std.testing.allocator, key, .{});
    defer std.testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(KeyWithModifier, std.testing.allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expect(std.meta.eql(key, parsed.value));
}

test "zeg utils data KeyWithModifier JSON Ctrl+P 查 keybinds" {
    const allocator = std.testing.allocator;
    var mods = std.EnumSet(KeyModifier).empty;
    mods.insert(.ctrl);
    const key = KeyWithModifier.initWithModifiers(BareKey{ .char = 'p' }, mods);
    const json = try std.json.Stringify.valueAlloc(allocator, key, .{});
    defer allocator.free(json);
    const parsed = try std.json.parseFromSlice(KeyWithModifier, allocator, json, .{});
    defer parsed.deinit();

    // Verify it looks up correctly in keybinds
    var kb = @import("input/keybinds.zig").Keybinds.init(allocator);
    defer kb.deinit();
    kb.populateDefaults(allocator);
    const actions = kb.getActionsForKeyInMode(.normal, parsed.value) orelse return error.TestUnexpectedResult;
    try std.testing.expect(actions.len > 0);
    try std.testing.expect(actions[0] == .switch_to_mode);
}

test "zeg utils data truncateTitle 统一最长30字符" {
    // Short strings are untouched.
    try std.testing.expectEqualStrings("dev", truncateTitle("dev"));

    // ASCII: exactly 30 characters pass, the 31st is dropped.
    const ok = "abcdefghijklmnopqrstuvwxyz0123"; // 30
    try std.testing.expectEqual(@as(usize, 30), ok.len);
    try std.testing.expectEqual(@as(usize, MAX_TITLE_CHARS), countTitleChars(ok));
    try std.testing.expectEqualStrings(ok, truncateTitle(ok));
    try std.testing.expectEqualStrings(ok, truncateTitle(ok ++ "456789"));

    // Multi-byte characters count as one character each (never split).
    const cjk = "标签标题会话标题标签标题会话标题标签标题会话标题标签标题会话"; // 30 x 3-byte characters
    try std.testing.expectEqual(@as(usize, 30), countTitleChars(cjk));
    const trimmed = truncateTitle(cjk ++ "多余");
    try std.testing.expectEqual(@as(usize, 30 * 3), trimmed.len);
    try std.testing.expectEqualStrings(cjk, trimmed);
    try std.testing.expect(std.unicode.utf8ValidateSlice(trimmed));
}

test "zeg utils data truncateTitleMiddleAlloc 省略中间保留两头" {
    const allocator = std.testing.allocator;

    const short = try truncateTitleMiddleAlloc(allocator, "dev", MAX_TITLE_CHARS);
    defer allocator.free(short);
    try std.testing.expectEqualStrings("dev", short);

    const path = "Vim: /Users/demo/works/zeg/src/file_tree.zig";
    const elided = try truncateTitleMiddleAlloc(allocator, path, MAX_TITLE_CHARS);
    defer allocator.free(elided);
    try std.testing.expectEqual(@as(usize, MAX_TITLE_CHARS), countTitleChars(elided));
    try std.testing.expect(std.mem.startsWith(u8, elided, "Vim: /Users"));
    try std.testing.expect(std.mem.endsWith(u8, elided, "file_tree.zig"));
    try std.testing.expect(std.mem.indexOf(u8, elided, "…") != null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(elided));

    const cjk = "标签标题会话标题标签标题会话标题标签标题会话标题标签标题会话标题标签标题会话标题";
    const elided_cjk = try truncateTitleMiddleAlloc(allocator, cjk, MAX_TITLE_CHARS);
    defer allocator.free(elided_cjk);
    try std.testing.expectEqual(@as(usize, MAX_TITLE_CHARS), countTitleChars(elided_cjk));
    try std.testing.expect(std.unicode.utf8ValidateSlice(elided_cjk));
    try std.testing.expect(std.mem.startsWith(u8, elided_cjk, truncateTitleN(cjk, 14)));
    try std.testing.expect(std.mem.endsWith(u8, elided_cjk, truncateTitleRightN(cjk, 15)));

    const one = try truncateTitleMiddleAlloc(allocator, path, 1);
    defer allocator.free(one);
    try std.testing.expectEqualStrings("…", one);

    const zero = try truncateTitleMiddleAlloc(allocator, path, 0);
    defer allocator.free(zero);
    try std.testing.expectEqual(@as(usize, 0), zero.len);
}

test "zeg utils data truncateTitleRightN 取尾部字符" {
    try std.testing.expectEqualStrings("ef", truncateTitleRightN("abcdef", 2));
    try std.testing.expectEqualStrings("abcdef", truncateTitleRightN("abcdef", 6));
    try std.testing.expectEqualStrings("", truncateTitleRightN("abcdef", 0));
    try std.testing.expectEqualStrings("标题", truncateTitleRightN("会话标题", 2));
}

test "zeg utils data appendTitle 追加不超上限" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);

    appendTitle(&buf, std.testing.allocator, "hello");
    appendTitle(&buf, std.testing.allocator, " world");
    try std.testing.expectEqualStrings("hello world", buf.items);

    // Fill up to the limit, then verify extra input is ignored.
    appendTitle(&buf, std.testing.allocator, "0123456789abcdefghijklmnopqrstuvwxyz");
    try std.testing.expectEqual(@as(usize, MAX_TITLE_CHARS), countTitleChars(buf.items));
    appendTitle(&buf, std.testing.allocator, "overflow");
    try std.testing.expectEqual(@as(usize, MAX_TITLE_CHARS), countTitleChars(buf.items));
}

/// Build `ESC [ A` / `ESC [ 1;<mod> A` style cursor sequences.
fn legacyCsiCursor(buf: []u8, final: u8, mod_num: u8) ?[]const u8 {
    if (mod_num == 1) {
        if (buf.len < 3) return null;
        buf[0] = 0x1b;
        buf[1] = '[';
        buf[2] = final;
        return buf[0..3];
    }
    return std.fmt.bufPrint(buf, "\x1b[1;{d}{c}", .{ mod_num, final }) catch null;
}

test "zeg utils data KeyWithModifier legacyBytes Ctrl+C" {
    var buf: [24]u8 = undefined;
    var mods = std.EnumSet(KeyModifier).empty;
    mods.insert(.ctrl);
    const ctrl_c = KeyWithModifier.initWithModifiers(.{ .char = 'c' }, mods);
    try std.testing.expectEqualSlices(u8, &.{0x03}, ctrl_c.legacyBytes(&buf).?);

    const ctrl_shift_c = KeyWithModifier.initWithModifiers(.{ .char = 'C' }, mods);
    try std.testing.expectEqualSlices(u8, &.{0x03}, ctrl_shift_c.legacyBytes(&buf).?);

    const enter = KeyWithModifier.init(.enter);
    try std.testing.expectEqualSlices(u8, &.{'\r'}, enter.legacyBytes(&buf).?);

    const tab = KeyWithModifier.init(.tab);
    try std.testing.expectEqualSlices(u8, &.{'\t'}, tab.legacyBytes(&buf).?);

    const up = KeyWithModifier.init(.up);
    try std.testing.expectEqualSlices(u8, &.{ 0x1b, '[', 'A' }, up.legacyBytes(&buf).?);

    var alt_ctrl = std.EnumSet(KeyModifier).empty;
    alt_ctrl.insert(.alt);
    alt_ctrl.insert(.ctrl);
    const alt_ctrl_c = KeyWithModifier.initWithModifiers(.{ .char = 'c' }, alt_ctrl);
    try std.testing.expectEqualSlices(u8, &.{ 0x1b, 0x03 }, alt_ctrl_c.legacyBytes(&buf).?);
}

test "zeg utils data appendPrintableInput 过滤控制字符与转义序列" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    // Tab, arrow key (CSI), window-title (OSC), DEL, plus UTF-8 text.
    appendPrintableInput(&buf, std.testing.allocator, "a\tb\x1b[Ac\x1b]0;title\x07d\x7f中");
    try std.testing.expectEqualStrings("abcd中", buf.items);
}

test "zeg utils data appendPasteText 去除 ANSI 颜色和控制序列" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    const src = "\x1b[31mred\x1b[0m \x1b[48;5;236mBG\x1b[49m " ++
        "\x1b]8;;http://example.com\x1b\\link\x1b]8;;\x1b\\ " ++
        "\x1b[2J\tcol\r\n中文\x1b[1m!\x1b[0m";
    appendPasteText(&buf, std.testing.allocator, src);
    // Colours, background, hyperlink OSC, clear-screen and SGR reset are gone;
    // spaces, the tab, the (normalized) newline and UTF-8 text remain.
    try std.testing.expectEqualStrings("red BG link \tcol\n中文!", buf.items);
}

test "zeg utils data appendPasteText 保留文本并丢弃其它控制字符" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    // BEL, BS, DEL and a C1 control (U+0080) are control characters; CRLF and
    // a lone CR become single LFs; invalid UTF-8 is dropped.
    appendPasteText(&buf, std.testing.allocator, "\x07a\x08b\x7fc\xc2\x80d\r\ne\rf\xff");
    try std.testing.expectEqualStrings("abcd\ne\nf", buf.items);
}

test "zeg utils data appendPasteText 未终止的转义序列整体丢弃" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    appendPasteText(&buf, std.testing.allocator, "a\x1b[31");
    try std.testing.expectEqualStrings("a", buf.items);
}

test "zeg utils data appendTitle 忽略控制字符与方向键序列" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    appendTitle(&buf, std.testing.allocator, "ab\x1b[Ac\td");
    try std.testing.expectEqualStrings("abcd", buf.items);
}
