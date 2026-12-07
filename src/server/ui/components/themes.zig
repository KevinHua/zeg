/// Built-in color themes for the zeg UI.
///
/// Each theme bundles two things:
///   * a `Palette` — the ANSI-256 colors used by the server-rendered chrome
///     (tab bar, status bar, and the `Ctrl+y` theme picker), and
///   * a full zeg `Styling` — used for pane frames and plugin UI.
///
/// The picker lists `builtin` by index (1-based in the UI); selecting an entry
/// applies both the chrome palette and the pane-frame styling.
///
/// The list is deliberately made of well-known community themes so users get a
/// familiar look without hand-writing a theme file.
const std = @import("std");
const utils = @import("utils");

pub const PaletteColor = utils.data.PaletteColor;
pub const Styling = utils.data.Styling;

/// ANSI-256 colors used by the server-rendered chrome.
pub const Palette = struct {
    /// Background of the chrome (tab bar / status bar).
    bg: u8,
    /// Optional separate background for the tab bar and status bar. `null`
    /// keeps the classic look (same as `bg`); themes can use a distinct band
    /// so the chrome does not blend into the terminal content.
    bar_bg: ?u8 = null,
    /// Background of the focused / selected tile.
    sel_bg: u8,
    /// Foreground used on `sel_bg` (selected tiles/tabs/headers).
    /// Defaults to black, which suits the bright default accent.
    sel_fg: u8 = 0,
    /// Background of an unselected tile.
    unsel_bg: u8,
    /// Background of the alternate unselected tile.
    alt_bg: u8,
    /// Primary foreground text.
    fg: u8,
    /// Dimmed / disabled text.
    dim_fg: u8,
    /// Accent used for shortcut-key hints (emphasis_0).
    emph0: u8,

    /// Background used by the tab bar / status bar chrome.
    pub fn barBg(self: Palette) u8 {
        return self.bar_bg orelse self.bg;
    }

    /// Background for an unselected status-bar item. Themes with a dedicated
    /// chrome band use it for the item tiles too, so menu entries sit on the
    /// continuous bar background instead of punching holes into it. Other
    /// themes keep the classic unselected/alternate tile shading.
    pub fn barTileBg(self: Palette, alternate: bool) u8 {
        if (self.bar_bg) |bg| return bg;
        return if (alternate) self.alt_bg else self.unsel_bg;
    }
};

/// A named theme: display name, chrome palette and pane-frame styling.
pub const Theme = struct {
    name: []const u8,
    /// Shorter label used by the picker when the full name does not fit.
    /// Empty means "use name".
    short_name: []const u8 = "",
    palette: Palette,
    styling: Styling,

    /// Label the theme picker shows when it has to shorten names.
    pub fn pickerName(self: Theme) []const u8 {
        return if (self.short_name.len > 0) self.short_name else self.name;
    }
};

fn c(idx: u8) PaletteColor {
    return .{ .eight_bit = idx };
}

/// Build a full `Styling` from a chrome palette plus a frame and a secondary
/// accent color (the latter drives hover highlights and the "info" sections).
fn makeStyling(p: Palette, frame: u8, accent2: u8) Styling {
    return .{
        .text_unselected = .{
            .base = c(p.fg),
            .background = c(p.bg),
            .emphasis_0 = c(p.emph0),
            .emphasis_1 = c(accent2),
            .emphasis_2 = c(frame),
            .emphasis_3 = c(p.dim_fg),
        },
        .text_selected = .{
            .base = c(p.fg),
            .background = c(p.sel_bg),
            .emphasis_0 = c(p.emph0),
            .emphasis_1 = c(accent2),
            .emphasis_2 = c(frame),
            .emphasis_3 = c(p.dim_fg),
        },
        .ribbon_unselected = .{
            .base = c(p.fg),
            .background = c(p.unsel_bg),
            .emphasis_0 = c(p.emph0),
            .emphasis_1 = c(accent2),
            .emphasis_2 = c(frame),
            .emphasis_3 = c(p.dim_fg),
        },
        .ribbon_selected = .{
            .base = c(p.fg),
            .background = c(p.sel_bg),
            .emphasis_0 = c(p.emph0),
            .emphasis_1 = c(accent2),
            .emphasis_2 = c(frame),
            .emphasis_3 = c(p.dim_fg),
        },
        .table_title = .{
            .base = c(frame),
            .background = c(p.bg),
            .emphasis_0 = c(p.emph0),
            .emphasis_1 = c(accent2),
            .emphasis_2 = c(frame),
            .emphasis_3 = c(p.dim_fg),
        },
        .table_cell_unselected = .{
            .base = c(p.fg),
            .background = c(p.bg),
            .emphasis_0 = c(p.emph0),
            .emphasis_1 = c(accent2),
            .emphasis_2 = c(frame),
            .emphasis_3 = c(p.dim_fg),
        },
        .table_cell_selected = .{
            .base = c(p.fg),
            .background = c(p.sel_bg),
            .emphasis_0 = c(p.emph0),
            .emphasis_1 = c(accent2),
            .emphasis_2 = c(frame),
            .emphasis_3 = c(p.dim_fg),
        },
        .list_unselected = .{
            .base = c(p.fg),
            .background = c(p.bg),
            .emphasis_0 = c(p.emph0),
            .emphasis_1 = c(accent2),
            .emphasis_2 = c(frame),
            .emphasis_3 = c(p.dim_fg),
        },
        .list_selected = .{
            .base = c(p.fg),
            .background = c(p.sel_bg),
            .emphasis_0 = c(p.emph0),
            .emphasis_1 = c(accent2),
            .emphasis_2 = c(frame),
            .emphasis_3 = c(p.dim_fg),
        },
        .frame_unselected = .{
            .base = c(p.dim_fg),
            .background = c(p.bg),
            .emphasis_0 = c(p.dim_fg),
            .emphasis_1 = c(p.dim_fg),
            .emphasis_2 = c(p.dim_fg),
            .emphasis_3 = c(p.dim_fg),
        },
        .frame_selected = .{
            .base = c(frame),
            .background = c(p.bg),
            .emphasis_0 = c(p.emph0),
            .emphasis_1 = c(accent2),
            .emphasis_2 = c(frame),
            .emphasis_3 = c(p.dim_fg),
        },
        .frame_highlight = .{
            .base = c(accent2),
            .background = c(p.bg),
            .emphasis_0 = c(p.emph0),
            .emphasis_1 = c(accent2),
            .emphasis_2 = c(frame),
            .emphasis_3 = c(p.dim_fg),
        },
        .exit_code_success = .{
            .base = c(frame),
            .background = c(p.bg),
            .emphasis_0 = c(p.emph0),
            .emphasis_1 = c(accent2),
            .emphasis_2 = c(frame),
            .emphasis_3 = c(p.dim_fg),
        },
        .exit_code_error = .{
            .base = c(p.emph0),
            .background = c(p.bg),
            .emphasis_0 = c(p.emph0),
            .emphasis_1 = c(accent2),
            .emphasis_2 = c(frame),
            .emphasis_3 = c(p.dim_fg),
        },
        .multiplayer_user_colors = .{
            .player_1 = c(p.emph0),
            .player_2 = c(accent2),
            .player_3 = c(frame),
            .player_4 = c(p.fg),
            .player_5 = c(p.dim_fg),
            .player_6 = c(p.emph0),
            .player_7 = c(accent2),
            .player_8 = c(frame),
            .player_9 = c(p.fg),
            .player_10 = c(p.dim_fg),
        },
    };
}

/// Default palette — classic green-phosphor terminal: black background with
/// ink-green text and a bright-green accent. Selected tiles use black on
/// bright green for contrast.
pub const DEFAULT_PALETTE: Palette = .{
    .bg = 0, // black
    .sel_bg = 10, // bright green
    .sel_fg = 0, // black text on the green accent
    .unsel_bg = 233, // near-black (unselected tile)
    .alt_bg = 234, // slightly lighter near-black (alternate tile)
    .fg = 34, // ink green
    .dim_fg = 22, // dark green (disabled text)
    .emph0 = 46, // bright green (shortcut-key highlight)
};

/// Curated list of popular themes. Order defines the picker numbering
/// (index 0 → "1", index 8 → "9").
pub const builtin: []const Theme = &.{
    .{ .name = "Default", .palette = DEFAULT_PALETTE, .styling = makeStyling(DEFAULT_PALETTE, 34, 46) },
    .{
        .name = "Solarized Dark",
        .short_name = "Dark",
        .palette = .{ .bg = 234, .sel_bg = 32, .sel_fg = 15, .unsel_bg = 235, .alt_bg = 236, .fg = 102, .dim_fg = 240, .emph0 = 136 },
        .styling = makeStyling(.{ .bg = 234, .sel_bg = 32, .sel_fg = 15, .unsel_bg = 235, .alt_bg = 236, .fg = 102, .dim_fg = 240, .emph0 = 136 }, 32, 136),
    },
    .{
        .name = "Solarized Light",
        .short_name = "Light",
        .palette = .{ .bg = 230, .sel_bg = 136, .unsel_bg = 229, .alt_bg = 223, .fg = 66, .dim_fg = 245, .emph0 = 32 },
        .styling = makeStyling(.{ .bg = 230, .sel_bg = 136, .unsel_bg = 229, .alt_bg = 223, .fg = 66, .dim_fg = 245, .emph0 = 32 }, 32, 166),
    },
    .{
        // The light-green entry: pale spring-grass chrome, light-green normal
        // menu tiles and a vivid green selection strip with dark text.
        .name = "Meadow",
        .palette = .{ .bg = 194, .sel_bg = 40, .sel_fg = 16, .unsel_bg = 157, .alt_bg = 158, .fg = 22, .dim_fg = 28, .emph0 = 28 },
        .styling = makeStyling(.{ .bg = 194, .sel_bg = 40, .sel_fg = 16, .unsel_bg = 157, .alt_bg = 158, .fg = 22, .dim_fg = 28, .emph0 = 28 }, 40, 34),
    },
    .{
        .name = "Dracula",
        .palette = .{ .bg = 235, .sel_bg = 141, .unsel_bg = 236, .alt_bg = 237, .fg = 15, .dim_fg = 61, .emph0 = 212 },
        .styling = makeStyling(.{ .bg = 235, .sel_bg = 141, .unsel_bg = 236, .alt_bg = 237, .fg = 15, .dim_fg = 61, .emph0 = 212 }, 141, 117),
    },
    .{
        // The only two-hue theme, and the only one whose selection is a dark
        // tile with inverted (light) text: a muted indigo-cyan selection strip
        // on a near-black content background, pale pink body text, and
        // electric cyan kept for key hints and accents.  The tab/status bar
        // use a separate deep-violet band (54) so the chrome reads as its own
        // layer instead of blending into the terminal.  The rest of the list
        // stays inside one hue family per theme, which is why the old
        // frost-blue "Nord" slot read as a sibling of "Tokyo Night".
        .name = "Synthwave",
        .palette = .{ .bg = 234, .bar_bg = 54, .sel_bg = 61, .sel_fg = 195, .unsel_bg = 235, .alt_bg = 236, .fg = 219, .dim_fg = 96, .emph0 = 51 },
        .styling = makeStyling(.{ .bg = 234, .sel_bg = 61, .sel_fg = 195, .unsel_bg = 235, .alt_bg = 236, .fg = 219, .dim_fg = 96, .emph0 = 51 }, 98, 51),
    },
    .{
        // The only cyan entry: a bright teal selection strip with dark text and
        // pale cyan body text, kept away from Solarized Dark's blue strip.
        .name = "Celadon",
        .palette = .{ .bg = 235, .sel_bg = 44, .sel_fg = 16, .unsel_bg = 236, .alt_bg = 237, .fg = 152, .dim_fg = 66, .emph0 = 45 },
        .styling = makeStyling(.{ .bg = 235, .sel_bg = 44, .sel_fg = 16, .unsel_bg = 236, .alt_bg = 237, .fg = 152, .dim_fg = 66, .emph0 = 45 }, 44, 45),
    },
    .{
        .name = "Gruvbox",
        .palette = .{ .bg = 235, .sel_bg = 142, .unsel_bg = 236, .alt_bg = 237, .fg = 223, .dim_fg = 245, .emph0 = 208 },
        .styling = makeStyling(.{ .bg = 235, .sel_bg = 142, .unsel_bg = 236, .alt_bg = 237, .fg = 223, .dim_fg = 245, .emph0 = 208 }, 142, 208),
    },
    .{
        // The only warm-red entry: near-black chrome, a coral-red selection
        // strip with dark text, rose body text and pale-gold key hints.  Red is
        // the one hue the rest of the list does not use at all, so the
        // indicator is unmistakable next to "Celadon" (cyan) instead of
        // being another pale blue sibling of it.
        .name = "Crimson",
        .palette = .{ .bg = 233, .sel_bg = 167, .sel_fg = 16, .unsel_bg = 234, .alt_bg = 235, .fg = 224, .dim_fg = 95, .emph0 = 222 },
        .styling = makeStyling(.{ .bg = 233, .sel_bg = 167, .sel_fg = 16, .unsel_bg = 234, .alt_bg = 235, .fg = 224, .dim_fg = 95, .emph0 = 222 }, 131, 174),
    },
};

/// Legacy names that still resolve to a built-in theme.
///
/// Renaming or replacing an entry keeps old `theme "<name>"` configs and the
/// persisted `<config_dir>/theme` file loadable instead of failing validation.
pub const aliases = [_]struct { name: []const u8, target: []const u8 }{
    .{ .name = "Nord", .target = "Synthwave" },
    .{ .name = "Tokyo Night", .target = "Crimson" },
    .{ .name = "One Dark", .target = "Celadon" },
    .{ .name = "Catppuccin", .target = "Meadow" },
};

/// Number of built-in themes.
pub fn count() usize {
    return builtin.len;
}

/// Look up a theme by picker index (0-based). Returns null when out of range.
pub fn byIndex(index: usize) ?Theme {
    if (index >= builtin.len) return null;
    return builtin[index];
}

/// Find a theme index by display name (exact, case-sensitive).
pub fn indexOfName(name: []const u8) ?usize {
    for (builtin, 0..) |t, i| {
        if (std.mem.eql(u8, t.name, name)) return i;
    }
    // Aliases only ever point at a built-in name, so one level is enough.
    for (aliases) |alias| {
        if (!std.mem.eql(u8, alias.name, name)) continue;
        for (builtin, 0..) |t, i| {
            if (std.mem.eql(u8, t.name, alias.target)) return i;
        }
    }
    return null;
}

// ===========================================================================
// Tests
// ===========================================================================

test "zeg server ui components themes builtin 列表完整" {
    try std.testing.expect(count() >= 6);
    try std.testing.expect(byIndex(0) != null);
    try std.testing.expect(byIndex(count()) == null);
}

test "zeg server ui components themes indexOfName 查找" {
    try std.testing.expectEqual(@as(?usize, 0), indexOfName("Default"));
    try std.testing.expect(indexOfName("Dracula") != null);
    try std.testing.expect(indexOfName("Does Not Exist") == null);
}

test "zeg server ui components themes picker 短名称" {
    try std.testing.expectEqualStrings("Dark", builtin[indexOfName("Solarized Dark").?].pickerName());
    try std.testing.expectEqualStrings("Light", builtin[indexOfName("Solarized Light").?].pickerName());
    // Themes without a dedicated short name keep their full name.
    try std.testing.expectEqualStrings("Default", builtin[0].pickerName());
}

test "zeg server ui components themes 主题顺序" {
    // Picker numbering follows this order (index 0 is shown as "1").  The
    // order is user-facing: pressing the digit applies that entry.
    const expected = [_][]const u8{
        "Default",
        "Solarized Dark",
        "Solarized Light",
        "Meadow",
        "Dracula",
        "Synthwave",
        "Celadon",
        "Gruvbox",
        "Crimson",
    };
    try std.testing.expectEqual(expected.len, builtin.len);
    for (expected, 0..) |name, i| {
        try std.testing.expectEqualStrings(name, builtin[i].name);
        try std.testing.expectEqual(@as(?usize, i), indexOfName(name));
    }
}

test "zeg server ui components themes Synthwave 与 Celadon 不同" {
    const synth = builtin[indexOfName("Synthwave").?].palette;
    const celadon = builtin[indexOfName("Celadon").?].palette;
    try std.testing.expect(synth.sel_bg != celadon.sel_bg);
    try std.testing.expect(synth.emph0 != celadon.emph0);
    try std.testing.expect(synth.fg != celadon.fg);
    // Two-hue theme: the accent must not be the selection colour.
    try std.testing.expect(synth.emph0 != synth.sel_bg);
    // The selection is a dark tile with inverted (light) text, not a bright
    // strip with dark text: keep it far enough from both black and the accent
    // so the tab bar still reads when the selection is muted.
    try std.testing.expect(synth.sel_fg == 195);
    try std.testing.expect(synth.sel_bg != synth.sel_fg);
    try std.testing.expect(synth.sel_bg != 16 and synth.sel_bg != 0);
}

test "zeg server ui components themes Meadow 是春日浅绿" {
    const p = builtin[indexOfName("Meadow").?].palette;
    try std.testing.expectEqual(@as(u8, 194), p.bg); // pale spring green chrome
    try std.testing.expectEqual(@as(u8, 40), p.sel_bg); // vivid grass selection
    try std.testing.expectEqual(@as(u8, 157), p.unsel_bg); // normal menu tile
    try std.testing.expectEqual(@as(u8, 158), p.alt_bg); // alternate menu tile
    try std.testing.expectEqual(@as(u8, 22), p.fg); // deep green text
    try std.testing.expectEqual(@as(u8, 16), p.sel_fg); // dark text on grass
}

test "zeg server ui components themes Crimson 是暖红且指示色醒目" {
    // It replaced "Tokyo Night", whose pale blue selection read like
    // the old One Dark blue strip; it is now the only warm-red theme.
    const crimson = builtin[indexOfName("Crimson").?].palette;
    try std.testing.expectEqual(@as(u8, 167), crimson.sel_bg); // coral red
    try std.testing.expectEqual(@as(u8, 16), crimson.sel_fg); // dark text
    try std.testing.expectEqual(@as(u8, 222), crimson.emph0); // pale gold hints
    // Red must not show up as the indicator of any other entry.
    for (builtin, 0..) |t, i| {
        if (i == indexOfName("Crimson").?) continue;
        try std.testing.expect(t.palette.sel_bg != crimson.sel_bg);
    }
}

test "zeg server ui components themes Celadon 使用天青色且与 Solarized Dark 分开" {
    const celadon = builtin[indexOfName("Celadon").?].palette;
    const solarized_dark = builtin[indexOfName("Solarized Dark").?].palette;
    try std.testing.expectEqual(@as(u8, 44), celadon.sel_bg); // teal/cyan strip
    try std.testing.expectEqual(@as(u8, 45), celadon.emph0); // cyan key hints
    try std.testing.expectEqual(@as(u8, 152), celadon.fg); // pale cyan text
    // The picker's selection strips must stay distinguishable.
    try std.testing.expect(celadon.sel_bg != solarized_dark.sel_bg);
    try std.testing.expect(celadon.emph0 != solarized_dark.emph0);
}

test "zeg server ui components themes 每个内建主题的指示色互不相同" {
    // The picker's selection strip is the main way to tell themes apart, so no
    // two entries may share it (this is what made the old Nord and Tokyo Night
    // entries read as siblings of neighbouring themes).
    for (builtin, 0..) |a, i| {
        for (builtin[i + 1 ..]) |b| {
            try std.testing.expect(a.palette.sel_bg != b.palette.sel_bg);
        }
    }
}

test "zeg server ui components themes 旧主题名仍可解析" {
    try std.testing.expectEqual(indexOfName("Synthwave"), indexOfName("Nord"));
    try std.testing.expect(indexOfName("Nord") != null);
    try std.testing.expectEqual(indexOfName("Crimson"), indexOfName("Tokyo Night"));
    try std.testing.expect(indexOfName("Tokyo Night") != null);
    try std.testing.expectEqual(indexOfName("Celadon"), indexOfName("One Dark"));
    try std.testing.expect(indexOfName("One Dark") != null);
    try std.testing.expectEqual(indexOfName("Meadow"), indexOfName("Catppuccin"));
    try std.testing.expect(indexOfName("Catppuccin") != null);
}

test "zeg server ui components themes 内建主题互不重复" {
    for (builtin, 0..) |a, i| {
        for (builtin[i + 1 ..]) |b| {
            try std.testing.expect(!std.mem.eql(u8, a.name, b.name));
            // A look-alike theme is one with the same selection strip and the
            // same primary text colour; that is what made "Nord" read as a
            // copy of "Tokyo Night" and "Tokyo Night" as a copy of
            // "Celadon".
            const same_sel = a.palette.sel_bg == b.palette.sel_bg and a.palette.sel_fg == b.palette.sel_fg;
            const same_text = a.palette.fg == b.palette.fg and a.palette.bg == b.palette.bg;
            try std.testing.expect(!(same_sel and same_text));
        }
    }
}
