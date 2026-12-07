/// Pane sizing types — constraints, dimensions, and geometry.

const std = @import("std");
const common = @import("ipc/common_types.zig");

pub const FloatingPaneCoordinates = common.FloatingPaneCoordinates;
pub const PercentOrFixed = common.PercentOrFixed;
pub const SplitDirection = common.SplitDirection;
pub const SplitSize = common.SplitSize;

// ---------------------------------------------------------------------------
// Constraint
// ---------------------------------------------------------------------------

pub const Constraint = union(enum) {
    fixed: usize,
    percent: f64,
};

// ---------------------------------------------------------------------------
// Dimension
// ---------------------------------------------------------------------------

pub const Dimension = struct {
    constraint: Constraint,
    inner: usize,

    pub fn fixed(size: usize) Dimension {
        return .{
            .constraint = .{ .fixed = size },
            .inner = size,
        };
    }

    pub fn percent(pct: f64) Dimension {
        return .{
            .constraint = .{ .percent = pct },
            .inner = 1,
        };
    }

    pub fn asUsize(self: Dimension) usize {
        return self.inner;
    }

    pub fn asPercent(self: Dimension) ?f64 {
        return switch (self.constraint) {
            .percent => |p| p,
            else => null,
        };
    }

    pub fn setPercent(self: *Dimension, pct: f64) void {
        self.constraint = .{ .percent = pct };
    }

    pub fn setInner(self: *Dimension, inner: usize) void {
        self.inner = inner;
    }

    /// Adjust inner value based on constraint and full available size.
    /// Returns the leftover from rounding (f64).
    pub fn adjustInner(self: *Dimension, full_size: usize) f64 {
        return switch (self.constraint) {
            .percent => |pct_val| {
                const new_inner = (pct_val / 100.0) * @as(f64, @floatFromInt(full_size));
                const rounded = @floor(new_inner);
                const leftover = rounded - new_inner;
                self.inner = @as(usize, @intFromFloat(rounded));
                leftover;
            },
            .fixed => |fixed_size| {
                self.inner = fixed_size;
                0.0;
            },
        };
    }

    pub fn increaseInner(self: *Dimension, by: usize) void {
        self.inner += by;
    }

    pub fn decreaseInner(self: *Dimension, by: usize) void {
        self.inner -|= by;
    }

    pub fn isFixed(self: Dimension) bool {
        return switch (self.constraint) {
            .fixed => true,
            else => false,
        };
    }

    pub fn isPercent(self: Dimension) bool {
        return switch (self.constraint) {
            .percent => true,
            else => false,
        };
    }

    pub fn fromSplitSize(split_size: SplitSize, full_size: usize) Dimension {
        return switch (split_size) {
            .fixed => |fixed_val| Dimension{
                .constraint = .{ .fixed = fixed_val },
                .inner = fixed_val,
            },
            .percent => |pct_val| Dimension{
                .constraint = .{ .percent = @floatFromInt(pct_val) },
                .inner = @intFromFloat(@floor(@as(f64, @floatFromInt(percent)) / 100.0 * @as(f64, @floatFromInt(full_size)))),
            },
        };
    }

    pub fn fromPercentOrFixed(size: PercentOrFixed, full_size: usize) Dimension {
        return switch (size) {
            .fixed => |fixed_val| Dimension{
                .constraint = .{ .fixed = fixed_val },
                .inner = fixed_val,
            },
            .percent => |pct_val| Dimension{
                .constraint = .{ .percent = @floatFromInt(pct_val) },
                .inner = @intFromFloat(@floor(@as(f64, @floatFromInt(percent)) / 100.0 * @as(f64, @floatFromInt(full_size)))),
            },
        };
    }

    pub fn splitOut(self: *Dimension, by: f64) Dimension {
        return switch (self.constraint) {
            .percent => |pct_val| {
                const split_out_value = pct_val / by;
                const split_out_inner_value = @as(f64, @floatFromInt(self.inner)) / by;
                self.constraint = .{ .percent = pct_val - split_out_value };
                self.inner -|= @as(usize, @intFromFloat(split_out_inner_value));
                var split_out = Dimension.percent(split_out_value);
                split_out.inner = @as(usize, @intFromFloat(split_out_inner_value));
                split_out;
            },
            .fixed => |fixed_val| {
                const split_out_value = @as(f64, @floatFromInt(fixed_val)) / by;
                self.constraint = .{ .fixed = fixed_val - @as(usize, @intFromFloat(split_out_value)) };
                Dimension.fixed(@as(usize, @intFromFloat(split_out_value)));
            },
        };
    }

    pub fn reduceBy(self: *Dimension, by: f64, by_inner: usize) void {
        switch (self.constraint) {
            .percent => |pct_val| {
                self.constraint = .{ .percent = pct_val - by };
                self.inner -|= by_inner;
            },
            .fixed => {},
        }
    }
};

// ---------------------------------------------------------------------------
// PaneGeom
// ---------------------------------------------------------------------------

pub const PaneGeom = struct {
    x: usize = 0,
    y: usize = 0,
    rows: Dimension = Dimension.percent(100.0),
    cols: Dimension = Dimension.percent(100.0),
    stacked: ?usize = null,
    is_pinned: bool = false,
    logical_position: ?usize = null,

    pub fn contains(self: PaneGeom, point: anytype) bool {
        const col = @as(usize, @intCast(point.column));
        const row = @as(usize, @intCast(point.line));
        return self.x <= col and
            col < self.x + self.cols.asUsize() and
            self.y <= row and
            row < self.y + self.rows.asUsize();
    }

    pub fn isAtLeastMinimumSize(self: PaneGeom) bool {
        return self.rows.asUsize() > 0 and self.cols.asUsize() > 0;
    }

    pub fn isFlexibleInDirection(self: PaneGeom, split_direction: SplitDirection) bool {
        return switch (split_direction) {
            .vertical => self.cols.isPercent(),
            .horizontal => self.rows.isPercent(),
        };
    }

    pub fn isStacked(self: PaneGeom) bool {
        return self.stacked != null;
    }

    pub fn applyFloatingPanePosition(
        self: *PaneGeom,
        x: ?PercentOrFixed,
        y: ?PercentOrFixed,
        width: ?PercentOrFixed,
        height: ?PercentOrFixed,
        viewport_cols: usize,
        viewport_rows: usize,
    ) void {
        if (width) |w| {
            self.cols = Dimension.fixed(w.toFixed(viewport_cols));
        }
        if (height) |h| {
            self.rows = Dimension.fixed(h.toFixed(viewport_rows));
        }
        self.x = if (x) |pos_x|
            pos_x.toFixed(viewport_cols)
        else if (width != null)
            (viewport_cols -| self.cols.asUsize()) / 2
        else
            self.x;
        self.y = if (y) |pos_y|
            pos_y.toFixed(viewport_rows)
        else if (height != null)
            (viewport_rows -| self.rows.asUsize()) / 2
        else
            self.y;
    }
};

// ---------------------------------------------------------------------------
// Viewport
// ---------------------------------------------------------------------------

pub const Viewport = struct {
    x: usize = 0,
    y: usize = 0,
    rows: usize = 0,
    cols: usize = 0,

    pub fn hasPositiveSize(self: Viewport) bool {
        return self.rows > 0 and self.cols > 0;
    }
};

// ---------------------------------------------------------------------------
// Offset
// ---------------------------------------------------------------------------

pub const Offset = struct {
    top: usize = 0,
    bottom: usize = 0,
    right: usize = 0,
    left: usize = 0,

    pub fn frame(size: usize) Offset {
        return .{
            .top = size,
            .bottom = size,
            .right = size,
            .left = size,
        };
    }

    pub fn shiftRightAndTop(right: usize, top: usize) Offset {
        return .{ .right = right, .top = top };
    }

    pub fn shiftRight(right: usize) Offset {
        return .{ .right = right };
    }

    pub fn shiftRightTopAndBottom(right: usize, top: usize, bottom: usize) Offset {
        return .{ .right = right, .top = top, .bottom = bottom };
    }

    pub fn shift(bottom: usize, right: usize) Offset {
        return .{ .bottom = bottom, .right = right };
    }
};

// ---------------------------------------------------------------------------
// Size
// ---------------------------------------------------------------------------

pub const Size = struct {
    rows: usize = 0,
    cols: usize = 0,
};

// ---------------------------------------------------------------------------
// Conversions
// ---------------------------------------------------------------------------

pub fn paneGeomToViewport(pane: PaneGeom) Viewport {
    return .{
        .x = pane.x,
        .y = pane.y,
        .rows = pane.rows.asUsize(),
        .cols = pane.cols.asUsize(),
    };
}

pub fn sizeToViewport(size: Size) Viewport {
    return .{
        .rows = size.rows,
        .cols = size.cols,
    };
}

pub fn paneGeomToSize(pane_geom: PaneGeom) Size {
    return .{
        .rows = pane_geom.rows.asUsize(),
        .cols = pane_geom.cols.asUsize(),
    };
}

pub fn sizeToPaneGeom(size: Size) PaneGeom {
    var rows = Dimension.percent(100.0);
    var cols = Dimension.percent(100.0);
    rows.setInner(size.rows);
    cols.setInner(size.cols);
    return .{
        .rows = rows,
        .cols = cols,
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "zeg utils pane_size Dimension 固定尺寸构造" {
    const d = Dimension.fixed(80);
    try std.testing.expectEqual(@as(usize, 80), d.asUsize());
    try std.testing.expect(d.isFixed());
    try std.testing.expect(!d.isPercent());
}

test "zeg utils pane_size Dimension 百分比构造" {
    const d = Dimension.percent(50.0);
    try std.testing.expectEqual(@as(usize, 1), d.asUsize());
    try std.testing.expect(d.isPercent());
    const pct = d.asPercent();
    try std.testing.expect(pct != null);
    if (pct) |p| try std.testing.expectEqual(@as(f64, 50.0), p);
}

test "zeg utils pane_size PaneGeom 包含检查" {
    const p = PaneGeom{
        .x = 5,
        .y = 5,
        .rows = Dimension.fixed(10),
        .cols = Dimension.fixed(20),
    };
    // Using position module's Position type for testing containment
    const pos = @import("position.zig").Position.init(7, 10);
    try std.testing.expect(p.contains(pos));
    const pos_out = @import("position.zig").Position.init(20, 30);
    try std.testing.expect(!p.contains(pos_out));
}

test "zeg utils pane_size Viewport 正尺寸" {
    const v = Viewport{ .rows = 24, .cols = 80 };
    try std.testing.expect(v.hasPositiveSize());
    const v_empty = Viewport{};
    try std.testing.expect(!v_empty.hasPositiveSize());
}

test "zeg utils pane_size Offset shiftRight" {
    const o = Offset.shiftRight(5);
    try std.testing.expectEqual(@as(usize, 5), o.right);
    try std.testing.expectEqual(@as(usize, 0), o.top);
}
