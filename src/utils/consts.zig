/// Zeg program-wide constants.

const std = @import("std");

// ---------------------------------------------------------------------------
// Version and configuration
// ---------------------------------------------------------------------------

pub const VERSION: []const u8 = "0.1.0";

pub const DEFAULT_SCROLL_BUFFER_SIZE: usize = 10_000;

pub const CLIENT_SERVER_CONTRACT_VERSION: usize = 1;

// ---------------------------------------------------------------------------
// Terminal constraints
// ---------------------------------------------------------------------------

pub const MIN_TERMINAL_HEIGHT: usize = 5;
pub const MIN_TERMINAL_WIDTH: usize = 5;

// ---------------------------------------------------------------------------
// Session capacities
// ---------------------------------------------------------------------------

/// Maximum number of top-level tabs in one session.
pub const MAX_TABS: usize = 16;

/// Maximum number of panes in one tab (tiled, hidden stacked and floating
/// panes all count). Fixed-size buffers in the renderer/session code use this
/// as their capacity, so keep it below their stack budget.
pub const MAX_PANES_PER_TAB: usize = 32;

// ---------------------------------------------------------------------------
// Directory / path helpers
// ---------------------------------------------------------------------------

pub fn session_info_cache_file_name(_: []const u8) []const u8 {
    return "session-metadata.kdl";
}

pub fn session_layout_cache_file_name(_: []const u8) []const u8 {
    return "session-layout.kdl";
}

// ---------------------------------------------------------------------------
// Default color values (ANSI / 8-bit palette)
// ---------------------------------------------------------------------------

pub const BLACK: u8 = 0;
pub const RED: u8 = 1;
pub const GREEN: u8 = 2;
pub const YELLOW: u8 = 3;
pub const BLUE: u8 = 4;
pub const MAGENTA: u8 = 5;
pub const CYAN: u8 = 6;
pub const WHITE: u8 = 7;
pub const BRIGHT_BLACK: u8 = 8;
pub const BRIGHT_RED: u8 = 9;
pub const BRIGHT_GREEN: u8 = 10;
pub const BRIGHT_YELLOW: u8 = 11;
pub const BRIGHT_BLUE: u8 = 12;
pub const BRIGHT_MAGENTA: u8 = 13;
pub const BRIGHT_CYAN: u8 = 14;
pub const BRIGHT_WHITE: u8 = 15;

// ---------------------------------------------------------------------------
// Plugin asset list (filled in as plugins are compiled)
// ---------------------------------------------------------------------------

// Placeholder: will be populated when WASM plugins are built
pub const PLUGIN_NAMES: []const []const u8 = &.{
    "compact-bar",
    "status-bar",
    "tab-bar",
    "link",
};
