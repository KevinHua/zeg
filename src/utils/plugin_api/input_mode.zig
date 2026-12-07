/// Plugin API input mode — input mode types for plugins.
///
/// Provides InputModeMessage type and conversion interfaces for plugin input mode operations.

const std = @import("std");
const data = @import("../data.zig");
const InputMode = data.InputMode;

/// Message indicating an input mode change.
pub const InputModeMessage = struct {
    input_mode: InputMode,

    pub fn init(mode: InputMode) InputModeMessage {
        return .{ .input_mode = mode };
    }

    /// Check if this message represents a locked mode.
    pub fn isLocked(self: InputModeMessage) bool {
        return self.input_mode == .locked;
    }

    /// Check if this message represents a normal mode.
    pub fn isNormal(self: InputModeMessage) bool {
        return self.input_mode == .normal;
    }

    /// Check if this message represents a resize mode.
    pub fn isResize(self: InputModeMessage) bool {
        return self.input_mode == .resize;
    }

    /// Check if this message represents a pane mode.
    pub fn isPane(self: InputModeMessage) bool {
        return self.input_mode == .pane;
    }

    /// Check if this message represents a tab mode.
    pub fn isTab(self: InputModeMessage) bool {
        return self.input_mode == .tab;
    }

    /// Check if this message represents a scroll mode.
    pub fn isScroll(self: InputModeMessage) bool {
        return self.input_mode == .scroll;
    }

    /// Check if this message represents a search mode.
    pub fn isSearch(self: InputModeMessage) bool {
        return self.input_mode == .search or self.input_mode == .enter_search;
    }

    /// Check if this message represents a rename mode.
    pub fn isRename(self: InputModeMessage) bool {
        return self.input_mode == .rename_tab or self.input_mode == .rename_pane;
    }

    /// Check if this message represents the session-title prompt.
    pub fn isSessionTitle(self: InputModeMessage) bool {
        return self.input_mode == .session_title;
    }

    /// Check if this message represents a session mode.
    pub fn isSession(self: InputModeMessage) bool {
        return self.input_mode == .session;
    }

    /// Check if this message represents a move mode.
    pub fn isMove(self: InputModeMessage) bool {
        return self.input_mode == .move;
    }

    /// Check if this message represents a prompt mode.
    pub fn isPrompt(self: InputModeMessage) bool {
        return self.input_mode == .prompt;
    }

    /// Check if this message represents a tmux mode.
    pub fn isTmux(self: InputModeMessage) bool {
        return self.input_mode == .tmux;
    }

    /// Get the mode as a string.
    pub fn modeName(self: InputModeMessage) []const u8 {
        return switch (self.input_mode) {
            .normal => "NORMAL",
            .locked => "LOCKED",
            .resize => "RESIZE",
            .pane => "PANE",
            .tab => "TAB",
            .scroll => "SCROLL",
            .enter_search => "ENTER_SEARCH",
            .search => "SEARCH",
            .rename_tab => "RENAME_TAB",
            .rename_pane => "RENAME_PANE",
            .session => "SESSION",
            .move => "MOVE",
            .prompt => "PROMPT",
            .tmux => "TMUX",
            .copy => "COPY",
            .theme => "THEME",
            .session_title => "SESSION_TITLE",
        };
    }
};

// ===========================================================================
// Tests
// ===========================================================================

test "zeg utils plugin_api input_mode InputModeMessage isNormal" {
    const msg = InputModeMessage.init(.normal);
    try std.testing.expect(msg.isNormal());
    try std.testing.expect(!msg.isLocked());
}

test "zeg utils plugin_api input_mode InputModeMessage modeName" {
    const msg = InputModeMessage.init(.resize);
    try std.testing.expectEqualStrings("RESIZE", msg.modeName());
}
