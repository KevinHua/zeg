/// Link handler — manages OSC8 hyperlinks in terminal output.
///
/// Handles OSC 8 escape sequences for hyperlinks, storing link metadata
/// and generating the appropriate escape sequences for output.

const std = @import("std");

/// A hyperlink with optional ID and URI.
pub const Link = struct {
    id: ?[]const u8,
    uri: []const u8,

    pub fn deinit(self: *Link, allocator: std.mem.Allocator) void {
        if (self.id) |id| allocator.free(id);
    }
};

/// Anchor for a hyperlink start/end.
pub const LinkAnchor = union(enum) {
    start: u16,
    end,
};

/// Handler for OSC8 hyperlinks.
pub const LinkHandler = struct {
    links: std.AutoHashMap(u16, Link),
    link_index: u16,

    pub fn init(allocator: std.mem.Allocator) LinkHandler {
        return .{
            .links = std.AutoHashMap(u16, Link).init(allocator),
            .link_index = 0,
        };
    }

    pub fn deinit(self: *LinkHandler) void {
        var iter = self.links.valueIterator();
        while (iter.next()) |link| {
            link.deinit(self.links.allocator);
        }
        self.links.deinit();
    }

    /// Dispatch an OSC 8 sequence. Returns a LinkAnchor for the start/end of the link.
    pub fn dispatchOsc8(self: *LinkHandler, params: []const []const u8) ?LinkAnchor {
        if (params.len < 3) return null;

        const link_params = params[1];
        const uri_bytes = params[2];

        if (uri_bytes.len == 0) {
            // Empty URI means link end
            return LinkAnchor{ .end = {} };
        }

        const uri = std.unicode.Utf8View.init(uri_bytes) catch return null;
        var uri_iter = uri.iterator();
        var uri_str: std.ArrayList(u8) = .empty;
        errdefer uri_str.deinit(self.links.allocator);

        while (uri_iter.nextCodepoint()) |cp| {
            uri_str.append(@as(u8, @intCast(cp))) catch return null;
        }

        // Extract optional id from link_params (format: "id=xxx")
        var id: ?[]const u8 = null;
        {
            const parts = std.mem.splitScalar(u8, link_params, ':');
            var part = parts.next();
            while (part != null) {
                if (std.mem.startsWith(u8, part.?, "id=")) {
                    const id_str = uri_str.allocator.dupe(u8, part.?[3..]) catch return null;
                    id = id_str;
                }
                part = parts.next();
            }
        }

        const anchor = LinkAnchor{ .start = self.link_index };
        const link = Link{ .id = id, .uri = uri_str.items };
        self.links.put(self.link_index, link) catch {
            if (id) |i| self.links.allocator.free(i);
            uri_str.deinit(self.links.allocator);
            return null;
        };
        self.link_index += 1;

        return anchor;
    }

    /// Create a new link from a URL string.
    pub fn newLinkFromUrl(self: *LinkHandler, url: []const u8) LinkAnchor {
        const anchor = LinkAnchor{ .start = self.link_index };
        const id_str = std.fmt.allocPrint(self.links.allocator, "{d}", .{self.link_index}) catch return anchor;
        const link = Link{ .id = id_str, .uri = url };
        self.links.put(self.link_index, link) catch {
            self.links.allocator.free(id_str);
            return anchor;
        };
        self.link_index += 1;
        return anchor;
    }

    /// Output the OSC 8 escape sequence for a given link anchor.
    pub fn outputOsc8(self: *const LinkHandler, link_anchor: ?LinkAnchor) ?[]u8 {
        if (link_anchor == null) return null;

        const anchor = link_anchor.?;
        switch (anchor) {
            .start => |index| {
                const link = self.links.get(index);
                if (link == null) return null;

                const l = link.?;
                var buf: std.ArrayList(u8) = .empty;
                errdefer buf.deinit(self.links.allocator);

                const id_part = if (l.id) |id| std.fmt.allocPrint(self.links.allocator, "id={s}", .{id}) catch "" else "";
                const terminator = "\x1b\\";

                buf.appendSlice(self.links.allocator, "\x1b]8;") catch return null;
                buf.appendSlice(self.links.allocator, id_part) catch return null;
                buf.appendSlice(self.links.allocator, ";") catch return null;
                buf.appendSlice(self.links.allocator, l.uri) catch return null;
                buf.appendSlice(self.links.allocator, terminator) catch return null;

                return buf.toOwnedSlice(self.links.allocator) catch null;
            },
            .end => {
                const terminator = "\x1b\\";
                return std.fmt.allocPrint(self.links.allocator, "\x1b]8;;{s}", .{terminator}) catch null;
            },
        }
    }

    /// Get all links (for testing).
    pub fn getLinks(self: *const LinkHandler) std.AutoHashMap(u16, Link) {
        return self.links;
    }
};

// ===========================================================================
// Tests
// ===========================================================================

test "zeg server panes link_handler newLinkFromUrl" {
    const allocator = std.testing.allocator;
    var handler = LinkHandler.init(allocator);
    defer handler.deinit();

    const anchor = handler.newLinkFromUrl("https://example.com");
    try std.testing.expectEqual(LinkAnchor{ .start = 0 }, anchor);
    try std.testing.expect(handler.links.count() == 1);
}

test "zeg server panes link_handler outputOsc8 end" {
    const allocator = std.testing.allocator;
    var handler = LinkHandler.init(allocator);
    defer handler.deinit();

    const output = handler.outputOsc8(LinkAnchor{ .end = {} }) orelse unreachable;
    defer allocator.free(output);
    try std.testing.expect(std.mem.startsWith(u8, output, "\x1b]8;;"));
}
