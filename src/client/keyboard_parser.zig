/// Kitty keyboard parser — stateful cross-chunk parsing of the Kitty keyboard protocol.
/// Handles CSI sequences with modifiers, tilde sequences, and u/~ terminators.
const std = @import("std");
const utils = @import("utils");
const data = utils.data;

/// A parsed key together with the exact bytes it was parsed from.
///
/// The server needs the original bytes to forward unbound keys to the pane
/// verbatim (locked mode, and normal-mode pass-through). Re-encoding a
/// `KeyWithModifier` is lossy — e.g. arrows/function keys have no canonical
/// single form — so the raw slice is carried along instead.
pub const ParsedKey = struct {
    key: data.KeyWithModifier,
    /// Owned by the caller (allocated with the parser's allocator).
    raw: []u8,
    /// True when `raw` is the content of a bracketed paste (the terminal's
    /// `ESC[200~ ... ESC[201~` wrapper). In that case `key` is a dummy and
    /// `raw` is the pasted text, forwarded as a whole.
    is_paste: bool = false,
    /// True when `raw` is a Kitty keyboard-protocol sequence. The server
    /// re-serializes such keys to classic xterm bytes before writing them to
    /// a pane (e.g. Ctrl+C -> 0x03) unless the pane understands Kitty input.
    is_kitty: bool = false,
};

/// Free a slice returned by `feed` / `processEscTimeout`.
pub fn freeParsedKeys(allocator: std.mem.Allocator, keys: []ParsedKey) void {
    for (keys) |k| allocator.free(k.raw);
    allocator.free(keys);
}

fn appendParsed(
    keys: *std.ArrayList(ParsedKey),
    allocator: std.mem.Allocator,
    key: data.KeyWithModifier,
    raw: []const u8,
    is_kitty: bool,
) !void {
    const copy = try allocator.dupe(u8, raw);
    keys.append(allocator, .{ .key = key, .raw = copy, .is_kitty = is_kitty }) catch |e| {
        allocator.free(copy);
        return e;
    };
}

/// Kitty keyboard parser state.
pub const KittyKeyboardParser = struct {
    allocator: std.mem.Allocator,
    buf: std.ArrayListUnmanaged(u8),
    in_sequence: bool,
    /// True while accumulating a bracketed paste (between `ESC[200~` and
    /// `ESC[201~`). Content is collected in `paste_buf` verbatim.
    paste_mode: bool,
    paste_buf: std.ArrayListUnmanaged(u8),

    pub fn init(allocator: std.mem.Allocator) KittyKeyboardParser {
        return KittyKeyboardParser{
            .allocator = allocator,
            .buf = .empty,
            .in_sequence = false,
            .paste_mode = false,
            .paste_buf = .empty,
        };
    }

    pub fn deinit(self: *KittyKeyboardParser) void {
        self.buf.deinit(self.allocator);
        self.paste_buf.deinit(self.allocator);
    }

    /// Returns true if the parser is waiting for more bytes after receiving ESC.
    /// The caller should use a short poll timeout and call processEscTimeout on
    /// timeout to disambiguate standalone ESC from Alt+key.
    pub fn isEscPending(self: *KittyKeyboardParser) bool {
        return self.in_sequence and self.buf.items.len > 0 and self.buf.items[0] == 0x1b;
    }

    /// Disambiguate a pending ESC — called after a short timeout when no
    /// subsequent bytes arrived. Emits standalone ESC if buf has only \x1b,
    /// or Alt+key for ESC+char. Remaining bytes (if any) are left in the
    /// buffer for the next feed() call to process.
    pub fn processEscTimeout(self: *KittyKeyboardParser) ![]ParsedKey {
        var keys: std.ArrayList(ParsedKey) = .empty;
        errdefer {
            for (keys.items) |k| self.allocator.free(k.raw);
            keys.deinit(self.allocator);
        }

        if (self.buf.items.len == 0 or self.buf.items[0] != 0x1b) {
            self.in_sequence = false;
            return try keys.toOwnedSlice(self.allocator);
        }

        var consume: usize = 0;
        if (self.buf.items.len == 1) {
            // Standalone ESC
            try appendParsed(&keys, self.allocator, data.KeyWithModifier.init(data.BareKey{ .esc = {} }), self.buf.items[0..1], false);
            consume = 1;
        } else {
            // ESC + additional bytes — treat as Alt+key for the first char
            var mods = std.EnumSet(data.KeyModifier).empty;
            mods.insert(.alt);
            const c = self.buf.items[1];
            if (c >= 1 and c <= 26) {
                mods.insert(.ctrl);
                try appendParsed(&keys, self.allocator, data.KeyWithModifier.initWithModifiers(data.BareKey{ .char = c + 96 }, mods), self.buf.items[0..2], false);
            } else {
                try appendParsed(&keys, self.allocator, data.KeyWithModifier.initWithModifiers(data.BareKey{ .char = c }, mods), self.buf.items[0..2], false);
            }
            consume = 2;
        }

        self.in_sequence = false;

        // Remove consumed bytes; remaining bytes stay in buf and will be
        // processed by the next feed() call with fresh in_sequence=false state.
        _ = self.buf.replaceRange(self.allocator, 0, consume, &.{}) catch {};

        return try keys.toOwnedSlice(self.allocator);
    }

    /// Feed bytes into the parser. Returns all complete keys parsed from the buffer.
    /// Caller owns the returned slice (allocated with self.allocator).
    pub fn feed(self: *KittyKeyboardParser, bytes: []const u8) ![]ParsedKey {
        try self.buf.appendSlice(self.allocator, bytes);

        var keys: std.ArrayList(ParsedKey) = .empty;
        errdefer {
            for (keys.items) |k| self.allocator.free(k.raw);
            keys.deinit(self.allocator);
        }

        var pos: usize = 0;
        while (pos < self.buf.items.len) {
            const b = self.buf.items[pos];

            // Bracketed paste: the terminal wraps pasted text in
            // ESC[200~ ... ESC[201~. Accumulate the content verbatim (it may
            // contain newlines/tabs that must not be treated as keys) and
            // emit it as a single paste once the end marker arrives.
            if (self.paste_mode) {
                const end_marker = "\x1b[201~";
                const rest = self.buf.items[pos..];
                if (std.mem.indexOf(u8, rest, end_marker)) |idx| {
                    try self.paste_buf.appendSlice(self.allocator, rest[0..idx]);
                    const content = try self.paste_buf.toOwnedSlice(self.allocator);
                    self.paste_buf = .empty;
                    try keys.append(self.allocator, .{
                        .key = data.KeyWithModifier.init(data.BareKey{ .char = 0 }),
                        .raw = content,
                        .is_paste = true,
                    });
                    self.paste_mode = false;
                    pos += idx + end_marker.len;
                } else {
                    // Hold back a potential partial end marker at the tail.
                    const keep = @min(rest.len, end_marker.len - 1);
                    if (rest.len > keep) {
                        try self.paste_buf.appendSlice(self.allocator, rest[0 .. rest.len - keep]);
                        pos += rest.len - keep;
                    }
                    break;
                }
                continue;
            }
            if (std.mem.startsWith(u8, self.buf.items[pos..], "\x1b[200~")) {
                self.paste_mode = true;
                self.in_sequence = false;
                self.paste_buf.clearRetainingCapacity();
                pos += "\x1b[200~".len;
                continue;
            }

            if (self.in_sequence) {
                // We're inside an escape sequence — look for the terminator
                const seq_start = pos;
                const seq_end = findSequenceEnd(self.buf.items, seq_start) orelse {
                    // Sequence not yet complete — keep buffered, exit loop
                    break;
                };
                const seq = self.buf.items[seq_start..seq_end];
                // Terminal responses (OSC `\x1b]...`, e.g. the color replies
                // to our startup queries) must NOT be forwarded as keys: the
                // parser would emit `.char 0` for them and the server would
                // type a NUL into the focused pane.
                if (seq.len < 2 or seq[1] != ']') {
                    const key = self.parseSequence(seq);
                    // Kitty CSI-u (and modified tilde) sequences carry the
                    // original key + modifiers; the pane needs legacy bytes.
                    const is_kitty = seq.len >= 3 and seq[0] == 0x1b and
                        seq[1] == '[' and
                        (seq[seq.len - 1] == 'u' or
                            (seq[seq.len - 1] == '~' and
                                std.mem.indexOfScalar(u8, seq, ';') != null));
                    try appendParsed(&keys, self.allocator, key, seq, is_kitty);
                }
                pos = seq_end;
                self.in_sequence = false;
            } else if (b == 0x1b) {
                // Start of an escape sequence
                // Check if there's a complete sequence already in buffer
                if (findSequenceEnd(self.buf.items, pos)) |_| {
                    self.in_sequence = true;
                    // continue loop to parse it
                    continue;
                } else {
                    // Partial sequence — wait for more bytes
                    self.in_sequence = true;
                    break;
                }
            } else if (b < 0x20 or b == 0x7f) {
                // Control character (DEL at 0x7f = Backspace, others are Ctrl+letter)
                const key = parseControlChar(b);
                try appendParsed(&keys, self.allocator, key, self.buf.items[pos .. pos + 1], false);
                pos += 1;
            } else if (b >= 0x80) {
                // Multi-byte UTF-8 sequence — decode the full codepoint
                const seq_len = std.unicode.utf8ByteSequenceLength(b) catch {
                    // Invalid lead byte — skip it
                    pos += 1;
                    continue;
                };
                if (pos + seq_len > self.buf.items.len) {
                    // Incomplete sequence — wait for more bytes
                    break;
                }
                const codepoint = std.unicode.utf8Decode(self.buf.items[pos .. pos + seq_len]) catch {
                    // Invalid UTF-8 — skip the lead byte
                    pos += 1;
                    continue;
                };
                const key = data.KeyWithModifier.init(data.BareKey{ .char = codepoint });
                try appendParsed(&keys, self.allocator, key, self.buf.items[pos .. pos + seq_len], false);
                pos += seq_len;
            } else {
                // Printable ASCII character
                const key = data.KeyWithModifier.init(data.BareKey{ .char = b });
                try appendParsed(&keys, self.allocator, key, self.buf.items[pos .. pos + 1], false);
                pos += 1;
            }
        }

        // Remove consumed bytes from buffer
        if (pos > 0) {
            _ = self.buf.replaceRange(self.allocator, 0, pos, &.{}) catch {};
        }

        return try keys.toOwnedSlice(self.allocator);
    }

    /// Find the end of an escape sequence starting at `start`.
    /// Returns the index after the final byte (terminator), or null if incomplete.
    fn findSequenceEnd(buf: []const u8, start: usize) ?usize {
        if (start >= buf.len or buf[start] != 0x1b) return null;
        const i = start + 1;
        if (i >= buf.len) return null;

        return switch (buf[i]) {
            '[' => findCsiEnd(buf, i + 1),
            'O' => if (i + 1 < buf.len) i + 2 else null,
            ']' => findOscEnd(buf, i + 1),
            else => i + 1, // ESC + one byte (e.g., ESC followed by a simple char)
            // Note: standalone ESC is not handled here — it waits for more data
            // in feed() because findSequenceEnd returns null when buf has only ESC.
            // This is resolved by the caller via processEscTimeout after a delay.
        };
    }

    fn findCsiEnd(buf: []const u8, start: usize) ?usize {
        var i = start;
        while (i < buf.len) : (i += 1) {
            const b = buf[i];
            // CSI terminator: A-Z, a-z, or ~
            if ((b >= 'A' and b <= 'Z') or (b >= 'a' and b <= 'z') or b == '~') {
                return i + 1;
            }
        }
        return null;
    }

    fn findOscEnd(buf: []const u8, start: usize) ?usize {
        var i = start;
        while (i < buf.len) : (i += 1) {
            if (buf[i] == 0x07) return i + 1; // BEL
            if (buf[i] == 0x1b and i + 1 < buf.len and buf[i + 1] == '\\') return i + 2; // ST
        }
        return null;
    }

    /// Parse a complete escape sequence into a KeyWithModifier.
    fn parseSequence(self: *KittyKeyboardParser, seq: []const u8) data.KeyWithModifier {
        if (seq.len < 2 or seq[0] != 0x1b) {
            return data.KeyWithModifier.init(data.BareKey{ .char = seq[0] });
        }

        return switch (seq[1]) {
            '[' => self.parseCsiVariant(seq),
            'O' => self.parseSs3(seq),
            ']' => data.KeyWithModifier.init(data.BareKey{ .char = 0 }), // OSC — ignore
            else => blk: {
                // ESC + single char = Alt+key (e.g., \x1b h → Alt+H)
                if (seq.len >= 2) {
                    var mods = std.EnumSet(data.KeyModifier).empty;
                    mods.insert(.alt);
                    const c = seq[1];
                    if (c >= 1 and c <= 26) {
                        // ESC + Ctrl+letter (e.g., \x1b \x01 → Alt+Ctrl+A)
                        mods.insert(.ctrl);
                        break :blk data.KeyWithModifier.initWithModifiers(data.BareKey{ .char = c + 96 }, mods);
                    }
                    break :blk data.KeyWithModifier.initWithModifiers(data.BareKey{ .char = c }, mods);
                }
                break :blk data.KeyWithModifier.init(data.BareKey{ .esc = {} });
            },
        };
    }

    fn parseCsiVariant(self: *KittyKeyboardParser, seq: []const u8) data.KeyWithModifier {
        if (seq.len < 3) return data.KeyWithModifier.init(.esc);

        // SGR mouse: \x1b[<...
        if (seq[2] == '<') return self.parseSgrMouse(seq);

        // Kitty protocol: ends with u or ~
        const final_byte = seq[seq.len - 1];
        if (final_byte == 'u') return self.parseKittySequence(seq);
        if (final_byte == '~') {
            // Could be CSI tilde or Kitty protocol
            // Check for modifier prefix (semicolon before the number)
            var semi: usize = 2;
            while (semi < seq.len - 1 and seq[semi] != ';') : (semi += 1) {}
            if (semi < seq.len - 1 and semi > 2) {
                return self.parseKittySequence(seq);
            }
            return self.parseCsiTilde(seq);
        }

        // Simple CSI: \x1b[...X
        return self.parseCsiSequence(seq);
    }

    fn parseSgrMouse(self: *KittyKeyboardParser, seq: []const u8) data.KeyWithModifier {
        _ = self;
        if (seq.len < 6) return data.KeyWithModifier.init(data.BareKey{ .char = 0 });
        const final = seq[seq.len - 1];
        if (final != 'M' and final != 'm') return data.KeyWithModifier.init(data.BareKey{ .char = 0 });

        // Parse Cb;Cx;Cy
        var parts: [3]i32 = .{ 0, 0, 0 };
        var pi: usize = 0;
        var num_start: usize = 3; // after \x1b[<
        var i: usize = 3;
        while (i < seq.len - 1 and pi < 3) : (i += 1) {
            if (seq[i] == ';') {
                parts[pi] = std.fmt.parseInt(i32, seq[num_start..i], 10) catch return data.KeyWithModifier.init(data.BareKey{ .char = 0 });
                pi += 1;
                num_start = i + 1;
            }
        }
        if (pi == 2) {
            parts[pi] = std.fmt.parseInt(i32, seq[num_start .. seq.len - 1], 10) catch return data.KeyWithModifier.init(data.BareKey{ .char = 0 });
        }

        const cb = parts[0];
        const cx = parts[1];
        const cy = parts[2];

        const event_type: utils.input.mouse.MouseEventType = if (final == 'M') .press else .release;
        const motion = (cb & 32) != 0;
        const is_wheel = (cb & 64) != 0;
        // Low two bits are the button code (0=left, 1=middle, 2=right, 3=none).
        const btn = cb & 0x3;

        const mouse_ev = utils.input.mouse.MouseEvent{
            .event_type = if (motion) .motion else event_type,
            // Wheel events (Cb >= 64) also carry button code 0/1 in the low
            // bits; do not report them as a left/middle button or the server
            // re-encodes the scroll as a click instead of a scroll.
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
        return data.KeyWithModifier.init(data.BareKey{ .mouse_event = mouse_ev });
    }

    /// Parse a complete CSI sequence.
    fn parseCsiSequence(_self: *KittyKeyboardParser, bytes: []const u8) data.KeyWithModifier {
        _ = _self;
        // CSI sequence: \x1b[...X where X is the final byte
        if (bytes.len < 3 or bytes[0] != 0x1b or bytes[1] != '[') {
            return data.KeyWithModifier.init(data.BareKey{ .char = bytes[0] });
        }

        const final_byte = bytes[bytes.len - 1];
        var modifiers = std.EnumSet(data.KeyModifier).empty;

        // Check for modifier parameter after ';'
        var i: usize = 2;
        while (i < bytes.len - 1) : (i += 1) {
            if (bytes[i] == ';') {
                if (i + 2 < bytes.len) {
                    // xterm/Kitty modifier parameters are 1-based: value =
                    // 1 + shift(1) + alt(2) + ctrl(4) + super(8).
                    const wire = bytes[i + 1] - '0';
                    const mod_val = if (wire > 0) wire - 1 else 0;
                    if (mod_val & 1 != 0) modifiers.insert(.shift);
                    if (mod_val & 2 != 0) modifiers.insert(.alt);
                    if (mod_val & 4 != 0) modifiers.insert(.ctrl);
                    if (mod_val & 8 != 0) modifiers.insert(.super);
                }
                break;
            }
        }

        const bare: data.BareKey = switch (final_byte) {
            'A' => .up,
            'B' => .down,
            'C' => .right,
            'D' => .left,
            'H' => .home,
            'F' => .end,
            'P' => data.BareKey{ .f = 1 },
            'Q' => data.BareKey{ .f = 2 },
            'R' => data.BareKey{ .f = 3 },
            'S' => data.BareKey{ .f = 4 },
            'Z' => data.BareKey{ .tab = {} }, // Shift+Tab
            else => data.BareKey{ .char = final_byte },
        };

        if (modifiers.count() > 0) return data.KeyWithModifier.initWithModifiers(bare, modifiers);
        return data.KeyWithModifier.init(bare);
    }

    /// Parse a CSI tilde sequence: \x1b[N~ or \x1b[N;M~
    fn parseCsiTilde(_self: *KittyKeyboardParser, bytes: []const u8) data.KeyWithModifier {
        _ = _self;
        if (bytes.len < 4 or bytes[0] != 0x1b or bytes[1] != '[') {
            return data.KeyWithModifier.init(data.BareKey{ .char = bytes[0] });
        }

        const num_start: usize = 2;
        var num_end: usize = num_start;
        while (num_end < bytes.len and bytes[num_end] >= '0' and bytes[num_end] <= '9') : (num_end += 1) {}

        const num = std.fmt.parseInt(u8, bytes[num_start..num_end], 10) catch
            return data.KeyWithModifier.init(data.BareKey{ .char = bytes[0] });

        var modifiers = std.EnumSet(data.KeyModifier).empty;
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

        const bare: data.BareKey = switch (num) {
            1 => .home,
            2 => .insert,
            3 => .delete,
            4 => .end,
            5 => .page_up,
            6 => .page_down,
            7 => .home,
            8 => .end,
            11...15 => data.BareKey{ .f = num - 10 },
            17...21 => data.BareKey{ .f = num - 11 },
            23, 24 => data.BareKey{ .f = num - 12 },
            else => return data.KeyWithModifier.init(data.BareKey{ .char = bytes[0] }),
        };

        if (modifiers.count() > 0) return data.KeyWithModifier.initWithModifiers(bare, modifiers);
        return data.KeyWithModifier.init(bare);
    }

    /// Parse a Kitty keyboard protocol sequence (u/~ terminators).
    fn parseKittySequence(self: *KittyKeyboardParser, bytes: []const u8) data.KeyWithModifier {
        // Kitty protocol uses 'u' or '~' as terminator with modifier encoding
        if (bytes.len < 4) {
            return data.KeyWithModifier.init(data.BareKey{ .char = bytes[0] });
        }

        const final_byte = bytes[bytes.len - 1];
        if (final_byte != 'u' and final_byte != '~') {
            return self.parseCsiSequence(bytes);
        }

        // Kitty keyboard protocol: CSI <code> ; <modifiers>[:<event>] u
        // (the parameter order is code first, then modifiers — matching the
        // spec, so Ctrl+Shift+<key> and friends are distinguishable).
        const body_end = bytes.len - 1; // index of 'u'/'~'
        var semi_idx: usize = 2;
        while (semi_idx < body_end and bytes[semi_idx] != ';' and bytes[semi_idx] != ':') : (semi_idx += 1) {}
        const code = std.fmt.parseInt(u32, bytes[2..semi_idx], 10) catch
            return self.parseCsiSequence(bytes);

        // Kitty protocol modifier encoding: 1=shift, 2=alt, 4=ctrl, 8=super
        var modifiers = std.EnumSet(data.KeyModifier).empty;
        if (semi_idx < body_end and bytes[semi_idx] == ';') {
            var mod_end: usize = semi_idx + 1;
            while (mod_end < body_end and bytes[mod_end] >= '0' and bytes[mod_end] <= '9') : (mod_end += 1) {}
            const wire = std.fmt.parseInt(u8, bytes[semi_idx + 1 .. mod_end], 10) catch 0;
            // Kitty encodes modifiers as 1 + bitmask (Ctrl alone is 5, not 4).
            const mod_val = if (wire > 0) wire - 1 else 0;
            if (mod_val & 1 != 0) modifiers.insert(.shift);
            if (mod_val & 2 != 0) modifiers.insert(.alt);
            if (mod_val & 4 != 0) modifiers.insert(.ctrl);
            if (mod_val & 8 != 0) modifiers.insert(.super);
        }

        // Decode the key code (Kitty protocol uses Unicode code points)
        const bare: data.BareKey = if (final_byte == '~') self.decodeTildeCode(code) else self.decodeKittyCode(code);

        if (modifiers.count() > 0) return data.KeyWithModifier.initWithModifiers(bare, modifiers);
        return data.KeyWithModifier.init(bare);
    }

    fn decodeTildeCode(_self: *KittyKeyboardParser, code: u32) data.BareKey {
        _ = _self;
        return switch (code) {
            1 => .home,
            2 => .insert,
            3 => .delete,
            4 => .end,
            5 => .page_up,
            6 => .page_down,
            else => data.BareKey{ .char = @intCast(code) },
        };
    }

    fn decodeKittyCode(_self: *KittyKeyboardParser, code: u32) data.BareKey {
        _ = _self;
        return switch (code) {
            // Kitty reports functional keys with their ASCII control code.
            0 => data.BareKey{ .char = 0 }, // NUL / Ctrl+Space
            8, 127 => .backspace,
            9 => .tab,
            13 => .enter,
            27 => .esc,
            // Kitty functional-key private-use range (report-all-keys mode).
            57348 => .insert,
            57349 => .delete,
            57350 => .left,
            57351 => .right,
            57352 => .up,
            57353 => .down,
            57354 => .page_up,
            57355 => .page_down,
            57356 => .home,
            57357 => .end,
            57364...57375 => data.BareKey{ .f = @intCast(code - 57363) },
            else => if (code <= 0x10FFFF)
                data.BareKey{ .char = @intCast(code) }
            else
                data.BareKey{ .char = 0 },
        };
    }

    /// Parse an SS3 sequence: \x1bO... (F1-F4, Home, End in some terminals)
    fn parseSs3(self: *KittyKeyboardParser, seq: []const u8) data.KeyWithModifier {
        _ = self;
        if (seq.len >= 3) {
            return switch (seq[2]) {
                'P' => data.KeyWithModifier.init(data.BareKey{ .f = 1 }),
                'Q' => data.KeyWithModifier.init(data.BareKey{ .f = 2 }),
                'R' => data.KeyWithModifier.init(data.BareKey{ .f = 3 }),
                'S' => data.KeyWithModifier.init(data.BareKey{ .f = 4 }),
                'H' => data.KeyWithModifier.init(.home),
                'F' => data.KeyWithModifier.init(.end),
                else => data.KeyWithModifier.init(data.BareKey{ .char = seq[2] }),
            };
        }
        return data.KeyWithModifier.init(.esc);
    }
};

/// Parse a single control character into a KeyWithModifier.
/// Matches the original Rust upstream logic: 0x08 = Ctrl+H, 0x7f = Backspace.
fn parseControlChar(b: u8) data.KeyWithModifier {
    return switch (b) {
        0x09 => data.KeyWithModifier.init(.tab),
        0x0a, 0x0d => data.KeyWithModifier.init(.enter),
        0x7f => data.KeyWithModifier.init(.backspace), // Only DEL is backspace
        0x1b => data.KeyWithModifier.init(.esc),
        0x01...0x07, 0x08, 0x0b, 0x0c, 0x0e...0x1a => blk: {
            // Ctrl+letter: 0x01 = Ctrl+A, ..., 0x1a = Ctrl+Z
            // (0x09 tab, 0x0a/0x0d enter, 0x1b esc, 0x7f backspace handled above)
            var mods = std.EnumSet(data.KeyModifier).empty;
            mods.insert(.ctrl);
            break :blk data.KeyWithModifier.initWithModifiers(data.BareKey{ .char = b + 96 }, mods);
        },
        // The remaining C0 controls are Ctrl + punctuation. Terminals without
        // the Kitty protocol encode `Ctrl+=` as the masked character
        // (`'=' & 0x1f` = 0x1d = Ctrl+]), so these must be spelled as the
        // Ctrl+punctuation keys rather than as raw control characters.
        0x1c => ctrlChar('\\'),
        0x1d => ctrlChar(']'),
        0x1e => ctrlChar('^'),
        0x1f => ctrlChar('_'),
        else => data.KeyWithModifier.init(data.BareKey{ .char = b }),
    };
}

/// A Ctrl+punctuation key from its C0 control byte (`0x1c` = Ctrl+`\\`, ...).
fn ctrlChar(ch: u21) data.KeyWithModifier {
    var mods = std.EnumSet(data.KeyModifier).empty;
    mods.insert(.ctrl);
    return data.KeyWithModifier.initWithModifiers(data.BareKey{ .char = ch }, mods);
}

test "zeg client keyboard parser 控制字节 0x1c-0x1f 映射为 Ctrl+标点" {
    const allocator = std.testing.allocator;
    var parser = KittyKeyboardParser.init(allocator);
    defer parser.deinit();

    // Terminals without the Kitty protocol encode Ctrl+= as `'=' & 0x1f`
    // = 0x1d (Ctrl+]); the other C0 controls are the matching punctuation.
    const cases = [_]struct { byte: u8, ch: u21 }{
        .{ .byte = 0x1c, .ch = '\\' },
        .{ .byte = 0x1d, .ch = ']' },
        .{ .byte = 0x1e, .ch = '^' },
        .{ .byte = 0x1f, .ch = '_' },
    };
    for (cases) |case| {
        const keys = try parser.feed(&[_]u8{case.byte});
        defer freeParsedKeys(allocator, keys);
        try std.testing.expectEqual(@as(usize, 1), keys.len);
        try std.testing.expectEqual(case.ch, keys[0].key.bare_key.char);
        try std.testing.expect(keys[0].key.key_modifiers.contains(.ctrl));
        try std.testing.expectEqual(@as(usize, 1), keys[0].key.key_modifiers.count());
        try std.testing.expectEqualSlices(u8, &[_]u8{case.byte}, keys[0].raw);
    }
}

test "zeg client keyboard parser parseCsiSequence 解析箭头键" {
    const allocator = std.testing.allocator;
    var parser = KittyKeyboardParser.init(allocator);
    defer parser.deinit();

    const result = parser.parseCsiSequence(&[_]u8{ 0x1b, '[', 'A' });
    try std.testing.expectEqual(data.BareKey.up, result.bare_key);
}

test "zeg client keyboard parser parseCsiTilde 解析Delete键" {
    const allocator = std.testing.allocator;
    var parser = KittyKeyboardParser.init(allocator);
    defer parser.deinit();

    const result = parser.parseCsiTilde(&[_]u8{ 0x1b, '[', '3', '~' });
    try std.testing.expectEqual(data.BareKey.delete, result.bare_key);
}

test "zeg client keyboard parser feed single Ctrl key" {
    const allocator = std.testing.allocator;
    var parser = KittyKeyboardParser.init(allocator);
    defer parser.deinit();

    const keys = try parser.feed(&[_]u8{0x10}); // Ctrl+p
    defer freeParsedKeys(allocator, keys);
    try std.testing.expectEqual(@as(usize, 1), keys.len);
    try std.testing.expect(keys[0].key.key_modifiers.contains(.ctrl));
    try std.testing.expectEqual(@as(u21, 'p'), keys[0].key.bare_key.char);
    try std.testing.expectEqualSlices(u8, &[_]u8{0x10}, keys[0].raw);
}

test "zeg client keyboard parser feed printable chars" {
    const allocator = std.testing.allocator;
    var parser = KittyKeyboardParser.init(allocator);
    defer parser.deinit();

    const keys = try parser.feed("hello");
    defer freeParsedKeys(allocator, keys);
    try std.testing.expectEqual(@as(usize, 5), keys.len);
    try std.testing.expectEqualSlices(u8, "h", keys[0].raw);
}

test "zeg client keyboard parser feed complete CSI up arrow" {
    const allocator = std.testing.allocator;
    var parser = KittyKeyboardParser.init(allocator);
    defer parser.deinit();

    const keys = try parser.feed(&[_]u8{ 0x1b, '[', 'A' });
    defer freeParsedKeys(allocator, keys);
    try std.testing.expectEqual(@as(usize, 1), keys.len);
    try std.testing.expect(keys[0].key.bare_key == .up);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x1b, '[', 'A' }, keys[0].raw);
}

test "zeg client keyboard parser feed split CSI across calls" {
    const allocator = std.testing.allocator;
    var parser = KittyKeyboardParser.init(allocator);
    defer parser.deinit();

    const keys1 = try parser.feed(&[_]u8{ 0x1b, '[' });
    defer freeParsedKeys(allocator, keys1);
    try std.testing.expectEqual(@as(usize, 0), keys1.len);

    const keys2 = try parser.feed(&[_]u8{'A'});
    defer freeParsedKeys(allocator, keys2);
    try std.testing.expectEqual(@as(usize, 1), keys2.len);
    try std.testing.expect(keys2[0].key.bare_key == .up);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x1b, '[', 'A' }, keys2[0].raw);
}

test "zeg client keyboard parser Kitty Ctrl Shift q" {
    const allocator = std.testing.allocator;
    var parser = KittyKeyboardParser.init(allocator);
    defer parser.deinit();

    // Kitty protocol: CSI <code> ; <1 + modifiers> u — 113='q',
    // 6 = 1 + shift(1) + ctrl(4).
    const keys = try parser.feed("\x1b[113;6u");
    defer freeParsedKeys(allocator, keys);
    try std.testing.expectEqual(@as(usize, 1), keys.len);
    try std.testing.expectEqual(@as(u21, 'q'), keys[0].key.bare_key.char);
    try std.testing.expect(keys[0].key.key_modifiers.contains(.shift));
    try std.testing.expect(keys[0].key.key_modifiers.contains(.ctrl));
    try std.testing.expect(!keys[0].key.key_modifiers.contains(.alt));
}

test "zeg client keyboard parser Kitty Ctrl Shift = (Ctrl+Shift+=)" {
    const allocator = std.testing.allocator;
    var parser = KittyKeyboardParser.init(allocator);
    defer parser.deinit();

    // Kitty protocol reports the unshifted `=` key (61) with Ctrl+Shift
    // (6 = 1 + shift(1) + ctrl(4)).
    const keys = try parser.feed("\x1b[61;6u");
    defer freeParsedKeys(allocator, keys);
    try std.testing.expectEqual(@as(usize, 1), keys.len);
    try std.testing.expectEqual(@as(u21, '='), keys[0].key.bare_key.char);
    try std.testing.expect(keys[0].key.key_modifiers.contains(.shift));
    try std.testing.expect(keys[0].key.key_modifiers.contains(.ctrl));
    try std.testing.expect(!keys[0].key.key_modifiers.contains(.alt));
}

test "zeg client keyboard parser kitty plain Ctrl p" {
    const allocator = std.testing.allocator;
    var parser = KittyKeyboardParser.init(allocator);
    defer parser.deinit();

    // Ghostty/Kitty: Ctrl+p = CSI 112 ; 5 u (5 = 1 + ctrl(4)).
    const keys = try parser.feed("\x1b[112;5u");
    defer freeParsedKeys(allocator, keys);
    try std.testing.expectEqual(@as(usize, 1), keys.len);
    try std.testing.expectEqual(data.BareKey{ .char = 'p' }, keys[0].key.bare_key);
    try std.testing.expect(keys[0].key.key_modifiers.contains(.ctrl));
    try std.testing.expect(!keys[0].key.key_modifiers.contains(.shift));
    try std.testing.expect(!keys[0].key.key_modifiers.contains(.alt));
}

test "zeg client keyboard parser kitty Ctrl 1..9 digits" {
    const allocator = std.testing.allocator;
    var parser = KittyKeyboardParser.init(allocator);
    defer parser.deinit();

    // Kitty/Ghostty report Ctrl+digit with the digit's Unicode code point and
    // modifier parameter 5 (1 + ctrl). The server binds these to themes.
    const keys = try parser.feed("\x1b[49;5u\x1b[57;5u");
    defer freeParsedKeys(allocator, keys);
    try std.testing.expectEqual(@as(usize, 2), keys.len);

    var ctrl = std.EnumSet(data.KeyModifier).empty;
    ctrl.insert(.ctrl);
    try std.testing.expectEqual(data.KeyWithModifier.initWithModifiers(.{ .char = '1' }, ctrl), keys[0].key);
    try std.testing.expectEqual(data.KeyWithModifier.initWithModifiers(.{ .char = '9' }, ctrl), keys[1].key);
}

test "zeg client keyboard parser xterm modifiers are 1-based" {
    const allocator = std.testing.allocator;
    var parser = KittyKeyboardParser.init(allocator);
    defer parser.deinit();

    // Ctrl+Up: CSI 1 ; 5 A (5 = 1 + ctrl(4)).
    const up = try parser.feed("\x1b[1;5A");
    defer freeParsedKeys(allocator, up);
    try std.testing.expectEqual(@as(usize, 1), up.len);
    try std.testing.expectEqual(data.BareKey.up, up[0].key.bare_key);
    try std.testing.expect(up[0].key.key_modifiers.contains(.ctrl));
    try std.testing.expect(!up[0].key.key_modifiers.contains(.shift));

    // Ctrl+Delete: CSI 3 ; 5 ~.
    const del = try parser.feed("\x1b[3;5~");
    defer freeParsedKeys(allocator, del);
    try std.testing.expectEqual(@as(usize, 1), del.len);
    try std.testing.expectEqual(data.BareKey.delete, del[0].key.bare_key);
    try std.testing.expect(del[0].key.key_modifiers.contains(.ctrl));
    try std.testing.expect(!del[0].key.key_modifiers.contains(.alt));

    // Alt+Up: CSI 1 ; 3 A (3 = 1 + alt(2)).
    const alt_up = try parser.feed("\x1b[1;3A");
    defer freeParsedKeys(allocator, alt_up);
    try std.testing.expectEqual(@as(usize, 1), alt_up.len);
    try std.testing.expectEqual(data.BareKey.up, alt_up[0].key.bare_key);
    try std.testing.expect(alt_up[0].key.key_modifiers.contains(.alt));
    try std.testing.expect(!alt_up[0].key.key_modifiers.contains(.shift));
}

test "zeg client keyboard parser bracketed paste" {
    const allocator = std.testing.allocator;
    var parser = KittyKeyboardParser.init(allocator);
    defer parser.deinit();

    // Whole paste in one feed: emitted as a single is_paste key.
    const keys = try parser.feed("\x1b[200~hello\nworld\x1b[201~");
    defer freeParsedKeys(allocator, keys);
    try std.testing.expectEqual(@as(usize, 1), keys.len);
    try std.testing.expect(keys[0].is_paste);
    try std.testing.expectEqualStrings("hello\nworld", keys[0].raw);

    // Marker split across feeds (partial end marker must be held back).
    const k1 = try parser.feed("\x1b[200~abc\x1b[20");
    defer freeParsedKeys(allocator, k1);
    try std.testing.expectEqual(@as(usize, 0), k1.len);
    const k2 = try parser.feed("1~");
    defer freeParsedKeys(allocator, k2);
    try std.testing.expectEqual(@as(usize, 1), k2.len);
    try std.testing.expect(k2[0].is_paste);
    try std.testing.expectEqualStrings("abc", k2[0].raw);

    // A normal key still parses after a paste.
    const k3 = try parser.feed("x");
    defer freeParsedKeys(allocator, k3);
    try std.testing.expectEqual(@as(usize, 1), k3.len);
    try std.testing.expect(!k3[0].is_paste);
}

test "zeg client keyboard parser feed SGR 滚轮事件不误判为按键" {
    const allocator = std.testing.allocator;
    var parser = KittyKeyboardParser.init(allocator);
    defer parser.deinit();

    // Wheel up: Cb=64 has low button bits 0, which must NOT set `left`.
    const up = try parser.feed("\x1b[<64;10;5M");
    defer freeParsedKeys(allocator, up);
    try std.testing.expectEqual(@as(usize, 1), up.len);
    switch (up[0].key.bare_key) {
        .mouse_event => |m| {
            try std.testing.expect(m.wheel_up);
            try std.testing.expect(!m.wheel_down);
            try std.testing.expect(!m.left);
            try std.testing.expect(!m.middle);
            try std.testing.expect(!m.right);
            try std.testing.expectEqual(utils.input.mouse.MouseEventType.press, m.event_type);
        },
        else => try std.testing.expect(false),
    }

    // Wheel down: Cb=65, must not be reported as the middle button.
    const down = try parser.feed("\x1b[<65;10;5M");
    defer freeParsedKeys(allocator, down);
    try std.testing.expectEqual(@as(usize, 1), down.len);
    switch (down[0].key.bare_key) {
        .mouse_event => |m| {
            try std.testing.expect(m.wheel_down);
            try std.testing.expect(!m.wheel_up);
            try std.testing.expect(!m.left);
            try std.testing.expect(!m.middle);
        },
        else => try std.testing.expect(false),
    }

    // A real left-button press must still set `left`.
    const click = try parser.feed("\x1b[<0;10;5M");
    defer freeParsedKeys(allocator, click);
    switch (click[0].key.bare_key) {
        .mouse_event => |m| {
            try std.testing.expect(m.left);
            try std.testing.expect(!m.wheel_up);
        },
        else => try std.testing.expect(false),
    }
}

test "zeg client keyboard parser kitty Ctrl+C 标记与解码" {
    const allocator = std.testing.allocator;
    var parser = KittyKeyboardParser.init(allocator);
    defer parser.deinit();

    const keys = try parser.feed("\x1b[99;5u");
    defer freeParsedKeys(allocator, keys);
    try std.testing.expectEqual(@as(usize, 1), keys.len);
    try std.testing.expect(keys[0].is_kitty);
    try std.testing.expectEqual(data.BareKey{ .char = 'c' }, keys[0].key.bare_key);
    try std.testing.expect(keys[0].key.key_modifiers.contains(.ctrl));
    try std.testing.expect(!keys[0].key.key_modifiers.contains(.shift));

    var legacy_buf: [24]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &.{0x03}, keys[0].key.legacyBytes(&legacy_buf).?);
}

test "zeg client keyboard parser kitty Enter/Tab/Esc/Backspace 解码" {
    const allocator = std.testing.allocator;
    var parser = KittyKeyboardParser.init(allocator);
    defer parser.deinit();

    const enter_keys = try parser.feed("\x1b[13u");
    defer freeParsedKeys(allocator, enter_keys);
    try std.testing.expectEqual(@as(usize, 1), enter_keys.len);
    try std.testing.expectEqual(data.BareKey.enter, enter_keys[0].key.bare_key);

    const tab_keys = try parser.feed("\x1b[9u");
    defer freeParsedKeys(allocator, tab_keys);
    try std.testing.expectEqual(data.BareKey.tab, tab_keys[0].key.bare_key);

    const esc_keys = try parser.feed("\x1b[27u");
    defer freeParsedKeys(allocator, esc_keys);
    try std.testing.expectEqual(data.BareKey.esc, esc_keys[0].key.bare_key);

    const bs_keys = try parser.feed("\x1b[127u");
    defer freeParsedKeys(allocator, bs_keys);
    try std.testing.expectEqual(data.BareKey.backspace, bs_keys[0].key.bare_key);
}
