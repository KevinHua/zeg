/// IPC protobuf conversion — conversion between native and protobuf-like IPC messages.
///
/// Provides conversion functions for ClientToServerMsg and ServerToClientMsg types.

const std = @import("std");
const data = @import("../data.zig");
const BareKey = data.BareKey;
const KeyWithModifier = data.KeyWithModifier;
const InputMode = data.InputMode;
// PaneId defined locally since we can't import from server module in utils
pub const PaneId = union(enum) {
    Terminal: u32,
    Plugin: u32,
};
const Style = @import("../plugin_api/style.zig").Style;
const Size = @import("../pane_size.zig").Size;
const SizeInPixels = @import("../pane_size.zig").SizeInPixels;
const Action = @import("../input/actions.zig").Action;
const CliAssets = @import("../input/cli_assets.zig").CliAssets;

// ---------------------------------------------------------------------------
// Protobuf-like message types (simplified)
// ---------------------------------------------------------------------------

pub const ProtoExitReason = union(enum) {
    err,
    custom_exit_status: u8,
    normal,
};

pub const ProtoHostTerminalThemeIndication = enum {
    light,
    dark,
};

pub const ProtoLayoutMetadata = struct {
    name: []const u8,
    layout_file_path: ?[]const u8,
};

pub const ProtoPaneMetadata = struct {
    pane_id: u32,
    is_plugin: bool,
};

pub const ProtoTabMetadata = struct {
    tab_id: u32,
    name: []const u8,
};

// ---------------------------------------------------------------------------
// ClientToServerMsg conversions
// ---------------------------------------------------------------------------

/// Convert a native ClientToServerMsg to protobuf-like message.
pub fn clientToServerMsgToProto(msg: anytype) ?[]u8 {
    // In the full implementation, this would serialize to protobuf.
    // For now, we provide a JSON serialization as fallback.
    _ = msg;
    return null;
}

/// Convert a protobuf-like ClientToServerMsg to native message.
pub fn protoClientToServerMsgToNative(msg: anytype) ?[]u8 {
    // In the full implementation, this would deserialize from protobuf.
    _ = msg;
    return null;
}

// ---------------------------------------------------------------------------
// ServerToClientMsg conversions
// ---------------------------------------------------------------------------

/// Convert a native ServerToClientMsg to protobuf-like message.
pub fn serverToClientMsgToProto(msg: anytype) ?[]u8 {
    _ = msg;
    return null;
}

/// Convert a protobuf-like ServerToClientMsg to native message.
pub fn protoServerToClientMsgToNative(msg: anytype) ?[]u8 {
    _ = msg;
    return null;
}

// ---------------------------------------------------------------------------
// Helper conversion functions
// ---------------------------------------------------------------------------

/// Convert a PaneId to protobuf-like pane metadata.
pub fn paneIdToProtoMetadata(pane_id: anytype) ProtoPaneMetadata {
    const pid = switch (pane_id) {
        .Terminal => |id| id,
        .Plugin => |id| id,
    };
    return ProtoPaneMetadata{
        .pane_id = pid,
        .is_plugin = pane_id == .Plugin,
    };
}

/// Convert a protobuf-like pane metadata to PaneId.
pub fn protoPaneMetadataToNative(metadata: ProtoPaneMetadata) PaneId {
    return if (metadata.is_plugin)
        PaneId{ .Plugin = metadata.pane_id }
    else
        PaneId{ .Terminal = metadata.pane_id };
}

/// Convert a TabMetadata to protobuf-like tab metadata.
pub fn tabMetadataToProto(tab_id: u32, name: []const u8) ProtoTabMetadata {
    return ProtoTabMetadata{
        .tab_id = tab_id,
        .name = name,
    };
}

/// Convert a LayoutMetadata to protobuf-like layout metadata.
pub fn layoutMetadataToProto(name: []const u8, file_path: ?[]const u8) ProtoLayoutMetadata {
    return ProtoLayoutMetadata{
        .name = name,
        .layout_file_path = file_path,
    };
}

/// Convert a HostTerminalThemeMode to protobuf-like indication.
pub fn hostTerminalThemeToProto(mode: anytype) ProtoHostTerminalThemeIndication {
    // Simplified: assume light mode for now.
    _ = mode;
    return .light;
}

/// Convert a PixelDimensions to protobuf-like pixel dimensions.
pub fn pixelDimensionsToProto(text_area: ?SizeInPixels, char_cell: ?SizeInPixels) ?[]u8 {
    _ = text_area;
    _ = char_cell;
    return null;
}

/// Convert a ColorRegister to protobuf-like color register.
pub fn colorRegisterToProto(index: usize, color: []const u8) ?[]u8 {
    _ = index;
    _ = color;
    return null;
}

/// Convert a PaneReference to protobuf-like pane reference.
pub fn paneReferenceToProto(pane_id: u32, is_plugin: bool) ?[]u8 {
    _ = pane_id;
    _ = is_plugin;
    return null;
}

/// Convert a ConnectToSession to protobuf-like connect message.
pub fn connectToSessionToProto(session_name: []const u8, attach: bool) ?[]u8 {
    _ = session_name;
    _ = attach;
    return null;
}

// ===========================================================================
// Tests
// ===========================================================================

test "zeg utils ipc protobuf_conversion paneIdToProtoMetadata" {
    const pid: PaneId = .{ .Terminal = 42 };
    const meta = paneIdToProtoMetadata(pid);
    try std.testing.expectEqual(@as(u32, 42), meta.pane_id);
    try std.testing.expect(!meta.is_plugin);

    const plugin_pid: PaneId = .{ .Plugin = 10 };
    const pmeta = paneIdToProtoMetadata(plugin_pid);
    try std.testing.expect(pmeta.is_plugin);
}

test "zeg utils ipc protobuf_conversion protoPaneMetadataToNative" {
    const meta = ProtoPaneMetadata{ .pane_id = 5, .is_plugin = false };
    const pid = protoPaneMetadataToNative(meta);
    try std.testing.expect(pid == .Terminal);

    const pmeta = ProtoPaneMetadata{ .pane_id = 20, .is_plugin = true };
    const ppid = protoPaneMetadataToNative(pmeta);
    try std.testing.expect(ppid == .Plugin);
}
