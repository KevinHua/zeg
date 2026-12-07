/// Text UI component — styled text for plugin rendering.
///
/// Provides a builder-style API for creating styled text with selection,
/// opacity, dimming, bolding, and color annotations.

const std = @import("std");

/// A styled text element that can be rendered by plugins.
pub const Text = struct {
    /// The raw text content.
    text: []const u8,
    /// Whether this text is selected (highlighted).
    is_selected: bool = false,
    /// Whether this text has opaque background.
    is_opaque: bool = false,
    /// Per-level index annotations (dim, unbold, error_color, success_color).
    indices: [8][]usize = .{.{}, {}, {}, {}, {}, {}, {}, {}},
    /// Number of valid entries in `indices`.
    index_count: usize = 0,

    /// Create a new Text with the given content.
    pub fn init(allocator: std.mem.Allocator, text: []const u8) Text {
        return .{
            .text = allocator.dupe(u8, text) catch unreachable, // owned by Text; caller must free via deinit
            .is_selected = false,
            .is_opaque = false,
        };
    }

    /// Create from a string literal (uses page_allocator for static strings).
    pub fn initStr(text: []const u8) Text {
        return .{
            .text = text,
            .is_selected = false,
            .is_opaque = false,
        };
    }

    /// Free the owned text buffer.
    pub fn deinit(self: *Text, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
    }

    /// Mark as selected.
    pub fn selected(self: Text) Text {
        var s = self;
        s.is_selected = true;
        return s;
    }

    /// Mark as opaque.
    pub fn makeOpaque(self: Text) Text {
        var s = self;
        s.is_opaque = true;
        return s;
    }

    /// Pad the indices array to the given level.
    fn padIndices(self: *Text, index_level: usize) void {
        if (index_level >= self.indices.len) return; // safety cap
        var i = self.index_count;
        while (i <= index_level) : (i += 1) {
            if (self.indices[i].len == 0) {
                self.indices[i] = &[_]usize{}; // empty slice for unused levels
            }
        }
        if (index_level >= self.index_count) {
            self.index_count = index_level + 1;
        }
    }

    // --- Dim operations (level 4) ---
    pub const DIM_LEVEL: usize = 4;

    /// Add indices to the dim level.
    pub fn dimIndices(self: Text, indices: []const usize) Text {
        var s = self;
        s.padIndices(DIM_LEVEL);
        // Append indices to level 4
        var new_indices = std.ArrayList(usize).init(std.heap.page_allocator);
        defer new_indices.deinit();
        // Copy existing level 4 indices
        if (s.indices[DIM_LEVEL].len > 0) {
            new_indices.appendSlice(s.indices[DIM_LEVEL]) catch return self;
        }
        new_indices.appendSlice(indices) catch return self;
        s.indices[DIM_LEVEL] = new_indices.toOwnedSlice() catch return self;
        return s;
    }

    /// Add a range of indices to the dim level.
    pub fn dimRange(self: Text, start: usize, end: usize) Text {
        var s = self;
        s.padIndices(DIM_LEVEL);
        var new_indices = std.ArrayList(usize).init(std.heap.page_allocator);
        defer new_indices.deinit();
        if (s.indices[DIM_LEVEL].len > 0) {
            new_indices.appendSlice(s.indices[DIM_LEVEL]) catch return self;
        }
        var i = start;
        while (i < end) : (i += 1) {
            new_indices.append(i) catch return self;
        }
        s.indices[DIM_LEVEL] = new_indices.toOwnedSlice() catch return self;
        return s;
    }

    /// Dim all occurrences of a substring.
    pub fn dimSubstring(self: Text, substr: []const u8) Text {
        var s = self;
        var start: usize = 0;
        while (start < s.text.len) {
            const pos = std.mem.indexOf(u8, s.text[start..], substr);
            if (pos == null) break;
            const abs_pos = start + pos.?;
            s = s.dimRange(abs_pos, abs_pos + substr.len);
            start = abs_pos + substr.len;
        }
        return s;
    }

    /// Dim all characters.
    pub fn dimAll(self: Text) Text {
        return self.colorRange(DIM_LEVEL, 0, self.text.len);
    }

    // --- Unbold operations (level 5) ---
    pub const UNBOLD_LEVEL: usize = 5;

    /// Add indices to the unbold level.
    pub fn unboldIndices(self: Text, indices: []const usize) Text {
        var s = self;
        s.padIndices(UNBOLD_LEVEL);
        var new_indices = std.ArrayList(usize).init(std.heap.page_allocator);
        defer new_indices.deinit();
        if (s.indices[UNBOLD_LEVEL].len > 0) {
            new_indices.appendSlice(s.indices[UNBOLD_LEVEL]) catch return self;
        }
        new_indices.appendSlice(indices) catch return self;
        s.indices[UNBOLD_LEVEL] = new_indices.toOwnedSlice() catch return self;
        return s;
    }

    /// Add a range of indices to the unbold level.
    pub fn unboldRange(self: Text, start: usize, end: usize) Text {
        var s = self;
        s.padIndices(UNBOLD_LEVEL);
        var new_indices = std.ArrayList(usize).init(std.heap.page_allocator);
        defer new_indices.deinit();
        if (s.indices[UNBOLD_LEVEL].len > 0) {
            new_indices.appendSlice(s.indices[UNBOLD_LEVEL]) catch return self;
        }
        var i = start;
        while (i < end) : (i += 1) {
            new_indices.append(i) catch return self;
        }
        s.indices[UNBOLD_LEVEL] = new_indices.toOwnedSlice() catch return self;
        return s;
    }

    /// Unbold all occurrences of a substring.
    pub fn unboldSubstring(self: Text, substr: []const u8) Text {
        var s = self;
        var start: usize = 0;
        while (start < s.text.len) {
            const pos = std.mem.indexOf(u8, s.text[start..], substr);
            if (pos == null) break;
            const abs_pos = start + pos.?;
            s = s.unboldRange(abs_pos, abs_pos + substr.len);
            start = abs_pos + substr.len;
        }
        return s;
    }

    /// Unbold all characters.
    pub fn unboldAll(self: Text) Text {
        return self.colorRange(UNBOLD_LEVEL, 0, self.text.len);
    }

    // --- Error color operations (level 6) ---
    pub const ERROR_COLOR_LEVEL: usize = 6;

    /// Add indices to the error color level.
    pub fn errorColorIndices(self: Text, indices: []const usize) Text {
        var s = self;
        s.padIndices(ERROR_COLOR_LEVEL);
        var new_indices = std.ArrayList(usize).init(std.heap.page_allocator);
        defer new_indices.deinit();
        if (s.indices[ERROR_COLOR_LEVEL].len > 0) {
            new_indices.appendSlice(s.indices[ERROR_COLOR_LEVEL]) catch return self;
        }
        new_indices.appendSlice(indices) catch return self;
        s.indices[ERROR_COLOR_LEVEL] = new_indices.toOwnedSlice() catch return self;
        return s;
    }

    /// Add a range of indices to the error color level.
    pub fn errorColorRange(self: Text, start: usize, end: usize) Text {
        var s = self;
        s.padIndices(ERROR_COLOR_LEVEL);
        var new_indices = std.ArrayList(usize).init(std.heap.page_allocator);
        defer new_indices.deinit();
        if (s.indices[ERROR_COLOR_LEVEL].len > 0) {
            new_indices.appendSlice(s.indices[ERROR_COLOR_LEVEL]) catch return self;
        }
        var i = start;
        while (i < end) : (i += 1) {
            new_indices.append(i) catch return self;
        }
        s.indices[ERROR_COLOR_LEVEL] = new_indices.toOwnedSlice() catch return self;
        return s;
    }

    /// Error-color all occurrences of a substring.
    pub fn errorColorSubstring(self: Text, substr: []const u8) Text {
        var s = self;
        var start: usize = 0;
        while (start < s.text.len) {
            const pos = std.mem.indexOf(u8, s.text[start..], substr);
            if (pos == null) break;
            const abs_pos = start + pos.?;
            s = s.errorColorRange(abs_pos, abs_pos + substr.len);
            start = abs_pos + substr.len;
        }
        return s;
    }

    /// Error-color the Nth occurrence of a substring.
    pub fn errorColorNthSubstring(self: Text, substr: []const u8, occurrence_index: usize) Text {
        var s = self;
        var start: usize = 0;
        var count: usize = 0;
        while (start < s.text.len) {
            const pos = std.mem.indexOf(u8, s.text[start..], substr);
            if (pos == null) break;
            const abs_pos = start + pos.?;
            if (count == occurrence_index) {
                return s.errorColorRange(abs_pos, abs_pos + substr.len);
            }
            count += 1;
            start = abs_pos + substr.len;
        }
        return s;
    }

    /// Error-color the last occurrence of a substring.
    pub fn errorColorLastSubstring(self: Text, substr: []const u8) Text {
        var s = self;
        var start: usize = 0;
        var last_pos: ?usize = null;
        while (start < s.text.len) {
            const pos = std.mem.indexOf(u8, s.text[start..], substr);
            if (pos == null) break;
            last_pos = start + pos.?;
            start = last_pos.? + substr.len;
        }
        if (last_pos) |lp| {
            return s.errorColorRange(lp, lp + substr.len);
        }
        return s;
    }

    /// Error-color all characters.
    pub fn errorColorAll(self: Text) Text {
        return self.colorRange(ERROR_COLOR_LEVEL, 0, self.text.len);
    }

    // --- Success color operations (level 7) ---
    pub const SUCCESS_COLOR_LEVEL: usize = 7;

    /// Add indices to the success color level.
    pub fn successColorIndices(self: Text, indices: []const usize) Text {
        var s = self;
        s.padIndices(SUCCESS_COLOR_LEVEL);
        var new_indices = std.ArrayList(usize).init(std.heap.page_allocator);
        defer new_indices.deinit();
        if (s.indices[SUCCESS_COLOR_LEVEL].len > 0) {
            new_indices.appendSlice(s.indices[SUCCESS_COLOR_LEVEL]) catch return self;
        }
        new_indices.appendSlice(indices) catch return self;
        s.indices[SUCCESS_COLOR_LEVEL] = new_indices.toOwnedSlice() catch return self;
        return s;
    }

    /// Add a range of indices to the success color level.
    pub fn successColorRange(self: Text, start: usize, end: usize) Text {
        var s = self;
        s.padIndices(SUCCESS_COLOR_LEVEL);
        var new_indices = std.ArrayList(usize).init(std.heap.page_allocator);
        defer new_indices.deinit();
        if (s.indices[SUCCESS_COLOR_LEVEL].len > 0) {
            new_indices.appendSlice(s.indices[SUCCESS_COLOR_LEVEL]) catch return self;
        }
        var i = start;
        while (i < end) : (i += 1) {
            new_indices.append(i) catch return self;
        }
        s.indices[SUCCESS_COLOR_LEVEL] = new_indices.toOwnedSlice() catch return self;
        return s;
    }

    /// Success-color all occurrences of a substring.
    pub fn successColorSubstring(self: Text, substr: []const u8) Text {
        var s = self;
        var start: usize = 0;
        while (start < s.text.len) {
            const pos = std.mem.indexOf(u8, s.text[start..], substr);
            if (pos == null) break;
            const abs_pos = start + pos.?;
            s = s.successColorRange(abs_pos, abs_pos + substr.len);
            start = abs_pos + substr.len;
        }
        return s;
    }

    /// Success-color the Nth occurrence of a substring.
    pub fn successColorNthSubstring(self: Text, substr: []const u8, occurrence_index: usize) Text {
        var s = self;
        var start: usize = 0;
        var count: usize = 0;
        while (start < s.text.len) {
            const pos = std.mem.indexOf(u8, s.text[start..], substr);
            if (pos == null) break;
            const abs_pos = start + pos.?;
            if (count == occurrence_index) {
                return s.successColorRange(abs_pos, abs_pos + substr.len);
            }
            count += 1;
            start = abs_pos + substr.len;
        }
        return s;
    }

    /// Success-color the last occurrence of a substring.
    pub fn successColorLastSubstring(self: Text, substr: []const u8) Text {
        var s = self;
        var start: usize = 0;
        var last_pos: ?usize = null;
        while (start < s.text.len) {
            const pos = std.mem.indexOf(u8, s.text[start..], substr);
            if (pos == null) break;
            last_pos = start + pos.?;
            start = last_pos.? + substr.len;
        }
        if (last_pos) |lp| {
            return s.successColorRange(lp, lp + substr.len);
        }
        return s;
    }

    /// Success-color all characters.
    pub fn successColorAll(self: Text) Text {
        return self.colorRange(SUCCESS_COLOR_LEVEL, 0, self.text.len);
    }

    // --- Generic color operations ---

    /// Add indices to a generic color level.
    pub fn colorIndices(self: Text, index_level: usize, indices: []const usize) Text {
        var s = self;
        if (index_level >= s.indices.len) return self;
        s.padIndices(index_level);
        var new_indices = std.ArrayList(usize).init(std.heap.page_allocator);
        defer new_indices.deinit();
        if (s.indices[index_level].len > 0) {
            new_indices.appendSlice(s.indices[index_level]) catch return self;
        }
        new_indices.appendSlice(indices) catch return self;
        s.indices[index_level] = new_indices.toOwnedSlice() catch return self;
        return s;
    }

    /// Add a range of indices to a generic color level.
    pub fn colorRange(self: Text, index_level: usize, start: usize, end: usize) Text {
        var s = self;
        if (index_level >= s.indices.len) return self;
        s.padIndices(index_level);
        var new_indices = std.ArrayList(usize).init(std.heap.page_allocator);
        defer new_indices.deinit();
        if (s.indices[index_level].len > 0) {
            new_indices.appendSlice(s.indices[index_level]) catch return self;
        }
        var i = start;
        while (i < end) : (i += 1) {
            new_indices.append(i) catch return self;
        }
        s.indices[index_level] = new_indices.toOwnedSlice() catch return self;
        return s;
    }

    /// Color all occurrences of a substring at a given level.
    pub fn colorSubstring(self: Text, index_level: usize, substr: []const u8) Text {
        var s = self;
        if (index_level >= s.indices.len) return self;
        var start: usize = 0;
        while (start < s.text.len) {
            const pos = std.mem.indexOf(u8, s.text[start..], substr);
            if (pos == null) break;
            const abs_pos = start + pos.?;
            s = s.colorRange(index_level, abs_pos, abs_pos + substr.len);
            start = abs_pos + substr.len;
        }
        return s;
    }

    /// Color all characters at a given level.
    pub fn colorAll(self: Text, index_level: usize) Text {
        return self.colorRange(index_level, 0, self.text.len);
    }

    /// Color the Nth occurrence of a substring at a given level.
    pub fn colorNthSubstring(self: Text, index_level: usize, substr: []const u8, occurrence_index: usize) Text {
        var s = self;
        if (index_level >= s.indices.len) return self;
        var start: usize = 0;
        var count: usize = 0;
        while (start < s.text.len) {
            const pos = std.mem.indexOf(u8, s.text[start..], substr);
            if (pos == null) break;
            const abs_pos = start + pos.?;
            if (count == occurrence_index) {
                return s.colorRange(index_level, abs_pos, abs_pos + substr.len);
            }
            count += 1;
            start = abs_pos + substr.len;
        }
        return s;
    }

    /// Color the last occurrence of a substring at a given level.
    pub fn colorLastSubstring(self: Text, index_level: usize, substr: []const u8) Text {
        var s = self;
        if (index_level >= s.indices.len) return self;
        var start: usize = 0;
        var last_pos: ?usize = null;
        while (start < s.text.len) {
            const pos = std.mem.indexOf(u8, s.text[start..], substr);
            if (pos == null) break;
            last_pos = start + pos.?;
            start = last_pos.? + substr.len;
        }
        if (last_pos) |lp| {
            return s.colorRange(index_level, lp, lp + substr.len);
        }
        return s;
    }

    /// Get the text content.
    pub fn content(self: *const Text) []const u8 {
        return self.text;
    }

    /// Get the character count.
    pub fn len(self: *const Text) usize {
        return self.text.len;
    }

    /// Serialize this text into the protocol format.
    /// Format: [prefix][indices]$text_bytes
    /// prefix: 'x' if selected, 'z' if opaque (in reverse order)
    /// indices: each level's indices joined by ',', levels separated by '$'
    /// text_bytes: each byte as decimal, joined by ','
    pub fn serialize(self: *const Text) []u8 {
        // Build the serialized string
        var buf = std.ArrayList(u8).init(std.heap.page_allocator);
        errdefer buf.deinit();

        // Prefix
        if (self.is_selected) {
            buf.append('x') catch return "";
        }
        if (self.is_opaque) {
            buf.append('z') catch return "";
        }

        // Indices
        var i: usize = 0;
        while (i < self.index_count) : (i += 1) {
            if (i > 0) buf.append('$') catch return "";
            const level_indices = self.indices[i];
            var j: usize = 0;
            while (j < level_indices.len) : (j += 1) {
                if (j > 0) buf.append(',') catch return "";
                std.fmt.formatIntBuf(buf.writer(), level_indices[j], 10, .{}, {}) catch return "";
            }
        }

        // Text bytes as decimal
        var j: usize = 0;
        while (j < self.text.len) : (j += 1) {
            if (j > 0) buf.append(',') catch return "";
            std.fmt.formatIntBuf(buf.writer(), self.text[j], 10, .{}, {}) catch return "";
        }

        return buf.toOwnedSlice() catch "";
    }
};

/// Print text to stdout using the Zeg protocol.
pub fn printText(text: Text) void {
    const serialized = text.serialize();
    defer std.heap.page_allocator.free(serialized);
    _ = std.posix.write(1, "\x1bPztext;" ++ serialized ++ "\x1b\\") catch {};
}

/// Print text with coordinates.
pub fn printTextWithCoordinates(text: Text, x: usize, y: usize, width: ?usize, height: ?usize) void {
    const w = if (width) |w| std.fmt.bufPrintAlloc(std.heap.page_allocator, "{}", .{w}) catch "" else "";
    const h = if (height) |h| std.fmt.bufPrintAlloc(std.heap.page_allocator, "{}", .{h}) catch "";
    defer {
        if (width) |_| std.heap.page_allocator.free(w);
        if (height) |_| std.heap.page_allocator.free(h);
    }
    const serialized = text.serialize();
    defer std.heap.page_allocator.free(serialized);
    _ = std.posix.write(1, "\x1bPztext;{}/{}/{}/{};{}\x1b\\", .{ x, y, w, h, serialized }) catch {};
}

/// Serialize text to protocol string.
pub fn serializeText(text: *const Text) []u8 {
    const serialized = text.serialize();
    var buf = std.ArrayList(u8).init(std.heap.page_allocator);
    errdefer buf.deinit();
    buf.appendSlice("\x1bPztext;") catch return "";
    buf.appendSlice(serialized) catch return "";
    buf.appendSlice("\x1b\\") catch return "";
    return buf.toOwnedSlice() catch "";
}

/// Serialize text with coordinates.
pub fn serializeTextWithCoordinates(text: *const Text, x: usize, y: usize, width: ?usize, height: ?usize) []u8 {
    const w = if (width) |w| std.fmt.bufPrintAlloc(std.heap.page_allocator, "{}", .{w}) catch "" else "";
    const h = if (height) |h| std.fmt.bufPrintAlloc(std.heap.page_allocator, "{}", .{h}) catch "";
    defer {
        if (width) |_| std.heap.page_allocator.free(w);
        if (height) |_| std.heap.page_allocator.free(h);
    }
    const serialized = text.serialize();
    defer std.heap.page_allocator.free(serialized);
    var buf = std.ArrayList(u8).init(std.heap.page_allocator);
    errdefer buf.deinit();
    std.fmt.formatTo(buf.writer(), "\x1bPztext;{}/{}/{}/{};{}\x1b\\", .{ x, y, w, h, serialized }) catch return "";
    return buf.toOwnedSlice() catch "";
}

test "zeg tile ui_components text basic" {
    const allocator = std.heap.page_allocator;
    var t = Text.initStr("hello");
    defer t.deinit(allocator);
    try std.testing.expectEqualStrings("hello", t.content());
}

test "zeg tile ui_components text selected" {
    const allocator = std.heap.page_allocator;
    var t = Text.initStr("hello").selected();
    defer t.deinit(allocator);
    try std.testing.expect(t.is_selected);
}

test "zeg tile ui_components text opaque" {
    const allocator = std.heap.page_allocator;
    var t = Text.initStr("hello").makeOpaque();
    defer t.deinit(allocator);
    try std.testing.expect(t.is_opaque);
}

test "zeg tile ui_components text serialize" {
    const allocator = std.heap.page_allocator;
    var t = Text.initStr("ab");
    defer t.deinit(allocator);
    const s = t.serialize();
    // "ab" -> bytes 97,98 -> "97,98"
    try std.testing.expectEqualStrings("97,98", s);
}

test "zeg tile ui_components text serialize selected" {
    const allocator = std.heap.page_allocator;
    var t = Text.initStr("ab").selected();
    defer t.deinit(allocator);
    const s = t.serialize();
    try std.testing.expectEqualStrings("x97,98", s);
}

test "zeg tile ui_components text serialize opaque" {
    const allocator = std.heap.page_allocator;
    var t = Text.initStr("ab").makeOpaque();
    defer t.deinit(allocator);
    const s = t.serialize();
    try std.testing.expectEqualStrings("z97,98", s);
}

test "zeg tile ui_components text dimRange" {
    const allocator = std.heap.page_allocator;
    var t = Text.initStr("hello");
    defer t.deinit(allocator);
    t = t.dimRange(1, 3); // dim 'el'
    const s = t.serialize();
    // Should contain indices for level 4: "1,2"
    try std.testing.expect(std.mem.indexOf(u8, s, "1,2") != null);
}
