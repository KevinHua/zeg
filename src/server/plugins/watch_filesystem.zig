/// Filesystem watcher — polls a directory for file changes with a 400ms debounce,
/// translates file events into Event::FileSystem* and sends them to plugins.
///
/// Uses a simple polling approach (directory scan + comparison) that works on all
/// platforms. This is less efficient than kqueue/inotify but functionally correct.

const std = @import("std");
const builtin = @import("builtin");
const thread_bus = @import("../thread_bus.zig");
const PluginInstruction = thread_bus.PluginInstruction;

/// Filesystem event types.
pub const FileSystemEvent = union(enum) {
    create: []const u8,
    read: []const u8,
    update: []const u8,
    delete: []const u8,
};

// ---------------------------------------------------------------------------
// C externs — directory listing (no Zig 0.17 std.fs.cwd)
// ---------------------------------------------------------------------------

const C = struct {
    extern "c" fn opendir(path: [*:0]const u8) ?*anyopaque;
    extern "c" fn readdir(dirp: *anyopaque) ?*const dirent;
    extern "c" fn closedir(dirp: *anyopaque) i32;
    extern "c" fn stat(path: [*:0]const u8, buf: *stat_buf) i32;
};

/// `struct dirent` layout differs between Linux glibc (d_off, no d_namlen,
/// d_name[256]) and macOS (d_seekoff, d_namlen, d_name[1024]).
const dirent = switch (builtin.os.tag) {
    .linux => extern struct {
        d_ino: u64,
        d_off: i64,
        d_reclen: u16,
        d_type: u8,
        d_name: [256]u8,
    },
    else => extern struct {
        d_ino: u64,
        d_seekoff: i64,
        d_reclen: u16,
        d_namlen: u16,
        d_type: u8,
        d_name: [1024]u8,
    },
};

const timespec = extern struct { tv_sec: i64, tv_nsec: i64 };

/// `struct stat` differs between Linux glibc (st_mtim @88) and macOS
/// (st_mtimespec @48), and both are 144 bytes. Only the mtime is needed, so
/// model it as an opaque, over-allocated buffer and read the timespec at the
/// platform-specific offset instead of hand-declaring the full layout.
const stat_buf = extern struct { buf: [256]u8 align(8) };

const stat_mtime_offset: usize = switch (builtin.os.tag) {
    .linux => 88,
    else => 48,
};

// ---------------------------------------------------------------------------
// FileEntry — tracks a file's modification time for change detection
// ---------------------------------------------------------------------------

const FileEntry = struct {
    name: []const u8,
    mtime_ns: i64,
};

// ---------------------------------------------------------------------------
// FilesystemWatcher
// ---------------------------------------------------------------------------

/// Filesystem watcher state.
pub const FilesystemWatcher = struct {
    allocator: std.mem.Allocator,
    running: bool,
    watch_path: []const u8,
    plugin_id: u32,
    /// Sender for dispatching file events to plugins.
    send_to_plugin: ?thread_bus.SenderWithContext(PluginInstruction),
    /// Previously seen files for change detection.
    prev_files: std.StringHashMap(i64),
    /// Background watch thread handle (null until start()).
    watch_thread: ?std.Thread = null,

    pub fn init(allocator: std.mem.Allocator, watch_path: []const u8, plugin_id: u32, send_to_plugin: ?thread_bus.SenderWithContext(PluginInstruction)) FilesystemWatcher {
        return .{
            .allocator = allocator,
            .running = false,
            .watch_path = allocator.dupe(u8, watch_path) catch "",
            .plugin_id = plugin_id,
            .send_to_plugin = send_to_plugin,
            .prev_files = std.StringHashMap(i64).init(allocator),
        };
    }

    pub fn deinit(self: *FilesystemWatcher) void {
        self.join();
        if (self.watch_path.len > 0) self.allocator.free(self.watch_path);
        var it = self.prev_files.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.prev_files.deinit();
    }

    /// Start watching the filesystem — spawn a background thread.
    pub fn start(self: *FilesystemWatcher) void {
        self.running = true;
        self.watch_thread = std.Thread.spawn(.{}, FilesystemWatcher.watchLoop, .{self}) catch null;
    }

    /// Stop watching and join the background thread. Blocks until the thread exits.
    pub fn join(self: *FilesystemWatcher) void {
        self.running = false;
        if (self.watch_thread) |t| {
            t.join();
            self.watch_thread = null;
        }
    }

    /// Stop watching (non-blocking, signals thread to exit on next iteration).
    pub fn stop(self: *FilesystemWatcher) void {
        self.running = false;
    }

    /// Watch loop — poll the directory every 400ms for changes.
    fn watchLoop(self: *FilesystemWatcher) void {
        const debounce_ms: u64 = 400;

        // Initial scan to populate prev_files
        _ = self.scanDirectory();

        while (self.running) {
            const Cs = struct { extern "c" fn usleep(usec: u32) i32; };
            _ = Cs.usleep(debounce_ms * 1000);
            if (!self.running) break;

            const changed = self.scanDirectory();
            if (changed) {
                if (self.send_to_plugin) |sender| {
                    // Send a generic update to the plugin to notify of filesystem changes
                    // (full file event details would need protobuf encoding)
                    _ = sender.send(.{ .update = .{
                        .plugin_id = self.plugin_id,
                        .bytes = &.{}, // Empty update signals the plugin to refresh
                    } }) catch {};
                }
            }
        }
    }

    /// Scan the watched directory and detect changes compared to prev_files.
    /// Returns true if changes were detected.
    fn scanDirectory(self: *FilesystemWatcher) bool {
        const z_path = self.allocator.dupeSentinel(u8, self.watch_path, 0) catch return false;
        defer self.allocator.free(z_path);

        const dir = C.opendir(z_path) orelse return false;
        defer _ = C.closedir(dir);

        var current_files = std.StringHashMap(i64).init(self.allocator);
        defer {
            var it = current_files.keyIterator();
            while (it.next()) |k| self.allocator.free(k.*);
            current_files.deinit();
        }

        var changed = false;

        while (true) {
            const entry = C.readdir(dir) orelse break;
            const name_ptr: [*]const u8 = @ptrCast(&entry.d_name);
            const name = std.mem.sliceTo(name_ptr, 0);
            if (name.len == 0) continue;

            // Skip . and ..
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;

            // Get modification time via stat
            const file_path = std.fs.path.joinZ(self.allocator, &.{ self.watch_path, name }) catch continue;
            defer self.allocator.free(file_path);

            var st: stat_buf = undefined;
            if (C.stat(file_path, &st) != 0) continue;

            const mtime: *const timespec = @ptrCast(&st.buf[stat_mtime_offset]);
            const mtime_ns = mtime.tv_sec * 1_000_000_000 + mtime.tv_nsec;
            const name_owned = self.allocator.dupe(u8, name) catch continue;

            // Check if this file is new or modified
            if (self.prev_files.get(name)) |old_mtime| {
                if (old_mtime != mtime_ns) {
                    changed = true;
                }
            } else {
                changed = true; // New file
            }

            current_files.put(name_owned, mtime_ns) catch {
                self.allocator.free(name_owned);
                continue;
            };
        }

        // Check for deleted files
        var it = self.prev_files.keyIterator();
        while (it.next()) |k| {
            if (!current_files.contains(k.*)) {
                changed = true;
                break;
            }
        }

        // Update prev_files for next cycle
        if (changed) {
            var old_it = self.prev_files.keyIterator();
            while (old_it.next()) |k| self.allocator.free(k.*);
            self.prev_files.clearAndFree();

            var new_it = current_files.iterator();
            while (new_it.next()) |entry| {
                const name_copy = self.allocator.dupe(u8, entry.key_ptr.*) catch continue;
                self.prev_files.put(name_copy, entry.value_ptr.*) catch {
                    self.allocator.free(name_copy);
                };
            }
        }

        return changed;
    }
};

test "zeg server plugins watch filesystem init" {
    const allocator = std.testing.allocator;
    var fw = FilesystemWatcher.init(allocator, "/tmp", 1, null);
    defer fw.deinit();

    try std.testing.expect(!fw.running);
}
