/// Zeg error system.
///
/// Uses Zig's built-in error union type (`!T`). All module-specific errors
/// are defined as enums in a flat error set, avoiding `anyerror` where possible.

const std = @import("std");

// ---------------------------------------------------------------------------
// ZegError — unified error set
// ---------------------------------------------------------------------------

/// Errors that can occur anywhere in the application.
pub const ZegError = error{
    /// Could not find a command for a terminal
    CommandNotFound,
    /// Could not determine the default editor
    NoEditorFound,
    /// Failed to allocate a terminal id
    NoMoreTerminalIds,
    /// Failed to start PTY
    FailedToStartPty,
    /// A builtin plugin was not found at the expected location
    BuiltinPluginMissing,
    /// A builtin plugin identifier does not exist
    BuiltinPluginNonexistent,
    /// Cannot resize a pane that has fixed dimensions
    CantResizeFixedPanes,
    /// Pane size was unchanged by a resize operation
    PaneSizeUnchanged,
    /// A generic / unexpected error occurred
    GenericError,
    /// A client is consuming messages too slowly
    ClientTooSlow,
    /// The referenced plugin does not exist
    PluginDoesNotExist,
    /// Ran out of room for spans (layout geometry)
    RanOutOfRoomForSpans,
    /// General I/O error
    IoError,
    /// Invalid configuration file
    InvalidConfig,
    /// Invalid layout file
    InvalidLayout,
    /// Invalid theme file
    InvalidTheme,
    /// Failed to parse keyboard shortcut
    InvalidKeybind,
    /// Failed to serialize / deserialize
    SerializationError,
    /// An IPC connection failed
    IpcError,
    /// A session operation failed
    SessionError,
    /// An OS-level operation failed (fork, exec, etc.)
    OsError,
    /// A plugin operation failed
    PluginError,
};

// ---------------------------------------------------------------------------
// Context helpers for richer error reporting
// ---------------------------------------------------------------------------

/// Describes which subsystem an error originated from.
pub const ErrorSource = enum {
    screen,
    pty,
    plugin,
    client,
    ipc_server,
    stdin_handler,
    async_task,
    pty_writer,
    background_job,
};

/// Optional context attached to an error for diagnostics.
pub const ErrorContext = struct {
    source: ErrorSource,
    message: []const u8 = "",
};

/// Convenience: wrap a ZegError with context.
pub fn withContext(err: ZegError, ctx: ErrorContext) ZegError!void {
    _ = ctx;
    return err;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "zeg utils errors 错误集合非空" {
    // Verify that the error set is non-empty and compiled correctly
    const e: ZegError!void = ZegError.IoError;
    try std.testing.expectError(ZegError.IoError, e);
}

test "zeg utils errors ErrorSource 枚举完整" {
    try std.testing.expectEqual(@as(usize, 9), @typeInfo(ErrorSource).@"enum".field_names.len);
}
