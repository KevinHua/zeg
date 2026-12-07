/// Channel definitions — message passing between threads.
///
/// In Zig, uses zchan for channel primitives.

const std = @import("std");
const errors = @import("errors.zig");

pub const ErrorContext = errors.ErrorContext;

// Thread-local error context stack.
// Implemented as a simple struct for now; actual TLS setup is deferred.
pub const OpenCalls = struct {
    ctx: ErrorContext = .{ .source = .screen },
};

test "zeg utils channels OpenCalls 默认值" {
    const oc = OpenCalls{};
    _ = oc;
}
