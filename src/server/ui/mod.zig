/// UI — terminal UI rendering (pane frames, status bar, etc.).

// Re-export submodules for external use
pub const components = @import("components/mod.zig");

comptime {
    _ = @import("components/mod.zig");
}
