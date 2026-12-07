/// Protobuf wire encoding helpers.
///
/// Low-level primitives for encoding proto3 messages. Works on both
/// native and WASM targets — no external Io dependency.
///
/// All encoding goes through Writer, which bundles an ArrayList(u8) with
/// its allocator (Zig 0.17 ArrayList is the unmanaged variant, so every
/// mutation needs an allocator reference).

const std = @import("std");

pub const WireType = enum(u3) {
    varint = 0,
    fixed64 = 1,
    len = 2,
    fixed32 = 5,
};

/// Writer wraps an ArrayList(u8) + Allocator for protobuf encoding.
pub const Writer = struct {
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,

    pub fn init(buf: *std.ArrayList(u8), allocator: std.mem.Allocator) Writer {
        return .{ .buf = buf, .allocator = allocator };
    }

    // -- low-level byte output ------------------------------------------------

    pub fn writeByte(self: *Writer, b: u8) !void {
        try self.buf.append(self.allocator, b);
    }

    pub fn writeBytes(self: *Writer, bytes: []const u8) !void {
        try self.buf.appendSlice(self.allocator, bytes);
    }

    // -- protobuf wire primitives --------------------------------------------

    /// Encode a field tag (field_number << 3 | wire_type) as a varint.
    pub fn writeTag(self: *Writer, field_number: u32, wire_type: WireType) !void {
        const val = (field_number << 3) | @as(u32, @intFromEnum(wire_type));
        try self.writeVarint(val);
    }

    /// Encode a varint (unsigned, variable-length integer).
    pub fn writeVarint(self: *Writer, val: anytype) !void {
        const T = @TypeOf(val);
        var v: @Int(.unsigned, @bitSizeOf(T)) = @bitCast(val);
        while (v > 0x7F) {
            try self.writeByte(@as(u8, @intCast(v & 0x7F | 0x80)));
            v >>= 7;
        }
        try self.writeByte(@as(u8, @intCast(v & 0x7F)));
    }

    /// Encode a signed int with zigzag encoding (sint32/sint64).
    pub fn writeSint(self: *Writer, val: anytype) !void {
        const T = @TypeOf(val);
        const Unsigned = @Int(.unsigned, @bitSizeOf(T));
        const low = @as(Unsigned, @bitCast(val));
        const high = @as(Unsigned, @bitCast(@as(T, @bitCast(@as(Unsigned, 0) -% (low >> (@bitSizeOf(T) - 1))))));
        const zigzag = (low << 1) ^ high;
        try self.writeVarint(zigzag);
    }

    /// Encode a fixed32 (little-endian 4 bytes).
    pub fn writeFixed32(self: *Writer, val: u32) !void {
        var v = val;
        try self.writeBytes(std.mem.asBytes(&v));
    }

    /// Encode a fixed64 (little-endian 8 bytes).
    pub fn writeFixed64(self: *Writer, val: u64) !void {
        var v = val;
        try self.writeBytes(std.mem.asBytes(&v));
    }

    /// Encode a float (4 bytes).
    pub fn writeFloat(self: *Writer, val: f32) !void {
        try self.writeFixed32(@as(u32, @bitCast(val)));
    }

    /// Encode a double (8 bytes).
    pub fn writeDouble(self: *Writer, val: f64) !void {
        try self.writeFixed64(@as(u64, @bitCast(val)));
    }

    /// Encode length-delimited bytes: varint length + bytes.
    pub fn writeBytesLenPrefixed(self: *Writer, bytes: []const u8) !void {
        try self.writeVarint(@as(u64, bytes.len));
        try self.writeBytes(bytes);
    }

    /// Encode a string as length-delimited.
    pub fn writeString(self: *Writer, s: []const u8) !void {
        try self.writeBytesLenPrefixed(s);
    }

    /// Encode a sub-message: tag + length + encoded message bytes.
    pub fn writeMessage(self: *Writer, field_number: u32, encoded_message: []const u8) !void {
        try self.writeTag(field_number, .len);
        try self.writeVarint(@as(u64, encoded_message.len));
        try self.writeBytes(encoded_message);
    }

    /// Encode a bool as varint (0 or 1).
    pub fn writeBool(self: *Writer, val: bool) !void {
        try self.writeVarint(@as(u64, if (val) 1 else 0));
    }

    // -- field-level helpers -------------------------------------------------

    /// Write a scalar field with tag.
    pub fn writeScalarField(self: *Writer, field_number: u32, val: anytype) !void {
        const T = @TypeOf(val);
        switch (@typeInfo(T)) {
            .int => |info| {
                try self.writeTag(field_number, .varint);
                if (info.bits <= 32) {
                    try self.writeVarint(@as(u64, @intCast(@as(i64, val))));
                } else {
                    try self.writeVarint(@as(u64, @intCast(val)));
                }
            },
            .bool => {
                try self.writeTag(field_number, .varint);
                try self.writeBool(val);
            },
            .float => {
                if (T == f32) {
                    try self.writeTag(field_number, .fixed32);
                    try self.writeFloat(val);
                } else {
                    try self.writeTag(field_number, .fixed64);
                    try self.writeDouble(val);
                }
            },
            .@"enum" => {
                try self.writeTag(field_number, .varint);
                try self.writeVarint(@as(u64, @intCast(@intFromEnum(val))));
            },
            else => @compileError("Unsupported scalar type: " ++ @typeName(T)),
        }
    }

    /// Write an optional scalar field if non-null.
    pub fn writeOptionalScalar(self: *Writer, field_number: u32, opt_val: anytype) !void {
        if (opt_val) |val| {
            try self.writeScalarField(field_number, val);
        }
    }

    /// Write an optional string field if non-null and non-empty.
    pub fn writeOptionalString(self: *Writer, field_number: u32, opt_str: ?[]const u8) !void {
        if (opt_str) |s| {
            if (s.len > 0) {
                try self.writeTag(field_number, .len);
                try self.writeString(s);
            }
        }
    }

    /// Write an optional bool (proto3: write only if true).
    pub fn writeOptionalBool(self: *Writer, field_number: u32, val: ?bool) !void {
        if (val) |v| {
            if (v) try self.writeScalarField(field_number, true);
        }
    }

    /// Write an optional int (proto3: write only if non-zero).
    pub fn writeOptionalInt(self: *Writer, field_number: u32, comptime T: type, val: ?T) !void {
        if (val) |v| {
            if (v != 0) try self.writeScalarField(field_number, v);
        }
    }

    /// Write a repeated message field.
    pub fn writeRepeated(self: *Writer, field_number: u32, vals: anytype, comptime writeOneFn: fn (*Writer, @typeInfo(@TypeOf(vals)).pointer.child) anyerror!void) !void {
        for (vals) |v| {
            try self.writeTag(field_number, .len);
            var sub_buf = std.ArrayList(u8).empty;
            defer sub_buf.deinit(self.allocator);
            var sub = Writer{ .buf = &sub_buf, .allocator = self.allocator };
            try writeOneFn(&sub, v);
            try self.writeVarint(@as(u64, sub_buf.items.len));
            try self.writeBytes(sub_buf.items);
        }
    }

    /// Write repeated scalar fields as individual entries.
    pub fn writeRepeatedScalar(self: *Writer, field_number: u32, comptime T: type, vals: []const T) !void {
        for (vals) |v| {
            try self.writeScalarField(field_number, v);
        }
    }
};

/// Compute encoded size of a varint for a given value.
pub fn varintSize(val: anytype) usize {
    const T = @TypeOf(val);
    var v: @Int(.unsigned, @bitSizeOf(T)) = @bitCast(val);
    var count: usize = 1;
    while (v > 0x7F) {
        count += 1;
        v >>= 7;
    }
    return count;
}
