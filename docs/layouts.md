# Layouts (`-l/--layout`)

> Last updated: 2026-12-22

zeg can use `-l/--layout` when **creating a new session** to select a KDL layout
file or a built-in layout name. The layout controls the pane structure of the
content area:

```sh
zeg -l mylayout            # name: <config-dir>/layouts/mylayout.kdl
zeg -l ./dev.kdl           # file: absolute path, or relative to the current directory
zeg -s work -l dev.kdl     # create a session named work and apply the layout
```

You can also pass a layout when starting a server manually:

```sh
zeg server --socket /tmp/zeg-501/work.sock --layout ./dev.kdl
```

## Built-in layout names

The `LAYOUTS` section of `--help` lists these names (case-insensitive):

| Name | Content-area structure |
|------|------------------------|
| `default` | A single full-area shell |
| `ide` | Explorer on the left + “editor / (terminal + shell)” on the right |
| `ide-bottom` | Editor on top + terminal below (JetBrains bottom-terminal style) |
| `vscode` | Explorer sidebar on the left (20%) + “editor / terminal” on the right (70% / 30%) |
| `columns` | Three side-by-side columns |
| `quad` | 2×2 grid |
| `dashboard` | Editor on top + explorer / center / right below |

`ide`, `vscode`, and `dashboard` define `role="explorer"` and
`role="editor"`: the explorer runs the built-in file tree, and the editor is the
stacked target for opening files. `default`, `ide-bottom`, `columns`, and `quad`
do not define roles.

```sh
zeg -l ide            # built-in IDE style
zeg -l vscode         # VS Code style: explorer | editor / terminal
zeg -l quad -s work   # create a work session with a 2x2 grid
```

## Scope

- **Only new sessions are affected.** If the target session is already running,
  `zeg attach` only attaches; the layout is ignored and a message is printed on
  stderr:
  `--layout applies only when creating a new session; ...`
- When `NAME`/`--socket` is omitted, `zeg` or `zeg attach` with `-l` **skips the
  session picker** and creates a new session directly (so a layout is never
  silently ignored after choosing from the list).
- **Only the content area is affected** (the region between the tab bar and the
  status bar). zeg's tab bar and status bar are always built in; entries such as
  `pane { plugin location="zeg:tab-bar" }` or `status-bar` in a layout are
  **ignored automatically**, whether present or not.

## Layout name resolution

`-l` values are resolved in this order:

1. A case-insensitive `default`: use the built-in default layout (one shell
   pane).
2. A built-in preset name (the value contains no `/` and does not end in
   `.kdl`): load the built-in layout.
3. An existing file (absolute path, or relative to the current directory): use
   that file.
4. A name: search `layouts/<name>.kdl` under `--config-dir`, then under the
   default config directory (`$XDG_CONFIG_HOME/zeg` or `~/.config/zeg`).

If a custom file has the same name as a built-in preset, use a path form (for
example `-l ./ide.kdl`). A missing layout reports an error and exits non-zero;
zeg never silently creates a session without the requested layout.

## Supported KDL subset

### `split_direction` semantics

The name describes the **split axis**, not the arrangement of child panes:

| `split_direction` | Split axis | Child arrangement |
|---|---|---|
| `"vertical"` | Vertical line | Side-by-side columns (left/right) |
| `"horizontal"` | Horizontal line | Stacked rows (top/bottom) |
| omitted | — | Stacked rows (default) |

Nested containers split their **own rectangle**; child containers then split
inside their own rectangles. A 2×2 grid therefore means “split into two rows,
then split each row into two columns”:

```kdl
layout {
    pane split_direction="horizontal" {      // two rows
        pane split_direction="vertical" {    // top row, two columns
            pane name="top-left"
            pane name="top-right"
        }
        pane split_direction="vertical" {    // bottom row, two columns
            pane name="bottom-left"
            pane name="bottom-right"
        }
    }
}
```

### Properties

| Property | Effect |
|---|---|
| `command="..."` | Executed through `$SHELL -c`; arguments, quoting, and pipes are supported |
| `close_on_exit=true\|false` | Close the pane when the command exits; default `false` keeps the pane with an exit notice |
| `role="..."` | Stable layout role; currently `explorer` / `editor` |
| `name="..."` | Pane title (default `Pane #N`) |
| `cwd="..."` | Working directory |
| `size="N%"` | Pane's share of its parent container (percentage) |
| `split_direction=...` | Split axis for this container (see table above) |

Sibling panes without `size` share the remaining space evenly. Example (IDE
style: editor on the left at 60%, two panes on the right):

```kdl
layout {
    pane split_direction="vertical" {
        pane command="nvim" name="editor" size="60%" close_on_exit=true
        pane split_direction="horizontal" {
            pane command="sh -c 'npm run dev'" name="dev"
            // A pane without command starts the default shell; cwd sets its directory
            pane name="shell" cwd="/path/to/project"
        }
    }
}
```

`close_on_exit` only matters for panes with a `command`: with the default
`false`, the pane remains after the command ends and shows
`[Process exited with code N]`; with `true`, the pane closes as soon as the
command exits. On a non-zero exit or signal, the pane keeps the actual
error/crash output and appends the exit notice, so diagnostics are not lost;
only a successful exit clears the screen for the notice.

```sh
zeg -l ./dev.kdl -s work
```

### File tree and roles

A pane with `role="explorer"` can run the built-in file-tree TUI:

```kdl
layout {
    pane split_direction="vertical" {
        pane name="explorer" role="explorer" size="20%" command="zeg file-tree --root . --target-role editor"
        pane name="editor" role="editor" size="80%"
    }
}
```

A bare `zeg` in the command (for example `command="zeg file-tree ..."`) is
resolved to the **running zeg executable** instead of relying on `PATH`. Thus
`./zeg -l ide` works even when the launch directory is not in `PATH`.

Layout-created explorers automatically receive `--no-quit`: they stay for the
lifetime of the zeg session, and `q` / `Ctrl+C` / `Esc` do not exit them. Use
`Ctrl+e` to toggle the explorer (closes it when focused) or close the pane
another way. A manually started `zeg file-tree` or an explorer created with
`Ctrl+e` still exits normally with `q` / `Ctrl+C` / `Esc`.

Pressing Enter or double-clicking a **text file** runs:

```sh
zeg edit --stacked --target-role editor <file>
```

and creates a stacked editor pane on the tab's `role="editor"` pane; it does
not replace the editor pane itself and sends no RPC to an existing editor. If
that file is already open in a pane, zeg switches to it and focuses it instead
of creating a second editor. Without an `editor` role, the editor is stacked on
the explorer's directly adjacent right pane, then left pane; if neither exists
it opens as a normal split on the explorer's right (never above or below).
`Ctrl+x` reaches the editor directly (it is not a zeg binding), so nano and
pico need no LOCKED mode.
Pressing Enter on a directory makes that directory the file-tree root;
Enter/double-click on a non-text file copies its absolute path, while `y`
copies the complete path of any selected file or directory; `d` exposes the
selected regular file for download (browser in a web terminal; `zeg attach
--url` saves it into `<user Downloads>/zeg` and shows the path or error on the
status bar). Copies go to both
the system clipboard and zeg's in-memory clipboard: `copy_command` (injected as
`pbcopy` on macOS when unset) handles the system clipboard, and OSC 52 lets the
server mirror the text into the in-memory clipboard. `Cmd+V` and zeg's `Ctrl+V`
can both paste it. OSC 52 requires a host terminal that supports it; when it is
unsupported (for example macOS Terminal.app), the default `pbcopy` still covers
the system clipboard. The file tree uses a normal terminal pane, so keyboard,
mouse, and Web clients all use the existing terminal pipeline. The bottom hint
line is always shown. The file tree can only run inside a zeg pane; it cannot
be started from a plain shell and does not accept `-s/--session` or `--socket`.

Every terminal pane's child receives `ZEG_PANE_ID` and `ZEG_TAB_ID`; panes with
a `role` also receive `ZEG_PANE_ROLE`. The file tree uses this information to
avoid targeting itself and to locate its tab for future extensions.

If a layout contains only bar/plugin entries or an empty `layout {}`, zeg keeps
the default single pane and never leaves an empty tab. Focus goes to the first
pane in reading order by default.

## Startup timing

The server parses the layout and builds the pane tree at startup, but **does not
spawn PTYs immediately**. It waits for the first client to connect and report
the real terminal size, then spawns every layout pane's shell/command together,
avoiding a shell redraw at the default 80×24 size. If the session closes before
a client connects, the pending spawn list is released with the screen thread.

## Limitations

- Only tiled terminal panes are created; `floating_panes`, swap layouts,
  `tab_template`, `pane_template`, and custom tab/status bars are ignored (the
  chrome is always built in). A “bar pane” containing only plugins does not
  create a terminal pane either.
- `size="N%"` is honored; fixed sizes such as `size=5` and
  `borderless`/`focus` do not take effect yet (fixed-size panes are treated as
  an equal share of the remaining space).
- Multi-tab layouts (`tabs { tab { ... } }`) use only the first tab and merge it
  into the first tab of the new session.
