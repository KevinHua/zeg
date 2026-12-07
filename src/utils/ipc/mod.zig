/// IPC protocol module — client-server contract types.

pub const common = @import("common_types.zig");
pub const client_to_server = @import("client_to_server.zig");
pub const server_to_client = @import("server_to_client.zig");
pub const framing = @import("framing.zig");

// Conversion modules
pub const enum_conversions = @import("enum_conversions.zig");
pub const protobuf_conversion = @import("protobuf_conversion.zig");

pub const ClientToServerMsg = client_to_server.ClientToServerMsg;
pub const ServerToClientMsg = server_to_client.ServerToClientMsg;
pub const Action = common.Action;
pub const Options = common.Options;
pub const Size = common.Size;
pub const CliAssets = common.CliAssets;
pub const LayoutInfo = common.LayoutInfo;
pub const TiledPaneLayout = common.TiledPaneLayout;
pub const FloatingPaneLayout = common.FloatingPaneLayout;
pub const ExitReason = common.ExitReason;
pub const MouseEvent = common.MouseEvent;
pub const Direction = common.Direction;
pub const InputMode = common.InputMode;
pub const Resize = common.Resize;
pub const PaneId = common.PaneId;
pub const UnblockCondition = common.UnblockCondition;
pub const RunCommandAction = common.RunCommandAction;
pub const RunPluginOrAlias = common.RunPluginOrAlias;

// Force test block inclusion from all imported modules (Zig 0.17 requirement)
comptime {
    _ = @import("common_types.zig");
    _ = @import("client_to_server.zig");
    _ = @import("server_to_client.zig");
    _ = @import("framing.zig");
    _ = @import("enum_conversions.zig");
    _ = @import("protobuf_conversion.zig");
}
