/// UI — terminal UI rendering (pane frames, status bar, etc.).

const std = @import("std");

// Re-export submodules for external use
pub const components = @import("components/mod.zig");

// Loading indication — tracks plugin loading state.
pub const loading_indication = @import("loading_indication.zig");
pub const LoadingIndication = loading_indication.LoadingIndication;

// Boundaries — Unicode box-drawing characters for pane boundaries.
pub const boundaries = @import("boundaries.zig");
pub const BoundarySymbol = boundaries.BoundarySymbol;
pub const Boundaries = boundaries.Boundaries;

// Pane boundaries frame — renders pane frames with titles, scroll indicators, etc.
pub const pane_boundaries_frame = @import("pane_boundaries_frame.zig");
pub const FrameParams = pane_boundaries_frame.FrameParams;
pub const PaneFrame = pane_boundaries_frame.PaneFrame;

// Pane contents and UI — per-pane rendering orchestrator.
pub const pane_contents_and_ui = @import("pane_contents_and_ui.zig");
pub const PaneContentsAndUi = pane_contents_and_ui.PaneContentsAndUi;

/// UI state tracking.
pub const UiState = struct {
    drawing: bool = false,
    mode_indicator: []const u8 = "NORMAL",
    tab_name: []const u8 = "",
    session_name: []const u8 = "",

    pub fn setMode(self: *UiState, mode: []const u8) void {
        self.mode_indicator = mode;
    }

    pub fn setTabName(self: *UiState, name: []const u8) void {
        self.tab_name = name;
    }

    pub fn setSessionName(self: *UiState, name: []const u8) void {
        self.session_name = name;
    }
};

comptime {
    _ = @import("components/mod.zig");
}

test "zeg server ui UiState 默认值" {
    const us = UiState{};
    try std.testing.expect(!us.drawing);
    try std.testing.expectEqualStrings("NORMAL", us.mode_indicator);
}

test "zeg server ui UiState 状态切换" {
    var us = UiState{};
    us.setMode("INSERT");
    try std.testing.expectEqualStrings("INSERT", us.mode_indicator);
    us.setTabName("tab1");
    try std.testing.expectEqualStrings("tab1", us.tab_name);
}
