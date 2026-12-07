/// Stdin handler — sends host-terminal color queries at startup and
/// parses OSC 10/11 replies from the host terminal.
///
/// The host terminal is the terminal emulator the user is running zeg in.
/// OSC 10/11 queries are written to stdout (which goes to the host terminal);
/// replies arrive on stdin as OSC sequences.

const std = @import("std");
const utils = @import("utils");
const data = utils.data;
const Frame = utils.ipc.framing;
const ClientSession = @import("session.zig").ClientSession;

const C = struct {
    extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
    extern "c" fn read(fd: i32, buf: [*]u8, count: usize) isize;
};

/// Stdin handler state.
pub const StdinHandler = struct {
    allocator: std.mem.Allocator,
    session: *ClientSession,

    pub fn init(allocator: std.mem.Allocator, session: *ClientSession) StdinHandler {
        return StdinHandler{
            .allocator = allocator,
            .session = session,
        };
    }

    pub fn deinit(_: *StdinHandler) void {}

    /// Send OSC color queries to the host terminal via stdout.
    /// Must be called after enabling raw mode so the terminal is ready.
    pub fn sendStartupColorQueries() !void {
        // Query foreground color: OSC 10 ; ?
        _ = C.write(1, "\x1b]10;?\x1b\\", 8);
        // Query background color: OSC 11 ; ?
        _ = C.write(1, "\x1b]11;?\x1b\\", 8);
    }

    /// Try to parse and handle a host-terminal reply from stdin bytes.
    /// Returns true if the bytes were consumed as a host reply.
    /// The reply is sent to the server as foreground_color / background_color IPC messages.
    pub fn tryHandleHostReply(session: *ClientSession, bytes: []const u8) !bool {
        if (bytes.len < 6) return false;
        if (bytes[0] != 0x1b or bytes[1] != ']') return false;

        // Find OSC terminator (ST = 0x1b \\ or BEL = 0x07)
        const term_end = findOscTerminatorEnd(bytes);
        if (term_end == 0) return false;

        // Content between ESC ] and terminator
        const content = bytes[2..term_end];

        // OSC 10;? — foreground color reply
        if (content.len >= 2 and content[0] == '1' and content[1] == '0') {
            const color_str = extractColorFromOsc(session.allocator, content);
            if (color_str) |hex| {
                defer session.allocator.free(hex);
                try session.send(.{ .foreground_color = .{ .color = hex } });
            }
            return true;
        }

        // OSC 11;? — background color reply
        if (content.len >= 2 and content[0] == '1' and content[1] == '1') {
            const color_str = extractColorFromOsc(session.allocator, content);
            if (color_str) |hex| {
                defer session.allocator.free(hex);
                try session.send(.{ .background_color = .{ .color = hex } });
            }
            return true;
        }

        // Recognised OSC sequence but not a color we care about — consume anyway
        return true;
    }

    /// Return the byte-length of a complete OSC sequence at the start of `bytes`.
    /// Returns 0 if the sequence is incomplete or doesn't start with ESC ].
    pub fn oscSequenceLen(bytes: []const u8) usize {
        if (bytes.len < 4) return 0;
        if (bytes[0] != 0x1b or bytes[1] != ']') return 0;
        const end = findOscTerminatorEnd(bytes);
        return end;
    }
};

/// Find the end of an OSC sequence (past the terminator).
/// Returns 0 if no complete terminator is found.
fn findOscTerminatorEnd(bytes: []const u8) usize {
    var i: usize = 2; // skip \x1b]
    while (i < bytes.len) {
        if (bytes[i] == 0x07) return i + 1; // BEL terminated
        if (bytes[i] == 0x1b and i + 1 < bytes.len and bytes[i + 1] == '\\') return i + 2; // ST terminated
        // Detect the end of numeric parameter before color data
        i += 1;
    }
    return 0;
}

/// Extract hex color string (#RRGGBB) from an OSC 10/11 reply.
/// The reply format is one of:
///   OSC 10 ; #RRGGBB ST               (xterm-style hex)
///   OSC 10 ; rgb:RRRR/GGGG/BBBB ST    (libvte-style, macOS Terminal.app)
/// Caller owns the returned string (must free with allocator).
fn extractColorFromOsc(allocator: std.mem.Allocator, content: []const u8) ?[]const u8 {
    // Skip "10" or "11" and separator
    var i: usize = 2;
    while (i < content.len and content[i] != ';') : (i += 1) {}
    if (i >= content.len - 1) return null;
    i += 1; // skip ;

    const rest = content[i..];
    // Skip leading whitespace
    var j: usize = 0;
    while (j < rest.len and (rest[j] == ' ' or rest[j] == '\t')) : (j += 1) {}

    if (j >= rest.len) return null;
    const color_data = rest[j..];

    // xterm format: #RRGGBB
    if (color_data.len >= 7 and color_data[0] == '#') {
        for (color_data[1..7]) |c| {
            const valid = (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
            if (!valid) return null;
        }
        return allocator.dupe(u8, color_data[0..7]) catch return null;
    }

    // libvte format: rgb:RRRR/GGGG/BBBB (macOS Terminal.app default)
    if (color_data.len >= 17 and std.mem.startsWith(u8, color_data, "rgb:")) {
        const r = parseHexByte(color_data[4..6]) orelse return null;
        const g = parseHexByte(color_data[9..11]) orelse return null;
        const b = parseHexByte(color_data[14..16]) orelse return null;
        var hex_buf: [7]u8 = undefined;
        hex_buf[0] = '#';
        hex_buf[1] = toHexChar(r >> 4);
        hex_buf[2] = toHexChar(r & 0xf);
        hex_buf[3] = toHexChar(g >> 4);
        hex_buf[4] = toHexChar(g & 0xf);
        hex_buf[5] = toHexChar(b >> 4);
        hex_buf[6] = toHexChar(b & 0xf);
        return allocator.dupe(u8, &hex_buf) catch return null;
    }

    return null;
}

fn parseHexByte(bytes: []const u8) ?u8 {
    if (bytes.len < 2) return null;
    const hi: u8 = std.fmt.charToDigit(bytes[0], 16) catch return null;
    const lo: u8 = std.fmt.charToDigit(bytes[1], 16) catch return null;
    return hi * 16 + lo;
}

fn toHexChar(nibble: u8) u8 {
    return "0123456789abcdef"[@intCast(nibble & 0xf)];
}

test "zeg client stdin handler init" {
    const handler = StdinHandler.init(std.testing.allocator, undefined);
    handler.deinit();
    try std.testing.expect(true);
}
