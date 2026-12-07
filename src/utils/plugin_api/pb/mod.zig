/// Protobuf wire format codec for the plugin API protocol.
///
/// Provides encode/decode primitives used by plugin_api types to
/// serialize/deserialize to/from the protobuf wire format.
///
/// On the host side: encode Event messages → write to WASM memory.
/// On the plugin side: read from WASM memory → decode Event messages.

pub const encode = @import("encode.zig");
pub const decode = @import("decode.zig");
pub const codec = @import("codec.zig");
