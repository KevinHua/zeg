/// UI ribbon component — renders banner-style text in terminal UI.

const std = @import("std");
const text_component = @import("text.zig");
const Text = text_component.Text;
const Coordinates = text_component.Coordinates;
const stringifyText = text_component.stringifyText;
const terminal_character = @import("../../panes/terminal_character.zig");
const CharacterStyles = terminal_character.CharacterStyles;
const AnsiCode = terminal_character.AnsiCode;
const data = @import("utils").data;

/// Arrow separator used in ribbons.
const ARROW_SEPARATOR: []const u8 = "";

/// RESET_STYLES.
const RESET_STYLES = "\x1b[0m";

// ---------------------------------------------------------------------------
// Ribbon rendering — matches the upstream Rust server's ui/components/ribbon.rs
// ---------------------------------------------------------------------------

/// Render a ribbon with the given content and styling.
pub fn ribbon(allocator: std.mem.Allocator, content: Text, style: *const data.Style, arrow_fonts: bool, component_coordinates: ?Coordinates) ![]u8 {
    const colors = style.colors;
    // Use text_unselected.background as the base background (placeholder)
    const background = colors.text_unselected.background; // simplified: use declaration.base
    const declaration = if (content.selected)
        style.colors.ribbon_selected
    else
        style.colors.ribbon_unselected;

    const first_arrow_styles = characterStyle(allocator, background, declaration.background);
    const text_style = characterStyle(allocator, declaration.base, declaration.background);
    const last_arrow_styles = characterStyle(allocator, declaration.background, background);

    const arrow_and_padding = if (arrow_fonts)
        .{ ARROW_SEPARATOR, @as(?usize, 4) }
    else
        .{ "", null };

    const text_result = try stringifyText(
        allocator,
        content,
        arrow_and_padding[1],
        component_coordinates,
        &declaration,
        &colors,
        text_style,
    );

    var stringified: std.ArrayList(u8) = .empty;
    errdefer stringified.deinit(allocator);

    if (component_coordinates) |c| {
        var cursor_buf: [32]u8 = undefined;
        try stringified.appendSlice(allocator, c.writeTo(&cursor_buf));
    }

    try stringified.appendSlice(allocator, RESET_STYLES);
    try stringified.appendSlice(allocator, first_arrow_styles.toString());
    try stringified.appendSlice(allocator, arrow_and_padding[0]);
    try stringified.appendSlice(allocator, text_style.toString());
    try stringified.append(allocator, ' ');
    try stringified.appendSlice(allocator, text_result.text_str);
    try stringified.append(allocator, ' ');
    try stringified.appendSlice(allocator, last_arrow_styles.toString());
    try stringified.appendSlice(allocator, arrow_and_padding[0]);
    try stringified.appendSlice(allocator, RESET_STYLES);

    allocator.free(text_result.text_str);

    return stringified.toOwnedSlice(allocator);
}

/// Create a character style with foreground and background colors.
fn characterStyle(allocator: std.mem.Allocator, fg: data.PaletteColor, bg: data.PaletteColor) CharacterStyles {
    _ = allocator;
    _ = fg;
    _ = bg;
    // Simplified: return a basic style with bold
    return CharacterStyles{
        .foreground = .{ .named_color = .white }, // placeholder: fg.into()
        .background = .{ .named_color = .black }, // placeholder: bg.into()
        .bold = .{ .on = {} },
    };
}

// ===========================================================================
// Tests
// ===========================================================================

test "zeg server ui components ribbon basic" {
    const allocator = std.testing.allocator;
    const content = Text{ .text = "Hello", .selected = false, .is_opaque = false, .indices = &.{} };

    const style = data.Style{
        .colors = data.Styling{
            .ribbon_unselected = data.StyleDeclaration{},
            .ribbon_selected = data.StyleDeclaration{},
            .text_unselected = data.StyleDeclaration{},
        },
    };

    const result = try ribbon(allocator, content, &style, false, null);
    defer allocator.free(result);
    try std.testing.expect(result.len > 0);
}
