/// Plugin permission types.
///
/// Re-exports PermissionType from utils/data.zig which matches the proto.

const data = @import("../data.zig");

pub const PermissionType = data.PermissionType;
pub const PermissionStatus = data.PermissionStatus;
