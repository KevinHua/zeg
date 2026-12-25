/// Terminal character model — character cell and style representation.
///
/// Defines TerminalCharacter (a single cell in the terminal grid),
/// CharacterStyles (text attributes/colors), and AnsiCode (color/attribute values).

const std = @import("std");

// ---------------------------------------------------------------------------
// AnsiCode — color or attribute value
// ---------------------------------------------------------------------------

/// A color or attribute code that can be on/off, reset, or a specific value.
pub const AnsiCode = union(enum) {
    on,
    reset,
    named_color: NamedColor,
    rgb_code: [3]u8,
    color_index: u8,
    underline: ?AnsiStyledUnderline,

    pub fn eql(self: AnsiCode, other: AnsiCode) bool {
        if (@as(std.meta.Tag(AnsiCode), self) != @as(std.meta.Tag(AnsiCode), other)) return false;
        return switch (self) {
            .on => true,
            .reset => true,
            .named_color => |c| c == other.named_color,
            .rgb_code => |c| c[0] == other.rgb_code[0] and c[1] == other.rgb_code[1] and c[2] == other.rgb_code[2],
            .color_index => |i| i == other.color_index,
            .underline => |a| {
                const b = other.underline;
                if (a == null and b == null) return true;
                if (a) |av| {
                    if (b) |bv| return av == bv;
                }
                return false;
            },
        };
    }
};

/// Styled underline type.
pub const AnsiStyledUnderline = enum {
    double,
    undercurl,
    underdotted,
    underdashed,
};

/// Named ANSI colors (0-15).
pub const NamedColor = enum(u8) {
    black = 0,
    red = 1,
    green = 2,
    yellow = 3,
    blue = 4,
    magenta = 5,
    cyan = 6,
    white = 7,
    bright_black = 8,
    bright_red = 9,
    bright_green = 10,
    bright_yellow = 11,
    bright_blue = 12,
    bright_magenta = 13,
    bright_cyan = 14,
    bright_white = 15,
};

// ---------------------------------------------------------------------------
// CharacterStyles — SGR attributes for a character cell
// ---------------------------------------------------------------------------

/// Styles applied to a terminal character cell.
///
/// Memory-sensitive: one of these lives in every grid cell (and every
/// scrollback cell in a deep copy). Colors are the only payloads that need an
/// `AnsiCode`; the nine SGR attributes are plain on/off booleans. Keeping them
/// as `?AnsiCode` cost 5 bytes per attribute and inflated a cell to 104 bytes.
pub const CharacterStyles = struct {
    foreground: ?AnsiCode = null,
    background: ?AnsiCode = null,
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: bool = false,
    slow_blink: bool = false,
    fast_blink: bool = false,
    reverse: bool = false,
    hidden: bool = false,
    strike: bool = false,

    pub const Reset = CharacterStyles{
        .foreground = AnsiCode{ .reset = {} },
        .background = AnsiCode{ .reset = {} },
    };

    pub const Default = CharacterStyles{};

    /// Merge another style into this one. Colors override when set; attributes
    /// are enabled when set on `other` (a default/zero `other` leaves them).
    pub fn merge(self: *CharacterStyles, other: CharacterStyles) void {
        if (other.foreground != null) self.foreground = other.foreground;
        if (other.background != null) self.background = other.background;
        if (other.bold) self.bold = true;
        if (other.dim) self.dim = true;
        if (other.italic) self.italic = true;
        if (other.underline) self.underline = true;
        if (other.slow_blink) self.slow_blink = true;
        if (other.fast_blink) self.fast_blink = true;
        if (other.reverse) self.reverse = true;
        if (other.hidden) self.hidden = true;
        if (other.strike) self.strike = true;
    }

    /// Reset all styles to defaults.
    pub fn reset(self: *CharacterStyles) void {
        self.* = CharacterStyles.Default;
    }

    pub fn eql(self: CharacterStyles, other: CharacterStyles) bool {
        if (self.foreground) |a| {
            if (other.foreground) |b| {
                if (!a.eql(b)) return false;
            } else return false;
        } else if (other.foreground != null) return false;
        if (self.background) |a| {
            if (other.background) |b| {
                if (!a.eql(b)) return false;
            } else return false;
        } else if (other.background != null) return false;
        if (self.bold != other.bold) return false;
        if (self.dim != other.dim) return false;
        if (self.italic != other.italic) return false;
        if (self.underline != other.underline) return false;
        if (self.slow_blink != other.slow_blink) return false;
        if (self.fast_blink != other.fast_blink) return false;
        if (self.reverse != other.reverse) return false;
        if (self.hidden != other.hidden) return false;
        if (self.strike != other.strike) return false;
        return true;
    }

    /// Create from a style declaration (placeholder).
    pub fn from(declaration: anytype) CharacterStyles {
        _ = declaration;
        return CharacterStyles{};
    }

    /// Generate ANSI escape sequence for this style (placeholder).
    pub fn toString(self: CharacterStyles) []const u8 {
        _ = self;
        return "";
    }
};

// ---------------------------------------------------------------------------
// TerminalCharacter
// ---------------------------------------------------------------------------

/// A single character cell in the terminal grid.
pub const TerminalCharacter = struct {
    character: u21 = ' ',
    width: u8 = 1,
    styles: CharacterStyles = CharacterStyles.Default,

    pub const EMPTY: TerminalCharacter = .{
        .character = ' ',
        .width = 1,
        .styles = CharacterStyles.Default,
    };

    /// Check if this cell is visually empty.
    pub fn isBlank(self: TerminalCharacter) bool {
        return self.character == ' ';
    }

    /// Create a copy with the same character but default styles.
    pub fn stripStyles(self: TerminalCharacter) TerminalCharacter {
        return .{ .character = self.character, .width = self.width, .styles = CharacterStyles.Default };
    }
};

// ---------------------------------------------------------------------------
// CharacterCell builder helper
// ---------------------------------------------------------------------------

/// Default empty character cell.
pub const empty_terminal_character: TerminalCharacter = TerminalCharacter{
    .character = ' ',
    .width = 1,
    .styles = CharacterStyles.Default,
};

// ===========================================================================
// Tests
// ===========================================================================

test "zeg server panes terminal_character 单元大小预算" {
    // A cell lives in every grid row and in deep-copied scrollback rows.
    // Keep it compact: 104 B before the CharacterStyles compression.
    try std.testing.expect(@sizeOf(TerminalCharacter) <= 48);
    try std.testing.expect(@sizeOf(CharacterStyles) <= 24);
}

test "zeg server panes terminal_character AnsiCode eql" {
    const a = AnsiCode{ .on = {} };
    const b = AnsiCode{ .on = {} };
    const c = AnsiCode{ .reset = {} };
    const d = AnsiCode{ .color_index = 5 };
    const e = AnsiCode{ .color_index = 6 };
    try std.testing.expect(a.eql(b));
    try std.testing.expect(c.eql(c));
    try std.testing.expect(!a.eql(c));
    try std.testing.expect(d.eql(d));
    try std.testing.expect(!d.eql(e));
}

test "zeg server panes terminal_character CharacterStyles merge" {
    var s1 = CharacterStyles.Default;
    s1.merge(.{ .bold = true });
    try std.testing.expect(s1.bold);

    s1.merge(.{ .italic = true });
    try std.testing.expect(s1.italic);
    try std.testing.expect(s1.bold);
}

test "zeg server panes terminal_character CharacterStyles reset" {
    var s1 = CharacterStyles{ .bold = true, .italic = true };
    s1.reset();
    try std.testing.expect(!s1.bold);
    try std.testing.expect(!s1.italic);
}

test "zeg server panes terminal_character TerminalCharacter EMPTY" {
    const tc = TerminalCharacter.EMPTY;
    try std.testing.expect(tc.character == ' ');
    try std.testing.expect(tc.width == 1);
    try std.testing.expect(tc.isBlank());
}

test "zeg server panes terminal_character TerminalCharacter stripStyles" {
    var tc = TerminalCharacter{ .character = 'X', .styles = .{ .bold = true } };
    const stripped = tc.stripStyles();
    try std.testing.expect(stripped.character == 'X');
    try std.testing.expect(!stripped.styles.bold);
}
