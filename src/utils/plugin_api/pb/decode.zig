/// Protobuf wire decoding helpers.
///
/// Low-level primitives for decoding proto3 messages from a byte slice.
/// Designed to work on both native and WASM targets.

const std = @import("std");
const encode = @import("encode.zig");

/// Simple cursor-based reader over a byte slice.
pub const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    pub fn init(bytes: []const u8) Reader {
        return .{ .bytes = bytes };
    }

    pub fn remaining(self: *const Reader) usize {
        return self.bytes.len - self.pos;
    }

    pub fn eof(self: *const Reader) bool {
        return self.pos >= self.bytes.len;
    }

    /// Read a single byte.
    pub fn byte(self: *Reader) !u8 {
        if (self.pos >= self.bytes.len) return error.EndOfStream;
        const b = self.bytes[self.pos];
        self.pos += 1;
        return b;
    }

    /// Skip N bytes.
    pub fn skip(self: *Reader, n: usize) !void {
        if (self.pos + n > self.bytes.len) return error.EndOfStream;
        self.pos += n;
    }

    /// Return a slice of the next N bytes without advancing.
    pub fn peek(self: *const Reader, n: usize) ![]const u8 {
        // `pos + n` can overflow when `n` comes from a 64-bit length prefix
        // (readLengthDelimited): check the sum itself, not the wrapped value.
        const end = std.math.add(usize, self.pos, n) catch return error.EndOfStream;
        if (end > self.bytes.len) return error.EndOfStream;
        return self.bytes[self.pos..][0..n];
    }

    /// Return a slice of the next N bytes and advance.
    pub fn slice(self: *Reader, n: usize) ![]const u8 {
        const s = try self.peek(n);
        self.pos += n;
        return s;
    }
};

/// Decode a varint from reader. Returns the value and number of bytes consumed.
///
/// The bytes are attacker-controlled (a plugin can pass arbitrary protobuf to
/// `runAction`), so this must not rely on arithmetic that can overflow:
/// a varint is at most 10 bytes and the 10th may only contribute bit 63.
pub fn readVarint(reader: *Reader) !u64 {
    var val: u64 = 0;
    var i: usize = 0;
    while (i < 10) : (i += 1) {
        const b = try reader.byte();
        // Only the low bit of the 10th byte fits in a u64.
        if (i == 9 and (b & 0x7E) != 0) return error.InvalidInput;
        const shift: u6 = @intCast(i * 7); // 0..=63
        val |= @as(u64, b & 0x7F) << shift;
        if (b & 0x80 == 0) return val;
    }
    return error.InvalidInput;
}

/// Read a field tag from the reader. Returns (field_number, wire_type) or null at EOF.
pub const Tag = struct { field_number: u32, wire_type: encode.WireType };

pub fn readTag(reader: *Reader) !?Tag {
    if (reader.eof()) return null;
    const raw = try readVarint(reader);
    const wire_type_int = raw & 0x7;
    if (wire_type_int > 5) return error.InvalidInput;
    const field_number = @as(u32, @intCast(raw >> 3));
    if (field_number == 0) return error.InvalidInput;
    return Tag{
        .field_number = field_number,
        .wire_type = @enumFromInt(@as(u3, @intCast(wire_type_int))),
    };
}

/// Read a varint and return as a u64.
pub fn readInt(reader: *Reader) !u64 {
    return readVarint(reader);
}

/// Read a varint and return as bool.
pub fn readBool(reader: *Reader) !bool {
    const v = try readVarint(reader);
    return v != 0;
}

/// Read a fixed32 (little-endian, 4 bytes).
pub fn readFixed32(reader: *Reader) !u32 {
    const bytes = try reader.slice(4);
    return std.mem.readInt(u32, bytes[0..4], .little);
}

/// Read a fixed64 (little-endian, 8 bytes).
pub fn readFixed64(reader: *Reader) !u64 {
    const bytes = try reader.slice(8);
    return std.mem.readInt(u64, bytes[0..8], .little);
}

/// Read a float (4 bytes).
pub fn readFloat(reader: *Reader) !f32 {
    return @as(f32, @bitCast(try readFixed32(reader)));
}

/// Read a double (8 bytes).
pub fn readDouble(reader: *Reader) !f64 {
    return @as(f64, @bitCast(try readFixed64(reader)));
}

/// Read a length-delimited value: returns the byte slice after reading length varint.
pub fn readLengthDelimited(reader: *Reader) ![]const u8 {
    const len = try readVarint(reader);
    // On 32-bit targets (the plugin runtime is wasm32) a 64-bit length that
    // does not fit in usize must be rejected, not truncated: `@intCast` would
    // be Illegal Behavior.
    const n = std.math.cast(usize, len) orelse return error.InvalidInput;
    return try reader.slice(n);
}

/// Read a signed int with zigzag decoding.
pub fn readSint(reader: *Reader, comptime T: type) !T {
    const raw = try readVarint(reader);
    const Unsigned = @Int(.unsigned, @bitSizeOf(T));
    const u = @as(Unsigned, @truncate(raw));
    // zigzag decode: (n >> 1) ^ -(n & 1)
    return @as(T, @bitCast((u >> 1) ^ (@as(Unsigned, 0) -% (u & 1))));
}

/// Skip a field value based on wire type.
pub fn skipField(reader: *Reader, wire_type: encode.WireType) !void {
    switch (wire_type) {
        .varint => { _ = try readVarint(reader); },
        .fixed64 => try reader.skip(8),
        .fixed32 => try reader.skip(4),
        .len => {
            const bytes = try readLengthDelimited(reader);
            _ = bytes;
        },
    }
}

/// Decode helper for the plugin side: decode all fields from bytes into
/// the provided struct using the given field handlers.
/// `field_handlers` is a struct with optional `fn(*Reader, *T) !void` methods
/// indexed by field number.
pub fn decodeFields(reader: *Reader, comptime field_handlers: anytype) !void {
    while (try readTag(reader)) |tag| {
        const fn_num = tag.field_number;
        const wt = tag.wire_type;

        // Check if we have a handler for this field number
        var handled = false;
        const handlers_info = @typeInfo(@TypeOf(field_handlers)).@"struct";
        inline for (handlers_info.field_names) |f_name| {
            const field_num = comptime std.fmt.parseInt(u32, f_name, 10) catch @compileError("Field handler name must be a number: " ++ f_name);
            if (field_num == fn_num) {
                try @field(field_handlers, f_name)(reader);
                handled = true;
                break;
            }
        }
        if (!handled) {
            try skipField(reader, wt);
        }
    }
}

/// Same as decodeFields but returns the struct.
pub fn decodeFieldsAlloc(comptime T: type, allocator: std.mem.Allocator, bytes: []const u8, comptime field_handlers: anytype) !T {
    _ = allocator;
    const result: T = .{};
    var reader = Reader.init(bytes);
    try decodeFields(&reader, field_handlers);
    return result;
}

test "zeg utils plugin_api pb decode 超长 varint 返回错误而不是溢出" {
    // 10 continuation bytes used to overflow the u6 shift counter (and the
    // 10th byte may not carry more than one bit).
    var r = Reader.init(&[_]u8{
        0xff, 0xff, 0xff, 0xff, 0xff,
        0xff, 0xff, 0xff, 0xff, 0xff,
        0x01,
    });
    try std.testing.expectError(error.InvalidInput, readVarint(&r));

    var r2 = Reader.init(&[_]u8{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f });
    try std.testing.expectError(error.InvalidInput, readVarint(&r2));

    // A 5-byte varint still decodes.
    var r3 = Reader.init(&[_]u8{ 0x96, 0x01 });
    try std.testing.expectEqual(@as(u64, 150), try readVarint(&r3));
}

test "zeg utils plugin_api pb decode 长度前缀越界返回错误" {
    // Declared length larger than the remaining buffer (the add would have
    // wrapped before).
    var r = Reader.init(&[_]u8{ 0x04, 'a', 'b' });
    try std.testing.expectError(error.EndOfStream, readLengthDelimited(&r));

    var huge = Reader.init(&[_]u8{
        0xff, 0xff, 0xff, 0xff, 0xff,
        0xff, 0xff, 0xff, 0xff, 0x01,
    });
    try std.testing.expectError(error.EndOfStream, readLengthDelimited(&huge));
}
