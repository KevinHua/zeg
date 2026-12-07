/// Sixel — image rendering support via the Sixel protocol.
///
/// Handles parsing Sixel escape sequences and rendering images in the terminal.
/// Uses external crates: sixel_image, sixel_tokenizer.

const std = @import("std");
const pane_size = @import("utils").pane_size;
const SizeInPixels = pane_size.SizeInPixels;

/// A rectangular region in pixel coordinates.
pub const PixelRect = struct {
    x: usize,
    y: isize, // can be negative when image top scrolls past edge
    width: usize,
    height: usize,

    pub fn init(x: usize, y: usize, width: usize, height: usize) PixelRect {
        return .{
            .x = x,
            .y = @as(isize, @intCast(y)),
            .width = width,
            .height = height,
        };
    }

    /// Check if two rects intersect; returns the intersection relative to self.
    pub fn intersectingRect(self: *const PixelRect, other: *const PixelRect) ?PixelRect {
        const self_top = self.y;
        const self_bottom = self.y + @as(isize, @intCast(self.height));
        const self_left = self.x;
        const self_right = @as(isize, @intCast(self.x + self.width));

        const other_top = other.y;
        const other_bottom = other.y + @as(isize, @intCast(other.height));
        const other_left = @as(isize, @intCast(other.x));
        const other_right = @as(isize, @intCast(other.x + other.width));

        const abs_x = @max(self_left, other_left);
        const abs_y = @max(self_top, other_top);
        const abs_right = @min(self_right, other_right);
        const abs_bottom = @min(self_bottom, other_bottom);

        const w = @as(usize, @intCast(@max(@as(isize, 0), @as(isize, @intCast(abs_right)) - @as(isize, @intCast(abs_x)))));
        const h = @as(usize, @intCast(@max(@as(isize, 0), @as(isize, @intCast(abs_bottom)) - @as(isize, @intCast(abs_y)))));
        const rel_x = @as(usize, @intCast(abs_x - self_left));
        const rel_y = @as(isize, abs_y - self.y);

        if (w > 0 and h > 0) {
            return PixelRect{ .x = rel_x, .y = rel_y, .width = w, .height = h };
        }
        return null;
    }
};

/// Store for Sixel images.
pub const SixelImageStore = struct {
    allocator: std.mem.Allocator,
    images: std.AutoHashMap(usize, []u8), // id -> image data

    pub fn init(allocator: std.mem.Allocator) SixelImageStore {
        return .{
            .allocator = allocator,
            .images = std.AutoHashMap(usize, []u8).init(allocator),
        };
    }

    pub fn deinit(self: *SixelImageStore) void {
        var iter = self.images.valueIterator();
        while (iter.next()) |data| {
            self.allocator.free(data.*);
        }
        self.images.deinit();
    }

    pub fn put(self: *SixelImageStore, id: usize, data: []u8) !void {
        try self.images.put(id, data);
    }

    pub fn get(self: *const SixelImageStore, id: usize) ?[]u8 {
        return self.images.get(id);
    }

    pub fn remove(self: *SixelImageStore, id: usize) ?[]u8 {
        if (self.images.fetchRemove(id)) |entry| {
            return entry.value;
        }
        return null;
    }
};

/// Grid for managing Sixel images within a terminal pane.
pub const SixelGrid = struct {
    sixel_image_locations: std.AutoHashMap(usize, PixelRect),
    previous_cell_size: ?SizeInPixels,
    character_cell_size: *std.RefCell(?SizeInPixels),
    currently_parsing: ?*anyopaque, // SixelDeserializer (external)
    image_ids_to_reap: std.ArrayList(usize),
    sixel_parser: ?*anyopaque, // Parser (external)
    sixel_image_store: *std.RefCell(SixelImageStore),

    pub fn init(
        allocator: std.mem.Allocator,
        character_cell_size: *std.RefCell(?SizeInPixels),
        sixel_image_store: *std.RefCell(SixelImageStore),
    ) SixelGrid {
        return .{
            .sixel_image_locations = std.AutoHashMap(usize, PixelRect).init(allocator),
            .previous_cell_size = null, // Will be set from character_cell_size
            .character_cell_size = character_cell_size,
            .currently_parsing = null,
            .image_ids_to_reap = std.ArrayList(usize).init(allocator),
            .sixel_parser = null, // Will be initialized when first byte is received
            .sixel_image_store = sixel_image_store,
        };
    }

    pub fn deinit(self: *SixelGrid) void {
        self.sixel_image_locations.deinit();
        self.image_ids_to_reap.deinit();
    }

    /// Handle a single byte of Sixel data.
    pub fn handleByte(self: *SixelGrid, byte: u8) void {
        // In the full implementation, this would delegate to the sixel_tokenizer::Parser.
        _ = self;
        _ = byte;
    }

    /// Handle a Sixel event from the parser.
    pub fn handleEvent(self: *SixelGrid, sixel_event: anytype) void {
        // In the full implementation, this would delegate to the SixelDeserializer.
        _ = self;
        _ = sixel_event;
    }

    /// Get the image location for a given image ID.
    pub fn getImageLocation(self: *const SixelGrid, id: usize) ?PixelRect {
        return self.sixel_image_locations.get(id).*;
    }

    /// Add an image to the store.
    pub fn addImage(self: *SixelGrid, id: usize, rect: PixelRect, data: []u8) !void {
        try self.sixel_image_locations.put(id, rect);
        try self.sixel_image_store.*.put(id, data);
    }

    /// Reap (remove) old images that are no longer visible.
    pub fn reapImages(self: *SixelGrid) void {
        for (self.image_ids_to_reap.items) |id| {
            self.sixel_image_store.*.remove(id);
            self.sixel_image_locations.remove(id);
        }
        self.image_ids_to_reap.clearAndFree();
    }
};

// ===========================================================================
// Tests
// ===========================================================================

test "zeg server panes sixel PixelRect intersecting" {
    const r1 = PixelRect.init(0, 0, 100, 100);
    const r2 = PixelRect.init(50, 50, 100, 100);
    const intersect = r1.intersectingRect(&r2) orelse unreachable;
    try std.testing.expectEqual(@as(usize, 50), intersect.x);
    try std.testing.expectEqual(@as(isize, 50), intersect.y);
}

test "zeg server panes sixel PixelRect no intersection" {
    const r1 = PixelRect.init(0, 0, 50, 50);
    const r2 = PixelRect.init(100, 100, 50, 50);
    try std.testing.expect(r1.intersectingRect(&r2) == null);
}
