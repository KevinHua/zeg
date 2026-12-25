/// Platform C externs, terminal layout and socket constants shared by the CLI.
const std = @import("std");
const builtin = @import("builtin");

pub const Termios = switch (builtin.os.tag) {
    .linux => extern struct {
        c_iflag: u32,
        c_oflag: u32,
        c_cflag: u32,
        c_lflag: u32,
        c_line: u8,
        c_cc: [32]u8,
        c_ispeed: u32,
        c_ospeed: u32,
    },
    else => extern struct {
        c_iflag: u64,
        c_oflag: u64,
        c_cflag: u64,
        c_lflag: u64,
        c_cc: [20]u8,
        c_ispeed: u64,
        c_ospeed: u64,
    },
};

/// lflag bits cleared for the picker TUI (ECHO|ICANON|ISIG|IEXTEN).
pub const PICKER_LFLAG_MASK: u64 = switch (builtin.os.tag) {
    .linux => 8 | 2 | 1 | 0x8000,
    else => 8 | 0x100 | 0x80 | 0x400,
};
/// iflag bits cleared for the picker TUI (ICRNL|IXON).
pub const PICKER_IFLAG_MASK: u64 = switch (builtin.os.tag) {
    .linux => 0x100 | 0x400,
    else => 0x100 | 0x200,
};

// POSIX C externs — matching the codebase pattern
pub const C = struct {
    pub extern "c" fn tcgetattr(fd: i32, termios: *Termios) i32;
    pub extern "c" fn tcsetattr(fd: i32, opt: i32, termios: *const Termios) i32;
    pub extern "c" fn fork() i32;
    pub extern "c" fn setsid() i32;
    pub extern "c" fn _exit(status: i32) noreturn;
    pub extern "c" fn open(path: [*:0]const u8, flags: u32, mode: u32) i32;
    pub extern "c" fn dup2(old_fd: i32, new_fd: i32) i32;
    pub extern "c" fn close(fd: i32) i32;
    pub extern "c" fn chdir(path: [*:0]const u8) i32;
    pub extern "c" fn getcwd(buf: [*]u8, size: usize) ?[*:0]u8;
    pub extern "c" fn socket(domain: i32, type_: i32, protocol: i32) i32;
    pub extern "c" fn connect(fd: i32, addr: *const anyopaque, addrlen: u32) i32;
    pub extern "c" fn unlink(path: [*:0]const u8) i32;
    pub extern "c" fn bind(fd: i32, addr: *const anyopaque, addrlen: u32) i32;
    pub extern "c" fn listen(fd: i32, backlog: i32) i32;
    pub extern "c" fn accept(fd: i32, addr: ?*anyopaque, addrlen: ?*u32) i32;
    pub extern "c" fn execvp(file: [*:0]const u8, argv: [*]const ?[*:0]const u8) i32;
    pub extern "c" fn waitpid(pid: i32, status: *i32, options: i32) i32;
    pub extern "c" fn usleep(usec: u32) i32;
    pub extern "c" fn getsockopt(fd: i32, level: i32, optname: i32, optval: *anyopaque, optlen: *u32) i32;
    pub extern "c" fn kill(pid: i32, sig: i32) i32;
    pub extern "c" fn lseek(fd: i32, offset: i64, whence: i32) i64;
    pub extern "c" fn read(fd: i32, buf: [*]u8, count: usize) isize;
    pub extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
    pub extern "c" fn poll(fds: [*]PollFd, nfds: u64, timeout: i32) i32;
    pub extern "c" fn getpid() i32;
    pub extern "c" fn signal(sig: i32, handler: usize) usize;
    pub extern "c" fn popen(command: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
    pub extern "c" fn pclose(stream: *anyopaque) i32;
    pub extern "c" fn fgets(buf: [*]u8, n: i32, stream: *anyopaque) ?[*]u8;
    pub extern "c" fn isatty(fd: i32) i32;
    pub extern "c" fn inet_addr(cp: [*:0]const u8) u32;
    pub extern "c" fn time(t: ?*i64) i64;
};

pub const PollFd = extern struct { fd: i32, events: i16, revents: i16 };
pub const POLLIN: i16 = 0x0001;

// Directory scanning for session discovery goes through `std.c` instead of
// hand-declared `readdir`/`struct dirent` externs. On macOS x86_64 the C header
// aliases `readdir`/`stat` to `readdir$INODE64`/`stat$INODE64`; a plain
// `extern "c" fn readdir` links the legacy 32-bit-inode symbol, whose dirent
// layout does not match, so names came back shifted/garbage and the session
// picker saw no live sessions. `std.c` knows the platform suffix/layout.
// (`utils/sessions.zig` has the same `$INODE64` handling for `zeg ls`.)

pub const AF_UNIX: i32 = if (builtin.os.tag == .linux) 1 else 1;
pub const AF_INET: i32 = 2;
pub const SOCK_STREAM: i32 = 1;
pub const SOCKADDR_UN_LEN: u32 = if (builtin.os.tag == .linux) 110 else 106;

pub const SIGINT: i32 = 2;
pub const SIGTERM: i32 = 15;
pub const SIGKILL: i32 = 9;
/// "Report now" nudge for the `--login` supervisor (see nudgeTunnelSupervisor).
pub const SIGUSR1: i32 = @backingInt(std.posix.SIG.USR1);
// macOS: get peer PID via SOL_LOCAL / LOCAL_PEERPID
pub const SOL_LOCAL: i32 = 0;
pub const LOCAL_PEERPID: i32 = 2;
// Linux: get peer PID via SOL_SOCKET / SO_PEERCRED
pub const SOL_SOCKET: i32 = 1;
pub const SO_PEERCRED: i32 = 17;

pub const SockAddrUnix = extern struct {
    sun_family: u16 = AF_UNIX,
    sun_path: [if (builtin.os.tag == .linux) 108 else 104]u8 = @splat(0),
};
