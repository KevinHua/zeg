/// NestedList UI component — renders hierarchical lists for plugins.

const std = @import("std");
const Text = @import("text.zig").Text;

/// A single item in a nested list.
pub const NestedListItem = struct {
    indentation_level: usize = 0,
    content: Text,

    pub fn init(text: []const u8) NestedListItem {
        return .{
            .content = Text.initStr(text),
        };
    }

    pub fn deinit(self: *NestedListItem, allocator: std.mem.Allocator) void {
        self.content.deinit(allocator);
    }

    /// Set indentation level.
    pub fn indent(self: NestedListItem, level: usize) NestedListItem {
        var s = self;
        s.indentation_level = level;
        return s;
    }

    /// Mark as selected.
    pub fn selected(self: NestedListItem) NestedListItem {
        return .{
            .indentation_level = self.indentation_level,
            .content = self.content.selected(),
        };
    }

    /// Mark as opaque.
    pub fn makeOpaque(self: NestedListItem) NestedListItem {
        return .{
            .indentation_level = self.indentation_level,
            .content = self.content.makeOpaque(),
        };
    }

    /// Apply color indices to the content.
    pub fn colorIndices(self: NestedListItem, index_level: usize, indices: []const usize) NestedListItem {
        return .{
            .indentation_level = self.indentation_level,
            .content = self.content.colorIndices(index_level, indices),
        };
    }

    /// Apply color range to the content.
    pub fn colorRange(self: NestedListItem, index_level: usize, start: usize, end: usize) NestedListItem {
        return .{
            .indentation_level = self.indentation_level,
            .content = self.content.colorRange(index_level, start, end),
        };
    }

    /// Apply error color indices to the content.
    pub fn errorColorIndices(self: NestedListItem, indices: []const usize) NestedListItem {
        return .{
            .indentation_level = self.indentation_level,
            .content = self.content.errorColorIndices(indices),
        };
    }

    /// Apply error color range to the content.
    pub fn errorColorRange(self: NestedListItem, start: usize, end: usize) NestedListItem {
        return .{
            .indentation_level = self.indentation_level,
            .content = self.content.errorColorRange(start, end),
        };
    }

    /// Apply error color to a substring.
    pub fn errorColorSubstring(self: NestedListItem, substr: []const u8) NestedListItem {
        return .{
            .indentation_level = self.indentation_level,
            .content = self.content.errorColorSubstring(substr),
        };
    }

    /// Apply error color to the Nth occurrence of a substring.
    pub fn errorColorNthSubstring(self: NestedListItem, substr: []const u8, occurrence_index: usize) NestedListItem {
        return .{
            .indentation_level = self.indentation_level,
            .content = self.content.errorColorNthSubstring(substr, occurrence_index),
        };
    }

    /// Apply error color to all characters.
    pub fn errorColorAll(self: NestedListItem) NestedListItem {
        return .{
            .indentation_level = self.indentation_level,
            .content = self.content.errorColorAll(),
        };
    }

    /// Apply success color indices to the content.
    pub fn successColorIndices(self: NestedListItem, indices: []const usize) NestedListItem {
        return .{
            .indentation_level = self.indentation_level,
            .content = self.content.successColorIndices(indices),
        };
    }

    /// Apply success color range to the content.
    pub fn successColorRange(self: NestedListItem, start: usize, end: usize) NestedListItem {
        return .{
            .indentation_level = self.indentation_level,
            .content = self.content.successColorRange(start, end),
        };
    }

    /// Apply success color to a substring.
    pub fn successColorSubstring(self: NestedListItem, substr: []const u8) NestedListItem {
        return .{
            .indentation_level = self.indentation_level,
            .content = self.content.successColorSubstring(substr),
        };
    }

    /// Apply success color to the Nth occurrence of a substring.
    pub fn successColorNthSubstring(self: NestedListItem, substr: []const u8, occurrence_index: usize) NestedListItem {
        return .{
            .indentation_level = self.indentation_level,
            .content = self.content.successColorNthSubstring(substr, occurrence_index),
        };
    }

    /// Apply success color to all characters.
    pub fn successColorAll(self: NestedListItem) NestedListItem {
        return .{
            .indentation_level = self.indentation_level,
            .content = self.content.successColorAll(),
        };
    }

    /// Serialize this item. Prefixes with '|' for each indentation level.
    pub fn serialize(self: *const NestedListItem) []u8 {
        var buf = std.ArrayList(u8).init(std.heap.page_allocator);
        errdefer buf.deinit();
        var i: usize = 0;
        while (i < self.indentation_level) : (i += 1) {
            buf.append('|') catch return "";
        }
        const content_serialized = self.content.serialize();
        buf.appendSlice(content_serialized) catch return "";
        return buf.toOwnedSlice() catch "";
    }
};

/// Print a nested list to stdout.
pub fn printNestedList(allocator: std.mem.Allocator, items: []const NestedListItem) void {
    var joined = std.ArrayList(u8).init(std.heap.page_allocator);
    defer joined.deinit();
    var i: usize = 0;
    while (i < items.len) : (i += 1) {
        if (i > 0) joined.append(';') catch return;
        const s = items[i].serialize();
        defer allocator.free(s);
        joined.appendSlice(s) catch return;
    }
    _ = std.posix.write(1, "\x1bPznested_list;" ++ joined.items ++ "\x1b\\") catch {};
}

/// Print a nested list with coordinates.
pub fn printNestedListWithCoordinates(allocator: std.mem.Allocator, items: []const NestedListItem, x: usize, y: usize, width: ?usize, height: ?usize) void {
    const w = if (width) |w| std.fmt.bufPrintAlloc(std.heap.page_allocator, "{}", .{w}) catch "" else "";
    const h = if (height) |h| std.fmt.bufPrintAlloc(std.heap.page_allocator, "{}", .{h}) catch "";
    defer {
        if (width) |_| std.heap.page_allocator.free(w);
        if (height) |_| std.heap.page_allocator.free(h);
    }
    var joined = std.ArrayList(u8).init(std.heap.page_allocator);
    defer joined.deinit();
    var i: usize = 0;
    while (i < items.len) : (i += 1) {
        if (i > 0) joined.append(';') catch return;
        const s = items[i].serialize();
        defer allocator.free(s);
        joined.appendSlice(s) catch return;
    }
    _ = std.posix.write(1, "\x1bPznested_list;{}/{}/{}/{};{}\x1b\\", .{ x, y, w, h, joined.items }) catch {};
}

/// Serialize a nested list to protocol string.
pub fn serializeNestedList(allocator: std.mem.Allocator, items: []const NestedListItem) []u8 {
    var joined = std.ArrayList(u8).init(std.heap.page_allocator);
    defer joined.deinit();
    var i: usize = 0;
    while (i < items.len) : (i += 1) {
        if (i > 0) joined.append(';') catch return "";
        const s = items[i].serialize();
        defer allocator.free(s);
        joined.appendSlice(s) catch return "";
    }
    var buf = std.ArrayList(u8).init(std.heap.page_allocator);
    errdefer buf.deinit();
    std.fmt.formatTo(buf.writer(), "\x1bPznested_list;{}\x1b\\", .{ joined.items }) catch return "";
    return buf.toOwnedSlice() catch "";
}

/// Serialize a nested list with coordinates.
pub fn serializeNestedListWithCoordinates(allocator: std.mem.Allocator, items: []const NestedListItem, x: usize, y: usize, width: ?usize, height: ?usize) []u8 {
    const w = if (width) |w| std.fmt.bufPrintAlloc(std.heap.page_allocator, "{}", .{w}) catch "" else "";
    const h = if (height) |h| std.fmt.bufPrintAlloc(std.heap.page_allocator, "{}", .{h}) catch "";
    defer {
        if (width) |_| std.heap.page_allocator.free(w);
        if (height) |_| std.heap.page_allocator.free(h);
    }
    var joined = std.ArrayList(u8).init(std.heap.page_allocator);
    defer joined.deinit();
    var i: usize = 0;
    while (i < items.len) : (i += 1) {
        if (i > 0) joined.append(';') catch return "";
        const s = items[i].serialize();
        defer allocator.free(s);
        joined.appendSlice(s) catch return "";
    }
    var buf = std.ArrayList(u8).init(std.heap.page_allocator);
    errdefer buf.deinit();
    std.fmt.formatTo(buf.writer(), "\x1bPznested_list;{}/{}/{}/{};{}\x1b\\", .{ x, y, w, h, joined.items }) catch return "";
    return buf.toOwnedSlice() catch "";
}

test "zeg tile ui_components nested_list basic" {
    const allocator = std.heap.page_allocator;
    var item1 = NestedListItem.init(allocator, "Item 1");
    defer item1.deinit(allocator);
    var item2 = NestedListItem.init(allocator, "Item 2").indent(1);
    defer item2.deinit(allocator);

    const s = serializeNestedList(allocator, &[_]NestedListItem{ item1, item2 });
    defer allocator.free(s);
    // Should contain "|Item 2" (indented)
    try std.testing.expect(std.mem.indexOf(u8, s, "|Item 2") != null);
}
