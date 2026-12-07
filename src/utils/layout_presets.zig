/// Built-in layout presets selectable with `-l/--layout <name>` (and the
/// `--layout` option).
///
/// Presets describe only the content area between zeg's built-in tab bar and
/// status bar, using the KDL subset understood by `LayoutApplier` (tiled
/// panes with `split_direction`/`name`). They are applied only when a command
/// creates a new session.
///
/// `split_direction` follows zeg's semantics (the axis being split, not the
/// arrangement of the children):
///   * `"vertical"`   → children side by side (columns)
///   * `"horizontal"` → children stacked top/bottom (rows)
const std = @import("std");

pub const Preset = struct {
    /// Name accepted by `--layout`.
    name: []const u8,
    /// One-line description shown in `--help`.
    description: []const u8,
    /// Number of terminal panes the preset creates (used by tests).
    pane_count: u32,
    /// KDL source.
    kdl: []const u8,
};

/// Single full-area shell (the default when no layout flag is given).
pub const default_kdl =
    \\layout {
    \\    pane name="shell"
    \\}
;

/// Editor pane on the left, right column split into terminal + shell.
/// The explorer is a built-in file-tree TUI; the editor pane is the stacked
/// target for file-open requests.
pub const ide_kdl =
    \\layout {
    \\    pane split_direction="vertical" {
    \\        pane name="explorer" role="explorer" size="20%" command="zeg file-tree --root . --target-role editor"
    \\        pane split_direction="horizontal" {
    \\            pane name="editor" role="editor" size="65%"
    \\            pane split_direction="vertical" {
    \\                pane name="terminal"
    \\                pane name="shell"
    \\            }
    \\        }
    \\    }
    \\}
;

/// Editor on top, terminal below (VS Code / JetBrains bottom terminal style).
pub const ide_bottom_kdl =
    \\layout {
    \\    pane split_direction="horizontal" {
    \\        pane name="editor" size="70%"
    \\        pane name="terminal"
    \\    }
    \\}
;

/// VS Code style: explorer sidebar, editor above a terminal on the right.
pub const vscode_kdl =
    \\layout {
    \\    pane split_direction="vertical" {
    \\        pane name="explorer" role="explorer" size="20%" command="zeg file-tree --root . --target-role editor"
    \\        pane split_direction="horizontal" {
    \\            pane name="editor" role="editor" size="70%"
    \\            pane name="terminal"
    \\        }
    \\    }
    \\}
;

/// Three equal columns.
pub const columns_kdl =
    \\layout {
    \\    pane split_direction="vertical" {
    \\        pane name="left"
    \\        pane name="center"
    \\        pane name="right"
    \\    }
    \\}
;

/// 2x2 grid: two rows, each with two columns.
pub const quad_kdl =
    \\layout {
    \\    pane split_direction="horizontal" {
    \\        pane split_direction="vertical" {
    \\            pane name="top-left"
    \\            pane name="top-right"
    \\        }
    \\        pane split_direction="vertical" {
    \\            pane name="bottom-left"
    \\            pane name="bottom-right"
    \\        }
    \\    }
    \\}
;

/// Dashboard: main editor on top, explorer + two panes below.
pub const dashboard_kdl =
    \\layout {
    \\    pane split_direction="horizontal" {
    \\        pane name="editor" role="editor" size="50%"
    \\        pane split_direction="vertical" {
    \\            pane name="explorer" role="explorer" command="zeg file-tree --root . --target-role editor"
    \\            pane name="center"
    \\            pane name="right"
    \\        }
    \\    }
    \\}
;

pub const presets = [_]Preset{
    .{ .name = "default", .description = "one full-area shell", .pane_count = 1, .kdl = default_kdl },
    .{ .name = "ide", .description = "editor, terminal and file explorer", .pane_count = 4, .kdl = ide_kdl },
    .{ .name = "ide-bottom", .description = "editor on top, terminal below", .pane_count = 2, .kdl = ide_bottom_kdl },
    .{ .name = "vscode", .description = "explorer + editor + terminal", .pane_count = 3, .kdl = vscode_kdl },
    .{ .name = "columns", .description = "three side-by-side panes", .pane_count = 3, .kdl = columns_kdl },
    .{ .name = "quad", .description = "2x2 grid", .pane_count = 4, .kdl = quad_kdl },
    .{ .name = "dashboard", .description = "editor on top, explorer + two panes below", .pane_count = 4, .kdl = dashboard_kdl },
};

/// Case-insensitive lookup of a built-in preset name.
pub fn find(name: []const u8) ?*const Preset {
    for (&presets) |*p| {
        if (std.ascii.eqlIgnoreCase(p.name, name)) return p;
    }
    return null;
}

test "zeg utils layout_presets 查找大小写不敏感" {
    try std.testing.expect(find("ide") != null);
    try std.testing.expect(find("IDE") != null);
    try std.testing.expect(find("Quad") != null);
    try std.testing.expect(find("no-such-preset") == null);
    try std.testing.expectEqualStrings("ide", find("Ide").?.name);
}
