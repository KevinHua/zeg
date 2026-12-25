/// Shared UI component helpers — palette, SGR escapes and display-width math.
const std = @import("std");
const themes = @import("themes.zig");

// ---------------------------------------------------------------------------
// Active chrome palette — set once per render by the screen thread.
//
// The renderer is single-threaded (one ScreenThread per process), so a
// threadlocal avoids threading a palette parameter through every helper while
// still keeping separate threads independent. `setActivePalette` is called at
// the top of `ScreenThread.renderToBus`; component tests get the default.
// ---------------------------------------------------------------------------

pub threadlocal var active_palette: themes.Palette = themes.DEFAULT_PALETTE;

/// Select the palette used by the next rendered frame.
pub fn setActivePalette(palette: themes.Palette) void {
    active_palette = palette;
}

/// Separator character between tabs — vertical bar drawn around every tab.
pub const ACTIVE_SEP: []const u8 = "│";
pub const MORE_MSG: []const u8 = " ... ";

/// Blank columns kept to the right of a right-aligned status-bar block (the
/// `ALT +` hints and the web sticky-modifier tokens). Without it the last
/// token sits flush against the terminal border, which looks clipped on the
/// web client.
pub const STATUS_RIGHT_MARGIN: usize = 1;

// ---------------------------------------------------------------------------
// SGR helpers — emit 256-color escape sequences
// ---------------------------------------------------------------------------

pub fn sgrFgBg(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, fg: u8, bg_color: u8) !void {
    var tmp: [32]u8 = undefined;
    const s = try std.fmt.bufPrint(&tmp, "\x1b[38;5;{d};48;5;{d}m", .{ fg, bg_color });
    try buf.appendSlice(allocator, s);
}
pub fn sgrBg(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, bg_color: u8) !void {
    var tmp: [16]u8 = undefined;
    const s = try std.fmt.bufPrint(&tmp, "\x1b[48;5;{d}m", .{bg_color});
    try buf.appendSlice(allocator, s);
}
pub fn sgrFg(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, fg_color: u8) !void {
    var tmp: [16]u8 = undefined;
    const s = try std.fmt.bufPrint(&tmp, "\x1b[38;5;{d}m", .{fg_color});
    try buf.appendSlice(allocator, s);
}
pub fn sgrBold(buf: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    try buf.appendSlice(allocator, "\x1b[1m");
}
pub fn sgrBlink(buf: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    try buf.appendSlice(allocator, "\x1b[5m");
}
pub fn sgrBlinkOff(buf: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    try buf.appendSlice(allocator, "\x1b[25m");
}
pub fn sgrDim(buf: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    try buf.appendSlice(allocator, "\x1b[2m");
}
pub fn sgrUndim(buf: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    try buf.appendSlice(allocator, "\x1b[22m");
}
pub fn sgrReverse(buf: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    try buf.appendSlice(allocator, "\x1b[7m");
}
pub fn sgrNoReverse(buf: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    try buf.appendSlice(allocator, "\x1b[27m");
}
pub fn sgrReset(buf: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    try buf.appendSlice(allocator, "\x1b[0m");
}

// ---------------------------------------------------------------------------
// Display width helpers
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
/// Display columns for one decoded code point (CJK/emoji/fullwidth are wide).
/// https://www.unicode.org/reports/tr11/
fn codepointWidth(cp: u21) usize {
    return if (cp >= 0x1100 and (cp >= 0x4E00 or
        cp == 0x2630 or // ☰ trigram — wide in many terminals
        cp == 0x3000 or
        (cp >= 0x3001 and cp <= 0xA4CF) or // CJK Symbols, Hiragana, Katakana, Bopomofo, Hangul, Kanbun, CJK Strokes, Yi
        (cp >= 0xA960 and cp <= 0xA97C) or // Hangul Jamo Extended-A
        (cp >= 0xAC00 and cp <= 0xD7A3) or // Hangul Syllables
        (cp >= 0xD7B0 and cp <= 0xD7FF) or // Hangul Jamo Extended-B
        (cp >= 0xF900 and cp <= 0xFAFF) or // CJK Compatibility Ideographs
        (cp >= 0xFE10 and cp <= 0xFE19) or // Vertical forms
        (cp >= 0xFE30 and cp <= 0xFE6F) or // CJK Compatibility Forms
        (cp >= 0xFF01 and cp <= 0xFF60) or // Fullwidth Forms
        (cp >= 0xFFE0 and cp <= 0xFFE6) or // Fullwidth Signs
        (cp >= 0x1F000 and cp <= 0x1FFFF) or // Emoji, Enclosed, Supplement
        (cp >= 0x20000 and cp <= 0x3FFFF))) @as(usize, 2) else 1; // CJK Extension B+
}

/// Compute the visual column width of a UTF-8 string (handles wide chars like emoji).
pub fn displayWidth(s: []const u8) usize {
    var cols: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(@as(u8, @intCast(s[i]))) catch {
            i += 1;
            cols += 1;
            continue;
        };
        if (i + seq_len > s.len) {
            i += 1;
            cols += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(s[i..][0..seq_len]) catch {
            i += 1;
            cols += 1;
            continue;
        };
        i += seq_len;
        cols += codepointWidth(cp);
    }
    return cols;
}

/// Truncate a UTF-8 string so its display width fits within `max_cols`.
/// Returns a prefix that is valid UTF-8 (never splits a multi-byte char).
pub fn truncateDisplayWidth(s: []const u8, max_cols: usize) []const u8 {
    if (max_cols == 0) return s[0..0];
    var cols: usize = 0;
    var i: usize = 0;
    while (i < s.len and cols < max_cols) {
        const seq_len = std.unicode.utf8ByteSequenceLength(@as(u8, @intCast(s[i]))) catch {
            i += 1;
            cols += 1;
            continue;
        };
        if (i + seq_len > s.len) break;
        const cp = std.unicode.utf8Decode(s[i..][0..seq_len]) catch {
            i += 1;
            cols += 1;
            continue;
        };
        const w = codepointWidth(cp);
        if (cols + w > max_cols) break;
        cols += w;
        i += seq_len;
    }
    return s[0..i];
}

/// Last part of `s` whose display width fits in `max_cols` (valid UTF-8).
pub fn truncateDisplayWidthRight(s: []const u8, max_cols: usize) []const u8 {
    var remaining = displayWidth(s);
    var start: usize = 0;
    while (remaining > max_cols and start < s.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(@as(u8, @intCast(s[start]))) catch 1;
        const drop = @min(seq_len, s.len - start);
        const cp = std.unicode.utf8Decode(s[start..][0..drop]) catch null;
        remaining -= if (cp) |c| @min(codepointWidth(c), remaining) else @min(drop, remaining);
        start += drop;
    }
    return s[start..];
}

/// Middle-elide `s` to `max_cols` display columns, writing into `buf`:
/// `"Vim: /Users…/file_tree.zig"`. Both ends stay visible (the tail is the
/// file name for editor titles). Returns a slice of `buf`, or of `s` when it
/// already fits.
pub fn truncateDisplayWidthMiddle(buf: []u8, s: []const u8, max_cols: usize) []const u8 {
    if (max_cols == 0 or s.len == 0) return s[0..0];
    if (displayWidth(s) <= max_cols) return s;
    const ellipsis = "…";
    if (max_cols <= 1) {
        if (buf.len < ellipsis.len) return s[0..0];
        @memcpy(buf[0..ellipsis.len], ellipsis);
        return buf[0..ellipsis.len];
    }
    const inner = max_cols - 1;
    const head_cols = inner / 2;
    const tail_cols = inner - head_cols;
    const head = truncateDisplayWidth(s, head_cols);
    const tail = truncateDisplayWidthRight(s, tail_cols);
    const need = head.len + ellipsis.len + tail.len;
    if (buf.len < need) return truncateDisplayWidth(s, max_cols);
    @memcpy(buf[0..head.len], head);
    @memcpy(buf[head.len..][0..ellipsis.len], ellipsis);
    @memcpy(buf[head.len + ellipsis.len ..][0..tail.len], tail);
    return buf[0..need];
}

// PaneFrame

test "zeg server ui components truncateDisplayWidthMiddle 省略中间保留两头" {
    var buf: [256]u8 = undefined;
    const path = "Vim: /Users/demo/works/zeg/src/file_tree.zig";

    // Fits: returned untouched.
    try std.testing.expectEqualStrings(path, truncateDisplayWidthMiddle(&buf, path, 80));

    const elided = truncateDisplayWidthMiddle(&buf, path, 30);
    try std.testing.expect(displayWidth(elided) <= 30);
    try std.testing.expect(std.mem.startsWith(u8, elided, "Vim: /User"));
    try std.testing.expect(std.mem.endsWith(u8, elided, "file_tree.zig"));
    try std.testing.expect(std.mem.indexOf(u8, elided, "…") != null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(elided));

    // Wide characters are counted by display columns, never split.
    const cjk = "标签标题会话标题标签标题会话标题标签标题会话标题标题标题标题";
    const elided_cjk = truncateDisplayWidthMiddle(&buf, cjk, 21);
    try std.testing.expect(displayWidth(elided_cjk) <= 21);
    try std.testing.expect(std.unicode.utf8ValidateSlice(elided_cjk));
    try std.testing.expect(std.mem.indexOf(u8, elided_cjk, "…") != null);

    // Degenerate widths: one column keeps the ellipsis, zero shows nothing.
    try std.testing.expectEqualStrings("…", truncateDisplayWidthMiddle(&buf, path, 1));
    try std.testing.expectEqual(@as(usize, 0), truncateDisplayWidthMiddle(&buf, path, 0).len);
}

test "zeg server ui components truncateDisplayWidthRight 宽字符从尾部取" {
    try std.testing.expectEqualStrings("ef", truncateDisplayWidthRight("abcdef", 2));
    try std.testing.expectEqualStrings("abcdef", truncateDisplayWidthRight("abcdef", 6));
    try std.testing.expectEqualStrings("", truncateDisplayWidthRight("abcdef", 0));
    try std.testing.expectEqualStrings("标题", truncateDisplayWidthRight("会话标题", 4));
    try std.testing.expectEqualStrings("题", truncateDisplayWidthRight("会话标题", 3));
}

