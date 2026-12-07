/// Detection of plain-text HTTP(S), `mailto:` and email links in a terminal row.
///
/// The scanner works on `TerminalCharacter` cells instead of a UTF-8 string so
/// the returned column ranges can be used directly for rendering and mouse
/// hit-testing. Links are ASCII by definition here; non-ASCII cells act as
/// boundaries. Detection is intentionally per physical row: a URL that wraps
/// across rows is only matched on the row containing its scheme.
const std = @import("std");
const terminal_character = @import("terminal_character.zig");
const TerminalCharacter = terminal_character.TerminalCharacter;

/// Maximum links tracked in one row. Extra matches are ignored rather than
/// allocating per render frame.
pub const max_spans_per_row = 32;

pub const Kind = enum {
    http,
    https,
    mailto,
    email,
};

/// Half-open cell range `[start, end)` of a link.
pub const Span = struct {
    start: usize,
    end: usize,
    kind: Kind,
};

/// Find all link spans in `cells`, writing them into `out`.
pub fn scan(cells: []const TerminalCharacter, out: *[max_spans_per_row]Span) []const Span {
    var count: usize = 0;
    var i: usize = 0;
    while (i < cells.len) {
        if (matchScheme(cells, i, "https://")) {
            if (isUrlBoundaryBefore(cells, i)) {
                if (scanSchemeUrl(cells, i, "https://".len, .https)) |span| {
                    out[count] = span;
                    count += 1;
                    i = span.end;
                    if (count == max_spans_per_row) return out[0..count];
                    continue;
                }
            }
        }
        if (matchScheme(cells, i, "http://")) {
            if (isUrlBoundaryBefore(cells, i)) {
                if (scanSchemeUrl(cells, i, "http://".len, .http)) |span| {
                    out[count] = span;
                    count += 1;
                    i = span.end;
                    if (count == max_spans_per_row) return out[0..count];
                    continue;
                }
            }
        }
        if (matchScheme(cells, i, "mailto:")) {
            if (isUrlBoundaryBefore(cells, i)) {
                if (scanSchemeUrl(cells, i, "mailto:".len, .mailto)) |span| {
                    out[count] = span;
                    count += 1;
                    i = span.end;
                    if (count == max_spans_per_row) return out[0..count];
                    continue;
                }
            }
        }
        if (scanEmail(cells, i)) |span| {
            out[count] = span;
            count += 1;
            i = span.end;
            if (count == max_spans_per_row) return out[0..count];
            continue;
        }
        i += 1;
    }
    return out[0..count];
}

/// Return the first span containing column `col`, if any.
pub fn scanAt(cells: []const TerminalCharacter, col: usize) ?Span {
    var spans: [max_spans_per_row]Span = undefined;
    for (scan(cells, &spans)) |span| {
        if (col >= span.start and col < span.end) return span;
    }
    return null;
}

/// Copy the UTF-8 text of an ASCII link span. Caller owns the result.
pub fn spanText(allocator: std.mem.Allocator, cells: []const TerminalCharacter, span: Span) ![]u8 {
    const end = @min(span.end, cells.len);
    const start = @min(span.start, end);
    const text = try allocator.alloc(u8, end - start);
    for (cells[start..end], 0..) |cell, i| {
        text[i] = if (cell.character <= 0x7f) @intCast(cell.character) else '?';
    }
    return text;
}

fn scanSchemeUrl(cells: []const TerminalCharacter, start: usize, scheme_len: usize, kind: Kind) ?Span {
    var end = start + scheme_len;
    while (end < cells.len) : (end += 1) {
        const c = asciiCell(cells, end) orelse break;
        if (!isUrlChar(c)) break;
    }
    end = trimUrlEnd(cells, start, end);
    if (end <= start + scheme_len) return null;
    return .{ .start = start, .end = end, .kind = kind };
}

fn scanEmail(cells: []const TerminalCharacter, start: usize) ?Span {
    const first = asciiCell(cells, start) orelse return null;
    if (!isEmailLocalChar(first)) return null;
    if (start > 0) {
        if (asciiCell(cells, start - 1)) |prev| {
            if (isEmailLocalChar(prev) or prev == '@' or prev == '.') return null;
        }
    }

    var i = start;
    while (i < cells.len) : (i += 1) {
        const c = asciiCell(cells, i) orelse break;
        if (!isEmailLocalChar(c)) break;
    }
    if (i == start or i >= cells.len) return null;
    if (asciiCell(cells, i) != '@') return null;
    i += 1;

    const domain_start = i;
    while (i < cells.len) : (i += 1) {
        const c = asciiCell(cells, i) orelse break;
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '.') break;
    }
    var end = i;
    // A sentence-ending period belongs to the prose, not the address.
    while (end > domain_start and cellByte(cells, end - 1) == '.') end -= 1;
    var dot: ?usize = null;
    var di = domain_start;
    while (di < end) : (di += 1) {
        if (cellByte(cells, di) == '.') dot = di;
    }
    const dot_pos = dot orelse return null;
    if (dot_pos <= domain_start or end <= dot_pos + 1) return null;
    if (end - (dot_pos + 1) < 2) return null;
    if (!std.ascii.isAlphabetic(cellByte(cells, end - 1) orelse return null)) return null;

    if (end < cells.len) {
        if (asciiCell(cells, end)) |next| {
            if ((isEmailLocalChar(next) and next != '.') or next == '@' or next == '-') return null;
        }
    }
    return .{ .start = start, .end = end, .kind = .email };
}

fn matchScheme(cells: []const TerminalCharacter, start: usize, scheme: []const u8) bool {
    if (start + scheme.len > cells.len) return false;
    for (scheme, 0..) |expected, i| {
        const c = asciiCell(cells, start + i) orelse return false;
        if (std.ascii.toLower(c) != std.ascii.toLower(expected)) return false;
    }
    return true;
}

fn isUrlBoundaryBefore(cells: []const TerminalCharacter, start: usize) bool {
    if (start == 0) return true;
    const prev = asciiCell(cells, start - 1) orelse return true;
    return !std.ascii.isAlphanumeric(prev);
}

fn trimUrlEnd(cells: []const TerminalCharacter, start: usize, end_in: usize) usize {
    var end = end_in;
    while (end > start) {
        const c = cellByte(cells, end - 1) orelse break;
        if (c == '.' or c == ',' or c == ';' or c == ':' or c == '!' or c == '?' or
            c == '\'' or c == '"')
        {
            end -= 1;
            continue;
        }
        if (c == ')' or c == ']' or c == '}') {
            const open: u8 = switch (c) {
                ')' => '(',
                ']' => '[',
                else => '{',
            };
            if (countByte(cells, start, end, c) > countByte(cells, start, end, open)) {
                end -= 1;
                continue;
            }
        }
        break;
    }
    return end;
}

fn countByte(cells: []const TerminalCharacter, start: usize, end: usize, needle: u8) usize {
    var count: usize = 0;
    var i = start;
    while (i < end) : (i += 1) {
        if (cellByte(cells, i)) |c| {
            if (c == needle) count += 1;
        }
    }
    return count;
}

fn isUrlChar(c: u8) bool {
    if (c <= 0x20 or c >= 0x7f) return false;
    return switch (c) {
        '<', '>', '"', '`', '\\' => false,
        else => true,
    };
}

fn isEmailLocalChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or switch (c) {
        '.', '!', '#', '$', '%', '&', '\'', '*', '+', '/', '=', '?', '^', '_', '`', '{', '|', '}', '~', '-' => true,
        else => false,
    };
}

fn asciiCell(cells: []const TerminalCharacter, index: usize) ?u8 {
    if (index >= cells.len) return null;
    const cp = cells[index].character;
    if (cp > 0x7f) return null;
    return @intCast(cp);
}

fn cellByte(cells: []const TerminalCharacter, index: usize) ?u8 {
    return asciiCell(cells, index);
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

fn cellsFrom(ascii: []const u8, buf: []TerminalCharacter) []TerminalCharacter {
    for (ascii, 0..) |c, i| buf[i] = .{ .character = c, .width = 1 };
    return buf[0..ascii.len];
}

fn expectSpan(cells: []const TerminalCharacter, expected: []const u8, kind: Kind) !void {
    var buf: [max_spans_per_row]Span = undefined;
    const spans = scan(cells, &buf);
    try testing.expectEqual(@as(usize, 1), spans.len);
    const text = try spanText(testing.allocator, cells, spans[0]);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(expected, text);
    try testing.expectEqual(kind, spans[0].kind);
}

test "zeg server panes link_detector http/https/mailto" {
    var buf: [256]TerminalCharacter = undefined;

    try expectSpan(cellsFrom("see https://example.com/a?b=1.", &buf), "https://example.com/a?b=1", .https);
    try expectSpan(cellsFrom("http://example.com", &buf), "http://example.com", .http);
    try expectSpan(cellsFrom("HTTPS://EXAMPLE.COM/X", &buf), "HTTPS://EXAMPLE.COM/X", .https);
    try expectSpan(cellsFrom("mailto:user@example.com", &buf), "mailto:user@example.com", .mailto);
}

test "zeg server panes link_detector email" {
    var buf: [256]TerminalCharacter = undefined;

    try expectSpan(cellsFrom("write to user.name+tag@example.co.uk now", &buf), "user.name+tag@example.co.uk", .email);
    try expectSpan(cellsFrom("<a@b.io>", &buf), "a@b.io", .email);
    try expectSpan(cellsFrom("mail a@b.io.", &buf), "a@b.io", .email);

    var spans: [max_spans_per_row]Span = undefined;
    try testing.expectEqual(@as(usize, 0), scan(cellsFrom("foo@bar", &buf), &spans).len);
    try testing.expectEqual(@as(usize, 0), scan(cellsFrom("xhttp://example.com", &buf), &spans).len);
    try testing.expectEqual(@as(usize, 0), scan(cellsFrom("not-an-email@", &buf), &spans).len);
}

test "zeg server panes link_detector trims punctuation and balanced parens" {
    var buf: [256]TerminalCharacter = undefined;

    try expectSpan(cellsFrom("(https://example.com/path)", &buf), "https://example.com/path", .https);
    try expectSpan(cellsFrom("https://example.com/a(b)c", &buf), "https://example.com/a(b)c", .https);
    try expectSpan(cellsFrom("https://example.com/a, next", &buf), "https://example.com/a", .https);
}

test "zeg server panes link_detector multiple links and scanAt" {
    var buf: [256]TerminalCharacter = undefined;
    const cells = cellsFrom("https://a.io and b@c.dev", &buf);
    var spans: [max_spans_per_row]Span = undefined;
    const found = scan(cells, &spans);
    try testing.expectEqual(@as(usize, 2), found.len);
    try testing.expectEqual(Kind.https, found[0].kind);
    try testing.expectEqual(Kind.email, found[1].kind);
    try testing.expect(scanAt(cells, 3) != null);
    try testing.expect(scanAt(cells, 10) != null);
    try testing.expect(scanAt(cells, cells.len - 1) != null);
}
