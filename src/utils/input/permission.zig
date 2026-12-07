/// Permission types for input handling.

const std = @import("std");
const data = @import("../data.zig");

pub const PermissionType = data.PermissionType;
pub const PermissionStatus = data.PermissionStatus;

test "zeg utils input permission PermissionType 存在" {
    try std.testing.expect(@as(usize, 17) == @typeInfo(PermissionType).@"enum".field_names.len);
}
