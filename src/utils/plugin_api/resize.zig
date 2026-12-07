/// Plugin API resize — resize types for plugins.
///
/// Provides Resize, ResizeStrategy, and MoveDirection types for plugin resize operations.

const std = @import("std");
const data = @import("../data.zig");
const Resize = data.Resize;
const ResizeStrategy = data.ResizeStrategy;
const Direction = data.Direction;

/// Direction for moving pane borders.
pub const MoveDirection = enum {
    left,
    right,
    up,
    down,

    pub fn toDirection(self: MoveDirection) Direction {
        return switch (self) {
            .left => .left,
            .right => .right,
            .up => .up,
            .down => .down,
        };
    }

    pub fn fromDirection(dir: Direction) MoveDirection {
        return switch (dir) {
            .left => .left,
            .right => .right,
            .up => .up,
            .down => .down,
        };
    }

    /// Invert the direction.
    pub fn invert(self: MoveDirection) MoveDirection {
        return switch (self) {
            .left => .right,
            .right => .left,
            .up => .down,
            .down => .up,
        };
    }
};

/// Resize action for plugins.
pub const ResizeAction = enum {
    increase,
    decrease,

    pub fn invert(self: ResizeAction) ResizeAction {
        return switch (self) {
            .increase => .decrease,
            .decrease => .increase,
        };
    }
};

/// Resize direction for plugins.
pub const ResizeDirection = enum {
    left,
    right,
    up,
    down,

    pub fn toDirection(self: ResizeDirection) Direction {
        return switch (self) {
            .left => .left,
            .right => .right,
            .up => .up,
            .down => .down,
        };
    }

    pub fn fromDirection(dir: Direction) ResizeDirection {
        return switch (dir) {
            .left => .left,
            .right => .right,
            .up => .up,
            .down => .down,
            .stacked => .up, // fallback
        };
    }

    /// Check if this direction is horizontal.
    pub fn isHorizontal(self: ResizeDirection) bool {
        return self == .left or self == .right;
    }

    /// Check if this direction is vertical.
    pub fn isVertical(self: ResizeDirection) bool {
        return self == .up or self == .down;
    }

    /// Invert the direction.
    pub fn invert(self: ResizeDirection) ResizeDirection {
        return switch (self) {
            .left => .right,
            .right => .left,
            .up => .down,
            .down => .up,
        };
    }
};

/// A resize request from a plugin.
pub const ResizeRequest = struct {
    action: ResizeAction,
    direction: ?ResizeDirection,

    pub fn init(action: ResizeAction) ResizeRequest {
        return .{
            .action = action,
            .direction = null,
        };
    }

    pub fn withDirection(self: ResizeRequest, dir: ResizeDirection) ResizeRequest {
        return .{
            .action = self.action,
            .direction = dir,
        };
    }

    /// Convert to a ResizeStrategy.
    pub fn toResizeStrategy(self: ResizeRequest) ResizeStrategy {
        const direction = if (self.direction) |d| d.toDirection() else null;
        return ResizeStrategy.init(
            switch (self.action) {
                .increase => .increase,
                .decrease => .decrease,
            },
            direction,
        );
    }

    /// Convert from a ResizeStrategy.
    pub fn fromResizeStrategy(strategy: ResizeStrategy) ResizeRequest {
        const direction = if (strategy.direction) |d| ResizeDirection.fromDirection(d) else null;
        return .{
            .action = switch (strategy.resize) {
                .increase => .increase,
                .decrease => .decrease,
            },
            .direction = direction,
        };
    }

    /// Check if this request increases size.
    pub fn isIncrease(self: ResizeRequest) bool {
        return self.action == .increase;
    }

    /// Check if this request decreases size.
    pub fn isDecrease(self: ResizeRequest) bool {
        return self.action == .decrease;
    }

    /// Check if this request has a specific direction.
    pub fn hasDirection(self: ResizeRequest) bool {
        return self.direction != null;
    }

    /// Get the direction as a MoveDirection.
    pub fn toMoveDirection(self: ResizeRequest) ?MoveDirection {
        if (self.direction) |d| return d.toDirection();
        return null;
    }
};

// ===========================================================================
// Tests
// ===========================================================================

test "zeg utils plugin_api resize MoveDirection invert" {
    try std.testing.expect(MoveDirection.left.invert() == .right);
    try std.testing.expect(MoveDirection.up.invert() == .down);
}

test "zeg utils plugin_api resize ResizeRequest toResizeStrategy" {
    const req = ResizeRequest.init(.increase).withDirection(.right);
    const strategy = req.toResizeStrategy();
    try std.testing.expect(strategy.resize == .increase);
    try std.testing.expectEqual(@as(?Direction, .right), strategy.direction);
}

test "zeg utils plugin_api resize ResizeRequest fromResizeStrategy" {
    const strategy = ResizeStrategy.init(.decrease, .left);
    const req = ResizeRequest.fromResizeStrategy(strategy);
    try std.testing.expect(req.action == .decrease);
    try std.testing.expect(req.direction != null);
}
