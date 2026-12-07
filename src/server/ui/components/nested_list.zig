/// UI nested list component — renders hierarchical lists in terminal UI.

const std = @import("std");
const text_component = @import("text.zig");
const Text = text_component.Text;
const Coordinates = text_component.Coordinates;
const isTooHigh = text_component.isTooHigh;
const stringifyText = text_component.stringifyText;
const parseSelected = text_component.parseSelected;
const parseOpaque = text_component.parseOpaque;
const parseIndices = text_component.parseIndices;
const parseText = text_component.parseText;
const terminal_character = @import("../../panes/terminal_character.zig");
const CharacterStyles = terminal_character.CharacterStyles;
const AnsiCode = terminal_character.AnsiCode;
const data = @import("utils").data;

/// RESET_STYLES.
const RESET_STYLES = "\x1b[0m";

// ---------------------------------------------------------------------------
// NestedListItem — matches the upstream Rust server's ui/components/nested_list.rs
// ---------------------------------------------------------------------------

/// A single item in a nested list.
pub const NestedListItem = struct {
    text: Text,
    indentation_level: usize = 0,

    pub fn init(text: Text) NestedListItem {
        return .{ .text = text };
    }

    pub fn withIndentation(self: NestedListItem, level: usize) NestedListItem {
        return .{ .text = self.text, .indentation_level = level };
    }
};

// ---------------------------------------------------------------------------
// Nested list rendering — matches the upstream Rust server's ui/components/nested_list.rs
// ---------------------------------------------------------------------------

/// Render a nested list with the given contents and styling.
pub fn nestedList(allocator: std.mem.Allocator, contents: []NestedListItem, style: *const data.Style, coordinates: ?Coordinates) ![]u8 {
    var stringified: std.ArrayList(u8) = .empty;
    errdefer stringified.deinit(allocator);

    const max_width = if (coordinates) |c| c.width orelse maxNestedItemWidth(contents) else maxNestedItemWidth(contents);

    var line_index: usize = 0;
    while (line_index < contents.len) : (line_index += 1) {
        const line_item = &contents[line_index];

        if (isTooHigh(line_index + 1, coordinates)) {
            break;
        }

        const style_declaration = if (line_item.text.selected)
            style.colors.list_selected
        else
            style.colors.list_unselected;

        const padding = line_item.indentation_level * 2 + 1;
        const bulletin = if (line_item.indentation_level % 2 == 0) "> " else "- ";
        const bulletin_len: usize = bulletin.len;

        const text_style = if (line_item.text.is_opaque or line_item.text.selected) blk: {
            var cs = CharacterStyles.from(style_declaration);
            cs.background = .{ .named_color = .black };
            break :blk cs;
        } else CharacterStyles.from(style_declaration);

        const text_result = try stringifyText(
            allocator,
            line_item.text,
            padding + bulletin_len,
            coordinates,
            &style_declaration,
            &style.colors,
            blk: {
                var ts = text_style;
                ts.bold = .{ .on = {} };
                break :blk ts;
            },
        );

        const padded_text = try padLine(allocator, text_result.text_str, max_width, padding, text_result.text_width);
        defer allocator.free(padded_text);
        allocator.free(text_result.text_str);

        var row_cursor_buf: [32]u8 = undefined;
        const go_to_row_instruction = if (coordinates) |c| c.writeWithYOffset(line_index, &row_cursor_buf) else if (line_index != 0) "\n\r" else "";

        try stringified.appendSlice(allocator, go_to_row_instruction);
        try stringified.appendSlice(allocator, text_style.toString());
        // padding spaces
        var i: usize = 0;
        while (i < padding) : (i += 1) {
            try stringified.append(allocator, ' ');
        }
        try stringified.appendSlice(allocator, bulletin);
        try stringified.appendSlice(allocator, text_style.toString()); // bold style applied via stringifyText
        try stringified.appendSlice(allocator, padded_text);
        try stringified.appendSlice(allocator, RESET_STYLES);

        // Free the text element's indices
        for (line_item.text.indices) |idx| std.heap.page_allocator.free(idx);
    }

    return stringified.toOwnedSlice(allocator);
}

/// Find the maximum width of a nested list item.
fn maxNestedItemWidth(contents: []NestedListItem) usize {
    var max_width: usize = 0;
    for (contents) |item| {
        const item_width: usize = if (item.text.text.len > 0) item.text.text[0] else 0; // simplified
        if (item_width > max_width) {
            max_width = item_width;
        }
    }
    return max_width;
}

/// Pad a line to the maximum width.
fn padLine(allocator: std.mem.Allocator, text: []const u8, max_width: usize, padding: usize, text_width: usize) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);

    try buf.appendSlice(allocator, text);

    const text_with_padding = text_width + padding;
    if (text_with_padding < max_width) {
        const pad_len = max_width - text_with_padding;
        var i: usize = 0;
        while (i < pad_len) : (i += 1) {
            try buf.append(allocator, ' ');
        }
    }

    return buf.toOwnedSlice(allocator);
}

/// Parse nested list items from serialized strings.
pub fn parseNestedListItems(allocator: std.mem.Allocator, stringified: []const u8) ![]NestedListItem {
    var result: std.ArrayList(NestedListItem) = .empty;
    defer {
        for (result.items) |item| {
            for (item.text.indices) |idx| std.heap.page_allocator.free(idx);
        }
    }

    // Split by ';' to get individual items
    var remaining = stringified;
    while (remaining.len > 0) {
        const semi_pos = std.mem.indexOfScalar(u8, remaining, ';') orelse {
            const item = try parseSingleNestedListItem(allocator, remaining);
            result.append(allocator, item) catch return result.toOwnedSlice(allocator);
            break;
        };

        const item_str = remaining[0..semi_pos];
        const item = try parseSingleNestedListItem(allocator, item_str);
        result.append(allocator, item) catch return result.toOwnedSlice(allocator);
        remaining = remaining[semi_pos + 1 ..];
    }

    return result.toOwnedSlice(allocator);
}

/// Parse a single nested list item.
fn parseSingleNestedListItem(_: std.mem.Allocator, stringified: []const u8) !NestedListItem {
    var remaining = stringified;

    // Parse indentation level (simplified: first number before any other marker)
    const indentation_level = parseIndentationLevel(&remaining);

    const selected = parseSelected(&remaining);
    const is_opaque = parseOpaque(&remaining);
    const indices = parseIndices(&remaining);
    const text_bytes = try parseText(&remaining);

    return NestedListItem{
        .text = Text{
            .text = text_bytes,
            .selected = selected,
            .is_opaque = is_opaque,
            .indices = indices,
        },
        .indentation_level = indentation_level,
    };
}

/// Parse indentation level from a string (count leading '|' characters).
fn parseIndentationLevel(stringified: *[]const u8) usize {
    var level: usize = 0;
    while (stringified.*.len > 0 and stringified.*[0] == '|') {
        level += 1;
        stringified.* = stringified.*[1..];
    }
    return level;
}

// ===========================================================================
// Tests
// ===========================================================================

test "zeg server ui components nested_list basic" {
    const allocator = std.testing.allocator;
    var texts = try allocator.alloc(NestedListItem, 2);
    defer allocator.free(texts);
    texts[0] = NestedListItem{ .text = Text{ .text = "Item 1", .selected = false, .is_opaque = false, .indices = &.{} }, .indentation_level = 0 };
    texts[1] = NestedListItem{ .text = Text{ .text = "Item 2", .selected = false, .is_opaque = false, .indices = &.{} }, .indentation_level = 1 };

    const style = data.Style{
        .colors = data.Styling{
            .list_unselected = data.StyleDeclaration{},
            .list_selected = data.StyleDeclaration{},
        },
    };

    const result = try nestedList(allocator, texts, &style, null);
    defer allocator.free(result);
    try std.testing.expect(result.len > 0);
}
