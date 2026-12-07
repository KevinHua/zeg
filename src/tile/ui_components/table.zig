/// Table UI component — renders tabular data for plugins.

const std = @import("std");
const Text = @import("text.zig").Text;

/// A table with arbitrary data rows.
pub const Table = struct {
    contents: std.ArrayList(std.ArrayList(Text)),

    pub fn init(allocator: std.mem.Allocator) Table {
        return .{
            .contents = std.ArrayList(std.ArrayList(Text)).init(allocator),
        };
    }

    pub fn deinit(self: *Table, allocator: std.mem.Allocator) void {
        var i = self.contents.items.len;
        while (i > 0) {
            i -= 1;
            self.contents.items[i].deinit(allocator);
        }
        self.contents.deinit(allocator);
    }

    /// Add a row from string values.
    pub fn addRow(self: *Table, allocator: std.mem.Allocator, row: []const []const u8) !void {
        var text_row = std.ArrayList(Text).init(allocator);
        defer text_row.deinit();
        for (row) |cell| {
            try text_row.append(Text.initStr(cell));
        }
        try self.contents.append(text_row);
    }

    /// Add a row from pre-styled Text objects.
    pub fn addStyledRow(self: *Table, allocator: std.mem.Allocator, row: []const Text) !void {
        var text_row = std.ArrayList(Text).init(allocator);
        defer text_row.deinit();
        for (row) |t| {
            try text_row.append(t);
        }
        try self.contents.append(text_row);
    }

    /// Serialize the table into protocol format.
    pub fn serialize(self: *const Table) []u8 {
        const columns = if (self.contents.items.len > 0 and self.contents.items[0].items.len > 0)
            self.contents.items[0].items.len
        else
            0;
        const rows = self.contents.items.len;

        var buf = std.ArrayList(u8).init(std.heap.page_allocator);
        errdefer buf.deinit();

        // Serialize each cell
        var all_cells = std.ArrayList([]const u8).init(std.heap.page_allocator);
        defer {
            for (all_cells.items) |c| std.heap.page_allocator.free(c);
            all_cells.deinit();
        }

        for (self.contents.items) |row| {
            for (row.items) |cell| {
                const serialized = cell.serialize();
                try all_cells.append(serialized);
            }
        }

        // Join cells with ';'
        var cell_str = std.ArrayList(u8).init(std.heap.page_allocator);
        defer cell_str.deinit();
        var i: usize = 0;
        while (i < all_cells.items.len) : (i += 1) {
            if (i > 0) cell_str.append(';') catch return "";
            cell_str.appendSlice(all_cells.items[i]) catch return "";
        }

        std.fmt.formatTo(buf.writer(), "{};{};{}\x1b\\", .{ columns, rows, cell_str.items }) catch return "";
        return buf.toOwnedSlice() catch "";
    }
};

/// Print a table to stdout.
pub fn printTable(table: *Table, allocator: std.mem.Allocator) void {
    const serialized = table.serialize();
    defer allocator.free(serialized);
    _ = std.posix.write(1, "\x1bPztable;" ++ serialized) catch {};
}

/// Print a table with coordinates.
pub fn printTableWithCoordinates(table: *Table, allocator: std.mem.Allocator, x: usize, y: usize, width: ?usize, height: ?usize) void {
    const w = if (width) |w| std.fmt.bufPrintAlloc(std.heap.page_allocator, "{}", .{w}) catch "" else "";
    const h = if (height) |h| std.fmt.bufPrintAlloc(std.heap.page_allocator, "{}", .{h}) catch "";
    defer {
        if (width) |_| std.heap.page_allocator.free(w);
        if (height) |_| std.heap.page_allocator.free(h);
    }
    const serialized = table.serialize();
    defer allocator.free(serialized);
    _ = std.posix.write(1, "\x1bPztable;{}/{}/{}/{};{}\x1b\\", .{ x, y, w, h, serialized }) catch {};
}

/// Serialize a table to protocol string.
pub fn serializeTable(table: *const Table) []u8 {
    const serialized = table.serialize();
    var buf = std.ArrayList(u8).init(std.heap.page_allocator);
    errdefer buf.deinit();
    buf.appendSlice("\x1bPztable;") catch return "";
    buf.appendSlice(serialized) catch return "";
    return buf.toOwnedSlice() catch "";
}

/// Serialize a table with coordinates.
pub fn serializeTableWithCoordinates(table: *const Table, x: usize, y: usize, width: ?usize, height: ?usize) []u8 {
    const w = if (width) |w| std.fmt.bufPrintAlloc(std.heap.page_allocator, "{}", .{w}) catch "" else "";
    const h = if (height) |h| std.fmt.bufPrintAlloc(std.heap.page_allocator, "{}", .{h}) catch "";
    defer {
        if (width) |_| std.heap.page_allocator.free(w);
        if (height) |_| std.heap.page_allocator.free(h);
    }
    const serialized = table.serialize();
    var buf = std.ArrayList(u8).init(std.heap.page_allocator);
    errdefer buf.deinit();
    std.fmt.formatTo(buf.writer(), "\x1bPztable;{}/{}/{}/{};{}\x1b\\", .{ x, y, w, h, serialized }) catch return "";
    return buf.toOwnedSlice() catch "";
}

test "zeg tile ui_components table basic" {
    const allocator = std.heap.page_allocator;
    var t = Table.init(allocator);
    defer t.deinit(allocator);
    try t.addRow(allocator, &[_][]const u8{ "Name", "Age" });
    try t.addRow(allocator, &[_][]const u8{ "Alice", "30" });
    const s = t.serialize();
    defer allocator.free(s);
    // Should start with "2;2;" (2 columns, 2 rows)
    try std.testing.expect(std.mem.startsWith(u8, s, "2;2;"));
}
