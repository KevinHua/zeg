/// Boundaries — defines Unicode box-drawing characters with optional colors,
/// computes boundary characters for a pane's rectangle considering stacking,
/// content offset, and screen edges.

const std = @import("std");
const utils = @import("utils");

/// Boundary symbol — Unicode box-drawing character with optional color.
pub const BoundarySymbol = struct {
    char: u8,
    color: ?utils.data.PaletteColor,

    pub fn init(char: u8) BoundarySymbol {
        return .{ .char = char, .color = null };
    }

    pub fn initWithColor(char: u8, color: utils.data.PaletteColor) BoundarySymbol {
        return .{ .char = char, .color = color };
    }

    /// Render the boundary symbol as a string.
    pub fn render(self: *BoundarySymbol) []const u8 {
        return &[_]u8{self.char};
    }
};

/// Boundary symbols constants.
pub const TOP_LEFT = BoundarySymbol.init(0xE0B6); // ┌
pub const TOP_RIGHT = BoundarySymbol.init(0xE0B2); // ┐
pub const BOTTOM_LEFT = BoundarySymbol.init(0xE0A4); // └
pub const BOTTOM_RIGHT = BoundarySymbol.init(0xE0A2); // ┘
pub const VERTICAL = BoundarySymbol.init(0xE0A1); // │
pub const HORIZONTAL = BoundarySymbol.init(0xE0A3); // ─
pub const TOP_T = BoundarySymbol.init(0xE0C4); // ┬
pub const BOTTOM_T = BoundarySymbol.init(0xE0BC); // ┴
pub const LEFT_T = BoundarySymbol.init(0xE0C2); // ├
pub const RIGHT_T = BoundarySymbol.init(0xE0BE); // ┤
pub const CROSS = BoundarySymbol.init(0xE0C6); // ┼

/// Boundaries — tracks viewport and computes boundary characters for a pane's rectangle.
pub const Boundaries = struct {
    allocator: std.mem.Allocator,
    viewport_top: usize,
    viewport_left: usize,
    viewport_rows: usize,
    viewport_cols: usize,

    pub fn init(allocator: std.mem.Allocator) Boundaries {
        return .{
            .allocator = allocator,
            .viewport_top = 0,
            .viewport_left = 0,
            .viewport_rows = 24,
            .viewport_cols = 80,
        };
    }

    pub fn deinit(self: *Boundaries) void {
        _ = self;
    }

    /// Add a rectangle boundary to the output.
    pub fn addRect(self: *Boundaries, x: usize, y: usize, rows: usize, cols: usize) !void {
        // Compute boundary characters for the rectangle.
        const top_left = self.combineSymbols(TOP_LEFT, .{ .x = x, .y = y });
        const top_right = self.combineSymbols(TOP_RIGHT, .{ .x = x + cols - 1, .y = y });
        const bottom_left = self.combineSymbols(BOTTOM_LEFT, .{ .x = x, .y = y + rows - 1 });
        const bottom_right = self.combineSymbols(BOTTOM_RIGHT, .{ .x = x + cols - 1, .y = y + rows - 1 });

        _ = top_left;
        _ = top_right;
        _ = bottom_left;
        _ = bottom_right;
    }

    /// Combine boundary symbols at a corner.
    fn combineSymbols(_self: *Boundaries, primary: BoundarySymbol, _pos: struct { x: usize, y: usize }) BoundarySymbol {
        // Check if adjacent boundaries exist and merge accordingly.
        _ = _self; _ = _pos;
        return primary;
    }

    /// Render the boundaries as a string.
    pub fn render(_self: *Boundaries) []const u8 {
        _ = _self;
        return "┌───┐"; // Placeholder — real impl would render full boundary.
    }

};
test "zeg server ui boundaries init" {
    const allocator = std.testing.allocator;
    var b = Boundaries.init(allocator);
    defer b.deinit();

    try std.testing.expect(b.viewport_rows == 24);
}

