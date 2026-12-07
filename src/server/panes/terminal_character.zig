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
pub const CharacterStyles = struct {
    foreground: ?AnsiCode = null,
    background: ?AnsiCode = null,
    underline_color: ?AnsiCode = null,
    strike: ?AnsiCode = null,
    hidden: ?AnsiCode = null,
    reverse: ?AnsiCode = null,
    slow_blink: ?AnsiCode = null,
    fast_blink: ?AnsiCode = null,
    underline: ?AnsiCode = null,
    bold: ?AnsiCode = null,
    dim: ?AnsiCode = null,
    italic: ?AnsiCode = null,
    link_anchor: ?LinkAnchor = null,
    styled_underlines_enabled: bool = false,

    pub const Reset = CharacterStyles{
        .foreground = AnsiCode{ .reset = {} },
        .background = AnsiCode{ .reset = {} },
        .underline_color = AnsiCode{ .reset = {} },
        .strike = AnsiCode{ .reset = {} },
        .hidden = AnsiCode{ .reset = {} },
        .reverse = AnsiCode{ .reset = {} },
        .slow_blink = AnsiCode{ .reset = {} },
        .fast_blink = AnsiCode{ .reset = {} },
        .underline = AnsiCode{ .reset = {} },
        .bold = AnsiCode{ .reset = {} },
        .dim = AnsiCode{ .reset = {} },
        .italic = AnsiCode{ .reset = {} },
        .link_anchor = LinkAnchor{ .end = {} },
        .styled_underlines_enabled = false,
    };

    pub const Default = CharacterStyles{};

    /// Merge another style into this one (non-null fields override).
    pub fn merge(self: *CharacterStyles, other: CharacterStyles) void {
        const info = @typeInfo(CharacterStyles).@"struct";
        inline for (info.field_names) |field_name| {
            const val = @field(other, field_name);
            const T = @TypeOf(val);
            if (T == bool) {
                if (val) @field(self, field_name) = val;
            } else if (@typeInfo(T) == .optional) {
                if (val != null) @field(self, field_name) = val;
            }
        }
    }

    /// Reset all styles to defaults.
    pub fn reset(self: *CharacterStyles) void {
        self.* = CharacterStyles.Default;
    }

    pub fn eql(self: CharacterStyles, other: CharacterStyles) bool {
        const info = @typeInfo(CharacterStyles).@"struct";
        inline for (info.field_names) |field_name| {
            if (comptime std.mem.eql(u8, field_name, "styled_underlines_enabled")) {
                if (@field(self, field_name) != @field(other, field_name)) return false;
            } else if (comptime std.mem.eql(u8, field_name, "link_anchor")) {
                const a: ?LinkAnchor = @field(self, field_name);
                const b: ?LinkAnchor = @field(other, field_name);
                if (!(a == null and b == null)) {
                    if (a == null or b == null) return false;
                    if (@as(std.meta.Tag(LinkAnchor), a.?) != @as(std.meta.Tag(LinkAnchor), b.?)) return false;
                    switch (a.?) {
                        .start => if (!std.mem.eql(u8, a.?.start, b.?.start)) return false,
                        .end => {},
                    }
                }
            } else {
                const a: ?AnsiCode = @field(self, field_name);
                const b: ?AnsiCode = @field(other, field_name);
                if (!(a == null and b == null)) {
                    if (a == null or b == null) return false;
                    if (!a.?.eql(b.?)) return false;
                }
            }
        }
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
// LinkAnchor
// ---------------------------------------------------------------------------

/// A hyperlink anchor stored in a character cell.
pub const LinkAnchor = union(enum) {
    start: []const u8,
    end,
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
    s1.merge(.{ .bold = AnsiCode{ .on = {} } });
    const bold_on = AnsiCode{ .on = {} };
    try std.testing.expect(s1.bold.?.eql(bold_on));

    s1.merge(.{ .italic = AnsiCode{ .on = {} } });
    try std.testing.expect(s1.italic.?.eql(bold_on));
    try std.testing.expect(s1.bold.?.eql(bold_on));
}

test "zeg server panes terminal_character CharacterStyles reset" {
    var s1 = CharacterStyles{ .bold = AnsiCode{ .on = {} }, .italic = AnsiCode{ .on = {} } };
    s1.reset();
    try std.testing.expect(s1.bold == null);
    try std.testing.expect(s1.italic == null);
}

test "zeg server panes terminal_character TerminalCharacter EMPTY" {
    const tc = TerminalCharacter.EMPTY;
    try std.testing.expect(tc.character == ' ');
    try std.testing.expect(tc.width == 1);
    try std.testing.expect(tc.isBlank());
}

test "zeg server panes terminal_character TerminalCharacter stripStyles" {
    var tc = TerminalCharacter{ .character = 'X', .styles = .{ .bold = AnsiCode{ .on = {} } } };
    const stripped = tc.stripStyles();
    try std.testing.expect(stripped.character == 'X');
    try std.testing.expect(stripped.styles.bold == null);
}
