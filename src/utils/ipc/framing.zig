/// IPC framing — length-prefixed JSON wire protocol.
///
/// Wire format:
///   [4 bytes: little-endian u32 total_length]
///   [N bytes: UTF-8 JSON payload of the message]
///
/// total_length includes the 4-byte length header itself, so the JSON payload
/// is total_length - 4 bytes.
///
/// Both ClientToServerMsg and ServerToClientMsg are serialised this way.
const std = @import("std");
const data = @import("../data.zig");
const client_to_server = @import("client_to_server.zig");
const server_to_client = @import("server_to_client.zig");

pub const ClientToServerMsg = client_to_server.ClientToServerMsg;
pub const ServerToClientMsg = server_to_client.ServerToClientMsg;

// ---------------------------------------------------------------------------
// ClientToServerMsg encode / decode
// ---------------------------------------------------------------------------

/// Encode a ClientToServerMsg into a framed buffer.
/// Caller owns the returned slice.
pub fn encodeClientToServerMsg(allocator: std.mem.Allocator, msg: ClientToServerMsg) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);

    // Placeholder for 4-byte length prefix
    try buf.appendSlice(allocator, &[4]u8{ 0, 0, 0, 0 });

    // Serialise message as JSON
    const json_str = try std.json.Stringify.valueAlloc(allocator, msg, .{});
    defer allocator.free(json_str);
    try buf.appendSlice(allocator, json_str);

    // Write actual length into the prefix
    const total_len: u32 = @intCast(buf.items.len);
    std.mem.writeInt(u32, buf.items[0..4], total_len, .little);

    return buf.toOwnedSlice(allocator);
}

/// Decode a ClientToServerMsg from a framed buffer (excluding the 4-byte
/// length prefix — just the JSON payload).
pub fn decodeClientToServerMsg(allocator: std.mem.Allocator, json_bytes: []const u8) !ClientToServerMsg {
    const parsed = try std.json.parseFromSlice(ClientToServerMsg, allocator, json_bytes, .{});
    defer parsed.deinit();
    return parsed.value;
}

/// Decode a ClientToServerMsg from a framed buffer and leak the allocation
/// (caller takes ownership of all string data).
pub fn decodeClientToServerMsgLeaky(allocator: std.mem.Allocator, json_bytes: []const u8) !ClientToServerMsg {
    return try std.json.parseFromSliceLeaky(ClientToServerMsg, allocator, json_bytes, .{});
}

// ---------------------------------------------------------------------------
// ServerToClientMsg encode / decode
// ---------------------------------------------------------------------------

/// Encode a ServerToClientMsg into a framed buffer.
/// Caller owns the returned slice.
pub fn encodeServerToClientMsg(allocator: std.mem.Allocator, msg: ServerToClientMsg) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);

    try buf.appendSlice(allocator, &[4]u8{ 0, 0, 0, 0 });
    const json_str = try std.json.Stringify.valueAlloc(allocator, msg, .{});
    defer allocator.free(json_str);
    try buf.appendSlice(allocator, json_str);

    const total_len: u32 = @intCast(buf.items.len);
    std.mem.writeInt(u32, buf.items[0..4], total_len, .little);

    return buf.toOwnedSlice(allocator);
}

/// Decode a ServerToClientMsg from a framed buffer (JSON payload only).
pub fn decodeServerToClientMsg(allocator: std.mem.Allocator, json_bytes: []const u8) !ServerToClientMsg {
    const parsed = try std.json.parseFromSlice(ServerToClientMsg, allocator, json_bytes, .{});
    defer parsed.deinit();
    return parsed.value;
}

// ---------------------------------------------------------------------------
// Binary render frames
// ---------------------------------------------------------------------------

/// First payload byte of a binary render frame. A JSON message always starts
/// with `{` (0x7B), so this tag can never collide with a JSON message. The
/// rest of the payload is `[u16 cols][u16 rows][raw content]`.
pub const render_frame_tag: u8 = 0x01;

/// True when `payload` is a binary render frame rather than a JSON message.
pub fn isRenderFrame(payload: []const u8) bool {
    return payload.len >= 5 and payload[0] == render_frame_tag;
}

/// Decode a binary render frame. The returned `content` is a slice directly
/// into `payload` (no copy): the caller must keep `payload` alive until it is
/// done writing `content`. Caller guarantees `isRenderFrame(payload)`.
pub fn decodeRenderFrame(payload: []const u8) server_to_client.RenderMsg {
    return .{
        .cols = std.mem.readInt(u16, payload[1..3], .little),
        .rows = std.mem.readInt(u16, payload[3..5], .little),
        .content = payload[5..],
    };
}

test "zeg utils ipc framing binary render frame 识别与解码" {
    const content = "\x1b[Hhi\x1b\x00";
    // [tag][u16 cols][u16 rows][content]
    var buf: [5 + content.len]u8 = undefined;
    buf[0] = render_frame_tag;
    std.mem.writeInt(u16, buf[1..3], 180, .little);
    std.mem.writeInt(u16, buf[3..5], 51, .little);
    @memcpy(buf[5..], content);

    try std.testing.expect(isRenderFrame(&buf));
    const r = decodeRenderFrame(&buf);
    try std.testing.expectEqual(@as(u16, 180), r.cols);
    try std.testing.expectEqual(@as(u16, 51), r.rows);
    try std.testing.expectEqualStrings(content, r.content);

    // A JSON message (starts with '{') is never mistaken for a render frame.
    try std.testing.expect(!isRenderFrame("{\"render\":1}"));
    try std.testing.expect(!isRenderFrame(""));
}

// ===========================================================================
// Tests
// ===========================================================================

test "zeg utils ipc framing ClientToServerMsg unit variant round-trip" {
    const msg = ClientToServerMsg{ .client_exited = {} };
    const buf = try encodeClientToServerMsg(std.testing.allocator, msg);
    defer std.testing.allocator.free(buf);

    const decoded = try decodeClientToServerMsg(std.testing.allocator, buf[4..]);
    try std.testing.expect(decoded == .client_exited);
}

test "zeg utils ipc framing ClientToServerMsg key variant round-trip" {
    const msg = ClientToServerMsg{
        .key = .{
            .key = .{
                .bare_key = .{ .char = 65 },
                .key_modifiers = std.EnumSet(data.KeyModifier).empty,
            },
            .raw_bytes = "A",
        },
    };
    const buf = try encodeClientToServerMsg(std.testing.allocator, msg);
    defer std.testing.allocator.free(buf);

    const decoded = try decodeClientToServerMsg(std.testing.allocator, buf[4..]);
    try std.testing.expect(decoded == .key);
    try std.testing.expect(decoded.key.key.bare_key == .char);
    try std.testing.expectEqual(@as(u21, 65), decoded.key.key.bare_key.char);
}

test "zeg utils ipc framing ClientToServerMsg action quit round-trip" {
    const msg = ClientToServerMsg{
        .action = .{ .action = .quit },
    };
    const buf = try encodeClientToServerMsg(std.testing.allocator, msg);
    defer std.testing.allocator.free(buf);

    const decoded = try decodeClientToServerMsg(std.testing.allocator, buf[4..]);
    try std.testing.expect(decoded == .action);
    try std.testing.expect(decoded.action.action == .quit);
}

test "zeg utils ipc framing ClientToServerMsg action write round-trip" {
    const msg = ClientToServerMsg{
        .action = .{ .action = .{ .write = .{ .bytes = "hello" } } },
    };
    const buf = try encodeClientToServerMsg(std.testing.allocator, msg);
    defer std.testing.allocator.free(buf);

    const decoded = try decodeClientToServerMsg(std.testing.allocator, buf[4..]);
    try std.testing.expect(decoded == .action);
    try std.testing.expect(decoded.action.action == .write);
}

test "zeg utils ipc framing ClientToServerMsg terminal_resize round-trip" {
    const msg = ClientToServerMsg{
        .terminal_resize = .{ .new_size = .{ .cols = 80, .rows = 24 } },
    };
    const buf = try encodeClientToServerMsg(std.testing.allocator, msg);
    defer std.testing.allocator.free(buf);

    const decoded = try decodeClientToServerMsg(std.testing.allocator, buf[4..]);
    try std.testing.expect(decoded == .terminal_resize);
    try std.testing.expectEqual(@as(u32, 80), decoded.terminal_resize.new_size.cols);
}

test "zeg utils ipc framing ClientToServerMsg show_status_hint round-trip" {
    const msg = ClientToServerMsg{ .show_status_hint = .{
        .text = " Download saved: /tmp/report.log ",
        .duration_ms = 6000,
    } };
    const buf = try encodeClientToServerMsg(std.testing.allocator, msg);
    defer std.testing.allocator.free(buf);
    const decoded = try decodeClientToServerMsg(std.testing.allocator, buf[4..]);
    try std.testing.expect(decoded == .show_status_hint);
    try std.testing.expectEqualStrings(" Download saved: /tmp/report.log ", decoded.show_status_hint.text);
    try std.testing.expectEqual(@as(u32, 6000), decoded.show_status_hint.duration_ms);
}

test "zeg utils ipc framing ClientToServerMsg kill_session round-trip" {
    const msg = ClientToServerMsg{ .kill_session = .{} };
    const buf = try encodeClientToServerMsg(std.testing.allocator, msg);
    defer std.testing.allocator.free(buf);

    const decoded = try decodeClientToServerMsg(std.testing.allocator, buf[4..]);
    try std.testing.expect(decoded == .kill_session);
}

test "zeg utils ipc framing ClientToServerMsg first_client_connected round-trip" {
    const msg = ClientToServerMsg{
        .first_client_connected = .{
            .cli_assets = .{
                .terminal_window_size = .{ .cols = 80, .rows = 24 },
            },
        },
    };
    const buf = try encodeClientToServerMsg(std.testing.allocator, msg);
    defer std.testing.allocator.free(buf);

    const decoded = try decodeClientToServerMsg(std.testing.allocator, buf[4..]);
    try std.testing.expect(decoded == .first_client_connected);
    try std.testing.expectEqual(@as(u32, 80), decoded.first_client_connected.cli_assets.terminal_window_size.cols);
}

test "zeg utils ipc framing ServerToClientMsg render round-trip" {
    const msg = ServerToClientMsg{
        .render = .{ .content = "hello" },
    };
    const buf = try encodeServerToClientMsg(std.testing.allocator, msg);
    defer std.testing.allocator.free(buf);

    const decoded = try decodeServerToClientMsg(std.testing.allocator, buf[4..]);
    try std.testing.expect(decoded == .render);
}

test "zeg utils ipc framing ServerToClientMsg exit round-trip" {
    const msg = ServerToClientMsg{
        .exit = .{ .exit_reason = .normal },
    };
    const buf = try encodeServerToClientMsg(std.testing.allocator, msg);
    defer std.testing.allocator.free(buf);

    const decoded = try decodeServerToClientMsg(std.testing.allocator, buf[4..]);
    try std.testing.expect(decoded == .exit);
    try std.testing.expect(decoded.exit.exit_reason == .normal);
}

test "zeg utils ipc framing encode produces valid length prefix" {
    const msg = ClientToServerMsg{ .client_exited = {} };
    const buf = try encodeClientToServerMsg(std.testing.allocator, msg);
    defer std.testing.allocator.free(buf);

    const len = std.mem.readInt(u32, buf[0..4], .little);
    try std.testing.expectEqual(@as(u32, @intCast(buf.len)), len);
    try std.testing.expect(len >= 4);
}

test "zeg utils ipc framing JSON length matches payload" {
    const msg = ClientToServerMsg{ .kill_session = .{} };
    const buf = try encodeClientToServerMsg(std.testing.allocator, msg);
    defer std.testing.allocator.free(buf);

    const len = std.mem.readInt(u32, buf[0..4], .little);
    try std.testing.expectEqual(@as(usize, @intCast(len - 4)), buf.len - 4);
}

test "zeg utils ipc framing web key json integer modifier mask" {
    // Shape produced by the web terminal page (key_modifiers is an integer
    // bitmask: ctrl=1, alt=2, shift=4, super=8).
    const json = "{\"key\":{\"key\":{\"bare_key\":{\"char\":116},\"key_modifiers\":1},\"raw_bytes\":\"\\u0014\",\"is_kitty_keyboard_protocol\":false}}";
    const parsed = try std.json.parseFromSlice(ClientToServerMsg, std.testing.allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .key);
    try std.testing.expect(parsed.value.key.key.bare_key == .char);
    try std.testing.expectEqual(@as(u21, 't'), parsed.value.key.key.bare_key.char);
    try std.testing.expect(parsed.value.key.key.key_modifiers.contains(.ctrl));
    try std.testing.expectEqualStrings("\x14", parsed.value.key.raw_bytes);
}
