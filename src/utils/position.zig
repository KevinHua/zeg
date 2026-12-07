/// Position types — line/column coordinates.

const std = @import("std");

/// Newtype for line number (can be negative for scrollback offsets).
pub const Line = isize;

/// Newtype for column number (always non-negative).
pub const Column = usize;

/// Position in the terminal buffer, measured in rows and character cells.
pub const Position = struct {
    line: Line,
    column: Column,

    pub fn init(line: i32, column: u16) Position {
        return .{
            .line = @as(isize, @intCast(line)),
            .column = @as(usize, column),
        };
    }

    pub fn changeLine(self: *Position, line: isize) void {
        self.line = line;
    }

    pub fn changeColumn(self: *Position, column: usize) void {
        self.column = column;
    }

    pub fn relativeTo(self: Position, line: usize, column: usize) Position {
        return .{
            .line = self.line - @as(isize, @intCast(line)),
            .column = self.column -| column,
        };
    }

    pub fn getLine(self: Position) isize {
        return self.line;
    }

    pub fn getColumn(self: Position) usize {
        return self.column;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "zeg utils position Position 构造" {
    const p = Position.init(5, 10);
    try std.testing.expectEqual(@as(isize, 5), p.getLine());
    try std.testing.expectEqual(@as(usize, 10), p.getColumn());
}

test "zeg utils position Position 相对坐标" {
    const p = Position.init(10, 20);
    const rel = p.relativeTo(5, 10);
    try std.testing.expectEqual(@as(isize, 5), rel.getLine());
    try std.testing.expectEqual(@as(usize, 10), rel.getColumn());
}

test "zeg utils position Position 默认值" {
    const p = Position.init(0, 0);
    try std.testing.expectEqual(@as(isize, 0), p.getLine());
    try std.testing.expectEqual(@as(usize, 0), p.getColumn());
}
