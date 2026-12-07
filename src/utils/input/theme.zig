/// Theme and UI configuration types.
///
/// the upstream Rust utils' kdl/mod.rs.
///
/// Two theme formats are supported:
///   1. The older palette format: `theme-name { fg 1 2 3; bg "#000000"; ... }`
///      converted to the full styling via `data.stylingFromPalette`.
///   2. The full format: `theme-name { text_selected { base ... } frame_selected
///      { base ... } multiplayer_user_colors { player_1 ... } ... }`.

const std = @import("std");
const data = @import("../data.zig");
const kdl = @import("../kdl.zig");

pub const Palette = data.Palette;
pub const ThemeHue = data.ThemeHue;
pub const Theme = data.Theme;
pub const Styling = data.Styling;
pub const StyleDeclaration = data.StyleDeclaration;
pub const PaletteColor = data.PaletteColor;
pub const MultiplayerColors = data.MultiplayerColors;

/// A map of theme name → Theme.
pub const Themes = std.StringHashMap(Theme);

/// Keys of the older, palette-based theme format.
const palette_color_names = [_][]const u8{
    "fg",     "bg",     "red",    "green", "blue",
    "yellow", "magenta", "orange", "cyan",  "black",
    "white",
};

pub fn initThemes(allocator: std.mem.Allocator) Themes {
    return Themes.init(allocator);
}

/// Free a themes map including its owned key strings. Values are plain data.
pub fn deinitThemes(themes: *Themes, allocator: std.mem.Allocator) void {
    var it = themes.keyIterator();
    while (it.next()) |k| allocator.free(k.*);
    themes.deinit();
}

/// UI configuration in the config file.
pub const UiConfig = struct {
    /// Whether pane frames are shown by default.
    pane_frames: ?bool = null,
    /// If set, overrides the theme for UI colors.
    theme: ?[]const u8 = null,
};

// ---------------------------------------------------------------------------
// Parsing helpers
// ---------------------------------------------------------------------------

/// Parse a single color value: three RGB integers, one ANSI index, or a
/// `#RGB` / `#RRGGBB` hex string.
pub fn parsePaletteColor(node: kdl.KdlNode) ?PaletteColor {
    if (node.arguments.len >= 3) {
        const r = intToU8(node.arguments[0]) orelse return null;
        const g = intToU8(node.arguments[1]) orelse return null;
        const b = intToU8(node.arguments[2]) orelse return null;
        return .{ .rgb = .{ .r = r, .g = g, .b = b } };
    }
    if (node.arguments.len == 1) {
        return switch (node.arguments[0]) {
            .integer => |n| if (n >= 0 and n <= 255)
                PaletteColor{ .eight_bit = @intCast(n) }
            else
                null,
            .string => |s| parseHexColor(s),
            else => null,
        };
    }
    return null;
}

fn intToU8(value: kdl.KdlValue) ?u8 {
    return switch (value) {
        .integer => |n| if (n >= 0 and n <= 255) @intCast(n) else null,
        else => null,
    };
}

/// `#RGB` or `#RRGGBB` (with or without the leading `#`).
pub fn parseHexColor(input: []const u8) ?PaletteColor {
    const body = if (input.len > 0 and input[0] == '#') input[1..] else input;
    if (body.len == 3) {
        const r = std.fmt.parseInt(u8, body[0..1], 16) catch return null;
        const g = std.fmt.parseInt(u8, body[1..2], 16) catch return null;
        const b = std.fmt.parseInt(u8, body[2..3], 16) catch return null;
        return .{ .rgb = .{ .r = r * 0x11, .g = g * 0x11, .b = b * 0x11 } };
    }
    if (body.len == 6) {
        const r = std.fmt.parseInt(u8, body[0..2], 16) catch return null;
        const g = std.fmt.parseInt(u8, body[2..4], 16) catch return null;
        const b = std.fmt.parseInt(u8, body[4..6], 16) catch return null;
        return .{ .rgb = .{ .r = r, .g = g, .b = b } };
    }
    return null;
}

/// A theme is in the older palette format when every child is a palette color
/// name (mirrors the `all(...)` check in `Themes::from_kdl`).
fn isSimplePaletteTheme(theme_node: kdl.KdlNode) bool {
    if (theme_node.children.len == 0) return false;
    for (theme_node.children) |child| {
        var known = false;
        for (palette_color_names) |name| {
            if (std.mem.eql(u8, child.name, name)) {
                known = true;
                break;
            }
        }
        if (!known) return false;
    }
    return true;
}

fn parseSimplePalette(theme_node: kdl.KdlNode) Palette {
    var pal = Palette{};
    for (theme_node.children) |child| {
        const color = parsePaletteColor(child) orelse continue;
        if (std.mem.eql(u8, child.name, "fg")) {
            pal.fg = color;
        } else if (std.mem.eql(u8, child.name, "bg")) {
            pal.bg = color;
        } else if (std.mem.eql(u8, child.name, "red")) {
            pal.red = color;
        } else if (std.mem.eql(u8, child.name, "green")) {
            pal.green = color;
        } else if (std.mem.eql(u8, child.name, "blue")) {
            pal.blue = color;
        } else if (std.mem.eql(u8, child.name, "yellow")) {
            pal.yellow = color;
        } else if (std.mem.eql(u8, child.name, "magenta")) {
            pal.magenta = color;
        } else if (std.mem.eql(u8, child.name, "orange")) {
            pal.orange = color;
        } else if (std.mem.eql(u8, child.name, "cyan")) {
            pal.cyan = color;
        } else if (std.mem.eql(u8, child.name, "black")) {
            pal.black = color;
        } else if (std.mem.eql(u8, child.name, "white")) {
            pal.white = color;
        }
    }
    return pal;
}

/// Parse a section such as `frame_selected { base ...; background ...; }`,
/// starting from `fallback` so fields the section omits keep their default.
fn parseStyleDeclaration(section_node: kdl.KdlNode, fallback: StyleDeclaration) StyleDeclaration {
    var decl = fallback;
    for (section_node.children) |color_node| {
        const color = parsePaletteColor(color_node) orelse continue;
        if (std.mem.eql(u8, color_node.name, "base")) {
            decl.base = color;
        } else if (std.mem.eql(u8, color_node.name, "background")) {
            decl.background = color;
        } else if (std.mem.eql(u8, color_node.name, "emphasis_0")) {
            decl.emphasis_0 = color;
        } else if (std.mem.eql(u8, color_node.name, "emphasis_1")) {
            decl.emphasis_1 = color;
        } else if (std.mem.eql(u8, color_node.name, "emphasis_2")) {
            decl.emphasis_2 = color;
        } else if (std.mem.eql(u8, color_node.name, "emphasis_3")) {
            decl.emphasis_3 = color;
        }
    }
    return decl;
}

fn playerIndex(name: []const u8) ?usize {
    if (!std.mem.startsWith(u8, name, "player_")) return null;
    const n = std.fmt.parseInt(usize, name["player_".len..], 10) catch return null;
    if (n < 1 or n > 10) return null;
    return n - 1;
}

fn parseMultiplayerColors(section_node: kdl.KdlNode, fallback: MultiplayerColors) MultiplayerColors {
    var colors = fallback;
    for (section_node.children) |color_node| {
        const idx = playerIndex(color_node.name) orelse continue;
        const color = parsePaletteColor(color_node) orelse continue;
        switch (idx) {
            0 => colors.player_1 = color,
            1 => colors.player_2 = color,
            2 => colors.player_3 = color,
            3 => colors.player_4 = color,
            4 => colors.player_5 = color,
            5 => colors.player_6 = color,
            6 => colors.player_7 = color,
            7 => colors.player_8 = color,
            8 => colors.player_9 = color,
            else => colors.player_10 = color,
        }
    }
    return colors;
}

/// Parse a single theme node into a `Theme`.
pub fn parseThemeNode(theme_node: kdl.KdlNode) Theme {
    if (isSimplePaletteTheme(theme_node)) {
        return .{ .styling = data.stylingFromPalette(parseSimplePalette(theme_node)) };
    }

    var s = data.DEFAULT_STYLES;
    for (theme_node.children) |section_node| {
        const name = section_node.name;
        if (std.mem.eql(u8, name, "multiplayer_user_colors")) {
            s.multiplayer_user_colors = parseMultiplayerColors(section_node, s.multiplayer_user_colors);
        } else if (std.mem.eql(u8, name, "frame_unselected")) {
            s.frame_unselected = parseStyleDeclaration(section_node, data.DEFAULT_STYLES.frame_selected);
        } else if (std.mem.eql(u8, name, "text_unselected")) {
            s.text_unselected = parseStyleDeclaration(section_node, s.text_unselected);
        } else if (std.mem.eql(u8, name, "text_selected")) {
            s.text_selected = parseStyleDeclaration(section_node, s.text_selected);
        } else if (std.mem.eql(u8, name, "ribbon_unselected")) {
            s.ribbon_unselected = parseStyleDeclaration(section_node, s.ribbon_unselected);
        } else if (std.mem.eql(u8, name, "ribbon_selected")) {
            s.ribbon_selected = parseStyleDeclaration(section_node, s.ribbon_selected);
        } else if (std.mem.eql(u8, name, "table_title")) {
            s.table_title = parseStyleDeclaration(section_node, s.table_title);
        } else if (std.mem.eql(u8, name, "table_cell_unselected")) {
            s.table_cell_unselected = parseStyleDeclaration(section_node, s.table_cell_unselected);
        } else if (std.mem.eql(u8, name, "table_cell_selected")) {
            s.table_cell_selected = parseStyleDeclaration(section_node, s.table_cell_selected);
        } else if (std.mem.eql(u8, name, "list_unselected")) {
            s.list_unselected = parseStyleDeclaration(section_node, s.list_unselected);
        } else if (std.mem.eql(u8, name, "list_selected")) {
            s.list_selected = parseStyleDeclaration(section_node, s.list_selected);
        } else if (std.mem.eql(u8, name, "frame_selected")) {
            s.frame_selected = parseStyleDeclaration(section_node, s.frame_selected);
        } else if (std.mem.eql(u8, name, "frame_highlight")) {
            s.frame_highlight = parseStyleDeclaration(section_node, s.frame_highlight);
        } else if (std.mem.eql(u8, name, "exit_code_success")) {
            s.exit_code_success = parseStyleDeclaration(section_node, s.exit_code_success);
        } else if (std.mem.eql(u8, name, "exit_code_error")) {
            s.exit_code_error = parseStyleDeclaration(section_node, s.exit_code_error);
        }
    }
    return .{ .styling = s };
}

/// Parse a `themes { ... }` node. Caller owns the returned map (free with
/// `deinitThemes`).
pub fn parseThemesNode(allocator: std.mem.Allocator, themes_node: kdl.KdlNode) Themes {
    var themes = Themes.init(allocator);
    for (themes_node.children) |theme_node| {
        const key = allocator.dupe(u8, theme_node.name) catch continue;
        if (themes.fetchRemove(key)) |old| allocator.free(old.key);
        themes.put(key, parseThemeNode(theme_node)) catch {
            allocator.free(key);
        };
    }
    return themes;
}

/// Copy every theme from `src` into `dst` (later definitions win).
/// `src` keeps ownership of its own keys.
pub fn mergeThemes(allocator: std.mem.Allocator, dst: *Themes, src: *const Themes) void {
    var it = src.iterator();
    while (it.next()) |entry| {
        const key = allocator.dupe(u8, entry.key_ptr.*) catch continue;
        if (dst.fetchRemove(key)) |old| allocator.free(old.key);
        dst.put(key, entry.value_ptr.*) catch {
            allocator.free(key);
        };
    }
}

/// Parse the `themes` block(s) of a KDL document.
pub fn parseThemesFromString(allocator: std.mem.Allocator, source: []const u8) Themes {
    var themes = Themes.init(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const nodes = kdl.parse(arena.allocator(), source) catch return themes;
    for (nodes) |node| {
        if (!std.mem.eql(u8, node.name, "themes")) continue;
        var parsed = parseThemesNode(allocator, node);
        mergeThemes(allocator, &themes, &parsed);
        deinitThemes(&parsed, allocator);
    }
    return themes;
}

/// Load every `*.kdl` file in `dir` into `themes` (later files win). Missing
/// or unreadable directories are ignored.
pub fn loadThemesFromDir(allocator: std.mem.Allocator, dir: []const u8, themes: *Themes) void {
    const CDir = struct {
        extern "c" fn opendir(path: [*:0]const u8) ?*std.c.DIR;
        extern "c" fn closedir(dir: *std.c.DIR) i32;
    };
    const z_dir = allocator.dupeSentinel(u8, dir, 0) catch return;
    defer allocator.free(z_dir);
    const handle = CDir.opendir(z_dir.ptr) orelse return;
    defer _ = CDir.closedir(handle);
    while (std.c.readdir(handle)) |entry| {
        const name = std.mem.sliceTo(&entry.name, 0);
        if (!std.mem.endsWith(u8, name, ".kdl")) continue;
        const path = std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, name }) catch continue;
        defer allocator.free(path);
        var parsed = parseThemesFromFile(allocator, path);
        mergeThemes(allocator, themes, &parsed);
        deinitThemes(&parsed, allocator);
    }
}

/// Parse a standalone theme file (its `themes { ... }` block).
pub fn parseThemesFromFile(allocator: std.mem.Allocator, path: []const u8) Themes {
    const Cio = struct {
        extern "c" fn open(path: [*:0]const u8, flags: i32, ...) i32;
        extern "c" fn read(fd: i32, buf: [*]u8, count: usize) isize;
        extern "c" fn lseek(fd: i32, offset: i64, whence: i32) i64;
        extern "c" fn close(fd: i32) i32;
    };
    var themes = Themes.init(allocator);
    const z_path = allocator.dupeSentinel(u8, path, 0) catch return themes;
    defer allocator.free(z_path);
    const fd = Cio.open(z_path.ptr, 0, @as(u32, 0)); // O_RDONLY
    if (fd < 0) return themes;
    defer _ = Cio.close(fd);
    const size = Cio.lseek(fd, 0, 2); // SEEK_END
    if (size <= 0 or size > 1024 * 1024) return themes;
    _ = Cio.lseek(fd, 0, 0); // SEEK_SET
    const buf = allocator.alloc(u8, @intCast(size)) catch return themes;
    defer allocator.free(buf);
    var total: usize = 0;
    while (total < buf.len) {
        const n = Cio.read(fd, buf.ptr + total, buf.len - total);
        if (n <= 0) return themes;
        total += @as(usize, @intCast(n));
    }
    themes.deinit();
    return parseThemesFromString(allocator, buf);
}

test "zeg utils input theme UiConfig 默认值" {
    const ui = UiConfig{};
    try std.testing.expect(ui.pane_frames == null);
    try std.testing.expect(ui.theme == null);
}

test "zeg utils input theme 简易调色板格式" {
    const alloc = std.testing.allocator;
    const src =
        \\themes {
        \\    gruvbox {
        \\        fg "#D5C4A1"
        \\        bg "#282828"
        \\        red "#CC241D"
        \\        green "#98971A"
        \\        yellow "#D79921"
        \\        blue "#3C8588"
        \\        magenta "#B16286"
        \\        cyan "#689D6A"
        \\        white "#FBF1C7"
        \\        orange "#D65D0E"
        \\        black "#3C3836"
        \\    }
        \\}
    ;
    var themes = parseThemesFromString(alloc, src);
    defer deinitThemes(&themes, alloc);
    const theme = themes.get("gruvbox") orelse return error.TestUnexpectedResult;
    // frame_selected.base comes from palette.green via stylingFromPalette
    try std.testing.expect(theme.styling.frame_selected.base == .rgb);
    try std.testing.expectEqual(@as(u8, 0x98), theme.styling.frame_selected.base.rgb.r);
}

test "zeg utils input theme 完整格式" {
    const alloc = std.testing.allocator;
    const src =
        \\themes {
        \\    full {
        \\        text_unselected {
        \\            base 204 202 194
        \\            background 19 23 33
        \\            emphasis_0 255 143 64
        \\            emphasis_1 115 184 255
        \\            emphasis_2 170 217 76
        \\            emphasis_3 210 166 255
        \\        }
        \\        frame_selected {
        \\            base 170 217 76
        \\            background 0
        \\            emphasis_0 255 143 64
        \\            emphasis_1 115 184 255
        \\            emphasis_2 210 166 255
        \\            emphasis_3 0
        \\        }
        \\        frame_highlight {
        \\            base 255 143 64
        \\            background 0
        \\            emphasis_0 210 166 255
        \\            emphasis_1 255 143 64
        \\            emphasis_2 255 143 64
        \\            emphasis_3 255 143 64
        \\        }
        \\        multiplayer_user_colors {
        \\            player_1 210 166 255
        \\            player_2 89 194 255
        \\        }
        \\    }
        \\}
    ;
    var themes = parseThemesFromString(alloc, src);
    defer deinitThemes(&themes, alloc);
    const theme = themes.get("full") orelse return error.TestUnexpectedResult;
    const fs = theme.styling.frame_selected;
    try std.testing.expectEqual(@as(u8, 170), fs.base.rgb.r);
    try std.testing.expectEqual(@as(u8, 217), fs.base.rgb.g);
    try std.testing.expectEqual(@as(u8, 76), fs.base.rgb.b);
    // background 0 -> eight_bit index 0
    try std.testing.expect(fs.background == .eight_bit);
    try std.testing.expectEqual(@as(u8, 0), fs.background.eight_bit);
    const fh = theme.styling.frame_highlight;
    try std.testing.expectEqual(@as(u8, 255), fh.base.rgb.r);
    // unspecified sections keep defaults
    try std.testing.expect(theme.styling.list_selected.base == .eight_bit);
    try std.testing.expectEqual(@as(u8, 210), theme.styling.multiplayer_user_colors.player_1.rgb.r);
    try std.testing.expect(theme.styling.multiplayer_user_colors.player_3.eight_bit == 99);
}

test "zeg utils input theme #RGB 短格式" {
    const c = parseHexColor("#f0a") orelse return error.TestUnexpectedResult;
    try std.testing.expect(c == .rgb);
    try std.testing.expectEqual(@as(u8, 0xff), c.rgb.r);
    try std.testing.expectEqual(@as(u8, 0x00), c.rgb.g);
    try std.testing.expectEqual(@as(u8, 0xaa), c.rgb.b);
}
