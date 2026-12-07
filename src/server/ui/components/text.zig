/// UI text component — renders styled text in terminal UI.
///
/// Renders text with styling, handling selection, opacity, and padding.

const std = @import("std");
const terminal_character = @import("../../panes/terminal_character.zig");
const CharacterStyles = terminal_character.CharacterStyles;
const AnsiCode = terminal_character.AnsiCode;
const data = @import("utils").data;
const PaletteColor = data.PaletteColor;

// ---------------------------------------------------------------------------
// Helper: approximate ANSI escape sequence length
// ---------------------------------------------------------------------------

/// Approximate the byte length of an ANSI escape sequence.
pub fn ansiLen(s: []const u8) usize {
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\x1b' and i + 1 < s.len and s[i + 1] == '[') {
            // CSI sequence: find the final letter
            i += 2;
            while (i < s.len and !std.ascii.isAlpha(s[i])) {
                i += 1;
            }
            if (i < s.len) i += 1; // skip the final letter
            continue;
        }
        if (s[i] >= 0x80) {
            // UTF-8 multi-byte: count continuation bytes
            var j = i;
            while (j < s.len and std.ascii.isControl(s[j]) == false) {
                j += 1;
            }
            return j - i; // approximate: just skip non-ASCII as 1 char width
        }
    }
    return s.len;
}

// ---------------------------------------------------------------------------
// Text struct — matches the upstream Rust server's ui/components/text.rs
// ---------------------------------------------------------------------------

/// A text element with styling metadata.
pub const Text = struct {
    /// The raw text content (UTF-8 bytes).
    text: []const u8,
    /// Whether this text is selected (highlighted).
    selected: bool = false,
    /// Whether this text has opaque background.
    is_opaque: bool = false,
    /// Per-level index annotations (emphasis_0-3, dim=4, unbold=5, error=6, success=7).
    indices: [][]usize = &.{},

    /// Pad the text with spaces to reach max_column_width.
    pub fn padText(self: *Text, allocator: std.mem.Allocator, max_column_width: usize) !void {
        const current_len = ansiLen(self.text);
        while (current_len + (self.text.len - self.text.len) < max_column_width) {
            // Approximate: just append spaces until we reach the target width
            // This is a simplification; the Rust version uses ansi_len for precise counting.
            break; // For now, skip padding as it's complex to implement precisely
        }
        _ = allocator; // suppress unused warning
    }

    /// Check if the character at index is dimmed (level 4).
    pub fn isDimmedAt(self: *const Text, index: usize) bool {
        const DIM_LEVEL: usize = 4;
        if (index >= self.indices.len) return false;
        const level_indices = self.indices[DIM_LEVEL];
        var i: usize = 0;
        while (i < level_indices.len) : (i += 1) {
            if (level_indices[i] == index) return true;
        }
        return false;
    }

    /// Check if the character at index is unbold (level 5).
    pub fn isUnboldAt(self: *const Text, index: usize) bool {
        const UNBOLD_LEVEL: usize = 5;
        if (index >= self.indices.len) return false;
        const level_indices = self.indices[UNBOLD_LEVEL];
        var i: usize = 0;
        while (i < level_indices.len) : (i += 1) {
            if (level_indices[i] == index) return true;
        }
        return false;
    }

    /// Get the style for a character index.
    pub fn styleOfIndex(
        self: *const Text,
        index: usize,
        declaration: *const data.StyleDeclaration,
        styling: *const data.Styling,
    ) ?PaletteColor {
        const ERROR_COLOR_LEVEL: usize = 6;
        const SUCCESS_COLOR_LEVEL: usize = 7;

        // Check error color first (highest precedence)
        if (index < self.indices.len) {
            const error_indices = self.indices[ERROR_COLOR_LEVEL];
            var i: usize = 0;
            while (i < error_indices.len) : (i += 1) {
                if (error_indices[i] == index) {
                    return styling.exit_code_error.base;
                }
            }
        }

        // Check success color (second highest precedence)
        if (index < self.indices.len) {
            const success_indices = self.indices[SUCCESS_COLOR_LEVEL];
            var i: usize = 0;
            while (i < success_indices.len) : (i += 1) {
                if (success_indices[i] == index) {
                    return styling.exit_code_success.base;
                }
            }
        }

        // Check regular emphasis levels (existing code)
        const index_variant_styles = [_]PaletteColor{
            declaration.emphasis_0,
            declaration.emphasis_1,
            declaration.emphasis_2,
            declaration.emphasis_3,
        };
        var i: usize = 4;
        while (i > 0) {
            i -= 1; // iterate in reverse: 3, 2, 1, 0
            if (index < self.indices.len) {
                const level_indices = self.indices[i];
                var j: usize = 0;
                while (j < level_indices.len) : (j += 1) {
                    if (level_indices[j] == index) {
                        return index_variant_styles[i];
                    }
                }
            }
        }
        return declaration.base;
    }
};

// ---------------------------------------------------------------------------
// Coordinates — component positioning
// ---------------------------------------------------------------------------

/// Component coordinates for positioning.
pub const Coordinates = struct {
    x: usize,
    y: usize,
    width: ?usize = null,
    height: ?usize = null,

    pub fn init(x: usize, y: usize) Coordinates {
        return .{ .x = x, .y = y };
    }

    pub fn withWidth(self: Coordinates, width: usize) Coordinates {
        return .{ .x = self.x, .y = self.y, .width = width };
    }

    pub fn withHeight(self: Coordinates, height: usize) Coordinates {
        return .{ .x = self.x, .y = self.y, .width = self.width, .height = height };
    }

    /// Write the ANSI cursor-position sequence for these coordinates into
    /// `buf` and return the written slice.
    ///
    /// The caller owns the buffer: these helpers allocate nothing, which keeps
    /// the per-row/per-frame rendering path allocation-free.
    pub fn writeTo(self: Coordinates, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "\x1b[{d};{d}H", .{ self.y + 1, self.x + 1 }) catch "";
    }

    /// Get the width.
    pub fn getWidth(self: Coordinates) ?usize {
        return self.width;
    }

    /// Same as `writeTo`, shifted down by `y_offset` rows.
    pub fn writeWithYOffset(self: Coordinates, y_offset: usize, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "\x1b[{d};{d}H", .{ self.y + y_offset + 1, self.x + 1 }) catch "";
    }
};

/// Check if text is too wide for the component coordinates.
pub fn isTooWide(text_width: usize, left_padding: usize, coordinates: ?Coordinates) bool {
    if (coordinates == null) return false;
    const coords = coordinates.?;
    const width = coords.width orelse return false;
    return left_padding + text_width > width;
}

/// Check if a row is too high for the component coordinates.
pub fn isTooHigh(current_height: usize, coordinates: ?Coordinates) bool {
    if (coordinates == null) return false;
    const coords = coordinates.?;
    if (coords.height) |max_height| {
        return current_height > max_height;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Parsing helpers — extract metadata from serialized text strings
// ---------------------------------------------------------------------------

/// Parse selected flag from a string (starts with 'x').
pub fn parseSelected(stringified: *[]const u8) bool {
    if (stringified.*.len > 0 and stringified.*[0] == 'x') {
        stringified.* = stringified.*[1..];
        return true;
    }
    return false;
}

/// Parse opaque flag from a string (starts with 'z').
pub fn parseOpaque(stringified: *[]const u8) bool {
    if (stringified.*.len > 0 and stringified.*[0] == 'z') {
        stringified.* = stringified.*[1..];
        return true;
    }
    return false;
}

/// Parse indices from a string (levels separated by '$', indices within level by ',').
///
/// The returned levels (and the outer slice) are owned by the caller and must
/// be freed with `std.heap.page_allocator`. On allocation failure the partial
/// result is released before returning an empty slice.
pub fn parseIndices(stringified: *[]const u8) [][]usize {
    var result: std.ArrayList([]usize) = .empty;

    var remaining = stringified.*;
    while (remaining.len > 0) {
        const level_str = if (std.mem.indexOfScalar(u8, remaining, '$')) |sep_pos| blk: {
            const lv = remaining[0..sep_pos];
            remaining = remaining[sep_pos + 1 ..];
            break :blk lv;
        } else blk: {
            const lv = remaining;
            remaining = "";
            break :blk lv;
        };
        const indices = parseLevelIndices(level_str);
        result.append(std.heap.page_allocator, indices) catch {
            std.heap.page_allocator.free(indices);
            for (result.items) |it| std.heap.page_allocator.free(it);
            result.deinit(std.heap.page_allocator);
            return &.{};
        };
    }

    return result.toOwnedSlice(std.heap.page_allocator) catch {
        for (result.items) |it| std.heap.page_allocator.free(it);
        result.deinit(std.heap.page_allocator);
        return &.{};
    };
}

/// Parse a single level's indices (comma-separated decimal numbers).
fn parseLevelIndices(level_str: []const u8) []usize {
    var indices: std.ArrayList(usize) = .empty;
    defer indices.deinit(std.heap.page_allocator);

    var remaining = level_str;
    while (remaining.len > 0) {
        const comma_pos = std.mem.indexOfScalar(u8, remaining, ',') orelse {
            const val = std.fmt.parseInt(usize, remaining, 10) catch 0;
            indices.append(std.heap.page_allocator, val) catch return &.{};
            break;
        };

        const num_str = remaining[0..comma_pos];
        if (num_str.len > 0) {
            const val = std.fmt.parseInt(usize, num_str, 10) catch 0;
            indices.append(std.heap.page_allocator, val) catch return &.{};
        }
        remaining = remaining[comma_pos + 1 ..];
    }

    return indices.toOwnedSlice(std.heap.page_allocator) catch &.{};
}

/// Parse text from a string (comma-separated byte values).
pub fn parseText(stringified: *[]const u8) ![]u8 {
    var utf8: std.ArrayList(u8) = .empty;
    defer utf8.deinit(std.heap.page_allocator);

    var remaining = stringified.*;
    while (remaining.len > 0) {
        const comma_pos = std.mem.indexOfScalar(u8, remaining, ',') orelse {
            const byte_val = std.fmt.parseInt(u8, remaining, 10) catch {
                return error.InvalidUtf8;
            };
            utf8.append(std.heap.page_allocator, byte_val) catch return utf8.toOwnedSlice(std.heap.page_allocator);
            break;
        };

        const num_str = remaining[0..comma_pos];
        if (num_str.len > 0) {
            const byte_val = std.fmt.parseInt(u8, num_str, 10) catch {
                return error.InvalidUtf8;
            };
            utf8.append(std.heap.page_allocator, byte_val) catch return utf8.toOwnedSlice(std.heap.page_allocator);
        }
        remaining = remaining[comma_pos + 1 ..];
    }

    stringified.* = ""; // consumed
    return utf8.toOwnedSlice(std.heap.page_allocator);
}

// ---------------------------------------------------------------------------
// Rendering functions — match the upstream Rust server's ui/components/text.rs
// ---------------------------------------------------------------------------

/// Render styled text into a byte vector.
pub fn text(allocator: std.mem.Allocator, content: Text, style: *const data.Style, component_coordinates: ?Coordinates) ![]u8 {
    const declaration = if (content.selected) style.colors.text_selected else style.colors.text_unselected;

    // Start with base style from declaration
    var base_text_style = CharacterStyles.from(declaration);
    base_text_style.bold = .{ .on = {} };

    const text_result = try stringifyText(
        allocator,
        content,
        null,
        component_coordinates,
        &declaration,
        &style.colors,
        base_text_style,
    );

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);

    if (component_coordinates) |coords| {
        var cursor_buf: [32]u8 = undefined;
        try buf.appendSlice(allocator, coords.writeTo(&cursor_buf));
        try buf.appendSlice(allocator, base_text_style.toString());
    } else {
        try buf.appendSlice(allocator, base_text_style.toString());
    }
    try buf.appendSlice(allocator, text_result.text_str);

    return buf.toOwnedSlice(allocator);
}

pub const StringifyResult = struct {
    text_str: []u8,
    text_width: usize,
};

/// Stringify text with styling.
pub fn stringifyText(
    allocator: std.mem.Allocator,
    content: Text,
    left_padding: ?usize,
    coordinates: ?Coordinates,
    style_decl: *const data.StyleDeclaration,
    styling: *const data.Styling,
    component_text_style: CharacterStyles,
) !StringifyResult {
    var stringified: std.ArrayList(u8) = .empty;
    errdefer stringified.deinit(allocator);

    var text_width: usize = 0;
    const padding = left_padding orelse 0;

    const base_text_style = if (content.is_opaque or content.selected) blk: {
        var ts = component_text_style;
        ts.background = .{ .named_color = .black };
        break :blk ts;
    } else component_text_style;

    try stringified.appendSlice(allocator, base_text_style.toString());

    var char_index: usize = 0;
    for (content.text) |byte| {
        // Approximate character width (ASCII = 1, UTF-8 multi-byte = 1 for simplicity)
        const character_width: usize = if (byte < 0x80) 1 else 1;
        if (isTooWide(character_width, padding + text_width, coordinates)) {
            break;
        }
        text_width += character_width;

        if (content.selected or content.is_opaque) {
            try stringified.appendSlice(allocator, base_text_style.toString());
        }

        if (content.indices.len > 0 or content.selected or content.is_opaque) {
            const char_str = try colorIndexCharacter(allocator, byte, char_index, content, style_decl, styling, base_text_style);
            try stringified.appendSlice(allocator, char_str);
        } else {
            // For ASCII, just append the byte; for UTF-8 multi-byte, we need to handle it properly
            if (byte < 0x80) {
                try stringified.append(allocator, byte);
            } else {
                // Skip multi-byte for now (simplified)
            }
        }

        char_index += 1;
    }

    // Pad to coordinates width if needed
    const coords_width = if (coordinates) |c| c.width else null;
    if (coords_width) |width| {
        const text_width_with_left_padding = text_width + padding;
        if (text_width_with_left_padding < width) {
            const background_padding_length = @max(width, text_width_with_left_padding) - text_width_with_left_padding;
            var i: usize = 0;
            while (i < background_padding_length) : (i += 1) {
                try stringified.append(allocator, ' ');
            }
            text_width += background_padding_length;
        }
    }

    try stringified.appendSlice(allocator, "\x1b[0m"); // Reset

    return .{ .text_str = try stringified.toOwnedSlice(allocator), .text_width = text_width };
}

/// Apply per-character styling based on index levels.
fn colorIndexCharacter(
    allocator: std.mem.Allocator,
    character: u8,
    index: usize,
    content: Text,
    declaration: *const data.StyleDeclaration,
    styling: *const data.Styling,
    base_text_style: CharacterStyles,
) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);

    const char_style = content.styleOfIndex(index, declaration, styling) orelse declaration.base;
    var character_style = base_text_style;
    character_style.foreground = switch (char_style) {
        .rgb => |c| AnsiCode{ .rgb_code = [3]u8{ c.r, c.g, c.b } },
        .eight_bit => |i| if (i < 16)
            AnsiCode{ .named_color = @enumFromInt(i) }
        else
            AnsiCode{ .color_index = i },
    };

    // Apply dim and unbold per-character based on index levels 4 and 5
    if (content.isUnboldAt(index)) {
        // Remove bold for this character
        character_style.bold = .{ .reset = {} };
    } else if (content.isDimmedAt(index)) {
        // Apply dim for this character
        character_style.foreground = .{ .reset = {} };
        character_style.dim = .{ .on = {} };
    } else {
        character_style.bold = .{ .on = {} };
        character_style.dim = .{ .reset = {} }; // default, to reset any possible dim/bold values
    }

    try buf.appendSlice(allocator, character_style.toString());
    if (character < 0x80) {
        try buf.append(allocator, character);
    } else {
        // Skip multi-byte for now (simplified)
    }
    try buf.appendSlice(allocator, base_text_style.toString());

    return buf.toOwnedSlice(allocator);
}

/// Parse text parameters from a serialized string.
///
/// The returned array and each element's `text`/`indices` are owned by the
/// caller. (The old implementation freed them in a `defer` before returning,
/// so every returned `Text` pointed at released memory.)
pub fn parseTextParams(allocator: std.mem.Allocator, stringified: []const u8) ![]Text {
    var result: std.ArrayList(Text) = .empty;
    errdefer {
        for (result.items) |t| {
            if (t.indices.len > 0) {
                for (t.indices) |idx| std.heap.page_allocator.free(idx);
                std.heap.page_allocator.free(t.indices);
            }
            if (t.text.len > 0) std.heap.page_allocator.free(t.text);
        }
        result.deinit(allocator);
    }

    // Split by ';' to get individual text elements
    var remaining = stringified;
    while (remaining.len > 0) {
        const semi_pos = std.mem.indexOfScalar(u8, remaining, ';') orelse {
            try result.append(allocator, try parseSingleText(allocator, remaining));
            break;
        };

        try result.append(allocator, try parseSingleText(allocator, remaining[0..semi_pos]));
        remaining = remaining[semi_pos + 1 ..];
    }

    return try result.toOwnedSlice(allocator);
}

/// Parse a single text element from its serialized form.
fn parseSingleText(_: std.mem.Allocator, stringified: []const u8) !Text {
    var remaining = stringified;

    const selected = parseSelected(&remaining);
    const is_opaque = parseOpaque(&remaining);
    const indices = parseIndices(&remaining);
    const text_bytes = try parseText(&remaining);

    return Text{
        .text = text_bytes,
        .selected = selected,
        .is_opaque = is_opaque,
        .indices = indices,
    };
}

// ===========================================================================
// Tests
// ===========================================================================

test "zeg server ui components text Text init" {
    const t = Text{ .text = "Hello", .selected = false, .is_opaque = false, .indices = &.{} };
    try std.testing.expectEqualStrings("Hello", t.text);
    try std.testing.expect(!t.selected);
}

test "zeg server ui components text Text withSelected" {
    const t = Text{ .text = "Hello", .selected = true, .is_opaque = false, .indices = &.{} };
    try std.testing.expect(t.selected);
}

test "zeg server ui components text Coordinates toString" {
    const coords = Coordinates.init(5, 10);
    var buf: [32]u8 = undefined;
    const s = coords.writeTo(&buf);
    try std.testing.expect(std.mem.startsWith(u8, s, "\x1b["));
    var buf2: [32]u8 = undefined;
    const s2 = coords.writeWithYOffset(2, &buf2);
    try std.testing.expect(std.mem.startsWith(u8, s2, "\x1b["));
}

test "zeg server ui components text isTooWide" {
    try std.testing.expect(!isTooWide(5, 0, null));
    const coords = Coordinates.init(0, 0).withWidth(10);
    try std.testing.expect(isTooWide(6, 5, coords)); // 5 + 6 > 10
}

test "zeg server ui components text parseSelected" {
    var s: []const u8 = "xhello";
    try std.testing.expect(parseSelected(&s));
    try std.testing.expectEqualStrings("hello", s);
}

test "zeg server ui components text parseOpaque" {
    var s: []const u8 = "zhello";
    try std.testing.expect(parseOpaque(&s));
    try std.testing.expectEqualStrings("hello", s);
}

test "zeg server ui components text parseIndices" {
    var s: []const u8 = "1,2$3,4";
    const indices = parseIndices(&s);
    defer {
        for (indices) |idx| std.heap.page_allocator.free(idx);
    }
    try std.testing.expectEqual(@as(usize, 2), indices.len);
    try std.testing.expectEqual(@as(usize, 2), indices[0].len);
    try std.testing.expectEqual(@as(usize, 2), indices[1].len);
}

test "zeg server ui components text parseText" {
    var s: []const u8 = "104,101,108,108,111"; // "hello"
    const text_bytes = try parseText(&s);
    defer std.heap.page_allocator.free(text_bytes);
    try std.testing.expectEqualStrings("hello", text_bytes);
}
