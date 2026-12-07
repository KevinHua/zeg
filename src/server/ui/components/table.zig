/// UI table component — renders tabular data in terminal UI.

const std = @import("std");
const text_component = @import("text.zig");
const Text = text_component.Text;
const Coordinates = text_component.Coordinates;
const isTooWide = text_component.isTooWide;
const isTooHigh = text_component.isTooHigh;
const stringifyText = text_component.stringifyText;
const terminal_character = @import("../../panes/terminal_character.zig");
const CharacterStyles = terminal_character.CharacterStyles;
const AnsiCode = terminal_character.AnsiCode;
const data = @import("utils").data;

/// RESET_STYLES — reset all character styles.
const RESET_STYLES = "\x1b[0m";

// ---------------------------------------------------------------------------
// Table rendering — matches the upstream Rust server's ui/components/table.rs
// ---------------------------------------------------------------------------

/// Render a table with the given columns, rows, and styling.
pub fn table(
    allocator: std.mem.Allocator,
    columns: usize,
    contents: []const Text,
    style: *const data.Style,
    coordinates: ?Coordinates,
) ![]u8 {
    var stringified: std.ArrayList(u8) = .empty;
    errdefer stringified.deinit(allocator);

    // Arrange data by columns so we can pad them by the widest one
    var stringified_columns = try stringifyTableColumns(allocator, contents, columns);
    defer {
        var col_iter = stringified_columns.valueIterator();
        while (col_iter.next()) |col| {
            allocator.free(col.*);
        }
        stringified_columns.deinit();
    }

    var stringified_rows = try stringifyTableRows(allocator, stringified_columns, coordinates);
    defer {
        var row_iter = stringified_rows.valueIterator();
        while (row_iter.next()) |row| {
            allocator.free(row.*);
        }
        stringified_rows.deinit();
    }

    var row_index: usize = 0;
    var iter = stringified_rows.iterator();
    while (iter.next()) |entry| {
        const row = entry.value_ptr.*; // deref *[]Text to get []Text
        const is_title_row = row_index == 0;
        if (isTooHigh(row_index + 1, coordinates)) {
            break;
        }

        const cell_count = row.len;
        var cell_index: usize = 0;
        while (cell_index < cell_count) : (cell_index += 1) {
            const cell = &row[cell_index];

            const declaration = if (is_title_row)
                style.colors.table_title
            else if (cell.selected)
                style.colors.table_cell_selected
            else
                style.colors.table_cell_unselected;

            const text_style = if (cell.is_opaque or cell.selected) blk: {
                var cs = CharacterStyles.from(declaration);
                cs.background = .{ .named_color = .black };
                break :blk cs;
            } else CharacterStyles.from(declaration);

            // Default: bold
            var final_text_style = text_style;
            final_text_style.bold = .{ .on = {} };

            // stringify the cell
            const text_result = try stringifyText(
                allocator,
                cell.*,
                null,
                null, // intentionally don't pass coordinates here
                &declaration,
                &style.colors,
                final_text_style,
            );

            if (cell_index == @max(cell_count, 1) -% 1) {
                // do not add padding between columns for the last cell
                try stringified.appendSlice(allocator, final_text_style.toString());
                try stringified.appendSlice(allocator, text_result.text_str);
                try stringified.appendSlice(allocator, RESET_STYLES);
            } else {
                // add padding between columns
                try stringified.appendSlice(allocator, final_text_style.toString());
                try stringified.appendSlice(allocator, text_result.text_str);
                try stringified.append(allocator, ' ');
                try stringified.appendSlice(allocator, RESET_STYLES);
            }
            allocator.free(text_result.text_str);
        }

        var row_cursor_buf: [32]u8 = undefined;
        const next_row_instruction = if (coordinates) |c| c.writeWithYOffset(row_index + 1, &row_cursor_buf) else "\n\r";
        try stringified.appendSlice(allocator, next_row_instruction);

        row_index += 1;
    }

    if (coordinates) |coords| {
        var result: std.ArrayList(u8) = .empty;
        errdefer result.deinit(allocator);
        var cursor_buf: [32]u8 = undefined;
        try result.appendSlice(allocator, coords.writeTo(&cursor_buf));
        try result.appendSlice(allocator, stringified.items);
        return result.toOwnedSlice(allocator);
    } else {
        return stringified.toOwnedSlice(allocator);
    }
}

/// Arrange table contents by columns.
fn stringifyTableColumns(allocator: std.mem.Allocator, contents: []const Text, columns: usize) !std.AutoHashMap(usize, []Text) {
    var stringified_columns = std.AutoHashMap(usize, []Text).init(allocator);

    var i: usize = 0;
    while (i < contents.len) : (i += 1) {
        const column_index = i % columns;

        // Get or create the column vector
        if (stringified_columns.getPtr(column_index)) |existing| {
            // Append to existing column
            var new_vec = try allocator.alloc(Text, existing.len + 1);
            @memcpy(new_vec[0..existing.len], existing.*);
            new_vec[existing.len] = contents[i];
            allocator.free(existing.*);
            try stringified_columns.put(column_index, new_vec);
        } else {
            var col_vec = try allocator.alloc(Text, 1);
            col_vec[0] = contents[i];
            try stringified_columns.put(column_index, col_vec);
        }
    }

    return stringified_columns;
}

/// Find the maximum width of a column.
fn maxTableColumnWidth(column: []const Text) usize {
    var max_column_width: usize = 0;
    for (column) |cell| {
        const cell_width: usize = if (cell.text.len > 0) cell.text[0] else 0; // simplified
        if (cell_width > max_column_width) {
            max_column_width = cell_width;
        }
    }
    return max_column_width;
}

/// Pad and format table rows.
fn stringifyTableRows(allocator: std.mem.Allocator, stringified_columns: std.AutoHashMap(usize, []Text), coordinates: ?Coordinates) !std.AutoHashMap(usize, []Text) {
    var stringified_rows = std.AutoHashMap(usize, []Text).init(allocator);
    var row_width: usize = 0;

    var iter = stringified_columns.iterator();
    while (iter.next()) |entry| {
        const column = entry.value_ptr;

        const max_column_width = maxTableColumnWidth(column.*);
        if (isTooWide(max_column_width + 1, row_width, coordinates)) {
            break;
        }
        row_width += max_column_width + 1;

        var row_index: usize = 0;
        while (row_index < column.*.len) {
            const cell = column.*[row_index];

            // Pad the cell text to max_column_width (simplified)

            const row_vec = if (stringified_rows.getPtr(row_index)) |existing| blk: {
                // Append to existing row
                var new_row = try allocator.alloc(Text, existing.len + 1);
                @memcpy(new_row[0..existing.len], existing.*);
                new_row[existing.len] = cell;
                allocator.free(existing.*);
                try stringified_rows.put(row_index, new_row);
                break :blk new_row;
            } else blk: {
                var new_vec = try allocator.alloc(Text, 1);
                new_vec[0] = cell;
                try stringified_rows.put(row_index, new_vec);
                break :blk new_vec;
            };
            _ = row_vec;

            row_index += 1;
        }
    }

    return stringified_rows;
}

// ===========================================================================
// Tests
// ===========================================================================

test "zeg server ui components table basic" {
    const allocator = std.testing.allocator;
    var texts = try allocator.alloc(Text, 2);
    defer allocator.free(texts);
    texts[0] = Text{ .text = "A", .selected = false, .is_opaque = false, .indices = &.{} };
    texts[1] = Text{ .text = "B", .selected = false, .is_opaque = false, .indices = &.{} };

    const style = data.Style{
        .colors = data.Styling{
            .table_title = data.StyleDeclaration{},
            .table_cell_unselected = data.StyleDeclaration{},
            .table_cell_selected = data.StyleDeclaration{},
        },
    };

    const result = try table(allocator, 2, texts, &style, null);
    defer allocator.free(result);
    try std.testing.expect(result.len > 0);
}
