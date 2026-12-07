/// Component coordinates — positioning and overflow detection for UI components.

const std = @import("std");

/// Component coordinates — position, width, and height of a UI component.
pub const Coordinates = struct {
    x: usize,
    y: usize,
    width: ?usize = null,
    height: ?usize = null,

    pub fn init(x: usize, y: usize) Coordinates {
        return .{ .x = x, .y = y };
    }

    pub fn withWidth(self: Coordinates, width: usize) Coordinates {
        return .{ .x = self.x, .y = self.y, .width = width, .height = self.height };
    }

    pub fn withHeight(self: Coordinates, height: usize) Coordinates {
        return .{ .x = self.x, .y = self.y, .width = self.width, .height = height };
    }

    /// Write the ANSI cursor-position sequence for these coordinates into
    /// `buf` and return the written slice (caller-owned, allocation-free).
    pub fn writeTo(self: Coordinates, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "\x1b[{d};{d}H", .{ self.y + 1, self.x + 1 }) catch "";
    }

    /// Same as `writeTo`, shifted down by `y_offset` rows.
    pub fn writeWithYOffset(self: Coordinates, y_offset: usize, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "\x1b[{d};{d}H", .{ self.y + y_offset + 1, self.x + 1 }) catch "";
    }
};

/// Check if a character at the current width exceeds the component bounds.
pub fn isTooWide(character_width: usize, current_width: usize, component_coordinates: ?Coordinates) bool {
    if (component_coordinates) |coords| {
        if (coords.width) |max_width| {
            if (current_width + character_width > max_width) return true;
        }
    }
    return false;
}

/// Check if the current height exceeds the component bounds.
pub fn isTooHigh(current_height: usize, component_coordinates: ?Coordinates) bool {
    if (component_coordinates) |coords| {
        if (coords.height) |max_height| {
            if (current_height > max_height) return true;
        }
    }
    return false;
}
