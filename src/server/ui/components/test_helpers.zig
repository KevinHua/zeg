/// Test-only helpers shared across UI component test blocks.
const std = @import("std");
const common = @import("common.zig");
const displayWidth = common.displayWidth;


/// Visible (non-ANSI) width of a rendered chrome string.
pub fn renderedWidth(s: []const u8) usize {
    var total: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b) {
            if (i + 1 < s.len and s[i + 1] == '[') {
                var j = i + 2;
                while (j < s.len and !(s[j] >= '@' and s[j] <= '~')) j += 1;
                i = if (j < s.len) j + 1 else s.len;
                continue;
            }
            if (i + 1 < s.len and s[i + 1] == ']') {
                var j = i + 2;
                while (j < s.len and s[j] != 0x07) j += 1;
                i = if (j < s.len) j + 1 else s.len;
                continue;
            }
            i += 1;
            continue;
        }
        const seq = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const len = @min(seq, s.len - i);
        total += displayWidth(s[i..][0..len]);
        i += len;
    }
    return total;
}


/// display columns `[start, end)`. Used by tests to verify that the spans the
/// status bar records for mouse hit-testing line up with the drawn text.
pub fn sliceByColumns(plain: []const u8, start: usize, end: usize) []const u8 {
    var cols: usize = 0;
    var byte_start: usize = 0;
    var byte_end: usize = 0;
    var i: usize = 0;
    while (i < plain.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(plain[i]) catch 1;
        const cp = if (i + seq_len <= plain.len)
            (std.unicode.utf8Decode(plain[i..][0..seq_len]) catch 0xfffd)
        else
            0xfffd;
        const w: usize = blk: {
            if (cp == 0x2502) break :blk 1; // status-bar separator
            break :blk if (displayWidth(plain[i..][0..seq_len]) > 0) displayWidth(plain[i..][0..seq_len]) else 1;
        };
        if (cols == start) byte_start = i;
        cols += w;
        if (cols == end) {
            byte_end = i + seq_len;
            break;
        }
        i += seq_len;
    }
    if (byte_end == 0 or byte_end < byte_start) return "";
    return plain[byte_start..byte_end];
}

pub fn stripEscapeSequences(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == 0x1b and i + 1 < input.len and input[i + 1] == '[') {
            i += 2;
            while (i < input.len and !(input[i] >= 0x40 and input[i] <= 0x7e)) i += 1;
            if (i < input.len) i += 1; // final byte
            continue;
        }
        try out.append(allocator, input[i]);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

