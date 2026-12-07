/// Plugin API file — file handling types for plugins.
///
/// Provides FileToOpen type and conversion interfaces for plugin file operations.

const std = @import("std");
const data = @import("../data.zig");
const FileMetadata = data.FileMetadata;

/// A file to open, with optional line number and working directory.
pub const FileToOpen = struct {
    path: []const u8,
    line_number: ?usize,
    cwd: ?[]const u8,

    pub fn init(path: []const u8) FileToOpen {
        return .{
            .path = path,
            .line_number = null,
            .cwd = null,
        };
    }

    pub fn withLine(self: FileToOpen, line: usize) FileToOpen {
        return .{
            .path = self.path,
            .line_number = line,
            .cwd = self.cwd,
        };
    }

    pub fn withCwd(self: FileToOpen, cwd: []const u8) FileToOpen {
        return .{
            .path = self.path,
            .line_number = self.line_number,
            .cwd = cwd,
        };
    }

    /// Check if this file exists.
    pub fn exists(self: FileToOpen, allocator: std.mem.Allocator) !bool {
        const path = try std.fs.path.resolve(allocator, &.{ self.cwd orelse "", self.path });
        defer allocator.free(path);
        return std.fs.access(path, .{});
    }

    /// Get the file metadata if it exists.
    pub fn metadata(self: FileToOpen, allocator: std.mem.Allocator) !?FileMetadata {
        const path = try std.fs.path.resolve(allocator, &.{ self.cwd orelse "", self.path });
        defer allocator.free(path);
        const stat = try std.fs.cwd().statFile(path);
        return FileMetadata{
            .is_dir = stat.isDir,
            .is_file = !stat.isDir and stat.kind == .file,
            .is_symlink = stat.kind == .symlink,
            .len = stat.size,
        };
    }
};

// ===========================================================================
// Tests
// ===========================================================================

test "zeg utils plugin_api file FileToOpen init" {
    const fto = FileToOpen.init("/tmp/test.txt");
    try std.testing.expectEqualStrings("/tmp/test.txt", fto.path);
    try std.testing.expect(fto.line_number == null);
}

test "zeg utils plugin_api file FileToOpen withLine" {
    const fto = FileToOpen.init("/tmp/test.txt").withLine(42);
    try std.testing.expectEqual(@as(?usize, 42), fto.line_number);
}
