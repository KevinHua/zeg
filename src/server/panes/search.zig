/// Search — text search within terminal pane scrollback.
///
/// Provides text matching and highlighting within pane content.

const std = @import("std");
const builtin = @import("builtin");
const terminal_character = @import("terminal_character.zig");
const TerminalCharacter = terminal_character.TerminalCharacter;
const grid_mod = @import("grid.zig");
const Grid = grid_mod.Grid;

// ---------------------------------------------------------------------------
// POSIX C regex API — extern declarations (macOS / Linux / BSD).
// ---------------------------------------------------------------------------

/// regex_t buffer sized generously to accommodate all POSIX implementations
/// (32 B on macOS, 64 B on glibc and musl). Fields are never accessed from
/// Zig — only passed by pointer to regcomp/regexec/regfree.
const regex_t = extern struct { buffer: [1024]u8 align(16) };
/// glibc keeps the ABI-compatible 32-bit `regoff_t` (`int`), while musl and
/// the BSDs use a pointer-sized one. Declaring the wrong width makes glibc
/// write 8 bytes into 16-byte slots, so the offsets read back come from the
/// adjacent fields (a match at 6..11 reads back as 47244640262).
const regmatch_t = if (builtin.os.tag == .linux and builtin.abi.isGnu())
    extern struct { rm_so: c_int, rm_eo: c_int }
else
    extern struct { rm_so: isize, rm_eo: isize };

// POSIX extended regex constants (same on macOS and Linux).
const REG_EXTENDED: c_int = 0x01;
const REG_ICASE: c_int = 0x02;
const REG_NOTBOL: c_int = 0x01;

extern "c" fn regcomp(preg: *regex_t, pattern: [*:0]const u8, cflags: c_int) c_int;
extern "c" fn regexec(preg: *const regex_t, string: [*]const u8, nmatch: usize, pmatch: [*]regmatch_t, eflags: c_int) c_int;
extern "c" fn regfree(preg: *regex_t) void;

/// A search match result.
pub const SearchResult = struct {
    /// 0-based line in viewport.
    line: usize,
    /// 0-based column where match starts.
    start_col: usize,
    /// Length of the match in characters.
    length: usize,

    pub fn eql(self: SearchResult, other: SearchResult) bool {
        return self.line == other.line and self.start_col == other.start_col and self.length == other.length;
    }
};

/// Search state for interactive search in a pane.
pub const SearchState = struct {
    allocator: std.mem.Allocator,
    query: []u8 = &[_]u8{},
    results: std.ArrayList(SearchResult),
    current_result: usize = 0,
    /// Whether a match is selected. false = no selection after initial confirm.
    selected: bool = false,
    active: bool = false,
    case_sensitive: bool = false,
    /// Enable POSIX extended regex search.
    regex: bool = false,
    /// Enable whole-word matching (mutually exclusive with regex).
    whole_word: bool = false,
    /// Whether the system POSIX regex API is available. Checked at init; if false,
    /// regex and whole_word options are disabled and search degrades to plain text.
    regex_available: bool = true,

    pub fn init(allocator: std.mem.Allocator) SearchState {
        return SearchState{
            .allocator = allocator,
            .results = .empty,
            .regex_available = checkRegexAvailable(),
        };
    }

    pub fn deinit(self: *SearchState) void {
        if (self.query.len > 0) self.allocator.free(self.query);
        self.results.deinit(self.allocator);
    }

    /// Set search query and run search. No match is selected initially.
    pub fn setQuery(self: *SearchState, query: []const u8, grid: *const Grid) !void {
        if (self.query.len > 0) self.allocator.free(self.query);
        self.query = try self.allocator.dupe(u8, query);
        self.results.clearRetainingCapacity();
        self.current_result = 0;
        self.selected = false;
        self.active = true;
        self.runSearch(grid);
    }

    /// Re-run search with the current query (e.g. after toggling options).
    /// Resets selection to none.
    pub fn reRunSearch(self: *SearchState, grid: *const Grid) void {
        if (self.query.len == 0) return;
        self.results.clearRetainingCapacity();
        self.current_result = 0;
        self.selected = false;
        self.active = true;
        self.runSearch(grid);
    }

    /// Find all matches.
    fn runSearch(self: *SearchState, grid: *const Grid) void {
        if (self.query.len == 0) return;
        self.results.clearRetainingCapacity();

        if (self.regex) {
            if (self.regex_available) {
                self.runRegexSearch(grid);
                return;
            }
            // Fall through to plain text search if regex is unavailable.
        }

        // Search in scrollback (lines_above[0] = oldest, newest at end)
        for (grid.lines_above.items, 0..) |*row, y| {
            var x: usize = 0;
            while (x + self.query.len <= row.chars.items.len) {
                if (self.matchesAt(row, x)) {
                    self.results.append(self.allocator, .{ .line = y, .start_col = x, .length = self.query.len }) catch {};
                    x += self.query.len;
                } else {
                    x += 1;
                }
            }
        }

        // Search in viewport rows (absolute index = lines_above.len + y)
        for (grid.viewport.items, 0..) |*row, y| {
            var x: usize = 0;
            while (x + self.query.len <= row.chars.items.len) {
                if (self.matchesAt(row, x)) {
                    self.results.append(self.allocator, .{ .line = grid.lines_above.items.len + y, .start_col = x, .length = self.query.len }) catch {};
                    x += self.query.len;
                } else {
                    x += 1;
                }
            }
        }
    }

/// Check whether the system POSIX regex API works at runtime.
/// Compiles a trivial pattern — if regcomp fails the system lacks regex support.
fn checkRegexAvailable() bool {
    var preg: regex_t = undefined;
    const rc = regcomp(&preg, ".", REG_EXTENDED);
    if (rc == 0) regfree(&preg);
    return rc == 0;
}

fn isWordChar(tc: TerminalCharacter) bool {
        return switch (tc.character) {
            'a'...'z', 'A'...'Z', '0'...'9', '_' => true,
            else => false,
        };
    }

    fn matchesAt(self: *const SearchState, row: *const grid_mod.Row, col: usize) bool {
        // When whole_word is enabled, check word boundaries.
        if (self.whole_word) {
            if (col > 0) {
                if (isWordChar(row.cell(col - 1))) return false;
            }
            if (col + self.query.len < row.chars.items.len) {
                if (isWordChar(row.cell(col + self.query.len))) return false;
            }
        }

        for (self.query, 0..) |qch, i| {
            const tc = row.cell(col + i);
            var char_buf: [4]u8 = undefined;
            const char_len = std.unicode.utf8Encode(tc.character, &char_buf) catch 0;
            if (char_len == 0) return false;
            const char_slice = char_buf[0..char_len];

            if (self.case_sensitive) {
                if (char_slice.len != 1 or char_slice[0] != qch) return false;
            } else {
                const a = std.ascii.toLower(if (char_slice.len == 1) char_slice[0] else 0);
                const b = std.ascii.toLower(qch);
                if (a != b) return false;
            }
        }
        return true;
    }

    // ---- POSIX regex search -----------------------------------------------

    /// Run search using POSIX extended regex via regcomp/regexec.
    fn runRegexSearch(self: *SearchState, grid: *const Grid) void {
        const allocator = self.allocator;
        // `[[:<:]]`/`[[:>:]]` are BSD extensions: glibc and musl reject them
        // with REG_BADPAT, and accept the GNU `\<`/`\>` spelling instead.
        const pattern: []const u8 = if (!self.whole_word)
            self.query
        else if (builtin.os.tag == .macos)
            std.fmt.allocPrint(allocator, "[[:<:]]{s}[[:>:]]", .{self.query}) catch return
        else
            std.fmt.allocPrint(allocator, "\\<{s}\\>", .{self.query}) catch return;
        defer if (self.whole_word) allocator.free(pattern);

        const query_z = allocator.dupeSentinel(u8, pattern, 0) catch return;
        defer allocator.free(query_z);

        var preg: regex_t = undefined;
        const cflags = if (self.case_sensitive) REG_EXTENDED else REG_EXTENDED | REG_ICASE;
        if (regcomp(&preg, query_z.ptr, cflags) != 0) return;
        defer regfree(&preg);

        // Search scrollback rows.
        for (grid.lines_above.items, 0..) |*row, y| {
            self.findRegexMatchesInRow(&preg, row, y);
        }
        // Search viewport rows. Absolute line = lines_above.len + y.
        for (grid.viewport.items, 0..) |*row, y| {
            self.findRegexMatchesInRow(&preg, row, grid.lines_above.items.len + y);
        }
    }

    /// Encode row characters to a null-terminated UTF-8 string.
    /// Returns [allocated buffer, actual string length].
    /// Caller must free the full buffer.
    fn encodeRow(allocator: std.mem.Allocator, row: *const grid_mod.Row) !struct { buf: []u8, len: usize } {
        const max_bytes = row.chars.items.len * 4;
        var buf = try allocator.alloc(u8, max_bytes + 1);
        var pos: usize = 0;
        for (row.chars.items) |tc| {
            var tmp: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(tc.character, &tmp) catch 0;
            if (n > 0) {
                @memcpy(buf[pos..][0..n], tmp[0..n]);
                pos += n;
            }
        }
        buf[pos] = 0;
        return .{ .buf = buf, .len = pos };
    }

    /// Convert a byte position in the row's UTF-8 encoding to a column index.
    fn byteToColumn(row: *const grid_mod.Row, byte_pos: usize) usize {
        var byte_acc: usize = 0;
        for (row.chars.items, 0..) |tc, col| {
            if (byte_acc >= byte_pos) return col;
            var tmp: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(tc.character, &tmp) catch 0;
            byte_acc += if (n > 0) n else 1;
        }
        return row.chars.items.len;
    }

    /// Find all regex matches in a single row and append them to results.
    fn findRegexMatchesInRow(self: *SearchState, preg: *const regex_t, row: *const grid_mod.Row, line: usize) void {
        const encoded = encodeRow(self.allocator, row) catch return;
        defer self.allocator.free(encoded.buf);
        const row_str = encoded.buf[0..encoded.len];
        if (row_str.len == 0) return;

        var search_offset: usize = 0;
        var pmatch: [1]regmatch_t = undefined;

        while (search_offset <= row_str.len) {
            const eflags: c_int = if (search_offset > 0) REG_NOTBOL else 0;
            const rc = regexec(
                preg,
                row_str.ptr + search_offset,
                1,
                &pmatch,
                eflags,
            );
            if (rc != 0) break;

            const m_so: isize = @intCast(pmatch[0].rm_so);
            const m_eo: isize = @intCast(pmatch[0].rm_eo);
            if (m_so < 0) break;

            const abs_so: usize = @intCast(search_offset + @as(usize, @intCast(m_so)));
            const abs_eo: usize = @intCast(search_offset + @as(usize, @intCast(m_eo)));

            // Map byte positions back to character columns.
            const col = byteToColumn(row, abs_so);
            const col_end = byteToColumn(row, abs_eo);
            const col_len = col_end - col;

            self.results.append(self.allocator, .{
                .line = line,
                .start_col = col,
                .length = @max(col_len, 1),
            }) catch {};

            // Advance past this match.
            search_offset = abs_eo;
            if (m_so == m_eo) {
                search_offset += 1; // prevent infinite loop on zero-length match
            }
        }
    }

    /// Go to next result. If no match is selected yet, selects the first one.
    pub fn nextResult(self: *SearchState) void {
        if (self.results.items.len > 0) {
            if (!self.selected) {
                self.current_result = 0;
                self.selected = true;
            } else {
                self.current_result = (self.current_result + 1) % self.results.items.len;
            }
        }
    }

    /// Go to previous result. If no match is selected yet, selects the last one.
    pub fn previousResult(self: *SearchState) void {
        if (self.results.items.len > 0) {
            if (!self.selected) {
                self.current_result = self.results.items.len - 1;
                self.selected = true;
            } else {
                if (self.current_result == 0) {
                    self.current_result = self.results.items.len - 1;
                } else {
                    self.current_result -= 1;
                }
            }
        }
    }

    /// Get current result. Returns null if no match is selected yet.
    pub fn getCurrentResult(self: *const SearchState) ?SearchResult {
        if (self.selected and self.current_result < self.results.items.len) {
            return self.results.items[self.current_result];
        }
        return null;
    }
};

// ===========================================================================
// Tests
// ===========================================================================

test "zeg server panes search SearchResult 创建" {
    const sr = SearchResult{ .line = 1, .start_col = 5, .length = 3 };
    try std.testing.expectEqual(@as(usize, 1), sr.line);
    try std.testing.expectEqual(@as(usize, 5), sr.start_col);
    try std.testing.expectEqual(@as(usize, 3), sr.length);
}

test "zeg server panes search SearchResult 相等" {
    const a = SearchResult{ .line = 1, .start_col = 5, .length = 3 };
    const b = SearchResult{ .line = 1, .start_col = 5, .length = 3 };
    const sr = SearchResult{ .line = 2, .start_col = 5, .length = 3 };
    try std.testing.expect(a.eql(b));
    try std.testing.expect(!a.eql(sr));
}

test "zeg server panes search SearchState 搜索" {
    var grid = try Grid.init(std.testing.allocator, 80, 5);
    defer grid.deinit();

    grid.writeString("Hello World");
    grid.lineFeed();
    grid.writeString("Hello Again");
    grid.lineFeed();
    grid.writeString("Goodbye");

    var state = SearchState.init(std.testing.allocator);
    defer state.deinit();

    try state.setQuery("Hello", &grid);
    try std.testing.expect(state.results.items.len >= 2);
}

test "zeg server panes search SearchState 无匹配" {
    var grid = try Grid.init(std.testing.allocator, 80, 3);
    defer grid.deinit();

    grid.writeString("Hello");

    var state = SearchState.init(std.testing.allocator);
    defer state.deinit();

    try state.setQuery("XYZ", &grid);
    try std.testing.expectEqual(@as(usize, 0), state.results.items.len);
}

test "zeg server panes search SearchState 正则直接" {
    var preg: regex_t = undefined;
    const pat = try std.testing.allocator.dupeSentinel(u8, "W.RLD", 0);
    defer std.testing.allocator.free(pat);
    const rc = regcomp(&preg, pat, REG_EXTENDED | REG_ICASE);
    try std.testing.expectEqual(@as(c_int, 0), rc);
    defer regfree(&preg);

    var pmatch: [1]regmatch_t = undefined;
    const text = try std.testing.allocator.dupeSentinel(u8, "Hello World", 0);
    defer std.testing.allocator.free(text);
    const rc2 = regexec(&preg, text.ptr, 1, &pmatch, 0);
    try std.testing.expectEqual(@as(c_int, 0), rc2);
    try std.testing.expectEqual(@as(isize, 6), @as(isize, pmatch[0].rm_so));
}

test "zeg server panes search SearchState 正则搜索" {
    var grid = try Grid.init(std.testing.allocator, 80, 5);
    defer grid.deinit();

    grid.writeString("Hello World");
    grid.lineFeed();
    grid.writeString("h3110 W0rld");
    grid.lineFeed();
    grid.writeString("Goodbye");

    var state = SearchState.init(std.testing.allocator);
    defer state.deinit();

    state.regex = true;
    state.case_sensitive = false;

    try state.setQuery("W.RLD", &grid);
    try std.testing.expectEqual(@as(usize, 2), state.results.items.len);
}

test "zeg server panes search SearchState 正则无匹配" {
    var grid = try Grid.init(std.testing.allocator, 80, 3);
    defer grid.deinit();
    grid.writeString("Hello");

    var state = SearchState.init(std.testing.allocator);
    defer state.deinit();
    state.regex = true;
    try state.setQuery("ZZZZ", &grid);
    try std.testing.expectEqual(@as(usize, 0), state.results.items.len);
}

test "zeg server panes search SearchState 正则交替" {
    var grid = try Grid.init(std.testing.allocator, 80, 3);
    defer grid.deinit();
    grid.writeString("cat");
    grid.lineFeed();
    grid.writeString("dog");

    var state = SearchState.init(std.testing.allocator);
    defer state.deinit();
    state.regex = true;
    try state.setQuery("cat|dog", &grid);
    try std.testing.expectEqual(@as(usize, 2), state.results.items.len);
}

test "zeg server panes search SearchState 全词匹配" {
    var grid = try Grid.init(std.testing.allocator, 80, 3);
    defer grid.deinit();
    grid.writeString("Hello World");
    grid.lineFeed();
    grid.writeString("HelloWorld");

    var state = SearchState.init(std.testing.allocator);
    defer state.deinit();
    state.whole_word = true;
    try state.setQuery("Hello", &grid);
    try std.testing.expectEqual(@as(usize, 1), state.results.items.len);
}

test "zeg server panes search SearchState 全词大小写不敏感" {
    var grid = try Grid.init(std.testing.allocator, 80, 3);
    defer grid.deinit();
    grid.writeString("hello world");
    grid.lineFeed();
    grid.writeString("HelloWorld");

    var state = SearchState.init(std.testing.allocator);
    defer state.deinit();
    state.whole_word = true;
    state.case_sensitive = false;
    try state.setQuery("hello", &grid);
    try std.testing.expectEqual(@as(usize, 1), state.results.items.len);
}

test "zeg server panes search SearchState 全词正则" {
    var grid = try Grid.init(std.testing.allocator, 80, 3);
    defer grid.deinit();
    grid.writeString("Hello World");
    grid.lineFeed();
    grid.writeString("HelloWorld");

    var state = SearchState.init(std.testing.allocator);
    defer state.deinit();
    state.regex = true;
    state.whole_word = true;
    try state.setQuery("Hello", &grid);
    try std.testing.expectEqual(@as(usize, 1), state.results.items.len);
}

test "zeg server panes search SearchState 全词正则大小写不敏感" {
    var grid = try Grid.init(std.testing.allocator, 80, 3);
    defer grid.deinit();
    grid.writeString("hello world");
    grid.lineFeed();
    grid.writeString("HelloWorld");

    var state = SearchState.init(std.testing.allocator);
    defer state.deinit();
    state.regex = true;
    state.whole_word = true;
    state.case_sensitive = false;
    try state.setQuery("hello", &grid);
    try std.testing.expectEqual(@as(usize, 1), state.results.items.len);
}
