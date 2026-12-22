/// Terminal grid — character storage, ANSI parsing, and cursor management.
///
/// The Grid is a virtual terminal emulator that:
/// - Stores characters in a 2D grid with scrollback buffer
/// - Parses ANSI/VT escape sequences
/// - Manages cursor state, text attributes, and terminal modes
/// - Handles line wrapping, scrolling, tab stops
/// - Supports alternate screen buffer

const std = @import("std");
const utils = @import("utils");
const terminal_character = @import("terminal_character.zig");
const AnsiCode = terminal_character.AnsiCode;
const CharacterStyles = terminal_character.CharacterStyles;
const TerminalCharacter = terminal_character.TerminalCharacter;
const NamedColor = terminal_character.NamedColor;

// ---------------------------------------------------------------------------
// Constants
// ---------------------------------------------------------------------------

const TABSTOP_WIDTH: usize = 8;
pub const MAX_TITLE_STACK_SIZE: usize = 1000;
pub const DEFAULT_SCROLL_BUFFER_SIZE: usize = 1000;

/// Which mouse events the application asked to receive (DEC private modes
/// 1000 = normal, 1002 = button-event, 1003 = any-event).
pub const MouseTracking = enum { off, normal, button_event, any_event };

/// How mouse events should be encoded back to the application
/// (1006 = SGR, 1005 = UTF-8, otherwise legacy X10).
pub const MouseMode = enum { no_encoding, utf8, sgr };

// ---------------------------------------------------------------------------
// Cursor
// ---------------------------------------------------------------------------

/// Cursor position and style state.
pub const Cursor = struct {
    x: usize = 0,
    y: usize = 0,
    styles: CharacterStyles = CharacterStyles.Default,
    charset: CharsetIndex = .g0,
    standard_charset: StandardCharset = .us_ascii,

    pub fn reset(self: *Cursor) void {
        self.x = 0;
        self.y = 0;
        self.styles.reset();
        self.charset = .g0;
        self.standard_charset = .us_ascii;
    }
};

/// Character set index (G0-G3).
pub const CharsetIndex = enum { g0, g1, g2, g3 };

/// Standard character set designation.
pub const StandardCharset = enum { us_ascii };

/// Cursor shape/style.
pub const CursorShape = enum {
    default,
    block,
    underline,
    bar,
    block_blinking,
    underline_blinking,
    bar_blinking,
};

// ---------------------------------------------------------------------------
// Row
// ---------------------------------------------------------------------------

/// True when the cell carries no drawable content and may be dropped from the
/// end of a row (same rule as `Row.isBlank`: a space with a background or
/// reverse-video attribute still paints, so it is kept). A width-0 cell is the
/// right half of a wide character and must never be dropped on its own.
fn isTrimmableCell(c: TerminalCharacter) bool {
    if (c.width == 0) return false; // right half of a wide character
    if (c.character != ' ') return false;
    if (c.styles.background) |bg| {
        if (std.meta.activeTag(bg) != .reset) return false;
    }
    if (c.styles.reverse) |rv| {
        if (std.meta.activeTag(rv) == .on) return false;
    }
    return true;
}

/// A single row of terminal characters.
///
/// Modelled after zeg's `Row` (the Rust original): only the cells that were
/// actually written are stored — a row is **never padded to the grid width**.
/// `chars.len` is therefore the row's display width in columns (a wide
/// character occupies a width-2 cell followed by a width-0 filler cell, so the
/// cell count always equals the column count).
///
/// Not storing padding is what makes a pane drag cheap: widening a pane only
/// moves the cells of following wrapped rows back into the rows above instead
/// of copying a full grid-width row per line, and blank rows carry no cells at
/// all (they render as a single erase-to-end-of-line).
pub const Row = struct {
    allocator: std.mem.Allocator,
    chars: std.ArrayList(TerminalCharacter) = .empty,
    is_canonical: bool = true,

    /// An empty row (no padding cells).
    pub fn init(allocator: std.mem.Allocator) Row {
        return Row{ .allocator = allocator };
    }

    pub fn deinit(self: *Row) void {
        self.chars.deinit(self.allocator);
    }

    pub fn clone(self: *const Row, allocator: std.mem.Allocator) !Row {
        var new_chars = try std.ArrayList(TerminalCharacter).initCapacity(allocator, self.chars.items.len);
        new_chars.appendSliceAssumeCapacity(self.chars.items);
        return Row{
            .allocator = allocator,
            .chars = new_chars,
            .is_canonical = self.is_canonical,
        };
    }

    /// Display width of the row in columns.
    pub fn width(self: *const Row) usize {
        return self.chars.items.len;
    }

    /// Width of the row up to its last cell that is not blank padding.
    pub fn contentWidth(self: *const Row) usize {
        var end = self.chars.items.len;
        while (end > 0 and isTrimmableCell(self.chars.items[end - 1])) end -= 1;
        return end;
    }

    /// Grow the row with blank cells up to `len` columns.
    pub fn padTo(self: *Row, len: usize) void {
        while (self.chars.items.len < len) {
            self.chars.append(self.allocator, TerminalCharacter.EMPTY) catch return;
        }
    }

    /// Replace the character at `col`. Writing past the end pads the row with
    /// blanks first (cursor positioning), exactly like zeg's
    /// `add_character_at`.
    pub fn setCell(self: *Row, col: usize, char: TerminalCharacter) void {
        if (col < self.chars.items.len) {
            self.chars.items[col] = char;
            return;
        }
        self.padTo(col);
        if (col == self.chars.items.len) self.chars.append(self.allocator, char) catch {};
    }

    /// Get the character at `col` (blank beyond the stored cells).
    pub fn cell(self: *const Row, col: usize) TerminalCharacter {
        if (col < self.chars.items.len) return self.chars.items[col];
        return TerminalCharacter.EMPTY;
    }

    /// Drop the cells from `col` on (erase-to-end-of-line).
    pub fn truncateTo(self: *Row, col: usize) void {
        var n = @min(col, self.chars.items.len);
        // Never leave the right half of a wide character dangling.
        if (n > 0 and n < self.chars.items.len and self.chars.items[n].width == 0) n -= 1;
        if (n < self.chars.items.len) self.chars.shrinkRetainingCapacity(n);
    }

    /// Drop trailing blank cells (padding that an insert/erase may have left).
    pub fn trimTrailingBlanks(self: *Row) void {
        var n = self.chars.items.len;
        while (n > 0 and isTrimmableCell(self.chars.items[n - 1])) n -= 1;
        if (n < self.chars.items.len) self.chars.shrinkRetainingCapacity(n);
    }

    /// Check whether the row has any non-space content within `max_cols`.
    /// A space with a non-default background or reverse video still counts
    /// as drawable: the background paints the blank padding around e.g. pi's
    /// highlighted input line, and reverse video is how many TUIs (pi, nano)
    /// draw their own block cursor. Erasing those cells would break the
    /// background block or make the cursor invisible until text is typed.
    /// Mirrors zeg's `dump_screen` "something drawable" check.
    pub fn isBlank(self: *const Row, max_cols: usize) bool {
        const n = @min(self.chars.items.len, max_cols);
        for (self.chars.items[0..n]) |c| {
            if (c.character != ' ') return false;
            if (c.styles.background) |bg| {
                if (std.meta.activeTag(bg) != .reset) return false;
            }
            if (c.styles.reverse) |rv| {
                if (std.meta.activeTag(rv) == .on) return false;
            }
        }
        return true;
    }

    /// Reset this row to empty.
    pub fn reset(self: *Row) void {
        self.chars.clearRetainingCapacity();
        self.is_canonical = true;
    }

    /// Erase from `col` to the end of the row.
    pub fn clearFrom(self: *Row, col: usize) void {
        self.truncateTo(col);
    }

    /// Erase from the start of the row through `col` (inclusive).
    pub fn clearTo(self: *Row, col: usize) void {
        const end = @min(col + 1, self.chars.items.len);
        var i: usize = 0;
        while (i < end) : (i += 1) {
            if (self.chars.items[i].width == 0 and i > 0) self.chars.items[i - 1] = TerminalCharacter.EMPTY;
            self.chars.items[i] = TerminalCharacter.EMPTY;
        }
        self.trimTrailingBlanks();
    }

    /// Erase all cells (keeping the buffer for reuse).
    pub fn clearAll(self: *Row) void {
        self.chars.clearRetainingCapacity();
    }
};

// ---------------------------------------------------------------------------
// VTE Parser State Machine
// ---------------------------------------------------------------------------

/// Parser state for ANSI escape sequences.
const ParserState = enum {
    ground,
    escape,
    escape_intermediate,
    csi_entry,
    csi_param,
    csi_intermediate,
    csi_ignore,
    osc_string,
    osc_escape,
    dcs_entry,
    dcs_param,
    dcs_intermediate,
    dcs_pass_through,
    sos_or_pm_or_apc,
};

/// Action to take when a character is processed.
const ActionTag = enum {
    ignore,
    print,
    execute,
    clear,
    collect,
    param,
    osc_start,
    osc_put,
    osc_end,
    hook,
    put,
    unhook,
    csi_dispatch,
    esc_dispatch,
};

/// CSI parameter accumulator.
const CsiParam = struct {
    params: [16]i32 = @splat(0),
    param_count: usize = 1, // always at least one (default 0)

    fn reset(self: *CsiParam) void {
        @memset(&self.params, 0);
        self.param_count = 1;
    }

    fn pushParam(self: *CsiParam) void {
        if (self.param_count < 16) {
            self.params[self.param_count] = 0;
            self.param_count += 1;
        }
    }

    fn extendParam(self: *CsiParam, digit: u8) void {
        const idx = self.param_count - 1;
        // Saturate instead of overflowing: a long numeric parameter (e.g.
        // `\x1b[99999999999999A`) comes straight from pane output, so it can
        // be crafted by any program or by `cat`-ing a hostile file. Signed
        // overflow is safety-checked Illegal Behavior, which in the shipped
        // ReleaseSmall build is undefined behaviour rather than a panic.
        self.params[idx] = self.params[idx] *| 10 +| @as(i32, digit - '0');
    }

    fn get(self: *const CsiParam, idx: usize, default: i32) i32 {
        if (idx < self.param_count) return self.params[idx];
        return default;
    }
};

// ---------------------------------------------------------------------------
// Grid
// ---------------------------------------------------------------------------

/// Character-oriented terminal grid with scrollback.
pub const Grid = struct {
    allocator: std.mem.Allocator,

    /// Viewport rows (visible area).
    viewport: std.ArrayList(Row),
    /// Scrollback buffer (above viewport).
    lines_above: std.ArrayList(Row),
    /// Lines below viewport (used during scroll).
    lines_below: std.ArrayList(Row),

    /// Scratch/recycle buffers for `reflowColumns`. Keeping them on the Grid
    /// makes an interactive pane drag allocation-free after the first reflow.
    reflow_rows: std.ArrayList(Row) = .empty,
    reflow_pulled: std.ArrayList(Row) = .empty,
    reflow_out: std.ArrayList(Row) = .empty,
    reflow_tmp: std.ArrayList(Row) = .empty,
    /// Rows of the input line that are kept at their previous layout while
    /// narrowing (see `keepCursorLineOnNarrow`).
    reflow_kept: std.ArrayList(Row) = .empty,
    reflow_pool: std.ArrayList(Row) = .empty,

    /// Cursor state.
    cursor: Cursor = Cursor{},
    /// Saved cursor positions (for DECSC/DECRC).
    saved_cursors: [2]Cursor = @splat(.{}),
    /// DECTCEM cursor visibility (`CSI ? 25 h/l`). Full-screen apps like pi
    /// hide the hardware cursor and draw their own; the renderer must honour
    /// this instead of forcing the cursor visible on every frame.
    cursor_hidden: bool = false,

    /// Terminal dimensions.
    cols: usize,
    rows: usize,
    /// Maximum scrollback buffer size.
    scroll_buffer_size: usize,

    /// Tab stops.
    tab_stops: std.DynamicBitSet,

    /// Alternate screen buffer state.
    use_alt_screen: bool = false,
    alt_viewport: std.ArrayList(Row),
    /// Scrollback belonging to the alternate screen: on entering the alt
    /// buffer the main screen's scrollback is stashed here and `lines_above`
    /// starts empty, so an alt-screen app has no multiplexer scrollback
    /// (mirrors zeg's `AlternateScreenState`). Restored on exit.
    alt_lines_above: std.ArrayList(Row),

    /// Whether the terminal is using bracketed paste mode.
    bracketed_paste_mode: bool = false,
    /// Whether mouse reporting is enabled (any of modes 1000/1002/1003).
    mouse_reporting: bool = false,
    /// Which mouse events the application subscribed to.
    mouse_tracking: MouseTracking = .off,
    /// Encoding requested for mouse reports (1005/1006).
    mouse_mode: MouseMode = .no_encoding,
    /// Whether application cursor keys mode is enabled.
    app_cursor_keys: bool = false,
    /// Whether application keypad mode is enabled.
    app_keypad: bool = false,
    /// DECAWM: when false, a character that would overflow the right margin
    /// is dropped instead of wrapping to the next line (`CSI ? 7 l`).
    auto_wrap: bool = true,
    /// IRM (ANSI insert mode, `CSI 4 h`): while true, printed characters are
    /// inserted at the cursor and push the rest of the row right instead of
    /// overwriting it. nano/pico wrap every keystroke in `CSI 4 h`/`CSI 4 l`
    /// and rely on the emulator to do the shift.
    insert_mode: bool = false,
    /// Synchronized output (`CSI ? 2026 h/l`): while true the app is building
    /// a frame and the screen should not push it to clients yet.
    sync_output: bool = false,

    /// Window title (set by OSC sequences).
    title: [256]u8 = @splat(0),
    title_len: usize = 0,

    /// Title stack for push/pop.
    title_stack: std.ArrayList([256]u8),
    title_stack_len: std.ArrayList(usize),

    /// Current working directory reported by the pane's shell via OSC 7
    /// (`file://host/path`). Used to resolve relative paths for the PANE
    /// menu's `e` export prompt. Owned by the grid.
    cwd: ?[]const u8 = null,

    /// VTE parser state.
    parse_state: ParserState = .ground,
    csi_params: CsiParam = CsiParam{},
    csi_intermediate_chars: [4]u8 = @splat(0),
    csi_intermediate_count: usize = 0,
    osc_buffer: [4096]u8 = @splat(0),
    osc_buffer_len: usize = 0,
    private_marker: u8 = 0,

    // Sixel support (placeholder).
    sixel_enabled: bool = false,

    /// Scroll region boundaries (0-indexed, default: full viewport).
    scroll_region_top: usize = 0,
    scroll_region_bottom: usize,

    /// Current hyperlink URI for OSC 8 hyperlinks.
    current_hyperlink: []const u8 = "",

    /// Text received via OSC 52 (set-clipboard); drained by the screen thread
    /// and forwarded to the outer terminal. Owned by the grid.
    pending_clipboard_update: ?[]u8 = null,
    /// Absolute file path requested by a pane via OSC 5522 (`zeg-download`);
    /// drained by the screen thread and broadcast to clients as
    /// `download_file`. Owned by the grid.
    pending_download_request: ?[]u8 = null,
    /// Replies the terminal owes the application for DA/DSR/OSC-color queries.
    /// The screen drains this after `processBytes` and writes it back to the
    /// pane's PTY, like a real terminal would.
    pending_responses: std.ArrayList(u8) = .empty,

    /// The maximum number of columns used across all rows (for performance).
    max_cols: usize,

    /// Whether the output buffer needs regeneration since the grid changed.
    output_buffer_dirty: bool = false,

    /// UTF-8 multi-byte sequence decoding state.
    utf8_codepoint: u21 = 0,
    utf8_bytes_left: u3 = 0,

    pub fn init(allocator: std.mem.Allocator, cols: usize, rows: usize) !Grid {
        // `rows == 0` would underflow `scroll_region_bottom` below; callers
        // clamp to >= 1, reject it here so a future caller cannot trip it.
        if (rows == 0) return error.InvalidSize;
        const scroll_buf = DEFAULT_SCROLL_BUFFER_SIZE;
        var viewport = try std.ArrayList(Row).initCapacity(allocator, rows);
        var i: usize = 0;
        while (i < rows) : (i += 1) {
            viewport.appendAssumeCapacity(Row.init(allocator));
        }

        var alt_viewport = try std.ArrayList(Row).initCapacity(allocator, rows);
        i = 0;
        while (i < rows) : (i += 1) {
            alt_viewport.appendAssumeCapacity(Row.init(allocator));
        }

        var tab_stops = try std.DynamicBitSet.initEmpty(allocator, cols);
        // Set default tab stops every 8 columns
        var t: usize = TABSTOP_WIDTH - 1;
        while (t < cols) : (t += TABSTOP_WIDTH) {
            tab_stops.set(t);
        }

        return Grid{
            .allocator = allocator,
            .viewport = viewport,
            .lines_above = .empty,
            .lines_below = .empty,
            .alt_viewport = alt_viewport,
            .alt_lines_above = .empty,
            .cols = cols,
            .rows = rows,
            .scroll_buffer_size = scroll_buf,
            .scroll_region_bottom = rows - 1,
            .tab_stops = tab_stops,
            .max_cols = cols,
            .title_stack = .empty,
            .title_stack_len = .empty,
        };
    }

    pub fn deinit(self: *Grid) void {
        for (self.viewport.items) |*r| r.deinit();
        self.viewport.deinit(self.allocator);
        for (self.alt_viewport.items) |*r| r.deinit();
        self.alt_viewport.deinit(self.allocator);
        for (self.alt_lines_above.items) |*r| r.deinit();
        self.alt_lines_above.deinit(self.allocator);
        for (self.lines_above.items) |*r| r.deinit();
        self.lines_above.deinit(self.allocator);
        for (self.lines_below.items) |*r| r.deinit();
        self.lines_below.deinit(self.allocator);
        for (self.reflow_rows.items) |*r| r.deinit();
        self.reflow_rows.deinit(self.allocator);
        for (self.reflow_pulled.items) |*r| r.deinit();
        self.reflow_pulled.deinit(self.allocator);
        for (self.reflow_out.items) |*r| r.deinit();
        self.reflow_out.deinit(self.allocator);
        for (self.reflow_tmp.items) |*r| r.deinit();
        self.reflow_tmp.deinit(self.allocator);
        for (self.reflow_kept.items) |*r| r.deinit();
        self.reflow_kept.deinit(self.allocator);
        for (self.reflow_pool.items) |*r| r.deinit();
        self.reflow_pool.deinit(self.allocator);
        self.tab_stops.deinit();
        self.title_stack.deinit(self.allocator);
        self.title_stack_len.deinit(self.allocator);
        if (self.current_hyperlink.len > 0) self.allocator.free(self.current_hyperlink);
        if (self.pending_clipboard_update) |p| self.allocator.free(p);
        if (self.pending_download_request) |p| self.allocator.free(p);
        self.pending_responses.deinit(self.allocator);
        if (self.cwd) |c| self.allocator.free(c);
    }

    /// Store the pane's working directory (OSC 7 or the cwd it was spawned in).
    /// `cwd` is copied; an empty value clears it.
    pub fn setCwd(self: *Grid, cwd: []const u8) void {
        const owned: ?[]const u8 = if (cwd.len > 0) (self.allocator.dupe(u8, cwd) catch return) else null;
        if (self.cwd) |old| self.allocator.free(old);
        self.cwd = owned;
    }

    /// Parse the payload of an OSC 7 (`file://<host>/<path>`) sequence and
    /// remember the path as the pane's cwd. Percent escapes are decoded.
    fn handleOsc7(self: *Grid, params: []const u8) void {
        const prefix = "file://";
        if (!std.mem.startsWith(u8, params, prefix)) return;
        const rest = params[prefix.len..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return;
        const encoded = rest[slash..];
        if (encoded.len == 0) return;

        var buf: [4096]u8 = undefined;
        var out_len: usize = 0;
        var i: usize = 0;
        while (i < encoded.len and out_len < buf.len) {
            const ch = encoded[i];
            if (ch == '%' and i + 2 < encoded.len) {
                const hi: ?u8 = std.fmt.charToDigit(encoded[i + 1], 16) catch null;
                const lo: ?u8 = std.fmt.charToDigit(encoded[i + 2], 16) catch null;
                if (hi != null and lo != null) {
                    buf[out_len] = hi.? * 16 + lo.?;
                    out_len += 1;
                    i += 3;
                    continue;
                }
            }
            buf[out_len] = ch;
            out_len += 1;
            i += 1;
        }
        self.setCwd(buf[0..out_len]);
    }

    // -----------------------------------------------------------------------
    // Resize
    // -----------------------------------------------------------------------

    /// Resize the grid (mirrors zeg's `change_size`).
    ///
    /// Rows store no padding, so a width change is cheap:
    ///
    /// * widening first *absorbs* the cells of following wrapped rows into the
    ///   rows above (`absorbContinuationRows`). Dragging a pane edge by one
    ///   column moves one cell per line instead of re-splitting the buffer.
    /// * if no row is wider than the new width afterwards, nothing else needs
    ///   to happen at all (the common widening case is allocation-free).
    /// * narrowing re-splits the logical lines that no longer fit
    ///   (`reflowColumns`), moving each cell once and reusing recycled rows.
    ///
    /// Height changes stay bottom-anchored so the prompt/cursor keeps its place.
    pub fn resize(self: *Grid, new_cols: usize, new_rows: usize) void {
        if (new_cols == 0 or new_rows == 0) return;
        if (new_cols == self.cols and new_rows == self.rows) return;

        if (self.use_alt_screen) {
            // The application owns the alternate buffer and repaints it on
            // SIGWINCH, so — like zeg — only the size is recorded. This is
            // what makes dragging a full-screen TUI pane cheap.
            self.resizeAltScreen(new_cols, new_rows);
            self.finishResize();
            return;
        }

        if (new_cols != self.cols) {
            // Narrowing: keep the input line at its previous layout when it
            // would otherwise wrap into more rows. Shells (zsh) redraw
            // the prompt after SIGWINCH using the row count of the *previous*
            // width; reflowing the line first makes that redraw start one row
            // too low and leaves a copy of the stale prompt behind. Keeping the
            // line as the application last wrote it makes the redraw line up;
            // the application repaints it at the new width immediately after.
            if (new_cols < self.cols and self.keepCursorLineOnNarrow(new_cols, new_rows)) {
                self.trimRowPool();
                self.finishResize();
                return;
            }
            self.absorbContinuationRows(new_cols);
            if (self.hasRowWiderThan(new_cols)) {
                self.reflowColumns(new_cols, new_rows);
            } else {
                self.cols = new_cols;
                // Absorbing rows shortens the viewport, so the height has to
                // be restored (pulling scrollback) even when the requested
                // height did not change.
                self.adjustMainHeight(new_rows);
                self.trimRowPool();
            }
        } else if (new_rows != self.rows) {
            self.adjustMainHeight(new_rows);
        }
        self.finishResize();
    }

    /// Alternate-screen resize: record the new size and adjust the number of
    /// rows. The stashed main screen keeps its rows untouched; `exitAltScreen`
    /// reflows it to the size the grid has by then.
    fn resizeAltScreen(self: *Grid, new_cols: usize, new_rows: usize) void {
        while (self.viewport.items.len > new_rows) {
            const row = self.viewport.pop().?;
            self.recycleRow(row);
        }
        while (self.viewport.items.len < new_rows) {
            self.viewport.append(self.allocator, self.takeRow()) catch break;
        }
        self.cols = new_cols;
        self.rows = new_rows;
    }

    /// Pull the cells of wrapped continuation rows back into the rows above
    /// them, up to `new_cols`. This is the widening path: no re-splitting and
    /// no per-line scratch buffer, only the cells that cross a row boundary
    /// are moved (one column per line when dragging the pane edge by one).
    fn absorbContinuationRows(self: *Grid, new_cols: usize) void {
        var i: usize = 0;
        while (i + 1 < self.viewport.items.len) {
            if (self.viewport.items[i + 1].is_canonical) {
                i += 1;
                continue;
            }
            const base = &self.viewport.items[i];
            if (base.width() >= new_cols) {
                i += 1;
                continue;
            }
            const avail = new_cols - base.width();
            const base_width = base.width();
            const next = &self.viewport.items[i + 1];
            if (next.width() <= avail) {
                base.chars.appendSlice(self.allocator, next.chars.items) catch {
                    i += 1;
                    continue;
                };
                const merged = self.viewport.orderedRemove(i + 1);
                self.recycleRow(merged);
                // A row disappeared: shift the cursor if it was on/below it.
                if (self.cursor.y == i + 1) {
                    self.cursor.y = i;
                    self.cursor.x += base_width;
                } else if (self.cursor.y > i + 1) {
                    self.cursor.y -= 1;
                }
            } else {
                // Move only the cells that fit; never split a wide character.
                var k = avail;
                if (k < next.chars.items.len and k > 1 and next.chars.items[k].width == 0) k -= 1;
                base.chars.appendSlice(self.allocator, next.chars.items[0..k]) catch {
                    i += 1;
                    continue;
                };
                std.mem.copyForwards(
                    TerminalCharacter,
                    next.chars.items[0 .. next.chars.items.len - k],
                    next.chars.items[k..],
                );
                next.chars.shrinkRetainingCapacity(next.chars.items.len - k);
                // No row disappeared, but the cursor may have sat on the
                // cells that moved into the row above.
                if (self.cursor.y == i + 1) {
                    if (self.cursor.x < k) {
                        self.cursor.y = i;
                        self.cursor.x += base_width;
                    } else {
                        self.cursor.x -= k;
                    }
                }
                i += 1;
            }
        }
    }

    fn hasRowWiderThan(self: *const Grid, cols: usize) bool {
        for (self.viewport.items) |*row| {
            if (row.width() > cols) return true;
        }
        return false;
    }

    // ---- reflow helpers ---------------------------------------------------

    /// Keep a detached row for reuse (its character buffer is kept).
    fn recycleRow(self: *Grid, row: Row) void {
        var r = row;
        self.reflow_pool.append(self.allocator, r) catch r.deinit();
    }

    /// Take a reusable (empty) row from the pool, keeping its buffer.
    fn takeRow(self: *Grid) Row {
        if (self.reflow_pool.pop()) |row| {
            var r = row;
            r.chars.clearRetainingCapacity();
            r.is_canonical = true;
            return r;
        }
        return Row.init(self.allocator);
    }

    /// Merge the logical lines formed by `viewport[start..end]` into single
    /// unpadded rows (zeg's `Row::from_rows`): wrapped rows append their
    /// cells to the row above and are recycled.
    fn mergeRange(self: *Grid, start: usize, end: usize) void {
        var i = start;
        while (i < end) : (i += 1) {
            var row = self.viewport.items[i];
            if (row.is_canonical or self.reflow_rows.items.len == 0) {
                self.reflow_rows.append(self.allocator, row) catch row.deinit();
            } else {
                const base = &self.reflow_rows.items[self.reflow_rows.items.len - 1];
                base.chars.appendSlice(self.allocator, row.chars.items) catch {};
                self.recycleRow(row);
            }
        }
    }

    /// Merge every logical line of the viewport into a single unpadded row.
    /// When the viewport starts with a continuation, its canonical start row
    /// is pulled back out of scrollback so the line is reflowed as a whole.
    fn mergeViewportLines(self: *Grid) void {
        self.reflow_rows.clearRetainingCapacity();

        var start: usize = 0;
        if (self.viewport.items.len > 0 and !self.viewport.items[0].is_canonical and
            self.lines_above.items.len > 0)
        {
            var s = self.lines_above.items.len - 1;
            while (s > 0 and !self.lines_above.items[s].is_canonical) s -= 1;

            var line = self.lines_above.items[s];
            var j = s + 1;
            while (j < self.lines_above.items.len) : (j += 1) {
                line.chars.appendSlice(self.allocator, self.lines_above.items[j].chars.items) catch {};
                self.recycleRow(self.lines_above.items[j]);
            }
            self.lines_above.shrinkRetainingCapacity(s);

            while (start < self.viewport.items.len and !self.viewport.items[start].is_canonical) : (start += 1) {
                line.chars.appendSlice(self.allocator, self.viewport.items[start].chars.items) catch {};
                self.recycleRow(self.viewport.items[start]);
            }
            self.reflow_rows.append(self.allocator, line) catch line.deinit();
        }

        self.mergeRange(start, self.viewport.items.len);
    }

    /// Merge + split `viewport[start..end]` at `new_cols`, appending the
    /// resulting display rows to `out`.
    fn reflowRange(self: *Grid, start: usize, end: usize, new_cols: usize, out: *std.ArrayList(Row)) void {
        self.reflow_rows.clearRetainingCapacity();
        self.mergeRange(start, end);
        for (self.reflow_rows.items) |*line| self.emitLine(line, new_cols, out);
        self.reflow_rows.clearRetainingCapacity();
    }

    /// Split one unpadded logical line at `new_cols` and append the display
    /// rows to `out`. The first chunk reuses `line` itself (truncated in
    /// place); further chunks copy the remaining cells into rows taken from
    /// the recycle pool. Trailing blank cells of the line are trimmed first —
    /// zeg does the same ("terminals don't trim empty lines") and it is the
    /// only place padding can legitimately sit, so spaces inside wrapped
    /// content are never touched.
    ///
    /// Note: `shrinkRetainingCapacity` poisons the dropped tail in this Zig
    /// version, so the continuation chunks are copied *before* the first chunk
    /// is truncated.
    fn emitLine(self: *Grid, line: *Row, new_cols: usize, out: *std.ArrayList(Row)) void {
        var n = line.chars.items.len;
        while (n > 0 and isTrimmableCell(line.chars.items[n - 1])) n -= 1;
        line.chars.shrinkRetainingCapacity(n);

        const cells = line.chars.items;
        var first_end = @min(new_cols, n);
        // Never start the next row with the right half of a wide character.
        if (first_end < n and first_end > 1 and cells[first_end].width == 0) first_end -= 1;

        // Copy the continuation chunks first (the line's tail is still intact).
        self.reflow_tmp.clearRetainingCapacity();
        var start = first_end;
        while (start < n) {
            var end = @min(start + new_cols, n);
            if (end < n and end > start + 1 and cells[end].width == 0) end -= 1;
            var row = self.takeRow();
            row.is_canonical = false;
            row.chars.appendSlice(self.allocator, cells[start..end]) catch {};
            self.reflow_tmp.append(self.allocator, row) catch row.deinit();
            start = end;
        }

        line.chars.shrinkRetainingCapacity(first_end);
        out.append(self.allocator, line.*) catch {
            line.deinit();
            for (self.reflow_tmp.items) |*r| r.deinit();
            self.reflow_tmp.clearRetainingCapacity();
            return;
        };
        for (self.reflow_tmp.items) |*row| {
            out.append(self.allocator, row.*) catch row.deinit();
        }
        self.reflow_tmp.clearRetainingCapacity();
    }

    /// Result of `pullScrollbackLine`: how many viewport rows were absorbed
    /// into the pulled line and how many rows were inserted at the top.
    const PullResult = struct { absorbed: usize = 0, taken: usize = 0 };

    /// Pull the last logical line of scrollback into the viewport, re-split at
    /// `new_cols`, inserting as many of its rows as fit at the top. When the
    /// viewport starts with wrapped continuations, they belong to the same
    /// logical line and are merged in first (zeg does the same in
    /// `transfer_rows_from_lines_above_to_viewport`); otherwise the row
    /// boundaries of that line would not line up. The rest of the line stays in
    /// scrollback.
    fn pullScrollbackLine(self: *Grid, out: *std.ArrayList(Row), new_cols: usize, target_rows: usize) PullResult {
        if (self.lines_above.items.len == 0) return .{};

        var s = self.lines_above.items.len - 1;
        while (s > 0 and !self.lines_above.items[s].is_canonical) s -= 1;

        var line = self.lines_above.items[s];
        var j = s + 1;
        while (j < self.lines_above.items.len) : (j += 1) {
            line.chars.appendSlice(self.allocator, self.lines_above.items[j].chars.items) catch {};
            self.recycleRow(self.lines_above.items[j]);
        }
        self.lines_above.shrinkRetainingCapacity(s);

        // Absorb the viewport's leading continuation rows: they continue the
        // line that was just pulled out of scrollback.
        var absorbed: usize = 0;
        while (absorbed < out.items.len and !out.items[absorbed].is_canonical) : (absorbed += 1) {
            line.chars.appendSlice(self.allocator, out.items[absorbed].chars.items) catch {};
            self.recycleRow(out.items[absorbed]);
        }
        var k: usize = 0;
        while (k < absorbed) : (k += 1) _ = out.orderedRemove(0);

        self.reflow_pulled.clearRetainingCapacity();
        self.emitLine(&line, new_cols, &self.reflow_pulled);

        var taken: usize = 0;
        var take = @min(target_rows - out.items.len, self.reflow_pulled.items.len);
        while (take > 0) : (take -= 1) {
            var row = self.reflow_pulled.pop().?;
            out.insert(self.allocator, 0, row) catch row.deinit();
            taken += 1;
        }
        // The top part of the pulled line stays in scrollback.
        for (self.reflow_pulled.items) |*row| {
            self.lines_above.append(self.allocator, row.*) catch row.deinit();
        }
        self.reflow_pulled.clearRetainingCapacity();
        return .{ .absorbed = absorbed, .taken = taken };
    }

    /// Keep a bounded number of recycled rows around: their character buffers
    /// are what makes the next drag event allocation-free. Only the surplus is
    /// freed.
    fn trimRowPool(self: *Grid) void {
        const keep = @max(self.rows * 2, 8);
        while (self.reflow_pool.items.len > keep) {
            var row = self.reflow_pool.pop().?;
            row.deinit();
        }
    }

    /// Drop the oldest scrollback rows once the buffer limit is exceeded.
    fn trimScrollback(self: *Grid) void {
        while (self.lines_above.items.len > self.scroll_buffer_size and self.lines_above.items.len > 1) {
            var oldest = self.lines_above.orderedRemove(0);
            oldest.deinit();
        }
    }

    /// Number of display rows a line of `cells` columns needs at `new_cols`
    /// (wide characters never straddle a row boundary; a cell count is a
    /// column count here, so this is a plain ceiling).
    fn rowsForWidth(cells: usize, new_cols: usize) usize {
        if (new_cols == 0) return 1;
        return @max(@as(usize, 1), (cells + new_cols - 1) / new_cols);
    }

    /// Narrowing fast path that leaves the input line untouched.
    ///
    /// Shells redraw their prompt after SIGWINCH using the row count of the
    /// *previous* width; reflowing the prompt line first makes the redraw start
    /// too low and leaves a copy of the stale prompt behind. This is worse when
    /// zsh parks the cursor on a blank line below the prompt (`\r\n`), because
    /// the up-count is then measured from a row that also moved.
    ///
    /// So: when narrowing would make the last content line (the input/prompt
    /// line) wrap into more rows than it currently occupies, keep that line —
    /// and possibly a blank cursor line below it — exactly as the application
    /// last wrote it. Rows above are reflowed normally (scrollback content is
    /// never clipped), and the line itself is re-laid out by the application's
    /// own redraw or by the next widening reflow. Until then it may be wider
    /// than `cols`, which rendering simply clips (xterm-like).
    ///
    /// Returns true when it handled the resize.
    fn keepCursorLineOnNarrow(self: *Grid, new_cols: usize, new_rows: usize) bool {
        if (self.viewport.items.len == 0 or self.cursor.y >= self.viewport.items.len) return false;

        // Last row that actually carries content (trailing blank rows are the
        // unused padding below the prompt).
        var last: usize = self.viewport.items.len;
        while (last > 0 and self.viewport.items[last - 1].width() == 0) last -= 1;
        if (last == 0) return false;

        var line_start = last - 1;
        while (line_start > 0 and !self.viewport.items[line_start].is_canonical) line_start -= 1;
        if (!self.viewport.items[line_start].is_canonical) return false;
        // Rows above must form complete logical lines themselves, otherwise the
        // range reflow below could not merge them correctly.
        if (line_start > 0 and !self.viewport.items[0].is_canonical) return false;

        var line_end = last - 1;
        while (line_end + 1 < self.viewport.items.len and !self.viewport.items[line_end + 1].is_canonical) line_end += 1;
        // The cursor must be on this line or in the blank padding below it.
        if (self.cursor.y < line_start) return false;

        var line_width: usize = 0;
        for (self.viewport.items[line_start .. line_end + 1]) |*row| line_width += row.width();
        const current_rows = line_end - line_start + 1;
        // Only keep it when a reflow would *grow* the row count: that is the
        // case shells mis-handle. A reflow that keeps/shrinks the row count
        // redraws correctly (the cursor-up clamps at the top).
        if (rowsForWidth(line_width, new_cols) <= current_rows) return false;

        // Move the line's rows aside (their cells are kept verbatim).
        self.reflow_kept.clearRetainingCapacity();
        for (self.viewport.items[line_start .. line_end + 1]) |*row| {
            self.reflow_kept.append(self.allocator, row.*) catch {
                for (self.reflow_kept.items) |*kept| kept.deinit();
                self.reflow_kept.clearRetainingCapacity();
                return false;
            };
        }
        const cursor_row_in_line = self.cursor.y - line_start;

        self.reflow_out.clearRetainingCapacity();
        if (line_start > 0) self.reflowRange(0, line_start, new_cols, &self.reflow_out);
        const above_rows = self.reflow_out.items.len;
        for (self.reflow_kept.items) |*row| {
            self.reflow_out.append(self.allocator, row.*) catch row.deinit();
        }
        self.reflow_kept.clearRetainingCapacity();

        // The old viewport rows were moved into `reflow_out`, recycled, or
        // copied into `reflow_kept`; the trailing blank padding can be
        // recycled, then the list itself is dropped without freeing the rest.
        for (self.viewport.items[line_end + 1 ..]) |*row| self.recycleRow(row.*);
        self.viewport.clearRetainingCapacity();

        var removed_top: usize = 0;
        var pulled_above: usize = 0;
        if (self.reflow_out.items.len > new_rows) {
            while (self.reflow_out.items.len > new_rows and
                self.reflow_out.items[self.reflow_out.items.len - 1].width() == 0)
            {
                const row = self.reflow_out.pop().?;
                self.recycleRow(row);
            }
            while (self.reflow_out.items.len > new_rows) {
                var top = self.reflow_out.orderedRemove(0);
                self.lines_above.append(self.allocator, top) catch top.deinit();
                removed_top += 1;
            }
            self.trimScrollback();
        } else if (self.reflow_out.items.len < new_rows) {
            while (self.reflow_out.items.len < new_rows) {
                const r = self.pullScrollbackLine(&self.reflow_out, new_cols, new_rows);
                if (r.absorbed == 0 and r.taken == 0) break;
                pulled_above += r.taken;
            }
            while (self.reflow_out.items.len < new_rows) {
                self.reflow_out.append(self.allocator, self.takeRow()) catch break;
            }
        }

        std.mem.swap(std.ArrayList(Row), &self.viewport, &self.reflow_out);
        self.reflow_out.clearRetainingCapacity();
        self.cols = new_cols;
        self.rows = new_rows;

        const base = above_rows -| removed_top;
        self.cursor.y = @min(base + pulled_above + cursor_row_in_line, new_rows - 1);
        return true;
    }

    /// Column reflow of the main screen (zeg's `change_size`):
    /// merge the visible logical lines, split them at `new_cols`, then adjust
    /// the viewport height by moving rows to/from scrollback.
    fn reflowColumns(self: *Grid, new_cols: usize, new_rows: usize) void {
        // Cursor position as an offset inside its logical line.
        var line_start = self.cursor.y;
        while (line_start > 0 and !self.viewport.items[line_start].is_canonical) line_start -= 1;

        var cursor_offset: usize = self.cursor.x;
        if (line_start == 0 and self.viewport.items.len > 0 and
            !self.viewport.items[0].is_canonical and self.lines_above.items.len > 0)
        {
            var s = self.lines_above.items.len - 1;
            while (s > 0 and !self.lines_above.items[s].is_canonical) s -= 1;
            for (self.lines_above.items[s..]) |*r| cursor_offset += r.width();
        }
        for (self.viewport.items[line_start..self.cursor.y]) |*r| cursor_offset += r.width();

        // Number of lines below the cursor's line; counting from the bottom
        // stays valid when rows are moved to/from scrollback above.
        var lines_below: usize = 0;
        for (self.viewport.items[self.cursor.y + 1 ..]) |*r| {
            if (r.is_canonical) lines_below += 1;
        }
        const old_x = self.cursor.x;

        // Merge the viewport into logical lines, then split them at new_cols.
        self.mergeViewportLines();
        self.viewport.clearRetainingCapacity();

        self.reflow_out.clearRetainingCapacity();
        for (self.reflow_rows.items) |*line| self.emitLine(line, new_cols, &self.reflow_out);
        self.reflow_rows.clearRetainingCapacity();

        // Row index of the cursor's logical line inside the freshly split
        // output. Counting canonical rows from the end is stable across the
        // height adjustment below (which only adds/removes rows at the top or
        // appends blank padding at the bottom).
        var cursor_row: usize = 0;
        {
            var skip = lines_below;
            var idx = self.reflow_out.items.len;
            while (idx > 0) {
                idx -= 1;
                if (self.reflow_out.items[idx].is_canonical) {
                    if (skip == 0) {
                        cursor_row = idx;
                        break;
                    }
                    skip -= 1;
                }
            }
        }

        var pulled_above: usize = 0;
        var removed_top: usize = 0;
        if (self.reflow_out.items.len > new_rows) {
            // Unused blank rows at the bottom disappear first; only rows that
            // carry content are pushed into scrollback (resizing a mostly empty
            // grid must not create blank history).
            while (self.reflow_out.items.len > new_rows and
                self.reflow_out.items[self.reflow_out.items.len - 1].width() == 0)
            {
                const row = self.reflow_out.pop().?;
                self.recycleRow(row);
            }
            while (self.reflow_out.items.len > new_rows) {
                var top = self.reflow_out.orderedRemove(0);
                self.lines_above.append(self.allocator, top) catch top.deinit();
                removed_top += 1;
            }
            self.trimScrollback();
        } else if (self.reflow_out.items.len < new_rows) {
            while (self.reflow_out.items.len < new_rows) {
                const r = self.pullScrollbackLine(&self.reflow_out, new_cols, new_rows);
                if (r.absorbed == 0 and r.taken == 0) break;
                pulled_above += r.taken;
            }
            // Remaining space is blank padding *below* the content.
            while (self.reflow_out.items.len < new_rows) {
                self.reflow_out.append(self.allocator, self.takeRow()) catch break;
            }
        }

        std.mem.swap(std.ArrayList(Row), &self.viewport, &self.reflow_out);
        self.reflow_out.clearRetainingCapacity();
        self.cols = new_cols;
        self.rows = new_rows;

        // Map the cursor back into the reflowed viewport.
        if (cursor_row < removed_top) {
            const lost = removed_top - cursor_row;
            cursor_offset -|= lost * new_cols;
            cursor_row = 0;
        } else {
            cursor_row -= removed_top;
        }
        const line_row = cursor_row + pulled_above;
        var new_y = line_row + cursor_offset / new_cols;
        var new_x = cursor_offset % new_cols;
        // A cursor that sat at end-of-line keeps its place at the end of the
        // previous row rather than jumping to column 0 of the next one.
        if (old_x != 0 and new_x == 0 and new_y > line_row) {
            new_y -= 1;
            new_x = new_cols;
        }
        self.cursor.y = @min(new_y, new_rows - 1);
        self.cursor.x = @min(new_x, new_cols - 1);
        self.trimRowPool();
    }

    /// Normalize the viewport height (bottom-anchored): pull lines from
    /// scrollback into the top or push content rows back. It compares against
    /// the *actual* viewport length, not `self.rows`, because absorbing wrapped
    /// rows during a column resize shortens the viewport as well.
    fn adjustMainHeight(self: *Grid, new_rows: usize) void {
        if (new_rows > self.viewport.items.len) {
            while (self.viewport.items.len < new_rows) {
                const r = self.pullScrollbackLine(&self.viewport, self.cols, new_rows);
                if (r.absorbed == 0 and r.taken == 0) break;
                if (self.cursor.y < r.absorbed) {
                    self.cursor.y = 0;
                    self.cursor.x = @min(self.cursor.x, self.cols - 1);
                } else {
                    self.cursor.y = self.cursor.y - r.absorbed + r.taken;
                }
            }
            // Remaining space is blank padding *below* the content.
            while (self.viewport.items.len < new_rows) {
                self.viewport.append(self.allocator, self.takeRow()) catch break;
            }
        } else if (new_rows < self.viewport.items.len) {
            // Unused padding below the content disappears first, then content
            // rows go back into scrollback.
            while (self.viewport.items.len > new_rows and
                self.viewport.items[self.viewport.items.len - 1].width() == 0)
            {
                const row = self.viewport.pop().?;
                self.recycleRow(row);
            }
            var moved: usize = 0;
            while (self.viewport.items.len > new_rows) {
                var top = self.viewport.orderedRemove(0);
                self.lines_above.append(self.allocator, top) catch top.deinit();
                moved += 1;
            }
            self.trimScrollback();
            self.cursor.y -|= moved;
        }
        self.rows = new_rows;
        if (self.cursor.y >= new_rows) self.cursor.y = new_rows - 1;
    }

    /// Common tail of every resize: tab stops, scroll region, cursor clamp.
    fn finishResize(self: *Grid) void {
        self.max_cols = @max(self.max_cols, self.cols);
        // Keep the tab-stop bitset in sync with the new width. Otherwise a
        // resize wider than the bitset makes `cursorTab` (triggered by a TAB
        // byte, common in `ls`/shell output) call `tab_stops.isSet(x)` with
        // x >= bit_length, which trips a safety assertion and kills the server.
        self.tab_stops.resize(self.cols, false) catch {};
        var ts: usize = TABSTOP_WIDTH - 1;
        while (ts < self.cols) : (ts += TABSTOP_WIDTH) {
            self.tab_stops.set(ts);
        }
        self.scroll_region_top = 0;
        self.scroll_region_bottom = self.rows - 1;
        self.cursor.x = @min(self.cursor.x, self.cols - 1);
        self.cursor.y = @min(self.cursor.y, self.rows - 1);
        self.output_buffer_dirty = true;
    }

    // -----------------------------------------------------------------------
    // Scrollback buffer management
    // -----------------------------------------------------------------------

    fn pushToScrollback(self: *Grid, row: *Row) void {
        // The alternate screen has no multiplexer scrollback: scrolled-off
        // rows are discarded rather than saved (zeg pops them off too).
        if (self.scroll_buffer_size == 0 or self.use_alt_screen) {
            row.deinit();
            return;
        }
        // Clone the row (deep copy) so the original can be freed
        var cloned = row.clone(self.allocator) catch {
            row.deinit();
            return;
        };
        row.deinit();
        self.lines_above.append(self.allocator, cloned) catch {
            cloned.deinit();
            return;
        };
        // Trim scrollback buffer
        while (self.lines_above.items.len > self.scroll_buffer_size and self.lines_above.items.len > 1) {
            var oldest = self.lines_above.orderedRemove(0);
            oldest.deinit();
        }
    }

    /// Rows currently held by the viewport (the screen height after resize).
    fn viewportRows(self: *const Grid) usize {
        return self.viewport.items.len;
    }

    /// Scroll the scroll region up by `count` lines (SU / line feed at the
    /// bottom margin).
    ///
    /// Only a region anchored at the top of the screen feeds the scrollback:
    /// rows scrolled out of an inner region (vim/nano/ncurses repaint inside a
    /// margin area) are discarded, exactly like xterm/alacritty.
    fn scrollUp(self: *Grid, count: usize) void {
        const rows = self.viewportRows();
        if (rows == 0) return;
        const top = self.scroll_region_top;
        const bottom = @min(self.scroll_region_bottom, rows - 1);
        if (bottom <= top) {
            // Degenerate region: clearing the only row is still observable.
            if (bottom == top) self.viewport.items[top].clearAll();
            self.output_buffer_dirty = true;
            return;
        }
        const n = @min(count, bottom - top + 1);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            var row = self.viewport.orderedRemove(top);
            if (top == 0) {
                self.pushToScrollback(&row);
            } else {
                self.recycleRow(row);
            }
            // Restore the viewport size with a blank row at the region bottom.
            self.viewport.insert(self.allocator, bottom, self.takeRow()) catch {};
        }
        self.output_buffer_dirty = true;
    }

    /// Scroll the scroll region down by `count` lines (SD / reverse index at
    /// the top margin). A top-anchored region pulls the newest scrollback line
    /// back in; an inner region just fills with blank rows.
    fn scrollDown(self: *Grid, count: usize) void {
        const rows = self.viewportRows();
        if (rows == 0) return;
        const top = self.scroll_region_top;
        const bottom = @min(self.scroll_region_bottom, rows - 1);
        if (bottom <= top) {
            if (bottom == top) self.viewport.items[top].clearAll();
            self.output_buffer_dirty = true;
            return;
        }
        const n = @min(count, bottom - top + 1);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            if (top == 0 and self.lines_above.items.len > 0 and !self.use_alt_screen) {
                const restored = self.lines_above.pop().?;
                self.viewport.insert(self.allocator, top, restored) catch {};
            } else {
                self.viewport.insert(self.allocator, top, self.takeRow()) catch {};
            }
            // Drop the row pushed out at the bottom of the region.
            const pushed_out = self.viewport.orderedRemove(bottom + 1);
            self.recycleRow(pushed_out);
        }
        self.output_buffer_dirty = true;
    }

    // -----------------------------------------------------------------------
    // Cursor movement
    // -----------------------------------------------------------------------

    /// Move cursor to the given position (0-based).
    pub fn setCursor(self: *Grid, x: usize, y: usize) void {
        self.cursor.x = @min(x, self.cols - 1);
        self.cursor.y = @min(y, self.rows - 1);
    }

    /// Move cursor up `n` lines (stop at top).
    pub fn cursorUp(self: *Grid, n: usize) void {
        if (self.cursor.y >= n) {
            self.cursor.y -= n;
        } else {
            self.cursor.y = 0;
        }
    }

    /// Move cursor down `n` lines (stop at bottom).
    pub fn cursorDown(self: *Grid, n: usize) void {
        self.cursor.y = @min(self.cursor.y + n, self.rows - 1);
    }

    /// Move cursor forward `n` columns. Does NOT skip filler cells — the cursor
    /// is allowed to land on any position per VT100 standard. writeCharacter
    /// handles backing up from filler cells before writing a new character.
    pub fn cursorForward(self: *Grid, n: usize) void {
        self.cursor.x = @min(self.cursor.x + n, self.cols - 1);
    }

    /// Move cursor backward `n` columns. Does NOT skip filler cells — the cursor
    /// is allowed to land on any position per VT100 standard. writeCharacter
    /// handles backing up from filler cells before writing a new character.
    pub fn cursorBackward(self: *Grid, n: usize) void {
        if (self.cursor.x >= n) {
            self.cursor.x -= n;
        } else {
            self.cursor.x = 0;
        }
    }

    /// Move cursor to next tab stop.
    pub fn cursorTab(self: *Grid) void {
        // Find next tab stop. Never index past the bitset: a resize that could
        // not grow it (or a stale grid) would otherwise trip an assertion.
        var x = self.cursor.x + 1;
        const limit = @min(self.cols, self.tab_stops.unmanaged.bit_length);
        while (x < limit) : (x += 1) {
            if (self.tab_stops.isSet(x)) {
                self.cursor.x = x;
                return;
            }
        }
        self.cursor.x = self.cols -| 1;
    }

    /// Move cursor to previous tab stop.
    pub fn cursorBackTab(self: *Grid) void {
        var x: i64 = @intCast(self.cursor.x);
        x -= 1;
        while (x >= 0) : (x -= 1) {
            if (@as(usize, @intCast(x)) < self.tab_stops.unmanaged.bit_length and self.tab_stops.isSet(@intCast(x))) {
                self.cursor.x = @intCast(x);
                return;
            }
        }
        self.cursor.x = 0;
    }

    /// Move cursor to column 0.
    pub fn cursorCarriageReturn(self: *Grid) void {
        self.cursor.x = 0;
    }

    /// Auto-wrap at right margin: move cursor to column 0 of the next line
    /// and mark the target row as non-canonical (created by wrapping, not LF).
    /// Called BEFORE writing the overflowing character.
    pub fn lineWrap(self: *Grid) void {
        self.cursor.x = 0;
        if (self.cursor.y == self.scroll_region_bottom) {
            // At the bottom margin: scroll the region up and continue on the
            // freshly blank last margin line, which is a continuation of this
            // logical line (not started by LF).
            self.scrollUp(1);
            if (self.scroll_region_bottom < self.viewport.items.len) {
                self.viewport.items[self.scroll_region_bottom].is_canonical = false;
            }
        } else if (self.cursor.y + 1 < self.viewportRows()) {
            self.cursor.y += 1;
            self.viewport.items[self.cursor.y].is_canonical = false;
        }
        self.output_buffer_dirty = true;
    }

    /// Create a canonical line at the cursor position (for explicit newline / LF).
    /// Handles scroll regions and scrollback. Does NOT change cursor.x.
    pub fn addCanonicalLine(self: *Grid) void {
        const scroll_region_bottom = self.scroll_region_bottom;

        if (self.cursor.y == scroll_region_bottom) {
            self.scrollUp(1);
            self.output_buffer_dirty = true;
            return;
        }
        if (self.viewport.items.len <= self.cursor.y + 1) {
            const new_row = Row.init(self.allocator);
            self.viewport.append(self.allocator, new_row) catch return;
        }
        if (self.cursor.y == self.rows -| 1) {
            self.output_buffer_dirty = true;
        } else {
            self.cursor.y += 1;
        }
    }

    /// Explicit newline (handles LF, VT, FF).
    pub fn addNewline(self: *Grid) void {
        self.addCanonicalLine();
    }

    /// Line feed — creates a canonical new line. Called for LF/VT/FF (0x0A/0x0B/0x0C).
    pub fn lineFeed(self: *Grid) void {
        self.addNewline();
    }

    /// Move cursor to next line (carriage return + line feed).
    /// Used for CNL CSI and other places requiring CR+LF semantics.
    pub fn cursorNewLine(self: *Grid) void {
        self.cursor.x = 0;
        self.lineFeed();
    }

    /// Reverse line feed: scroll the region down when the cursor sits on the
    /// top margin, otherwise move the cursor up one line (RI).
    pub fn reverseLineFeed(self: *Grid) void {
        if (self.cursor.y == self.scroll_region_top) {
            self.scrollDown(1);
        } else if (self.cursor.y > 0) {
            self.cursor.y -= 1;
        }
    }

    // -----------------------------------------------------------------------
    // Character writing
    // -----------------------------------------------------------------------

    /// Write a character at the current cursor position with current styles.
    /// If the cursor is on a filler cell (right-half of a wide character),
    /// backs up to overwrite the entire wide character.
    /// Unprintable codepoints (surrogates, noncharacters, control chars) are
    /// replaced with U+25A1 WHITE SQUARE (□, width=2) so that the client
    /// terminal never receives garbage that would cause cursor misalignment.
    /// Matching the original implementation add_character: check width, line_wrap if
    /// overflow, then write at cursor, then advance cursor.
    pub fn writeCharacter(self: *Grid, char: u21) void {
        // Replace unprintable characters with the white square placeholder.
        // The replacement (U+25A1 □) is always treated as width 2 so the
        // cursor advances past the "missing glyph" area correctly.
        const actual_char: u21 = if (isUnprintable(char)) 0x25A1 else char;
        const w: u8 = if (isUnprintable(char)) 2 else charWidth(char);
        const orig_x = self.cursor.x;

        // If cursor is on a filler cell (width=0, char=' ' — the right-half of a
        // wide character), back up repeatedly until we reach a real character
        // boundary. Consecutive filler cells can arise from e.g. the sequence
        // 🀄 (w=2 at pos 4, filler at pos 5) followed by a combining mark.
        //
        // We explicitly do NOT back up from combining marks (width=0, char ≠ ' ').
        // A combining mark overlays the previous character and should be
        // overwritten by the next character, never trigger a backup.
        if (w > 0) {
            while (self.cursor.x > 0 and self.cursor.x < self.cols) {
                const cell = self.viewport.items[self.cursor.y].cell(self.cursor.x);
                if (cell.width == 0 and cell.character == ' ') {
                    self.cursor.x -= 1;
                } else {
                    break;
                }
            }
        }

        // If overwriting a wide character with a narrower one, clean up the
        // orphaned filler cell at the right-half position so that subsequent
        // cursor-backward / cursor-forward operations don't skip an extra cell.
        // In IRM nothing is overwritten at the cursor, so the cleanup must not
        // touch the cells that are about to be shifted right.
        if (!self.insert_mode and w <= 1 and w > 0 and self.cursor.x + 1 < self.cols) {
            const wrow = &self.viewport.items[self.cursor.y];
            if (self.cursor.x + 1 < wrow.chars.items.len) {
                var next = wrow.chars.items[self.cursor.x + 1];
                if (next.width == 0) {
                    next.width = 1;
                    next.character = ' ';
                    wrow.chars.items[self.cursor.x + 1] = next;
                }
            }
        }

        if (self.cursor.x >= self.cols or (w == 2 and self.cursor.x >= self.cols - 1)) {
            // DECAWM off: a character that cannot fit at the right margin is
            // dropped (matches zeg's add_character); autowrap is the default.
            if (!self.auto_wrap) return;
            self.lineWrap();
        }

        // IRM (Insert Mode, `CSI 4 h`): open a gap of the character's width at
        // the cursor by shifting the rest of the row right; whatever is pushed
        // past the right margin is dropped. Done after the margin handling so a
        // wrapped character starts an untouched row.
        if (self.insert_mode and w > 0 and self.cursor.x < self.cols) {
            self.insertCharacters(@as(usize, w));
        }

        const row = &self.viewport.items[self.cursor.y];
        const tc = TerminalCharacter{
            .character = actual_char,
            .width = w,
            .styles = self.cursor.styles,
        };
        row.setCell(self.cursor.x, tc);

        // For wide characters, write a filler cell at the right-half position
        if (w == 2) {
            if (self.cursor.x + 1 < self.cols) {
                const filler = TerminalCharacter{
                    .character = ' ',
                    .width = 0,
                    .styles = self.cursor.styles,
                };
                row.setCell(self.cursor.x + 1, filler);
            }
        }

        // Clean up stale width-0 cells that were skipped over during backup.
        // When we backed up from orig_x to cursor.x, any width-0 cells in the
        // range [cursor.x + w, orig_x) are now detached from their original
        // character and must be cleared to prevent cursor movement anomalies.
        if (w > 0 and orig_x > self.cursor.x + w) {
            var ci = self.cursor.x + w;
            while (ci < orig_x and ci < self.cols) : (ci += 1) {
                if (ci < row.chars.items.len and row.chars.items[ci].width == 0) {
                    row.chars.items[ci] = TerminalCharacter.EMPTY;
                }
            }
        }

        self.cursor.x = @min(self.cursor.x + @as(usize, @intCast(w)), self.cols);
    }

    // -----------------------------------------------------------------------
    // Unicode character width tables (zero-width combining + format ranges)
    // -----------------------------------------------------------------------

    /// Sorted range table of zero-width codepoints (combining marks Mn/Me,
    /// format characters Cf, plus emoji modifiers and VS).
    /// These occupy 0 display cells in a terminal.
    const zero_width = [_][2]u21{
            // Combining Diacritical Marks
            .{ 0x0300, 0x036F },
            // Cyrillic combining
            .{ 0x0483, 0x0489 },
            // Hebrew combining
            .{ 0x0591, 0x05BD },
            .{ 0x05BF, 0x05BF },
            .{ 0x05C1, 0x05C2 },
            .{ 0x05C4, 0x05C5 },
            .{ 0x05C7, 0x05C7 },
            // Arabic combining + format
            .{ 0x0600, 0x0605 },
            .{ 0x0610, 0x061A },
            .{ 0x061C, 0x061C },
            .{ 0x064B, 0x065F },
            .{ 0x0670, 0x0670 },
            .{ 0x06D6, 0x06DC },
            .{ 0x06DF, 0x06E4 },
            .{ 0x06E7, 0x06E8 },
            .{ 0x06EA, 0x06ED },
            // Syriac
            .{ 0x070F, 0x070F },
            .{ 0x0711, 0x0711 },
            .{ 0x0730, 0x074A },
            // Thaana
            .{ 0x07A6, 0x07B0 },
            // NKo
            .{ 0x07EB, 0x07F3 },
            .{ 0x07FD, 0x07FD },
            // Samaritan
            .{ 0x0816, 0x0819 },
            .{ 0x081B, 0x0823 },
            .{ 0x0825, 0x0827 },
            .{ 0x0829, 0x082D },
            // Mandaic
            .{ 0x0859, 0x085B },
            // Arabic Extended-A / Devanagari signs
            .{ 0x08D3, 0x0902 },
            // Devanagari combining
            .{ 0x093A, 0x093A },
            .{ 0x093C, 0x093C },
            .{ 0x093E, 0x094F },
            .{ 0x0951, 0x0957 },
            .{ 0x0962, 0x0963 },
            // Bengali
            .{ 0x0981, 0x0983 },
            .{ 0x09BC, 0x09BC },
            .{ 0x09BE, 0x09C4 },
            .{ 0x09C7, 0x09C8 },
            .{ 0x09CB, 0x09CD },
            .{ 0x09D7, 0x09D7 },
            .{ 0x09E2, 0x09E3 },
            .{ 0x09FE, 0x09FE },
            // Gurmukhi
            .{ 0x0A01, 0x0A03 },
            .{ 0x0A3C, 0x0A3C },
            .{ 0x0A3E, 0x0A42 },
            .{ 0x0A47, 0x0A48 },
            .{ 0x0A4B, 0x0A4D },
            .{ 0x0A51, 0x0A51 },
            .{ 0x0A70, 0x0A71 },
            .{ 0x0A75, 0x0A75 },
            // Gujarati
            .{ 0x0A81, 0x0A83 },
            .{ 0x0ABC, 0x0ABC },
            .{ 0x0ABE, 0x0AC5 },
            .{ 0x0AC7, 0x0AC9 },
            .{ 0x0ACB, 0x0ACD },
            .{ 0x0AE2, 0x0AE3 },
            .{ 0x0AFA, 0x0AFF },
            // Oriya
            .{ 0x0B01, 0x0B03 },
            .{ 0x0B3C, 0x0B3C },
            .{ 0x0B3E, 0x0B44 },
            .{ 0x0B47, 0x0B48 },
            .{ 0x0B4B, 0x0B4D },
            .{ 0x0B56, 0x0B57 },
            .{ 0x0B62, 0x0B63 },
            // Tamil
            .{ 0x0B82, 0x0B82 },
            .{ 0x0BBE, 0x0BC2 },
            .{ 0x0BC6, 0x0BC8 },
            .{ 0x0BCA, 0x0BCD },
            .{ 0x0BD7, 0x0BD7 },
            // Telugu
            .{ 0x0C00, 0x0C03 },
            .{ 0x0C3E, 0x0C44 },
            .{ 0x0C46, 0x0C48 },
            .{ 0x0C4A, 0x0C4D },
            .{ 0x0C55, 0x0C56 },
            .{ 0x0C62, 0x0C63 },
            // Kannada
            .{ 0x0C81, 0x0C83 },
            .{ 0x0CBC, 0x0CBC },
            .{ 0x0CBE, 0x0CC4 },
            .{ 0x0CC6, 0x0CC8 },
            .{ 0x0CCA, 0x0CCD },
            .{ 0x0CD5, 0x0CD6 },
            .{ 0x0CE2, 0x0CE3 },
            // Malayalam
            .{ 0x0D00, 0x0D03 },
            .{ 0x0D3B, 0x0D3C },
            .{ 0x0D3E, 0x0D44 },
            .{ 0x0D46, 0x0D48 },
            .{ 0x0D4A, 0x0D4D },
            .{ 0x0D57, 0x0D57 },
            .{ 0x0D62, 0x0D63 },
            // Sinhala
            .{ 0x0D82, 0x0D83 },
            .{ 0x0DCA, 0x0DCA },
            .{ 0x0DCF, 0x0DD4 },
            .{ 0x0DD6, 0x0DD6 },
            .{ 0x0DD8, 0x0DDF },
            .{ 0x0DF2, 0x0DF3 },
            // Thai
            .{ 0x0E31, 0x0E31 },
            .{ 0x0E34, 0x0E3A },
            .{ 0x0E47, 0x0E4E },
            // Lao
            .{ 0x0EB1, 0x0EB1 },
            .{ 0x0EB4, 0x0EB9 },
            .{ 0x0EBB, 0x0EBC },
            .{ 0x0EC8, 0x0ECD },
            // Tibetan combining marks
            .{ 0x0F18, 0x0F19 },
            .{ 0x0F35, 0x0F35 },
            .{ 0x0F37, 0x0F37 },
            .{ 0x0F39, 0x0F39 },
            .{ 0x0F3E, 0x0F3F },
            .{ 0x0F71, 0x0F87 },
            .{ 0x0F8D, 0x0F97 },
            .{ 0x0F99, 0x0FBC },
            .{ 0x0FC6, 0x0FC6 },
            // Myanmar
            .{ 0x102B, 0x103E },
            // Myanmar Extended-A
            .{ 0x1056, 0x1059 },
            .{ 0x105E, 0x1060 },
            .{ 0x1062, 0x1064 },
            .{ 0x1067, 0x106D },
            .{ 0x1071, 0x1074 },
            .{ 0x1082, 0x108D },
            .{ 0x108F, 0x108F },
            .{ 0x109A, 0x109D },
            // Ethiopic
            .{ 0x135D, 0x135F },
            // Tagalog, Hanunoo, Buhid, Tagbanwa
            .{ 0x1712, 0x1714 },
            .{ 0x1732, 0x1734 },
            .{ 0x1752, 0x1753 },
            .{ 0x1772, 0x1773 },
            // Khmer
            .{ 0x17B4, 0x17D3 },
            .{ 0x17DD, 0x17DD },
            // Mongolian (Cf + Mn)
            .{ 0x180B, 0x180E },
            .{ 0x1885, 0x1886 },
            .{ 0x18A9, 0x18A9 },
            // Limbu
            .{ 0x1920, 0x192B },
            .{ 0x1930, 0x193B },
            // Buginese
            .{ 0x1A17, 0x1A1B },
            // Tai Le
            .{ 0x1A55, 0x1A5E },
            .{ 0x1A60, 0x1A7C },
            .{ 0x1A7F, 0x1A7F },
            // Combining Diacritical Marks Extended
            .{ 0x1AB0, 0x1AFF },
            // Balinese
            .{ 0x1B00, 0x1B04 },
            .{ 0x1B34, 0x1B44 },
            .{ 0x1B6B, 0x1B73 },
            // Sundanese
            .{ 0x1B80, 0x1B82 },
            .{ 0x1BA1, 0x1BAD },
            // Batak
            .{ 0x1BE6, 0x1BF3 },
            // Lepcha
            .{ 0x1C24, 0x1C37 },
            // Vedic
            .{ 0x1CD0, 0x1CD2 },
            .{ 0x1CD4, 0x1CE8 },
            .{ 0x1CED, 0x1CED },
            .{ 0x1CF2, 0x1CF4 },
            .{ 0x1CF7, 0x1CF9 },
            // Combining Diacritical Marks Supplement
            .{ 0x1DC0, 0x1DFF },
            // Format characters (zero-width controls)
            .{ 0x200B, 0x200F }, // ZWS, ZWNJ, ZWJ, LRM, RLM
            .{ 0x2028, 0x202E }, // Line/paragraph separator, bidi controls
            .{ 0x2060, 0x2064 }, // WJ, invisible operators
            .{ 0x2066, 0x206F }, // Bidi isolates + deprecated Cf
            // Combining Marks for Symbols
            .{ 0x20D0, 0x20F0 },
            // Coptic combining
            .{ 0x2CEF, 0x2CF1 },
            // Tifinagh
            .{ 0x2D7F, 0x2D7F },
            // Cyrillic Extended-A combining
            .{ 0x2DE0, 0x2DFF },
            // CJK combining strokes (kana dakuten/handakuten)
            .{ 0x302A, 0x302F },
            .{ 0x3099, 0x309A },
            // Cyrillic Extended-B/C combining
            .{ 0xA66F, 0xA672 },
            .{ 0xA674, 0xA67D },
            .{ 0xA69E, 0xA69F },
            // Bamum
            .{ 0xA6F0, 0xA6F1 },
            // Syloti Nagri
            .{ 0xA802, 0xA802 },
            .{ 0xA806, 0xA806 },
            .{ 0xA80B, 0xA80B },
            .{ 0xA823, 0xA827 },
            // Saurashtra
            .{ 0xA880, 0xA881 },
            .{ 0xA8B4, 0xA8C5 },
            // Devanagari Extended
            .{ 0xA8E0, 0xA8F1 },
            .{ 0xA8FF, 0xA8FF },
            // Kayah Li
            .{ 0xA926, 0xA92D },
            // Rejang
            .{ 0xA947, 0xA953 },
            // Javanese
            .{ 0xA980, 0xA983 },
            .{ 0xA9B3, 0xA9C0 },
            // Myanmar Extended-B
            .{ 0xA9E5, 0xA9E5 },
            // Cham
            .{ 0xAA29, 0xAA36 },
            .{ 0xAA43, 0xAA43 },
            .{ 0xAA4C, 0xAA4D },
            // Myanmar Extended-C
            .{ 0xAA7B, 0xAA7D },
            // Tai Viet
            .{ 0xAAB0, 0xAAB0 },
            .{ 0xAAB2, 0xAAB4 },
            .{ 0xAAB7, 0xAAB8 },
            .{ 0xAABE, 0xAABF },
            .{ 0xAAC1, 0xAAC1 },
            // Meetei Mayek
            .{ 0xAAEB, 0xAAEF },
            .{ 0xAAF5, 0xAAF6 },
            // Meetei Mayek Ext
            .{ 0xABE3, 0xABEA },
            .{ 0xABEC, 0xABED },
            // Hebrew point Judeo-Spanish
            .{ 0xFB1E, 0xFB1E },
            // Variation Selectors
            .{ 0xFE00, 0xFE0F },
            // Combining Half Marks
            .{ 0xFE20, 0xFE2F },
            // BOM / ZWNBSP
            .{ 0xFEFF, 0xFEFF },
            // Interlinear annotation
            .{ 0xFFF9, 0xFFFB },
            // SMP musical combining marks (U+1D165 < U+E0020 numerically)
            .{ 0x1D165, 0x1D169 },
            .{ 0x1D16D, 0x1D172 },
            .{ 0x1D17B, 0x1D182 },
            .{ 0x1D185, 0x1D18B },
            .{ 0x1D1AA, 0x1D1AD },
            .{ 0x1D242, 0x1D244 },
            // Emoji skin tone modifiers
            .{ 0x1F3FB, 0x1F3FF },
            // Tags block (deprecated) — numerically > 0x1FFFF, so comes after SMP
            .{ 0xE0020, 0xE007F },
            // Variation Selectors Supplement
            .{ 0xE0100, 0xE01EF },
    };

    // Compile-time validation that the table is sorted (required for binary search).
    comptime {
        for (zero_width, 0..) |interval, i| {
            if (i > 0) {
                const prev = zero_width[i - 1];
                if (interval[0] <= prev[1]) {
                    @compileError(std.fmt.comptimePrint(
                        "zero_width table not sorted at index {d}: " ++
                        "prev ended at 0x{X:0>6}, next starts at 0x{X:0>6}",
                        .{ i, prev[1], interval[0] },
                    ));
                }
            }
        }
    }

    /// Check if `cp` falls in any interval of the sorted `ranges` table.
    /// Binary search — O(log n).
    fn inRanges(cp: u21, ranges: []const [2]u21) bool {
        var lo: usize = 0;
        var hi: usize = ranges.len;
        while (lo < hi) {
            const mid = (lo + hi) >> 1;
            const start = ranges[mid][0];
            const end = ranges[mid][1];
            if (cp < start) {
                hi = mid;
            } else if (cp > end) {
                lo = mid + 1;
            } else {
                return true;
            }
        }
        return false;
    }

    /// Returns true for codepoints that should be replaced with a placeholder.
    /// Surrogates, noncharacters, and control chars that slip past the VTE parser.
    fn isUnprintable(cp: u21) bool {
        // C0 control chars (except NUL, TAB, LF, CR)
        if (cp == 0x00) return true;
        if (cp < 0x20) return cp != 0x09 and cp != 0x0A and cp != 0x0D;
        // DEL + C1 controls
        if (cp == 0x7F) return true;
        if (cp >= 0x80 and cp <= 0x9F) return true;
        // Surrogates (never valid in terminal output)
        if (cp >= 0xD800 and cp <= 0xDFFF) return true;
        // Noncharacters: U+FDD0..U+FDEF
        if (cp >= 0xFDD0 and cp <= 0xFDEF) return true;
        // Noncharacters: U+xxFFFE and U+xxFFFF on every plane
        // (includes U+FFFE, U+FFFF, U+1FFFE, U+1FFFF, ... U+10FFFE, U+10FFFF)
        if ((cp & 0xFFFF) >= 0xFFFE) return true;
        return false;
    }

    /// Determine display width of a Unicode codepoint.
    ///
    /// Width assignment:
    ///  0 — combining marks, format characters, variation selectors
    ///  2 — EAW=W/F, Emoji_Presentation=Yes, SMP/CJK ideographic
    ///  1 — everything else
    fn charWidth(cp: u21) u8 {
        if (cp == 0) return 0;
        // Zero-width (combining marks, format chars, VS)
        if (inRanges(cp, &zero_width)) return 0;

        // -------------------------------------------------------------------
        // EAW = W or F (Unicode East Asian Width)
        // -------------------------------------------------------------------
        // Hangul Jamo
        if (cp >= 0x1100 and cp <= 0x115F) return 2;
        if (cp >= 0x1160 and cp <= 0x11FF) return 2; // medial vowels + final consonants
        if (cp >= 0xA960 and cp <= 0xA97C) return 2;
        if (cp >= 0xAC00 and cp <= 0xD7AF) return 2;
        if (cp >= 0xD7B0 and cp <= 0xD7FF) return 2;

        // CJK blocks
        if (cp >= 0x2E80 and cp <= 0x303E) return 2; // Radicals – CJK Symbols
        if (cp >= 0x3040 and cp <= 0x309F) return 2; // Hiragana
        if (cp >= 0x30A0 and cp <= 0x30FF) return 2; // Katakana
        if (cp >= 0x3105 and cp <= 0x312F) return 2; // Bopomofo
        if (cp >= 0x3131 and cp <= 0x318E) return 2; // Hangul Compatibility Jamo
        if (cp >= 0x3190 and cp <= 0x31EF) return 2; // Kanbun, CJK Strokes
        if (cp >= 0x31F0 and cp <= 0x31FF) return 2; // Katakana Phonetic Extensions
        if (cp >= 0x3200 and cp <= 0x33FF) return 2; // Enclosed CJK, CJK Compatibility
        if (cp >= 0x3400 and cp <= 0x4DBF) return 2; // CJK Extension A
        if (cp >= 0x4E00 and cp <= 0x9FFF) return 2; // CJK Unified Ideographs
        if (cp >= 0xA000 and cp <= 0xA4CF) return 2; // Yi
        if (cp >= 0xF900 and cp <= 0xFAFF) return 2; // CJK Compatibility Ideographs

        // Vertical & CJK Compatibility Forms
        if (cp >= 0xFE10 and cp <= 0xFE19) return 2;
        if (cp >= 0xFE30 and cp <= 0xFE6F) return 2;

        // Fullwidth Forms
        if (cp >= 0xFF01 and cp <= 0xFF60) return 2;
        if (cp >= 0xFFE0 and cp <= 0xFFE6) return 2;

        // -------------------------------------------------------------------
        // Emoji_Presentation=Yes — BMP codepoints that modern terminals
        // uniformly render as 2 cells wide even when EAW=N or A.
        // -------------------------------------------------------------------
        if (cp >= 0x231A and cp <= 0x231B) return 2; // ⌚⌛
        if (cp >= 0x23E9 and cp <= 0x23F3) return 2; // ⏩…⏳
        if (cp >= 0x23F8 and cp <= 0x23FA) return 2; // ⏸⏹⏺
        if (cp >= 0x25FD and cp <= 0x25FE) return 2; // ◽◾
        if (cp >= 0x2614 and cp <= 0x2615) return 2; // ☔☕
        if (cp >= 0x2648 and cp <= 0x2653) return 2; // ♈…♓ (zodiac)
        if (cp == 0x267F) return 2; // ♿
        if (cp == 0x2693) return 2; // ⚓
        if (cp == 0x26A1) return 2; // ⚡
        if (cp >= 0x26AA and cp <= 0x26AB) return 2; // ⚪⚫
        if (cp >= 0x26BD and cp <= 0x26BE) return 2; // ⚽⚾
        if (cp >= 0x26C4 and cp <= 0x26C5) return 2; // ⛄⛅
        if (cp == 0x26CE) return 2; // ⛎
        if (cp == 0x26D4) return 2; // ⛔
        if (cp == 0x26EA) return 2; // ⛪
        if (cp >= 0x26F2 and cp <= 0x26F5) return 2; // ⛲⛳⛴⛵
        if (cp >= 0x26F7 and cp <= 0x26FA) return 2; // ⛷⛸⛹⛺
        if (cp == 0x26FD) return 2; // ⛽
        if (cp >= 0x2705 and cp <= 0x2705) return 2; // ✅
        if (cp >= 0x270A and cp <= 0x270B) return 2; // ✊✋
        if (cp == 0x2728) return 2; // ✨
        if (cp == 0x274C) return 2; // ❌
        if (cp == 0x274E) return 2; // ❎
        if (cp >= 0x2753 and cp <= 0x2755) return 2; // ❓❔❕
        if (cp == 0x2757) return 2; // ❗
        if (cp >= 0x2763 and cp <= 0x2764) return 2; // ❣❤
        if (cp >= 0x2795 and cp <= 0x2797) return 2; // ➕➖➗
        if (cp == 0x27B0) return 2; // ➰
        if (cp == 0x27BF) return 2; // ➿
        if (cp >= 0x2934 and cp <= 0x2935) return 2; // ⤴⤵
        if (cp >= 0x2B1B and cp <= 0x2B1C) return 2; // ⬛⬜
        if (cp == 0x2B50) return 2; // ⭐
        if (cp == 0x2B55) return 2; // ⭕

        // Regional Indicator Symbols (U+1F1E6–U+1F1FF, EAW=Neutral): each is
        // ONE cell wide, and a valid pair forms a 2-cell flag emoji (🇬🇧).
        // The generic "SMP emoji = 2 cells" rules below would give each
        // indicator 2 cells, so a flag occupied 4 cells: terminals rendered a
        // 2-cell glyph followed by a stray blank, and deleting it left filler
        // cells behind (garbled character). Handle RIs before the SMP ranges.
        if (cp >= 0x1F1E6 and cp <= 0x1F1FF) return 1;

        // -------------------------------------------------------------------
        // SMP — width 2 by modern terminal convention
        // -------------------------------------------------------------------
        // Mahjong, Domino, Playing Cards, Enclosed Alphanumeric Supplement,
        // Enclosed Ideographic Supplement, Misc Symbols & Pictographs,
        // Emoticons, Ornamental Dingbats, Transport, Alchemical,
        // Geometric Shapes Extended, Supplemental Arrows-C, Suppl. Symbols & Pictographs
        if (cp >= 0x1D300 and cp <= 0x1D35F) return 2; // Tai Xuan Jing (EAW=W)
        if (cp >= 0x1F000 and cp <= 0x1F9FF) return 2;
        if (cp >= 0x1FA00 and cp <= 0x1FAFF) return 2;
        if (cp >= 0x1FB00 and cp <= 0x1FFFF) return 2;

        // Supplementary / Tertiary Ideographic Plane (CJK Ext B–H+)
        if (cp >= 0x20000 and cp <= 0x2FFFF) return 2;
        if (cp >= 0x30000 and cp <= 0x3FFFF) return 2;

        // Plane 14 — Supplementary PUA (no standardized glyphs, but marked as
        // EAW=W / treated 2-wide by convention). Kept as fallback for
        // completeness.
        if (cp >= 0xF0000 and cp <= 0xFFFFD) return 2;
        if (cp >= 0x100000 and cp <= 0x10FFFD) return 2;

        return 1;
    }

    /// Write a string at the current cursor position.
    /// Decodes UTF-8 multi-byte sequences into codepoints for wide-char support.
    pub fn writeString(self: *Grid, str: []const u8) void {
        var i: usize = 0;
        while (i < str.len) {
            const byte = str[i];
            if (byte < 0x20) {
                // Control characters — skip (handled by processByte for escape sequences)
                i += 1;
                continue;
            }
            if (byte < 0x80) {
                // ASCII printable
                self.writeCharacter(byte);
                i += 1;
                continue;
            }
            if (byte >= 0xC0 and byte < 0xF8) {
                // UTF-8 lead byte — decode sequence
                const seq_len = std.unicode.utf8ByteSequenceLength(byte) catch {
                    i += 1;
                    continue;
                };
                if (i + seq_len > str.len) {
                    i += 1;
                    continue;
                }
                const cp = std.unicode.utf8Decode(str[i .. i + seq_len]) catch {
                    i += 1;
                    continue;
                };
                self.writeCharacter(cp);
                i += seq_len;
                continue;
            }
            // Invalid byte — skip
            i += 1;
        }
    }

    /// Write a character at a specific position (used for direct rendering).
    pub fn writeCharacterAt(self: *Grid, x: usize, y: usize, char: TerminalCharacter) void {
        if (y < self.viewport.items.len and x < self.cols) {
            self.viewport.items[y].setCell(x, char);
        }
    }

    // -----------------------------------------------------------------------
    // Erasing
    // -----------------------------------------------------------------------

    /// Erase from cursor to end of display.
    pub fn eraseDisplayFromCursor(self: *Grid) void {
        // Clear from cursor to end of current row
        self.viewport.items[self.cursor.y].clearFrom(self.cursor.x);
        // Clear all rows below
        var y = self.cursor.y + 1;
        while (y < self.rows) : (y += 1) {
            self.viewport.items[y].clearAll();
        }
    }

    /// Erase from start of display to cursor.
    pub fn eraseDisplayToCursor(self: *Grid) void {
        // Clear rows above cursor
        var y: usize = 0;
        while (y < self.cursor.y) : (y += 1) {
            self.viewport.items[y].clearAll();
        }
        // Clear from start of current row to cursor
        self.viewport.items[self.cursor.y].clearTo(self.cursor.x);
    }

    /// Erase entire display.
    pub fn eraseDisplay(self: *Grid) void {
        for (self.viewport.items) |*row| {
            row.clearAll();
        }
    }

    /// Erase from cursor to end of line.
    pub fn eraseLineFromCursor(self: *Grid) void {
        self.viewport.items[self.cursor.y].clearFrom(self.cursor.x);
    }

    /// Erase from start of line to cursor.
    pub fn eraseLineToCursor(self: *Grid) void {
        self.viewport.items[self.cursor.y].clearTo(self.cursor.x);
    }

    /// Erase entire line.
    pub fn eraseLine(self: *Grid) void {
        self.viewport.items[self.cursor.y].clearAll();
    }

    // -----------------------------------------------------------------------
    // Scroll regions (DECSTBM)
    // -----------------------------------------------------------------------

    /// Set the scrolling region (0-indexed inclusive rows).
    ///
    /// A degenerate region (top >= bottom) resets to the full screen: full-screen
    /// apps (vim, nano, less) rely on inner margins, so a 1-row region would
    /// silently break their scrolling.
    pub fn setScrollRegion(self: *Grid, top: usize, bottom: usize) void {
        const clamped_top = @min(top, self.rows -| 1);
        const clamped_bottom = @min(bottom, self.rows -| 1);
        if (clamped_top >= clamped_bottom) {
            self.scroll_region_top = 0;
            self.scroll_region_bottom = self.rows -| 1;
            return;
        }
        self.scroll_region_top = clamped_top;
        self.scroll_region_bottom = clamped_bottom;
    }

    // -----------------------------------------------------------------------
    // Tab stops
    // -----------------------------------------------------------------------

    /// Set a tab stop at the current cursor position.
    pub fn setTabStop(self: *Grid) void {
        if (self.cursor.x < self.cols and self.cursor.x < self.tab_stops.unmanaged.bit_length) {
            self.tab_stops.set(self.cursor.x);
        }
    }

    /// Clear tab stop at the current cursor position.
    pub fn clearTabStop(self: *Grid) void {
        if (self.cursor.x < self.cols and self.cursor.x < self.tab_stops.unmanaged.bit_length) {
            self.tab_stops.unset(self.cursor.x);
        }
    }

    /// Clear all tab stops.
    pub fn clearAllTabStops(self: *Grid) void {
        self.tab_stops.setAll(false);
    }

    // -----------------------------------------------------------------------
    // Save/restore cursor
    // -----------------------------------------------------------------------

    /// Save cursor to slot (0 = DECSC, 1 = DECSC for alternate screen).
    pub fn saveCursor(self: *Grid, slot: usize) void {
        if (slot < 2) {
            self.saved_cursors[slot] = self.cursor;
        }
    }

    /// Restore cursor from slot.
    pub fn restoreCursor(self: *Grid, slot: usize) void {
        if (slot < 2) {
            self.cursor = self.saved_cursors[slot];
        }
    }

    // -----------------------------------------------------------------------
    // Alternate screen buffer
    // -----------------------------------------------------------------------

    /// Switch to alternate screen buffer.
    pub fn enterAltScreen(self: *Grid) void {
        if (self.use_alt_screen) return;
        self.use_alt_screen = true;

        // The main screen keeps its own cursor while the application owns the
        // alternate one; `exitAltScreen` restores it. Without this the shell
        // prompt after vim/nano/top was written at the top of the screen.
        self.saveCursor(1);

        // Swap viewport with the alt buffer, which starts blank: the previous
        // alt session's content must not leak into this one.
        const tmp = self.viewport;
        self.viewport = self.alt_viewport;
        self.alt_viewport = tmp;
        for (self.viewport.items) |*row| row.clearAll();
        while (self.viewport.items.len > self.rows) {
            const row = self.viewport.pop().?;
            self.recycleRow(row);
        }
        while (self.viewport.items.len < self.rows) {
            self.viewport.append(self.allocator, self.takeRow()) catch break;
        }

        // Stash the main screen's scrollback and start the alt screen with an
        // empty one, so cursor/scroll actions cannot reveal shell history.
        const tmp_above = self.lines_above;
        self.lines_above = self.alt_lines_above;
        self.alt_lines_above = tmp_above;
        self.lines_above.shrinkRetainingCapacity(0);

        // Reset cursor and clear the new viewport
        self.cursor.reset();
        self.cursor_hidden = false;
    }

    /// Return from alternate screen buffer.
    pub fn exitAltScreen(self: *Grid) void {
        if (!self.use_alt_screen) return;
        self.use_alt_screen = false;

        // Swap buffers back
        const tmp = self.viewport;
        self.viewport = self.alt_viewport;
        self.alt_viewport = tmp;

        // Restore the main screen's scrollback.
        const tmp_above = self.lines_above;
        self.lines_above = self.alt_lines_above;
        self.alt_lines_above = tmp_above;

        // Restore the main screen's cursor (saved on entry) before the reflow:
        // a real terminal keeps one cursor per buffer, so leaving a
        // full-screen application must put the shell prompt back on the line it
        // was on, not at the top of the screen. The reflow uses the restored
        // position as its anchor for the size the grid may have now, so clamp
        // it into the stashed main viewport first: the window may have been
        // shrunk while the application owned the alt screen.
        self.restoreCursor(1);
        if (self.viewport.items.len == 0) {
            self.cursor.reset();
        } else {
            // Clamp both axes unconditionally: the window may have shrunk in
            // *any* direction while the application owned the alt screen, so
            // an in-range y says nothing about x.
            self.cursor.y = @min(self.cursor.y, self.viewport.items.len - 1);
            if (self.cols > 0) self.cursor.x = @min(self.cursor.x, self.cols - 1);
        }
        self.cursor_hidden = false;

        // The main buffer kept its old dimensions while the application owned
        // the alt screen; refit (and reflow) it to the current size so resizes
        // done inside e.g. vim do not clip the shell's content.
        self.reflowColumns(self.cols, self.rows);
    }

    // -----------------------------------------------------------------------
    // Title management
    // -----------------------------------------------------------------------

    pub fn setTitle(self: *Grid, title: []const u8) void {
        // Titles coming from the pane's application (OSC 0/2) obey the same
        // 30-character limit as user-set pane titles.
        const capped = utils.data.truncateTitle(title);
        const len = @min(capped.len, self.title.len - 1);
        @memcpy(self.title[0..len], capped[0..len]);
        self.title[len] = 0;
        self.title_len = len;
    }

    pub fn pushTitle(self: *Grid) void {
        self.title_stack.append(self.title) catch {};
        self.title_stack_len.append(self.title_len) catch {};
    }

    pub fn popTitle(self: *Grid) void {
        if (self.title_stack.popOrNull()) |t| {
            self.title = t;
        }
        if (self.title_stack_len.popOrNull()) |l| {
            self.title_len = l;
        }
    }

    pub fn getTitle(self: *Grid) ?[]const u8 {
        if (self.title_len > 0) return self.title[0..self.title_len];
        return null;
    }

    // -----------------------------------------------------------------------
    // Insert/delete lines and characters
    // -----------------------------------------------------------------------

    /// Insert `n` blank lines at the cursor row (IL). Only the scrolling region
    /// is affected and nothing enters the scrollback; rows pushed past the
    /// region bottom are discarded. A cursor outside the region is a no-op.
    pub fn insertLines(self: *Grid, n: usize) void {
        const rows = self.viewportRows();
        if (rows == 0) return;
        const top = self.scroll_region_top;
        const bottom = @min(self.scroll_region_bottom, rows - 1);
        if (self.cursor.y < top or self.cursor.y > bottom) return;
        const count = @min(n, bottom - self.cursor.y + 1);
        var i: usize = 0;
        while (i < count) : (i += 1) {
            // Drop the row pushed past the region bottom, then open a blank row.
            const pushed = self.viewport.orderedRemove(bottom);
            self.recycleRow(pushed);
            self.viewport.insert(self.allocator, self.cursor.y, self.takeRow()) catch {};
        }
        self.output_buffer_dirty = true;
    }

    /// Delete `n` lines from the cursor row (DL), confined to the scrolling
    /// region; blank rows are appended at the region bottom.
    pub fn deleteLines(self: *Grid, n: usize) void {
        const rows = self.viewportRows();
        if (rows == 0) return;
        const top = self.scroll_region_top;
        const bottom = @min(self.scroll_region_bottom, rows - 1);
        if (self.cursor.y < top or self.cursor.y > bottom) return;
        const count = @min(n, bottom - self.cursor.y + 1);
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const removed = self.viewport.orderedRemove(self.cursor.y);
            self.recycleRow(removed);
            self.viewport.insert(self.allocator, bottom, self.takeRow()) catch {};
        }
        self.output_buffer_dirty = true;
    }

    /// Insert `n` blank characters at the cursor position (ICH). Characters
    /// pushed past the right margin are dropped; the row stays unpadded.
    pub fn insertCharacters(self: *Grid, n: usize) void {
        const row = &self.viewport.items[self.cursor.y];
        // If cursor is on a filler cell, back up repeatedly to the wide character
        while (self.cursor.x > 0 and self.cursor.x < self.cols and row.cell(self.cursor.x).width == 0) {
            self.cursor.x -= 1;
        }
        const count = @min(n, self.cols - self.cursor.x);
        if (count == 0) return;
        const x = self.cursor.x;
        row.padTo(x);
        var i: usize = 0;
        while (i < count) : (i += 1) {
            row.chars.insert(self.allocator, x, TerminalCharacter.EMPTY) catch break;
        }
        row.truncateTo(self.cols);
        row.trimTrailingBlanks();
    }

    /// Delete `n` characters at the cursor position (DCH).
    /// If the cursor is on a filler cell, backs up repeatedly to delete the entire wide char.
    pub fn deleteCharacters(self: *Grid, n: usize) void {
        const row = &self.viewport.items[self.cursor.y];
        while (self.cursor.x > 0 and self.cursor.x < self.cols and row.cell(self.cursor.x).width == 0) {
            self.cursor.x -= 1;
        }
        const count = @min(n, self.cols - self.cursor.x);
        if (count == 0) return;
        const x = self.cursor.x;
        const len = row.chars.items.len;
        if (x >= len) return;
        const src = @min(x + count, len);
        const moved = len - src;
        if (moved > 0) {
            std.mem.copyForwards(TerminalCharacter, row.chars.items[x .. x + moved], row.chars.items[src..]);
        }
        row.chars.shrinkRetainingCapacity(x + moved);
        row.trimTrailingBlanks();
    }

    // -----------------------------------------------------------------------
    // ANSI Escape Sequence Processor
    // -----------------------------------------------------------------------

    /// Process a single byte through the VTE state machine.
    pub fn processByte(self: *Grid, byte: u8) void {
        switch (self.parse_state) {
            .ground => self.processGround(byte),
            .escape => self.processEscape(byte),
            .escape_intermediate => self.processEscapeIntermediate(byte),
            .csi_entry => self.processCsiEntry(byte),
            .csi_param => self.processCsiParam(byte),
            .csi_intermediate => self.processCsiIntermediate(byte),
            .csi_ignore => {},
            .osc_string => self.processOscString(byte),
            .osc_escape => self.processOscEscape(byte),
            .dcs_entry => self.processDcs(byte),
            .dcs_param => self.processDcs(byte),
            .dcs_intermediate => self.processDcs(byte),
            .dcs_pass_through => self.processDcs(byte),
            .sos_or_pm_or_apc => self.processDcs(byte), // terminate on ST like DCS
        }
    }

    /// Process a string of bytes (for efficiency).
    pub fn processString(self: *Grid, bytes: []const u8) void {
        for (bytes) |byte| {
            self.processByte(byte);
        }
    }

    // -----------------------------------------------------------------------
    // Ground state processing
    // -----------------------------------------------------------------------

    fn processGround(self: *Grid, byte: u8) void {
        // UTF-8 multi-byte sequence continuation
        if (self.utf8_bytes_left > 0) {
            if (byte & 0xC0 == 0x80) {
                self.utf8_codepoint = (self.utf8_codepoint << 6) | @as(u21, byte & 0x3F);
                self.utf8_bytes_left -= 1;
                if (self.utf8_bytes_left == 0) {
                    self.writeCharacter(self.utf8_codepoint);
                }
            } else {
                // Invalid continuation byte — abort sequence
                self.utf8_bytes_left = 0;
                self.utf8_codepoint = 0;
            }
            return;
        }

        // Start of UTF-8 multi-byte sequence
        if (byte >= 0xC0 and byte < 0xF8) {
            if (byte < 0xE0) {
                // 2-byte sequence
                self.utf8_codepoint = @as(u21, byte & 0x1F);
                self.utf8_bytes_left = 1;
            } else if (byte < 0xF0) {
                // 3-byte sequence
                self.utf8_codepoint = @as(u21, byte & 0x0F);
                self.utf8_bytes_left = 2;
            } else {
                // 4-byte sequence
                self.utf8_codepoint = @as(u21, byte & 0x07);
                self.utf8_bytes_left = 3;
            }
            return;
        }

        // Stray continuation byte or invalid byte >= 0x80 — ignore
        if (byte >= 0x80) {
            return;
        }

        switch (byte) {
            0x00...0x07, 0x0E...0x1A, 0x1C...0x1F => {
                // Execute C0 control codes
                self.executeC0(byte);
            },
            0x08 => { self.cursorBackward(1); },
            0x09 => { self.cursorTab(); },
            0x0A => { self.lineFeed(); },
            0x0B, 0x0C => { self.lineFeed(); },
            0x0D => { self.cursorCarriageReturn(); },
            0x1B => {
                self.parse_state = .escape;
            },
            0x20...0x7E => {
                // Printable ASCII
                self.writeCharacter(byte);
            },
            0x7F => {}, // DEL - ignore
            else => {
                // Ignore remaining control chars (all bytes >= 0x80 handled
                // by UTF-8 decoding above)
            },
        }
    }

    fn executeC0(_: *Grid, byte: u8) void {
        _ = byte;
        // Most C0 codes are handled elsewhere
        // BEL (0x07), BS (0x08), HT (0x09), LF (0x0A), CR (0x0D) handled above
        // Remaining are ignored in ground state
    }

    // -----------------------------------------------------------------------
    // Escape state processing
    // -----------------------------------------------------------------------

    fn processEscape(self: *Grid, byte: u8) void {
        switch (byte) {
            '[' => {
                // CSI
                self.parse_state = .csi_entry;
                self.private_marker = 0;
                self.csi_params.reset();
                self.csi_intermediate_count = 0;
            },
            ']' => {
                // OSC
                self.parse_state = .osc_string;
                self.osc_buffer_len = 0;
            },
            'P' => {
                // DCS
                self.parse_state = .dcs_entry;
                self.osc_buffer_len = 0;
            },
            '^', '_' => {
                // PM, SOS/APC
                self.parse_state = .sos_or_pm_or_apc;
            },
            '7' => {
                // DECSC - Save cursor
                self.saveCursor(0);
                self.parse_state = .ground;
            },
            '8' => {
                // DECRC - Restore cursor
                self.restoreCursor(0);
                self.parse_state = .ground;
            },
            'D' => {
                // IND - Index (same as line feed)
                self.lineFeed();
                self.parse_state = .ground;
            },
            'E' => {
                // NEL - Next line (CR+LF)
                self.cursorCarriageReturn();
                self.lineFeed();
                self.parse_state = .ground;
            },
            'H' => {
                // HTS - Set tab stop
                self.setTabStop();
                self.parse_state = .ground;
            },
            'M' => {
                // RI - Reverse index
                self.reverseLineFeed();
                self.parse_state = .ground;
            },
            'Z' => {
                // DECID - Identify terminal
                self.parse_state = .ground;
            },
            'c' => {
                // RIS - Reset to initial state
                self.reset();
                self.parse_state = .ground;
            },
            '>' => {
                // Set numeric keypad mode
                self.app_keypad = false;
                self.parse_state = .ground;
            },
            '=' => {
                // Set application keypad mode
                self.app_keypad = true;
                self.parse_state = .ground;
            },
            '(', ')', '*', '+' => {
                // Designate character set (simplified)
                self.parse_state = .escape_intermediate;
                self.csi_intermediate_chars[0] = byte;
                self.csi_intermediate_count = 1;
            },
            '#' => {
                self.parse_state = .escape_intermediate;
                self.csi_intermediate_chars[0] = byte;
                self.csi_intermediate_count = 1;
            },
            else => {
                self.parse_state = .ground;
            },
        }
    }

    fn processEscapeIntermediate(self: *Grid, byte: u8) void {
        _ = byte;
        self.parse_state = .ground;
    }

    // -----------------------------------------------------------------------
    // CSI processing
    // -----------------------------------------------------------------------

    fn processCsiEntry(self: *Grid, byte: u8) void {
        if (byte >= 0x30 and byte <= 0x39) {
            // Digit - start of parameter
            self.csi_params.reset();
            self.csi_params.extendParam(byte);
            self.parse_state = .csi_param;
        } else if (byte == '?' or byte == '>' or byte == '!' or byte == '<') {
            // Private marker
            self.private_marker = byte;
            self.parse_state = .csi_param;
        } else if (byte >= 0x20 and byte <= 0x2F) {
            // Intermediate bytes
            self.csi_intermediate_chars[0] = byte;
            self.csi_intermediate_count = 1;
            self.parse_state = .csi_intermediate;
        } else if (byte >= 0x40 and byte <= 0x7E) {
            // Final byte (no params)
            self.dispatchCsi(byte);
            self.parse_state = .ground;
        } else {
            // Invalid - go to ignore
            self.parse_state = .csi_ignore;
        }
    }

    fn processCsiParam(self: *Grid, byte: u8) void {
        if (byte >= 0x30 and byte <= 0x39) {
            self.csi_params.extendParam(byte);
        } else if (byte == ';') {
            self.csi_params.pushParam();
        } else if (byte == ':') {
            // Sub-parameter separator (ignore for now)
        } else if (byte >= 0x20 and byte <= 0x2F) {
            // Intermediate byte
            self.csi_intermediate_chars[0] = byte;
            self.csi_intermediate_count = 1;
            self.parse_state = .csi_intermediate;
        } else if (byte >= 0x40 and byte <= 0x7E) {
            // Final byte
            self.dispatchCsi(byte);
            self.parse_state = .ground;
        } else {
            // Invalid
            self.parse_state = .csi_ignore;
        }
    }

    fn processCsiIntermediate(self: *Grid, byte: u8) void {
        if (byte >= 0x20 and byte <= 0x2F) {
            if (self.csi_intermediate_count < 4) {
                self.csi_intermediate_chars[self.csi_intermediate_count] = byte;
                self.csi_intermediate_count += 1;
            }
        } else if (byte >= 0x40 and byte <= 0x7E) {
            self.dispatchCsi(byte);
            self.parse_state = .ground;
        } else {
            self.parse_state = .ground;
        }
    }

    // -----------------------------------------------------------------------
    // CSI dispatch
    // -----------------------------------------------------------------------

    fn dispatchCsi(self: *Grid, final_byte: u8) void {
        const p0 = self.csi_params.get(0, 0);
        const p1 = self.csi_params.get(1, 0);

        if (self.private_marker == '?') {
            self.dispatchPrivateCsi(final_byte, p0);
            return;
        }
        if (self.private_marker == '>') {
            // Secondary device attributes (`CSI > c`) are the only '>'
            // sequence apps commonly wait for. Other kitty-keyboard /
            // modifyOtherKeys sequences are not emulated.
            if (final_byte == 'c') self.queueResponse("\x1b[>0;95;0c");
            return;
        }
        if (self.private_marker != 0) {
            // '=' / '!' / '<' sequences are not emulated. Ignore them here
            // instead of mis-dispatching to a plain CSI final byte — e.g.
            // `CSI > 7 u` was wrongly treated as DECRC (restore cursor).
            return;
        }

        switch (final_byte) {
            '@' => self.insertCharacters(@intCast(@max(p0, 1))),
            'A' => self.cursorUp(@intCast(@max(p0, 1))),
            'B' => self.cursorDown(@intCast(@max(p0, 1))),
            'C' => self.cursorForward(@intCast(@max(p0, 1))),
            'D' => self.cursorBackward(@intCast(@max(p0, 1))),
            'E' => {
                // Cursor next line
                self.cursorDown(@intCast(@max(p0, 1)));
                self.cursor.x = 0;
            },
            'F' => {
                // Cursor previous line
                self.cursorUp(@intCast(@max(p0, 1)));
                self.cursor.x = 0;
            },
            'G' => {
                // Cursor horizontal absolute
                self.cursor.x = @min(@as(usize, @intCast(@max(p0, 1))) - 1, self.cols - 1);
            },
            'H', 'f' => {
                // Cursor position
                const row = @max(p0, 1) - 1;
                const col = @max(p1, 1) - 1;
                self.cursor.y = @min(@as(usize, @intCast(row)), self.rows - 1);
                self.cursor.x = @min(@as(usize, @intCast(col)), self.cols - 1);
            },
            // Compare the raw parameter instead of narrowing it to u8: any
            // program can emit `CSI 300 J`, and `@intCast` on an out-of-range
            // value is Illegal Behavior (UB in ReleaseSmall).
            'J' => {
                if (p0 == 0) self.eraseDisplayFromCursor();
                if (p0 == 1) self.eraseDisplayToCursor();
                if (p0 == 2) self.eraseDisplay();
            },
            'K' => {
                if (p0 == 0) self.eraseLineFromCursor();
                if (p0 == 1) self.eraseLineToCursor();
                if (p0 == 2) self.eraseLine();
            },
            'L' => self.insertLines(@intCast(@max(p0, 1))),
            'M' => self.deleteLines(@intCast(@max(p0, 1))),
            'P' => self.deleteCharacters(@intCast(@max(p0, 1))),
            'S' => self.scrollUp(@intCast(@max(p0, 1))),
            'T' => self.scrollDown(@intCast(@max(p0, 1))),
            'X' => {
                // Erase characters (ECH): blank in place, keep the row unpadded.
                const row = &self.viewport.items[self.cursor.y];
                const n = @min(@as(usize, @intCast(@max(p0, 1))), self.cols - self.cursor.x);
                var i: usize = 0;
                while (i < n) : (i += 1) {
                    const xi = self.cursor.x + i;
                    if (xi < row.chars.items.len) {
                        if (row.chars.items[xi].width == 0 and xi > 0) {
                            row.chars.items[xi - 1] = TerminalCharacter.EMPTY;
                        }
                        row.chars.items[xi] = TerminalCharacter.EMPTY;
                    }
                }
                row.trimTrailingBlanks();
            },
            'Z' => self.cursorBackTab(),
            '`' => {
                // Character position absolute
                self.cursor.x = @min(@as(usize, @intCast(@max(p0, 1))) - 1, self.cols - 1);
            },
            'a' => {
                // Character position relative
                self.cursorForward(@intCast(@max(p0, 1)));
            },
            'b' => {
                // Repeat character
                // Simplified: ignore repeat
            },
            'c' => {
                // Primary device attributes: VT100 with advanced video
                // options. Apps (vi/nvim) use this to pick terminal features.
                self.queueResponse("\x1b[?1;2c");
            },
            'd' => {
                // Line position absolute
                const row = @max(p0, 1) - 1;
                self.cursor.y = @min(@as(usize, @intCast(row)), self.rows - 1);
            },
            'e' => {
                // Line position relative
                self.cursorDown(@intCast(@max(p0, 1)));
            },
            'm' => {
                // SGR - Select Graphic Rendition
                self.processSgr();
            },
            'n' => {
                // Device status report.
                if (p0 == 5) {
                    self.queueResponse("\x1b[0n");
                } else if (p0 == 6) {
                    var buf: [32]u8 = undefined;
                    const report = std.fmt.bufPrint(&buf, "\x1b[{d};{d}R", .{ self.cursor.y + 1, self.cursor.x + 1 }) catch return;
                    self.queueResponse(report);
                }
            },
            'h' => {
                // ANSI SM (set mode): only IRM is emulated; LNM/SRM/KAM and
                // friends stay ignored.
                self.setAnsiModes(true);
            },
            'l' => {
                // ANSI RM (reset mode).
                self.setAnsiModes(false);
            },
            'r' => {
                // DECSTBM — set the scrolling region. Both parameters are
                // 1-based and default to the screen edges when omitted/zero.
                // A missing bottom must NOT be widened to `rows` when it is
                // present: `CSI 1;23r` in a 24-row pane means rows 1..23, and
                // vim/nano scroll by feeding LF at row 23. Treating it as
                // 1..24 left the text area unscrolled (stale first screen).
                const top: usize = if (p0 <= 0) 0 else @min(@as(usize, @intCast(p0)) - 1, self.rows - 1);
                const bottom: usize = if (p1 <= 0) self.rows - 1 else @min(@as(usize, @intCast(p1)) - 1, self.rows - 1);
                if (top < bottom) {
                    self.setScrollRegion(top, bottom);
                    // DECSTBM homes the cursor (origin mode is not emulated,
                    // so home is always the top-left corner).
                    self.cursor.x = 0;
                    self.cursor.y = 0;
                }
            },
            's' => {
                // Save cursor (DECSC alternative)
                self.saveCursor(0);
            },
            'u' => {
                // Restore cursor (DECRC alternative)
                self.restoreCursor(0);
            },
            't' => {
                // Window manipulation - simplified
            },
            else => {},
        }
    }

    /// Apply a `CSI <n>[;<m>... h/l` ANSI mode list. Only IRM (4) has an
    /// effect; every other mode is skipped so unsupported modes never reset
    /// state that is not emulated (mirrors the previous no-op behaviour).
    fn setAnsiModes(self: *Grid, enable: bool) void {
        var i: usize = 0;
        while (i < self.csi_params.param_count) : (i += 1) {
            if (self.csi_params.params[i] == 4) self.insert_mode = enable;
        }
    }

    fn dispatchPrivateCsi(self: *Grid, final_byte: u8, p0: i32) void {
        switch (final_byte) {
            'h' => {
                // DECSET - set private mode
                switch (p0) {
                    1 => self.app_cursor_keys = true,  // DECCKM
                    3 => {}, // DECCOLM - 80/132 column mode
                    5 => {}, // DECSCNM - reverse video
                    6 => {}, // DECOM - origin mode
                    7 => self.auto_wrap = true, // DECAWM - auto-wrap
                    12 => {}, // Start blinking cursor
                    25 => self.cursor_hidden = false, // DECTCEM - show cursor
                    2026 => self.sync_output = true, // Synchronized output
                    47, 1047, 1049 => {
                        // Alternate screen buffer
                        self.enterAltScreen();
                    },
                    1000, 1001 => {
                        self.mouse_reporting = true;
                        self.mouse_tracking = .normal;
                    },
                    1002 => {
                        self.mouse_reporting = true;
                        self.mouse_tracking = .button_event;
                    },
                    1003 => {
                        self.mouse_reporting = true;
                        self.mouse_tracking = .any_event;
                    },
                    1004 => {}, // Focus in/out events
                    1005 => self.mouse_mode = .utf8, // UTF-8 mouse mode
                    1006 => self.mouse_mode = .sgr, // SGR mouse mode
                    2004 => {
                        // Bracketed paste mode
                        self.bracketed_paste_mode = true;
                    },
                    else => {},
                }
            },
            'l' => {
                // DECRST - reset private mode
                switch (p0) {
                    1 => self.app_cursor_keys = false,
                    7 => self.auto_wrap = false, // DECAWM - disable auto-wrap
                    12 => {}, // Stop blinking cursor
                    25 => self.cursor_hidden = true, // DECTCEM - hide cursor
                    2026 => self.sync_output = false, // Synchronized output
                    47, 1047, 1049 => {
                        // Exit alternate screen
                        self.exitAltScreen();
                    },
                    1000, 1001, 1002, 1003 => {
                        self.mouse_reporting = false;
                        self.mouse_tracking = .off;
                    },
                    1005, 1006 => self.mouse_mode = .no_encoding,
                    2004 => {
                        self.bracketed_paste_mode = false;
                    },
                    else => {},
                }
            },
            'n' => {
                // Device status report (`CSI ? 5 n` / `CSI ? 6 n`).
                if (p0 == 5) {
                    self.queueResponse("\x1b[?0n");
                } else if (p0 == 6) {
                    var buf: [32]u8 = undefined;
                    const report = std.fmt.bufPrint(&buf, "\x1b[?{d};{d}R", .{ self.cursor.y + 1, self.cursor.x + 1 }) catch return;
                    self.queueResponse(report);
                }
            },
            else => {},
        }
    }

    // -----------------------------------------------------------------------
    // SGR processing
    // -----------------------------------------------------------------------

    fn processSgr(self: *Grid) void {
        if (self.csi_params.param_count == 1 and self.csi_params.params[0] == 0) {
            // Reset all attributes
            self.cursor.styles.reset();
            return;
        }

        var i: usize = 0;
        while (i < self.csi_params.param_count) : (i += 1) {
            const p = self.csi_params.params[i];
            switch (p) {
                0 => self.cursor.styles.reset(),
                1 => self.cursor.styles.bold = AnsiCode{ .on = {} },
                2 => self.cursor.styles.dim = AnsiCode{ .on = {} },
                3 => self.cursor.styles.italic = AnsiCode{ .on = {} },
                4 => self.cursor.styles.underline = AnsiCode{ .on = {} },
                5 => self.cursor.styles.slow_blink = AnsiCode{ .on = {} },
                6 => self.cursor.styles.fast_blink = AnsiCode{ .on = {} },
                7 => self.cursor.styles.reverse = AnsiCode{ .on = {} },
                8 => self.cursor.styles.hidden = AnsiCode{ .on = {} },
                9 => self.cursor.styles.strike = AnsiCode{ .on = {} },
                21, 22 => {
                    self.cursor.styles.bold = AnsiCode{ .reset = {} };
                    self.cursor.styles.dim = AnsiCode{ .reset = {} };
                },
                23 => self.cursor.styles.italic = AnsiCode{ .reset = {} },
                24 => self.cursor.styles.underline = AnsiCode{ .reset = {} },
                25 => self.cursor.styles.slow_blink = AnsiCode{ .reset = {} },
                26 => self.cursor.styles.fast_blink = AnsiCode{ .reset = {} },
                27 => self.cursor.styles.reverse = AnsiCode{ .reset = {} },
                28 => self.cursor.styles.hidden = AnsiCode{ .reset = {} },
                29 => self.cursor.styles.strike = AnsiCode{ .reset = {} },
                30...37 => {
                    // Standard foreground colors (0-7)
                    const named = @as(NamedColor, @enumFromInt(@as(u8, @intCast(p - 30))));
                    self.cursor.styles.foreground = AnsiCode{ .named_color = named };
                },
                38 => {
                    // Extended foreground color: 38;5;index or 38;2;r;g;b
                    i = self.parseExtendedColor(i, false);
                },
                39 => self.cursor.styles.foreground = AnsiCode{ .reset = {} },
                40...47 => {
                    // Standard background colors (0-7)
                    const named = @as(NamedColor, @enumFromInt(@as(u8, @intCast(p - 40))));
                    self.cursor.styles.background = AnsiCode{ .named_color = named };
                },
                48 => {
                    // Extended background color
                    i = self.parseExtendedColor(i, true);
                },
                49 => self.cursor.styles.background = AnsiCode{ .reset = {} },
                90...97 => {
                    // Bright foreground colors (8-15)
                    const named = @as(NamedColor, @enumFromInt(@as(u8, @intCast(p - 90 + 8))));
                    self.cursor.styles.foreground = AnsiCode{ .named_color = named };
                },
                100...107 => {
                    // Bright background colors (8-15)
                    const named = @as(NamedColor, @enumFromInt(@as(u8, @intCast(p - 100 + 8))));
                    self.cursor.styles.background = AnsiCode{ .named_color = named };
                },
                else => {},
            }
        }
    }

    /// Clamp an SGR color component into a byte. Sequences like
    /// `\x1b[38;2;300;0;0m` are simply invalid, but they reach us from pane
    /// output: `@intCast` would be Illegal Behavior (UB in ReleaseSmall).
    fn colorByte(v: i32) u8 {
        return @intCast(std.math.clamp(v, 0, 255));
    }

    /// Parse extended color (38 or 48): 5;index or 2;r;g;b
    fn parseExtendedColor(self: *Grid, idx: usize, is_bg: bool) usize {
        var i = idx;
        if (i + 1 >= self.csi_params.param_count) return i;

        const sub = self.csi_params.params[i + 1];
        if (sub == 5 and i + 2 < self.csi_params.param_count) {
            // 256-color
            const color_idx = colorByte(self.csi_params.params[i + 2]);
            if (is_bg) {
                self.cursor.styles.background = AnsiCode{ .color_index = color_idx };
            } else {
                self.cursor.styles.foreground = AnsiCode{ .color_index = color_idx };
            }
            i += 2;
        } else if (sub == 2 and i + 4 < self.csi_params.param_count) {
            // RGB color
            const r = colorByte(self.csi_params.params[i + 2]);
            const g = colorByte(self.csi_params.params[i + 3]);
            const b = colorByte(self.csi_params.params[i + 4]);
            if (is_bg) {
                self.cursor.styles.background = AnsiCode{ .rgb_code = .{ r, g, b } };
            } else {
                self.cursor.styles.foreground = AnsiCode{ .rgb_code = .{ r, g, b } };
            }
            i += 4;
        }
        return i;
    }

    // -----------------------------------------------------------------------
    // OSC string processing
    // -----------------------------------------------------------------------

    fn processOscString(self: *Grid, byte: u8) void {
        switch (byte) {
            0x07 => {
                // BEL terminates OSC (xterm compat)
                self.executeOsc();
                self.parse_state = .ground;
            },
            0x1B => {
                // ESC might start the 2-byte string terminator.
                self.parse_state = .osc_escape;
            },
            0x9C => {
                // ST (8-bit) terminates OSC
                self.executeOsc();
                self.parse_state = .ground;
            },
            else => {
                if (byte >= 0x20 and self.osc_buffer_len < self.osc_buffer.len) {
                    self.osc_buffer[self.osc_buffer_len] = byte;
                    self.osc_buffer_len += 1;
                }
            },
        }
    }

    /// Queue bytes that must be sent back to the pane's application as the
    /// terminal's reply (device attributes, cursor position reports, ...).
    fn queueResponse(self: *Grid, bytes: []const u8) void {
        self.pending_responses.appendSlice(self.allocator, bytes) catch {};
    }

    /// Take the accumulated query replies. The caller owns the returned slice
    /// and frees it with the grid's allocator (or hands it to the PTY writer
    /// with `free_after_use`).
    pub fn takeResponses(self: *Grid) ?[]u8 {
        if (self.pending_responses.items.len == 0) return null;
        return self.pending_responses.toOwnedSlice(self.allocator) catch null;
    }

    fn processOscEscape(self: *Grid, byte: u8) void {
        if (byte == '\\') {
            // ESC \ (ST): finish the OSC payload.
            self.executeOsc();
            self.parse_state = .ground;
        } else {
            // Not a terminator: process the ESC as the start of a new
            // sequence so one malformed OSC cannot swallow the stream.
            self.parse_state = .escape;
            self.processEscape(byte);
        }
    }

    fn executeOsc(self: *Grid) void {
        const buf = self.osc_buffer[0..self.osc_buffer_len];
        // OSC format: <number>;<parameters>
        var semicolon_pos: ?usize = null;
        for (buf, 0..) |c, i| {
            if (c == ';') {
                semicolon_pos = i;
                break;
            }
        }

        const osc_number = if (semicolon_pos) |pos|
            std.fmt.parseInt(u32, buf[0..pos], 10) catch return
        else
            std.fmt.parseInt(u32, buf, 10) catch return;

        const params = if (semicolon_pos) |pos|
            if (pos + 1 < buf.len) buf[pos + 1 ..] else ""
        else
            "";

        switch (osc_number) {
            0, 2 => {
                // Set window title / icon name
                self.setTitle(params);
            },
            1 => {}, // Set icon name
            8 => {
                // Hyperlink: OSC 8 ; params ; URI
                var href_end: ?usize = null;
                for (params, 0..) |c, i| {
                    if (c == ';') {
                        href_end = i;
                        break;
                    }
                }
                const uri = if (href_end) |pos|
                    if (pos + 1 < params.len) params[pos + 1 ..] else ""
                else
                    "";
                if (uri.len == 0) {
                    // End hyperlink
                    self.cursor.styles.link_anchor = .{ .end = {} };
                } else {
                    // Start hyperlink — store a copy of the URI
                    if (self.current_hyperlink.len > 0) self.allocator.free(self.current_hyperlink);
                    self.current_hyperlink = self.allocator.dupe(u8, uri) catch "";
                    self.cursor.styles.link_anchor = .{ .start = self.current_hyperlink };
                }
            },
            10, 11, 12 => {
                // Colour query (`OSC 11;? ST`): answer with a neutral
                // xterm-style RGB value so apps waiting for it can continue.
                if (params.len > 0 and params[0] == '?') {
                    const reply = switch (osc_number) {
                        10 => "\x1b]10;rgb:ffff/ffff/ffff\x1b\\",
                        12 => "\x1b]12;rgb:ffff/ffff/ffff\x1b\\",
                        else => "\x1b]11;rgb:0000/0000/0000\x1b\\",
                    };
                    self.queueResponse(reply);
                }
            },
            7 => self.handleOsc7(params), // Report working directory
            52 => {
                // Clipboard: OSC 52 ; <selection> ; <base64-data> | ?
                const sel_end = std.mem.indexOfScalar(u8, params, ';') orelse return;
                const data = params[sel_end + 1 ..];
                if (data.len == 0 or std.mem.eql(u8, data, "?")) return;
                const decoder = std.base64.standard.Decoder;
                const size = decoder.calcSizeForSlice(data) catch return;
                const clip = self.allocator.alloc(u8, size) catch return;
                decoder.decode(clip, data) catch {
                    self.allocator.free(clip);
                    return;
                };
                if (self.pending_clipboard_update) |old| self.allocator.free(old);
                self.pending_clipboard_update = clip;
            },
            5522 => {
                // Internal zeg extension from the file tree: base64 of an
                // absolute regular-file path. Invalid payloads are ignored.
                const prefix = "zeg-download;";
                if (!std.mem.startsWith(u8, params, prefix)) return;
                const data = params[prefix.len..];
                if (data.len == 0) return;
                const decoder = std.base64.standard.Decoder;
                const size = decoder.calcSizeForSlice(data) catch return;
                const path = self.allocator.alloc(u8, size) catch return;
                decoder.decode(path, data) catch {
                    self.allocator.free(path);
                    return;
                };
                if (path.len == 0 or path[0] != '/' or std.mem.indexOfScalar(u8, path, 0) != null) {
                    self.allocator.free(path);
                    return;
                }
                if (self.pending_download_request) |old| self.allocator.free(old);
                self.pending_download_request = path;
            },
            104, 105, 106, 110, 111, 112 => {}, // Color reset
            else => {},
        }
    }

    // -----------------------------------------------------------------------
    // DCS processing (simplified)
    // -----------------------------------------------------------------------

    fn processDcs(self: *Grid, byte: u8) void {
        // DCS payloads (XTGETTCAP, DECRQSS, ...) are not emulated, but the
        // sequence must terminate or the parser swallows every following byte
        // forever. In particular plain `vi` starts with `ESC P zz ESC \`; a
        // black-holed DCS leaves the whole UI blank and unresponsive.
        switch (byte) {
            0x1b => self.parse_state = .escape, // ESC likely starts ST (`ESC \`)
            0x9C => self.parse_state = .ground, // 8-bit ST
            else => {},
        }
    }

    // -----------------------------------------------------------------------
    // Reset
    // -----------------------------------------------------------------------

    /// Full terminal reset (RIS).
    pub fn reset(self: *Grid) void {
        self.pending_responses.clearRetainingCapacity();
        // Leave the alternate screen first so the main screen's scrollback is
        // swapped back into `lines_above` before we clear it.
        if (self.use_alt_screen) {
            self.exitAltScreen();
        }
        self.cursor.reset();
        self.csi_params.reset();
        self.parse_state = .ground;
        self.utf8_codepoint = 0;
        self.utf8_bytes_left = 0;
        for (self.viewport.items) |*row| {
            row.clearAll();
        }
        for (self.lines_above.items) |*row| row.deinit();
        self.lines_above.shrinkRetainingCapacity(0);
        for (self.alt_lines_above.items) |*row| row.deinit();
        self.alt_lines_above.shrinkRetainingCapacity(0);
        self.lines_below.shrinkRetainingCapacity(0);
        self.bracketed_paste_mode = false;
        self.mouse_reporting = false;
        self.mouse_tracking = .off;
        self.mouse_mode = .no_encoding;
        self.app_cursor_keys = false;
        self.app_keypad = false;
        self.cursor_hidden = false;
        self.auto_wrap = true;
        self.insert_mode = false;
        self.sync_output = false;
        // Reset scroll region to full viewport
        self.scroll_region_top = 0;
        self.scroll_region_bottom = self.rows - 1;
        // Free hyperlink
        if (self.current_hyperlink.len > 0) {
            self.allocator.free(self.current_hyperlink);
            self.current_hyperlink = "";
        }
        // A soft reset drops any clipboard text not yet forwarded.
        if (self.pending_clipboard_update) |p| {
            self.allocator.free(p);
            self.pending_clipboard_update = null;
        }
    }

    // -----------------------------------------------------------------------
    // Convenience: get full row as string
    // -----------------------------------------------------------------------

    /// Get a viewport row as a string (for rendering/display).
    pub fn rowText(_: *const Grid, _: usize) ?[]const u8 {
        return null;
    }

    /// Get a full text representation of the viewport (for dump_screen etc).
    /// Canonical rows get a leading \n (except the first); non-canonical (wrapped)
    /// rows are concatenated directly, matching the original dump_screen! macro.
    pub fn getViewportText(self: *Grid, allocator: std.mem.Allocator) ![]u8 {
        var result: std.ArrayList(u8) = .empty;
        errdefer result.deinit(allocator);
        var is_first: bool = true;
        for (self.viewport.items) |*row| {
            if (row.is_canonical and !is_first) {
                try result.append(allocator, '\n');
            }
            // Append row content, skipping trailing spaces (matching original)
            // Find last non-space character
            var last_non_space: i64 = -1;
            for (row.chars.items, 0..) |*tc, i| {
                if (tc.character != ' ') last_non_space = @intCast(i);
            }
            const end: usize = if (last_non_space >= 0) @intCast(last_non_space + 1) else 0;
            for (row.chars.items[0..end]) |*tc| {
                if (tc.character == ' ') {
                    try result.append(allocator, ' ');
                } else {
                    var buf: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(tc.character, &buf) catch 0;
                    try result.appendSlice(allocator, buf[0..len]);
                }
            }
            is_first = false;
        }
        return result.toOwnedSlice(allocator);
    }

    /// Render a row as plain text: trailing blanks are trimmed.
    /// Used by `zeg subscribe` / `dump-screen` (non-ANSI).
    pub fn rowPlainText(_: *const Grid, allocator: std.mem.Allocator, row: *const Row) ![]u8 {
        var result: std.ArrayList(u8) = .empty;
        errdefer result.deinit(allocator);
        try appendRowText(&result, allocator, row);
        return result.toOwnedSlice(allocator);
    }

    /// Render a row with SGR escape sequences, matching zeg's
    /// `pane_contents_with_ansi` row extraction: style runs are emitted only
    /// when they change and a reset terminates a styled row; trailing blanks
    /// are kept when they carry a background color.
    /// Used by `zeg subscribe --ansi` and `dump-screen --ansi`.
    pub fn rowAnsiText(_: *const Grid, allocator: std.mem.Allocator, row: *const Row) ![]u8 {
        const output = @import("../output/mod.zig");
        var result: std.ArrayList(u8) = .empty;
        errdefer result.deinit(allocator);

        var end: usize = 0;
        for (row.chars.items, 0..) |*tc, i| {
            const is_space = tc.character == ' ';
            const styled = if (tc.styles.background) |bg| switch (bg) {
                .reset => false,
                else => true,
            } else false;
            if (!is_space or styled) end = i + 1;
        }

        var prev: ?CharacterStyles = null;
        for (row.chars.items[0..end]) |*tc| {
            if (tc.width == 0) continue; // right half of a wide character
            const changed = if (prev) |p| !p.eql(tc.styles) else true;
            if (changed) {
                try output.serializeStyles(&result, allocator, &tc.styles);
                prev = tc.styles;
            }
            var buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(tc.character, &buf) catch 0;
            try result.appendSlice(allocator, buf[0..len]);
        }
        if (prev != null) try result.appendSlice(allocator, "\x1b[m");
        return result.toOwnedSlice(allocator);
    }

    /// Append a row's text (trailing spaces trimmed, UTF-8 encoded). The
    /// width-0 filler cell that follows a wide character is skipped, otherwise
    /// it would be re-emitted as a space and widen the row on restore.
    fn appendRowText(result: *std.ArrayList(u8), allocator: std.mem.Allocator, row: *const Row) !void {
        var last_non_space: i64 = -1;
        for (row.chars.items, 0..) |*tc, i| {
            if (tc.character != ' ') last_non_space = @intCast(i);
        }
        const end: usize = if (last_non_space >= 0) @intCast(last_non_space + 1) else 0;
        for (row.chars.items[0..end]) |*tc| {
            if (tc.width == 0) continue; // right half of a wide character
            if (tc.character == ' ') {
                try result.append(allocator, ' ');
            } else {
                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(tc.character, &buf) catch 0;
                try result.appendSlice(allocator, buf[0..len]);
            }
        }
    }

    /// Plain text of scrollback + viewport, keeping at most the last
    /// `max_scrollback_lines` scrollback rows. Every row is terminated with
    /// '\n'; viewport rows up to the last non-blank row are kept so blank
    /// lines in the content survive, and the empty tail of the viewport is
    /// dropped. Used to resurrect pane content when an EXITED session is
    /// re-attached.
    pub fn getFullText(self: *Grid, allocator: std.mem.Allocator, max_scrollback_lines: usize) ![]u8 {
        return self.dumpText(allocator, max_scrollback_lines, self.lastNonBlankViewportEnd());
    }

    /// Like `getFullText`, but also drops the final non-blank viewport row.
    /// When a shell is suspended it is sitting at its prompt, so that row is
    /// the old prompt; dropping it keeps the fresh shell prompt from being
    /// duplicated on resurrection.
    pub fn getResurrectText(self: *Grid, allocator: std.mem.Allocator, max_scrollback_lines: usize) ![]u8 {
        const end = self.lastNonBlankViewportEnd();
        return self.dumpText(allocator, max_scrollback_lines, if (end > 0) end - 1 else 0);
    }

    /// Index just past the last viewport row with visible content.
    fn lastNonBlankViewportEnd(self: *const Grid) usize {
        var last_content: usize = 0;
        for (self.viewport.items, 0..) |*row, i| {
            for (row.chars.items) |*tc| {
                if (tc.character != ' ') {
                    last_content = i + 1;
                    break;
                }
            }
        }
        return last_content;
    }

    fn dumpText(self: *Grid, allocator: std.mem.Allocator, max_scrollback_lines: usize, viewport_end: usize) ![]u8 {
        var result: std.ArrayList(u8) = .empty;
        errdefer result.deinit(allocator);

        const above = self.lines_above.items;
        const start = if (above.len > max_scrollback_lines) above.len - max_scrollback_lines else 0;
        for (above[start..]) |*row| {
            try appendRowText(&result, allocator, row);
            try result.append(allocator, '\n');
        }

        // One line per display row (never join wrapped rows): restoreText
        // places each row back at its original columns.
        for (self.viewport.items[0..viewport_end]) |*row| {
            try appendRowText(&result, allocator, row);
            try result.append(allocator, '\n');
        }
        return result.toOwnedSlice(allocator);
    }

    /// Fill `row` with the UTF-8 `line`, placing characters at their original
    /// columns (wide characters get a width-0 filler cell).
    fn fillRowFromUtf8(row: *Row, line: []const u8, cols: usize) void {
        var x: usize = 0;
        var i: usize = 0;
        while (i < line.len) {
            const seq_len = std.unicode.utf8ByteSequenceLength(line[i]) catch {
                i += 1;
                continue;
            };
            if (i + seq_len > line.len) break;
            const cp = std.unicode.utf8Decode(line[i .. i + seq_len]) catch {
                i += 1;
                continue;
            };
            i += seq_len;
            const w: u8 = charWidth(cp);
            if (w == 0) continue; // combining marks are dropped for now
            if (x + w > cols) break;
            row.setCell(x, .{ .character = cp, .width = w, .styles = .Default });
            if (w == 2) {
                row.setCell(x + 1, .{ .character = ' ', .width = 0, .styles = .Default });
            }
            x += w;
        }
    }

    /// Replace the grid contents with `text` (one line per display row,
    /// separated by '\n'), used for session resurrection. The last `rows - 1`
    /// rows are placed in the viewport (the rest into scrollback) and the
    /// cursor is left on the first free row, so a fresh shell prompt prints
    /// just below the restored content.
    pub fn restoreText(self: *Grid, text: []const u8) void {
        const a = self.allocator;

        var lines: std.ArrayList([]const u8) = .empty;
        defer lines.deinit(a);
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| lines.append(a, line) catch return;
        // `getFullText` terminates every row with '\n', which yields one empty
        // final split; drop it so the cursor lands on the prompt row rather
        // than one row below (which would show as an extra blank line).
        if (lines.items.len > 0 and lines.items[lines.items.len - 1].len == 0) {
            _ = lines.pop();
        }

        for (self.lines_above.items) |*r| r.deinit();
        self.lines_above.clearRetainingCapacity();
        for (self.lines_below.items) |*r| r.deinit();
        self.lines_below.clearRetainingCapacity();
        for (self.viewport.items) |*r| r.reset();

        const total = lines.items.len;
        const rows = self.rows;
        const show = if (total >= rows) rows - 1 else total;
        const view_start = total - show;

        for (lines.items[0..view_start]) |line| {
            var row = Row.init(a);
            fillRowFromUtf8(&row, line, self.cols);
            self.lines_above.append(a, row) catch {
                row.deinit();
                return;
            };
        }
        for (self.viewport.items, 0..) |*row, i| {
            if (i < show) fillRowFromUtf8(row, lines.items[view_start + i], self.cols);
        }

        self.cursor.x = 0;
        self.cursor.y = if (show < rows) show else rows - 1;
        self.scroll_region_top = 0;
        self.scroll_region_bottom = rows - 1;
        self.output_buffer_dirty = true;
    }

    // -----------------------------------------------------------------------
    // Rendering support: get character at viewport position
    // -----------------------------------------------------------------------

    pub fn getCell(self: *const Grid, x: usize, y: usize) TerminalCharacter {
        if (y < self.viewport.items.len and x < self.cols) {
            return self.viewport.items[y].cell(x);
        }
        return TerminalCharacter.EMPTY;
    }

    /// Row at a combined scrollback (`lines_above`) + viewport index.
    /// Used by render overlays and mouse hit-testing that need the same row
    /// numbering as `rg.lines_above ++ rg.viewport`.
    pub fn rowAtCombined(self: *const Grid, idx: usize) ?*const Row {
        if (idx < self.lines_above.items.len) return &self.lines_above.items[idx];
        const viewport_idx = idx - self.lines_above.items.len;
        if (viewport_idx < self.viewport.items.len) return &self.viewport.items[viewport_idx];
        return null;
    }

    /// Render the visible viewport with VTE escape sequences using Output.
    pub fn renderViewport(self: *const Grid, output: anytype) !void {
        try output.writeClearScreen();
        for (self.viewport.items, 0..) |*row, y| {
            if (row.chars.items.len == 0) continue;
            try output.writeRow(row.chars.items, y, 0);
        }
    }
};

// ===========================================================================
// Tests
// ===========================================================================

test "zeg server panes grid Row 创建和填充" {
    var row = Row.init(std.testing.allocator);
    defer row.deinit();

    // Rows are stored variable-length: an empty row has no cells at all.
    try std.testing.expectEqual(@as(usize, 0), row.chars.items.len);
    try std.testing.expectEqual(@as(usize, 0), row.width());
    try std.testing.expect(row.isBlank(80));

    // Writing past the end pads with blanks up to the cursor column.
    row.setCell(3, .{ .character = 'x', .width = 1, .styles = .Default });
    try std.testing.expectEqual(@as(usize, 4), row.width());
    try std.testing.expectEqual(@as(u21, ' '), row.cell(0).character);
    try std.testing.expectEqual(@as(u21, 'x'), row.cell(3).character);
    try std.testing.expectEqual(@as(u21, ' '), row.cell(40).character);

    // Truncating drops the tail (and never splits a wide character).
    row.truncateTo(2);
    try std.testing.expectEqual(@as(usize, 2), row.width());
    try std.testing.expectEqual(@as(usize, 0), row.contentWidth());
}

test "zeg server panes grid Grid 初始化和销毁" {
    var grid = try Grid.init(std.testing.allocator, 80, 24);
    defer grid.deinit();

    try std.testing.expectEqual(@as(usize, 80), grid.cols);
    try std.testing.expectEqual(@as(usize, 24), grid.rows);
    try std.testing.expectEqual(@as(usize, 0), grid.cursor.x);
    try std.testing.expectEqual(@as(usize, 0), grid.cursor.y);
}

test "zeg server panes grid 字符写入" {
    var grid = try Grid.init(std.testing.allocator, 80, 24);
    defer grid.deinit();

    grid.writeCharacter('H');
    grid.writeCharacter('e');
    grid.writeCharacter('l');
    grid.writeCharacter('l');
    grid.writeCharacter('o');

    try std.testing.expectEqual(@as(usize, 5), grid.cursor.x);
    try std.testing.expectEqual(@as(usize, 0), grid.cursor.y);
    try std.testing.expect(grid.viewport.items[0].cell(0).character == 'H');
    try std.testing.expect(grid.viewport.items[0].cell(4).character == 'o');
}

test "zeg server panes grid 换行自动滚动" {
    var grid = try Grid.init(std.testing.allocator, 80, 3);
    defer grid.deinit();

    // Write enough lines to trigger scrolling
    grid.lineFeed();
    try std.testing.expectEqual(@as(usize, 1), grid.cursor.y);

    grid.lineFeed();
    try std.testing.expectEqual(@as(usize, 2), grid.cursor.y);

    // This line feed should scroll
    grid.lineFeed();
    try std.testing.expectEqual(@as(usize, 2), grid.cursor.y); // stays at bottom
}

test "zeg server panes grid CSI 光标移动" {
    var grid = try Grid.init(std.testing.allocator, 80, 24);
    defer grid.deinit();

    // Cursor position: CSI y;xH (1-based)
    grid.processString("\x1b[5;10H");
    try std.testing.expectEqual(@as(usize, 9), grid.cursor.x);
    try std.testing.expectEqual(@as(usize, 4), grid.cursor.y);

    // Cursor up
    grid.processString("\x1b[2A");
    try std.testing.expectEqual(@as(usize, 2), grid.cursor.y);

    // Cursor forward
    grid.processString("\x1b[5C");
    try std.testing.expectEqual(@as(usize, 14), grid.cursor.x);
}

test "zeg server panes grid erase 显示清除" {
    var grid = try Grid.init(std.testing.allocator, 80, 5);
    defer grid.deinit();

    // Write some content
    grid.writeString("Hello");
    grid.lineFeed();
    grid.writeString("World");

    // Clear entire display
    grid.processString("\x1b[2J");
    for (grid.viewport.items) |*row| {
        try std.testing.expectEqual(@as(usize, 0), row.width());
        try std.testing.expectEqual(@as(u21, ' '), row.cell(0).character);
    }
}

test "zeg server panes grid SGR 属性" {
    var grid = try Grid.init(std.testing.allocator, 80, 24);
    defer grid.deinit();

    // Bold on
    grid.processString("\x1b[1m");
    try std.testing.expect(grid.cursor.styles.bold.?.eql(AnsiCode{ .on = {} }));

    // Write bold character
    grid.writeCharacter('B');
    try std.testing.expect(grid.viewport.items[0].cell(0).styles.bold.?.eql(AnsiCode{ .on = {} }));

    // Reset
    grid.processString("\x1b[0m");
    try std.testing.expect(grid.cursor.styles.bold == null);

    // Write normal character
    grid.writeCharacter('N');
    try std.testing.expect(grid.viewport.items[0].cell(1).styles.bold == null);
}

test "zeg server panes grid 颜色设置" {
    var grid = try Grid.init(std.testing.allocator, 80, 24);
    defer grid.deinit();

    // Set foreground color to red
    grid.processString("\x1b[31m");
    try std.testing.expect(grid.cursor.styles.foreground.?.eql(AnsiCode{ .named_color = .red }));

    // Set background to blue
    grid.processString("\x1b[44m");
    try std.testing.expect(grid.cursor.styles.background.?.eql(AnsiCode{ .named_color = .blue }));
}

test "zeg server panes grid 交替屏幕" {
    var grid = try Grid.init(std.testing.allocator, 80, 24);
    defer grid.deinit();

    grid.writeString("Normal screen");
    try std.testing.expect(!grid.use_alt_screen);

    // Enter alternate screen
    grid.processString("\x1b[?1049h");
    try std.testing.expect(grid.use_alt_screen);
    // The main screen's scrollback is stashed away, so the alt screen starts
    // with none (a full-screen app has no multiplexer scrollback).
    try std.testing.expectEqual(@as(usize, 0), grid.lines_above.items.len);

    grid.writeString("Alt screen");
    try std.testing.expectEqual(@as(usize, 10), grid.cursor.x);

    // Exit alternate screen
    grid.processString("\x1b[?1049l");
    try std.testing.expect(!grid.use_alt_screen);
    // The main screen's cursor comes back (vim/nano/top must not send the shell
    // prompt to the top of the screen).
    try std.testing.expectEqual(@as(usize, 13), grid.cursor.x);
    try std.testing.expectEqual(@as(usize, 0), grid.cursor.y);
}

test "zeg server panes grid 退出交替屏幕后光标回到原来的行" {
    var grid = try Grid.init(std.testing.allocator, 20, 8);
    defer grid.deinit();

    // Shell output on the first rows, prompt on the fourth line, column 6.
    grid.processString("one\r\ntwo\r\nthree\r\n$ echo hi");
    const main_x = grid.cursor.x;
    const main_y = grid.cursor.y;
    try std.testing.expectEqual(@as(usize, 3), main_y);
    try std.testing.expectEqual(@as(usize, 9), main_x);

    // A full-screen app owns the alt screen, moves the cursor and scrolls.
    grid.processString("\x1b[?1049h");
    grid.processString("\x1b[8;1H\x1b[2J");
    try std.testing.expect(grid.use_alt_screen);
    grid.processString("\x1b[?1049l");

    // Back on the main screen the cursor is where the shell left it, so the
    // next prompt is printed below the previous command instead of at row 0.
    try std.testing.expectEqual(main_y, grid.cursor.y);
    try std.testing.expectEqual(main_x, grid.cursor.x);

    // The shell's next prompt lands on the following line, not on the first.
    grid.processString("\r\n$ next");
    const text = try grid.getViewportText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(
        "one\ntwo\nthree\n$ echo hi\n$ next",
        std.mem.trimEnd(u8, text, "\n"),
    );
}

test "zeg server panes grid DECTCEM 光标可见性" {
    var grid = try Grid.init(std.testing.allocator, 80, 24);
    defer grid.deinit();

    // Cursor starts visible (shell default).
    try std.testing.expect(!grid.cursor_hidden);
    grid.processString("\x1b[?25l");
    try std.testing.expect(grid.cursor_hidden);
    grid.processString("\x1b[?25h");
    try std.testing.expect(!grid.cursor_hidden);
    // A hard reset (RIS) makes the cursor visible again.
    grid.processString("\x1b[?25l");
    grid.processString("\x1bc");
    try std.testing.expect(!grid.cursor_hidden);
}

test "zeg server panes grid 交替屏幕不回写scrollback" {
    var grid = try Grid.init(std.testing.allocator, 10, 2);
    defer grid.deinit();

    // Build up main-screen scrollback: 3 lines into a 2-row viewport.
    grid.processString("one\r\ntwo\r\nthree");
    const main_scrollback = grid.lines_above.items.len;
    try std.testing.expect(main_scrollback > 0);

    // Enter the alt screen: its scrollback starts empty even though the main
    // screen had history.
    grid.processString("\x1b[?1049h");
    try std.testing.expectEqual(@as(usize, 0), grid.lines_above.items.len);

    // More lines than fit, so the alt screen scrolls: the scrolled-off rows
    // must be discarded, never appended to the (stashed) main scrollback.
    grid.processString("a\r\nb\r\nc\r\nd\r\ne");
    try std.testing.expectEqual(@as(usize, 0), grid.lines_above.items.len);

    // Exit restores the untouched main-screen scrollback.
    grid.processString("\x1b[?1049l");
    try std.testing.expectEqual(main_scrollback, grid.lines_above.items.len);
}

test "zeg server panes grid 插入/删除字符" {
    var grid = try Grid.init(std.testing.allocator, 80, 5);
    defer grid.deinit();

    grid.writeString("Hello World");

    // Move cursor to position 5 and insert 3 characters
    grid.setCursor(5, 0);
    grid.insertCharacters(3);
    try std.testing.expect(grid.viewport.items[0].cell(5).character == ' ');
    try std.testing.expect(grid.viewport.items[0].cell(6).character == ' ');
    try std.testing.expect(grid.viewport.items[0].cell(7).character == ' ');
    // 'W' shifted to index 9 after insert
    try std.testing.expect(grid.viewport.items[0].cell(8).character == ' ');
    try std.testing.expect(grid.viewport.items[0].cell(9).character == 'W');

    // Delete characters (restores original "Hello World")
    grid.setCursor(5, 0);
    grid.deleteCharacters(3);
    try std.testing.expect(grid.viewport.items[0].cell(5).character == ' ');
    try std.testing.expect(grid.viewport.items[0].cell(6).character == 'W');
}

test "zeg server panes grid IRM 插入模式 (CSI 4 h/l)" {
    const allocator = std.testing.allocator;
    var grid = try Grid.init(allocator, 20, 3);
    defer grid.deinit();

    const firstLine = struct {
        fn get(g: *Grid, a: std.mem.Allocator) ![]u8 {
            const text = try g.getViewportText(a);
            defer a.free(text);
            const end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
            return a.dupe(u8, text[0..end]);
        }
    };

    // pico/pine style: every keystroke is wrapped in `CSI 4 h` / `CSI 4 l`.
    grid.processString("0123456789");
    grid.setCursor(0, 0);
    grid.processString("\x1b[4hXYZ\x1b[4l");
    const l1 = try firstLine.get(&grid, allocator);
    defer allocator.free(l1);
    try std.testing.expectEqualStrings("XYZ0123456789", l1);

    // Back to overwrite after `CSI 4 l`: the next character replaces.
    grid.setCursor(0, 0);
    grid.processString("W");
    const l2 = try firstLine.get(&grid, allocator);
    defer allocator.free(l2);
    try std.testing.expectEqualStrings("WYZ0123456789", l2);

    // Insert in the middle shifts the tail right (and grows the row).
    grid.setCursor(10, 0);
    grid.processString("\x1b[4h!\x1b[4l");
    const l2b = try firstLine.get(&grid, allocator);
    defer allocator.free(l2b);
    try std.testing.expectEqualStrings("WYZ0123456!789", l2b);

    // Characters pushed past the right margin are dropped, not wrapped.
    grid.setCursor(14, 0);
    grid.processString("ABCDEF"); // fills the 20-column row
    grid.setCursor(19, 0);
    grid.processString("\x1b[4hZ\x1b[4l");
    const l3 = try firstLine.get(&grid, allocator);
    defer allocator.free(l3);
    try std.testing.expectEqualStrings("WYZ0123456!789ABCDEZ", l3);
    try std.testing.expectEqual(@as(usize, 0), grid.cursor.y);

    // RIS clears the mode again.
    grid.processString("\x1b[4h\x1bc");
    try std.testing.expect(!grid.insert_mode);
}

test "zeg server panes grid resize" {
    var grid = try Grid.init(std.testing.allocator, 80, 5);
    defer grid.deinit();

    grid.writeString("Hello World");
    grid.lineFeed();
    grid.writeString("Line 2");

    grid.resize(40, 10);
    try std.testing.expectEqual(@as(usize, 40), grid.cols);
    try std.testing.expectEqual(@as(usize, 10), grid.rows);
    try std.testing.expect(grid.cursor.x < 40);
    try std.testing.expect(grid.cursor.y < 10);
}

test "zeg server panes grid 缩窄再回宽保留整行内容" {
    var grid = try Grid.init(std.testing.allocator, 20, 5);
    defer grid.deinit();

    // 30 chars at 20 columns wrap into one canonical row + one continuation.
    grid.writeString("012345678901234567890123456789");
    try std.testing.expectEqual(@as(usize, 1), grid.cursor.y);
    try std.testing.expectEqual(@as(usize, 10), grid.cursor.x);

    // Narrowing reflows the line into three 10-column rows; the unused padding
    // rows below it shrink instead of pushing content into scrollback.
    grid.resize(10, 5);
    try std.testing.expectEqual(@as(usize, 0), grid.lines_above.items.len);
    const narrow = try grid.getViewportText(std.testing.allocator);
    defer std.testing.allocator.free(narrow);
    try std.testing.expectEqualStrings("012345678901234567890123456789", std.mem.trimEnd(u8, narrow, "\n"));

    // Widening must re-join the wrapped rows; before reflow the text stayed
    // clipped at the narrow width because only the padding was restored.
    grid.resize(20, 5);
    const wide = try grid.getViewportText(std.testing.allocator);
    defer std.testing.allocator.free(wide);
    try std.testing.expectEqualStrings("012345678901234567890123456789", std.mem.trimEnd(u8, wide, "\n"));
    // ...and the cursor stays on the last line of the logical line it was on.
    try std.testing.expectEqual(@as(usize, 1), grid.cursor.y);
    try std.testing.expect(grid.cursor.x <= 10);

    // A still wider pane joins everything onto one row.
    grid.resize(40, 5);
    const wider = try grid.getViewportText(std.testing.allocator);
    defer std.testing.allocator.free(wider);
    try std.testing.expectEqualStrings("012345678901234567890123456789", std.mem.trimEnd(u8, wider, "\n"));
    try std.testing.expectEqual(@as(usize, 0), grid.cursor.y);
    try std.testing.expect(grid.cursor.x <= 30);
}

test "zeg server panes grid 变窄再回宽保留多行与换行" {
    var grid = try Grid.init(std.testing.allocator, 20, 5);
    defer grid.deinit();

    grid.processString("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\r\nBB\r\nCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC");
    const before = try grid.getViewportText(std.testing.allocator);
    defer std.testing.allocator.free(before);
    try std.testing.expectEqualStrings("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\nBB\nCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC", before);

    grid.resize(7, 5);
    try std.testing.expect(grid.lines_above.items.len > 0);
    grid.resize(20, 5);
    const after = try grid.getViewportText(std.testing.allocator);
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "zeg server panes grid 缩高保留底部内容并从滚动区拉回" {
    var grid = try Grid.init(std.testing.allocator, 20, 5);
    defer grid.deinit();

    var i: usize = 0;
    while (i < 6) : (i += 1) {
        grid.writeString("L");
        grid.writeString(&[_]u8{@as(u8, '0') + @as(u8, @intCast(i))});
        if (i < 5) grid.processString("\r\n");
    }
    // 6 logical lines on a 5-row viewport: the oldest one has scrolled off.
    try std.testing.expectEqual(@as(usize, 1), grid.lines_above.items.len);

    grid.resize(20, 3);
    const short = try grid.getViewportText(std.testing.allocator);
    defer std.testing.allocator.free(short);
    try std.testing.expectEqualStrings("L3\nL4\nL5", short);
    try std.testing.expectEqual(@as(usize, 3), grid.lines_above.items.len);

    grid.resize(20, 5);
    const tall = try grid.getViewportText(std.testing.allocator);
    defer std.testing.allocator.free(tall);
    try std.testing.expectEqualStrings("L1\nL2\nL3\nL4\nL5", tall);
}

test "zeg server panes grid alt screen 退出时按当前尺寸重排主屏" {
    var grid = try Grid.init(std.testing.allocator, 20, 5);
    defer grid.deinit();

    grid.writeString("012345678901234567890123456789"); // 30 chars, wraps
    grid.enterAltScreen();
    // A resize done while an app owns the alt screen must not clip the
    // stashed shell buffer.
    grid.resize(10, 5);
    grid.exitAltScreen();

    // Back at the old width the wrapped rows are re-joined and the row that
    // scrolled off at 10 columns is restored from scrollback.
    grid.resize(20, 5);
    const text = try grid.getViewportText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("012345678901234567890123456789", std.mem.trimEnd(u8, text, "\n"));
}

test "zeg server panes grid 反复拉伸保持内容与行宽稳定" {
    var grid = try Grid.init(std.testing.allocator, 20, 5);
    defer grid.deinit();

    grid.processString("alpha\r\n");
    grid.processString("BBBBBBBBBBBBBBBBBBBBBBBBBBBBB\r\n"); // wraps at 20
    grid.processString("gamma\r\n");
    const before = try grid.getFullText(std.testing.allocator, 1000);
    defer std.testing.allocator.free(before);

    var i: usize = 0;
    while (i < 6) : (i += 1) {
        grid.resize(9, 5);
        grid.resize(20, 5);
        grid.resize(13, 5);
        grid.resize(20, 5);
    }
    const after = try grid.getFullText(std.testing.allocator, 1000);
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(before, after);
    try std.testing.expect(std.mem.indexOf(u8, after, "  ") == null);
}

test "zeg server panes grid 顶部为续行时拉伸不引入多余空格" {
    var grid = try Grid.init(std.testing.allocator, 24, 4);
    defer grid.deinit();

    // 100 chars => five rows at width 24; the first rows scroll off, so the
    // viewport starts with a wrapped continuation row. Reflowing that line
    // pulls its canonical start row out of scrollback: the padding of both
    // rows must not end up inside the joined text.
    grid.processString("0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789");
    try std.testing.expect(!grid.viewport.items[0].is_canonical);

    const before = try grid.getFullText(std.testing.allocator, 1000);
    defer std.testing.allocator.free(before);

    var i: usize = 0;
    while (i < 5) : (i += 1) {
        grid.resize(11, 4);
        grid.resize(24, 4);
    }
    const after = try grid.getFullText(std.testing.allocator, 1000);
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(before, after);
    try std.testing.expect(std.mem.indexOf(u8, after, "  ") == null);
}

test "zeg server panes grid 逐列缩窄换行保留词间空格" {
    var grid = try Grid.init(std.testing.allocator, 10, 12);
    defer grid.deinit();
    grid.processString("foo bar baz qux");

    // Concatenate every cell of the first logical line (all rows up to the next
    // canonical padding row), then trim only the final padding. Joining wrapped
    // rows must not drop a space that lands exactly on the wrap boundary.
    const firstLine = struct {
        fn run(g: *Grid, allocator: std.mem.Allocator) ![]u8 {
            var buf: std.ArrayList(u8) = .empty;
            errdefer buf.deinit(allocator);
            var first = true;
            for (g.viewport.items) |*row| {
                if (!first and row.is_canonical) break;
                first = false;
                for (row.chars.items) |c| {
                    if (c.width == 0) continue;
                    try buf.append(allocator, if (c.character < 0x80) @intCast(c.character) else '?');
                }
            }
            const trimmed = std.mem.trimEnd(u8, buf.items, " ");
            const out = try allocator.dupe(u8, trimmed);
            buf.deinit(allocator);
            return out;
        }
    }.run;

    const expect = "foo bar baz qux";
    var w: usize = 10;
    while (w > 2) : (w -= 1) {
        grid.resize(w, 12);
        const t = try firstLine(&grid, std.testing.allocator);
        defer std.testing.allocator.free(t);
        try std.testing.expectEqualStrings(expect, t);
    }
    w = 3;
    while (w <= 10) : (w += 1) {
        grid.resize(w, 12);
        const t = try firstLine(&grid, std.testing.allocator);
        defer std.testing.allocator.free(t);
        try std.testing.expectEqualStrings(expect, t);
    }
}



test "zeg server panes grid 大幅拉伸内容与光标稳定" {
    const Helper = struct {
        fn dumpLog(g: *Grid, a: std.mem.Allocator) ![]u8 {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(a);
            const rows = g.lines_above.items.len + g.viewport.items.len;
            var line_start = out.items.len;
            var i: usize = 0;
            while (i < rows) : (i += 1) {
                const r = if (i < g.lines_above.items.len) &g.lines_above.items[i] else &g.viewport.items[i - g.lines_above.items.len];
                if (r.is_canonical and i > 0) {
                    while (out.items.len > line_start and out.items[out.items.len - 1] == ' ') _ = out.pop();
                    try out.append(a, '\n');
                    line_start = out.items.len;
                }
                for (r.chars.items) |c| {
                    if (c.width == 0) continue;
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(c.character, &buf) catch 0;
                    try out.appendSlice(a, buf[0..n]);
                }
            }
            var end = out.items.len;
            while (end > 0 and (out.items[end - 1] == ' ' or out.items[end - 1] == '\n')) end -= 1;
            return a.dupe(u8, out.items[0..end]);
        }
    };

    var grid = try Grid.init(std.testing.allocator, 120, 30);
    defer grid.deinit();
    grid.processString("apple@macmini-hua zeg % printf 'W%02d ' $(seq 1 40); echo; echo MARKER-W\r\n");
    var wi: usize = 1;
    while (wi <= 40) : (wi += 1) {
        var buf: [8]u8 = undefined;
        const w2 = try std.fmt.bufPrint(&buf, "W{d:0>2} ", .{wi});
        grid.processString(w2);
    }
    grid.processString("\r\n");
    grid.processString("MARKER-W\r\n");
    grid.processString("apple@macmini-hua zeg % printf 'A%.0s' $(seq 1 200); echo; echo MARKER-END\r\n");
    var ai: usize = 0;
    while (ai < 200) : (ai += 1) grid.writeCharacter('A');
    grid.processString("\r\n");
    grid.processString("MARKER-END\r\n");
    grid.processString("apple@macmini-hua zeg % ");

    const expect = try Helper.dumpLog(&grid, std.testing.allocator);
    defer std.testing.allocator.free(expect);

    const Check = struct {
        fn at(g: *Grid, label: []const u8, w: usize, expect_text: []const u8) !void {
            const got = try Helper.dumpLog(g, std.testing.allocator);
            defer std.testing.allocator.free(got);
            if (!std.mem.eql(u8, got, expect_text)) {
                const e2 = try std.mem.replaceOwned(u8, std.testing.allocator, expect_text, "\n", "|");
                defer std.testing.allocator.free(e2);
                const g2 = try std.mem.replaceOwned(u8, std.testing.allocator, got, "\n", "|");
                defer std.testing.allocator.free(g2);
                std.debug.print("MISMATCH {s} w={d}\nexpect=[{s}]\ngot   =[{s}]\n", .{ label, w, e2, g2 });
                for (g.lines_above.items, 0..) |*r, ri| std.debug.print("  a[{d}] canon={} w={d}\n", .{ ri, r.is_canonical, r.width() });
                for (g.viewport.items, 0..) |*r, ri| std.debug.print("  v[{d}] canon={} w={d}\n", .{ ri, r.is_canonical, r.width() });
                return error.TestUnexpectedResult;
            }
        }
    };

    var cycle: usize = 0;
    while (cycle < 3) : (cycle += 1) {
        grid.resize(40, 30);
        try Check.at(&grid, "narrow", 40, expect);
        // The shell redraws its prompt on SIGWINCH at the cursor position; if
        // the cursor mapping were off, that redraw would overwrite content.
        try std.testing.expectEqual(@as(usize, 15), grid.cursor.y);
        try std.testing.expectEqual(@as(usize, 24), grid.cursor.x);
        grid.resize(100, 30);
        try Check.at(&grid, "widen", 100, expect);
        try std.testing.expectEqual(@as(usize, 8), grid.cursor.y);
        try std.testing.expectEqual(@as(usize, 24), grid.cursor.x);
    }
}


test "zeg server panes grid 连续缩窄时 shell 提示符不重复" {
    const prompt = "apple@macmini-hua zeg % ";
    const prompt_cells = prompt.len;

    const Helper = struct {
        /// Rows of the last content line (0 when the screen is blank).
        fn lastLineRows(g: *Grid) struct { start: usize, rows: usize } {
            var last: usize = g.viewport.items.len;
            while (last > 0 and g.viewport.items[last - 1].width() == 0) last -= 1;
            if (last == 0) return .{ .start = 0, .rows = 0 };
            var start = last - 1;
            while (start > 0 and !g.viewport.items[start].is_canonical) start -= 1;
            return .{ .start = start, .rows = last - start };
        }

        /// zsh's redraw sequence after SIGWINCH: `\r`(s), `ups` × cursor-up,
        /// erase-display-from-cursor, then the prompt again.
        fn redraw(g: *Grid, ups: usize, trailing_newline: bool) void {
            var seq: [64]u8 = undefined;
            var n: usize = 0;
            seq[n] = '\r';
            n += 1;
            seq[n] = '\r';
            n += 1;
            var i: usize = 0;
            while (i < ups) : (i += 1) {
                @memcpy(seq[n..][0..3], "\x1b[A");
                n += 3;
            }
            const tail = "\x1b[0m\x1b[J";
            @memcpy(seq[n..][0..tail.len], tail);
            n += tail.len;
            g.processString(seq[0..n]);
            g.processString(prompt);
            if (trailing_newline) g.processString("\r\n\x1b[K");
        }
    };

    var grid = try Grid.init(std.testing.allocator, 12, 8);
    defer grid.deinit();
    grid.processString(prompt);
    grid.processString("\r\n\x1b[K"); // zsh parks the cursor on a blank line

    var w: usize = 11;
    while (w >= 7) : (w -= 1) {
        const before = Helper.lastLineRows(&grid);
        // zsh's cursor sits on the blank line right below the prompt.
        try std.testing.expectEqual(before.rows, grid.cursor.y - before.start);

        grid.resize(w, 8);
        // The prompt line keeps the layout the application last wrote, so the
        // up-count of the first redraw (computed for that layout) still lands
        // on its first row instead of one row too low.
        try std.testing.expectEqual(before.rows, Helper.lastLineRows(&grid).rows);
        try std.testing.expectEqual(before.rows, grid.cursor.y - before.start);

        Helper.redraw(&grid, before.rows, false);
        const new_rows = Grid.rowsForWidth(prompt_cells, w);
        Helper.redraw(&grid, new_rows - 1, true);

        const text = try grid.getViewportText(std.testing.allocator);
        defer std.testing.allocator.free(text);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "apple@"));
        const after = Helper.lastLineRows(&grid);
        try std.testing.expectEqual(new_rows, after.rows);
        try std.testing.expectEqual(@as(usize, new_rows), grid.cursor.y - after.start);
    }
}

test "zeg server panes grid 缩窄且游标行仍在一行内时正常重排" {
    var grid = try Grid.init(std.testing.allocator, 40, 4);
    defer grid.deinit();
    grid.processString("apple@macmini-hua zeg % ");
    grid.resize(30, 4);
    // The line still fits on one row: nothing to keep, no reflow needed.
    try std.testing.expectEqual(@as(usize, 24), grid.viewport.items[0].width());
    try std.testing.expectEqual(@as(usize, 24), grid.cursor.x);
    try std.testing.expectEqual(@as(usize, 0), grid.cursor.y);
}


test "zeg server panes grid resize 后 TAB 不崩溃" {
    // Regression: `resize` used to leave `tab_stops` at the old width, so a
    // TAB byte (0x09) after growing the grid indexed the bitset out of bounds
    // and killed the server — e.g. running `ls` in a pane after a resize.
    var grid = try Grid.init(std.testing.allocator, 80, 5);
    defer grid.deinit();

    grid.resize(200, 24);
    try std.testing.expectEqual(@as(usize, 200), grid.cols);
    try std.testing.expectEqual(@as(usize, 200), grid.tab_stops.unmanaged.bit_length);

    // A TAB at the start of a line must advance to the first default stop
    // (column 8, i.e. 0-based index 7), then 'X' is written there.
    grid.processString("\tX");
    try std.testing.expectEqual(@as(usize, 8), grid.cursor.x);
    try std.testing.expect(grid.viewport.items[0].cell(7).character == 'X');

    // And again after shrinking, so the bitset stays bounded.
    grid.resize(16, 5);
    try std.testing.expectEqual(@as(usize, 16), grid.tab_stops.unmanaged.bit_length);
    grid.processString("\tY");
    try std.testing.expect(grid.cursor.x <= 16);
}

test "zeg server panes grid isBlank 考虑背景色" {
    var row = Row.init(std.testing.allocator);
    defer row.deinit();
    try std.testing.expect(row.isBlank(4));

    // A space with a non-default background is still drawable.
    row.setCell(1, .{ .character = ' ', .width = 1, .styles = .Default });
    row.chars.items[1].styles.background = AnsiCode{ .color_index = 189 };
    try std.testing.expect(!row.isBlank(4));

    // A reset background stays blank.
    row.chars.items[1].styles.background = AnsiCode{ .reset = {} };
    try std.testing.expect(row.isBlank(4));

    // Reverse video is drawable too: it is how TUIs draw their block cursor
    // on an otherwise blank input row.
    row.chars.items[1].styles.reverse = AnsiCode{ .on = {} };
    try std.testing.expect(!row.isBlank(4));
    row.chars.items[1].styles.reverse = AnsiCode{ .reset = {} };
    try std.testing.expect(row.isBlank(4));

    // Non-space content is never blank.
    row.setCell(2, .{ .character = 'x', .width = 1, .styles = .Default });
    try std.testing.expect(!row.isBlank(4));
}

test "zeg server panes grid 类 CSI 包装" {
    // Test that characters wrap at the right margin (the original implementation behavior).
    // Wrap occurs when the NEXT character would overflow, not after filling the last column.
    var grid = try Grid.init(std.testing.allocator, 5, 3);
    defer grid.deinit();

    // Fill a line exactly (5 chars on 5 columns: no wrap yet)
    grid.writeString("12345");
    try std.testing.expectEqual(@as(usize, 5), grid.cursor.x); // past last column, not yet wrapped
    try std.testing.expectEqual(@as(usize, 0), grid.cursor.y); // still on row 0

    // The sixth character triggers auto-wrap to the next line
    grid.writeString("6");
    try std.testing.expectEqual(@as(usize, 1), grid.cursor.x); // wrapped and wrote char at col 0
    try std.testing.expectEqual(@as(usize, 1), grid.cursor.y); // now on row 1

    // Row 0 has the first 5 characters
    try std.testing.expect(grid.viewport.items[0].cell(0).character == '1');
    // The wrapped row should be marked non-canonical
    try std.testing.expect(!grid.viewport.items[1].is_canonical);
}

test "zeg server panes grid DECAWM 关闭时右边界字符被丢弃" {
    var grid = try Grid.init(std.testing.allocator, 5, 3);
    defer grid.deinit();

    // `CSI ? 7 l` disables autowrap.
    grid.processString("\x1b[?7l");
    try std.testing.expect(!grid.auto_wrap);
    grid.writeString("12345"); // fills the row exactly, cursor now at col 5
    grid.writeString("6"); // cannot fit: dropped, no wrap
    try std.testing.expectEqual(@as(usize, 5), grid.cursor.x);
    try std.testing.expectEqual(@as(usize, 0), grid.cursor.y);
    try std.testing.expect(grid.viewport.items[0].cell(4).character == '5');

    // Re-enabling restores wrapping.
    grid.processString("\x1b[?7h");
    grid.writeString("7");
    try std.testing.expectEqual(@as(usize, 1), grid.cursor.x);
    try std.testing.expectEqual(@as(usize, 1), grid.cursor.y);
}

test "zeg server panes grid 2026 同步输出标志" {
    var grid = try Grid.init(std.testing.allocator, 10, 3);
    defer grid.deinit();

    grid.processString("\x1b[?2026h");
    try std.testing.expect(grid.sync_output);
    grid.processString("\x1b[?2026l");
    try std.testing.expect(!grid.sync_output);
}

test "zeg server panes grid 私有序列不误当 DECRC" {
    var grid = try Grid.init(std.testing.allocator, 10, 3);
    defer grid.deinit();

    // Move the cursor, then send the Kitty keyboard protocol sequence. It must
    // be ignored and must NOT restore the cursor.
    grid.processString("\x1b[3;5H");
    try std.testing.expectEqual(@as(usize, 2), grid.cursor.y);
    try std.testing.expectEqual(@as(usize, 4), grid.cursor.x);
    grid.processString("\x1b[>7u\x1b[?u");
    try std.testing.expectEqual(@as(usize, 2), grid.cursor.y);
    try std.testing.expectEqual(@as(usize, 4), grid.cursor.x);
}

test "zeg server panes grid DCS 终止后继续输出并回复终端查询" {
    var grid = try Grid.init(std.testing.allocator, 20, 5);
    defer grid.deinit();

    // A DCS sequence terminated by ST must not swallow the rest of the
    // stream. Plain `vi` starts with `ESC P zz ESC \`; leaving the parser in
    // DCS state made the whole UI blank and unresponsive.
    grid.processString("\x1bPzz\x1b\\abc");
    try std.testing.expectEqual(@as(u21, 'a'), grid.viewport.items[0].cell(0).character);
    try std.testing.expectEqual(@as(u21, 'b'), grid.viewport.items[0].cell(1).character);
    try std.testing.expectEqual(@as(u21, 'c'), grid.viewport.items[0].cell(2).character);

    // Cursor position report (`CSI 6 n`).
    grid.processString("\x1b[3;5H\x1b[6n");
    {
        const response = grid.takeResponses() orelse return error.TestUnexpectedResult;
        defer std.testing.allocator.free(response);
        try std.testing.expectEqualStrings("\x1b[3;5R", response);
    }

    // Primary and secondary device attributes.
    grid.processString("\x1b[c");
    {
        const response = grid.takeResponses() orelse return error.TestUnexpectedResult;
        defer std.testing.allocator.free(response);
        try std.testing.expectEqualStrings("\x1b[?1;2c", response);
    }
    grid.processString("\x1b[>c");
    {
        const response = grid.takeResponses() orelse return error.TestUnexpectedResult;
        defer std.testing.allocator.free(response);
        try std.testing.expectEqualStrings("\x1b[>0;95;0c", response);
    }

    // OSC colour query, BEL-terminated like `vi` sends it.
    grid.processString("\x1b]11;?\x07");
    {
        const response = grid.takeResponses() orelse return error.TestUnexpectedResult;
        defer std.testing.allocator.free(response);
        try std.testing.expectEqualStrings("\x1b]11;rgb:0000/0000/0000\x1b\\", response);
    }
}

test "zeg server panes grid OSC ST 终止与 APC 终止" {
    var grid = try Grid.init(std.testing.allocator, 10, 3);
    defer grid.deinit();

    // OSC terminated by ESC \ (ST), used by many TUI apps.
    grid.processString("\x1b]11;?\x1b\\");
    {
        const response = grid.takeResponses() orelse return error.TestUnexpectedResult;
        defer std.testing.allocator.free(response);
        try std.testing.expectEqualStrings("\x1b]11;rgb:0000/0000/0000\x1b\\", response);
    }

    // APC/PM/SOS must also end at ST instead of swallowing the stream.
    grid.processString("\x1b_apc-payload\x1b\\ok");
    try std.testing.expectEqual(@as(u21, 'o'), grid.viewport.items[0].cell(0).character);
    try std.testing.expectEqual(@as(u21, 'k'), grid.viewport.items[0].cell(1).character);
}

test "zeg server panes grid OSC52 剪贴板" {
    var grid = try Grid.init(std.testing.allocator, 10, 3);
    defer grid.deinit();

    // "hello" in base64 is aGVsbG8=.
    grid.processString("\x1b]52;c;aGVsbG8=\x07");
    try std.testing.expect(grid.pending_clipboard_update != null);
    try std.testing.expectEqualStrings("hello", grid.pending_clipboard_update.?);

    // A query (`?`) must not overwrite the pending value.
    grid.processString("\x1b]52;c;?\x07");
    try std.testing.expectEqualStrings("hello", grid.pending_clipboard_update.?);

    // A second update replaces the first.
    grid.processString("\x1b]52;c;d29ybGQ=\x07"); // "world"
    try std.testing.expectEqualStrings("world", grid.pending_clipboard_update.?);
}

test "zeg server panes grid OSC5522 下载请求" {
    var grid = try Grid.init(std.testing.allocator, 10, 3);
    defer grid.deinit();

    // "/tmp/a.txt" in base64.
    grid.processString("\x1b]5522;zeg-download;L3RtcC9hLnR4dA==\x07");
    try std.testing.expect(grid.pending_download_request != null);
    try std.testing.expectEqualStrings("/tmp/a.txt", grid.pending_download_request.?);

    // A relative path is rejected and leaves the pending request unchanged.
    grid.processString("\x1b]5522;zeg-download;YS50eHQ=\x07"); // "a.txt"
    try std.testing.expectEqualStrings("/tmp/a.txt", grid.pending_download_request.?);
}

test "zeg server panes grid UTF-8 解码与宽字符" {
    var grid = try Grid.init(std.testing.allocator, 10, 5);
    defer grid.deinit();

    grid.processString("中");
    try std.testing.expectEqual(@as(usize, 2), grid.cursor.x);
    try std.testing.expectEqual(@as(usize, 0), grid.cursor.y);

    const c0 = grid.viewport.items[0].cell(0);
    try std.testing.expect(c0.character == '中');
    try std.testing.expectEqual(@as(u8, 2), c0.width);

    const c1 = grid.viewport.items[0].cell(1);
    try std.testing.expectEqual(@as(u8, 0), c1.width);
    try std.testing.expect(c1.character == ' ');

    grid.writeCharacter('A');
    try std.testing.expectEqual(@as(usize, 3), grid.cursor.x);
    try std.testing.expect(grid.viewport.items[0].cell(2).character == 'A');
}

test "zeg server panes grid 宽字符自动换行" {
    var grid = try Grid.init(std.testing.allocator, 4, 3);
    defer grid.deinit();

    grid.writeString("一二");
    try std.testing.expectEqual(@as(usize, 4), grid.cursor.x);
    try std.testing.expectEqual(@as(usize, 0), grid.cursor.y);

    grid.writeString("三");
    try std.testing.expectEqual(@as(usize, 2), grid.cursor.x);
    try std.testing.expectEqual(@as(usize, 1), grid.cursor.y);
}

test "zeg server panes grid writeString UTF-8 直接写入" {
    var grid = try Grid.init(std.testing.allocator, 20, 5);
    defer grid.deinit();

    grid.writeString("你好世界");
    try std.testing.expectEqual(@as(usize, 8), grid.cursor.x);
    try std.testing.expectEqual(@as(usize, 0), grid.cursor.y);

    const c0 = grid.viewport.items[0].cell(0);
    try std.testing.expect(c0.character == '你');
    try std.testing.expectEqual(@as(u8, 2), c0.width);

    const c1 = grid.viewport.items[0].cell(1);
    try std.testing.expectEqual(@as(u8, 0), c1.width);

    grid.writeString("a中b");
    try std.testing.expectEqual(@as(usize, 12), grid.cursor.x);
}

test "zeg server panes grid 光标后退跳过宽字符填充格" {
    var grid = try Grid.init(std.testing.allocator, 10, 3);
    defer grid.deinit();

    // 中(w=2) at 0, filler at 1, A(w=1) at 2, cursor=3
    grid.processString("中A");

    // First back: 3→2 (A, width=1, no skip — cursorBackward no longer skips)
    grid.cursorBackward(1);
    try std.testing.expectEqual(@as(usize, 2), grid.cursor.x);

    // Second back: 2→1 (filler, width=0) — cursor allowed to land on filler
    // per VT100 standard. writeCharacter handles backing up before write.
    grid.cursorBackward(1);
    try std.testing.expectEqual(@as(usize, 1), grid.cursor.x);
    try std.testing.expectEqual(@as(u8, 0), grid.viewport.items[0].cell(1).width);
}

test "zeg server panes grid 光标前进跳过宽字符填充格" {
    var grid = try Grid.init(std.testing.allocator, 10, 3);
    defer grid.deinit();

    grid.processString("中A"); // 中 at 0, filler at 1, A at 2
    grid.setCursor(0, 0);

    // cursorForward(1): 0→1 (lands on filler — VT100 standard, no skipping).
    // writeCharacter then backs up from filler before writing.
    grid.cursorForward(1);
    try std.testing.expectEqual(@as(usize, 1), grid.cursor.x);
    try std.testing.expectEqual(@as(u8, 0), grid.viewport.items[0].cell(1).width);
    // Writing from filler backs up to 0 and overwrites 中
    grid.writeCharacter('X');
    try std.testing.expectEqual(@as(usize, 1), grid.cursor.x);
    try std.testing.expect(grid.viewport.items[0].cell(0).character == 'X');
}

test "zeg server panes grid writeCharacter从填充格回退覆盖宽字符" {
    var grid = try Grid.init(std.testing.allocator, 10, 3);
    defer grid.deinit();

    grid.processString("中A"); // 中(w=2) at 0, filler at 1, A(w=1) at 2
    grid.setCursor(1, 0); // land on filler

    // writeCharacter should back up to 0 and overwrite 中
    grid.writeCharacter('X');
    // After write: cursor advances by 1
    try std.testing.expectEqual(@as(usize, 1), grid.cursor.x);
    try std.testing.expect(grid.viewport.items[0].cell(0).character == 'X');
    try std.testing.expectEqual(@as(u8, 1), grid.viewport.items[0].cell(0).width);
}

test "zeg server panes grid 窄字符覆盖宽字符清理填充格" {
    var grid = try Grid.init(std.testing.allocator, 10, 3);
    defer grid.deinit();

    grid.processString("中B"); // 中(w=2) at 0, filler at 1, B(w=1) at 2
    grid.setCursor(0, 0); // land on 中

    // Write a narrow char over the wide char — orphaned filler at 1 must be cleared
    grid.writeCharacter('X');
    try std.testing.expectEqual(@as(usize, 1), grid.cursor.x);
    try std.testing.expect(grid.viewport.items[0].cell(0).character == 'X');
    try std.testing.expectEqual(@as(u8, 1), grid.viewport.items[0].cell(0).width);
    // Filler at position 1 must be cleared to width=1
    try std.testing.expectEqual(@as(u8, 1), grid.viewport.items[0].cell(1).width);
    try std.testing.expect(grid.viewport.items[0].cell(1).character == ' ');
    // Existing char at position 2 (B) must be unchanged
    try std.testing.expect(grid.viewport.items[0].cell(2).character == 'B');
}

test "zeg server panes grid 光标跳过宽字符填充格" {
    var grid = try Grid.init(std.testing.allocator, 10, 3);
    defer grid.deinit();

    grid.processString("AB中C"); // A(0) B(1) 中(2-3, filler=3) C(4)
    try std.testing.expectEqual(@as(usize, 5), grid.cursor.x);

    // cursorBackward: 5→4(C), 4→3(filler) — no longer skips, lands on filler
    grid.cursorBackward(1);
    try std.testing.expectEqual(@as(usize, 4), grid.cursor.x);
    grid.cursorBackward(1);
    try std.testing.expectEqual(@as(usize, 3), grid.cursor.x); // on filler
    try std.testing.expectEqual(@as(u8, 0), grid.viewport.items[0].cell(3).width);

    // cursorBackward again: from 3 (filler) → land on 2 (中)
    grid.cursorBackward(1);
    try std.testing.expect(grid.viewport.items[0].cell(grid.cursor.x).character == '中');
    try std.testing.expectEqual(@as(usize, 2), grid.cursor.x);

    // cursorBackward: 2→1 (B)
    grid.cursorBackward(1);
    try std.testing.expectEqual(@as(usize, 1), grid.cursor.x);
    try std.testing.expect(grid.viewport.items[0].cell(1).character == 'B');

    // Forward: 1→2(中), 2→3(filler), 3→4(C)
    grid.cursorForward(1);
    try std.testing.expectEqual(@as(usize, 2), grid.cursor.x);
    grid.cursorForward(1);
    try std.testing.expectEqual(@as(usize, 3), grid.cursor.x); // on filler
    grid.cursorForward(1);
    try std.testing.expectEqual(@as(usize, 4), grid.cursor.x);
    try std.testing.expect(grid.viewport.items[0].cell(4).character == 'C');
}

test "zeg server panes grid 写入覆盖宽字符填充格" {
    var grid = try Grid.init(std.testing.allocator, 10, 3);
    defer grid.deinit();

    grid.processString("A中"); // A(0), 中(1-2, filler at 2), cursor=3

    // cursorBackward: 3→2 (lands on filler — no longer skips)
    grid.cursorBackward(1);
    try std.testing.expectEqual(@as(usize, 2), grid.cursor.x); // filler at 2 has w=0
    try std.testing.expectEqual(@as(u8, 0), grid.viewport.items[0].cell(2).width);

    // writeCharacter from filler backs up to 1 (中) and overwrites
    grid.writeCharacter('Z');
    try std.testing.expectEqual(@as(usize, 2), grid.cursor.x);
    try std.testing.expect(grid.viewport.items[0].cell(1).character == 'Z');

    // cursorForward: 2→3
    grid.cursorForward(1);
    try std.testing.expectEqual(@as(usize, 3), grid.cursor.x);

    // writeCharacter at position 3 (empty)
    grid.writeCharacter('Y');
    try std.testing.expectEqual(@as(usize, 4), grid.cursor.x);
    try std.testing.expect(grid.viewport.items[0].cell(3).character == 'Y');
}

test "zeg server panes grid deleteCharacters从填充格回退" {
    var grid = try Grid.init(std.testing.allocator, 10, 3);
    defer grid.deinit();

    grid.processString("中A"); // 中(w=2) at 0, filler at 1, A(w=1) at 2
    grid.setCursor(1, 0); // on filler

    // deleteCharacters backs up to 0, shift by 1: pos 0 gets filler, 'A' moves to pos 1
    grid.deleteCharacters(1);
    const r0 = grid.viewport.items[0];
    try std.testing.expect(r0.cell(1).character == 'A');
    try std.testing.expect(r0.cell(0).character == ' '); // filler moved into pos 0
}

test "zeg server panes grid charWidth 零宽组合字符" {
    // Combining Diacritical Mark (U+0301 = combining acute accent) is width 0.
    // The combining character IS stored in the cell (at width 0), but cursor
    // does NOT advance — it overlays the previous character in a real terminal.
    var grid = try Grid.init(std.testing.allocator, 10, 3);
    defer grid.deinit();

    grid.writeCharacter(0x0301); // combining acute accent
    try std.testing.expectEqual(@as(usize, 0), grid.cursor.x); // width 0, no advance
    const c0 = grid.viewport.items[0].cell(0);
    try std.testing.expect(c0.character == 0x0301); // stored in the grid
    try std.testing.expectEqual(@as(u8, 0), c0.width);
}

test "zeg server panes grid charWidth 格式控制字符" {
    // Zero Width Space (U+200B) is width 0
    var grid = try Grid.init(std.testing.allocator, 10, 3);
    defer grid.deinit();

    grid.writeCharacter(0x200B);
    try std.testing.expectEqual(@as(usize, 0), grid.cursor.x); // no advance

    // ZWNJ (U+200C) is width 0
    grid.writeCharacter(0x200C);
    try std.testing.expectEqual(@as(usize, 0), grid.cursor.x);

    // ZWJ (U+200D) is width 0
    grid.writeCharacter(0x200D);
    try std.testing.expectEqual(@as(usize, 0), grid.cursor.x);

    // LRM (U+200E) is width 0
    grid.writeCharacter(0x200E);
    try std.testing.expectEqual(@as(usize, 0), grid.cursor.x);
}

test "zeg server panes grid charWidth 变体选择器零宽" {
    // Variation Selector U+FE00 is width 0 — stored in cell, cursor doesn't advance
    var grid = try Grid.init(std.testing.allocator, 10, 3);
    defer grid.deinit();

    grid.writeCharacter(0xFE00);
    try std.testing.expectEqual(@as(usize, 0), grid.cursor.x);
    try std.testing.expectEqual(@as(u8, 0), grid.viewport.items[0].cell(0).width);

    // Variation Selector Supplement U+E0100 is width 0
    grid.writeCharacter(0xE0100);
    try std.testing.expectEqual(@as(usize, 0), grid.cursor.x);
    try std.testing.expectEqual(@as(u8, 0), grid.viewport.items[0].cell(0).width);
}

test "zeg server panes grid charWidth CJK标点宽字符" {
    // Fullwidth comma U+FF0C = 2 cells
    var grid = try Grid.init(std.testing.allocator, 10, 3);
    defer grid.deinit();

    grid.writeCharacter(0xFF0C); // FULLWIDTH COMMA (，)
    try std.testing.expectEqual(@as(usize, 2), grid.cursor.x);
    try std.testing.expectEqual(@as(u8, 2), grid.viewport.items[0].cell(0).width);
    try std.testing.expectEqual(@as(u8, 0), grid.viewport.items[0].cell(1).width);
}

test "zeg server panes grid charWidth 韩文填充元宽字符" {
    // Hangul Jungseong Filler U+1160 = EAW=W → width 2
    // Previously missing from wide ranges, now correctly detected as width 2.
    var grid = try Grid.init(std.testing.allocator, 10, 3);
    defer grid.deinit();

    grid.writeCharacter(0x1160);
    try std.testing.expectEqual(@as(usize, 2), grid.cursor.x);
    try std.testing.expectEqual(@as(u8, 2), grid.viewport.items[0].cell(0).width);
    try std.testing.expectEqual(@as(u8, 0), grid.viewport.items[0].cell(1).width);
}

test "zeg server panes grid charWidth 韩文终声元宽字符" {
    // Hangul Jongseong Kiyeok U+11A8 = EAW=W → width 2
    var grid = try Grid.init(std.testing.allocator, 10, 3);
    defer grid.deinit();

    grid.writeCharacter(0x11A8);
    try std.testing.expectEqual(@as(usize, 2), grid.cursor.x);
    try std.testing.expectEqual(@as(u8, 2), grid.viewport.items[0].cell(0).width);
}

test "zeg server panes grid charWidth 组合音符零行进" {
    // Write 'A' then a combining diacritic — the diacritic should not advance the cursor.
    // In a real terminal, the combining mark renders on top of the base character.
    var grid = try Grid.init(std.testing.allocator, 10, 3);
    defer grid.deinit();

    grid.writeCharacter('A');
    try std.testing.expectEqual(@as(usize, 1), grid.cursor.x);
    try std.testing.expectEqual(@as(u8, 1), grid.viewport.items[0].cell(0).width);

    grid.writeCharacter(0x0308); // combining diaeresis (¨)
    // Cursor stays at 1 — combining mark is width 0, no advance
    try std.testing.expectEqual(@as(usize, 1), grid.cursor.x);
}

test "zeg server panes grid 不可打印字符替换为白框" {
    var grid = try Grid.init(std.testing.allocator, 10, 3);
    defer grid.deinit();

    // Surrogate U+D800 → should be replaced with □ (U+25A1, width 2)
    grid.writeCharacter(0xD800);
    try std.testing.expectEqual(@as(usize, 2), grid.cursor.x);
    try std.testing.expectEqual(@as(u21, 0x25A1), grid.viewport.items[0].cell(0).character);
    try std.testing.expectEqual(@as(u8, 2), grid.viewport.items[0].cell(0).width);
    try std.testing.expectEqual(@as(u8, 0), grid.viewport.items[0].cell(1).width);
}

test "zeg server panes grid 非字符替换为白框" {
    var grid = try Grid.init(std.testing.allocator, 10, 3);
    defer grid.deinit();

    // Noncharacter U+FFFF → should be replaced with □ (U+25A1, width 2)
    grid.writeCharacter(0xFFFF);
    try std.testing.expectEqual(@as(usize, 2), grid.cursor.x);
    try std.testing.expectEqual(@as(u21, 0x25A1), grid.viewport.items[0].cell(0).character);
    try std.testing.expectEqual(@as(u8, 2), grid.viewport.items[0].cell(0).width);
}

test "zeg server panes grid 非字符FDDO替换为白框" {
    // Noncharacter U+FDD0 → replaced with □
    var grid = try Grid.init(std.testing.allocator, 10, 3);
    defer grid.deinit();
    grid.writeCharacter(0xFDD0);
    try std.testing.expectEqual(@as(usize, 2), grid.cursor.x);
    try std.testing.expectEqual(@as(u21, 0x25A1), grid.viewport.items[0].cell(0).character);
}

test "zeg server panes grid 有效字符通过不被替换" {
    var grid = try Grid.init(std.testing.allocator, 10, 3);
    defer grid.deinit();

    // U+25A1 □ WHITE SQUARE itself — NOT unprintable, should pass through at width 1
    grid.writeCharacter(0x25A1);
    // Geometric Shapes → EAW=N, width 1
    try std.testing.expectEqual(@as(usize, 1), grid.cursor.x);
    try std.testing.expectEqual(@as(u21, 0x25A1), grid.viewport.items[0].cell(0).character);
    try std.testing.expectEqual(@as(u8, 1), grid.viewport.items[0].cell(0).width);

    // CJK char — not unprintable
    grid.writeCharacter(0x4E2D); // 中
    try std.testing.expectEqual(@as(usize, 3), grid.cursor.x);
    try std.testing.expectEqual(@as(u21, 0x4E2D), grid.viewport.items[0].cell(1).character);
}

test "zeg server panes grid charWidth 表情符号皮肤修饰符零宽" {
    // Emoji skin tone modifier U+1F3FB is width 0 (combining)
    var grid = try Grid.init(std.testing.allocator, 10, 3);
    defer grid.deinit();

    grid.writeCharacter(0x1F3FB);
    try std.testing.expectEqual(@as(usize, 0), grid.cursor.x);
}

test "zeg server panes grid SMP非零宽通过" {
    // U+1F600 GRINNING FACE (emoji) — SMP, width 2
    var grid = try Grid.init(std.testing.allocator, 10, 3);
    defer grid.deinit();

    grid.writeCharacter(0x1F600);
    try std.testing.expectEqual(@as(usize, 2), grid.cursor.x);
    try std.testing.expectEqual(@as(u8, 2), grid.viewport.items[0].cell(0).width);
    try std.testing.expectEqual(@as(u8, 0), grid.viewport.items[0].cell(1).width);
}

test "zeg server panes grid 国旗 emoji 占两格无边距" {
    // 🇬🇧 = U+1F1EC U+1F1E7 (two Regional Indicator Symbols). Each indicator
    // is one cell wide, so the flag occupies exactly two cells; treating each
    // as 2 cells used to leave a stray blank after the glyph and filler cells
    // behind after deletion.
    var grid = try Grid.init(std.testing.allocator, 10, 3);
    defer grid.deinit();

    grid.writeString("🇬🇧");
    try std.testing.expectEqual(@as(usize, 2), grid.cursor.x);
    try std.testing.expectEqual(@as(u8, 1), grid.viewport.items[0].cell(0).width);
    try std.testing.expectEqual(@as(u21, 0x1F1EC), grid.viewport.items[0].cell(0).character);
    try std.testing.expectEqual(@as(u8, 1), grid.viewport.items[0].cell(1).width);
    try std.testing.expectEqual(@as(u21, 0x1F1E7), grid.viewport.items[0].cell(1).character);
    // Cell 2 is ordinary padding, not a width-0 half of a wide character.
    try std.testing.expectEqual(@as(u8, 1), grid.viewport.items[0].cell(2).width);

    // Overwriting/erasing the flag leaves plain one-cell spaces (no width-0
    // half cells to become the stray "garbled" character after deletion).
    grid.cursor.x = 0;
    grid.writeCharacter(' ');
    grid.writeCharacter(' ');
    try std.testing.expectEqual(@as(usize, 2), grid.cursor.x);
    try std.testing.expectEqual(@as(u8, 1), grid.viewport.items[0].cell(0).width);
    try std.testing.expectEqual(@as(u8, 1), grid.viewport.items[0].cell(1).width);
    try std.testing.expectEqual(@as(u21, ' '), grid.viewport.items[0].cell(0).character);
    try std.testing.expectEqual(@as(u21, ' '), grid.viewport.items[0].cell(1).character);
}

test "zeg server panes grid charWidth 格式标签零宽" {
    // Tags block U+E0020 (deprecated format tags) is width 0
    var grid = try Grid.init(std.testing.allocator, 10, 3);
    defer grid.deinit();

    grid.writeCharacter(0xE0020);
    try std.testing.expectEqual(@as(usize, 0), grid.cursor.x);
}

test "zeg server panes grid 你好🀄️国连续写入不覆盖" {
    // Four characters input one by one:
    //   你(U+4F60 w=2) 好(U+597D w=2) 🀄(U+1F004 w=2) ️(U+FE0F w=0 VS16) 国(U+56FD w=2)
    // Each occupies correct positions without overwriting prior characters.
    var grid = try Grid.init(std.testing.allocator, 20, 3);
    defer grid.deinit();

    grid.writeCharacter(0x4F60); // 你
    try std.testing.expectEqual(@as(u21, 0x4F60), grid.viewport.items[0].cell(0).character);
    try std.testing.expectEqual(@as(u8, 2), grid.viewport.items[0].cell(0).width);

    grid.writeCharacter(0x597D); // 好
    try std.testing.expectEqual(@as(u21, 0x597D), grid.viewport.items[0].cell(2).character);
    try std.testing.expectEqual(@as(u8, 2), grid.viewport.items[0].cell(2).width);

    grid.writeCharacter(0x1F004); // 🀄
    try std.testing.expectEqual(@as(u21, 0x1F004), grid.viewport.items[0].cell(4).character);
    try std.testing.expectEqual(@as(u8, 2), grid.viewport.items[0].cell(4).width);
    // Verify 好 at pos 2 is NOT overwritten
    try std.testing.expectEqual(@as(u21, 0x597D), grid.viewport.items[0].cell(2).character);

    grid.writeCharacter(0xFE0F); // VS16 (emoji variation selector, w=0)
    try std.testing.expectEqual(@as(u8, 0), grid.viewport.items[0].cell(6).width);
    try std.testing.expectEqual(@as(u21, 0xFE0F), grid.viewport.items[0].cell(6).character);

    grid.writeCharacter(0x56FD); // 国
    try std.testing.expectEqual(@as(u21, 0x56FD), grid.viewport.items[0].cell(6).character);
    try std.testing.expectEqual(@as(u8, 2), grid.viewport.items[0].cell(6).width);
    // 🀄 at pos 4 must survive
    try std.testing.expectEqual(@as(u21, 0x1F004), grid.viewport.items[0].cell(4).character);
    // 好 at pos 2 must survive
    try std.testing.expectEqual(@as(u21, 0x597D), grid.viewport.items[0].cell(2).character);
    // 你 at pos 0 must survive
    try std.testing.expectEqual(@as(u21, 0x4F60), grid.viewport.items[0].cell(0).character);
    // Cursor should be at 8 (after 四个宽字符: 0+2+2+2+2=8)
    try std.testing.expectEqual(@as(usize, 8), grid.cursor.x);
}

test "zeg server panes grid getFullText 修剪尾部空行并补换行" {
    var grid = try Grid.init(std.testing.allocator, 20, 3);
    defer grid.deinit();

    grid.writeCharacter('h');
    grid.writeCharacter('i');
    const text = try grid.getFullText(std.testing.allocator, 100);
    defer std.testing.allocator.free(text);

    // Only the two written cells are kept (blank tail trimmed) and a newline
    // is appended so a resumed shell prompt starts on its own line.
    try std.testing.expectEqualStrings("hi\n", text);
}

test "zeg server panes grid restoreText 保持列对齐且光标在内容之后" {
    var grid = try Grid.init(std.testing.allocator, 20, 4);
    defer grid.deinit();

    // 3 rows (the trailing newline must not create a 4th blank row). They fit,
    // so all go to the viewport and the cursor lands on the first free row.
    grid.restoreText("hello\n  indented\nworld\n");

    try std.testing.expectEqual(@as(usize, 0), grid.lines_above.items.len);
    try std.testing.expectEqual(@as(u21, 'h'), grid.viewport.items[0].cell(0).character);

    // Leading spaces preserved => original column alignment.
    try std.testing.expectEqual(@as(u21, ' '), grid.viewport.items[1].cell(0).character);
    try std.testing.expectEqual(@as(u21, 'i'), grid.viewport.items[1].cell(2).character);
    try std.testing.expectEqual(@as(u21, 'w'), grid.viewport.items[2].cell(0).character);

    // Cursor sits on the row after the restored content (no extra blank rows
    // pushed in front of the prompt).
    try std.testing.expectEqual(@as(usize, 0), grid.cursor.x);
    try std.testing.expectEqual(@as(usize, 3), grid.cursor.y);
}

test "zeg server panes grid restoreText 超出视口时溢出到 scrollback" {
    var grid = try Grid.init(std.testing.allocator, 20, 3);
    defer grid.deinit();

    grid.restoreText("one\ntwo\nthree\nfour\n");

    // rows - 1 = 2 visible rows, the rest scroll into history.
    try std.testing.expectEqual(@as(usize, 2), grid.lines_above.items.len);
    try std.testing.expectEqual(@as(u21, 'o'), grid.lines_above.items[0].cell(0).character);
    try std.testing.expectEqual(@as(u21, 't'), grid.viewport.items[0].cell(0).character);
    try std.testing.expectEqual(@as(u21, 'f'), grid.viewport.items[1].cell(0).character);
    try std.testing.expectEqual(@as(usize, 2), grid.cursor.y);
}

test "zeg server panes grid getFullText 宽字符不产生多余空格" {
    var grid = try Grid.init(std.testing.allocator, 20, 2);
    defer grid.deinit();

    grid.writeCharacter('年'); // width 2 + filler cell
    grid.writeCharacter(' '); // the single space that was actually printed
    grid.writeCharacter('x');

    const text = try grid.getFullText(std.testing.allocator, 100);
    defer std.testing.allocator.free(text);

    // The filler cell must not be serialized as an extra space.
    try std.testing.expectEqualStrings("年 x\n", text);
}

test "zeg server panes grid getFullText 空行保留且往返不增长" {
    var grid = try Grid.init(std.testing.allocator, 20, 6);
    defer grid.deinit();

    grid.restoreText("a\n\nb\n");
    const t1 = try grid.getFullText(std.testing.allocator, 100);
    defer std.testing.allocator.free(t1);
    try std.testing.expectEqualStrings("a\n\nb\n", t1);

    // Save/restore/再 save 必须稳定，不能在末尾累积空行。
    grid.restoreText(t1);
    const t2 = try grid.getFullText(std.testing.allocator, 100);
    defer std.testing.allocator.free(t2);
    try std.testing.expectEqualStrings("a\n\nb\n", t2);
}

test "zeg server panes grid getResurrectText 去掉末尾提示符行" {
    var grid = try Grid.init(std.testing.allocator, 20, 6);
    defer grid.deinit();

    grid.restoreText("out1\nout2\nprompt$ ");

    const full = try grid.getFullText(std.testing.allocator, 100);
    defer std.testing.allocator.free(full);
    try std.testing.expectEqualStrings("out1\nout2\nprompt$\n", full);

    const res = try grid.getResurrectText(std.testing.allocator, 100);
    defer std.testing.allocator.free(res);
    try std.testing.expectEqualStrings("out1\nout2\n", res);
}

test "zeg server panes grid getResurrectText 往返稳定不重复提示符" {
    var grid = try Grid.init(std.testing.allocator, 20, 8);
    defer grid.deinit();

    // Original: output, a blank line, then the shell prompt.
    grid.restoreText("a\n\nb\nprompt$");
    const s1 = try grid.getResurrectText(std.testing.allocator, 100);
    defer std.testing.allocator.free(s1);
    try std.testing.expectEqualStrings("a\n\nb\n", s1);

    // Restore the saved content and let the fresh shell print a prompt again.
    grid.restoreText("a\n\nb\nprompt2$");
    const s2 = try grid.getResurrectText(std.testing.allocator, 100);
    defer std.testing.allocator.free(s2);
    try std.testing.expectEqualStrings("a\n\nb\n", s2);
}

test "zeg server panes grid OSC7 更新 pane cwd" {
    var grid = try Grid.init(std.testing.allocator, 80, 24);
    defer grid.deinit();
    try std.testing.expect(grid.cwd == null);

    grid.processString("\x1b]7;file://localhost/tmp/my%20dir\x07");
    try std.testing.expectEqualStrings("/tmp/my dir", grid.cwd.?);

    // A later report replaces the stored cwd (shell `cd`).
    grid.processString("\x1b]7;file:///Users/u\x07");
    try std.testing.expectEqualStrings("/Users/u", grid.cwd.?);
}

// ---------------------------------------------------------------------------
// Scroll region (DECSTBM) behaviour: full-screen apps (vim, nano, less) scroll
// by setting margins and feeding LF at the bottom margin. Rows scrolled out of
// the *text area* must shift, and only a region anchored at row 0 may reach the
// scrollback. Regressions here showed up as "only the last line changes" in
// vim/nano.
// ---------------------------------------------------------------------------

/// Fill `rows` viewport lines with `P<n>` markers, one per row.
fn fillTestRows(g: *Grid, rows: usize) !void {
    var i: usize = 0;
    var buf: [32]u8 = undefined;
    while (i < rows) : (i += 1) {
        const seq = try std.fmt.bufPrint(&buf, "\x1b[{d};1HP{d}", .{ i + 1, i });
        g.processString(seq);
    }
}

/// Text of viewport row `idx` (trailing blanks trimmed).
fn testRowText(g: *const Grid, allocator: std.mem.Allocator, idx: usize) ![]u8 {
    if (idx >= g.viewport.items.len) return error.OutOfBounds;
    return g.rowPlainText(allocator, &g.viewport.items[idx]);
}

test "zeg server panes grid DECSTBM 尾部留行的滚动区域单行滚动" {
    // 6 rows; the region stops at row 5 like vim/nano leave the status line out.
    var g = try Grid.init(std.testing.allocator, 10, 6);
    defer g.deinit();

    g.processString("\x1b[?1049h"); // alt screen: the usual full-screen app mode
    try fillTestRows(&g, 5);
    g.processString("\x1b[6;1HP5"); // row 6 is outside the region (status line)
    g.processString("\x1b[1;5r"); // scroll region = rows 1..5
    try std.testing.expectEqual(@as(usize, 0), g.scroll_region_top);
    try std.testing.expectEqual(@as(usize, 4), g.scroll_region_bottom);

    g.processString("\x1b[5;1H\r\n"); // LF on the bottom margin scrolls the region

    const expected = [_][]const u8{ "P1", "P2", "P3", "P4", "", "P5" };
    for (expected, 0..) |want, i| {
        const got = try testRowText(&g, std.testing.allocator, i);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(want, got);
    }
    // The alternate screen never feeds the multiplexer scrollback.
    try std.testing.expectEqual(@as(usize, 0), g.lines_above.items.len);
}

test "zeg server panes grid DECSTBM 参数缺省为屏幕边界" {
    var g = try Grid.init(std.testing.allocator, 10, 6);
    defer g.deinit();

    // `CSI 1;5r` keeps 5 as the bottom margin (it must not be widened to the
    // screen height); `CSI 2;2r` is degenerate and is ignored; a bare `CSI r`
    // resets to the full screen.
    g.processString("\x1b[1;5r");
    try std.testing.expectEqual(@as(usize, 0), g.scroll_region_top);
    try std.testing.expectEqual(@as(usize, 4), g.scroll_region_bottom);

    g.processString("\x1b[2;2r");
    try std.testing.expectEqual(@as(usize, 0), g.scroll_region_top);
    try std.testing.expectEqual(@as(usize, 4), g.scroll_region_bottom);

    g.processString("\x1b[r");
    try std.testing.expectEqual(@as(usize, 0), g.scroll_region_top);
    try std.testing.expectEqual(@as(usize, 5), g.scroll_region_bottom);
}

test "zeg server panes grid 顶部锚定的滚动区域进入滚动历史" {
    var g = try Grid.init(std.testing.allocator, 10, 6);
    defer g.deinit();
    try fillTestRows(&g, 6);

    // Full-screen region: scrolling at the bottom margin must feed scrollback.
    g.processString("\x1b[6;1H\r\n");

    try std.testing.expectEqual(@as(usize, 1), g.lines_above.items.len);
    const above = try g.rowPlainText(std.testing.allocator, &g.lines_above.items[0]);
    defer std.testing.allocator.free(above);
    try std.testing.expectEqualStrings("P0", above);

    const expected = [_][]const u8{ "P1", "P2", "P3", "P4", "P5", "" };
    for (expected, 0..) |want, i| {
        const got = try testRowText(&g, std.testing.allocator, i);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(want, got);
    }
}

test "zeg server panes grid 内部滚动区域不影响区域外行与滚动历史" {
    var g = try Grid.init(std.testing.allocator, 10, 6);
    defer g.deinit();
    try fillTestRows(&g, 6);

    // Inner region rows 3..5 (0-indexed 2..4); cursor at its bottom margin.
    g.processString("\x1b[3;5r");
    try std.testing.expectEqual(@as(usize, 2), g.scroll_region_top);
    try std.testing.expectEqual(@as(usize, 4), g.scroll_region_bottom);
    g.processString("\x1b[5;1H\r\n");

    const expected = [_][]const u8{ "P0", "P1", "P3", "P4", "", "P5" };
    for (expected, 0..) |want, i| {
        const got = try testRowText(&g, std.testing.allocator, i);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(want, got);
    }
    // An inner region is a repaint area, not real scrollback.
    try std.testing.expectEqual(@as(usize, 0), g.lines_above.items.len);
}

test "zeg server panes grid 滚动区域内的插入与删除行" {
    var g = try Grid.init(std.testing.allocator, 10, 6);
    defer g.deinit();
    try fillTestRows(&g, 6);

    // Region rows 2..4 (0-indexed 1..3); deleting the line at row 2 shifts only
    // the region and blanks its bottom margin.
    g.processString("\x1b[2;4r");
    g.processString("\x1b[2;1H\x1b[M");
    const after_delete = [_][]const u8{ "P0", "P2", "P3", "", "P4", "P5" };
    for (after_delete, 0..) |want, i| {
        const got = try testRowText(&g, std.testing.allocator, i);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(want, got);
    }

    // Inserting a line at the same row pushes the region content down and drops
    // the row past the bottom margin.
    g.processString("\x1b[2;1H\x1b[L");
    const after_insert = [_][]const u8{ "P0", "", "P2", "P3", "P4", "P5" };
    for (after_insert, 0..) |want, i| {
        const got = try testRowText(&g, std.testing.allocator, i);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(want, got);
    }
    try std.testing.expectEqual(@as(usize, 0), g.lines_above.items.len);
}

test "zeg server panes grid 畸形 CSI 参数不会溢出或越界" {
    var grid = try Grid.init(std.testing.allocator, 20, 8);
    defer grid.deinit();

    // Numeric parameter that overflows i32: it must saturate, not trap.
    grid.processString("\x1b[99999999999999A");
    try std.testing.expect(grid.cursor.y == 0);

    // Out-of-range mode / color bytes used to `@intCast` into u8.
    grid.processString("\x1b[300J");
    grid.processString("\x1b[300K");
    grid.processString("\x1b[38;2;300;0;0m");
    grid.processString("\x1b[48;5;999m");

    // Still usable afterwards.
    grid.processString("\r\x1b[2Kok");
    const text = try grid.getViewportText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "ok") != null);
}

test "zeg server panes grid 零行网格被拒绝" {
    try std.testing.expectError(error.InvalidSize, Grid.init(std.testing.allocator, 80, 0));
}
