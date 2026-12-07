/// IPC — Unix domain socket listener for client connections.
///
/// Provides a Unix domain socket server that accepts client connections
/// and handles the initial handshake protocol.

const std = @import("std");
const builtin = @import("builtin");

// ---------------------------------------------------------------------------
// libc externs (namespaced in `C` to avoid Zig name collisions)
// ---------------------------------------------------------------------------

const C = struct {
    extern "c" fn socket(domain: i32, type_: i32, protocol: i32) i32;
    extern "c" fn bind(fd: i32, addr: *const anyopaque, addrlen: u32) i32;
    extern "c" fn listen(fd: i32, backlog: i32) i32;
    extern "c" fn accept(fd: i32, addr: ?*anyopaque, addrlen: ?*u32) i32;
    extern "c" fn unlink(path: [*:0]const u8) i32;
    extern "c" fn close(fd: i32) i32;
    extern "c" fn shutdown(fd: i32, how: i32) i32;
    extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
    extern "c" fn read(fd: i32, buf: [*]u8, count: usize) isize;
    extern "c" fn mkdir(path: [*:0]const u8, mode: u16) i32;
    extern "c" fn chmod(path: [*:0]const u8, mode: u16) i32;
    extern "c" fn setsockopt(fd: i32, level: i32, optname: i32, optval: *const i32, optlen: u32) i32;
};

const SHUT_RDWR: i32 = 2;
const SOL_SOCKET: i32 = 0xffff;
const SO_NOSIGPIPE: i32 = 0x1022;

// ---------------------------------------------------------------------------
// Constants
// ---------------------------------------------------------------------------

const AF_UNIX: i32 = 1;
const SOCK_STREAM: i32 = 1;
const SOMAXCONN: i32 = 128;

// ---------------------------------------------------------------------------
// SockAddrUnix
// ---------------------------------------------------------------------------

/// Unix domain socket address (struct sockaddr_un).
pub const SockAddrUnix = extern struct {
    sun_family: u16 = @intCast(AF_UNIX),
    sun_path: [if (builtin.os.tag == .linux) 108 else 104]u8 = @splat(0),

    pub fn init(path: []const u8) SockAddrUnix {
        var addr = SockAddrUnix{};
        if (path.len < addr.sun_path.len) {
            @memcpy(addr.sun_path[0..path.len], path);
        }
        return addr;
    }
};

// ---------------------------------------------------------------------------
// IpcListener
// ---------------------------------------------------------------------------

/// A Unix domain socket listener for client connections.
pub const IpcListener = struct {
    fd: i32,
    path: []const u8,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, socket_path: []const u8) !IpcListener {
        const z_path = try allocator.dupeSentinel(u8, socket_path, 0);
        defer allocator.free(z_path);
        _ = C.unlink(z_path);

        // Create the parent directory (e.g., /tmp/zeg-<uid>/) if it doesn't
        // exist, owner-only so other users cannot list or connect to this
        // user's sessions. mkdir returns EEXIST if already there — fine (an
        // existing dir's mode is left untouched).
        if (std.mem.lastIndexOfScalar(u8, socket_path, '/')) |slash_pos| {
            const parent = socket_path[0..slash_pos];
            if (parent.len > 0) {
                const z_parent = try allocator.dupeSentinel(u8, parent, 0);
                defer allocator.free(z_parent);
                _ = C.mkdir(z_parent, 0o700);
                // Force owner-only mode. If the directory already existed and
                // is not owned by this user (e.g. pre-created by another user
                // in /tmp, or a symlink to their directory), chmod fails with
                // EPERM and we refuse to place the socket there.
                if (C.chmod(z_parent, 0o700) < 0) return error.InsecureSocketDir;
            }
        }

        const fd = C.socket(AF_UNIX, SOCK_STREAM, 0);
        if (fd < 0) return error.SocketCreateFailed;

        const addr = SockAddrUnix.init(socket_path);
        if (C.bind(fd, &addr, @sizeOf(SockAddrUnix)) < 0) {
            _ = C.close(fd);
            return error.SocketBindFailed;
        }
        // Owner-only: another system user must not be able to connect even
        // if they learn the socket path.
        _ = C.chmod(z_path, 0o600);

        if (C.listen(fd, SOMAXCONN) < 0) {
            _ = C.close(fd);
            return error.SocketListenFailed;
        }

        return IpcListener{
            .fd = fd,
            .path = try allocator.dupe(u8, socket_path),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *IpcListener) void {
        // shutdown() before close() reliably wakes up accept() in another
        // thread on all platforms (macOS close() alone is insufficient).
        _ = C.shutdown(self.fd, SHUT_RDWR);
        _ = C.close(self.fd);
        if (self.allocator.dupeSentinel(u8, self.path, 0)) |z_path| {
            _ = C.unlink(z_path);
            self.allocator.free(z_path);
        } else |_| {}
        self.allocator.free(self.path);
    }

    /// Accept a new client connection (blocks until one arrives).
    pub fn acceptConnection(self: *const IpcListener) !ClientConnection {
        const client_fd = C.accept(self.fd, null, null);
        if (client_fd < 0) return error.AcceptFailed;
        // Prevent SIGPIPE when writing to disconnected clients (macOS).
        const one: i32 = 1;
        _ = C.setsockopt(client_fd, SOL_SOCKET, SO_NOSIGPIPE, &one, @sizeOf(i32));
        return ClientConnection{ .fd = client_fd };
    }
};

// ---------------------------------------------------------------------------
// ClientConnection
// ---------------------------------------------------------------------------

/// A single client connection over a Unix domain socket.
pub const ClientConnection = struct {
    fd: i32,

    pub fn deinit(self: *ClientConnection) void {
        _ = C.close(self.fd);
    }

    /// Read raw bytes from the client.
    pub fn read(self: *const ClientConnection, buf: []u8) !usize {
        const n = C.read(self.fd, buf.ptr, buf.len);
        if (n < 0) return error.ReadFailed;
        if (n == 0) return error.ConnectionClosed;
        return @intCast(n);
    }

    /// Write raw bytes to the client.
    pub fn writeAll(self: *const ClientConnection, bytes: []const u8) !void {
        var written: usize = 0;
        while (written < bytes.len) {
            const n = C.write(self.fd, bytes.ptr + written, bytes.len - written);
            if (n < 0) return error.WriteFailed;
            written += @intCast(n);
        }
    }
};

// ===========================================================================
// Tests
// ===========================================================================

test "zeg server ipc SockAddrUnix 构造" {
    const addr = SockAddrUnix.init("/tmp/test.sock");
    try std.testing.expect(addr.sun_family == AF_UNIX);
    try std.testing.expectEqualStrings("/tmp/test.sock", addr.sun_path[0.."/tmp/test.sock".len]);
}

test "zeg server ipc SockAddrUnix 截断长路径" {
    const long: [200]u8 = @splat('a');
    const addr = SockAddrUnix.init(long);
    _ = addr;
}
