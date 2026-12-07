/// Alacritty color parsing utilities.
///
/// Provides functions to parse ANSI SGR color codes, XParseColor format,
/// rgb:r(rrr)/g(ggg)/b(bbb) format, and legacy #r(rrr)g(ggg)b(bbb) format.
/// These functions are copied from Alacritty under Apache License 2.0.

const std = @import("std");
const terminal_character = @import("terminal_character.zig");
const AnsiCode = terminal_character.AnsiCode;

/// Parse SGR color parameters (2 = RGB, 5 = indexed).
pub fn parseSgrColor(params: anytype) ?AnsiCode {
    // params is an iterator of u16 values
    const T = @TypeOf(params);
    const is_iterator = std.meta.trait.isIterator(T);
    _ = is_iterator;

    const next = params.next();
    switch (next) {
        2 => {
            const r = params.next();
            const g = params.next();
            const b = params.next();
            if (r == null or g == null or b == null) return null;
            const ru: u8 = @intCast(r.?);
            const gu: u8 = @intCast(g.?);
            const bu: u8 = @intCast(b.?);
            return AnsiCode{ .rgb_code = .{ ru, gu, bu } };
        },
        5 => {
            const idx = params.next();
            if (idx == null) return null;
            return AnsiCode{ .color_index = @intCast(idx.?) };
        },
        else => return null,
    }
}

/// Parse colors in XParseColor format (#rrggbb or rgb:r(rrr)/g(ggg)/b(bbb)).
pub fn xparseColor(color: []const u8) ?AnsiCode {
    if (color.len == 0 or color[0] != '#') {
        if (color.len >= 4 and std.mem.eql(u8, color[0..4], "rgb:")) {
            return parseRgbColor(color[4..]);
        }
        return null;
    }
    return parseLegacyColor(color[1..]);
}

/// Parse colors in `rgb:r(rrr)/g(ggg)/b(bbb)` format.
pub fn parseRgbColor(color: []const u8) ?AnsiCode {
    const s = std.unicode.Utf8View.init(color) catch return null;
    _ = s;

    // Simpler approach: split by '/'
    var parts_arr = std.mem.splitScalar(u8, color, '/');
    var p: [3][]const u8 = .{ "", "", "" };
    var idx: usize = 0;
    var part = parts_arr.next();
    while (part != null and idx < 3) {
        p[idx] = part.?;
        idx += 1;
        part = parts_arr.next();
    }

    if (idx != 3) return null;

    const scale = struct {
        fn scale(input: []const u8) ?u8 {
            if (input.len > 4) return null;
            const max = std.math.pow(u32, 16, @as(u32, @intCast(input.len))) - 1;
            const value = std.fmt.parseInt(u32, input, 16) catch return null;
            return @intCast((255 * value / max));
        }
    }.scale;

    const r = scale(p[0]) orelse return null;
    const g = scale(p[1]) orelse return null;
    const b = scale(p[2]) orelse return null;

    return AnsiCode{ .rgb_code = .{ r, g, b } };
}

/// Parse colors in `#r(rrr)g(ggg)b(bbb)` format.
pub fn parseLegacyColor(color: []const u8) ?AnsiCode {
    const item_len = color.len / 3;
    if (item_len == 0) return null;

    const colorFromSlice = struct {
        fn from(slice: []const u8, input_item_len: usize) ?u8 {
            _ = input_item_len;
            const s = std.unicode.Utf8View.init(slice) catch return null;
            var iter = s.iterator();
            var num: u32 = 0;
            while (iter.nextCodepoint()) |cp| {
                if (cp >= '0' and cp <= '9') {
                    num = num * 16 + (cp - '0');
                } else if (cp >= 'a' and cp <= 'f') {
                    num = num * 16 + (cp - 'a' + 10);
                } else if (cp >= 'A' and cp <= 'F') {
                    num = num * 16 + (cp - 'A' + 10);
                } else {
                    return null;
                }
            }
            return @intCast(num);
        }
    }.from;

    const r = colorFromSlice(color[0..item_len], item_len) orelse return null;
    const g = colorFromSlice(color[item_len .. item_len * 2], item_len) orelse return null;
    const b = colorFromSlice(color[item_len * 2 ..], item_len) orelse return null;

    return AnsiCode{ .rgb_code = .{ r, g, b } };
}

/// Parse a decimal number from bytes.
pub fn parseNumber(input: []const u8) ?u8 {
    if (input.len == 0) return null;
    var num: u8 = 0;
    for (input) |c| {
        const digit = if (c >= '0' and c <= '9') c - '0' else return null;
        num = num * 10 +% digit;
    }
    return num;
}

// ===========================================================================
// Tests
// ===========================================================================

test "zeg server panes alacritty_functions parseRgbColor basic" {
    const result = parseRgbColor("ff/00/00") orelse unreachable;
    try std.testing.expectEqual(AnsiCode{ .rgb_code = .{ 255, 0, 0 } }, result);
}

test "zeg server panes alacritty_functions parseRgbColor short hex" {
    const result = parseRgbColor("f/0/0") orelse unreachable;
    try std.testing.expectEqual(AnsiCode{ .rgb_code = .{ 255, 0, 0 } }, result);
}

test "zeg server panes alacritty_functions parseLegacyColor" {
    const result = parseLegacyColor("ff0000") orelse unreachable;
    try std.testing.expectEqual(AnsiCode{ .rgb_code = .{ 255, 0, 0 } }, result);
}

test "zeg server panes alacritty_functions xparseColor" {
    const result = xparseColor("#ff0000") orelse unreachable;
    try std.testing.expectEqual(AnsiCode{ .rgb_code = .{ 255, 0, 0 } }, result);
}

test "zeg server panes alacritty_functions parseNumber" {
    try std.testing.expectEqual(@as(?u8, 42), parseNumber("42"));
    try std.testing.expectEqual(@as(?u8, 0), parseNumber("0"));
    try std.testing.expectEqual(@as(?u8, null), parseNumber(""));
}
