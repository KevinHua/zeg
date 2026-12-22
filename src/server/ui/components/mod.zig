/// UI components — status bar, tab bar, pane frames, and other reusable widgets.
///
/// Status bar and tab bar match zeg's default-plugin rendering:
/// mode shortcut tiles with arrow separators, superkey detection,
/// progressive 3-level compaction, and per-mode keybinding hints.
const std = @import("std");
const utils = @import("utils");

// Additional UI components
pub const themes = @import("themes.zig");
pub const text = @import("text.zig");
pub const table = @import("table.zig");
pub const nested_list = @import("nested_list.zig");
pub const ribbon = @import("ribbon.zig");
pub const component_coordinates = @import("component_coordinates.zig");

// Re-export common types
pub const Coordinates = component_coordinates.Coordinates;
pub const isTooWide = component_coordinates.isTooWide;
pub const isTooHigh = component_coordinates.isTooHigh;

// Force test block inclusion from all imported modules (Zig 0.17 requirement)
comptime {
    _ = @import("themes.zig");
    _ = @import("text.zig");
    _ = @import("table.zig");
    _ = @import("nested_list.zig");
    _ = @import("ribbon.zig");
    _ = @import("component_coordinates.zig");
}

// ---------------------------------------------------------------------------
// Active chrome palette — set once per render by the screen thread.
//
// The renderer is single-threaded (one ScreenThread per process), so a
// threadlocal avoids threading a palette parameter through every helper while
// still keeping separate threads independent. `setActivePalette` is called at
// the top of `ScreenThread.renderToBus`; component tests get the default.
// ---------------------------------------------------------------------------

threadlocal var active_palette: themes.Palette = themes.DEFAULT_PALETTE;

/// Select the palette used by the next rendered frame.
pub fn setActivePalette(palette: themes.Palette) void {
    active_palette = palette;
}

/// Separator character between tabs — vertical bar drawn around every tab.
const ACTIVE_SEP: []const u8 = "│";
const MORE_MSG: []const u8 = " ... ";

/// Blank columns kept to the right of a right-aligned status-bar block (the
/// `ALT +` hints and the web sticky-modifier tokens). Without it the last
/// token sits flush against the terminal border, which looks clipped on the
/// web client.
const STATUS_RIGHT_MARGIN: usize = 1;

// ---------------------------------------------------------------------------
// SGR helpers — emit 256-color escape sequences
// ---------------------------------------------------------------------------

fn sgrFgBg(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, fg: u8, bg_color: u8) !void {
    const s = try std.fmt.allocPrint(allocator, "\x1b[38;5;{d};48;5;{d}m", .{ fg, bg_color });
    defer allocator.free(s);
    try buf.appendSlice(allocator, s);
}
fn sgrBg(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, bg_color: u8) !void {
    const s = try std.fmt.allocPrint(allocator, "\x1b[48;5;{d}m", .{bg_color});
    defer allocator.free(s);
    try buf.appendSlice(allocator, s);
}
fn sgrFg(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, fg_color: u8) !void {
    const s = try std.fmt.allocPrint(allocator, "\x1b[38;5;{d}m", .{fg_color});
    defer allocator.free(s);
    try buf.appendSlice(allocator, s);
}
fn sgrBold(buf: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    try buf.appendSlice(allocator, "\x1b[1m");
}
fn sgrBlink(buf: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    try buf.appendSlice(allocator, "\x1b[5m");
}
fn sgrBlinkOff(buf: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    try buf.appendSlice(allocator, "\x1b[25m");
}
fn sgrDim(buf: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    try buf.appendSlice(allocator, "\x1b[2m");
}
fn sgrUndim(buf: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    try buf.appendSlice(allocator, "\x1b[22m");
}
fn sgrReverse(buf: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    try buf.appendSlice(allocator, "\x1b[7m");
}
fn sgrNoReverse(buf: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    try buf.appendSlice(allocator, "\x1b[27m");
}
fn sgrReset(buf: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    try buf.appendSlice(allocator, "\x1b[0m");
}

// ---------------------------------------------------------------------------
// Mode action identifiers — mirrors zeg status-bar KeyAction
// ---------------------------------------------------------------------------

const ModeAction = enum {
    lock,
    unlock,
    pane,
    tab,
    resize,
    search,
    session,
    move_tab,
    tmux,
    theme,
    detach,
    toggle_mouse,
    /// COPY (yank) mode. Only used as the secondary-menu title tile — it is
    /// not a first-line mode tile, but the menu convention is that every
    /// secondary menu starts with its (upper-case) name on the left.
    yank,
    /// The `] SWITCH` hint at the end of the first line: advertises `Ctrl+]`,
    /// which cycles the NORMAL → CTRL → ALT preview. A click does the same.
    switch_menus,

    fn fullText(self: ModeAction) []const u8 {
        return switch (self) {
            .lock => "LOCK",
            .unlock => "LOCKED",
            .pane => "PANE",
            .tab => "TAB",
            .resize => "RESIZE",
            .search => "SEARCH/SCROLL",
            .session => "SESSION",
            .move_tab => "MOVE",
            .tmux => "TMUX",
            .theme => "THEME",
            .detach => "DETACH",
            .toggle_mouse => "MOUSE",
            .yank => "YANK",
            .switch_menus => "SWITCH",
        };
    }

    /// Short form used by the first line once the full name no longer fits.
    ///
    /// Only `SEARCH/SCROLL` has one: dropping `/SCROLL` keeps the tile
    /// readable (`SEARCH`) while freeing eight columns, whereas the two-letter
    /// `shortText()` abbreviations would make the menu cryptic (see
    /// `ModeAction.shortText`, which stays reserved for locked-mode tiles).
    fn compactText(self: ModeAction) []const u8 {
        return switch (self) {
            .search => "SEARCH",
            else => self.fullText(),
        };
    }

    fn shortText(self: ModeAction) []const u8 {
        return switch (self) {
            .lock => "Lo",
            .unlock => "Un",
            .pane => "Pa",
            .tab => "Ta",
            .resize => "Re",
            .search => "SEARCH",
            .session => "Se",
            .move_tab => "Mo",
            .tmux => "Tm",
            .theme => "Th",
            .detach => "Dt",
            .toggle_mouse => "Ms",
            .yank => "YANK",
            .switch_menus => "Sw",
        };
    }

    /// Default single-key shortcut (zeg defaults with Ctrl superkey stripped).
    fn defaultKey(self: ModeAction) []const u8 {
        return switch (self) {
            .lock => "q",
            .unlock => "q",
            .pane => "p",
            .tab => "t",
            .resize => "r",
            .search => "s",
            .session => "o",
            .move_tab => "h",
            .tmux => "b",
            .theme => "y",
            .detach => "q x2",
            .toggle_mouse => "u",
            .yank => "v",
            .switch_menus => "]",
        };
    }

    /// Full key chord bound to this first-line menu action. Used when the
    /// user clicks a mode tile: the click is translated into the same key
    /// event the keyboard would produce, so custom keybindings keep working.
    fn clickKey(self: ModeAction) []const u8 {
        return switch (self) {
            .lock, .unlock => "Ctrl q",
            .pane => "Ctrl p",
            .tab => "Ctrl t",
            // The FLOATING tile shows the visibility toggle (Ctrl+f), not
            // the Alt+f show/hide toggle, matching the rendered shortcut.
            .resize => "Ctrl r",
            .search => "Ctrl s",
            .session => "Ctrl o",
            .move_tab => "Ctrl h",
            .tmux => "Ctrl b",
            .theme => "Ctrl y",
            .detach => "Ctrl q x2",
            .toggle_mouse => "Ctrl u",
            // `v` opens COPY mode from SCROLL; the YANK title tile itself is
            // not clickable, so this is only a fallback.
            .yank => "v",
            // Clicking `] SWITCH` is handled directly by the screen
            // (`MenuTarget.cycle_menu`); this chord is the keyboard fallback.
            .switch_menus => "Ctrl ]",
        };
    }
};

// ---------------------------------------------------------------------------
// Keybinding hint tuples for second line
// ---------------------------------------------------------------------------

const KeyHint = struct {
    long_text: []const u8,
    short_text: []const u8,
    keys: []const u8, // rendered key string like "h/j/k/l" or "Enter"
};

// ---------------------------------------------------------------------------
// Status bar click targets (mouse hit-testing)
// ---------------------------------------------------------------------------

/// What a click on a rendered status-bar segment should do.
pub const MenuTarget = union(enum) {
    /// A key chord to feed through the normal keybinding dispatcher.
    key: []const u8,
    /// Index into `themes.builtin`, selected with the theme picker.
    theme: usize,
    /// The ` CTRL + ` prefix was clicked: expand the left mode menu for a few
    /// seconds, dropping the right-side hints (the screen owns the timeout).
    expand_main: void,
    /// The collapsed `ALT +` token was clicked: expand the global shortcut
    /// hints for a few seconds (the screen owns the timeout).
    expand_alt: void,
    /// The `] SWITCH` tile was clicked: advance the menu preview
    /// (NORMAL -> CTRL -> ALT -> NORMAL), same as `Ctrl+]`.
    cycle_menu: void,
    /// The `q x2 DETACH` tile was clicked: detach immediately. Ctrl+q twice
    /// is a gesture, not a single chord, so it cannot go through `.key`.
    detach: void,
};

/// A clickable span on the status bar (0-based display columns).
pub const MenuHit = struct {
    start: usize,
    end: usize,
    target: MenuTarget,
};

/// Layout of the most recently rendered status-bar menu.
///
/// Rendering records the exact spans it emitted (after compaction/truncation)
/// so mouse hit-testing never has to duplicate the layout algorithm. The
/// structure is intentionally small and fixed-size: status bars have far
/// fewer than 64 clickable segments, and this lives on the screen thread.
pub const MenuLayout = struct {
    pub const max_items = 64;

    items: [max_items]MenuHit = undefined,
    len: usize = 0,
    cols: usize = 0,
    valid: bool = false,

    /// Start a fresh layout for a status bar `cols` wide.
    pub fn clear(self: *MenuLayout, cols: usize) void {
        self.len = 0;
        self.cols = cols;
        self.valid = false;
    }

    /// Record one clickable segment. Segments that overlap existing ones are
    /// ignored (the first/most specific segment wins).
    pub fn add(self: *MenuLayout, start: usize, end: usize, target: MenuTarget) void {
        if (self.len >= max_items or end <= start) return;
        for (self.items[0..self.len]) |existing| {
            if (start < existing.end and end > existing.start) return;
        }
        self.items[self.len] = .{ .start = start, .end = end, .target = target };
        self.len += 1;
    }

    /// Mark the layout as usable for hit-testing.
    pub fn markValid(self: *MenuLayout) void {
        self.valid = true;
    }

    /// Copy another layout into this one.
    pub fn copyFrom(self: *MenuLayout, other: *const MenuLayout) void {
        self.* = other.*;
    }

    /// Append `other`, shifted right by `offset` columns.
    pub fn appendShifted(self: *MenuLayout, other: *const MenuLayout, offset: usize) void {
        for (other.items[0..other.len]) |item| {
            self.add(item.start + offset, item.end + offset, item.target);
        }
    }

    /// Return the clickable segment containing 0-based column `x`.
    pub fn hit(self: *const MenuLayout, x: usize) ?MenuHit {
        if (!self.valid or x >= self.cols) return null;
        for (self.items[0..self.len]) |item| {
            if (x >= item.start and x < item.end) return item;
        }
        return null;
    }
};

/// Click target of a first-line mode tile. The trailing `] SWITCH` hint
/// advances the menu preview directly (like `Ctrl+]`); every other tile
/// injects the key chord it advertises.
fn modeTileTarget(action: ModeAction) MenuTarget {
    return switch (action) {
        .switch_menus => .{ .cycle_menu = {} },
        .detach => .{ .detach = {} },
        else => .{ .key = action.clickKey() },
    };
}

/// Derive the key chord to inject for a rendered second-line hint. Hints may
/// advertise alternatives ("n/r", "h/j/k/l"); clicking uses the first one.
/// Returns null for display-only labels that are not real keybindings.
pub fn clickKeyForHint(keys: []const u8) ?[]const u8 {
    const first = std.mem.sliceTo(keys, '/');
    const trimmed = std.mem.trim(u8, first, " ");
    if (trimmed.len == 0) return null;
    // Locked-mode quit is shown as a gesture, not a single key chord.
    if (std.mem.indexOf(u8, trimmed, " x2") != null) return null;
    return trimmed;
}

// ---------------------------------------------------------------------------
// StatusBar — two-line layout matching zeg status-bar plugin
// ---------------------------------------------------------------------------

/// Labels for the status-bar text-input modes. Shared by the renderer and
/// `inputCursorColumn` so the cursor placement always matches the drawn text.
const RENAME_TAB_LABEL = "Rename Tab: ";
const RENAME_PANE_LABEL = "Rename Pane: ";
/// Label for the PANE menu's `e` export prompt (writes the pane content to a
/// file named here).
const EXPORT_LABEL = "Export to: ";
const SESSION_TITLE_LABEL = "Session Title: ";
const SEARCH_LABEL = " Search Text: ";
const INPUT_HELP_TEXT = "  Enter:confirm  Esc:cancel  Backspace:delete";
/// Frame drawn around every inline input: `[` text cursor-cell `]`.
const INPUT_OPEN = "[";
const INPUT_CLOSE = "]";
const INPUT_FRAME_COLS = INPUT_OPEN.len + 1 + INPUT_CLOSE.len;

/// Render the inline input help (`  Enter:confirm  Esc:cancel  Backspace:delete`)
/// with the key names in the tile-key colour and the descriptions dimmed.
/// Shared by every status-bar text input (rename tab/pane/export, session
/// title and enter-search) so they all look the same. `help` may be a prefix
/// fitted to the available columns; only that prefix is drawn.
fn writeInputHelp(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, help: []const u8) !void {
    const pieces = [_]struct { text: []const u8, is_key: bool }{
        .{ .text = "  ", .is_key = false },
        .{ .text = "Enter", .is_key = true },
        .{ .text = ":confirm  ", .is_key = false },
        .{ .text = "Esc", .is_key = true },
        .{ .text = ":cancel  ", .is_key = false },
        .{ .text = "Backspace", .is_key = true },
        .{ .text = ":delete", .is_key = false },
    };
    var written: usize = 0;
    for (pieces) |piece| {
        if (written >= help.len) break;
        const take = @min(piece.text.len, help.len - written);
        const fg = if (piece.is_key) active_palette.emph0 else active_palette.dim_fg;
        try sgrFgBg(buf, allocator, fg, active_palette.barBg());
        try buf.appendSlice(allocator, piece.text[0..take]);
        written += take;
    }
}

/// One entry of the first-line mode menu.
const ModeTile = struct {
    action: ModeAction,
    /// Render on the alternate (slightly lighter) tile background.
    alternate: bool,
};

/// Status bar component rendering mode shortcut tiles (first line) and
/// mode-specific keybinding hints (second line).
pub const StatusBar = struct {
    mode: []const u8 = "normal",
    tab_name: []const u8 = "",
    session_name: []const u8 = "",
    superkey: []const u8 = "CTRL", // common modifier detected across all mode-switch keys
    /// Web-client sticky modifiers: tapping the CTRL/ALT token in the status
    /// bar arms that modifier for the next on-screen key. Display only — the
    /// browser applies the modifier to its key message and clears it again.
    sticky_ctrl: bool = false,
    sticky_alt: bool = false,
    sticky_shift: bool = false,
    /// Only offered when a web client is attached; native terminals have real
    /// modifier keys and must not see a dead toggle token.
    sticky_modifiers_available: bool = false,
    /// Set for a few seconds after the ` CTRL + ` prefix was clicked or
    /// `Ctrl +` was pressed: the left mode menu keeps its names and gets the
    /// whole line, while the right-side ` ALT + ` hints yield.
    main_expanded: bool = false,
    /// Set for a few seconds after the collapsed `ALT +` token was clicked or
    /// `Alt +` was pressed: the global shortcut hints stay expanded (yielding
    /// mode names first) instead of collapsing back to the token.
    alt_expanded: bool = false,
    rename_input: []const u8 = "", // current input text for rename_tab/rename_pane
    /// True while `rename_input` holds an export file name (PANE menu `e`)
    /// instead of a pane title; changes the inline label to "Export to: ".
    export_input: bool = false,
    search_buffer: []const u8 = "", // current input text for enter_search mode
    has_floating_panes: bool = false, // only show the Pin hint while floating panes are visible
    /// Index of the active built-in theme, highlighted in the `Ctrl+y` picker.
    active_theme: ?usize = null,
    /// Transient status message shown after a clipboard copy (e.g. " Text piped
    /// to external command "). When set it replaces the normal-mode tiles.
    copy_hint: ?[]const u8 = null,
    /// Transient non-copy notice (e.g. "pane limit reached"). Shown with
    /// priority over the mode hints so it is visible in Pane mode too.
    status_hint: ?[]const u8 = null,
    /// Whether pane mouse interaction is enabled; when false the first-line
    /// MOUSE tile is rendered dim. The status bar itself stays clickable so
    /// the tile can always be used to re-enable mouse handling.
    mouse_mode_active: bool = true,
    /// Whether pane frames are currently drawn. When false the PANE menu's
    /// `b Border` hint is dimmed (like the first-line MOUSE tile).
    frames_active: bool = true,
    /// Whether the active tab is synced. When true the TAB menu's `s Sync`
    /// hint is highlighted so the active state is visible at a glance.
    tab_synced: bool = false,
    /// COPY mode: true while a selection is being extended (the user pressed
    /// `v`/`Space`). The `v` hint is then labelled `Selecting` and only its
    /// title is repainted in the secondary-menu title colours (`sel_fg` on
    /// `sel_bg`); the key cell keeps its normal colour and background, so the
    /// tile reports whether the key would extend the current selection or only
    /// start a new one.
    copy_selecting: bool = false,
    /// Flash the secondary-menu title after an unbound key (SGR blink +
    /// inverted title colours). Cleared by the screen's hint timer.
    flash_title: bool = false,
    /// Optional sink populated while rendering. The screen thread stores the
    /// result and uses it to turn status-bar clicks into key chords.
    menu_layout: ?*MenuLayout = null,

    fn hashBool(h: *std.hash.Wyhash, v: bool) void {
        h.update(&[_]u8{@intFromBool(v)});
    }

    fn hashSlice(h: *std.hash.Wyhash, v: []const u8) void {
        h.update(std.mem.asBytes(&v.len));
        h.update(v);
    }

    fn hashOptSlice(h: *std.hash.Wyhash, v: ?[]const u8) void {
        if (v) |s| {
            hashBool(h, true);
            hashSlice(h, s);
        } else {
            hashBool(h, false);
        }
    }

    /// Cheap fingerprint of everything that affects the rendered bar. The
    /// screen uses it to skip re-rendering (and re-allocating) an unchanged
    /// status bar on every frame of a streaming full-screen app.
    pub fn stateHash(self: *const StatusBar, cols: usize) u64 {
        var h = std.hash.Wyhash.init(0);
        hashSlice(&h, self.mode);
        hashSlice(&h, self.tab_name);
        hashSlice(&h, self.session_name);
        hashSlice(&h, self.superkey);
        hashBool(&h, self.sticky_ctrl);
        hashBool(&h, self.sticky_alt);
        hashBool(&h, self.sticky_shift);
        hashBool(&h, self.sticky_modifiers_available);
        hashBool(&h, self.main_expanded);
        hashBool(&h, self.alt_expanded);
        hashSlice(&h, self.rename_input);
        hashBool(&h, self.export_input);
        hashSlice(&h, self.search_buffer);
        hashBool(&h, self.has_floating_panes);
        if (self.active_theme) |t| {
            hashBool(&h, true);
            h.update(std.mem.asBytes(&t));
        } else {
            hashBool(&h, false);
        }
        hashOptSlice(&h, self.copy_hint);
        hashOptSlice(&h, self.status_hint);
        hashBool(&h, self.mouse_mode_active);
        hashBool(&h, self.frames_active);
        hashBool(&h, self.tab_synced);
        hashBool(&h, self.copy_selecting);
        hashBool(&h, self.flash_title);
        h.update(std.mem.asBytes(&cols));
        return h.final();
    }

    /// Publish a completed menu layout to the optional sink.
    fn commitMenuLayout(self: *const StatusBar, layout: *const MenuLayout) void {
        if (self.menu_layout) |out| {
            out.copyFrom(layout);
            out.markValid();
        }
    }

    /// Append the secondary-menu title tile. Normally `sel_fg` on `sel_bg`;
    /// while `flash_title` is set the colours are inverted. The screen toggles
    /// this twice within 800ms so an ignored key is visibly rejected.
    fn appendMenuTitle(self: *const StatusBar, buf: *std.ArrayList(u8), allocator: std.mem.Allocator, title_text: []const u8) !usize {
        const fg = if (self.flash_title) active_palette.sel_bg else active_palette.sel_fg;
        const bg = if (self.flash_title) active_palette.sel_fg else active_palette.sel_bg;
        try sgrFgBg(buf, allocator, fg, bg);
        try sgrBold(buf, allocator);
        try buf.appendSlice(allocator, title_text);
        return title_text.len;
    }

    /// Visual state of a second-line hint:
    ///   * `.normal`  — default styling
    ///   * `.dimmed`  — the toggle is currently off (`b Border` with frames
    ///     hidden), mirroring the first-line `u MOUSE` tile
    ///   * `.active`  — the toggle is currently on (`s Sync` on a synced tab),
    ///     drawn with the selected tile colours
    ///   * `.marked`  — the entry reports a live state by painting its *title*
    ///     with the secondary-menu title colours (`sel_fg` on `sel_bg`): the
    ///     key half keeps the usual tile background and key colour
    const HintState = enum { normal, dimmed, active, marked };

    fn hintState(self: *const StatusBar, hint: KeyHint) HintState {
        if (std.mem.eql(u8, self.mode, "pane") and std.mem.eql(u8, hint.keys, "b")) {
            return if (self.frames_active) .normal else .dimmed;
        }
        if (std.mem.eql(u8, self.mode, "tab") and std.mem.eql(u8, hint.keys, "s")) {
            return if (self.tab_synced) .active else .normal;
        }
        // COPY mode's `v` tile reports the selection state: `Selecting`
        // while a selection is being extended. Only the title takes the
        // selected background; the key `v` stays a normal key cell.
        if (std.mem.eql(u8, self.mode, "copy") and std.mem.eql(u8, hint.keys, "v")) {
            return if (self.copy_selecting) .marked else .normal;
        }
        return .normal;
    }

    /// Label of a second-line hint tile. COPY mode's `v` entry renames itself
    /// to `Selecting` while a selection is being extended (its `hintState` is
    /// `.marked` then); every other hint keeps its label.
    fn hintLabel(self: *const StatusBar, hint: KeyHint, short: bool) []const u8 {
        if (std.mem.eql(u8, self.mode, "copy") and std.mem.eql(u8, hint.keys, "v") and self.copy_selecting) {
            return "Selecting";
        }
        return if (short) hint.short_text else hint.long_text;
    }

    /// Background of the key half of the `index`-th second-line hint tile.
    /// Only fully active toggles (`s Sync`) take the selected colour; a
    /// `.marked` entry keeps its usual striped tile background here so the
    /// mark stays on the title alone.
    fn hintTileBg(hint_style: HintState, index: usize) u8 {
        if (hint_style == .active) return active_palette.sel_bg;
        return active_palette.barTileBg(index % 2 == 1);
    }

    /// Background of the title half of the `index`-th hint tile (` marked`
    /// paints it with the selected colour — the same background the secondary
    /// menu title uses; every other state keeps the tile background).
    fn hintLabelBg(hint_style: HintState, index: usize) u8 {
        if (hint_style == .marked) return active_palette.sel_bg;
        return hintTileBg(hint_style, index);
    }

    /// Get the ordered list of mode shortcut tiles for the first line.
    /// `Ctrl+y` opens the THEME picker; the rest match zeg's first_line().
    /// First-line mode tiles, ending with the SESSION menu. The QUIT tile is
    /// intentionally omitted (its Ctrl+Q key is now the lock toggle; quitting
    /// is offered as `q QUIT` inside the SESSION menu); the `quit` action/CLI
    /// still exist. There is no FLOATING tile: floating panes are managed
    /// through the `ALT +` hints (`f FLOATING` + `a ARRANGE`), and Ctrl+f is
    /// fullscreen, so the CTRL menu stays shorter.
    fn modeTiles(self: *const StatusBar) [11]ModeTile {
        return .{
            .{ .action = if (std.mem.eql(u8, self.mode, "locked")) .unlock else .lock, .alternate = false },
            .{ .action = .pane, .alternate = true },
            .{ .action = .tab, .alternate = false },
            // SEARCH/SCROLL takes the alternate colour: the flag now strictly
            // alternates over the whole row (F T F T ...), so neighbouring
            // tiles never share a background.
            .{ .action = .search, .alternate = true },
            .{ .action = .resize, .alternate = false },
            .{ .action = .move_tab, .alternate = true },
            .{ .action = .theme, .alternate = false },
            .{ .action = .toggle_mouse, .alternate = true },
            .{ .action = .detach, .alternate = false },
            .{ .action = .session, .alternate = true },
            // `] SWITCH`: advertises `Ctrl+]` (cycle NORMAL → CTRL → ALT).
            // Rendered after SESSION and the first name to be given up, so a
            // narrow bar keeps at least ` ] `.
            .{ .action = .switch_menus, .alternate = false },
        };
    }

    /// First-line tiles that lose their label early when the bar narrows, in
    /// the order the labels are dropped. The `] SWITCH` hint gives up its
    /// label first, then RESIZE, MOVE, THEME, MOUSE and DETACH drop theirs;
    /// every tile keeps its key (and click target) but degrades to ` key `.
    /// LOCK, PANE, TAB, SEARCH/SCROLL and SESSION keep their names longer.
    /// Keeping every key visible outranks every label, and the
    /// right-side `ALT +` hints are only dropped after all labels are gone.
    const EARLY_HIDDEN_NAMES = [_]ModeAction{ .switch_menus, .resize, .move_tab, .theme, .toggle_mouse, .detach };

    /// `hidesName` level that drops every label, including the five in
    /// `EARLY_HIDDEN_NAMES` below the LOCK/PANE/TAB/SEARCH/SESSION group.
    const HIDE_ALL_NAMES = EARLY_HIDDEN_NAMES.len + 1;

    /// Whether `action` renders without its label at this compaction level:
    /// `0` keeps the first-line names, `1..5` drop the first N entries of
    /// `EARLY_HIDDEN_NAMES`, and `HIDE_ALL_NAMES` drops every label.
    fn hidesName(action: ModeAction, hidden: usize) bool {
        if (hidden >= HIDE_ALL_NAMES) return true;
        for (EARLY_HIDDEN_NAMES[0..@min(hidden, EARLY_HIDDEN_NAMES.len)]) |dropped| {
            if (dropped == action) return true;
        }
        return false;
    }

    /// Which ModeAction matches the current mode (for highlighting).
    fn currentAction(self: *const StatusBar) ?ModeAction {
        if (std.mem.eql(u8, self.mode, "locked")) return .unlock;
        if (std.mem.eql(u8, self.mode, "pane") or std.mem.eql(u8, self.mode, "rename_pane")) return .pane;
        if (std.mem.eql(u8, self.mode, "tab") or std.mem.eql(u8, self.mode, "rename_tab")) return .tab;
        if (std.mem.eql(u8, self.mode, "resize")) return .resize;
        if (std.mem.eql(u8, self.mode, "move")) return .move_tab;
        if (std.mem.eql(u8, self.mode, "scroll") or std.mem.eql(u8, self.mode, "enter_search") or std.mem.eql(u8, self.mode, "search")) return .search;
        if (std.mem.eql(u8, self.mode, "session")) return .session;
        if (std.mem.eql(u8, self.mode, "tmux")) return .tmux;
        if (std.mem.eql(u8, self.mode, "theme")) return .theme;
        // COPY mode's secondary menu is titled `YANK` on the left.
        if (std.mem.eql(u8, self.mode, "copy")) return .yank;
        return null;
    }

    fn isLocked(self: *const StatusBar) bool {
        return std.mem.eql(u8, self.mode, "locked");
    }

    fn isTmux(self: *const StatusBar) bool {
        return std.mem.eql(u8, self.mode, "tmux");
    }

    // ---- First-line tile rendering (keys outrank labels) ----

    /// Draw a `│` separator between status-bar segments.
    ///
    /// Both the leading and trailing separator of a segment use the chrome
    /// foreground on the chrome background, so the marks on either side of a
    /// tile look identical. Previously the trailing separator reused the
    /// tile's own background while the leading one did not, which inverted the
    /// trailing mark and read as a hole/extra line after the tile text.
    fn writeSegmentSeparator(buf: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
        try sgrFgBg(buf, allocator, active_palette.fg, active_palette.barBg());
        try buf.appendSlice(allocator, ACTIVE_SEP);
    }

    /// Render a keybinding-hint tile (` <key> <label> `) matching the styling
    /// used by `renderSecondLine`. Returns the number of columns written.
    fn writeKeyHintTile(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, key: []const u8, label: []const u8) !usize {
        var len: usize = 0;
        // " " before key
        try sgrFgBg(buf, allocator, active_palette.fg, active_palette.barTileBg(false));
        try sgrBold(buf, allocator);
        try buf.appendSlice(allocator, " ");
        len += 1;
        // <key> in emph on tile bg
        try sgrFgBg(buf, allocator, active_palette.emph0, active_palette.barTileBg(false));
        try sgrBold(buf, allocator);
        try buf.appendSlice(allocator, key);
        len += key.len;
        // " <label> " in fg on tile bg
        try sgrFgBg(buf, allocator, active_palette.fg, active_palette.barTileBg(false));
        try sgrBold(buf, allocator);
        const label_str = try std.fmt.allocPrint(allocator, " {s} ", .{label});
        defer allocator.free(label_str);
        try buf.appendSlice(allocator, label_str);
        len += label_str.len;
        return len;
    }

    /// Long tile: ` <key> MODE ` with arrow separators. `compact_name` picks
    /// the tile's short form (`SEARCH` for the combined menu) instead of the
    /// full name.
    fn writeLongTile(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, action: ModeAction, selected: bool, alternate: bool, superkey: []const u8, first: bool, hint_dim: bool, compact_name: bool) !usize {
        _ = first;
        _ = superkey;
        const label = if (compact_name) action.compactText() else action.fullText();
        return writeNamedTile(buf, allocator, action, label, selected, alternate, hint_dim);
    }

    /// Named tile: ` <key> <label> ` with arrow separators.
    fn writeNamedTile(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, action: ModeAction, label: []const u8, selected: bool, alternate: bool, hint_dim: bool) !usize {
        var len: usize = 0;
        const key = action.defaultKey();

        // Tile body
        const tile_bg: u8 = if (selected) active_palette.sel_bg else active_palette.barTileBg(alternate);
        const tile_fg: u8 = if (selected) active_palette.sel_fg else active_palette.fg;
        const key_fg: u8 = if (selected) active_palette.sel_fg else active_palette.emph0;

        // " "
        try sgrFgBg(buf, allocator, tile_fg, tile_bg);
        try sgrBold(buf, allocator);
        try buf.appendSlice(allocator, " ");
        len += 1;

        // key
        try sgrFgBg(buf, allocator, key_fg, tile_bg);
        try sgrBold(buf, allocator);
        try buf.appendSlice(allocator, key);
        len += key.len;

        // " "
        try sgrFgBg(buf, allocator, tile_fg, tile_bg);
        try sgrBold(buf, allocator);
        try buf.appendSlice(allocator, " ");
        len += 1;

        // LABEL
        try sgrFgBg(buf, allocator, if (hint_dim) active_palette.dim_fg else tile_fg, tile_bg);
        try sgrBold(buf, allocator);
        const label_str = try std.fmt.allocPrint(allocator, "{s} ", .{label});
        defer allocator.free(label_str);
        try buf.appendSlice(allocator, label_str);
        len += label.len + 1;

        // Arrow separator after (always shown)
        try writeSegmentSeparator(buf, allocator);
        len += 1;

        return len;
    }

    /// Short tile: just ` key ` with arrow separators.
    fn writeShortTile(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, action: ModeAction, selected: bool, alternate: bool, superkey: []const u8, first: bool) !usize {
        _ = first;
        _ = superkey;
        var len: usize = 0;
        const key = action.defaultKey();

        const tile_bg: u8 = if (selected) active_palette.sel_bg else active_palette.barTileBg(alternate);
        const key_fg: u8 = if (selected) active_palette.sel_fg else active_palette.emph0;

        // " key "
        try sgrFgBg(buf, allocator, key_fg, tile_bg);
        try sgrBold(buf, allocator);
        const short_str = try std.fmt.allocPrint(allocator, " {s} ", .{key});
        defer allocator.free(short_str);
        try buf.appendSlice(allocator, short_str);
        len += key.len + 2;

        // Arrow after
        try writeSegmentSeparator(buf, allocator);
        len += 1;

        return len;
    }

    /// Render the key-only (` key │`) mode menu into `trial`, stopping before
    /// the first tile that would not fit in `max_width`. Returns the written
    /// width and whether tiles had to be left out.
    fn writeShortMenu(
        self: *const StatusBar,
        trial: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
        max_width: usize,
        current: ?ModeAction,
        is_tmux: bool,
        variant: *MenuLayout,
    ) !struct { len: usize, truncated: bool } {
        var len: usize = 0;
        if (self.superkey.len > 0 and !is_tmux) {
            // Same highlight as the untruncated menu (see renderModeTiles):
            // this key-only path is what narrow phone bars use, and the
            // prefix must still light up there when CTRL is armed.
            const prefix_active = self.sticky_ctrl or self.main_expanded;
            const prefix_fg = if (prefix_active) active_palette.sel_fg else active_palette.emph0;
            const prefix_bg = if (prefix_active) active_palette.sel_bg else active_palette.barBg();
            try sgrFgBg(trial, allocator, prefix_fg, prefix_bg);
            try sgrBold(trial, allocator);
            const prefix = try std.fmt.allocPrint(allocator, " {s} + ", .{self.superkey});
            defer allocator.free(prefix);
            try trial.appendSlice(allocator, prefix);
            // The superkey prefix is clickable too: it expands the left mode
            // menu even when the bar is truncated to keys only.
            variant.add(0, prefix.len, .{ .expand_main = {} });
            len += prefix.len;
            // separator to first tile
            try writeSegmentSeparator(trial, allocator);
            len += 1;
        }

        const locked = self.isLocked();
        const tiles = self.modeTiles();
        // The trailing `] SWITCH` hint must survive truncation: reserve its
        // ` ] │` columns and write it after the other keys (at least the `]`
        // letter stays visible on the narrowest bars).
        //
        // Web clients have no CTRL/ALT preview to switch to (their bar always
        // carries the ` ALT +│ SHIFT +│ TAB│ ESC` action tokens), so the tile is
        // not drawn there — the `CycleStatusMenu` action is ignored by the
        // screen for them as well.
        const show_switch_hint = !locked and !self.sticky_modifiers_available;
        const hint_reserve: usize = blk: {
            if (!show_switch_hint) break :blk 0;
            const width = ModeAction.switch_menus.defaultKey().len + 3; // " key " + separator
            if (len + width > max_width) break :blk 0;
            break :blk width;
        };
        var truncated = false;
        for (tiles, 0..) |t, i| {
            if (t.action == .switch_menus) continue;
            if (locked and i > 0) {
                // Disabled tile — dimmed mode abbreviation, no separator.
                const piece_len = t.action.shortText().len + 2;
                if (len + piece_len > max_width) {
                    truncated = true;
                    break;
                }
                const tile_bg = active_palette.barTileBg(t.alternate);
                try sgrFgBg(trial, allocator, active_palette.dim_fg, tile_bg);
                const disabled_str = try std.fmt.allocPrint(allocator, " {s} ", .{t.action.shortText()});
                defer allocator.free(disabled_str);
                try trial.appendSlice(allocator, disabled_str);
                len += piece_len;
                continue;
            }

            // ` key ` plus the trailing separator (leaving the `]` hint room).
            if (len + t.action.defaultKey().len + 3 + hint_reserve > max_width) {
                truncated = true;
                break;
            }
            const selected = if (current) |c| c == t.action else false;
            const tile_start = len;
            const len1 = try writeShortTile(trial, allocator, t.action, selected, t.alternate, self.superkey, i == 0);
            variant.add(tile_start, len + len1 - 1, modeTileTarget(t.action));
            len += len1;
        }

        // Always append the `] SWITCH` hint when it fits (reserved above).
        if (show_switch_hint) {
            if (hint_reserve > 0) {
                const selected = if (current) |c| c == .switch_menus else false;
                const tile_start = len;
                const len1 = try writeShortTile(trial, allocator, .switch_menus, selected, false, self.superkey, false);
                variant.add(tile_start, len + len1 - 1, modeTileTarget(.switch_menus));
                len += len1;
            } else {
                truncated = true;
            }
        }

        if (is_tmux) {
            if (len + ModeAction.tmux.defaultKey().len + 3 <= max_width) {
                const tile_start = len;
                const len1 = try writeShortTile(trial, allocator, .tmux, true, false, self.superkey, false);
                variant.add(tile_start, len + len1 - 1, modeTileTarget(.tmux));
                len += len1;
            } else {
                truncated = true;
            }
        }

        return .{ .len = len, .truncated = truncated };
    }

    /// Write the superkey prefix plus `tiles` with the requested label
    /// visibility. Returns the number of display columns written and records
    /// click targets in `variant`; it does not check whether the result fits.
    fn renderModeTiles(
        self: *const StatusBar,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
        tiles: []const ModeTile,
        hidden: usize,
        compact_names: bool,
        current: ?ModeAction,
        locked: bool,
        is_tmux: bool,
        variant: *MenuLayout,
    ) !usize {
        var len: usize = 0;
        if (self.superkey.len > 0 and !is_tmux) {
            // Superkey prefix: " Ctrl + ". Highlighted while the web client
            // has armed Ctrl from the status bar, or while the menu is
            // expanded via the prefix / `Ctrl +`.
            const prefix_active = self.sticky_ctrl or self.main_expanded;
            const prefix_fg = if (prefix_active) active_palette.sel_fg else active_palette.emph0;
            const prefix_bg = if (prefix_active) active_palette.sel_bg else active_palette.barBg();
            try sgrFgBg(out, allocator, prefix_fg, prefix_bg);
            try sgrBold(out, allocator);
            const prefix = try std.fmt.allocPrint(allocator, " {s} + ", .{self.superkey});
            defer allocator.free(prefix);
            try out.appendSlice(allocator, prefix);
            // Clicking the superkey prefix expands the left mode menu (the
            // right-side hints yield), mirroring `Ctrl +`.
            variant.add(0, prefix.len, .{ .expand_main = {} });
            len += prefix.len;
            // separator to first tile
            try writeSegmentSeparator(out, allocator);
            len += 1;
        }

        for (tiles, 0..) |t, i| {
            // Web clients always show the ALT/SHIFT/TAB/ESC action tokens and
            // have no CTRL/ALT preview to switch to: the `] SWITCH` tile is
            // dropped for them (the screen also ignores the action).
            if (t.action == .switch_menus and self.sticky_modifiers_available) continue;
            // In locked mode all tiles but the first are disabled (dimmed).
            if (locked and i > 0) {
                const tile_bg = active_palette.barTileBg(t.alternate);
                try sgrFgBg(out, allocator, active_palette.dim_fg, tile_bg);
                const disabled_str = try std.fmt.allocPrint(allocator, " {s} ", .{t.action.shortText()});
                defer allocator.free(disabled_str);
                try out.appendSlice(allocator, disabled_str);
                len += disabled_str.len;
                continue;
            }

            const selected = if (current) |c| c == t.action else false;
            const hint_dim = t.action == .toggle_mouse and !self.mouse_mode_active;
            const tile_start = len;
            // Degrading a tile to its key keeps the shortcut (and the click
            // target) visible while giving up the name.
            const len1 = if (hidesName(t.action, hidden))
                try writeShortTile(out, allocator, t.action, selected, t.alternate, self.superkey, i == 0)
            else
                try writeLongTile(out, allocator, t.action, selected, t.alternate, self.superkey, i == 0, hint_dim, compact_names);
            // The trailing separator is not part of the clickable tile.
            variant.add(tile_start, len + len1 - 1, modeTileTarget(t.action));
            len += len1;
        }

        // Add Tmux tile if in tmux mode
        if (is_tmux) {
            const tile_start = len;
            const len1 = if (hidesName(.tmux, hidden))
                try writeShortTile(out, allocator, .tmux, true, false, self.superkey, false)
            else
                try writeLongTile(out, allocator, .tmux, true, false, self.superkey, false, false, compact_names);
            variant.add(tile_start, len + len1 - 1, modeTileTarget(.tmux));
            len += len1;
        }

        return len;
    }

    /// Right-side `ALT +` hint form. `.token` is the collapsed ` ALT + `
    /// affordance: it gives up the `p/t/f/a/CTRL+f` hints to keep the left
    /// mode names visible; clicking it expands the hints again for a few
    /// seconds (see `StatusBar.alt_expanded`).
    const HintStyle = enum { full, compact, token, none };

    /// Mode-name form of the left menu. `.compact` drops the `/SCROLL` half of
    /// the combined `SEARCH/SCROLL` tile (see `ModeAction.compactText`); every
    /// other tile keeps its full name.
    const NameStyle = enum { full, compact };

    /// One rung of the first-line compaction ladder.
    const Step = struct { hidden: usize, hints: HintStyle, names: NameStyle };

    /// Ladder used while the `ALT +` block is collapsed (the normal state).
    /// The left mode names outrank the expanded ALT hints: once the two no
    /// longer share the line, the ALT block collapses to its 7-column token
    /// before the mode names start disappearing.
    const COLLAPSED_STEPS = [_]Step{
        .{ .hidden = 0, .hints = .full, .names = .full },
        .{ .hidden = 0, .hints = .compact, .names = .full },
        .{ .hidden = 0, .hints = .compact, .names = .compact },
        // Collapsing ALT buys the names back: the token is 7 columns, the
        // label-less hints are 32.
        .{ .hidden = 0, .hints = .token, .names = .full },
        .{ .hidden = 0, .hints = .token, .names = .compact },
        .{ .hidden = 1, .hints = .token, .names = .compact },
        .{ .hidden = 2, .hints = .token, .names = .compact },
        .{ .hidden = 3, .hints = .token, .names = .compact },
        .{ .hidden = 4, .hints = .token, .names = .compact },
        .{ .hidden = 5, .hints = .token, .names = .compact },
        .{ .hidden = 6, .hints = .token, .names = .compact },
        // No mode name left: expand the ALT hints again before dropping them.
        .{ .hidden = HIDE_ALL_NAMES, .hints = .compact, .names = .compact },
        .{ .hidden = HIDE_ALL_NAMES, .hints = .token, .names = .compact },
        .{ .hidden = HIDE_ALL_NAMES, .hints = .none, .names = .compact },
    };

    /// Ladder used for a few seconds after the ` CTRL + ` prefix (or
    /// `Ctrl +`) expanded the left menu: the right-side block is dropped, so
    /// the mode menu gets the whole line and keeps its names as long as they
    /// fit (full names first, then the short `SEARCH` form).
    const MAIN_STEPS = [_]Step{
        .{ .hidden = 0, .hints = .none, .names = .full },
        .{ .hidden = 0, .hints = .none, .names = .compact },
        .{ .hidden = 1, .hints = .none, .names = .compact },
        .{ .hidden = 2, .hints = .none, .names = .compact },
        .{ .hidden = 3, .hints = .none, .names = .compact },
        .{ .hidden = 4, .hints = .none, .names = .compact },
        .{ .hidden = 5, .hints = .none, .names = .compact },
        .{ .hidden = 6, .hints = .none, .names = .compact },
        .{ .hidden = HIDE_ALL_NAMES, .hints = .none, .names = .compact },
    };

    /// Ladder used for a few seconds after `Alt +` / `Ctrl ]` previewed the
    /// right-hand hints (or the collapsed `ALT +` token was clicked): the
    /// hints get the line and the mode names/keys yield.
    ///
    /// The labelled hint form outranks every left-side label: the left menu
    /// gives up its names one by one, then all of them, before the right block
    /// degrades to `p | t | f | a | CTRL+f`. That keeps names such as
    /// `f FLOATING` visible on an 80-column terminal, where the labelled block
    /// (62 columns) plus the full `CTRL` menu never fits. The key-only hint
    /// form is only tried by the width-priority fallback in `renderFirstLine`,
    /// after the labelled block next to the key-only left menu failed as well.
    const EXPANDED_STEPS = [_]Step{
        .{ .hidden = 0, .hints = .full, .names = .full },
        .{ .hidden = 0, .hints = .full, .names = .compact },
        .{ .hidden = 1, .hints = .full, .names = .compact },
        .{ .hidden = 2, .hints = .full, .names = .compact },
        .{ .hidden = 3, .hints = .full, .names = .compact },
        .{ .hidden = 4, .hints = .full, .names = .compact },
        .{ .hidden = 5, .hints = .full, .names = .compact },
        .{ .hidden = 6, .hints = .full, .names = .compact },
        .{ .hidden = HIDE_ALL_NAMES, .hints = .full, .names = .compact },
    };

    /// Render the first line: superkey prefix + mode shortcut tiles, with the
    /// `ALT +` global hints right-aligned when there is room.
    ///
    /// Compaction ladder. Every shortcut (the CTRL mode keys *and* the ALT
    /// hints) outranks every label, but the left mode names outrank the
    /// expanded ALT hints. The bar gives up text in this order:
    ///   1. full CTRL names + fully labelled `ALT +` hints
    ///   2. full CTRL names + label-less `ALT +` hints
    ///   3. label-less ALT hints; the combined tile shortens to `s SEARCH`
    ///      (`SEARCH/SCROLL` is the only name long enough to deserve a short
    ///      form), every other name stays full
    ///   4. collapse the ALT block to ` ALT + `: the full CTRL names come back,
    ///      then the short `SEARCH` form
    ///   5. keep the ALT block collapsed while the `] SWITCH` hint loses its
    ///      label first, then RESIZE, MOVE, THEME, MOUSE and DETACH one at a
    ///      time, in that order (keys stay, click targets unchanged)
    ///   6. every CTRL tile is key-only (ALT still collapsed)
    ///   7. expand the ALT hints again once no name is left (label-less hints
    ///      first, then the token, then drop it: all CTRL keys stay visible)
    /// Below that the key-only menu is truncated to the width and, finally,
    /// only the superkey prefix remains.
    ///
    /// The two transient expansions flip the ladder for a few seconds:
    ///   - `main_expanded` (a click on ` CTRL + ` or `Ctrl +`) drops the whole
    ///     right side and renders the left menu as large as the line allows
    ///     (`MAIN_STEPS`), so its names come back;
    ///   - `alt_expanded` (a click on ` ALT + `, `Alt +` or `Ctrl ]`) keeps
    ///     the right hints and makes the mode names/keys yield instead, so the
    ///     requested shortcuts are shown whenever the line allows it
    ///     (`EXPANDED_STEPS`). The right block owns the line: its labelled
    ///     form is preferred over its key-only form, and the left `CTRL` menu
    ///     is truncated to the columns that remain.
    ///
    /// Returns rendered string and its display width.
    fn renderFirstLine(self: *const StatusBar, buf: *std.ArrayList(u8), allocator: std.mem.Allocator, max_width: usize) !usize {
        const current = self.currentAction();
        const locked = self.isLocked();
        // Web clients get the sticky action tokens in the normal bar too (see
        // renderWebNormalLine): the same ALT/SHIFT/TAB/ESC taps as the locked
        // bar, kept in place no matter what the left menu does.
        if (self.sticky_modifiers_available and !locked) {
            return self.renderWebNormalLine(buf, allocator, max_width);
        }
        const is_tmux = self.isTmux();
        const has_super = self.superkey.len > 0;

        const full_tiles = self.modeTiles();
        const steps: []const Step = if (self.main_expanded)
            &MAIN_STEPS
        else if (self.alt_expanded)
            &EXPANDED_STEPS
        else
            &COLLAPSED_STEPS;

        var trial = std.ArrayList(u8).empty;
        defer trial.deinit(allocator);
        var trial_len: usize = 0;
        var variant = MenuLayout{};
        variant.clear(max_width);

        var right_full = std.ArrayList(u8).empty;
        defer right_full.deinit(allocator);
        var right_compact = std.ArrayList(u8).empty;
        defer right_compact.deinit(allocator);
        var alt_token = std.ArrayList(u8).empty;
        defer alt_token.deinit(allocator);
        var right_full_layout = MenuLayout{};
        right_full_layout.clear(max_width);
        var right_compact_layout = MenuLayout{};
        right_compact_layout.clear(max_width);
        // The collapsed toggle is one clickable unit (`expand_alt`).
        var alt_token_layout = MenuLayout{};
        alt_token_layout.clear(max_width);

        // The ALT block does not depend on the left menu, so build every form
        // once. Rendering them inside the step loop would append a fresh copy
        // for every failed step, making the line wrap into several rows with
        // duplicated shortcuts.
        const right_full_len: usize = if (locked) 0 else try self.renderGlobalShortcutHints(&right_full, allocator, false, &right_full_layout);
        const right_compact_len: usize = if (locked) 0 else try self.renderGlobalShortcutHints(&right_compact, allocator, true, &right_compact_layout);
        const alt_token_len: usize = if (locked) 0 else try self.renderStickyAltToken(&alt_token, allocator, &alt_token_layout);

        for (steps) |step| {
            trial.clearRetainingCapacity();
            trial_len = 0;
            variant.clear(max_width);
            trial_len = try self.renderModeTiles(&trial, allocator, &full_tiles, step.hidden, step.names == .compact, current, locked, is_tmux, &variant);
            if (trial_len > max_width) continue;

            // Locked mode replaces the whole status bar; it never shows hints.
            if (locked or step.hints == .none) {
                self.commitMenuLayout(&variant);
                try buf.appendSlice(allocator, trial.items);
                return trial_len;
            }

            const right_items: []const u8 = switch (step.hints) {
                .full => right_full.items,
                .compact => right_compact.items,
                .token => alt_token.items,
                .none => unreachable,
            };
            const right_len: usize = switch (step.hints) {
                .full => right_full_len,
                .compact => right_compact_len,
                .token => alt_token_len,
                .none => unreachable,
            };
            const right_layout: *const MenuLayout = switch (step.hints) {
                .full => &right_full_layout,
                .compact => &right_compact_layout,
                .token => &alt_token_layout,
                .none => unreachable,
            };
            if (right_len > 0 and trial_len + 2 + right_len <= max_width) {
                return self.finishFirstLine(buf, allocator, trial.items, trial_len, max_width, right_items, right_len, &variant, right_layout);
            }
        }

        // ---- Last resort ----
        // The user explicitly asked for the hints (`Alt +`, `Ctrl ]` or a
        // click on the collapsed token): the right block owns the line. Its
        // labelled form is tried before the key-only form, and only the
        // remaining columns are handed to the key-only `CTRL` menu. This keeps
        // `p PANE | t TAB | f FLOATING | a ARRANGE | CTRL+f NEW` readable on
        // narrow terminals instead of silently degrading it to bare keys.
        if (self.alt_expanded and !self.main_expanded) {
            const hint_forms = [_]struct { items: []const u8, len: usize, layout: *const MenuLayout }{
                .{ .items = right_full.items, .len = right_full_len, .layout = &right_full_layout },
                .{ .items = right_compact.items, .len = right_compact_len, .layout = &right_compact_layout },
            };
            for (hint_forms) |form| {
                if (form.len == 0 or max_width <= form.len + 2) continue;
                const menu_width = max_width - form.len - 2;
                trial.clearRetainingCapacity();
                trial_len = 0;
                variant.clear(max_width);
                trial_len = (try self.writeShortMenu(&trial, allocator, menu_width, current, is_tmux, &variant)).len;
                if (trial_len > menu_width) continue;
                return self.finishFirstLine(buf, allocator, trial.items, trial_len, max_width, form.items, form.len, &variant, form.layout);
            }
        }

        // Even the all-keys menu does not fit here. The mode menu outranks the
        // right-aligned hints, so the remaining space goes to as many mode
        // keys as fit; the collapsed ` ALT + ` token keeps the hints reachable
        // (a click expands them) while it fits.
        trial.clearRetainingCapacity();
        trial_len = 0;
        variant.clear(max_width);
        // The token only keeps its room when at least one mode key still fits
        // next to it: the mode keys outrank the collapsed hints.
        const prefix_cols: usize = if (self.superkey.len > 0) self.superkey.len + 5 else 0;
        const min_menu_cols: usize = prefix_cols + 4; // ` key ` + separator
        const reserve: usize = if (!self.main_expanded and alt_token_len > 0 and max_width >= alt_token_len + 2 + min_menu_cols) alt_token_len + 2 else 0;
        const menu_width = max_width - reserve;
        trial_len = (try self.writeShortMenu(&trial, allocator, menu_width, current, is_tmux, &variant)).len;
        if (trial_len <= menu_width) {
            if (reserve > 0) {
                return self.finishFirstLine(buf, allocator, trial.items, trial_len, max_width, alt_token.items, alt_token_len, &variant, &alt_token_layout);
            }
            self.commitMenuLayout(&variant);
            try buf.appendSlice(allocator, trial.items);
            return trial_len;
        }

        // ---- Bare bones: not even one key fits, show just the superkey ----
        trial.clearRetainingCapacity();
        trial_len = 0;
        variant.clear(max_width);

        const bare_label = if (has_super) self.superkey else self.mode;
        if (max_width >= 3 and bare_label.len > 0) {
            const bare_active = self.sticky_ctrl or self.main_expanded;
            const bare_fg = if (bare_active) active_palette.sel_fg else active_palette.emph0;
            const bare_bg = if (bare_active) active_palette.sel_bg else active_palette.barBg();
            try sgrFgBg(&trial, allocator, bare_fg, bare_bg);
            try sgrBold(&trial, allocator);
            const mode_len = @min(bare_label.len, max_width - 2);
            const bare = try std.fmt.allocPrint(allocator, " {s} ", .{bare_label[0..mode_len]});
            defer allocator.free(bare);
            try trial.appendSlice(allocator, bare);
            trial_len += bare.len;
        } else if (max_width >= 1) {
            try sgrFgBg(&trial, allocator, active_palette.fg, active_palette.barBg());
            try trial.appendSlice(allocator, " ");
            trial_len += 1;
        }

        self.commitMenuLayout(&variant);
        try buf.appendSlice(allocator, trial.items);
        return trial_len;
    }

    /// Normal-mode bar for a web client: the mode tiles on the left, the sticky
    /// ` ALT +│ SHIFT +│ TAB│ ESC` actions right-aligned.
    ///
    /// The tokens own their columns: the left menu is fitted into what remains,
    /// and tapping ` CTRL + ` expands nothing here (the old desktop behaviour
    /// dropped the right side entirely, which on a phone looked like the
    /// tokens had vanished). Narrow bars drop ALT first, then SHIFT; TAB and
    /// ESC stay longest because a soft keyboard cannot type either.
    fn renderWebNormalLine(self: *const StatusBar, buf: *std.ArrayList(u8), allocator: std.mem.Allocator, max_width: usize) !usize {
        const current = self.currentAction();
        const is_tmux = self.isTmux();
        const full_tiles = self.modeTiles();

        const TokenSet = struct { alt: bool, shift: bool, tab: bool, esc: bool, len: usize };
        const alt_text = " ALT +";
        const shift_text = " SHIFT +";
        const tab_text = " TAB";
        const esc_text = " ESC";
        const sep: usize = 1;
        const sets = [_]TokenSet{
            .{ .alt = true, .shift = true, .tab = true, .esc = true, .len = alt_text.len + shift_text.len + tab_text.len + esc_text.len + 3 * sep },
            .{ .alt = false, .shift = true, .tab = true, .esc = true, .len = shift_text.len + tab_text.len + esc_text.len + 2 * sep },
            .{ .alt = false, .shift = false, .tab = true, .esc = true, .len = tab_text.len + esc_text.len + sep },
            .{ .alt = false, .shift = false, .tab = false, .esc = true, .len = esc_text.len },
        };

        // Leave room for at least the superkey prefix and one mode key, so the
        // tokens never crowd the menu out completely.
        const prefix_cols: usize = if (self.superkey.len > 0) self.superkey.len + 5 else 0;
        const min_menu_cols: usize = prefix_cols + 4;

        var chosen: ?TokenSet = null;
        for (sets) |set| {
            if (max_width <= set.len + 2) continue;
            if (max_width - set.len - 2 >= min_menu_cols) {
                chosen = set;
                break;
            }
        }

        const tokens_len: usize = if (chosen) |c| c.len else 0;
        const menu_width = max_width - tokens_len - (if (chosen != null) @as(usize, 2) else 0);

        var trial = std.ArrayList(u8).empty;
        defer trial.deinit(allocator);
        var variant = MenuLayout{};
        variant.clear(max_width);

        // The desktop ladder is not used here: the menu keeps the same shape
        // whether or not ` CTRL + ` was tapped (`main_expanded`), so the bar
        // does not appear to switch modes under the finger. Labels are given up
        // first (right to left), then whole keys, because the tokens own their
        // columns.
        for (EXPANDED_STEPS) |step| {
            trial.clearRetainingCapacity();
            variant.clear(max_width);
            const trial_len = try self.renderModeTiles(&trial, allocator, &full_tiles, step.hidden, step.names == .compact, current, false, is_tmux, &variant);
            if (trial_len > menu_width) continue;

            if (chosen == null) {
                self.commitMenuLayout(&variant);
                try buf.appendSlice(allocator, trial.items);
                return trial_len;
            }

            var right = std.ArrayList(u8).empty;
            defer right.deinit(allocator);
            var wrote = false;
            if (chosen.?.alt) {
                _ = try writeLockedToken(&right, allocator, alt_text, self.sticky_alt);
                wrote = true;
            }
            if (chosen.?.shift) {
                if (wrote) try writeSegmentSeparator(&right, allocator);
                _ = try writeLockedToken(&right, allocator, shift_text, self.sticky_shift);
                wrote = true;
            }
            if (chosen.?.tab) {
                if (wrote) try writeSegmentSeparator(&right, allocator);
                _ = try writeLockedToken(&right, allocator, tab_text, false);
                wrote = true;
            }
            if (chosen.?.esc) {
                if (wrote) try writeSegmentSeparator(&right, allocator);
                _ = try writeLockedToken(&right, allocator, esc_text, false);
            }
            // The action tokens are handled by the browser (it arms the
            // modifiers and sends ESC/TAB), so they carry no click targets.
            var empty_layout = MenuLayout{};
            empty_layout.clear(max_width);
            return self.finishFirstLine(buf, allocator, trial.items, trial_len, max_width, right.items, tokens_len, &variant, &empty_layout);
        }

        // Key-only menu truncated to what the tokens leave: the tokens keep
        // their columns here too, so a narrow phone bar still has ALT/ESC.
        trial.clearRetainingCapacity();
        variant.clear(max_width);
        const trial_len = (try self.writeShortMenu(&trial, allocator, if (chosen != null) menu_width else max_width, current, is_tmux, &variant)).len;
        if (chosen == null) {
            self.commitMenuLayout(&variant);
            try buf.appendSlice(allocator, trial.items);
            return trial_len;
        }
        var right_fallback = std.ArrayList(u8).empty;
        defer right_fallback.deinit(allocator);
        var wrote_fallback = false;
        if (chosen.?.alt) {
            _ = try writeLockedToken(&right_fallback, allocator, alt_text, self.sticky_alt);
            wrote_fallback = true;
        }
        if (chosen.?.shift) {
            if (wrote_fallback) try writeSegmentSeparator(&right_fallback, allocator);
            _ = try writeLockedToken(&right_fallback, allocator, shift_text, self.sticky_shift);
            wrote_fallback = true;
        }
        if (chosen.?.tab) {
            if (wrote_fallback) try writeSegmentSeparator(&right_fallback, allocator);
            _ = try writeLockedToken(&right_fallback, allocator, tab_text, false);
            wrote_fallback = true;
        }
        if (chosen.?.esc) {
            if (wrote_fallback) try writeSegmentSeparator(&right_fallback, allocator);
            _ = try writeLockedToken(&right_fallback, allocator, esc_text, false);
        }
        var empty_layout2 = MenuLayout{};
        empty_layout2.clear(max_width);
        return self.finishFirstLine(buf, allocator, trial.items, trial_len, max_width, right_fallback.items, tokens_len, &variant, &empty_layout2);
    }

    // ---- Second-line keybinding hints ----

    /// Right-aligned global shortcuts for the normal-mode first line:
    /// `ALT + p PANE | t TAB | f FLOATING | a ARRANGE | CTRL+f NEW`. In `compact`
    /// mode the labels are dropped (`ALT + p | t | f | a | CTRL+f`).
    fn renderGlobalShortcutHints(self: *const StatusBar, buf: *std.ArrayList(u8), allocator: std.mem.Allocator, compact: bool, layout: ?*MenuLayout) !usize {
        // The whole right area shares the `ALT +` prefix drawn once before the
        // first tile, so the last tile reads `ALT + CTRL+f`, i.e. Ctrl+Alt+f
        // (new floating pane). Plain Ctrl+f is a different binding (toggle
        // fullscreen), so it must never be injected here.
        const items = [_]struct { key: []const u8, label: []const u8, click_key: []const u8 }{
            .{ .key = "p", .label = "PANE", .click_key = "Alt p" },
            .{ .key = "t", .label = "TAB", .click_key = "Alt t" },
            .{ .key = "f", .label = "FLOATING", .click_key = "Alt f" },
            .{ .key = "a", .label = "ARRANGE", .click_key = "Alt a" },
            .{ .key = "CTRL+f", .label = "NEW", .click_key = "Alt Ctrl f" },
        };
        var len: usize = 0;
        // Shared `ALT +` prefix; it also turns the trailing `CTRL+f` hint into
        // `ALT + CTRL+f` (Ctrl+Alt+f). Highlighted while the web client has
        // armed Alt from the status bar, or while `Ctrl ]` previews the
        // right-hand hints.
        const prefix_active = self.sticky_alt or self.alt_expanded;
        const prefix_fg = if (prefix_active) active_palette.sel_fg else active_palette.emph0;
        const prefix_bg = if (prefix_active) active_palette.sel_bg else active_palette.barTileBg(false);
        try sgrFgBg(buf, allocator, prefix_fg, prefix_bg);
        try sgrBold(buf, allocator);
        try buf.appendSlice(allocator, " ALT + ");
        len += 7;
        for (items) |item| {
            try writeSegmentSeparator(buf, allocator);
            len += 1;
            const start = len;
            if (compact) {
                len += try writeKeyOnlyTile(buf, allocator, item.key);
            } else {
                len += try writeKeyHintTile(buf, allocator, item.key, item.label);
            }
            if (layout) |l| l.add(start, len, .{ .key = item.click_key });
        }
        return len;
    }

    /// Collapsed ` ALT + ` toggle used when the right-side hints do not fit.
    /// It is the clickable affordance that re-expands the hints for a few
    /// seconds (`MenuTarget.expand_alt`); web clients can still arm Alt by
    /// tapping the `ALT +` prefix of the expanded block. The `+` is part of
    /// this literal (one unit), so it is included in the toggle area/text.
    fn renderStickyAltToken(self: *const StatusBar, buf: *std.ArrayList(u8), allocator: std.mem.Allocator, layout: *MenuLayout) !usize {
        // Highlighted while Alt is armed (web) or while `Ctrl ]` previews the
        // right-hand hints and only the token fits.
        const active = self.sticky_alt or self.alt_expanded;
        const fg = if (active) active_palette.sel_fg else active_palette.emph0;
        const bg = if (active) active_palette.sel_bg else active_palette.barTileBg(false);
        try sgrFgBg(buf, allocator, fg, bg);
        try sgrBold(buf, allocator);
        try buf.appendSlice(allocator, " ALT + ");
        layout.add(0, 7, .{ .expand_alt = {} });
        return 7;
    }

    /// Compact locked-mode web action token (` ALT +`, ` SHIFT +`, ` ESC`).
    /// Selected sticky modifiers use the tile selection colours.
    fn writeLockedToken(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, token_text: []const u8, selected: bool) !usize {
        const fg = if (selected) active_palette.sel_fg else active_palette.emph0;
        const bg = if (selected) active_palette.sel_bg else active_palette.barTileBg(false);
        try sgrFgBg(buf, allocator, fg, bg);
        try sgrBold(buf, allocator);
        try buf.appendSlice(allocator, token_text);
        return token_text.len;
    }

    /// ` <key> ` on the unselected tile background (compact hint form).
    fn writeKeyOnlyTile(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, key: []const u8) !usize {
        try sgrFgBg(buf, allocator, active_palette.emph0, active_palette.barTileBg(false));
        try sgrBold(buf, allocator);
        try buf.append(allocator, ' ');
        try buf.appendSlice(allocator, key);
        try buf.append(allocator, ' ');
        return key.len + 2;
    }

    /// Append the measured left menu and, when there is room with a visible
    /// gap, right-align the global shortcut hints. Space is first given to the
    /// left mode menu: if the hints would overlap it, they are dropped.
    fn finishFirstLine(
        self: *const StatusBar,
        buf: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
        left: []const u8,
        left_len: usize,
        max_width: usize,
        right: []const u8,
        right_len: usize,
        left_layout: *const MenuLayout,
        right_layout: *const MenuLayout,
    ) !usize {
        try buf.appendSlice(allocator, left);
        var final = left_layout.*;
        if (right_len == 0 or left_len + 2 + right_len > max_width) {
            self.commitMenuLayout(&final);
            return left_len;
        }
        const pad = max_width - left_len - right_len - STATUS_RIGHT_MARGIN;
        // Fill the gap with the chrome band so the status bar background is
        // continuous across the whole line.
        try sgrBg(buf, allocator, active_palette.barBg());
        try buf.appendNTimes(allocator, ' ', pad);
        try buf.appendSlice(allocator, right);
        // Trailing margin: keep the last token off the terminal border.
        try sgrBg(buf, allocator, active_palette.barBg());
        try buf.appendNTimes(allocator, ' ', STATUS_RIGHT_MARGIN);
        final.appendShifted(right_layout, max_width - right_len - STATUS_RIGHT_MARGIN);
        self.commitMenuLayout(&final);
        return max_width;
    }

    fn getKeyHints(self: *const StatusBar) []const KeyHint {
        if (std.mem.eql(u8, self.mode, "pane")) {
            // Grouped by function: create (then Close) → arrange/toggle →
            // manage → focus, with the menu confirmation last.
            if (self.has_floating_panes) {
                // Only shown while floating panes are visible; Pin toggles
                // whether the focused floating pane stays pinned.
                return &[_]KeyHint{
                    .{ .long_text = "New pane", .short_text = "New", .keys = "n/r" },
                    .{ .long_text = "Split down", .short_text = "Down", .keys = "d" },
                    .{ .long_text = "Stacked", .short_text = "Stacked", .keys = "s" },
                    .{ .long_text = "Close", .short_text = "Close", .keys = "x" },
                    .{ .long_text = "Toggle fullscreen", .short_text = "Fullscreen", .keys = "f" },
                    .{ .long_text = "Toggle border", .short_text = "Border", .keys = "b" },
                    .{ .long_text = "Toggle pin", .short_text = "Pin", .keys = "i" },
                    .{ .long_text = "Title", .short_text = "Title", .keys = "t" },
                    .{ .long_text = "Export pane", .short_text = "Export", .keys = "e" },
                    .{ .long_text = "Change focus", .short_text = "Focus", .keys = "h/j/k/l" },
                    .{ .long_text = "Select pane", .short_text = "Select", .keys = "Enter" },
                };
            }
            return &[_]KeyHint{
                .{ .long_text = "New pane", .short_text = "New", .keys = "n/r" },
                .{ .long_text = "Split down", .short_text = "Down", .keys = "d" },
                .{ .long_text = "Stacked", .short_text = "Stacked", .keys = "s" },
                .{ .long_text = "Close", .short_text = "Close", .keys = "x" },
                .{ .long_text = "Toggle fullscreen", .short_text = "Fullscreen", .keys = "f" },
                .{ .long_text = "Toggle border", .short_text = "Border", .keys = "b" },
                .{ .long_text = "Title", .short_text = "Title", .keys = "t" },
                .{ .long_text = "Export pane", .short_text = "Export", .keys = "e" },
                .{ .long_text = "Change focus", .short_text = "Focus", .keys = "h/j/k/l" },
                .{ .long_text = "Select pane", .short_text = "Select", .keys = "Enter" },
            };
        }
        if (std.mem.eql(u8, self.mode, "tab")) {
            return &[_]KeyHint{
                .{ .long_text = "New", .short_text = "New", .keys = "n" },
                .{ .long_text = "Change focus", .short_text = "Move", .keys = "h/l" },
                .{ .long_text = "Close", .short_text = "Close", .keys = "x" },
                .{ .long_text = "Title", .short_text = "Title", .keys = "t" },
                .{ .long_text = "Sync", .short_text = "Sync", .keys = "s" },
                .{ .long_text = "Break pane to new tab", .short_text = "Break out", .keys = "b" },
                .{ .long_text = "Toggle", .short_text = "Toggle", .keys = "Tab" },
                .{ .long_text = "Select pane", .short_text = "Select", .keys = "Enter" },
            };
        }
        if (std.mem.eql(u8, self.mode, "resize")) {
            return &[_]KeyHint{
                .{ .long_text = "Increase/Decrease size", .short_text = "Increase/Decrease", .keys = "=/-" },
                .{ .long_text = "Increase to", .short_text = "Increase", .keys = "h/j/k/l" },
                .{ .long_text = "Decrease from", .short_text = "Decrease", .keys = "H/J/K/L" },
                .{ .long_text = "Select pane", .short_text = "Select", .keys = "Enter" },
            };
        }
        if (std.mem.eql(u8, self.mode, "move")) {
            return &[_]KeyHint{
                .{ .long_text = "Switch location", .short_text = "Move", .keys = "h/j/k/l" },
                .{ .long_text = "Next/Prev", .short_text = "Cycle", .keys = "n/p" },
                .{ .long_text = "Select pane", .short_text = "Select", .keys = "Enter" },
            };
        }
        if (std.mem.eql(u8, self.mode, "scroll")) {
            return &[_]KeyHint{
                .{ .long_text = "Scroll line", .short_text = "Line", .keys = "j/k" },
                .{ .long_text = "Scroll half page", .short_text = "HalfPg", .keys = "d/u" },
                .{ .long_text = "Scroll page", .short_text = "Page", .keys = "l/h" },
                .{ .long_text = "Enter search term", .short_text = "Search", .keys = "s" },
                .{ .long_text = "Begin selection", .short_text = "Copy", .keys = "v" },
                // `Enter` is the unified "close this menu" key in every
                // secondary mode (Ctrl+s / Esc / Ctrl+c still work but are not
                // advertised). `Ctrl c` (scroll to bottom) is a binding only:
                // it is deliberately kept off the menu.
                .{ .long_text = "Back to normal", .short_text = "Back", .keys = "Enter" },
            };
        }
        if (std.mem.eql(u8, self.mode, "enter_search")) {
            return &[_]KeyHint{
                .{ .long_text = "Confirm search", .short_text = "Done", .keys = "Enter" },
                .{ .long_text = "Cancel", .short_text = "Cancel", .keys = "Esc" },
                .{ .long_text = "Delete char", .short_text = "Del", .keys = "Backspace" },
            };
        }
        if (std.mem.eql(u8, self.mode, "search")) {
            return &[_]KeyHint{
                .{ .long_text = "Enter search term", .short_text = "Search", .keys = "s" },
                // Hand the current view over to SCROLL without moving it, so
                // the match the user is looking at can be yanked (`v` … `y`).
                // Kept early in the row so it survives narrow-bar compaction.
                .{ .long_text = "Scroll mode", .short_text = "Scroll mode", .keys = "Ctrl s" },
                .{ .long_text = "Scroll line", .short_text = "Line", .keys = "j/k" },
                .{ .long_text = "Scroll half page", .short_text = "HalfPg", .keys = "d/u" },
                .{ .long_text = "Search next/Previous", .short_text = "Next/Prev", .keys = "n/p" },
                .{ .long_text = "Case sensitive", .short_text = "Case", .keys = "c" },
                .{ .long_text = "Whole words", .short_text = "Whole", .keys = "w" },
                .{ .long_text = "Regex", .short_text = "Regex", .keys = "r" },
                // Same unified exit as SCROLL (was "Select pane").
                .{ .long_text = "Back to normal", .short_text = "Back", .keys = "Enter" },
            };
        }
        if (std.mem.eql(u8, self.mode, "session")) {
            // `Enter` (Select) always ends the menu; quit stays right before it.
            return &[_]KeyHint{
                .{ .long_text = "Session title", .short_text = "Title", .keys = "t" },
                .{ .long_text = "Detach", .short_text = "Detach", .keys = "d" },
                .{ .long_text = "Help", .short_text = "Help", .keys = "h" },
                .{ .long_text = "QUIT", .short_text = "Quit", .keys = "q" },
                .{ .long_text = "Select pane", .short_text = "Select", .keys = "Enter" },
            };
        }
        if (std.mem.eql(u8, self.mode, "tmux")) {
            return &[_]KeyHint{
                .{ .long_text = "Move focus", .short_text = "Move", .keys = "h/j/k/l" },
                .{ .long_text = "Split down", .short_text = "Down", .keys = "\"" },
                .{ .long_text = "Split right", .short_text = "Right", .keys = "%" },
                .{ .long_text = "Fullscreen", .short_text = "Fullscreen", .keys = "z" },
                .{ .long_text = "New tab", .short_text = "New", .keys = "c" },
                .{ .long_text = "Rename tab", .short_text = "Rename", .keys = "," },
                .{ .long_text = "Previous tab", .short_text = "Previous", .keys = "p" },
                .{ .long_text = "Next tab", .short_text = "Next", .keys = "n" },
                .{ .long_text = "Select pane", .short_text = "Select", .keys = "Enter" },
            };
        }
        if (std.mem.eql(u8, self.mode, "copy")) {
            return &[_]KeyHint{
                .{ .long_text = "Move down/Up", .short_text = "D/U", .keys = "j/k" },
                .{ .long_text = "Move left/Right", .short_text = "L/R", .keys = "h/l" },
                .{ .long_text = "Begin selection", .short_text = "Select", .keys = "v" },
                .{ .long_text = "Copy (yank)", .short_text = "Yank", .keys = "y" },
                .{ .long_text = "Exit copy mode", .short_text = "Exit", .keys = "Esc" },
            };
        }
        if (std.mem.eql(u8, self.mode, "rename_tab") or std.mem.eql(u8, self.mode, "rename_pane")) {
            return &[_]KeyHint{
                .{ .long_text = "When done", .short_text = "Done", .keys = "Enter" },
                .{ .long_text = "Select pane", .short_text = "Select", .keys = "h/j/k/l" },
            };
        }
        return &[_]KeyHint{};
    }

    /// Render the `Ctrl+y` theme picker: a " Theme " tile followed by a
    /// numbered list of the built-in themes (select with the matching digit).
    /// Theme picker item form. When the full names do not fit, every name is
    /// shortened to a common cap; if even that is too wide, only the numbered
    /// options are drawn.
    const ThemeNameMode = enum { full, short, numbers };
    /// Shortest truncated name that is still worth showing (in columns).
    const THEME_MIN_SHORT_NAME_COLS: usize = 3;

    /// Theme picker's trailing cancel item, split so each part can reuse the
    /// theme-tile colours: `Esc` takes the shortcut/number colour
    /// (`emph0`) and `:cancel` the theme-name colour (`fg`). The tile itself
    /// always sits on `unsel_bg` — it is an action, not a theme option, so it
    /// never joins the alternating background pattern.
    /// Clicking it (like pressing `Esc`) closes the picker and returns to
    /// normal mode.
    const THEME_EXIT_KEY: []const u8 = " Esc";
    const THEME_EXIT_SEP: []const u8 = ":";
    const THEME_EXIT_ACTION: []const u8 = "cancel ";
    const THEME_EXIT_LABEL: []const u8 = THEME_EXIT_KEY ++ THEME_EXIT_SEP ++ THEME_EXIT_ACTION;

    fn themeNumber(i: usize, buf: *[4]u8) []const u8 {
        return std.fmt.bufPrint(buf, "{d}", .{i + 1}) catch "?";
    }

    /// Largest common name-length cap that lets every theme item fit in
    /// `avail` columns; 0 when even one-column names do not fit.
    fn themeShortNameCap(avail: usize) usize {
        var fixed: usize = THEME_EXIT_LABEL.len; // the trailing ` Esc ` tile
        for (0..themes.builtin.len) |i| {
            var num_buf: [4]u8 = undefined;
            const num = themeNumber(i, &num_buf);
            fixed += num.len + 3; // " N:Name " without the name
        }
        if (fixed >= avail) return 0;

        var cap: usize = 0;
        for (themes.builtin) |t| cap = @max(cap, displayWidth(t.pickerName()));
        while (cap > 0) : (cap -= 1) {
            var total = fixed;
            for (themes.builtin) |t| total += @min(displayWidth(t.pickerName()), cap);
            if (total <= avail) return cap;
        }
        return 0;
    }

    fn renderThemeMenu(self: *const StatusBar, buf: *std.ArrayList(u8), allocator: std.mem.Allocator, max_width: usize) !usize {
        var len: usize = 0;
        var layout = MenuLayout{};
        layout.clear(max_width);

        // Header tile
        len += try self.appendMenuTitle(buf, allocator, " Theme ");

        // Separator into the list
        try writeSegmentSeparator(buf, allocator);
        len += 1;

        const avail = max_width -| len;
        // Tier 1: full names if everything fits (together with the exit tile).
        var full_total: usize = THEME_EXIT_LABEL.len;
        for (themes.builtin, 0..) |t, i| {
            var num_buf: [4]u8 = undefined;
            const num = themeNumber(i, &num_buf);
            full_total += num.len + displayWidth(t.name) + 3;
        }
        var mode: ThemeNameMode = .full;
        var name_cap: usize = 0;
        if (full_total > avail) {
            // Tier 2: shorten every name to a common cap. Tier 3: if only a
            // few characters would remain, show just the numbered options.
            name_cap = themeShortNameCap(avail);
            mode = if (name_cap >= THEME_MIN_SHORT_NAME_COLS) .short else .numbers;
        }

        // Reserve room for the trailing ` Esc ` tile so the picker always
        // advertises how to leave it (the whole row is clickable).
        const show_exit = len + THEME_EXIT_LABEL.len <= max_width;
        const budget = max_width -| (if (show_exit) THEME_EXIT_LABEL.len else 0);

        for (themes.builtin, 0..) |t, i| {
            var num_buf: [4]u8 = undefined;
            const num = themeNumber(i, &num_buf);
            const name: []const u8 = switch (mode) {
                .full => t.name,
                .short => truncateDisplayWidth(t.pickerName(), name_cap),
                .numbers => "",
            };
            const item_len: usize = switch (mode) {
                .numbers => num.len + 2, // " N "
                else => num.len + displayWidth(name) + 3, // " N:Name "
            };
            if (len + item_len > budget) {
                if (len + MORE_MSG.len <= budget) {
                    try sgrFgBg(buf, allocator, active_palette.fg, active_palette.barBg());
                    try buf.appendSlice(allocator, MORE_MSG);
                    len += MORE_MSG.len;
                }
                break;
            }
            const selected = self.active_theme != null and self.active_theme.? == i;
            const tile_bg: u8 = if (selected) active_palette.sel_bg else active_palette.barTileBg(i % 2 == 1);
            const tile_fg: u8 = if (selected) active_palette.sel_fg else active_palette.fg;
            const num_fg: u8 = if (selected) active_palette.sel_fg else active_palette.emph0;

            const tile_start = len;
            try sgrFgBg(buf, allocator, tile_fg, tile_bg);
            try sgrBold(buf, allocator);
            try buf.append(allocator, ' ');
            // Number in the shortcut-key color
            try sgrFgBg(buf, allocator, num_fg, tile_bg);
            try buf.appendSlice(allocator, num);
            if (mode != .numbers) {
                // ":Name"
                try sgrFgBg(buf, allocator, tile_fg, tile_bg);
                try buf.append(allocator, ':');
                try buf.appendSlice(allocator, name);
            }
            try buf.append(allocator, ' ');
            len += item_len;
            layout.add(tile_start, len, .{ .theme = i });
        }

        // Trailing ` Esc:cancel ` hint: the picker has no other visible way
        // out. It reuses the unselected theme-tile colours (`emph0` key, `fg`
        // caption) but always keeps the plain `unsel_bg` — it is an action,
        // not a theme option, so it never joins the alternating pattern.
        if (show_exit) {
            const exit_start = len;
            const exit_bg = active_palette.barTileBg(false);
            try sgrFgBg(buf, allocator, active_palette.emph0, exit_bg);
            try sgrBold(buf, allocator);
            try buf.appendSlice(allocator, THEME_EXIT_KEY);
            try sgrFgBg(buf, allocator, active_palette.fg, exit_bg);
            try sgrBold(buf, allocator);
            try buf.appendSlice(allocator, THEME_EXIT_SEP ++ THEME_EXIT_ACTION);
            len += THEME_EXIT_LABEL.len;
            layout.add(exit_start, len, .{ .key = "Esc" });
        }

        self.commitMenuLayout(&layout);
        return len;
    }

    /// Inline-input label for the rename-style modes.
    fn renameLabel(self: *const StatusBar, mode: []const u8) []const u8 {
        if (std.mem.eql(u8, mode, "rename_tab")) return RENAME_TAB_LABEL;
        if (std.mem.eql(u8, mode, "rename_pane"))
            return if (self.export_input) EXPORT_LABEL else RENAME_PANE_LABEL;
        return SESSION_TITLE_LABEL;
    }

    /// Pieces of the inline input line, fitted into `cols` columns.
    const RenameParts = struct { label: []const u8, input: []const u8, help: []const u8 };

    /// Fit `label + [input ] + help` into `cols`. Trailing characters are
    /// omitted when space runs out: first from the help line, then from the
    /// input — the input always keeps as many characters as `cols` allows.
    /// UTF-8 sequences are never split.
    fn renameParts(self: *const StatusBar, cols: usize) RenameParts {
        const label = self.renameLabel(self.mode);
        const help_full = INPUT_HELP_TEXT;
        const avail = cols -| (displayWidth(label) + INPUT_FRAME_COLS);
        const input_cols = displayWidth(self.rename_input);
        if (input_cols + displayWidth(help_full) <= avail) {
            return .{ .label = label, .input = self.rename_input, .help = help_full };
        }
        if (input_cols <= avail) {
            return .{
                .label = label,
                .input = self.rename_input,
                .help = truncateDisplayWidth(help_full, avail - input_cols),
            };
        }
        return .{
            .label = label,
            .input = truncateDisplayWidth(self.rename_input, avail),
            .help = help_full[0..0],
        };
    }

    /// Pieces of the enter-search input line, fitted like `renameParts`.
    const SearchParts = struct { label: []const u8, input: []const u8, help: []const u8 };

    fn searchParts(self: *const StatusBar, cols: usize) SearchParts {
        const label = SEARCH_LABEL;
        const help_full = INPUT_HELP_TEXT;
        const avail = cols -| (displayWidth(label) + INPUT_FRAME_COLS);
        const input_cols = displayWidth(self.search_buffer);
        if (input_cols + displayWidth(help_full) <= avail) {
            return .{ .label = label, .input = self.search_buffer, .help = help_full };
        }
        if (input_cols <= avail) {
            return .{
                .label = label,
                .input = self.search_buffer,
                .help = truncateDisplayWidth(help_full, avail - input_cols),
            };
        }
        return .{
            .label = label,
            .input = truncateDisplayWidth(self.search_buffer, avail),
            .help = help_full[0..0],
        };
    }

    fn renderSecondLine(self: *const StatusBar, buf: *std.ArrayList(u8), allocator: std.mem.Allocator, max_width: usize) !usize {
        // Rename modes: show inline input field with cursor
        if (std.mem.eql(u8, self.mode, "rename_tab") or std.mem.eql(u8, self.mode, "rename_pane") or std.mem.eql(u8, self.mode, "session_title")) {
            const parts = self.renameParts(max_width);
            const label_cols = displayWidth(parts.label);
            const input_cols = displayWidth(parts.input);

            try sgrFgBg(buf, allocator, active_palette.fg, active_palette.barBg());
            try sgrBold(buf, allocator);
            try buf.appendSlice(allocator, parts.label);
            // `[` frames the editable text; the closing `]` comes after the
            // cursor cell below.
            try buf.appendSlice(allocator, INPUT_OPEN);
            try sgrFgBg(buf, allocator, active_palette.emph0, active_palette.barBg());
            try sgrBold(buf, allocator);
            try buf.appendSlice(allocator, parts.input);
            // A plain space marks the insertion point; the server positions the
            // terminal's hardware cursor here so it blinks (see screen.zig).
            try sgrFgBg(buf, allocator, active_palette.fg, active_palette.barBg());
            try buf.appendSlice(allocator, " ");
            try sgrFgBg(buf, allocator, active_palette.fg, active_palette.barBg());
            try buf.appendSlice(allocator, INPUT_CLOSE);
            // Help text (already fitted by renameParts); same key colours as
            // the enter-search field.
            try writeInputHelp(buf, allocator, parts.help);

            // Record the inline help keys as clickable spans (only for tokens
            // that are actually visible after fitting).
            var layout = MenuLayout{};
            layout.clear(max_width);
            const help_start = label_cols + INPUT_FRAME_COLS + input_cols;
            if (std.mem.indexOf(u8, parts.help, "Enter")) |off| {
                layout.add(help_start + off, help_start + off + "Enter".len, .{ .key = "Enter" });
            }
            if (std.mem.indexOf(u8, parts.help, "Esc")) |off| {
                layout.add(help_start + off, help_start + off + "Esc".len, .{ .key = "Esc" });
            }
            if (std.mem.indexOf(u8, parts.help, "Backspace")) |off| {
                layout.add(help_start + off, help_start + off + "Backspace".len, .{ .key = "Backspace" });
            }
            self.commitMenuLayout(&layout);
            return label_cols + INPUT_FRAME_COLS + input_cols + displayWidth(parts.help);
        }

        const hints = self.getKeyHints();
        if (hints.len == 0) return 0;

        // ---- Try full-length hints ----
        var trial = std.ArrayList(u8).empty;
        defer trial.deinit(allocator);
        var trial_len: usize = 0;
        var variant = MenuLayout{};
        variant.clear(max_width);

        // Mode name prefix for secondary modes
        if (self.currentAction()) |action| {
            const mode_str = try std.fmt.allocPrint(allocator, " {s} ", .{action.fullText()});
            defer allocator.free(mode_str);
            trial_len += try self.appendMenuTitle(&trial, allocator, mode_str);
        }

        for (hints, 0..) |h, i| {
            if (trial_len > 0) {
                // Arrow separator between tiles (dim fg on tile bg, like first-line unselected)
                try writeSegmentSeparator(&trial, allocator);
                trial_len += 1;
            }
            const tile_start = trial_len;
            // Tile: " <key> Action "
            const key_str = try std.fmt.allocPrint(allocator, "{s}", .{h.keys});
            defer allocator.free(key_str);
            const long_str = try std.fmt.allocPrint(allocator, " {s} ", .{self.hintLabel(h, false)});
            defer allocator.free(long_str);
            // The label reflects the toggle state (like `u MOUSE`): off
            // toggles dim it, active ones (e.g. `s Sync`) highlight it. For
            // the active state the shortcut key is highlighted as well, so
            // the whole `s Sync` reads as one selected tile.
            const hint_style = self.hintState(h);
            const tile_bg = hintTileBg(hint_style, i);
            const label_fg: u8 = if (hint_style == .active or hint_style == .marked) active_palette.sel_fg else if (hint_style == .dimmed) active_palette.dim_fg else active_palette.fg;
            const label_bg: u8 = hintLabelBg(hint_style, i);
            const key_fg: u8 = if (hint_style == .active) active_palette.sel_fg else active_palette.emph0;
            const key_bg: u8 = tile_bg;
            const lead_fg: u8 = if (hint_style == .active) active_palette.sel_fg else active_palette.fg;
            // " " before key (selected tile background when the toggle is on)
            try sgrFgBg(&trial, allocator, lead_fg, key_bg);
            try sgrBold(&trial, allocator);
            try trial.appendSlice(allocator, " ");
            trial_len += 1;
            // "<key>" in yellow on tile bg (selected colours when active)
            try sgrFgBg(&trial, allocator, key_fg, key_bg);
            try sgrBold(&trial, allocator);
            try trial.appendSlice(allocator, key_str);
            trial_len += key_str.len;
            // " Action" — dimmed / highlighted / normal by state
            try sgrFgBg(&trial, allocator, label_fg, label_bg);
            try sgrBold(&trial, allocator);
            try trial.appendSlice(allocator, long_str);
            trial_len += long_str.len;
            if (clickKeyForHint(h.keys)) |click_key| {
                variant.add(tile_start, trial_len, .{ .key = click_key });
            }
        }
        if (hints.len > 0) {
            // Closing separator so the secondary menu ends like the first line.
            try writeSegmentSeparator(&trial, allocator);
            trial_len += 1;
        }

        if (trial_len <= max_width) {
            self.commitMenuLayout(&variant);
            try buf.appendSlice(allocator, trial.items);
            return trial_len;
        }

        // ---- Try shortened hints ----
        trial.clearRetainingCapacity();
        trial_len = 0;
        variant.clear(max_width);

        // Mode name prefix for secondary modes
        if (self.currentAction()) |action| {
            const mode_str = try std.fmt.allocPrint(allocator, " {s} ", .{action.fullText()});
            defer allocator.free(mode_str);
            trial_len += try self.appendMenuTitle(&trial, allocator, mode_str);
        }

        for (hints, 0..) |h, i| {
            if (trial_len > 0) {
                // Arrow separator between tiles (dim fg on tile bg, like first-line unselected)
                try writeSegmentSeparator(&trial, allocator);
                trial_len += 1;
            }
            const tile_start = trial_len;
            const key_str = try std.fmt.allocPrint(allocator, "{s}", .{h.keys});
            defer allocator.free(key_str);
            const short_str = try std.fmt.allocPrint(allocator, " {s} ", .{self.hintLabel(h, true)});
            defer allocator.free(short_str);
            // The label reflects the toggle state (like `u MOUSE`): off
            // toggles dim it, active ones (e.g. `s Sync`) highlight it. For
            // the active state the shortcut key is highlighted as well, so
            // the whole `s Sync` reads as one selected tile.
            const hint_style = self.hintState(h);
            const tile_bg = hintTileBg(hint_style, i);
            const label_fg: u8 = if (hint_style == .active or hint_style == .marked) active_palette.sel_fg else if (hint_style == .dimmed) active_palette.dim_fg else active_palette.fg;
            const label_bg: u8 = hintLabelBg(hint_style, i);
            const key_fg: u8 = if (hint_style == .active) active_palette.sel_fg else active_palette.emph0;
            const key_bg: u8 = tile_bg;
            const lead_fg: u8 = if (hint_style == .active) active_palette.sel_fg else active_palette.fg;
            // " " before key (selected tile background when the toggle is on)
            try sgrFgBg(&trial, allocator, lead_fg, key_bg);
            try sgrBold(&trial, allocator);
            try trial.appendSlice(allocator, " ");
            trial_len += 1;
            // "<key>" in yellow on tile bg (selected colours when active)
            try sgrFgBg(&trial, allocator, key_fg, key_bg);
            try sgrBold(&trial, allocator);
            try trial.appendSlice(allocator, key_str);
            trial_len += key_str.len;
            // " Action" — dimmed / highlighted / normal by state
            try sgrFgBg(&trial, allocator, label_fg, label_bg);
            try sgrBold(&trial, allocator);
            try trial.appendSlice(allocator, short_str);
            trial_len += short_str.len;
            if (clickKeyForHint(h.keys)) |click_key| {
                variant.add(tile_start, trial_len, .{ .key = click_key });
            }
        }
        if (hints.len > 0) {
            // Closing separator so the secondary menu ends like the first line.
            try writeSegmentSeparator(&trial, allocator);
            trial_len += 1;
        }

        if (trial_len <= max_width) {
            self.commitMenuLayout(&variant);
            try buf.appendSlice(allocator, trial.items);
            return trial_len;
        }

        // ---- Best effort: add hints until overflow ----
        trial.clearRetainingCapacity();
        trial_len = 0;
        variant.clear(max_width);

        // Mode name prefix for secondary modes
        if (self.currentAction()) |action| {
            const mode_str = try std.fmt.allocPrint(allocator, " {s} ", .{action.fullText()});
            defer allocator.free(mode_str);
            trial_len += try self.appendMenuTitle(&trial, allocator, mode_str);
        }

        for (hints, 0..) |h, i| {
            const sep: usize = if (trial_len > 0) @as(usize, 2) else @as(usize, 1);
            const key_str = try std.fmt.allocPrint(allocator, "{s}", .{h.keys});
            defer allocator.free(key_str);
            const short_str = try std.fmt.allocPrint(allocator, " {s} ", .{self.hintLabel(h, true)});
            defer allocator.free(short_str);

            const hint_len = sep + key_str.len + short_str.len;

            // Check BEFORE writing: would this hint + MORE_MSG overflow?
            if (trial_len + hint_len + MORE_MSG.len > max_width) {
                if (trial_len > 0 and trial_len + MORE_MSG.len <= max_width) {
                    try sgrFgBg(&trial, allocator, active_palette.fg, active_palette.barBg());
                    try trial.appendSlice(allocator, MORE_MSG);
                    trial_len += MORE_MSG.len;
                }
                break;
            }

            const tile_start = trial_len + (if (trial_len > 0) @as(usize, 1) else 0);
            if (trial_len > 0) {
                // Arrow separator between tiles (dim fg on tile bg)
                try writeSegmentSeparator(&trial, allocator);
            }
            // The label reflects the toggle state; for the active state the
            // shortcut key is highlighted with it (off toggles only dim the
            // label).
            const hint_style = self.hintState(h);
            const tile_bg = hintTileBg(hint_style, i);
            const label_fg: u8 = if (hint_style == .active or hint_style == .marked) active_palette.sel_fg else if (hint_style == .dimmed) active_palette.dim_fg else active_palette.fg;
            const label_bg: u8 = hintLabelBg(hint_style, i);
            const key_fg: u8 = if (hint_style == .active) active_palette.sel_fg else active_palette.emph0;
            const key_bg: u8 = tile_bg;
            const lead_fg: u8 = if (hint_style == .active) active_palette.sel_fg else active_palette.fg;
            // " " before key (selected tile background when the toggle is on)
            try sgrFgBg(&trial, allocator, lead_fg, key_bg);
            try sgrBold(&trial, allocator);
            try trial.appendSlice(allocator, " ");
            // "<key>" in yellow on tile bg (selected colours when active)
            try sgrFgBg(&trial, allocator, key_fg, key_bg);
            try sgrBold(&trial, allocator);
            try trial.appendSlice(allocator, key_str);
            // " Action" — dimmed / highlighted / normal by state
            try sgrFgBg(&trial, allocator, label_fg, label_bg);
            try sgrBold(&trial, allocator);
            try trial.appendSlice(allocator, short_str);

            if (clickKeyForHint(h.keys)) |click_key| {
                // The span starts at the leading space and ends after the
                // trailing space (` <key> <label> ` = 1 + key + label). The
                // old `+ 3` overshot by two columns, which made the first
                // following tile overlap and be dropped by `MenuLayout.add`.
                variant.add(tile_start, tile_start + key_str.len + short_str.len + 1, .{ .key = click_key });
            }
            trial_len += hint_len;
        }
        if (hints.len > 0 and trial_len + 1 <= max_width) {
            // Closing separator so the secondary menu ends like the first line.
            try writeSegmentSeparator(&trial, allocator);
            trial_len += 1;
        }

        self.commitMenuLayout(&variant);
        try buf.appendSlice(allocator, trial.items);
        return trial_len;
    }

    // ---- Public rendering API ----

    /// Render single-line status bar into an allocator.
    /// Normal mode: mode tiles. Other modes: keybinding hints.
    /// Returns the rendered status bar as an owned slice.
    pub fn render(self: *const StatusBar, allocator: std.mem.Allocator, cols: usize) ![]u8 {
        var buf = std.ArrayList(u8).empty;
        errdefer buf.deinit(allocator);

        if (std.mem.eql(u8, self.mode, "theme")) {
            _ = try self.renderThemeMenu(&buf, allocator, cols);
        } else if (std.mem.eql(u8, self.mode, "normal")) {
            _ = try self.renderFirstLine(&buf, allocator, cols);
        } else {
            _ = try self.renderSecondLine(&buf, allocator, cols);
        }

        return buf.toOwnedSlice(allocator);
    }

    /// 0-based terminal column of the text-input insertion point for modes
    /// whose input lives in the status bar (rename/search); `null` for other
    /// modes. Kept in sync with the labels used while rendering.
    pub fn inputCursorColumn(self: *const StatusBar, cols: usize) ?usize {
        if (std.mem.eql(u8, self.mode, "rename_tab") or std.mem.eql(u8, self.mode, "rename_pane") or std.mem.eql(u8, self.mode, "session_title")) {
            const parts = self.renameParts(cols);
            // After the opening bracket, on the cursor cell before `]`.
            return displayWidth(parts.label) + INPUT_OPEN.len + displayWidth(parts.input);
        }
        if (std.mem.eql(u8, self.mode, "enter_search")) {
            const parts = self.searchParts(cols);
            return displayWidth(parts.label) + INPUT_OPEN.len + displayWidth(parts.input);
        }
        return null;
    }

    /// Write status bar to terminal output (single-line layout).
    /// Normal mode: mode shortcut tiles with arrow separators.
    /// Any other mode: mode-specific keybinding hints.
    /// Returns the 0-based terminal column where the hardware cursor should be
    /// placed for text-input modes, or null otherwise.
    pub fn renderToOutput(self: *const StatusBar, output: anytype, row: usize, cols: usize) !?usize {
        const alloc = output.allocator;

        // Each frame starts with no clickable segments; the branch that
        // actually renders a menu publishes its own layout.
        if (self.menu_layout) |layout| layout.clear(cols);

        // Position cursor and clear the entire line before rendering,
        // matching the TabBar approach for consistent full-width background.
        var cup_buf: [16]u8 = undefined;
        const cup_seq = try std.fmt.bufPrint(&cup_buf, "\x1b[{d};1H", .{row});
        try output.write(cup_seq);
        try output.write("\x1b[0G\x1b[0K");

        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(alloc);

        if (std.mem.eql(u8, self.mode, "locked")) {
            var layout = MenuLayout{};
            layout.clear(cols);

            // Geometry of the fixed part of the locked bar. `│` counts as one
            // column even though it is three bytes long.
            const prefix_cols: usize = if (self.superkey.len > 0) self.superkey.len + 5 else 0; // " KEY + " + │
            const long_tile_cols: usize = 11; // " q LOCKED " + │
            const short_tile_cols: usize = 4; // " q " + │

            // Never emit more than `cols` columns. A longer line wraps onto
            // the next terminal row, which shifts the bar away from the row
            // the web client's tap hit-testing reads (and garbles the whole
            // chrome). Very narrow bars therefore drop the superkey prefix
            // first and fall back to the key-only unlock tile.
            var show_prefix: bool = false;
            var short_tile: bool = false;
            const core_cols: usize = blk: {
                if (prefix_cols > 0 and prefix_cols + long_tile_cols <= cols) {
                    show_prefix = true;
                    break :blk prefix_cols + long_tile_cols;
                }
                if (prefix_cols > 0 and prefix_cols + short_tile_cols <= cols) {
                    show_prefix = true;
                    short_tile = true;
                    break :blk prefix_cols + short_tile_cols;
                }
                if (long_tile_cols <= cols) break :blk long_tile_cols;
                if (short_tile_cols <= cols) {
                    short_tile = true;
                    break :blk short_tile_cols;
                }
                break :blk 0;
            };

            // Web clients get the sticky ALT/SHIFT/ESC tokens instead of a
            // highlighted LOCKED tile, so the name stays unselected there.
            // Native terminals keep the secondary-menu main-title look.
            const unlock_selected = !self.sticky_modifiers_available;

            var len: usize = 0;
            // Locked mode: render only the UNLOCK tile with superkey prefix
            if (show_prefix) {
                const prefix_fg = if (self.sticky_ctrl) active_palette.sel_fg else active_palette.emph0;
                const prefix_bg = if (self.sticky_ctrl) active_palette.sel_bg else active_palette.barBg();
                try sgrFgBg(&buf, alloc, prefix_fg, prefix_bg);
                try sgrBold(&buf, alloc);
                const prefix = try std.fmt.allocPrint(alloc, " {s} + ", .{self.superkey});
                defer alloc.free(prefix);
                try buf.appendSlice(alloc, prefix);
                try writeSegmentSeparator(&buf, alloc);
                len += prefix_cols;
            }
            const unlock_start = len;
            if (len < core_cols) {
                const unlock_len = if (short_tile)
                    try writeShortTile(&buf, alloc, .unlock, unlock_selected, false, self.superkey, true)
                else
                    try writeLongTile(&buf, alloc, .unlock, unlock_selected, false, self.superkey, true, false, false);
                len += unlock_len;
                layout.add(unlock_start, unlock_start + unlock_len - 1, .{ .key = "Ctrl q" });
            }
            // Detach stays reachable while locked via the terminal-independent
            // Ctrl+q double-tap (the first tap unlocks, the second one within
            // 400 ms detaches). Quitting is not offered here: it only happens
            // from the SESSION menu (`q`) or by closing the last pane/tab.
            // (`writeLongTile` already emitted the separator before us.)
            //
            // Web/mobile users also need sticky ALT/SHIFT and an immediate ESC
            // (for vim) while locked. Draw them as compact right-aligned
            // tokens. When space runs out, drop `Ctrl+q x2 DETACH` first, then
            // ALT, then SHIFT (ESC last: it is the most useful with vim).
            var detach_buf = std.ArrayList(u8).empty;
            defer detach_buf.deinit(alloc);
            const detach_len = try writeKeyHintTile(&detach_buf, alloc, "Ctrl+q x2", "DETACH");
            const detach_total = detach_len + 1; // hint + trailing separator

            const alt_text = " ALT +";
            const shift_text = " SHIFT +";
            // TAB and ESC are the two keys a soft keyboard cannot produce; they
            // are the last to be dropped when the bar gets narrow.
            const tab_text = " TAB";
            const esc_text = " ESC";
            const sep_len: usize = 1; // `│` between action tokens
            const all_tokens_len = alt_text.len + shift_text.len + tab_text.len + esc_text.len + 3 * sep_len;
            const no_alt_len = shift_text.len + tab_text.len + esc_text.len + 2 * sep_len;
            const tab_esc_len = tab_text.len + esc_text.len + sep_len;
            const esc_len = esc_text.len;

            // The detach hint is the first thing to go: it must never push the
            // bar past `cols` either. Web clients drop it entirely: a soft
            // keyboard cannot type `Ctrl+q x2`, and tapping it would drop the
            // browser client. Detaching stays available from the keyboard
            // (Ctrl+q twice) and from the SESSION menu (`d`).
            const show_detach = !self.sticky_modifiers_available and len + detach_total <= cols;
            var show_alt = false;
            var show_shift = false;
            var show_tab = false;
            var show_esc = false;
            if (self.sticky_modifiers_available) {
                // No detach hint on the web bar, so the tokens get all the room.
                // Narrow bars keep TAB and ESC longest: a phone keyboard cannot
                // type either, while Shift is the most niche of the modifiers.
                if (len + all_tokens_len + STATUS_RIGHT_MARGIN <= cols) {
                    show_alt = true;
                    show_shift = true;
                    show_tab = true;
                    show_esc = true;
                } else if (len + no_alt_len + STATUS_RIGHT_MARGIN <= cols) {
                    show_shift = true;
                    show_tab = true;
                    show_esc = true;
                } else if (len + tab_esc_len + STATUS_RIGHT_MARGIN <= cols) {
                    show_tab = true;
                    show_esc = true;
                } else if (len + esc_len + STATUS_RIGHT_MARGIN <= cols) {
                    show_esc = true;
                }
            }

            if (show_detach) {
                const detach_start = len;
                try buf.appendSlice(alloc, detach_buf.items);
                len += detach_len;
                layout.add(detach_start, detach_start + detach_len, .{ .detach = {} });
                try writeSegmentSeparator(&buf, alloc);
                len += 1;
            }
            if (show_alt or show_shift or show_esc) {
                const shown_count: usize = @as(usize, if (show_alt) 1 else 0) +
                    @as(usize, if (show_shift) 1 else 0) +
                    @as(usize, if (show_tab) 1 else 0) +
                    @as(usize, if (show_esc) 1 else 0);
                const tokens_len: usize = (if (show_alt) alt_text.len else 0) +
                    (if (show_shift) shift_text.len else 0) +
                    (if (show_tab) tab_text.len else 0) +
                    (if (show_esc) esc_text.len else 0) +
                    (shown_count - 1) * sep_len;
                try sgrBg(&buf, alloc, active_palette.barBg());
                if (cols > len + tokens_len + STATUS_RIGHT_MARGIN) {
                    try buf.appendNTimes(alloc, ' ', cols - len - tokens_len - STATUS_RIGHT_MARGIN);
                }
                var wrote_token = false;
                if (show_alt) {
                    _ = try writeLockedToken(&buf, alloc, alt_text, self.sticky_alt);
                    wrote_token = true;
                }
                if (show_shift) {
                    if (wrote_token) {
                        try writeSegmentSeparator(&buf, alloc);
                    }
                    _ = try writeLockedToken(&buf, alloc, shift_text, self.sticky_shift);
                    wrote_token = true;
                }
                if (show_tab) {
                    if (wrote_token) {
                        try writeSegmentSeparator(&buf, alloc);
                    }
                    // An action, not a toggle: tapping it types a Tab.
                    _ = try writeLockedToken(&buf, alloc, tab_text, false);
                    wrote_token = true;
                }
                if (show_esc) {
                    if (wrote_token) {
                        try writeSegmentSeparator(&buf, alloc);
                    }
                    _ = try writeLockedToken(&buf, alloc, esc_text, false);
                }
                // Keep the last action token off the terminal border.
                try sgrBg(&buf, alloc, active_palette.barBg());
                try buf.appendNTimes(alloc, ' ', STATUS_RIGHT_MARGIN);
            }
            self.commitMenuLayout(&layout);
        } else if (std.mem.eql(u8, self.mode, "enter_search")) {
            const parts = self.searchParts(cols);
            const label_cols = displayWidth(parts.label);
            const input_cols = displayWidth(parts.input);

            try sgrFgBg(&buf, alloc, active_palette.fg, active_palette.barBg());
            try sgrBold(&buf, alloc);
            try buf.appendSlice(alloc, parts.label);
            try buf.appendSlice(alloc, INPUT_OPEN);

            try sgrFgBg(&buf, alloc, active_palette.emph0, active_palette.barBg());
            try sgrBold(&buf, alloc);
            try buf.appendSlice(alloc, parts.input);

            // Insertion point (terminal cursor is placed here by screen.zig),
            // still inside the `[ ... ]` frame.
            try sgrFgBg(&buf, alloc, active_palette.fg, active_palette.barBg());
            try buf.appendSlice(alloc, " ");
            try buf.appendSlice(alloc, INPUT_CLOSE);
            // Key names in active_palette.emph0 to match tile key hints,
            // descriptions in active_palette.dim_fg.
            try writeInputHelp(&buf, alloc, parts.help);

            var layout = MenuLayout{};
            layout.clear(cols);
            const help_start = label_cols + INPUT_FRAME_COLS + input_cols;
            if (std.mem.indexOf(u8, parts.help, "Enter")) |off| {
                layout.add(help_start + off, help_start + off + "Enter".len, .{ .key = "Enter" });
            }
            if (std.mem.indexOf(u8, parts.help, "Esc")) |off| {
                layout.add(help_start + off, help_start + off + "Esc".len, .{ .key = "Esc" });
            }
            if (std.mem.indexOf(u8, parts.help, "Backspace")) |off| {
                layout.add(help_start + off, help_start + off + "Backspace".len, .{ .key = "Backspace" });
            }
            self.commitMenuLayout(&layout);
        } else if (self.status_hint) |hint| {
            // Keep the inline rename input visible if a stale notice is still
            // active; otherwise the notice takes over the line.
            if (std.mem.eql(u8, self.mode, "rename_tab") or std.mem.eql(u8, self.mode, "rename_pane")) {
                _ = try self.renderSecondLine(&buf, alloc, cols);
            } else {
                try sgrFgBg(&buf, alloc, active_palette.emph0, active_palette.barBg());
                try sgrBold(&buf, alloc);
                try buf.appendSlice(alloc, hint);
            }
        } else if (std.mem.eql(u8, self.mode, "theme")) {
            // Theme picker: numbered list of built-in themes
            _ = try self.renderThemeMenu(&buf, alloc, cols);
        } else if (std.mem.eql(u8, self.mode, "normal")) {
            // Normal mode: show a transient copy hint if one is active,
            // otherwise the usual mode tiles.
            if (self.copy_hint) |hint| {
                try sgrFgBg(&buf, alloc, active_palette.emph0, active_palette.barBg());
                try sgrBold(&buf, alloc);
                try buf.appendSlice(alloc, hint);
            } else {
                _ = try self.renderFirstLine(&buf, alloc, cols);
            }
        } else {
            // Other mode: show keybinding hints
            _ = try self.renderSecondLine(&buf, alloc, cols);
        }

        // Fill the remainder of the line with the chrome background.
        try sgrBg(&buf, alloc, active_palette.barBg());
        try buf.appendSlice(alloc, "\x1b[0K");
        try output.write(buf.items);
        try output.write("\x1b[0m");
        return self.inputCursorColumn(cols);
    }
};

// ---------------------------------------------------------------------------
// TabBar — single-line tab bar matching zeg tab-bar plugin
// ---------------------------------------------------------------------------

/// One visible tab tile, in display columns.
const TabTileLayout = struct {
    index: usize,
    /// Possibly truncated label (never split mid-UTF-8).
    label: []const u8,
    label_cols: usize,
    /// First display column of the tile (the space before the label).
    start: usize,
    /// One past the last display column of the tile.
    end: usize,
};

/// Display-column layout of the tab bar. Computed once per render and reused by
/// mouse hit-testing so rendering and clicking can never disagree.
const TabBarLayout = struct {
    pub const max_tiles = 64;

    prefix: []const u8 = "",
    prefix_cols: usize = 0,
    scroll_start: usize = 0,
    /// Tabs hidden behind the left ` ← +N ` indicator (0 = none).
    left_hidden: usize = 0,
    tiles: [max_tiles]TabTileLayout = undefined,
    tile_count: usize = 0,
    /// Tabs that did not fit on the right.
    hidden: usize = 0,
};

/// Tab bar component.
/// Renders session name prefix, tabs with arrow separators,
/// overflow indicators, and background fill.
///
/// Long labels are truncated to the columns that are actually available
/// ("omit the trailing characters") instead of dropping the tab: tab names,
/// pane titles and the session title are all capped at `MAX_TITLE_CHARS` (30)
/// characters, but even that can be wider than the bar.
pub const TabBar = struct {
    tabs: [][]const u8,
    active_idx: usize = 0,
    session_name: []const u8 = "",
    /// Cosmetic session title (display name). Rendered as `name: title` after
    /// the session name; empty means "no title, show the name only".
    session_title: ?[]const u8 = null,
    flash_inverse: bool = false,

    /// Session prefix text: ` Zeg (name) ` without a title, or
    /// ` Zeg (name: title) ` when a cosmetic title is set.
    fn formatPrefix(self: *const TabBar, allocator: std.mem.Allocator) ![]u8 {
        const title = self.session_title orelse "";
        if (title.len == 0) {
            return std.fmt.allocPrint(allocator, " Zeg ({s}) ", .{self.session_name});
        }
        return std.fmt.allocPrint(allocator, " Zeg ({s}: {s}) ", .{ self.session_name, title });
    }

    /// Format a tab label: use the tab name if set, otherwise "Tab #N".
    fn tabLabel(name: []const u8, index: usize, buf: *[32]u8) []const u8 {
        if (name.len > 0) return name;
        return std.fmt.bufPrint(buf, "Tab #{d}", .{index + 1}) catch "Tab";
    }

    /// Number of decimal digits in `n` (at least 1).
    fn digitCount(n: usize) usize {
        var v = n;
        var d: usize = 1;
        while (v >= 10) : (v /= 10) d += 1;
        return d;
    }

    /// Display width of the left overflow indicator (` ← +N ` = 5 + digits).
    fn leftIndicatorCols(n: usize) usize {
        return 5 + digitCount(n);
    }

    /// Display width of the right overflow indicator (` +N → ` = 5 + digits).
    fn rightIndicatorCols(n: usize) usize {
        return 5 + digitCount(n);
    }

    /// Compute the layout for `max_width` columns. `prefix_full` is the
    /// untruncated session prefix; `scratch` supplies storage for generated
    /// "Tab #N" labels (their slices are borrowed by `out`).
    fn computeLayout(
        self: *const TabBar,
        max_width: usize,
        prefix_full: []const u8,
        scratch: *[TabBarLayout.max_tiles][32]u8,
        out: *TabBarLayout,
    ) void {
        out.* = .{};
        if (self.tabs.len == 0 or max_width == 0) return;

        // ---- Session prefix: keep, truncate, or drop ----
        // Keep at least room for the leading separator plus a one-column tab.
        const min_tile_cols: usize = 4;
        var prefix = prefix_full;
        var prefix_cols = displayWidth(prefix);
        if (prefix_cols + min_tile_cols > max_width) {
            const room = max_width -| min_tile_cols;
            if (room >= 4) {
                prefix = truncateDisplayWidth(prefix, room);
                prefix_cols = displayWidth(prefix);
            } else {
                prefix = prefix[0..0];
                prefix_cols = 0;
            }
        }
        out.prefix = prefix;
        out.prefix_cols = prefix_cols;

        // ---- scroll_start: never hide the active tab ----
        // Position of the first tab after the leading separator / left indicator.
        const tabs_origin: usize = prefix_cols + 1;
        if (self.active_idx < self.tabs.len) {
            var try_start: usize = 0;
            while (try_start <= self.active_idx) : (try_start += 1) {
                var used: usize = 0;
                var found = false;
                for (self.tabs[try_start..], try_start..) |name, i| {
                    const w = displayWidth(tabLabel(name, i, &scratch[i % scratch.len])) + 3;
                    if (used + w > max_width -| tabs_origin) break;
                    used += w;
                    if (i == self.active_idx) {
                        found = true;
                        break;
                    }
                }
                if (found) {
                    out.scroll_start = try_start;
                    break;
                }
            }
        }

        // ---- Leading separator / left overflow indicator ----
        var pos: usize = prefix_cols;
        out.left_hidden = out.scroll_start;
        if (out.left_hidden > 0) {
            pos += leftIndicatorCols(out.left_hidden);
        }
        pos += 1; // separator after the prefix / left indicator

        // ---- Tiles (labels truncated to the available columns) ----
        for (self.tabs[out.scroll_start..], out.scroll_start..) |name, i| {
            const avail = max_width -| pos;
            if (avail < 3) break; // need at least " x "
            const label = tabLabel(name, i, &scratch[i % scratch.len]);
            const trailing_tabs = self.tabs.len -| i - 1;
            // Leave room for the right overflow indicator when more tabs follow.
            const reserve: usize = if (trailing_tabs > 0) rightIndicatorCols(trailing_tabs) else 0;
            var label_room = avail -| 2; // the spaces either side of the label
            if (reserve > 0 and label_room >= reserve + 1) label_room -= reserve;
            const shown = truncateDisplayWidth(label, label_room);
            const shown_cols = displayWidth(shown);
            if (shown_cols == 0) break;

            const tile_start = pos;
            pos += 1 + shown_cols + 1; // " label "
            if (pos < max_width) pos += 1; // trailing separator
            out.tiles[out.tile_count] = .{
                .index = i,
                .label = shown,
                .label_cols = shown_cols,
                .start = tile_start,
                .end = pos,
            };
            out.tile_count += 1;
        }

        out.hidden = self.tabs.len -| out.scroll_start -| out.tile_count;
    }

    /// Render tab bar into an allocator.
    /// Returns the rendered tab bar as an owned slice.
    pub fn render(self: *const TabBar, allocator: std.mem.Allocator, max_width: usize) ![]u8 {
        var buf = std.ArrayList(u8).empty;
        errdefer buf.deinit(allocator);
        try self.renderToBuf(&buf, allocator, max_width);
        return buf.toOwnedSlice(allocator);
    }

    fn renderToBuf(self: *const TabBar, buf: *std.ArrayList(u8), allocator: std.mem.Allocator, max_width: usize) !void {
        if (self.tabs.len == 0) return;

        const prefix_full = try self.formatPrefix(allocator);
        defer allocator.free(prefix_full);
        var scratch: [TabBarLayout.max_tiles][32]u8 = undefined;
        var layout: TabBarLayout = .{};
        self.computeLayout(max_width, prefix_full, &scratch, &layout);

        // Background fill first, so every branch starts from a clean bar.
        try sgrBg(buf, allocator, active_palette.barBg());
        try buf.appendSlice(allocator, "\x1b[0K");

        // Extremely narrow: no room for a tile; draw bare separators.
        if (layout.tile_count == 0) {
            if (max_width >= 1) {
                try sgrFgBg(buf, allocator, active_palette.fg, active_palette.barBg());
                try buf.appendSlice(allocator, ACTIVE_SEP);
            }
            return;
        }

        // Session prefix (already truncated by computeLayout).
        if (layout.prefix.len > 0) {
            try sgrFgBg(buf, allocator, active_palette.fg, active_palette.barBg());
            try sgrBold(buf, allocator);
            try buf.appendSlice(allocator, layout.prefix);
        }

        // Left overflow indicator or plain leading separator.
        if (layout.left_hidden > 0) {
            const left_msg = try std.fmt.allocPrint(allocator, " ← +{d} ", .{layout.left_hidden});
            defer allocator.free(left_msg);
            try sgrFgBg(buf, allocator, active_palette.fg, active_palette.unsel_bg);
            try sgrBold(buf, allocator);
            try buf.appendSlice(allocator, left_msg);
        }
        try sgrFgBg(buf, allocator, active_palette.fg, active_palette.barBg());
        try buf.appendSlice(allocator, ACTIVE_SEP);

        // Tiles, using the pre-computed (truncated) labels.
        for (layout.tiles[0..layout.tile_count], 0..) |tile, t| {
            const active = tile.index == self.active_idx;
            const alternate = t % 2 == 1;
            const tile_bg: u8 = if (active) active_palette.sel_bg else if (alternate) active_palette.alt_bg else active_palette.unsel_bg;
            const tab_fg: u8 = if (active) active_palette.sel_fg else active_palette.fg;

            try sgrFgBg(buf, allocator, tab_fg, tile_bg);
            try sgrBold(buf, allocator);
            if (active and self.flash_inverse) try buf.appendSlice(allocator, "\x1b[7m");
            try buf.append(allocator, ' ');
            try buf.appendSlice(allocator, tile.label);
            try buf.append(allocator, ' ');
            if (active and self.flash_inverse) try buf.appendSlice(allocator, "\x1b[27m");

            // Trailing separator (omitted when it would run past the bar edge).
            if (tile.end > tile.start + 2 + tile.label_cols) {
                try sgrFgBg(buf, allocator, active_palette.fg, active_palette.barBg());
                try buf.appendSlice(allocator, ACTIVE_SEP);
            }
        }

        // Right overflow indicator (only when it fits).
        if (layout.hidden > 0) {
            const right_msg = try std.fmt.allocPrint(allocator, " +{d} → ", .{layout.hidden});
            defer allocator.free(right_msg);
            const used = layout.tiles[layout.tile_count - 1].end;
            if (used + displayWidth(right_msg) <= max_width) {
                try sgrFgBg(buf, allocator, active_palette.fg, active_palette.unsel_bg);
                try sgrBold(buf, allocator);
                try buf.appendSlice(allocator, right_msg);
            }
        }
    }

    /// Write the tab bar at the top row of the terminal.
    pub fn renderToOutput(self: *const TabBar, output: anytype, cols: usize) !void {
        const alloc = output.allocator;
        try output.write("\x1b[1;1H");

        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(alloc);
        try self.renderToBuf(&buf, alloc, cols);
        try output.write(buf.items);
        try output.write("\x1b[0m");
    }

    /// Return which tab (if any) is at the given 0-based display column.
    /// Uses the exact same layout as rendering, so clicks always match the
    /// visible (possibly truncated) labels.
    pub fn tabIndexAtCol(self: *const TabBar, col: usize, max_width: usize) ?usize {
        if (self.tabs.len == 0) return null;

        const allocator = std.heap.page_allocator;
        const prefix_full = self.formatPrefix(allocator) catch return null;
        defer allocator.free(prefix_full);
        var scratch: [TabBarLayout.max_tiles][32]u8 = undefined;
        var layout: TabBarLayout = .{};
        self.computeLayout(max_width, prefix_full, &scratch, &layout);

        for (layout.tiles[0..layout.tile_count]) |tile| {
            if (col >= tile.start and col < tile.end) return tile.index;
        }
        return null;
    }
};

// ---------------------------------------------------------------------------
/// Display columns for one decoded code point (CJK/emoji/fullwidth are wide).
/// https://www.unicode.org/reports/tr11/
fn codepointWidth(cp: u21) usize {
    return if (cp >= 0x1100 and (cp >= 0x4E00 or
        cp == 0x2630 or // ☰ trigram — wide in many terminals
        cp == 0x3000 or
        (cp >= 0x3001 and cp <= 0xA4CF) or // CJK Symbols, Hiragana, Katakana, Bopomofo, Hangul, Kanbun, CJK Strokes, Yi
        (cp >= 0xA960 and cp <= 0xA97C) or // Hangul Jamo Extended-A
        (cp >= 0xAC00 and cp <= 0xD7A3) or // Hangul Syllables
        (cp >= 0xD7B0 and cp <= 0xD7FF) or // Hangul Jamo Extended-B
        (cp >= 0xF900 and cp <= 0xFAFF) or // CJK Compatibility Ideographs
        (cp >= 0xFE10 and cp <= 0xFE19) or // Vertical forms
        (cp >= 0xFE30 and cp <= 0xFE6F) or // CJK Compatibility Forms
        (cp >= 0xFF01 and cp <= 0xFF60) or // Fullwidth Forms
        (cp >= 0xFFE0 and cp <= 0xFFE6) or // Fullwidth Signs
        (cp >= 0x1F000 and cp <= 0x1FFFF) or // Emoji, Enclosed, Supplement
        (cp >= 0x20000 and cp <= 0x3FFFF))) @as(usize, 2) else 1; // CJK Extension B+
}

/// Compute the visual column width of a UTF-8 string (handles wide chars like emoji).
pub fn displayWidth(s: []const u8) usize {
    var cols: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(@as(u8, @intCast(s[i]))) catch {
            i += 1;
            cols += 1;
            continue;
        };
        if (i + seq_len > s.len) {
            i += 1;
            cols += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(s[i..][0..seq_len]) catch {
            i += 1;
            cols += 1;
            continue;
        };
        i += seq_len;
        cols += codepointWidth(cp);
    }
    return cols;
}

/// Truncate a UTF-8 string so its display width fits within `max_cols`.
/// Returns a prefix that is valid UTF-8 (never splits a multi-byte char).
pub fn truncateDisplayWidth(s: []const u8, max_cols: usize) []const u8 {
    if (max_cols == 0) return s[0..0];
    var cols: usize = 0;
    var i: usize = 0;
    while (i < s.len and cols < max_cols) {
        const seq_len = std.unicode.utf8ByteSequenceLength(@as(u8, @intCast(s[i]))) catch {
            i += 1;
            cols += 1;
            continue;
        };
        if (i + seq_len > s.len) break;
        const cp = std.unicode.utf8Decode(s[i..][0..seq_len]) catch {
            i += 1;
            cols += 1;
            continue;
        };
        const w = codepointWidth(cp);
        if (cols + w > max_cols) break;
        cols += w;
        i += seq_len;
    }
    return s[0..i];
}

/// Last part of `s` whose display width fits in `max_cols` (valid UTF-8).
pub fn truncateDisplayWidthRight(s: []const u8, max_cols: usize) []const u8 {
    var remaining = displayWidth(s);
    var start: usize = 0;
    while (remaining > max_cols and start < s.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(@as(u8, @intCast(s[start]))) catch 1;
        const drop = @min(seq_len, s.len - start);
        const cp = std.unicode.utf8Decode(s[start..][0..drop]) catch null;
        remaining -= if (cp) |c| @min(codepointWidth(c), remaining) else @min(drop, remaining);
        start += drop;
    }
    return s[start..];
}

/// Middle-elide `s` to `max_cols` display columns, writing into `buf`:
/// `"Vim: /Users…/file_tree.zig"`. Both ends stay visible (the tail is the
/// file name for editor titles). Returns a slice of `buf`, or of `s` when it
/// already fits.
pub fn truncateDisplayWidthMiddle(buf: []u8, s: []const u8, max_cols: usize) []const u8 {
    if (max_cols == 0 or s.len == 0) return s[0..0];
    if (displayWidth(s) <= max_cols) return s;
    const ellipsis = "…";
    if (max_cols <= 1) {
        if (buf.len < ellipsis.len) return s[0..0];
        @memcpy(buf[0..ellipsis.len], ellipsis);
        return buf[0..ellipsis.len];
    }
    const inner = max_cols - 1;
    const head_cols = inner / 2;
    const tail_cols = inner - head_cols;
    const head = truncateDisplayWidth(s, head_cols);
    const tail = truncateDisplayWidthRight(s, tail_cols);
    const need = head.len + ellipsis.len + tail.len;
    if (buf.len < need) return truncateDisplayWidth(s, max_cols);
    @memcpy(buf[0..head.len], head);
    @memcpy(buf[head.len..][0..ellipsis.len], ellipsis);
    @memcpy(buf[head.len + ellipsis.len ..][0..tail.len], tail);
    return buf[0..need];
}

// PaneFrame
// ---------------------------------------------------------------------------

/// Description of a stacked pane group's title bar.
///
/// The panes of the stack are drawn side by side as tabs
/// (`╔═│ [2/5] │ build │ logs │ shell │══╗`), with the active pane's title
/// highlighted in text only (no background, so it never merges with the tab
/// bar's selected tile above); tabs that do not fit are dropped starting with
/// the ones farthest from the active pane, so switching panes scrolls the
/// window along with the focus.
pub const StackTitleBar = struct {
    /// Left-hand indicator, drawn unchanged (e.g. `│ [2/5]`).
    indicator: []const u8,
    /// Titles of every pane in the stack, in creation order.
    titles: []const []const u8,
    /// 0-based index of the visible (active) pane in `titles`.
    focused: usize,
    /// ID of the visible pane; tags the rendered tab spans so a click can be
    /// matched to the stack it belongs to.
    visible_id: u32 = 0,
};

/// Separator that closes a complete stacked tab strip. Every segment of the
/// title bar is delimited by `│`: flush against the `═` border on the outside
/// and one space away from the text on the inside.
const STACK_STRIP_END = "│";
const STACK_STRIP_END_W: usize = 1;
/// Opening `│` before the first visible tab (or after the `…` when the left
/// side is elided), so every tab is delimited on both sides.
const STACK_STRIP_START_W: usize = 1;
/// `…` marker shown when titles are elided; the right-hand one is followed by
/// the closing `│` (so it costs two columns).
const STACK_MORE_LEFT_W: usize = 1;
const STACK_MORE_RIGHT_W: usize = 2;

/// A rendered tab on a stacked frame's top border. `start`/`end` are 0-based
/// screen columns; `index` is the pane's 0-based position in the stack
/// (creation order) and `visible_id` the pane that was displayed when the
/// frame was drawn (used to match clicks to the stack they belong to).
pub const StackTabSpan = struct { start: usize, end: usize, index: usize, visible_id: u32 };

/// Capacity of `StackTabSink` (a tab per pane of up to four stacks).
pub const MAX_STACK_TAB_SPANS: usize = 4 * utils.consts.MAX_PANES_PER_TAB;

/// Collects the tab spans of the stacked frames drawn in the last frame.
pub const StackTabSink = struct {
    spans: [MAX_STACK_TAB_SPANS]StackTabSpan = undefined,
    len: usize = 0,

    pub fn clear(self: *StackTabSink) void {
        self.len = 0;
    }

    pub fn add(self: *StackTabSink, span: StackTabSpan) void {
        if (self.len >= self.spans.len) return;
        self.spans[self.len] = span;
        self.len += 1;
    }

    /// Tab under `col` belonging to the stack shown as `visible_id`.
    pub fn hit(self: *const StackTabSink, visible_id: u32, col: usize) ?StackTabSpan {
        for (self.spans[0..self.len]) |span| {
            if (span.visible_id != visible_id) continue;
            if (col >= span.start and col < span.end) return span;
        }
        return null;
    }
};

/// Pane frame component — renders borders around panes using Unicode box-drawing.
pub const PaneFrame = struct {
    /// Append a decimal `usize` to `list` without leaking the intermediate
    /// buffer. `std.fmt.allocPrint` would return an owned slice that the
    /// caller must free; formatting into a stack buffer and copying avoids
    /// that (this is on the hot render path, called for every frame row).
    fn appendInt(list: *std.ArrayList(u8), allocator: std.mem.Allocator, value: usize) !void {
        var buf: [24]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{d}", .{value}) catch unreachable;
        try list.appendSlice(allocator, s);
    }

    /// Render a pane title as a styled header line.
    pub fn renderTitle(allocator: std.mem.Allocator, title: []const u8, max_width: usize) ![]u8 {
        if (max_width < 4) {
            if (max_width > 0 and title.len > 0) {
                return std.fmt.allocPrint(allocator, "{c}", .{title[0]});
            }
            return allocator.dupe(u8, "…");
        }
        var elide_buf: [1024]u8 = undefined;
        const display = truncateDisplayWidthMiddle(&elide_buf, title, max_width - 4);
        return std.fmt.allocPrint(allocator, "─ {s} ", .{display});
    }

    /// Reset all attributes, then apply an optional 256-color foreground and
    /// bold. Frame borders use this so styled title segments never leak into
    /// the rest of the border.
    fn frameStyle(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, fg: ?u8, bold: bool) !void {
        try buf.appendSlice(allocator, "\x1b[0m");
        if (fg) |c| try sgrFg(buf, allocator, c);
        if (bold) try sgrBold(buf, allocator);
    }

    /// Draw the title area of a stacked pane frame: the index/total indicator
    /// followed by one tab per pane of the stack. Returns the number of display
    /// columns written (never more than `avail`).
    fn appendStackTitle(
        buf: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
        bar: StackTitleBar,
        avail: usize,
        screen_x: usize,
        border_color: ?u8,
        sink: ?*StackTabSink,
    ) !usize {
        if (avail == 0) return 0;
        const border_fg: ?u8 = border_color;

        // Indicator: `│ [2/5]` + one space. Truncated when the pane is tiny.
        const ind_dw = displayWidth(bar.indicator);
        var used: usize = 0;
        if (ind_dw + 1 > avail) {
            const display = truncateDisplayWidth(bar.indicator, avail);
            try frameStyle(buf, allocator, border_fg orelse active_palette.emph0, true);
            try buf.appendSlice(allocator, display);
            return displayWidth(display);
        }
        try frameStyle(buf, allocator, border_fg orelse active_palette.emph0, true);
        try buf.appendSlice(allocator, bar.indicator);
        used += ind_dw + 1;
        try frameStyle(buf, allocator, border_fg, false);
        try buf.appendSlice(allocator, " ");

        const space = avail - used;
        used += try appendStackTabs(buf, allocator, bar, space, screen_x + used, border_fg, sink);

        // Leave the border style in place for the dashes that follow.
        try frameStyle(buf, allocator, border_fg, false);
        return used;
    }

    /// Total columns needed to draw tabs `lo..hi` plus separators and the `…`
    /// markers for the hidden sides.
    fn stackTabBlockWidth(tab_w: []const usize, lo: usize, hi: usize, total: usize) usize {
        var width: usize = STACK_STRIP_START_W;
        for (tab_w[lo..hi]) |w| width += w;
        if (hi > lo + 1) width += hi - lo - 1; // `│` separators
        if (lo > 0) width += STACK_MORE_LEFT_W; // left `…`
        // The strip is always closed by `│`; when titles are elided on the
        // right the `…` sits in front of it.
        if (hi < total) width += STACK_MORE_RIGHT_W else width += STACK_STRIP_END_W;
        return width;
    }

    /// Draw the stack's panes as tabs, keeping the window around the focused
    /// pane: titles are dropped from the far ends first, so switching panes
    /// scrolls hidden titles back into view. Returns the columns written.
    fn appendStackTabs(
        buf: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
        bar: StackTitleBar,
        space: usize,
        screen_x: usize,
        border_fg: ?u8,
        sink: ?*StackTabSink,
    ) !usize {
        const n = bar.titles.len;
        if (n == 0 or space < 3) return 0;
        const focused = @min(bar.focused, n - 1);

        var widths_buf: [utils.consts.MAX_PANES_PER_TAB]usize = undefined;
        const count = @min(n, widths_buf.len);
        for (0..count) |i| widths_buf[i] = displayWidth(bar.titles[i]) + 2;
        const tab_w = widths_buf[0..count];

        // Window around the focused tab. Growing alternates sides by distance
        // from the focus (ties go right), so the tabs that stay hidden are the
        // ones farthest from the focus and switching panes slides the window.
        var lo = focused;
        var hi = focused + 1;
        while (true) {
            const can_left = lo > 0;
            const can_right = hi < count;
            if (!can_left and !can_right) break;

            const left_dist: usize = if (can_left) focused - (lo - 1) else std.math.maxInt(usize);
            const right_dist: usize = if (can_right) hi - focused else std.math.maxInt(usize);
            const left_fits = can_left and stackTabBlockWidth(tab_w, lo - 1, hi, count) <= space;
            const right_fits = can_right and stackTabBlockWidth(tab_w, lo, hi + 1, count) <= space;

            // Nearest side first; fall back to the other when it does not fit.
            const prefer_left = left_dist < right_dist;
            if (prefer_left) {
                if (left_fits) {
                    lo -= 1;
                } else if (right_fits) {
                    hi += 1;
                } else break;
            } else {
                if (right_fits) {
                    hi += 1;
                } else if (left_fits) {
                    lo -= 1;
                } else break;
            }
        }

        // The focused tab alone may exceed the space (very narrow pane or a
        // long title): shrink it so the tab bar keeps its shape.
        var focused_width = tab_w[focused];
        const reserved = stackTabBlockWidth(tab_w, lo, hi, count) - focused_width;
        const max_focused = space -| reserved;
        if (focused_width > max_focused) focused_width = max_focused;

        var used: usize = 0;
        if (lo > 0) {
            try frameStyle(buf, allocator, active_palette.dim_fg, false);
            try buf.appendSlice(allocator, "…");
            used += 1;
        }
        // Opening separator: the strip is symmetric, so the first visible tab
        // is preceded by `│` just like the closing one on the right.
        try frameStyle(buf, allocator, active_palette.dim_fg, false);
        try buf.appendSlice(allocator, "│");
        used += STACK_STRIP_START_W;
        for (lo..hi) |idx| {
            if (idx > lo) {
                // `│` between tabs; the focused tab keeps its own padding.
                try frameStyle(buf, allocator, active_palette.dim_fg, false);
                try buf.appendSlice(allocator, "│");
                used += 1;
            }
            const start_col = screen_x + used;
            if (idx == focused) {
                const pad = focused_width -| 2;
                var elide_buf: [1024]u8 = undefined;
                const display = truncateDisplayWidthMiddle(&elide_buf, bar.titles[idx], pad);
                // Text-only highlight: a background here would touch the tab
                // bar's selected tile immediately above and read as one block.
                try frameStyle(buf, allocator, active_palette.emph0, true);
                try buf.appendSlice(allocator, " ");
                try buf.appendSlice(allocator, display);
                var trail = focused_width -| (1 + displayWidth(display));
                while (trail > 0) : (trail -= 1) try buf.appendSlice(allocator, " ");
            } else {
                const display = truncateDisplayWidth(bar.titles[idx], tab_w[idx] -| 2);
                try frameStyle(buf, allocator, active_palette.fg, false);
                try buf.appendSlice(allocator, " ");
                try buf.appendSlice(allocator, display);
                var trail = tab_w[idx] -| (1 + displayWidth(display));
                while (trail > 0) : (trail -= 1) try buf.appendSlice(allocator, " ");
            }
            used += if (idx == focused) focused_width else tab_w[idx];
            if (sink) |s| s.add(.{
                .start = start_col,
                .end = screen_x + used,
                .index = idx,
                .visible_id = bar.visible_id,
            });
        }
        if (hi < count) {
            // Elided on the right: close the strip with `│` right after the
            // `…`, so the separator mirrors the opening `│` on the left.
            try frameStyle(buf, allocator, active_palette.dim_fg, false);
            try buf.appendSlice(allocator, "…");
            try frameStyle(buf, allocator, border_fg orelse active_palette.emph0, true);
            try buf.appendSlice(allocator, STACK_STRIP_END);
            used += STACK_MORE_RIGHT_W;
        } else {
            // Complete strip: close it with `│` so both ends look the same.
            // The window selection above already reserved its column.
            try frameStyle(buf, allocator, border_fg orelse active_palette.emph0, true);
            try buf.appendSlice(allocator, STACK_STRIP_END);
            used += STACK_STRIP_END_W;
        }
        return used;
    }

    /// Render a pane frame as VTE escape sequences: top/bottom borders
    /// with title and left/right border characters.
    ///
    /// `border_color` — optional ANSI 256-color index for the frame border.
    /// `null` = default, 11 = yellow (focus), 216 = light orange (hover).
    /// `suffix` — optional right-aligned text on the top border (scroll info).
    /// `stack` — set for the panes of a stack: switches to the double-line top
    /// border and lets the stacked title bar draw either the classic
    /// index/total + title (`.simple`) or one tab per stacked pane (`.tab`).
    /// `tab_sink` — optional collector for the drawn tab spans (mouse clicks).
    pub fn renderFrame(
        output: anytype,
        x: usize,
        y: usize,
        width: usize,
        height: usize,
        title: []const u8,
        stack: ?StackTitleBar,
        suffix: ?[]const u8,
        term_cols: usize,
        term_rows: usize,
        border_color: ?u8,
        tab_sink: ?*StackTabSink,
    ) !void {
        const is_stacked = stack != null;
        const safe_w = if (x < term_cols) @min(width, term_cols - x) else 0;
        const safe_h = if (y < term_rows) @min(height, term_rows - y) else 0;
        if (safe_w < 2 or safe_h < 2) return;

        const allocator = output.allocator;

        // Emit border color prefix if specified
        const color_prefix: []const u8 = if (border_color) |bc|
            try std.fmt.allocPrint(allocator, "\x1b[38;5;{d}m", .{bc})
        else
            "";
        defer if (border_color != null) allocator.free(color_prefix);

        // Top border: "┌─<title>──<suffix>─┐" or "╔═<title>══<suffix>═╗"
        const tl = if (is_stacked) "╔═" else "┌─";
        const tr = if (is_stacked) "═╗" else "─┐";
        const hline = if (is_stacked) "═" else "─";
        var top = std.ArrayList(u8).empty;
        defer top.deinit(allocator);
        try top.appendSlice(allocator, "\x1b[");
        try appendInt(&top, allocator, y + 1);
        try top.appendSlice(allocator, ";");
        try appendInt(&top, allocator, x + 1);
        try top.appendSlice(allocator, "H");
        if (border_color != null) try top.appendSlice(allocator, color_prefix);
        try top.appendSlice(allocator, tl);

        const suffix_len = if (suffix) |s| s.len else 0;
        const suffix_dw = if (suffix) |s| displayWidth(s) else 0;
        const suffix_gap: usize = if (suffix_len > 0) 2 else 0; // " ─" before right border
        const content_width = safe_w -| 4; // minus "┌─" and "─┐"

        // Space the title area may use (the suffix keeps its right-aligned slot).
        const title_area = content_width -| (suffix_dw + suffix_gap);
        var title_used: usize = 0;
        if (stack) |bar| {
            title_used = try appendStackTitle(&top, allocator, bar, title_area, x + 2, border_color, tab_sink);
        } else {
            const title_dw = displayWidth(title);
            if (title_dw <= title_area) {
                if (title.len > 0) try top.appendSlice(allocator, title);
                title_used = title_dw;
            } else {
                var elide_buf: [1024]u8 = undefined;
                const display = truncateDisplayWidthMiddle(&elide_buf, title, title_area);
                try top.appendSlice(allocator, display);
                title_used = displayWidth(display);
            }
        }

        // Dashes fill the space between the title area and the suffix (or right
        // border). `title_used` is a display width, so wide characters and the
        // styled tab segments stay aligned.
        {
            var remaining: usize = content_width -| title_used -| suffix_dw -| suffix_gap;
            while (remaining > 0) : (remaining -= 1) try top.appendSlice(allocator, hline);
        }

        if (suffix) |s| {
            try top.appendSlice(allocator, " ");
            try top.appendSlice(allocator, s);
            try top.appendSlice(allocator, " ");
        }

        try top.appendSlice(allocator, tr);
        try top.appendSlice(allocator, "\x1b[0m");
        try output.write(top.items);

        // Bottom border: "└─<fill>─┘"
        var bottom = std.ArrayList(u8).empty;
        defer bottom.deinit(allocator);
        try bottom.appendSlice(allocator, "\x1b[");
        try appendInt(&bottom, allocator, y + safe_h);
        try bottom.appendSlice(allocator, ";");
        try appendInt(&bottom, allocator, x + 1);
        try bottom.appendSlice(allocator, "H");
        if (border_color != null) try bottom.appendSlice(allocator, color_prefix);
        try bottom.appendSlice(allocator, "└");
        var bw: usize = safe_w -| 2;
        while (bw > 0) : (bw -= 1) try bottom.appendSlice(allocator, "─");
        try bottom.appendSlice(allocator, "┘\x1b[0m");
        try output.write(bottom.items);

        // Left/right borders: │ at each row
        var row_idx: usize = 1;
        while (row_idx < safe_h -| 1) : (row_idx += 1) {
            var side = std.ArrayList(u8).empty;
            defer side.deinit(allocator);
            const ry = y + row_idx + 1;
            const lx = x + 1;
            const rx = x + safe_w;
            try side.appendSlice(allocator, "\x1b[");
            try appendInt(&side, allocator, ry);
            try side.appendSlice(allocator, ";");
            try appendInt(&side, allocator, lx);
            try side.appendSlice(allocator, "H");
            if (border_color != null) try side.appendSlice(allocator, color_prefix);
            try side.appendSlice(allocator, "│\x1b[");
            try appendInt(&side, allocator, ry);
            try side.appendSlice(allocator, ";");
            try appendInt(&side, allocator, rx);
            try side.appendSlice(allocator, "H");
            if (border_color != null) try side.appendSlice(allocator, color_prefix);
            try side.appendSlice(allocator, "│\x1b[0m");
            try output.write(side.items);
        }
    }
};

// ===========================================================================
// Tests
// ===========================================================================

test "zeg server ui components StatusBar 构造" {
    const bar = StatusBar{ .mode = "normal", .tab_name = "main" };
    try std.testing.expectEqualStrings("normal", bar.mode);
    try std.testing.expectEqualStrings("main", bar.tab_name);
}

test "zeg server ui components StatusBar 渲染" {
    const bar = StatusBar{ .mode = "normal", .tab_name = "main", .session_name = "zeg" };
    const rendered = try bar.render(std.testing.allocator, 80);
    defer std.testing.allocator.free(rendered);
    try std.testing.expect(rendered.len > 0);
}

test "zeg server ui components StatusBar pane mode keys" {
    const bar = StatusBar{ .mode = "pane", .tab_name = "main" };
    const hints = bar.getKeyHints();
    try std.testing.expect(hints.len >= 4);
    // Create group first, then Close right after it.
    try std.testing.expectEqualStrings("New pane", hints[0].long_text);
    try std.testing.expectEqualStrings("Split down", hints[1].long_text);
    try std.testing.expectEqualStrings("Stacked", hints[2].long_text);
    try std.testing.expectEqualStrings("Close", hints[3].long_text);
    // Focus sits just before the menu confirmation.
    try std.testing.expectEqualStrings("Change focus", hints[hints.len - 2].long_text);
    try std.testing.expectEqualStrings("Select pane", hints[hints.len - 1].long_text);

    var has_border = false;
    var has_export = false;
    var has_pin = false;
    var has_mouse = false;
    for (hints) |h| {
        if (std.mem.eql(u8, h.keys, "b") and std.mem.eql(u8, h.short_text, "Border")) has_border = true;
        if (std.mem.eql(u8, h.keys, "e") and std.mem.eql(u8, h.short_text, "Export")) {
            has_export = std.mem.eql(u8, h.long_text, "Export pane");
        }
        if (std.mem.eql(u8, h.keys, "i")) has_pin = true;
        if (std.mem.eql(u8, h.keys, "u")) has_mouse = true;
    }
    try std.testing.expect(has_border);
    // `e` opens the export-file-name prompt (was the removed embed/float entry).
    try std.testing.expect(has_export);
    // Pin is hidden while no floating panes are visible.
    try std.testing.expect(!has_pin);
    // The `u` mouse toggle entry was removed from the pane menu.
    try std.testing.expect(!has_mouse);

    // Pin appears only while floating panes are visible.
    const floating = StatusBar{ .mode = "pane", .tab_name = "main", .has_floating_panes = true };
    const fh = floating.getKeyHints();
    var has_pin_floating = false;
    for (fh) |h| {
        if (std.mem.eql(u8, h.keys, "i") and std.mem.eql(u8, h.short_text, "Pin")) has_pin_floating = true;
    }
    try std.testing.expect(has_pin_floating);
    // Floating variant keeps Focus before Select too.
    try std.testing.expectEqualStrings("Change focus", fh[fh.len - 2].long_text);
    try std.testing.expectEqualStrings("Select pane", fh[fh.len - 1].long_text);
}

test "zeg server ui components StatusBar locked mode" {
    const bar = StatusBar{ .mode = "locked", .tab_name = "main" };
    try std.testing.expect(bar.isLocked());
}

test "zeg server ui components StatusBar locked 菜单显示双击 Ctrl+q 摘离提示" {
    const Sink = struct {
        allocator: std.mem.Allocator,
        buf: std.ArrayList(u8) = .empty,

        fn write(self: *@This(), bytes: []const u8) !void {
            try self.buf.appendSlice(self.allocator, bytes);
        }
    };
    var sink = Sink{ .allocator = std.testing.allocator };
    defer sink.buf.deinit(std.testing.allocator);

    const bar = StatusBar{ .mode = "locked", .superkey = "CTRL", .session_name = "zeg" };
    _ = try bar.renderToOutput(&sink, 1, 200);

    // The locked status bar advertises the unlock key and the Ctrl+q
    // double-tap detach; there is no quit hint (quit lives in SESSION).
    try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "LOCKED") != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "Ctrl+q x2") != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "DETACH") != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "QUIT") == null);
}

test "zeg server ui components StatusBar locked 模式 web 保留单个 ALT 开关" {
    const Sink = struct {
        allocator: std.mem.Allocator,
        buf: std.ArrayList(u8) = .empty,

        fn write(self: *@This(), bytes: []const u8) !void {
            try self.buf.appendSlice(self.allocator, bytes);
        }
    };
    var sink = Sink{ .allocator = std.testing.allocator };
    defer sink.buf.deinit(std.testing.allocator);

    // With a web client attached the locked bar keeps a tappable ALT toggle,
    // even though the normal first-line ALT hints are not drawn. The
    // `Ctrl+q x2 DETACH` tile is not drawn at all there: a soft keyboard
    // cannot type it and, as a tap target, it would drop the client.
    {
        var layout = MenuLayout{};
        const bar = StatusBar{
            .mode = "locked",
            .superkey = "CTRL",
            .sticky_modifiers_available = true,
            .menu_layout = &layout,
        };
        _ = try bar.renderToOutput(&sink, 1, 80);
        try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "LOCKED") != null);
        try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "ALT +") != null);
        try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "SHIFT +") != null);
        try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, " TAB") != null);
        try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, " ESC") != null);
        try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "DETACH") == null);
        try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "Ctrl+q") == null);
        // The toggles are handled by the browser; only the unlock tile adds a
        // key click target (no quit target).
        try std.testing.expectEqual(@as(usize, 1), layout.len);
        for (layout.items[0..layout.len]) |item| switch (item.target) {
            .key => |key| try std.testing.expectEqualStrings("Ctrl q", key),
            .theme => {},
            .expand_main => {},
            .cycle_menu => {},
            .expand_alt => {},
            .detach => {},
        };
    }

    // Native terminals keep the previous locked bar (no dead ALT toggle).
    {
        sink.buf.clearRetainingCapacity();
        var layout = MenuLayout{};
        const bar = StatusBar{ .mode = "locked", .superkey = "CTRL", .menu_layout = &layout };
        _ = try bar.renderToOutput(&sink, 1, 80);
        try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "ALT +") == null);
        try std.testing.expectEqual(@as(usize, 2), layout.len);
    }

    // A narrow web bar drops ALT first, then SHIFT; TAB and ESC (the keys a
    // phone keyboard cannot type) are the last to go.
    {
        sink.buf.clearRetainingCapacity();
        var layout = MenuLayout{};
        const bar = StatusBar{
            .mode = "locked",
            .superkey = "CTRL",
            .sticky_modifiers_available = true,
            .menu_layout = &layout,
        };
        _ = try bar.renderToOutput(&sink, 1, 40);
        try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "ALT +") == null);
        try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "SHIFT +") != null);
        try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, " TAB") != null);
        try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, " ESC") != null);
        try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "DETACH") == null);
        try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "LOCKED") != null);
        try std.testing.expectEqual(@as(usize, 1), layout.len);
        // `│` separates the action tokens: SHIFT │ TAB │ ESC (ALT was dropped
        // here; the right-aligned group is padded, so only the later tokens
        // sit directly after a separator).
        const plain = try stripEscapeSequences(std.testing.allocator, sink.buf.items);
        defer std.testing.allocator.free(plain);
        try std.testing.expect(std.mem.indexOf(u8, plain, "SHIFT +") != null);
        try std.testing.expect(std.mem.indexOf(u8, plain, "TAB│ ESC") != null);
    }

    // Even narrower: ALT is dropped first, then SHIFT; TAB and ESC (the keys a
    // phone keyboard cannot type) stay longest, then only ESC remains.
    {
        sink.buf.clearRetainingCapacity();
        const bar = StatusBar{
            .mode = "locked",
            .superkey = "CTRL",
            .sticky_modifiers_available = true,
        };
        _ = try bar.renderToOutput(&sink, 1, 35);
        try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "ALT +") == null);
        try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "SHIFT +") == null);
        try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, " TAB") != null);
        try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, " ESC") != null);
        const plain = try stripEscapeSequences(std.testing.allocator, sink.buf.items);
        defer std.testing.allocator.free(plain);
        try std.testing.expect(std.mem.indexOf(u8, plain, "TAB│ ESC") != null);
    }
    {
        sink.buf.clearRetainingCapacity();
        const bar = StatusBar{
            .mode = "locked",
            .superkey = "CTRL",
            .sticky_modifiers_available = true,
        };
        _ = try bar.renderToOutput(&sink, 1, 25);
        try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "SHIFT +") == null);
        try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, " ESC") != null);
    }

    // Native bars keep the detach hint even when narrow (no ALT toggle exists).
    {
        sink.buf.clearRetainingCapacity();
        var layout = MenuLayout{};
        const bar = StatusBar{ .mode = "locked", .superkey = "CTRL", .menu_layout = &layout };
        _ = try bar.renderToOutput(&sink, 1, 40);
        try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "ALT +") == null);
        try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "DETACH") != null);
        try std.testing.expectEqual(@as(usize, 2), layout.len);
    }
}

test "zeg server ui components StatusBar status hint 优先于 pane 菜单" {
    const Sink = struct {
        allocator: std.mem.Allocator,
        buf: std.ArrayList(u8) = .empty,

        fn write(self: *@This(), bytes: []const u8) !void {
            try self.buf.appendSlice(self.allocator, bytes);
        }
    };
    var sink = Sink{ .allocator = std.testing.allocator };
    defer sink.buf.deinit(std.testing.allocator);

    // A non-copy notice (pane limit reached) must be visible in Pane mode too.
    const bar = StatusBar{
        .mode = "pane",
        .tab_name = "main",
        .status_hint = " Pane limit reached: max 32 panes per tab ",
    };
    _ = try bar.renderToOutput(&sink, 24, 200);
    try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "Pane limit reached") != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "Stacked") == null);

    // Text-input modes keep their inline input even with a stale notice.
    sink.buf.clearRetainingCapacity();
    const rename = StatusBar{
        .mode = "rename_pane",
        .status_hint = " Pane limit reached: max 32 panes per tab ",
        .rename_input = "abc",
    };
    _ = try rename.renderToOutput(&sink, 24, 200);
    try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "Rename Pane") != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "Pane limit reached") == null);
}

test "zeg server ui components StatusBar 一级菜单右侧全局快捷键" {
    const Sink = struct {
        allocator: std.mem.Allocator,
        buf: std.ArrayList(u8) = .empty,

        fn write(self: *@This(), bytes: []const u8) !void {
            try self.buf.appendSlice(self.allocator, bytes);
        }
    };
    var sink = Sink{ .allocator = std.testing.allocator };
    defer sink.buf.deinit(std.testing.allocator);

    const bar = StatusBar{ .mode = "normal", .tab_name = "main", .superkey = "CTRL" };

    // Wide terminal: left mode menu + full right area (keys + labels).
    _ = try bar.renderToOutput(&sink, 24, 200);
    try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "ALT +") != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "CTRL+f") != null);
    // "NEW" is unique to the right-side labels (the mode menu has no NEW).
    try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "NEW") != null);

    // Medium terminal: the full labels no longer fit, so the compact
    // (label-less) right area is used; it is still visible. (The width budget
    // shifted when the SESSION tile was appended to the left menu.)
    sink.buf.clearRetainingCapacity();
    _ = try bar.renderToOutput(&sink, 24, 160);
    try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "ALT +") != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "CTRL+f") != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "NEW") == null);

    // Narrow terminal: the hints collapse to the clickable token; the left
    // menu keeps all its keys (the `] SWITCH` hint stays clickable too).
    sink.buf.clearRetainingCapacity();
    _ = try bar.renderToOutput(&sink, 24, 70);
    try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "ALT +") != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "CTRL+f") == null);
    // The left menu is still rendered.
    try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "CTRL") != null);
}

test "zeg server ui components StatusBar 窄屏优先主菜单并折叠 ALT" {
    // Phones and narrow panes cannot fit the long mode menu. The remaining
    // columns belong to the mode tiles; the expanded `ALT +` hints are given
    // up for a clickable token (and dropped once even that does not fit).
    // Regression: the bar used to collapse to a bare `CTRL` (no tiles at all)
    // while the ALT hints were still drawn.
    for ([_]usize{ 70, 46, 40, 30, 20, 14 }) |cols| {
        var layout = MenuLayout{};
        const bar = StatusBar{ .mode = "normal", .tab_name = "main", .superkey = "CTRL", .menu_layout = &layout };
        const rendered = try bar.render(std.testing.allocator, cols);
        defer std.testing.allocator.free(rendered);

        // No expanded hints at these widths; the token survives while it fits.
        try std.testing.expect(std.mem.indexOf(u8, rendered, "CTRL+f") == null);
        // 22 = superkey prefix (9) + one key tile (4) + gap + ` ALT + ` (7).
        try std.testing.expectEqual(cols >= 22, std.mem.indexOf(u8, rendered, "ALT +") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "CTRL") != null);
        // The truncated menu still exposes clickable mode tiles.
        try std.testing.expect(layout.valid);
        try std.testing.expect(layout.len >= 1);
        for (layout.items[0..layout.len]) |item| {
            try std.testing.expect(item.end <= cols);
            const hit = layout.hit(item.start) orelse return error.TestUnexpectedResult;
            try std.testing.expect(hit.start == item.start);
        }
        // The first span is the clickable ` CTRL + ` prefix (it re-expands the
        // hints); the first mode tile after it is LOCK (Ctrl+q).
        const prefix_hit = layout.hit(0) orelse return error.TestUnexpectedResult;
        try std.testing.expect(prefix_hit.target == .expand_main);
        var lock_found = false;
        for (layout.items[0..layout.len]) |item| switch (item.target) {
            .key => |key| if (std.mem.eql(u8, key, "Ctrl q")) {
                lock_found = true;
            },
            .theme, .expand_main, .expand_alt, .cycle_menu, .detach => {},
        };
        if (cols >= 26) try std.testing.expect(lock_found);
        // The `] SWITCH` hint keeps its click target even when truncated.
        if (cols >= 14) {
            var switch_found = false;
            for (layout.items[0..layout.len]) |item| switch (item.target) {
                .cycle_menu => switch_found = true,
                .key, .theme, .expand_main, .expand_alt, .detach => {},
            };
            try std.testing.expect(switch_found);
        }
    }
}

test "zeg server ui components StatusBar 窄屏模式项优先于 ALT 快捷键" {
    // Whenever the global `ALT +` hints are drawn, the mode menu must be
    // complete: hints never take space away from a truncated mode menu.
    var col: usize = 1;
    while (col <= 240) : (col += 1) {
        var layout = MenuLayout{};
        const bar = StatusBar{ .mode = "normal", .tab_name = "main", .superkey = "CTRL", .menu_layout = &layout };
        const rendered = try bar.render(std.testing.allocator, col);
        defer std.testing.allocator.free(rendered);

        if (std.mem.indexOf(u8, rendered, "ALT +") == null) continue;
        // A collapsed ` ALT + ` token may share the line with a truncated
        // menu; only the expanded hints need the complete mode menu.
        var hints_expanded = false;
        for (layout.items[0..layout.len]) |item| switch (item.target) {
            .key => |key| if (std.mem.startsWith(u8, key, "Alt ")) {
                hints_expanded = true;
            },
            .theme, .expand_main, .expand_alt, .cycle_menu, .detach => {},
        };
        if (!hints_expanded) continue;

        // There is no FLOATING tile in the CTRL menu (floating panes live in
        // the ALT hints), so it is not required.
        for ([_]ModeAction{ .lock, .pane, .tab, .resize, .move_tab, .search, .theme, .toggle_mouse, .detach, .session }) |action| {
            var found = false;
            for (layout.items[0..layout.len]) |item| switch (item.target) {
                .key => |key| {
                    if (std.mem.eql(u8, key, action.clickKey())) found = true;
                },
                .theme => {},
                .expand_main => {},
                .cycle_menu => {},
                .expand_alt => {},
                .detach => {
                    if (action == .detach) found = true;
                },
            };
            try std.testing.expect(found);
        }
    }
}

test "zeg server ui components StatusBar 极窄屏只显示 superkey" {
    // Fewer columns than a single tile: keep the superkey label (truncated to
    // the width) and never fall back to the ALT hints.
    for ([_]usize{ 8, 5, 3 }) |cols| {
        const bar = StatusBar{ .mode = "normal", .superkey = "CTRL" };
        const rendered = try bar.render(std.testing.allocator, cols);
        defer std.testing.allocator.free(rendered);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "ALT +") == null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "C") != null);
    }
}

test "zeg server ui components StatusBar 一级菜单鼠标点击命中" {
    var layout = MenuLayout{};
    var bar = StatusBar{ .mode = "normal", .tab_name = "main", .session_name = "zeg", .menu_layout = &layout };
    const rendered = try bar.render(std.testing.allocator, 120);
    defer std.testing.allocator.free(rendered);

    try std.testing.expect(layout.valid);
    try std.testing.expect(layout.len > 0);

    // The superkey prefix itself is clickable (expands the collapsed hints);
    // the first mode tile is LOCK (Ctrl+q), then PANE (Ctrl+p).
    const prefix_hit = layout.hit(0) orelse return error.TestUnexpectedResult;
    try std.testing.expect(prefix_hit.target == .expand_main);
    var lock_found = false;
    for (layout.items[0..layout.len]) |item| switch (item.target) {
        .key => |key| if (std.mem.eql(u8, key, "Ctrl q")) {
            const hit = layout.hit(item.start) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings("Ctrl q", hit.target.key);
            lock_found = true;
        },
        .theme, .expand_main, .expand_alt, .cycle_menu, .detach => {},
    };
    try std.testing.expect(lock_found);

    // Hit-testing anywhere in the recorded span resolves to the same target,
    // and every span stays inside the rendered width.
    for (layout.items[0..layout.len]) |item| {
        try std.testing.expect(item.start < item.end);
        try std.testing.expect(item.end <= 120);
        const hit = layout.hit(item.start) orelse return error.TestUnexpectedResult;
        try std.testing.expect(hit.start == item.start and hit.end == item.end);
    }
}

test "zeg server ui components StatusBar 一级菜单右侧全局快捷键点击映射" {
    var layout = MenuLayout{};
    var bar = StatusBar{ .mode = "normal", .tab_name = "main", .menu_layout = &layout };
    const rendered = try bar.render(std.testing.allocator, 200);
    defer std.testing.allocator.free(rendered);

    try std.testing.expect(layout.valid);

    // The right-aligned area shares one `ALT +` prefix, so its tiles click
    // `Alt p` / `Alt t` / `Alt f` / `Alt a` (arrange = tile the floats 2x2),
    // and the trailing `CTRL+f` tile means Ctrl+Alt+f (new floating pane) —
    // not plain Ctrl+f (which now toggles fullscreen).
    const expected = [_][]const u8{ "Alt p", "Alt t", "Alt f", "Alt a", "Alt Ctrl f" };
    var right_idx: usize = 0;
    for (layout.items[0..layout.len]) |item| {
        switch (item.target) {
            .key => |key| {
                if (!std.mem.startsWith(u8, key, "Alt ")) continue;
                try std.testing.expect(right_idx < expected.len);
                try std.testing.expectEqualStrings(expected[right_idx], key);
                right_idx += 1;
            },
            .theme => {},
            .expand_main => {},
            .cycle_menu => {},
            .expand_alt => {},
            .detach => {},
        }
    }
    try std.testing.expectEqual(expected.len, right_idx);
}

test "zeg server ui components StatusBar 二级菜单鼠标点击命中" {
    var layout = MenuLayout{};
    var bar = StatusBar{ .mode = "pane", .tab_name = "main", .menu_layout = &layout };
    const rendered = try bar.render(std.testing.allocator, 160);
    defer std.testing.allocator.free(rendered);

    try std.testing.expect(layout.valid);
    var has_new = false;
    var has_close = false;
    for (layout.items[0..layout.len]) |item| {
        switch (item.target) {
            .key => |key| {
                if (std.mem.eql(u8, key, "n")) has_new = true;
                if (std.mem.eql(u8, key, "x")) has_close = true;
            },
            .theme => {},
            .expand_main => {},
            .cycle_menu => {},
            .expand_alt => {},
            .detach => {},
        }
        const hit = layout.hit(item.start) orelse return error.TestUnexpectedResult;
        try std.testing.expect(hit.start == item.start);
    }
    try std.testing.expect(has_new);
    try std.testing.expect(has_close);
    // Multi-key hints click their first alternative.
    try std.testing.expectEqualStrings("n", clickKeyForHint("n/r").?);
    try std.testing.expectEqualStrings("h", clickKeyForHint("h/j/k/l").?);
    try std.testing.expect(clickKeyForHint("Ctrl+q x2") == null);
}

test "zeg server ui components StatusBar 窄屏截断二级菜单每项可点击" {
    // Narrow enough that the long and short hint rows both overflow, so the
    // best-effort truncation path renders `...`. Every tile that is still
    // visible (including the ones right before the ellipsis) must stay
    // clickable; the span used to overshoot into the next tile, which made
    // every other hint miss its click target (`b Border`, `e Export`).
    var layout = MenuLayout{};
    var bar = StatusBar{ .mode = "pane", .tab_name = "main", .menu_layout = &layout };
    const rendered = try bar.render(std.testing.allocator, 100);
    defer std.testing.allocator.free(rendered);

    try std.testing.expect(layout.valid);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "Border") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "Export") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, MORE_MSG) != null);

    const expected = [_]struct { label: []const u8, key: []const u8 }{
        .{ .label = "New", .key = "n" },
        .{ .label = "Down", .key = "d" },
        .{ .label = "Stacked", .key = "s" },
        .{ .label = "Close", .key = "x" },
        .{ .label = "Fullscreen", .key = "f" },
        .{ .label = "Border", .key = "b" },
        .{ .label = "Title", .key = "t" },
        .{ .label = "Export", .key = "e" },
    };
    for (expected) |e| {
        const byte_off = std.mem.indexOf(u8, rendered, e.label) orelse return error.TestUnexpectedResult;
        const col = renderedWidth(rendered[0..byte_off]);
        const hit = layout.hit(col) orelse return error.TestUnexpectedResult;
        switch (hit.target) {
            .key => |key| try std.testing.expectEqualStrings(e.key, key),
            .theme => return error.TestUnexpectedResult,
            .expand_main => return error.TestUnexpectedResult,
            .cycle_menu, .expand_alt, .detach => return error.TestUnexpectedResult,
        }
    }
}

test "zeg server ui components StatusBar 菜单分隔符两侧样式一致" {
    const Sink = struct {
        allocator: std.mem.Allocator,
        buf: std.ArrayList(u8) = .empty,

        fn write(self: *@This(), bytes: []const u8) !void {
            try self.buf.appendSlice(self.allocator, bytes);
        }
    };
    var sink = Sink{ .allocator = std.testing.allocator };
    defer sink.buf.deinit(std.testing.allocator);

    const p = themes.DEFAULT_PALETTE;
    // Both the leading and trailing `│` around a menu tile must use the same
    // chrome foreground/background pair. Previously the trailing one reused
    // the tile background, which inverted it and left a hole after the text.
    const expected = try std.fmt.allocPrint(
        std.testing.allocator,
        "\x1b[38;5;{d};48;5;{d}m",
        .{ p.fg, p.bg },
    );
    defer std.testing.allocator.free(expected);

    for ([_][]const u8{ "locked", "normal", "pane", "theme" }) |mode| {
        sink.buf.clearRetainingCapacity();
        const bar = StatusBar{ .mode = mode, .superkey = "CTRL", .session_name = "zeg" };
        _ = try bar.renderToOutput(&sink, 1, 200);

        var idx: usize = 0;
        var count: usize = 0;
        while (std.mem.indexOfPos(u8, sink.buf.items, idx, ACTIVE_SEP)) |pos| {
            count += 1;
            try std.testing.expect(std.mem.endsWith(u8, sink.buf.items[0..pos], expected));
            idx = pos + ACTIVE_SEP.len;
        }
        try std.testing.expect(count >= 1);
        // The secondary (keybind-hint) menu is closed at the end too: a prefix
        // separator plus one before/after each hint. At 200 columns the pane
        // hints fit on one line, so count == hints.len + 1.
        if (std.mem.eql(u8, mode, "pane")) {
            try std.testing.expectEqual(bar.getKeyHints().len + 1, count);
        }
    }
}

test "zeg server ui components StatusBar normal 一级菜单含 THEME" {
    const bar = StatusBar{ .mode = "normal", .session_name = "zeg" };
    const rendered = try bar.render(std.testing.allocator, 200);
    defer std.testing.allocator.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "THEME") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, rendered, 'y') != null);
}

test "zeg server ui components StatusBar theme 菜单渲染" {
    const bar = StatusBar{ .mode = "theme", .active_theme = 1 };
    // At 200 columns every built-in name fits in full.
    const rendered = try bar.render(std.testing.allocator, 200);
    defer std.testing.allocator.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, " Theme ") != null);
    // SGR escapes sit between the number and the name, so match the labels.
    try std.testing.expect(std.mem.indexOf(u8, rendered, "1") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "Default") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "Dracula") != null);
    // The picker ends with a clickable cancel hint (its two halves carry
    // different colours, so compare the escape-free text).
    const plain = try stripEscapeSequences(std.testing.allocator, rendered);
    defer std.testing.allocator.free(plain);
    try std.testing.expect(std.mem.endsWith(u8, plain, " Esc:cancel "));
}

/// Columns the theme picker spends before its first item (` Theme ` plus the
/// separator that follows it).
const THEME_MENU_PREFIX_COLS: usize = " Theme ".len + 1;

/// Width at which the theme picker can show every built-in name in full next to
/// the trailing ` Esc:cancel ` hint.
///
/// Derived from the same numbers `renderThemeMenu` uses so that adding or
/// renaming a theme cannot silently invalidate the narrow-width assertions
/// below (the name length is part of the threshold).
fn themeMenuFullWidth() usize {
    var width: usize = THEME_MENU_PREFIX_COLS + StatusBar.THEME_EXIT_LABEL.len;
    for (themes.builtin, 0..) |t, i| {
        var num_buf: [4]u8 = undefined;
        width += StatusBar.themeNumber(i, &num_buf).len + displayWidth(t.name) + 3;
    }
    return width;
}

test "zeg server ui components StatusBar theme 菜单窄屏缩短名称再退化为选项" {
    const alloc = std.testing.allocator;
    const full_w = themeMenuFullWidth();

    // `full_w` columns is exactly enough for every full name + ` Esc:cancel `.
    {
        var layout = MenuLayout{};
        const bar = StatusBar{ .mode = "theme", .menu_layout = &layout };
        const rendered = try bar.render(alloc, full_w);
        defer alloc.free(rendered);
        const plain = try stripEscapeSequences(alloc, rendered);
        defer alloc.free(plain);
        try std.testing.expect(std.mem.indexOf(u8, plain, "Solarized Light") != null);
        try std.testing.expect(std.mem.endsWith(u8, plain, " Esc:cancel "));
        try std.testing.expectEqual(@as(usize, 10), layout.len);
        try std.testing.expectEqual(full_w, renderedWidth(rendered));
    }

    // One column less: names are shortened to a common cap, still all themes.
    {
        var layout = MenuLayout{};
        const bar = StatusBar{ .mode = "theme", .menu_layout = &layout };
        const rendered = try bar.render(alloc, full_w - 1);
        defer alloc.free(rendered);
        const plain = try stripEscapeSequences(alloc, rendered);
        defer alloc.free(plain);
        // Solarized Dark/Light use their dedicated short labels here; the
        // full names only appear in the wide `full` tier.
        try std.testing.expect(std.mem.indexOf(u8, plain, "Dark") != null);
        try std.testing.expect(std.mem.indexOf(u8, plain, "Light") != null);
        try std.testing.expect(std.mem.indexOf(u8, plain, "Solarized Light") == null);
        try std.testing.expectEqual(@as(usize, 10), layout.len);
        try std.testing.expect(renderedWidth(rendered) <= full_w - 1);
    }

    // The narrowest width whose common name cap is still five characters:
    // long names are cut (Default -> Defau) instead of falling back to numbers.
    {
        var width: usize = full_w;
        while (width > THEME_MENU_PREFIX_COLS) : (width -= 1) {
            if (StatusBar.themeShortNameCap(width - THEME_MENU_PREFIX_COLS) == 5) break;
        }
        try std.testing.expect(StatusBar.themeShortNameCap(width - THEME_MENU_PREFIX_COLS) == 5);

        var layout = MenuLayout{};
        const bar = StatusBar{ .mode = "theme", .menu_layout = &layout };
        const rendered = try bar.render(alloc, width);
        defer alloc.free(rendered);
        const plain = try stripEscapeSequences(alloc, rendered);
        defer alloc.free(plain);
        try std.testing.expect(std.mem.indexOf(u8, plain, "Defau") != null);
        try std.testing.expect(std.mem.indexOf(u8, plain, "Default") == null);
        try std.testing.expectEqual(@as(usize, 10), layout.len);
        try std.testing.expect(renderedWidth(rendered) <= width);
    }

    // 70 columns: shortened names would be too cryptic, so only ` N ` options.
    {
        var layout = MenuLayout{};
        const bar = StatusBar{ .mode = "theme", .menu_layout = &layout };
        const rendered = try bar.render(alloc, 70);
        defer alloc.free(rendered);
        const plain = try stripEscapeSequences(alloc, rendered);
        defer alloc.free(plain);
        try std.testing.expect(std.mem.indexOf(u8, plain, "Def") == null);
        try std.testing.expect(std.mem.indexOf(u8, plain, " 1 ") != null);
        try std.testing.expect(std.mem.indexOf(u8, plain, " 9 ") != null);
        try std.testing.expectEqual(@as(usize, 10), layout.len);
        try std.testing.expect(renderedWidth(rendered) <= 70);
    }

    // 30 columns: the numbered options themselves are truncated, but the
    // ` Esc:cancel ` hint stays reachable.
    {
        var layout = MenuLayout{};
        const bar = StatusBar{ .mode = "theme", .menu_layout = &layout };
        const rendered = try bar.render(alloc, 30);
        defer alloc.free(rendered);
        const plain = try stripEscapeSequences(alloc, rendered);
        defer alloc.free(plain);
        try std.testing.expect(std.mem.endsWith(u8, plain, " Esc:cancel "));
        try std.testing.expectEqual(@as(usize, 4), layout.len);
        try std.testing.expect(renderedWidth(rendered) <= 30);
    }
}

test "zeg server ui components StatusBar theme 菜单结尾 Esc 可点击退出" {
    var layout = MenuLayout{};
    const bar = StatusBar{ .mode = "theme", .active_theme = 0, .menu_layout = &layout };
    const rendered = try bar.render(std.testing.allocator, 200);
    defer std.testing.allocator.free(rendered);

    try std.testing.expect(layout.valid);
    // Every theme plus the trailing exit tile.
    try std.testing.expectEqual(themes.builtin.len + 1, layout.len);
    const last = layout.items[layout.len - 1];
    switch (last.target) {
        .key => |key| try std.testing.expectEqualStrings("Esc", key),
        .theme => return error.TestUnexpectedResult,
        .expand_main => return error.TestUnexpectedResult,
        .cycle_menu, .expand_alt, .detach => return error.TestUnexpectedResult,
    }

    const plain = try stripEscapeSequences(std.testing.allocator, rendered);
    defer std.testing.allocator.free(plain);
    try std.testing.expectEqualStrings(" Esc:cancel ", sliceByColumns(plain, last.start, last.end));
    // The cancel hint reuses the unselected theme-tile colours: `Esc` in the
    // shortcut/number colour (`emph0`) and `:cancel` in the name colour (`fg`).
    // It always sits on `unsel_bg` — never on the alternating background,
    // because it is an action and not one of the theme options.
    const expected_key = try std.fmt.allocPrint(
        std.testing.allocator,
        "\x1b[38;5;{d};48;5;{d}m\x1b[1m Esc",
        .{ themes.DEFAULT_PALETTE.emph0, themes.DEFAULT_PALETTE.unsel_bg },
    );
    defer std.testing.allocator.free(expected_key);
    try std.testing.expect(std.mem.indexOf(u8, rendered, expected_key) != null);
    const expected_action = try std.fmt.allocPrint(
        std.testing.allocator,
        "\x1b[38;5;{d};48;5;{d}m\x1b[1m:cancel ",
        .{ themes.DEFAULT_PALETTE.fg, themes.DEFAULT_PALETTE.unsel_bg },
    );
    defer std.testing.allocator.free(expected_action);
    try std.testing.expect(std.mem.indexOf(u8, rendered, expected_action) != null);
}

test "zeg server ui components StatusBar theme 菜单顺序与内建列表一致" {
    const alloc = std.testing.allocator;
    const bar = StatusBar{ .mode = "theme", .active_theme = 0 };
    const rendered = try bar.render(alloc, 400);
    defer alloc.free(rendered);
    const plain = try stripEscapeSequences(alloc, rendered);
    defer alloc.free(plain);

    // The picker must list the themes in `themes.builtin` order, each right
    // after its 1-based number: that numbering is what the number keys apply.
    var prev: usize = 0;
    for (themes.builtin, 0..) |t, i| {
        const pos = std.mem.indexOfPos(u8, plain, prev, t.name) orelse
            return error.TestUnexpectedResult;
        var num_buf: [8]u8 = undefined;
        const num = try std.fmt.bufPrint(&num_buf, "{d}:", .{i + 1});
        try std.testing.expect(pos >= num.len);
        try std.testing.expectEqualStrings(num, plain[pos - num.len .. pos]);
        prev = pos + t.name.len;
    }
}

test "zeg server ui components StatusBar 二级菜单交替底色" {
    const alloc = std.testing.allocator;
    // Solarized Light is where the stripe is obvious: its alternate tile
    // background is a different hue from the plain one.
    const p = themes.builtin[themes.indexOfName("Solarized Light").?].palette;
    setActivePalette(p);
    defer setActivePalette(themes.DEFAULT_PALETTE);

    // First hint on `unsel_bg`, second on `alt_bg`, in both SEARCH and SCROLL.
    const cases = [_]struct { mode: []const u8, plain: []const u8, striped: []const u8 }{
        .{ .mode = "scroll", .plain = "j/k", .striped = "d/u" },
        // SEARCH: first hint `s Search`, second `Ctrl s Scroll mode`.
        .{ .mode = "search", .plain = "s", .striped = "Ctrl s" },
    };
    for (cases) |case| {
        const plain = try std.fmt.allocPrint(alloc, "\x1b[38;5;{d};48;5;{d}m\x1b[1m{s}", .{ p.emph0, p.unsel_bg, case.plain });
        defer alloc.free(plain);
        const striped = try std.fmt.allocPrint(alloc, "\x1b[38;5;{d};48;5;{d}m\x1b[1m{s}", .{ p.emph0, p.alt_bg, case.striped });
        defer alloc.free(striped);

        const bar = StatusBar{ .mode = case.mode };
        const rendered = try bar.render(alloc, 200);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.indexOf(u8, rendered, plain) != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, striped) != null);
    }
}

test "zeg server ui components StatusBar copy 菜单 v 起选后标题为 Selecting 并只给标题加底色" {
    const alloc = std.testing.allocator;
    const p = themes.DEFAULT_PALETTE;

    // No selection yet: the `v` tile reads `Select` in the plain tile
    // colours, like every other inactive hint.
    {
        const bar = StatusBar{ .mode = "copy" };
        const rendered = try bar.render(alloc, 200);
        defer alloc.free(rendered);

        const key = try std.fmt.allocPrint(alloc, "\x1b[38;5;{d};48;5;{d}m\x1b[1mv", .{ p.emph0, p.unsel_bg });
        defer alloc.free(key);
        try std.testing.expect(std.mem.indexOf(u8, rendered, key) != null);

        const label = try std.fmt.allocPrint(alloc, "\x1b[38;5;{d};48;5;{d}m\x1b[1m Begin selection ", .{ p.fg, p.unsel_bg });
        defer alloc.free(label);
        try std.testing.expect(std.mem.indexOf(u8, rendered, label) != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "Selecting") == null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "v/Space") == null);
    }

    // `v` started a selection: the tile renames itself to `Selecting` and its
    // title takes the secondary-menu title colours (`sel_fg` on `sel_bg`,
    // bold). The key cell keeps its normal colour and tile background, so only
    // the title reads as the menu heading.
    {
        const bar = StatusBar{ .mode = "copy", .copy_selecting = true };
        const rendered = try bar.render(alloc, 200);
        defer alloc.free(rendered);

        const key = try std.fmt.allocPrint(alloc, "\x1b[38;5;{d};48;5;{d}m\x1b[1mv", .{ p.emph0, p.unsel_bg });
        defer alloc.free(key);
        try std.testing.expect(std.mem.indexOf(u8, rendered, key) != null);

        const label = try std.fmt.allocPrint(alloc, "\x1b[38;5;{d};48;5;{d}m\x1b[1m Selecting ", .{ p.sel_fg, p.sel_bg });
        defer alloc.free(label);
        try std.testing.expect(std.mem.indexOf(u8, rendered, label) != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, " Begin selection ") == null);

        // The key must not pick up the marked background or title colour...
        const key_marked = try std.fmt.allocPrint(alloc, "\x1b[38;5;{d};48;5;{d}m\x1b[1mv", .{ p.emph0, p.sel_bg });
        defer alloc.free(key_marked);
        try std.testing.expect(std.mem.indexOf(u8, rendered, key_marked) == null);
        const key_title_fg = try std.fmt.allocPrint(alloc, "\x1b[38;5;{d};48;5;{d}m\x1b[1mv", .{ p.sel_fg, p.sel_bg });
        defer alloc.free(key_title_fg);
        try std.testing.expect(std.mem.indexOf(u8, rendered, key_title_fg) == null);

        // ...and the title must not keep the plain hint foreground.
        const plain_label = try std.fmt.allocPrint(alloc, "\x1b[38;5;{d};48;5;{d}m\x1b[1m Selecting ", .{ p.fg, p.sel_bg });
        defer alloc.free(plain_label);
        try std.testing.expect(std.mem.indexOf(u8, rendered, plain_label) == null);
    }
}

test "zeg server ui components StatusBar 一级菜单严格交替底色" {
    const alloc = std.testing.allocator;
    const bar = StatusBar{ .mode = "normal", .superkey = "CTRL", .session_name = "zeg" };

    // The whole first line alternates: LOCK/PANE/TAB/SEARCH/RESIZE/MOVE/THEME/
    // MOUSE/DETACH/SESSION -> plain, striped, plain, striped, ...
    for (bar.modeTiles(), 0..) |tile, i| {
        try std.testing.expectEqual(i % 2 == 1, tile.alternate);
    }

    // SEARCH/SCROLL is one of the striped tiles (it used to be plain, which
    // left three neighbouring tiles on the same background).
    const p = themes.builtin[themes.indexOfName("Solarized Light").?].palette; // the stripe is visible.
    setActivePalette(p);
    defer setActivePalette(themes.DEFAULT_PALETTE);
    const expected = try std.fmt.allocPrint(
        alloc,
        "\x1b[38;5;{d};48;5;{d}m\x1b[1mSEARCH/SCROLL ",
        .{ p.fg, p.alt_bg },
    );
    defer alloc.free(expected);
    const rendered = try bar.render(alloc, 200);
    defer alloc.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, expected) != null);
}

test "zeg server ui components setActivePalette 影响渲染" {
    const before = try (StatusBar{ .mode = "normal" }).render(std.testing.allocator, 80);
    defer std.testing.allocator.free(before);
    setActivePalette(themes.builtin[themes.indexOfName("Dracula").?].palette);
    defer setActivePalette(themes.DEFAULT_PALETTE);
    const after = try (StatusBar{ .mode = "normal" }).render(std.testing.allocator, 80);
    defer std.testing.allocator.free(after);
    try std.testing.expect(!std.mem.eql(u8, before, after));
}

test "zeg server ui components TabBar 构造" {
    var tabs_list = [_][]const u8{ "tab1", "tab2" };
    const bar = TabBar{ .tabs = &tabs_list, .active_idx = 0 };
    try std.testing.expectEqual(@as(usize, 0), bar.active_idx);
}

test "zeg server ui components TabBar 渲染" {
    var tabs_list = [_][]const u8{ "one", "two" };
    const bar = TabBar{ .tabs = &tabs_list, .active_idx = 1 };
    const rendered = try bar.render(std.testing.allocator, 40);
    defer std.testing.allocator.free(rendered);
    try std.testing.expect(rendered.len > 0);
}

test "zeg server ui components TabBar overflow" {
    var tabs_list = [_][]const u8{ "tab1", "tab2", "tab3", "tab4", "tab5", "tab6", "tab7", "tab8" };
    const bar = TabBar{ .tabs = &tabs_list, .active_idx = 3 };
    const rendered = try bar.render(std.testing.allocator, 40);
    defer std.testing.allocator.free(rendered);
    // Should fit within allocated width (or at least not crash)
    try std.testing.expect(rendered.len > 0);
}

test "zeg server ui components PaneFrame 标题" {
    const title = try PaneFrame.renderTitle(std.testing.allocator, "bash", 20);
    defer std.testing.allocator.free(title);
    try std.testing.expect(title.len > 0);
}

test "zeg server ui components PaneFrame renderFrame 无内存泄漏" {
    // Regression test: renderFrame used to build the cursor-position escapes
    // with `std.fmt.allocPrint` and never free the result, leaking a couple of
    // small allocations per border row on every rendered frame. Running it
    // under `std.testing.allocator` fails the test if any of them leak.
    const Sink = struct {
        allocator: std.mem.Allocator,
        buf: std.ArrayList(u8) = .empty,

        fn write(self: *@This(), bytes: []const u8) !void {
            try self.buf.appendSlice(self.allocator, bytes);
        }
    };
    var sink = Sink{ .allocator = std.testing.allocator };
    defer sink.buf.deinit(std.testing.allocator);

    try PaneFrame.renderFrame(&sink, 2, 1, 24, 6, "bash", null, "SCROLL: 1/2", 80, 24, 11, null);
    try PaneFrame.renderFrame(&sink, 0, 0, 40, 10, "plugin", .{
        .indicator = "☰[1/2]",
        .titles = &.{ "plugin", "shell" },
        .focused = 0,
    }, null, 80, 24, null, null);
    try std.testing.expect(sink.buf.items.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "bash") != null);
}

const FrameSink = struct {
    allocator: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,

    fn write(self: *@This(), bytes: []const u8) !void {
        try self.buf.appendSlice(self.allocator, bytes);
    }
};

/// The top border of a rendered frame (plain text), up to and including `╗`.
/// The side borders are drawn as separate `│` runs, so tests must not look for
/// separator characters in the whole frame text.
fn topBorderOf(plain: []const u8) []const u8 {
    const end = std.mem.indexOf(u8, plain, "╗") orelse return plain;
    return plain[0 .. end + "╗".len];
}

/// Render a stacked frame's top border and return its plain (SGR-stripped) text.
fn renderStackFrame(
    alloc: std.mem.Allocator,
    sink: *FrameSink,
    spans: *StackTabSink,
    titles: []const []const u8,
    focused: usize,
    width: usize,
) ![]u8 {
    var ind_buf: [32]u8 = undefined;
    const indicator = try std.fmt.bufPrint(&ind_buf, "│ [{d}/{d}]", .{ focused + 1, titles.len });
    sink.buf.clearRetainingCapacity();
    spans.clear();
    try PaneFrame.renderFrame(sink, 0, 0, width, 6, "", .{
        .indicator = indicator,
        .titles = titles,
        .focused = focused,
        .visible_id = 7,
    }, null, 120, 24, null, spans);
    return stripEscapeSequences(alloc, sink.buf.items);
}

test "zeg server ui components PaneFrame stacked tab 模式并列显示并高亮焦点" {
    const alloc = std.testing.allocator;
    var sink = FrameSink{ .allocator = alloc };
    defer sink.buf.deinit(alloc);
    var spans = StackTabSink{};

    const titles = [_][]const u8{ "alpha", "bravo", "charlie" };
    const plain = try renderStackFrame(alloc, &sink, &spans, &titles, 1, 60);
    defer alloc.free(plain);

    const top = topBorderOf(plain);
    try std.testing.expect(std.mem.indexOf(u8, top, "╔═│ [2/3]") != null);
    // The first tab is opened by its own `│`, mirroring the closing one.
    try std.testing.expect(std.mem.indexOf(u8, top, "│ [2/3] │ alpha") != null);
    // A complete strip is closed by a `│` flush against the `═` filler.
    try std.testing.expect(std.mem.indexOf(u8, top, "charlie │═") != null);
    const a = std.mem.indexOf(u8, top, "alpha").?;
    const b = std.mem.indexOf(u8, top, "bravo").?;
    const c = std.mem.indexOf(u8, top, "charlie").?;
    try std.testing.expect(a < b and b < c);

    // The focused tab highlights its text only (emphasis colour + bold, no
    // background) so it does not merge with the tab bar above.
    const p = themes.DEFAULT_PALETTE;
    const active = try std.fmt.allocPrint(alloc, "\x1b[0m\x1b[38;5;{d}m\x1b[1m bravo ", .{p.emph0});
    defer alloc.free(active);
    try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, active) != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, "48;5;") == null);
    // Other titles keep the plain frame foreground.
    const inactive = try std.fmt.allocPrint(alloc, "\x1b[38;5;{d}m alpha ", .{p.fg});
    defer alloc.free(inactive);
    try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, inactive) != null);

    // One click span per tab, left to right, tagged with the visible pane id.
    try std.testing.expectEqual(@as(usize, 3), spans.len);
    for (spans.spans[0..spans.len], 0..) |span, i| {
        try std.testing.expectEqual(i, span.index);
        try std.testing.expectEqual(@as(u32, 7), span.visible_id);
        try std.testing.expect(span.start < span.end);
    }
    try std.testing.expect(spans.spans[0].end <= spans.spans[1].start);
    // The spans land right after "╔═", the indicator and the opening `│`.
    try std.testing.expectEqual(@as(usize, 2 + displayWidth("│ [2/3]") + 2), spans.spans[0].start);
    // Click hit-testing resolves the middle tab.
    const hit = spans.hit(7, spans.spans[1].start + 1).?;
    try std.testing.expectEqual(@as(usize, 1), hit.index);
    try std.testing.expect(spans.hit(8, spans.spans[1].start) == null);
}

test "zeg server ui components PaneFrame stacked tab 模式按焦点裁剪并滚动标题" {
    const alloc = std.testing.allocator;
    var sink = FrameSink{ .allocator = alloc };
    defer sink.buf.deinit(alloc);
    var spans = StackTabSink{};

    const titles = [_][]const u8{ "p1", "p2", "p3", "p4", "p5", "p6" };

    // Focus on the first pane: the window starts at the left, the right side
    // is elided (no left marker).
    {
        const plain = try renderStackFrame(alloc, &sink, &spans, &titles, 0, 24);
        defer alloc.free(plain);
        const top = topBorderOf(plain);
        try std.testing.expect(std.mem.indexOf(u8, top, "p1") != null);
        try std.testing.expect(std.mem.indexOf(u8, top, "p2") != null);
        try std.testing.expect(std.mem.indexOf(u8, top, "p3") == null);
        try std.testing.expect(std.mem.indexOf(u8, top, "…") != null);
        // No left elision: the opening `│` sits right after the indicator.
        try std.testing.expect(std.mem.indexOf(u8, top, "│ [1/6] │ p1") != null);
        // Truncated on the right: the `…` is closed by `│` too, so the strip
        // stays symmetric with the opening `│`.
        try std.testing.expect(std.mem.indexOf(u8, top, "…│═") != null);
        try std.testing.expectEqual(@as(usize, 2), spans.len);
        try std.testing.expectEqual(@as(usize, 0), spans.spans[0].index);
        try std.testing.expectEqual(@as(usize, 1), spans.spans[1].index);
    }

    // Switching to the last pane scrolls the window: the far titles are gone,
    // the ones next to the focus are back.
    {
        const plain = try renderStackFrame(alloc, &sink, &spans, &titles, 5, 24);
        defer alloc.free(plain);
        const top = topBorderOf(plain);
        try std.testing.expect(std.mem.indexOf(u8, top, "p5") != null);
        try std.testing.expect(std.mem.indexOf(u8, top, "p6") != null);
        try std.testing.expect(std.mem.indexOf(u8, top, "p1") == null);
        try std.testing.expect(std.mem.indexOf(u8, top, "p2") == null);
        try std.testing.expect(std.mem.indexOf(u8, top, "…") != null);
        // Left-elided: `…` is followed by the opening `│` of the first
        // visible tab (`…│ p5`).
        try std.testing.expect(std.mem.indexOf(u8, top, "…│ p5") != null);
        // The strip ends at the last tab and stays complete on the right, so
        // the closing `│` is drawn flush against the filler.
        try std.testing.expect(std.mem.indexOf(u8, top, "p6 │═") != null);
        try std.testing.expectEqual(@as(usize, 2), spans.len);
        try std.testing.expectEqual(@as(usize, 4), spans.spans[0].index);
        try std.testing.expectEqual(@as(usize, 5), spans.spans[1].index);
    }

    // Focus in the middle of a long stack: the window is centred on the focus
    // and both sides are elided. One column wider than the cases above because
    // the left `…` and the opening `│` now both cost a column.
    {
        const plain = try renderStackFrame(alloc, &sink, &spans, &titles, 2, 25);
        defer alloc.free(plain);
        const top = topBorderOf(plain);
        try std.testing.expect(std.mem.indexOf(u8, top, "p3") != null);
        try std.testing.expect(std.mem.indexOf(u8, top, "p4") != null);
        try std.testing.expect(std.mem.indexOf(u8, top, "p1") == null);
        try std.testing.expect(std.mem.indexOf(u8, top, "p6") == null);
        try std.testing.expect(std.mem.indexOf(u8, top, "…│ p3") != null);
        try std.testing.expect(std.mem.indexOf(u8, top, "…│═") != null);
        try std.testing.expectEqual(@as(usize, 2), spans.len);
        try std.testing.expectEqual(@as(usize, 2), spans.spans[0].index);
    }

    // A wide bar shows every title and no elision marker.
    {
        const plain = try renderStackFrame(alloc, &sink, &spans, &titles, 3, 120);
        defer alloc.free(plain);
        const top = topBorderOf(plain);
        for (titles) |t| try std.testing.expect(std.mem.indexOf(u8, top, t) != null);
        try std.testing.expect(std.mem.indexOf(u8, top, "…") == null);
        try std.testing.expect(std.mem.indexOf(u8, top, "│ [4/6] │ p1") != null);
        try std.testing.expect(std.mem.indexOf(u8, top, "p6 │═") != null);
        try std.testing.expectEqual(@as(usize, 6), spans.len);
    }
}

test "zeg server ui components TabBar 会话标题作为显示名" {
    var tabs_buf = [_][]const u8{"Tab #1"};
    const tabs: [][]const u8 = &tabs_buf;
    const no_title = TabBar{ .tabs = tabs, .session_name = "dev" };
    const plain = try no_title.render(std.testing.allocator, 80);
    defer std.testing.allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "Zeg (dev)") != null);

    const with_title = TabBar{ .tabs = tabs, .session_name = "dev", .session_title = "api work" };
    const titled = try with_title.render(std.testing.allocator, 80);
    defer std.testing.allocator.free(titled);
    // Title is appended after the name, separated by ": ".
    try std.testing.expect(std.mem.indexOf(u8, titled, "Zeg (dev: api work)") != null);

    // An empty title is the same as no title.
    const empty_title = TabBar{ .tabs = tabs, .session_name = "dev", .session_title = "" };
    const plain2 = try empty_title.render(std.testing.allocator, 80);
    defer std.testing.allocator.free(plain2);
    try std.testing.expect(std.mem.indexOf(u8, plain2, "Zeg (dev)") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain2, "dev:") == null);
}

/// Visible (non-ANSI) width of a rendered chrome string.
fn renderedWidth(s: []const u8) usize {
    var total: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b) {
            if (i + 1 < s.len and s[i + 1] == '[') {
                var j = i + 2;
                while (j < s.len and !(s[j] >= '@' and s[j] <= '~')) j += 1;
                i = if (j < s.len) j + 1 else s.len;
                continue;
            }
            if (i + 1 < s.len and s[i + 1] == ']') {
                var j = i + 2;
                while (j < s.len and s[j] != 0x07) j += 1;
                i = if (j < s.len) j + 1 else s.len;
                continue;
            }
            i += 1;
            continue;
        }
        const seq = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const len = @min(seq, s.len - i);
        total += displayWidth(s[i..][0..len]);
        i += len;
    }
    return total;
}

test "zeg server ui components TabBar 标题过长时省略尾部字符" {
    // A 30-character tab name in a bar that only has room for a few columns:
    // the label is truncated instead of dropping the tab, and the bar never
    // exceeds the requested width.
    var tabs_buf = [_][]const u8{"abcdefghijklmnopqrstuvwxyz0123"};
    const tabs: [][]const u8 = &tabs_buf;
    const bar = TabBar{ .tabs = tabs, .session_name = "dev" };

    const max_width: usize = 24;
    const rendered = try bar.render(std.testing.allocator, max_width);
    defer std.testing.allocator.free(rendered);

    try std.testing.expect(renderedWidth(rendered) <= max_width);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "abcdefghijklmnopqrstuvwxyz0123") == null);
    // Some leading part of the label is still shown.
    try std.testing.expect(std.mem.indexOf(u8, rendered, "abc") != null);

    // Every visible column inside the tile still maps to tab 0.
    var hits: usize = 0;
    var col: usize = 0;
    while (col < max_width) : (col += 1) {
        if (bar.tabIndexAtCol(col, max_width) == 0) hits += 1;
    }
    try std.testing.expect(hits > 0);

    // Plenty of room: the whole label is shown.
    const wide = try bar.render(std.testing.allocator, 120);
    defer std.testing.allocator.free(wide);
    try std.testing.expect(std.mem.indexOf(u8, wide, "abcdefghijklmnopqrstuvwxyz0123") != null);
}

test "zeg server ui components TabBar 宽字符标题按显示宽度截断" {
    var tabs_buf = [_][]const u8{"会话标题会话标题会话标题会话标题会话标题"};
    const tabs: [][]const u8 = &tabs_buf;
    const bar = TabBar{ .tabs = tabs, .session_name = "dev" };

    const max_width: usize = 20;
    const rendered = try bar.render(std.testing.allocator, max_width);
    defer std.testing.allocator.free(rendered);

    try std.testing.expect(renderedWidth(rendered) <= max_width);
    // Never split a multi-byte character: the visible output stays valid UTF-8.
    var i: usize = 0;
    while (i < rendered.len) {
        if (rendered[i] == 0x1b) break; // ANSI: skip validation beyond escapes
        i += std.unicode.utf8ByteSequenceLength(rendered[i]) catch return error.TestUnexpectedResult;
    }
    try std.testing.expect(std.mem.indexOf(u8, rendered, "会话") != null);
}

test "zeg server ui components truncateDisplayWidthMiddle 省略中间保留两头" {
    var buf: [256]u8 = undefined;
    const path = "Vim: /Users/demo/works/zeg/src/file_tree.zig";

    // Fits: returned untouched.
    try std.testing.expectEqualStrings(path, truncateDisplayWidthMiddle(&buf, path, 80));

    const elided = truncateDisplayWidthMiddle(&buf, path, 30);
    try std.testing.expect(displayWidth(elided) <= 30);
    try std.testing.expect(std.mem.startsWith(u8, elided, "Vim: /User"));
    try std.testing.expect(std.mem.endsWith(u8, elided, "file_tree.zig"));
    try std.testing.expect(std.mem.indexOf(u8, elided, "…") != null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(elided));

    // Wide characters are counted by display columns, never split.
    const cjk = "标签标题会话标题标签标题会话标题标签标题会话标题标题标题标题";
    const elided_cjk = truncateDisplayWidthMiddle(&buf, cjk, 21);
    try std.testing.expect(displayWidth(elided_cjk) <= 21);
    try std.testing.expect(std.unicode.utf8ValidateSlice(elided_cjk));
    try std.testing.expect(std.mem.indexOf(u8, elided_cjk, "…") != null);

    // Degenerate widths: one column keeps the ellipsis, zero shows nothing.
    try std.testing.expectEqualStrings("…", truncateDisplayWidthMiddle(&buf, path, 1));
    try std.testing.expectEqual(@as(usize, 0), truncateDisplayWidthMiddle(&buf, path, 0).len);
}

test "zeg server ui components truncateDisplayWidthRight 宽字符从尾部取" {
    try std.testing.expectEqualStrings("ef", truncateDisplayWidthRight("abcdef", 2));
    try std.testing.expectEqualStrings("abcdef", truncateDisplayWidthRight("abcdef", 6));
    try std.testing.expectEqualStrings("", truncateDisplayWidthRight("abcdef", 0));
    try std.testing.expectEqualStrings("标题", truncateDisplayWidthRight("会话标题", 4));
    try std.testing.expectEqualStrings("题", truncateDisplayWidthRight("会话标题", 3));
}

test "zeg server ui components PaneFrame 窄标题省略中间保留文件名" {
    const title = "Vim: /Users/demo/works/zeg/src/file_tree.zig";
    const rendered = try PaneFrame.renderTitle(std.testing.allocator, title, 40);
    defer std.testing.allocator.free(rendered);
    try std.testing.expect(std.mem.endsWith(u8, rendered, "file_tree.zig "));
    try std.testing.expect(std.mem.indexOf(u8, rendered, "…") != null);
}

test "zeg server ui components StatusBar 标题输入超宽时省略尾部字符" {
    const long_name = "这是一个很长的会话标题一二三四五六"; // 18 chars x 2 cols = 36 cols
    var bar = StatusBar{ .mode = "session_title", .rename_input = long_name, .tab_name = "t" };
    var out = std.ArrayList(u8).empty;
    defer out.deinit(std.testing.allocator);
    const Output = struct {
        allocator: std.mem.Allocator,
        buf: *std.ArrayList(u8),
        fn write(self: *@This(), bytes: []const u8) !void {
            try self.buf.appendSlice(self.allocator, bytes);
        }
    };
    var output = Output{ .allocator = std.testing.allocator, .buf = &out };
    const cols: usize = 40;
    _ = try bar.renderToOutput(&output, 24, cols);
    const width = renderedWidth(out.items);
    try std.testing.expect(width <= cols);

    // The hardware cursor stays inside the bar too.
    const cur = bar.inputCursorColumn(cols).?;
    try std.testing.expect(cur <= cols);
}

test "zeg server ui components StatusBar 一级菜单末尾为 SESSION" {
    var layout = MenuLayout{};
    const bar = StatusBar{ .mode = "normal", .superkey = "CTRL", .menu_layout = &layout };
    const rendered = try bar.render(std.testing.allocator, 200);
    defer std.testing.allocator.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "SESSION") != null);

    // SESSION is the last mode tile (after DETACH) and clicking it injects
    // Ctrl+o, i.e. the same chord the keyboard uses to enter the mode.
    var session_start: ?usize = null;
    var detach_start: ?usize = null;
    var switch_start: ?usize = null;
    for (layout.items[0..layout.len]) |item| switch (item.target) {
        .key => |key| {
            if (std.mem.eql(u8, key, "Ctrl o")) session_start = item.start;
        },
        .theme => {},
        .expand_main => {},
        .cycle_menu => switch_start = item.start,
        .expand_alt => {},
        .detach => detach_start = item.start,
    };
    try std.testing.expect(detach_start != null);
    try std.testing.expect(session_start != null);
    try std.testing.expect(session_start.? > detach_start.?);
    // The `] SWITCH` hint (Ctrl+] preview) comes after SESSION and is the
    // last clickable first-line tile.
    try std.testing.expect(switch_start != null);
    try std.testing.expect(switch_start.? > session_start.?);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "SWITCH") != null);
}

test "zeg server ui components StatusBar 一级菜单不含 FLOATING" {
    var layout = MenuLayout{};
    const bar = StatusBar{ .mode = "normal", .superkey = "CTRL", .menu_layout = &layout };
    const rendered = try bar.render(std.testing.allocator, 200);
    defer std.testing.allocator.free(rendered);

    var tab_start: ?usize = null;
    var search_start: ?usize = null;
    var resize_start: ?usize = null;
    var alt_f_hint: ?usize = null;
    var alt_a_hint: ?usize = null;
    for (layout.items[0..layout.len]) |item| switch (item.target) {
        .key => |key| {
            if (std.mem.eql(u8, key, "Ctrl t")) tab_start = item.start;
            if (std.mem.eql(u8, key, "Ctrl s")) search_start = item.start;
            if (std.mem.eql(u8, key, "Ctrl r")) resize_start = item.start;
            if (std.mem.eql(u8, key, "Alt f")) alt_f_hint = item.start;
            if (std.mem.eql(u8, key, "Alt a")) alt_a_hint = item.start;
        },
        .theme => {},
        .expand_main => {},
        .cycle_menu => {},
        .expand_alt => {},
        .detach => {},
    };
    // No first-line tile uses plain Ctrl+f.
    for (layout.items[0..layout.len]) |item| switch (item.target) {
        .key => |key| try std.testing.expect(!std.mem.eql(u8, key, "Ctrl f")),
        .theme => {},
        .expand_main => {},
        .cycle_menu => {},
        .expand_alt => {},
        .detach => {},
    };
    // TAB < SEARCH/SCROLL < RESIZE: the menu keeps its order without FLOATING.
    try std.testing.expect(tab_start != null and search_start != null and resize_start != null);
    try std.testing.expect(tab_start.? < search_start.?);
    try std.testing.expect(search_start.? < resize_start.?);
    // Alt+f (float) and the new Alt+a (arrange/tile floats) hints are there.
    try std.testing.expect(alt_f_hint != null and alt_a_hint != null);
    try std.testing.expect(alt_f_hint.? < alt_a_hint.?);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "ARRANGE") != null);
}

test "zeg server ui components StatusBar 窄屏依次隐藏名称最后隐藏 ALT" {
    const alloc = std.testing.allocator;

    // Priority: the left mode names outrank the expanded ALT hints, and every
    // shortcut outranks a label. Full widths: CTRL menu = 127 columns (the
    // trailing `] SWITCH` hint included), full ALT hints = 62, compact
    // (label-less) ALT hints = 32, collapsed ` ALT + ` token = 7. As it
    // narrows the bar gives up the ALT labels, the `/SCROLL` half of the
    // combined name, then the whole ALT block (collapsed to the clickable
    // token) before it drops a mode name:
    //   A  194+: full CTRL names + full ALT labels
    //   B  170+: full CTRL names + compact ALT
    //   B2 157+: `SEARCH/SCROLL` shortens to `SEARCH`; every other name stays
    //   B3 140+: ALT collapses to ` ALT + `; the full CTRL names come back
    //   B4 132+: ALT collapsed; `SEARCH` short form
    //   C1 128+: `] SWITCH` loses its name (ALT collapsed)
    //   C2 123+: RESIZE too
    //   C3 116+: MOVE too
    //   C4 108+: THEME too
    //   C5 103+: MOUSE too
    //   C6  95+: DETACH too
    //   D   91+: no name left: compact ALT returns, every CTRL tile key-only
    //   D2  65+: ALT collapses again so all CTRL keys stay visible
    //   E   56+: all CTRL keys, ALT dropped
    //   <56:   key-only menu truncated to the width (the `]` hint and the
    //          token stay while they fit), then bare superkey
    const Case = struct {
        cols: usize,
        items: usize,
        must_have: []const []const u8,
        must_not_have: []const []const u8,
        alt: bool,
    };
    const all_names = [_][]const u8{ "SEARCH/SCROLL", "SWITCH", "RESIZE", "MOVE", "THEME", "MOUSE", "DETACH", "SESSION" };
    const short_names = [_][]const u8{ "SEARCH", "SWITCH", "RESIZE", "MOVE", "THEME", "MOUSE", "DETACH", "SESSION" };
    const cases = [_]Case{
        .{ .cols = 200, .items = 17, .must_have = &all_names, .must_not_have = &.{}, .alt = true },
        .{ .cols = 170, .items = 17, .must_have = &all_names, .must_not_have = &.{ "FLOATING", "ARRANGE", "NEW" }, .alt = true },
        // B2: the long combined name no longer fits, so the tile uses its
        // short form while every other name is still shown.
        .{ .cols = 157, .items = 17, .must_have = &short_names, .must_not_have = &.{"SEARCH/SCROLL"}, .alt = true },
        // B3: the ALT labels no longer fit next to the full names, so the ALT
        // block collapses to its token and every name stays.
        .{ .cols = 140, .items = 13, .must_have = &all_names, .must_not_have = &.{ "FLOATING", "ARRANGE", "NEW" }, .alt = true },
        // B4: token plus the short combined name.
        .{ .cols = 132, .items = 13, .must_have = &short_names, .must_not_have = &.{ "SEARCH/SCROLL", "NEW" }, .alt = true },
        // C1..C6: names go one at a time while ALT stays collapsed. The
        // `] SWITCH` hint is the first label to go.
        .{ .cols = 128, .items = 13, .must_have = &.{ "SEARCH", "RESIZE", "MOVE", "THEME", "MOUSE", "DETACH", "SESSION" }, .must_not_have = &.{ "SEARCH/SCROLL", "SWITCH", "NEW" }, .alt = true },
        .{ .cols = 123, .items = 13, .must_have = &.{ "SEARCH", "MOVE", "THEME", "MOUSE", "DETACH", "SESSION" }, .must_not_have = &.{ "SEARCH/SCROLL", "SWITCH", "RESIZE", "NEW" }, .alt = true },
        .{ .cols = 116, .items = 13, .must_have = &.{ "SEARCH", "THEME", "MOUSE", "DETACH", "SESSION" }, .must_not_have = &.{ "SEARCH/SCROLL", "SWITCH", "RESIZE", "MOVE", "NEW" }, .alt = true },
        .{ .cols = 108, .items = 13, .must_have = &.{ "SEARCH", "MOUSE", "DETACH", "SESSION" }, .must_not_have = &.{ "SEARCH/SCROLL", "SWITCH", "RESIZE", "MOVE", "THEME", "NEW" }, .alt = true },
        .{ .cols = 103, .items = 13, .must_have = &.{ "SEARCH", "DETACH", "SESSION" }, .must_not_have = &.{ "SEARCH/SCROLL", "SWITCH", "RESIZE", "MOVE", "THEME", "MOUSE", "NEW" }, .alt = true },
        .{ .cols = 95, .items = 13, .must_have = &.{ "SEARCH", "SESSION" }, .must_not_have = &.{ "SEARCH/SCROLL", "SWITCH", "RESIZE", "MOVE", "THEME", "MOUSE", "DETACH", "NEW" }, .alt = true },
        // D: no name left, so the compact ALT hints return.
        .{ .cols = 91, .items = 17, .must_have = &.{ "CTRL", "CTRL+f" }, .must_not_have = &all_names, .alt = true },
        // D2: the hints collapse to the token again; every CTRL key stays.
        .{ .cols = 65, .items = 13, .must_have = &.{"CTRL"}, .must_not_have = &all_names, .alt = true },
        // E: all CTRL keys, ALT dropped.
        .{ .cols = 56, .items = 12, .must_have = &.{"CTRL"}, .must_not_have = &all_names, .alt = false },
        // Truncated key menu; the `]` hint and the token are the last extras.
        .{ .cols = 40, .items = 7, .must_have = &.{"CTRL"}, .must_not_have = &all_names, .alt = true },
        // Below 22 columns the token no longer fits next to prefix + `]`.
        .{ .cols = 20, .items = 3, .must_have = &.{"CTRL"}, .must_not_have = &all_names, .alt = false },
        .{ .cols = 14, .items = 2, .must_have = &.{"CTRL"}, .must_not_have = &all_names, .alt = false },
    };

    for (cases) |case| {
        var layout = MenuLayout{};
        const bar = StatusBar{ .mode = "normal", .superkey = "CTRL", .menu_layout = &layout };
        const rendered = try bar.render(alloc, case.cols);
        defer alloc.free(rendered);

        for (case.must_have) |name| {
            try std.testing.expect(std.mem.indexOf(u8, rendered, name) != null);
        }
        for (case.must_not_have) |name| {
            try std.testing.expect(std.mem.indexOf(u8, rendered, name) == null);
        }
        // No abbreviated labels ("Lo", "Pa", ...) are ever drawn.
        try std.testing.expect(std.mem.indexOf(u8, rendered, "Lo ") == null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "Fl ") == null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "Pa ") == null);
        try std.testing.expectEqual(case.alt, std.mem.indexOf(u8, rendered, "ALT +") != null);
        try std.testing.expectEqual(case.items, layout.len);
        for (layout.items[0..layout.len]) |item| {
            try std.testing.expect(item.start < item.end);
            try std.testing.expect(item.end <= case.cols);
        }
    }

    // At 200 columns the full ALT labels are back, including `a ARRANGE`.
    {
        const bar = StatusBar{ .mode = "normal", .superkey = "CTRL" };
        const rendered = try bar.render(alloc, 200);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "FLOATING") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "ARRANGE") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "NEW") != null);
    }
}

test "zeg server ui components StatusBar 全部快捷键优先于名称可见性" {
    const alloc = std.testing.allocator;

    // 82 columns: the all-keys CTRL menu (53 columns) fits but cannot share
    // the line with the 32-column compact ALT block. The ALT block collapses
    // to its 7-column token instead of being dropped, so all CTRL keys and
    // the expand affordance stay visible.
    {
        var layout = MenuLayout{};
        const bar = StatusBar{ .mode = "normal", .superkey = "CTRL", .menu_layout = &layout };
        const rendered = try bar.render(alloc, 82);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "ALT +") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "CTRL+f") == null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "CTRL") != null);
        try std.testing.expectEqual(@as(usize, 13), layout.len);
        // The ` CTRL + ` prefix and the ` ALT + ` token both expand the hints.
        var expand_targets: usize = 0;
        for (layout.items[0..layout.len]) |item| switch (item.target) {
            .expand_main => expand_targets += 1,
            .cycle_menu => {},
            .expand_alt => expand_targets += 1,
            .detach => {},
            .key, .theme => {},
        };
        try std.testing.expectEqual(@as(usize, 2), expand_targets);
    }

    // 91 columns: the label-less ALT block joins the all-keys CTRL menu. The
    // mode names stay hidden — keys first, labels later.
    {
        var layout = MenuLayout{};
        const bar = StatusBar{ .mode = "normal", .superkey = "CTRL", .menu_layout = &layout };
        const rendered = try bar.render(alloc, 91);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "ALT +") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "CTRL+f") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "SEARCH/SCROLL") == null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "SESSION") == null);
        try std.testing.expectEqual(@as(usize, 17), layout.len);
    }

    // 132 columns: the ALT block is collapsed to its token and the combined
    // name uses the short `SEARCH` form. At 140 the full `SEARCH/SCROLL`
    // fits again; the compact hints take over from 157, the full labels
    // wait until 194.
    {
        var layout = MenuLayout{};
        const bar = StatusBar{ .mode = "normal", .superkey = "CTRL", .menu_layout = &layout };
        const rendered = try bar.render(alloc, 132);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "SEARCH") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "SEARCH/SCROLL") == null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "RESIZE") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "SESSION") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "ALT +") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "NEW") == null);
        try std.testing.expectEqual(@as(usize, 13), layout.len);
    }
    {
        var layout = MenuLayout{};
        const bar = StatusBar{ .mode = "normal", .superkey = "CTRL", .menu_layout = &layout };
        const rendered = try bar.render(alloc, 140);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "SEARCH/SCROLL") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "RESIZE") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "MOUSE") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "ALT +") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "NEW") == null);
        try std.testing.expectEqual(@as(usize, 13), layout.len);
    }
    {
        var layout = MenuLayout{};
        const bar = StatusBar{ .mode = "normal", .superkey = "CTRL", .menu_layout = &layout };
        const rendered = try bar.render(alloc, 157);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "SEARCH") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "SEARCH/SCROLL") == null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "NEW") == null);
        try std.testing.expectEqual(@as(usize, 17), layout.len);
    }
    {
        var layout = MenuLayout{};
        const bar = StatusBar{ .mode = "normal", .superkey = "CTRL", .menu_layout = &layout };
        const rendered = try bar.render(alloc, 170);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "SEARCH/SCROLL") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "NEW") == null);
        try std.testing.expectEqual(@as(usize, 17), layout.len);
    }

    // 190 columns: the full labels still do not fit; at 194 they do.
    {
        const bar = StatusBar{ .mode = "normal", .superkey = "CTRL" };
        const rendered = try bar.render(alloc, 190);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "ALT +") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "NEW") == null);
    }
    {
        const bar = StatusBar{ .mode = "normal", .superkey = "CTRL" };
        const rendered = try bar.render(alloc, 194);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "ALT +") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "NEW") != null);
    }
}

test "zeg server ui components StatusBar 任意宽度不换行且 ALT 只出现一次" {
    // Regression: the ALT block used to be re-rendered into the same buffer
    // for every failed compaction step, so a step that finally fit appended
    // several copies. The line then exceeded the terminal width, wrapped to a
    // second row and showed the ALT shortcuts repeatedly.
    const alloc = std.testing.allocator;
    var col: usize = 1;
    while (col <= 240) : (col += 1) {
        var layout = MenuLayout{};
        const bar = StatusBar{ .mode = "normal", .superkey = "CTRL", .menu_layout = &layout };
        const rendered = try bar.render(alloc, col);
        defer alloc.free(rendered);

        const width = renderedWidth(rendered);
        if (width > col) {
            std.debug.print("status bar overflow: cols={d} width={d}\n", .{ col, width });
            return error.TestUnexpectedResult;
        }

        var alt_count: usize = 0;
        var search: usize = 0;
        while (std.mem.indexOfPos(u8, rendered, search, "ALT +")) |pos| {
            alt_count += 1;
            search = pos + 1;
        }
        try std.testing.expect(alt_count <= 1);

        // When the ALT hints are expanded, all five shortcuts are there
        // exactly once (the click layout never records duplicates) and only
        // the ` CTRL + ` prefix expands. A collapsed block has no hint keys,
        // just the prefix plus the ` ALT + ` token (two expand targets).
        if (alt_count == 1) {
            var alt_keys: usize = 0;
            var expand_targets: usize = 0;
            for (layout.items[0..layout.len]) |item| switch (item.target) {
                .key => |key| if (std.mem.startsWith(u8, key, "Alt ")) {
                    alt_keys += 1;
                },
                .theme => {},
                .expand_main => expand_targets += 1,
                .cycle_menu => {},
                .expand_alt => expand_targets += 1,
                .detach => {},
            };
            if (alt_keys == 0) {
                try std.testing.expectEqual(@as(usize, 2), expand_targets);
            } else {
                try std.testing.expectEqual(@as(usize, 5), alt_keys);
                try std.testing.expectEqual(@as(usize, 1), expand_targets);
            }
        }
    }
}

test "zeg server ui components StatusBar web sticky 修饰键高亮" {
    const alloc = std.testing.allocator;
    const p = themes.DEFAULT_PALETTE;
    const sel = try std.fmt.allocPrint(alloc, "\x1b[38;5;{d};48;5;{d}m", .{ p.sel_fg, p.sel_bg });
    defer alloc.free(sel);

    // Armed Ctrl: the superkey prefix switches to the selected colours.
    {
        const bar = StatusBar{
            .mode = "normal",
            .superkey = "CTRL",
            .sticky_ctrl = true,
            .sticky_modifiers_available = true,
        };
        const rendered = try bar.render(alloc, 200);
        defer alloc.free(rendered);
        const prefix = try std.fmt.allocPrint(alloc, "{s}\x1b[1m CTRL + ", .{sel});
        defer alloc.free(prefix);
        try std.testing.expect(std.mem.indexOf(u8, rendered, prefix) != null);
    }

    // Narrow bars (a phone in portrait) fall back to the key-only menu
    // (`writeShortMenu`); the prefix must light up there as well. Regression:
    // only the untruncated `renderModeTiles` path used the selected colours,
    // so a phone in portrait armed Ctrl without any visible highlight while
    // the same tap lit up in landscape.
    {
        var cols: usize = 10;
        while (cols <= 120) : (cols += 1) {
            const bar = StatusBar{
                .mode = "normal",
                .superkey = "CTRL",
                .sticky_ctrl = true,
                .sticky_modifiers_available = true,
            };
            const rendered = try bar.render(alloc, cols);
            defer alloc.free(rendered);
            if (std.mem.indexOf(u8, rendered, " CTRL + ") == null) continue;
            const prefix = try std.fmt.allocPrint(alloc, "{s}\x1b[1m CTRL + ", .{sel});
            defer alloc.free(prefix);
            try std.testing.expect(std.mem.indexOf(u8, rendered, prefix) != null);
        }
    }

    // Armed Alt: the web bar's right-aligned ` ALT +` token is highlighted.
    {
        const bar = StatusBar{
            .mode = "normal",
            .superkey = "CTRL",
            .sticky_alt = true,
            .sticky_modifiers_available = true,
        };
        const rendered = try bar.render(alloc, 200);
        defer alloc.free(rendered);
        const prefix = try std.fmt.allocPrint(alloc, "{s}\x1b[1m ALT +", .{sel});
        defer alloc.free(prefix);
        try std.testing.expect(std.mem.indexOf(u8, rendered, prefix) != null);
    }

    // `Ctrl ]` previewing the right-hand hints highlights the ALT prefix
    // (and the CTRL prefix of the other state) even without sticky Alt.
    {
        const bar = StatusBar{
            .mode = "normal",
            .superkey = "CTRL",
            .alt_expanded = true,
        };
        const rendered = try bar.render(alloc, 200);
        defer alloc.free(rendered);
        const alt_prefix = try std.fmt.allocPrint(alloc, "{s}\x1b[1m ALT + ", .{sel});
        defer alloc.free(alt_prefix);
        try std.testing.expect(std.mem.indexOf(u8, rendered, alt_prefix) != null);
        const ctrl_plain = try std.fmt.allocPrint(alloc, "{s}\x1b[1m CTRL + ", .{sel});
        defer alloc.free(ctrl_plain);
        try std.testing.expect(std.mem.indexOf(u8, rendered, ctrl_plain) == null);
    }
    {
        const bar = StatusBar{
            .mode = "normal",
            .superkey = "CTRL",
            .main_expanded = true,
        };
        const rendered = try bar.render(alloc, 200);
        defer alloc.free(rendered);
        const ctrl_prefix = try std.fmt.allocPrint(alloc, "{s}\x1b[1m CTRL + ", .{sel});
        defer alloc.free(ctrl_prefix);
        try std.testing.expect(std.mem.indexOf(u8, rendered, ctrl_prefix) != null);
    }

    // Armed Shift in locked mode: the compact SHIFT token is highlighted.
    {
        const Sink = struct {
            allocator: std.mem.Allocator,
            buf: std.ArrayList(u8) = .empty,

            fn write(self: *@This(), bytes: []const u8) !void {
                try self.buf.appendSlice(self.allocator, bytes);
            }
        };
        var sink = Sink{ .allocator = alloc };
        defer sink.buf.deinit(alloc);
        const bar = StatusBar{
            .mode = "locked",
            .superkey = "CTRL",
            .sticky_shift = true,
            .sticky_modifiers_available = true,
        };
        _ = try bar.renderToOutput(&sink, 1, 80);
        const token = try std.fmt.allocPrint(alloc, "{s}\x1b[1m SHIFT +", .{sel});
        defer alloc.free(token);
        try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, token) != null);
    }
}

test "zeg server ui components StatusBar 窄屏保留可展开的折叠 ALT 开关" {
    const alloc = std.testing.allocator;

    // 70 columns: the all-keys CTRL menu (53) plus the collapsed ALT toggle
    // (7) fit, so the hints stay reachable after the full block vanishes. A
    // native terminal gets that token as a click target (`expand_alt`).
    {
        var layout = MenuLayout{};
        const bar = StatusBar{
            .mode = "normal",
            .superkey = "CTRL",
            .menu_layout = &layout,
        };
        const rendered = try bar.render(alloc, 70);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "ALT +") != null);
        try std.testing.expectEqual(@as(usize, 13), layout.len);
        var expand_targets: usize = 0;
        for (layout.items[0..layout.len]) |item| switch (item.target) {
            .key => |key| try std.testing.expect(!std.mem.startsWith(u8, key, "Alt ")),
            .theme => {},
            .expand_main => expand_targets += 1,
            .cycle_menu => {},
            .expand_alt => expand_targets += 1,
            .detach => {},
        };
        // ` CTRL + ` prefix and the collapsed ` ALT + ` token.
        try std.testing.expectEqual(@as(usize, 2), expand_targets);
    }

    // Web clients draw the sticky ALT/SHIFT/TAB/ESC tokens instead; the
    // browser handles those taps, so they carry no server-side click target.
    {
        var layout = MenuLayout{};
        const bar = StatusBar{
            .mode = "normal",
            .superkey = "CTRL",
            .sticky_modifiers_available = true,
            .menu_layout = &layout,
        };
        const rendered = try bar.render(alloc, 70);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "ALT +") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "TAB") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "ESC") != null);
        for (layout.items[0..layout.len]) |item| switch (item.target) {
            .key => |key| try std.testing.expect(!std.mem.startsWith(u8, key, "Alt ")),
            .expand_alt => return error.UnexpectedExpandTarget,
            else => {},
        };
    }

    // Very narrow (native): the key menu is truncated but room is reserved for
    // the ALT toggle (40 = prefix + 4 tiles + `]` + gap + ` ALT + `).
    {
        var layout = MenuLayout{};
        const bar = StatusBar{
            .mode = "normal",
            .superkey = "CTRL",
            .menu_layout = &layout,
        };
        const rendered = try bar.render(alloc, 40);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "ALT +") != null);
        try std.testing.expectEqual(@as(usize, 7), layout.len);
    }

    // Very narrow (web): the sticky action tokens own their columns, so at 40
    // only the prefix and the `]` hint are left for the menu.
    {
        var layout = MenuLayout{};
        const bar = StatusBar{
            .mode = "normal",
            .superkey = "CTRL",
            .sticky_modifiers_available = true,
            .menu_layout = &layout,
        };
        const rendered = try bar.render(alloc, 40);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "ALT +") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "TAB") != null);
        try std.testing.expectEqual(@as(usize, 2), layout.len);
    }

    // At 14 columns only the ` CTRL + ` prefix and the clickable `]` hint fit;
    // the ALT token is dropped because it would not fit next to the menu.
    {
        var layout = MenuLayout{};
        const bar = StatusBar{ .mode = "normal", .superkey = "CTRL", .menu_layout = &layout };
        const rendered = try bar.render(alloc, 14);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "ALT +") == null);
        try std.testing.expectEqual(@as(usize, 2), layout.len);
        var switch_found = false;
        for (layout.items[0..layout.len]) |item| switch (item.target) {
            .cycle_menu => switch_found = true,
            .key, .theme, .expand_main, .expand_alt, .detach => {},
        };
        try std.testing.expect(switch_found);
    }
}

test "zeg server ui components StatusBar 点击折叠的 ALT 后展开提示" {
    const alloc = std.testing.allocator;

    // Collapsed at 140 columns: full CTRL names + the ` ALT + ` token.
    {
        var layout = MenuLayout{};
        const bar = StatusBar{ .mode = "normal", .superkey = "CTRL", .menu_layout = &layout };
        const rendered = try bar.render(alloc, 140);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "SEARCH/SCROLL") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "CTRL+f") == null);
        // The token is right-aligned in the last 7 columns before the
        // one-column border margin, and clickable; the left prefix expands
        // the main menu instead.
        const hit = layout.hit(140 - 1 - 7) orelse return error.TestUnexpectedResult;
        try std.testing.expect(hit.target == .expand_alt);
        try std.testing.expectEqual(@as(usize, 140 - 1 - 7), hit.start);
        const prefix_hit = layout.hit(0) orelse return error.TestUnexpectedResult;
        try std.testing.expect(prefix_hit.target == .expand_main);
    }

    // Expanded (as after that click): the hints are back, with their labels,
    // and the mode names yield instead. The labelled right block outranks the
    // left labels, so the `CTRL` menu drops to keys before `f FLOATING`
    // loses its name.
    {
        var layout = MenuLayout{};
        const bar = StatusBar{ .mode = "normal", .superkey = "CTRL", .alt_expanded = true, .menu_layout = &layout };
        const rendered = try bar.render(alloc, 130);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "FLOATING") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "ARRANGE") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "NEW") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "SEARCH") == null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "RESIZE") == null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "MOVE") == null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "THEME") == null);
        // The ` ALT + ` token is gone (replaced by the expanded hints); only
        // the ` CTRL + ` prefix remains an expand target.
        var expand_targets: usize = 0;
        for (layout.items[0..layout.len]) |item| switch (item.target) {
            .expand_main => expand_targets += 1,
            .cycle_menu => {},
            .expand_alt => expand_targets += 1,
            .detach => {},
            .key, .theme => {},
        };
        try std.testing.expectEqual(@as(usize, 1), expand_targets);
        const prefix_hit = layout.hit(0) orelse return error.TestUnexpectedResult;
        try std.testing.expect(prefix_hit.target == .expand_main);
    }

    // 80 columns: the labelled `ALT +` block (62 columns) owns the line, so
    // its names stay visible and only the leftover columns go to the key-only
    // `CTRL` menu. Degrading the hints to `p | t | f | a | CTRL+f` first would
    // hide `FLOATING`/`ARRANGE`/`NEW` on a standard terminal.
    {
        const bar = StatusBar{ .mode = "normal", .superkey = "CTRL", .alt_expanded = true };
        const rendered = try bar.render(alloc, 80);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "FLOATING") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "ARRANGE") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "NEW") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "CTRL +") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "LOCK") == null);
        try std.testing.expect(renderedWidth(rendered) <= 80);
    }

    // 100 columns: the labelled block still outranks the mode names, so the
    // `CTRL` menu is truncated to the keys that fit (`Q P T S R ]`).
    {
        const bar = StatusBar{ .mode = "normal", .superkey = "CTRL", .alt_expanded = true };
        const rendered = try bar.render(alloc, 100);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "FLOATING") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "ARRANGE") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "NEW") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "SEARCH") == null);
        try std.testing.expect(renderedWidth(rendered) <= 100);
    }

    // Very narrow: expanding reserves the hint columns and truncates the mode
    // keys instead of dropping the hints.
    {
        const bar = StatusBar{ .mode = "normal", .superkey = "CTRL", .alt_expanded = true };
        const rendered = try bar.render(alloc, 60);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "CTRL+f") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "ALT +") != null);
        try std.testing.expect(renderedWidth(rendered) <= 60);
    }
}

test "zeg server ui components StatusBar 展开主菜单时右侧提示让位" {
    const alloc = std.testing.allocator;

    // 130 columns: normally the ALT block collapses to the token and the
    // combined name shortens to `SEARCH`; expanding the main menu drops the
    // whole right side, so every full name (including `] SWITCH`) fits.
    {
        const bar = StatusBar{ .mode = "normal", .superkey = "CTRL", .main_expanded = true };
        const rendered = try bar.render(alloc, 130);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "SEARCH/SCROLL") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "RESIZE") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "SESSION") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "SWITCH") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "ALT +") == null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "CTRL+f") == null);
        try std.testing.expect(renderedWidth(rendered) <= 130);

        // The ` CTRL + ` prefix restarts the preview on a click.
        var layout = MenuLayout{};
        const clickable = StatusBar{ .mode = "normal", .superkey = "CTRL", .main_expanded = true, .menu_layout = &layout };
        const rendered_clickable = try clickable.render(alloc, 130);
        defer alloc.free(rendered_clickable);
        const prefix_hit = layout.hit(0) orelse return error.TestUnexpectedResult;
        try std.testing.expect(prefix_hit.target == .expand_main);
    }

    // 100 columns: the full names no longer fit, so the short `SEARCH` form is
    // used; the right side still yields.
    {
        const bar = StatusBar{ .mode = "normal", .superkey = "CTRL", .main_expanded = true };
        const rendered = try bar.render(alloc, 100);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "SEARCH") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "SEARCH/SCROLL") == null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "SESSION") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "ALT +") == null);
    }

    // 60 columns: no name fits, but every key stays visible and no token
    // steals columns from the menu.
    {
        var layout = MenuLayout{};
        const bar = StatusBar{ .mode = "normal", .superkey = "CTRL", .main_expanded = true, .menu_layout = &layout };
        const rendered = try bar.render(alloc, 60);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "SESSION") == null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "ALT +") == null);
        // Clickable prefix + all eleven menu tiles (ten modes + `] SWITCH`).
        try std.testing.expectEqual(@as(usize, 12), layout.len);
    }
}

test "zeg server ui components StatusBar PANE b Border 隐藏边框时置灰" {
    const alloc = std.testing.allocator;
    const p = themes.DEFAULT_PALETTE;
    // `b` is the 6th hint, so it sits on the alternate (striped) tile.
    const bg = p.alt_bg;
    const dim = try std.fmt.allocPrint(alloc, "\x1b[38;5;{d};48;5;{d}m\x1b[1m Toggle border ", .{ p.dim_fg, bg });
    defer alloc.free(dim);
    const normal = try std.fmt.allocPrint(alloc, "\x1b[38;5;{d};48;5;{d}m\x1b[1m Toggle border ", .{ p.fg, bg });
    defer alloc.free(normal);

    const key_seq = try std.fmt.allocPrint(alloc, "\x1b[38;5;{d};48;5;{d}m\x1b[1mb", .{ p.emph0, bg });
    defer alloc.free(key_seq);

    // Frames hidden: only the label is dimmed, mirroring the first-line
    // `u MOUSE` tile; the shortcut key keeps its normal styling.
    {
        const bar = StatusBar{ .mode = "pane", .frames_active = false };
        const rendered = try bar.render(alloc, 200);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.indexOf(u8, rendered, dim) != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, normal) == null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, key_seq) != null);
    }
    // Frames visible: default styling.
    {
        const bar = StatusBar{ .mode = "pane", .frames_active = true };
        const rendered = try bar.render(alloc, 200);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.indexOf(u8, rendered, normal) != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, dim) == null);
    }
}

test "zeg server ui components StatusBar TAB s Sync 激活时高亮" {
    const alloc = std.testing.allocator;
    const p = themes.DEFAULT_PALETTE;
    const active = try std.fmt.allocPrint(alloc, "\x1b[38;5;{d};48;5;{d}m\x1b[1m Sync ", .{ p.sel_fg, p.sel_bg });
    defer alloc.free(active);
    const normal = try std.fmt.allocPrint(alloc, "\x1b[38;5;{d};48;5;{d}m\x1b[1m Sync ", .{ p.fg, p.unsel_bg });
    defer alloc.free(normal);

    // " <key>" prefix: the space before `s`, then `s` itself.
    const key_seq = try std.fmt.allocPrint(
        alloc,
        "\x1b[38;5;{d};48;5;{d}m\x1b[1m \x1b[38;5;{d};48;5;{d}m\x1b[1ms",
        .{ p.fg, p.unsel_bg, p.emph0, p.unsel_bg },
    );
    defer alloc.free(key_seq);
    const key_active = try std.fmt.allocPrint(
        alloc,
        "\x1b[38;5;{d};48;5;{d}m\x1b[1m \x1b[38;5;{d};48;5;{d}m\x1b[1ms",
        .{ p.sel_fg, p.sel_bg, p.sel_fg, p.sel_bg },
    );
    defer alloc.free(key_active);

    // Synced: the space before `s`, the `s` key and the label all use the
    // selected colours, so the whole ` s Sync ` entry reads as highlighted.
    {
        const bar = StatusBar{ .mode = "tab", .tab_synced = true };
        const rendered = try bar.render(alloc, 200);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.indexOf(u8, rendered, active) != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, normal) == null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, key_active) != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, key_seq) == null);
    }
    // Not synced: key and leading space keep their normal styling and only the
    // label is drawn in the default colours.
    {
        const bar = StatusBar{ .mode = "tab", .tab_synced = false };
        const rendered = try bar.render(alloc, 200);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.indexOf(u8, rendered, normal) != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, active) == null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, key_seq) != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, key_active) == null);
    }
}

test "zeg server ui components StatusBar SESSION 二级菜单 Detach(d)、Help(h)、QUIT(q)、Enter 顺序" {
    const hints = (StatusBar{ .mode = "session" }).getKeyHints();
    try std.testing.expect(hints.len >= 4);
    const detach = hints[hints.len - 4];
    const help = hints[hints.len - 3];
    const quit = hints[hints.len - 2];
    const select = hints[hints.len - 1];
    try std.testing.expectEqualStrings("d", detach.keys);
    try std.testing.expectEqualStrings("Detach", detach.long_text);
    try std.testing.expectEqualStrings("h", help.keys);
    try std.testing.expectEqualStrings("Help", help.long_text);
    try std.testing.expectEqualStrings("q", quit.keys);
    try std.testing.expectEqualStrings("QUIT", quit.long_text);
    // Enter (Select) always closes the menu, after QUIT.
    try std.testing.expectEqualStrings("Enter", select.keys);
    try std.testing.expectEqualStrings("Select pane", select.long_text);
    // Detach lives on bare `d` now; `x` is no longer a session-menu key.
    for (hints) |h| try std.testing.expect(!std.mem.eql(u8, h.keys, "x"));

    var layout = MenuLayout{};
    const bar = StatusBar{ .mode = "session", .tab_name = "main", .menu_layout = &layout };
    const rendered = try bar.render(std.testing.allocator, 200);
    defer std.testing.allocator.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "QUIT") != null);

    // Hints are clickable in the advertised order: d < h < q < Enter.
    var quit_start: ?usize = null;
    var help_start: ?usize = null;
    var detach_start: ?usize = null;
    var select_start: ?usize = null;
    for (layout.items[0..layout.len]) |item| switch (item.target) {
        .key => |key| {
            if (std.mem.eql(u8, key, "q")) quit_start = item.start;
            if (std.mem.eql(u8, key, "h")) help_start = item.start;
            if (std.mem.eql(u8, key, "d")) detach_start = item.start;
            if (std.mem.eql(u8, key, "Enter")) select_start = item.start;
        },
        .theme => {},
        .expand_main => {},
        .cycle_menu => {},
        .expand_alt => {},
        .detach => {},
    };
    try std.testing.expect(detach_start != null);
    try std.testing.expect(help_start != null);
    try std.testing.expect(quit_start != null);
    try std.testing.expect(select_start != null);
    try std.testing.expect(detach_start.? < help_start.?);
    try std.testing.expect(help_start.? < quit_start.?);
    try std.testing.expect(quit_start.? < select_start.?);
}

test "zeg server ui components StatusBar 二级菜单标题闪烁" {
    var bar = StatusBar{ .mode = "pane", .flash_title = true };
    const flashed = try bar.render(std.testing.allocator, 120);
    defer std.testing.allocator.free(flashed);
    const inverted = try std.fmt.allocPrint(
        std.testing.allocator,
        "\x1b[38;5;{d};48;5;{d}m",
        .{ active_palette.sel_bg, active_palette.sel_fg },
    );
    defer std.testing.allocator.free(inverted);
    try std.testing.expect(std.mem.indexOf(u8, flashed, inverted) != null);
    try std.testing.expect(std.mem.indexOf(u8, flashed, "\x1b[5m") == null);
    try std.testing.expect(std.mem.indexOf(u8, flashed, " PANE ") != null);

    bar.flash_title = false;
    const normal = try bar.render(std.testing.allocator, 120);
    defer std.testing.allocator.free(normal);
    try std.testing.expect(std.mem.indexOf(u8, normal, inverted) == null);
    try std.testing.expect(std.mem.indexOf(u8, normal, " PANE ") != null);
}

test "zeg server ui components StatusBar SESSION 菜单包含 Session title 项" {
    var layout = MenuLayout{};
    var bar = StatusBar{ .mode = "session", .tab_name = "main", .menu_layout = &layout };
    const rendered = try bar.render(std.testing.allocator, 200);
    defer std.testing.allocator.free(rendered);

    try std.testing.expect(std.mem.indexOf(u8, rendered, "Session title") != null);
    // Clicking the hint injects `t`, which opens the title prompt in SESSION mode.
    var found = false;
    for (layout.items[0..layout.len]) |item| {
        switch (item.target) {
            .key => |key| {
                if (std.mem.eql(u8, key, "t")) found = true;
            },
            .theme => {},
            .expand_main => {},
            .cycle_menu => {},
            .expand_alt => {},
            .detach => {},
        }
    }
    try std.testing.expect(found);
}

/// Decode the UTF-8 text in `plain` (no escape sequences) that occupies the
/// display columns `[start, end)`. Used by tests to verify that the spans the
/// status bar records for mouse hit-testing line up with the drawn text.
fn sliceByColumns(plain: []const u8, start: usize, end: usize) []const u8 {
    var cols: usize = 0;
    var byte_start: usize = 0;
    var byte_end: usize = 0;
    var i: usize = 0;
    while (i < plain.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(plain[i]) catch 1;
        const cp = if (i + seq_len <= plain.len)
            (std.unicode.utf8Decode(plain[i..][0..seq_len]) catch 0xfffd)
        else
            0xfffd;
        const w: usize = blk: {
            if (cp == 0x2502) break :blk 1; // status-bar separator
            break :blk if (displayWidth(plain[i..][0..seq_len]) > 0) displayWidth(plain[i..][0..seq_len]) else 1;
        };
        if (cols == start) byte_start = i;
        cols += w;
        if (cols == end) {
            byte_end = i + seq_len;
            break;
        }
        i += seq_len;
    }
    if (byte_end == 0 or byte_end < byte_start) return "";
    return plain[byte_start..byte_end];
}

fn stripEscapeSequences(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == 0x1b and i + 1 < input.len and input[i + 1] == '[') {
            i += 2;
            while (i < input.len and !(input[i] >= 0x40 and input[i] <= 0x7e)) i += 1;
            if (i < input.len) i += 1; // final byte
            continue;
        }
        try out.append(allocator, input[i]);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

test "zeg server ui components 二级菜单点击区间与文本一致" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "pane", "tab", "resize", "move", "scroll", "search", "session", "tmux" }) |mode| {
        for ([_]usize{ 200, 160, 120, 100, 80, 60, 50, 40, 30 }) |cols| {
            var layout = MenuLayout{};
            const bar = StatusBar{ .mode = mode, .has_floating_panes = false, .menu_layout = &layout };
            const rendered = try bar.render(alloc, cols);
            defer alloc.free(rendered);
            const plain = try stripEscapeSequences(alloc, rendered);
            defer alloc.free(plain);

            for (layout.items[0..layout.len]) |item| {
                const key = switch (item.target) {
                    .key => |k| k,
                    .theme => continue,
                    .expand_main => continue,
                    .cycle_menu, .expand_alt, .detach => continue,
                };
                const span_text = sliceByColumns(plain, item.start, item.end);
                if (!std.mem.startsWith(u8, span_text, " ") or span_text.len < key.len + 2 or
                    !std.mem.eql(u8, span_text[1 .. 1 + key.len], key))
                {
                    std.debug.print("MISMATCH mode={s} cols={d} span=[{d},{d}) key='{s}' text='{s}'\n", .{ mode, cols, item.start, item.end, key, span_text });
                    return error.TestUnexpectedResult;
                }
            }
        }
    }
}

test "zeg server ui components StatusBar 导出提示使用 Export 标签" {
    const allocator = std.testing.allocator;
    const bar = StatusBar{
        .mode = "rename_pane",
        .tab_name = "main",
        .rename_input = "out.txt",
        .export_input = true,
    };
    const rendered = try bar.render(allocator, 80);
    defer allocator.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "Export to: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "out.txt") != null);
    // The cursor sits inside the frame, right after the typed file name.
    try std.testing.expectEqual(
        "Export to: ".len + INPUT_OPEN.len + "out.txt".len,
        bar.inputCursorColumn(80).?,
    );

    // Without the flag the same mode is the ordinary pane rename prompt.
    const rename = StatusBar{ .mode = "rename_pane", .tab_name = "main", .rename_input = "pane1" };
    const renamed = try rename.render(allocator, 80);
    defer allocator.free(renamed);
    try std.testing.expect(std.mem.indexOf(u8, renamed, "Rename Pane: ") != null);
}

test "zeg server ui components StatusBar 输入框帮助按键颜色统一" {
    const alloc = std.testing.allocator;
    const p = themes.DEFAULT_PALETTE;
    const key_seq = try std.fmt.allocPrint(alloc, "\x1b[38;5;{d};48;5;{d}m", .{ p.emph0, p.bg });
    defer alloc.free(key_seq);
    const desc_seq = try std.fmt.allocPrint(alloc, "\x1b[38;5;{d};48;5;{d}m", .{ p.dim_fg, p.bg });
    defer alloc.free(desc_seq);

    const Sink = struct {
        allocator: std.mem.Allocator,
        buf: std.ArrayList(u8) = .empty,

        fn write(self: *@This(), bytes: []const u8) !void {
            try self.buf.appendSlice(self.allocator, bytes);
        }
    };
    var sink = Sink{ .allocator = alloc };
    defer sink.buf.deinit(alloc);

    // Every text input shares the enter-search styling: key tokens in the
    // tile-key colour, descriptions dimmed.
    for ([_][]const u8{ "rename_tab", "rename_pane", "session_title", "enter_search" }) |mode| {
        sink.buf.clearRetainingCapacity();
        const bar = StatusBar{ .mode = mode, .rename_input = "x", .search_buffer = "x" };
        _ = try bar.renderToOutput(&sink, 24, 120);

        for ([_][]const u8{ "Enter", "Esc", "Backspace" }) |key| {
            const colored = try std.fmt.allocPrint(alloc, "{s}{s}", .{ key_seq, key });
            defer alloc.free(colored);
            try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, colored) != null);
        }
        for ([_][]const u8{ ":confirm", ":cancel", ":delete" }) |desc| {
            const dimmed = try std.fmt.allocPrint(alloc, "{s}{s}", .{ desc_seq, desc });
            defer alloc.free(dimmed);
            try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, dimmed) != null);
        }
    }
}

test "zeg server ui components StatusBar 输入区方括号与光标位置" {
    const alloc = std.testing.allocator;
    const Sink = struct {
        allocator: std.mem.Allocator,
        buf: std.ArrayList(u8) = .empty,

        fn write(self: *@This(), bytes: []const u8) !void {
            try self.buf.appendSlice(self.allocator, bytes);
        }
    };
    var sink = Sink{ .allocator = alloc };
    defer sink.buf.deinit(alloc);

    const Case = struct { mode: []const u8, label: []const u8 };
    const cases = [_]Case{
        .{ .mode = "rename_tab", .label = "Rename Tab: " },
        .{ .mode = "rename_pane", .label = "Rename Pane: " },
        .{ .mode = "session_title", .label = "Session Title: " },
        .{ .mode = "enter_search", .label = " Search Text: " },
    };
    const input = "abc";
    for (cases) |case| {
        sink.buf.clearRetainingCapacity();
        const bar = StatusBar{ .mode = case.mode, .rename_input = input, .search_buffer = input };
        _ = try bar.renderToOutput(&sink, 24, 120);

        const plain = try stripEscapeSequences(std.testing.allocator, sink.buf.items);
        defer std.testing.allocator.free(plain);

        const expected = try std.fmt.allocPrint(alloc, "{s}[{s} ]", .{ case.label, input });
        defer alloc.free(expected);
        const open = std.mem.indexOf(u8, plain, expected) orelse return error.TestUnexpectedResult;

        // The hardware cursor sits on the cell between the text and `]`,
        // i.e. inside the frame rather than on either bracket.
        const cursor = bar.inputCursorColumn(120).?;
        try std.testing.expectEqual(open + case.label.len + 1 + input.len, cursor);
        try std.testing.expectEqual(@as(u8, ' '), plain[cursor]);
        try std.testing.expectEqual(@as(u8, ']'), plain[cursor + 1]);
    }
}

test "zeg server ui components StatusBar locked web 状态栏不超过屏幕宽度" {
    const Sink = struct {
        allocator: std.mem.Allocator,
        buf: std.ArrayList(u8) = .empty,

        fn write(self: *@This(), bytes: []const u8) !void {
            try self.buf.appendSlice(self.allocator, bytes);
        }
    };
    // A status bar wider than `cols` wraps onto the next terminal row: the
    // web client's tap hit-testing then reads a different row than the one it
    // drew, so the sticky ALT/SHIFT/ESC tokens stop responding. Every width
    // must therefore stay within the screen, no matter how narrow it is.
    var cols: usize = 1;
    while (cols <= 130) : (cols += 1) {
        var sink = Sink{ .allocator = std.testing.allocator };
        defer sink.buf.deinit(std.testing.allocator);
        const bar = StatusBar{
            .mode = "locked",
            .superkey = "CTRL",
            .sticky_modifiers_available = true,
        };
        _ = try bar.renderToOutput(&sink, 1, cols);
        const plain = try stripEscapeSequences(std.testing.allocator, sink.buf.items);
        defer std.testing.allocator.free(plain);
        try std.testing.expect(displayWidth(plain) <= cols);

        // Web tokens survive as long as the bar has room for them; TAB and ESC
        // (the two keys a soft keyboard cannot type) are dropped last.
        if (cols >= 35) {
            try std.testing.expect(std.mem.indexOf(u8, plain, "TAB") != null);
            try std.testing.expect(std.mem.indexOf(u8, plain, "ESC") != null);
        }
        if (cols >= 39) try std.testing.expect(std.mem.indexOf(u8, plain, "SHIFT +") != null);
        if (cols >= 46) try std.testing.expect(std.mem.indexOf(u8, plain, "ALT +") != null);
    }
}

test "zeg server ui components StatusBar locked web 的 LOCKED 不高亮" {
    const alloc = std.testing.allocator;
    const p = themes.DEFAULT_PALETTE;

    const Sink = struct {
        allocator: std.mem.Allocator,
        buf: std.ArrayList(u8) = .empty,

        fn write(self: *@This(), bytes: []const u8) !void {
            try self.buf.appendSlice(self.allocator, bytes);
        }
    };

    // Web client: the tile uses the plain tile colours (the ALT/SHIFT/ESC
    // tokens are the interactive part of that bar).
    {
        var sink = Sink{ .allocator = alloc };
        defer sink.buf.deinit(alloc);
        const bar = StatusBar{
            .mode = "locked",
            .superkey = "CTRL",
            .sticky_modifiers_available = true,
        };
        _ = try bar.renderToOutput(&sink, 1, 80);
        const unsel = try std.fmt.allocPrint(alloc, "\x1b[38;5;{d};48;5;{d}m\x1b[1m \x1b[38;5;{d};48;5;{d}m\x1b[1mq", .{ p.fg, p.unsel_bg, p.emph0, p.unsel_bg });
        defer alloc.free(unsel);
        try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, unsel) != null);
        const sel = try std.fmt.allocPrint(alloc, "\x1b[38;5;{d};48;5;{d}m\x1b[1m \x1b[38;5;{d};48;5;{d}m\x1b[1mq", .{ p.sel_fg, p.sel_bg, p.sel_fg, p.sel_bg });
        defer alloc.free(sel);
        try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, sel) == null);
    }

    // Native terminals keep the secondary-menu main-title look.
    {
        var sink = Sink{ .allocator = alloc };
        defer sink.buf.deinit(alloc);
        const bar = StatusBar{ .mode = "locked", .superkey = "CTRL" };
        _ = try bar.renderToOutput(&sink, 1, 80);
        const sel = try std.fmt.allocPrint(alloc, "\x1b[38;5;{d};48;5;{d}m\x1b[1m \x1b[38;5;{d};48;5;{d}m\x1b[1mq", .{ p.sel_fg, p.sel_bg, p.sel_fg, p.sel_bg });
        defer alloc.free(sel);
        try std.testing.expect(std.mem.indexOf(u8, sink.buf.items, sel) != null);
    }
}

test "zeg server ui components StatusBar token 分隔符在任意宽度下都可被网页命中" {
    const Sink = struct {
        allocator: std.mem.Allocator,
        buf: std.ArrayList(u8) = .empty,
        fn write(self: *@This(), bytes: []const u8) !void {
            try self.buf.appendSlice(self.allocator, bytes);
        }
    };
    // The web page's tap hit-testing (`stickyTokenAt` in index.html) finds a
    // token by regex and accepts it only when it starts the line or follows a
    // space / `│` separator, and (for modifiers) is followed by `+`. A token
    // glued to another word would be drawn but never respond to a tap — the
    // "tap works but nothing lights up" report from a phone.
    const tokens = [_][]const u8{ "CTRL", "ALT", "SHIFT", "TAB", "ESC" };
    for ([_][]const u8{ "normal", "locked" }) |mode| {
        var cols: usize = 10;
        while (cols <= 120) : (cols += 1) {
            var sink = Sink{ .allocator = std.testing.allocator };
            defer sink.buf.deinit(std.testing.allocator);
            const bar = StatusBar{
                .mode = mode,
                .superkey = "CTRL",
                .sticky_modifiers_available = true,
            };
            _ = try bar.renderToOutput(&sink, 1, cols);
            const plain = try stripEscapeSequences(std.testing.allocator, sink.buf.items);
            defer std.testing.allocator.free(plain);
            try std.testing.expect(displayWidth(plain) <= cols);

            for (tokens) |token| {
                var from: usize = 0;
                while (std.mem.indexOfPos(u8, plain, from, token)) |at| {
                    from = at + token.len;
                    const prev_ok = at == 0 or plain[at - 1] == ' ' or
                        std.mem.startsWith(u8, plain[at - 1 ..], "\u{2502}");
                    const after = at + token.len;
                    const next_ok = after == plain.len or
                        plain[after] == ' ' or plain[after] == '+' or
                        std.mem.startsWith(u8, plain[after..], "\u{2502}");
                    if (!prev_ok or !next_ok) {
                        std.debug.print("mode={s} cols={d} bar=[{s}] token={s} at {d}\n", .{ mode, cols, plain, token, at });
                        return error.TokenNotTappable;
                    }
                }
            }
        }
    }
}

test "zeg server ui components StatusBar web 客户端不画 ] SWITCH" {
    // Web clients always show the ` ALT +│ SHIFT +│ TAB│ ESC` action tokens and
    // have no CTRL/ALT preview to switch to, so the `] SWITCH` tile (full name
    // in the wide bar, ` ] ` in the key-only one) must not be drawn for them.
    // Native terminals keep it.
    const alloc = std.testing.allocator;
    for ([_]bool{ true, false }) |web| {
        for ([_]usize{ 200, 120, 80, 60, 40 }) |cols| {
            var layout = MenuLayout{};
            const bar = StatusBar{
                .mode = "normal",
                .superkey = "CTRL",
                .sticky_modifiers_available = web,
                .menu_layout = &layout,
            };
            const rendered = try bar.render(alloc, cols);
            defer alloc.free(rendered);
            const plain = try stripEscapeSequences(alloc, rendered);
            defer alloc.free(plain);
            if (web) {
                try std.testing.expect(std.mem.indexOf(u8, plain, "SWITCH") == null);
                try std.testing.expect(std.mem.indexOf(u8, plain, " ] ") == null);
                if (cols >= 120) {
                    // The action tokens that replace the preview are still drawn.
                    try std.testing.expect(std.mem.indexOf(u8, plain, "ALT +") != null);
                    try std.testing.expect(std.mem.indexOf(u8, plain, "SHIFT +") != null);
                    try std.testing.expect(std.mem.indexOf(u8, plain, "TAB") != null);
                    try std.testing.expect(std.mem.indexOf(u8, plain, "ESC") != null);
                }
            } else if (cols == 200) {
                // Wide native bars do carry it (it is the first label to be
                // dropped when the bar narrows).
                try std.testing.expect(std.mem.indexOf(u8, plain, "SWITCH") != null);
            }
        }
    }
}
