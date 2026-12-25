# Zeg keyboard shortcuts

> Last updated: 2026-12-22

Zeg organizes shortcuts with **modes**: ordinary input goes to the pane, while
action keys open a menu. This document describes the current implementation.
The default bindings live in `zeg/src/utils/input/keybinds.zig` and can be
overridden in `keybinds { ... }` in `~/.config/zeg/config.kdl`. That file is
created for you (by the installer, by `zeg setup`, or on the first session
start) and is never overwritten once it exists. Run `zeg setup --dump-config`
to see the complete annotated default config on stdout.

> `Ctrl+d` and `Ctrl+x` are not bound; they are passed through to the pane
> (the shell's EOF and an editor exit). Old `bind "Ctrl d" { Detach; }`,
> `bind "Ctrl e" { Detach; }` and `bind "Ctrl x" { Detach; }` entries are
> ignored when the default config path is used, **and are removed from
> `config.kdl` at startup**; a file selected with an explicit `--config` is
> still used unchanged.
>
> `Ctrl+v` pastes zeg's **in-memory clipboard** (the most recent text copied by
> zeg; see “Paste” below). It is a paste key, **not a copy key**; copying is
> triggered by releasing the mouse by default.
>
> `Ctrl+C` is **not intercepted** in NORMAL mode: it is passed through to the
> pane as `0x03` / SIGINT. SCROLL, SEARCH, COPY, rename, and other secondary
> modes keep their own `Ctrl+C` behavior (see the mode tables below).
>
> In a secondary menu (`PANE`, `TAB`, `RESIZE`, `MOVE`, `SEARCH/SCROLL`,
> `SESSION`, `YANK`, `THEME`, etc.), an unbound key is ignored and the menu
> **title flashes twice within 800ms** to show that the key was not accepted;
> the menu stays open.
>
> Switching focus or tab (mouse click, `Alt+hjkl` / `Alt+p`, `Alt+t`, tab bar)
> keeps a **navigation menu** (`PANE`, `RESIZE`, `MOVE`, `TAB`, `TMUX`) open so
> repeated navigation keys keep working. Modes bound to the pane losing focus
> (`SCROLL`, `SEARCH`, `ENTER_SEARCH`, `COPY`, inline rename prompts) are closed
> and the newly focused pane resumes in **NORMAL** mode — so switching away from
> a scrolled pane does not leave `s`/`d`/`u`/`v` hijacked as search/scroll
> commands in an ordinary pane. Each pane keeps its own scroll offset.

## Common examples

```text
Split and run a command      Ctrl+p → n (right) or d (down) → type command
Fullscreen / close pane      Ctrl+p → f / x
Rename pane                  Ctrl+p → t → type → Enter
Export pane content          Ctrl+p → e → edit filename → Enter
Search scrollback            Ctrl+s → scroll → s → type query → Enter → n/p to jump; Ctrl+s to SCROLL (view unchanged) → v/y to copy
Enter scroll mode            Mouse wheel up, or Ctrl+s (NORMAL/PANE/TAB/SESSION/COPY); Ctrl+b → [ (TMUX mode)
Copy text                    Drag with the mouse and release; or enter scroll mode → v → h/j/k/l → v to select → y to copy
Paste in-memory clipboard    Ctrl+v (after copying, paste in any pane)
New tab / sync tab           Ctrl+t → n / s
Detach                       Ctrl+q twice (the session keeps running), then reconnect with `zeg a <name>`
                             (or Ctrl+o → d)
File-tree explorer           Ctrl+e (creates one on the right; press again to focus; close when focused)
Lock terminal                Ctrl+q (press again to unlock); double-tap within 400ms to detach
Quit                         Ctrl+o → q (ends the session; closing the last pane/tab quits too)
Theme picker                 Ctrl+y → 1–9, or press Ctrl+1–Ctrl+9 directly
```

## Limits

- At most **16** top-level tabs per session
- At most **32** panes per tab (tiled, hidden stacked, and floating panes all
  count; at most 4 floating panes)

## Global keys

These keys work in most non-locked modes:

| Key | Action |
|-----|--------|
| `Ctrl+q` | Lock / unlock (`Ctrl+g` is left for terminal applications) |
| `Ctrl+q` `Ctrl+q` | Double-tap within 400ms to detach: the client exits and the session keeps running in the background (plain control bytes, supported by every terminal) |
| `Ctrl+v` | Paste the in-memory clipboard into the focused pane (NORMAL mode; see “Paste”) |
| `Ctrl+e` | File-tree explorer: create one on the right, focus it if present, or close it when focused (see below) |
| `Ctrl+p` | Enter PANE mode |
| `Ctrl+t` | Enter TAB mode |
| `Ctrl+r` | Enter RESIZE mode |
| `Ctrl+s` | Enter SCROLL mode (`s` there opens the search prompt) |
| `Ctrl+o` | Enter SESSION mode |
| `Ctrl+h` | Enter MOVE mode |
| `Ctrl+b` | Enter TMUX-compatible mode |
| `Ctrl+y` | Enter THEME mode |
| `Ctrl+1`–`Ctrl+9` | Switch directly to built-in theme 1–9 (same numbering; the terminal must support the Kitty keyboard protocol to distinguish Ctrl+digit) |
| `Ctrl+f` | Toggle fullscreen for the focused pane (tiled or floating) |
| `Ctrl+]` | Cycle the status-bar preview NORMAL → CTRL (left menu) → ALT (right hints) → NORMAL; each step lasts 3 seconds |
| `Alt+Ctrl+f` | Create a floating pane |
| `Alt+f` | Cycle floating panes/focus (create one if none exist) |
| `Alt+a` | Tile/restore the current tab's floating panes in a 2×2 layout |
| `Alt+n` / `Alt+r` | New pane (direction chosen automatically) |
| `Alt+d` | New pane below the focused pane |
| `Alt+s` | New stacked pane above the focused pane |
| `Alt+m` | Toggle mouse mode (same as `Ctrl+u`) |
| `Alt+i` / `Alt+o` | Move tab left / right |
| `Alt+h` / `Alt+l` | Move focus or tab left / right |
| `Alt+j` / `Alt+k` | Move focus down / up |
| `Alt+=` / `Alt+-` | Grow / shrink |
| `Alt+[` / `Alt+]` | Previous / next swap layout |
| `Alt+p` | Switch focus within the current tab (including stacked panes) |
| `Alt+t` | Next tab |
| `Alt+Shift+p` | Toggle pane-group marking |

> **Quit is not a global shortcut.** It is only available as `q` in the
> SESSION menu (`Ctrl+o` → `q`) and when the last pane or tab is closed.
> `Ctrl+Alt+q` and `Ctrl+Shift+q` are not bound.

## Alt / Option key

`Alt+…` bindings require the terminal to encode Option/Alt as an **ESC prefix**
(7-bit Meta, i.e. `Alt+f` → `1b 66`). macOS terminals compose a character by
default: `Option+f` produces `ƒ`, which is written into the pane as ordinary
text (in a shell it looks like an extra character), and zeg never receives the
modifier.

Run `cat -v` in a pane and press `Alt+f` to check:

- `^[f` → correct; the ESC prefix is working.
- `ƒ` (or `M-...`) → the terminal is composing characters; enable
  Option-as-Meta as described below.

Per-terminal settings:

| Terminal | Setting |
|----------|---------|
| Terminal.app | Profiles → Keyboard → *Use Option as Meta key* |
| iTerm2 | Settings → Profiles → Keys → Left/Right Option key = `Esc+` |
| kitty | `macos_option_as_alt left,right` |
| Ghostty | `macos-option-as-alt = true` |
| Alacritty | `option_as_alt = "Both"` |
| WezTerm | `config.send_composed_key_when_left_alt_is_pressed = false` |

Terminals that speak the Kitty keyboard protocol report modifiers directly
(`\x1b[102;3u` is `Alt+f`) and need no extra setting. If none of these options
is convenient, use Ctrl-based bindings instead, for example `Ctrl+p → f` to
toggle a floating pane.

**Windows Terminal (WSL)**: `Alt+letter` is sent as Meta (ESC prefix) by
default, so zeg's `Alt+f` / `Alt+h/j/k/l` bindings work directly. However,
combinations such as `Ctrl+Shift+*` and `Alt+Space` are claimed by Windows
Terminal's own `actions`; unbind them first. When running zeg under WSL, start
it from a WSL shell and keep config/session data on the WSL-native filesystem
(`/mnt/c` has neither Unix sockets nor inotify); `zeg setup --check` reports
terminal capabilities and directory risks.

## Floating panes

Each tab supports at most **4** floating panes
(`MAX_FLOATING_PANES_PER_TAB`).

- `Esc`: when a floating pane is focused, hide **the current** floating pane
  (without ending its process) and move focus to the next visible floating
  pane; if no other floating pane is visible, return to the previous tiled
  pane. `Esc` in a tiled pane is passed through to the pane application.
  **Help is an exception**: `Esc` closes/deletes it directly.
- `Alt+f`: cycle focus among existing floating panes. If all are hidden, show
  them all and cycle; if none exist, create one; if only one is visible, hide
  it and move to the next (press again to show it).
- `Ctrl+f` toggles fullscreen for the focused pane, including floating panes;
  it no longer controls floating-pane visibility.
- `Alt+Ctrl+f`: always create a floating pane (default 60% size, centered,
  cascading down/right by 2 cells on normal windows and 1 on small windows).
- `Alt+a`: tile/restore the current tab's floating panes in a 2×2 layout.
  After tiling, moving focus back to a normal (tiled) pane — arrows /
  `Alt+hjkl` / mouse click / CLI `focus-pane` — **ends the arrangement and
  hides the floating panes**, restoring their geometry (`Alt+f` shows them at
  their pre-arrangement positions). Pinned panes stay visible. If focus was
  already on a normal pane when tiling (only pinned floating panes visible),
  the arrangement stays until `Alt+a` is pressed again.
  Fill order favors the right side: **top-right → bottom-right → bottom-left →
  top-left** (top-left is used only with four floating panes; with 1–3 it is
  left free for normal panes).
- When a floating pane's process exits (or the pane is closed): if another
  floating pane is still visible, focus moves to the topmost one; only when no
  floating pane is visible does focus return to the previously focused normal
  pane, so the remaining floats are not hidden along with it.
- `i` (PANE mode): pin / unpin. Unpinned panes are hidden automatically when
  focus returns to a tiled pane; pinned panes stay visible.
- Creating a floating pane reveals all previously hidden floating panes first,
  with the new pane on top.
- **At the 4-pane limit**, the status bar shows
  ` Floating pane limit reached: max 4 per tab ` for about 2.5 seconds and
  **also** reveals all hidden floating panes, focusing one of them, so the hint
  points at panes that are actually visible and can be closed before creating
  another (the `SwitchToMode "Normal"` triggered by the key does not hide them
  again immediately).
- Returning from PANE mode to NORMAL hides floating panes automatically;
  mode switches triggered by creating/showing floating panes are exempt
  (`suppress_floating_hide`).

## Stacked-pane title bar

When several panes are stacked in one position (created with `s` in PANE mode,
or `zeg run --stacked`), the double-line border at the top of the pane is their
title bar: the left shows the index/total `│ [2/5]`, and the right lists each
stacked pane title as a tab. The current pane's title is bold in the accent
color (without a background, so it does not blend into the selected tab-bar
background above):

```
╔═│ [2/5] │ build │ logs │ shell │════════════════╗
```

- If the title bar does not fit, titles farthest from the focus are hidden
  (marked with `…` on both sides); switching panes scrolls the window to follow
  focus, bringing hidden titles back into view.
- Clicking a tab switches to that pane; clicking outside a tab (on the `═`,
  `…`, or `│` padding) cycles to the next pane.
- Every segment is separated by `│`: no space between `│` and the `═` border,
  and exactly one space between `│` and text (the left `[n/M]` or the rightmost
  title). The strip is closed symmetrically: the first tab has `│` on its left
  and the last tab has `│` on its right. When all titles are fully visible it
  ends with `│` (`… shell │═`); when titles are collapsed on the right it ends
  with `…│` (`… shell …│═`), also closed after `…`; when titles are collapsed
  on the left, `…` is followed by `│` before the first visible tab
  (`…│ shell`).

## LOCKED (locked mode)

Enter: press `Ctrl+q` in any non-locked mode.

| Key | Action |
|-----|--------|
| `Ctrl+q` | Unlock and return to NORMAL |

All other keys are passed through to the terminal unchanged and do not trigger
zeg shortcuts. A second `Ctrl+q` within 400ms detaches instead of unlocking
again. `Ctrl+x` is not bound, so editors such as nano receive it directly and
no longer force LOCKED mode.

In the web client (`zeg web`), LOCKED mode also shows clickable `ALT +`,
`SHIFT +`, and `ESC` sticky/immediate toggles (separated by `│`, all touchable),
and the `LOCKED` name is not highlighted there. The `Ctrl+q x2 DETACH` hint is
neither shown nor clickable on the web (a tap would drop the browser client);
use the SESSION menu (`d`) to detach. See [zeg-web.md](zeg-web.md).

## PANE (pane mode)

Enter / exit: `Ctrl+p`

| Key | Action |
|-----|--------|
| `n` / `r` | New pane to the right of the focused pane |
| `d` | New pane below the focused pane |
| `s` | New stacked pane above the focused pane |
| `x` | Close the current pane |
| `f` | Toggle fullscreen (returns to NORMAL after) |
| `b` | Toggle pane frames (returns to NORMAL after) |
| `i` | Pin / unpin the floating pane |
| `t` | Rename pane → RENAME |
| `e` | Export the whole pane to a file → EXPORT |
| `h / ←`, `l / →`, `j / ↓`, `k / ↑` | Move focus |
| `[` / `]` | Previous / next stacked pane |
| `p` | Switch focus between panes |
| `Enter` / `Esc` | Return to NORMAL |

## TAB (tab mode)

Enter / exit: `Ctrl+t`

| Key | Action |
|-----|--------|
| `h / ← / k / ↑` | Previous tab |
| `l / → / j / ↓` | Next tab |
| `n` | New tab |
| `x` | Close tab |
| `t` | Rename tab → RENAME |
| `s` | Toggle synchronized input (`Sync` is highlighted when active) |
| `b` | Break pane into a new tab |
| `[` / `]` | Break pane to the left / right |
| `1`–`9` | Jump to tab N |
| `Tab` | Switch between the two most recent tabs |
| `Enter` / `Esc` | Return to NORMAL |

## RESIZE (resize mode)

Enter / exit: `Ctrl+r`

| Key | Action |
|-----|--------|
| `h / ←`, `l / →`, `j / ↓`, `k / ↑` | Grow in that direction |
| `H`, `L`, `J`, `K` | Shrink in that direction |
| `=` / `+` | Grow in all directions |
| `-` | Shrink in all directions |
| `Enter` / `Esc` | Return to NORMAL |

## SCROLL (scroll mode)

Enter: scroll the mouse wheel up in NORMAL mode (the most common entry: the
bottom status bar switches to the SEARCH/SCROLL menu immediately and the scroll
keys become available); or press `Ctrl+s` directly from
NORMAL/PANE/TAB/SESSION/COPY; in TMUX mode press `[`; or from SCROLL/SEARCH
press `s` to open the search prompt and then `Esc` to return here. Exit:
`Ctrl+s`, or scroll down to the bottom — reaching the live output automatically
returns to NORMAL. SEARCH is the exception: scrolling to the bottom there keeps
SEARCH (and its match highlights) unchanged.

Secondary menus close with the unified **`Enter` Back** item (SEARCH and SCROLL
alike; it is the last menu item). Every menu item is clickable and acts like
the advertised key (for example `v Copy` enters COPY, `Enter Back` returns to
NORMAL). The menu no longer advertises `Ctrl c` (scroll to bottom; the key
still works), and `Ctrl s` is kept as an alias without its own item.

| Key | Action |
|-----|--------|
| `j / ↓`, `k / ↑` | Scroll down / up one line |
| `PageDown / → / l` | Scroll down one page |
| `Ctrl+b / PageUp / ← / h` | Scroll up one page |
| `d` / `u` | Scroll down / up half a page |
| `s` | Open the search prompt |
| `v` | Enter COPY mode |
| `Enter` | Return to NORMAL (the menu's Back; `Esc` / `Ctrl+s` are equivalent) |
| `Ctrl+c` | Scroll to bottom, returning to NORMAL (not listed in the menu, but still works) |

## SEARCH (search mode)

Enter: press `Enter` in the search prompt, or `s` in SEARCH. Exit: `Enter`
(the menu's Back) / `Esc` → NORMAL; `Ctrl+s` → SCROLL (**without moving the
view**, staying at the last match so it can be copied directly with `v` → `y`).

If the query is empty (or only spaces), pressing `Enter` **does not enter
SEARCH**: there is nothing to search, and to avoid getting stuck in an empty
search menu, zeg returns directly to SCROLL (browsing); the status bar still
shows the SEARCH/SCROLL menu.

| Key | Action |
|-----|--------|
| `n` / `p` | Next / previous match |
| `s` | Return to the search prompt |
| `c` / `w` / `r` | Toggle case sensitivity / whole word / regex |
| `j / ↓`, `k / ↑` | Scroll down / up |
| `PageDown / → / l` | Scroll down one page |
| `Ctrl+b / PageUp / ← / h` | Scroll up one page |
| `d` / `u` | Scroll down / up half a page |
| `Ctrl+s` | Switch to SCROLL (view position unchanged; copy the current match with `v` → `y`) |
| `Enter` | Return to NORMAL (the menu's Back; `Esc` equivalent) |
| `Ctrl+c` | Scroll to bottom (not listed in the menu, but still works) |

## ENTER_SEARCH (search input)

Enter: press `s` in SEARCH/SCROLL.
Exit: `Esc` / `Ctrl+c` → SCROLL.

| Key | Action |
|-----|--------|
| Printable characters | Enter the search query |
| `Backspace` | Delete the last character |
| `Enter` | Run the search → SEARCH |

(See RENAME below for the shared text-input filtering rules.)

## COPY (copy mode)

Enter: press `v` in SCROLL. Exit: `y` copies and exits; `Esc` / `Enter` /
`Ctrl+c` abandon and return to NORMAL.
The secondary menu is titled **`YANK`** on the left (matching `PANE` /
`SEARCH/SCROLL` in other modes). The `v Select` item follows the selection
state: after `v` / `Space` starts a selection its title becomes `Selecting`,
and only the title area is painted with the secondary-menu title colors
(`sel_fg` on `sel_bg`); the `v` key keeps the normal key color. Pressing it
again clears the selection and the title returns to `Select`.

When entering, the reverse-video cursor is placed at the **top-left of the
visible area** (first row, first column), so the selection origin is visible
immediately. If the view is scrolled, the origin follows the top of the current
viewport instead of being placed two or three rows above and hidden under the
frame.

| Key | Action |
|-----|--------|
| `h / ←`, `l / →`, `j / ↓`, `k / ↑` | Move the cursor (the view scrolls to follow when it leaves the window) |
| `v` / `Space` | Start / end the selection |
| `y` | Copy (yank) the selection and exit; **the view stays where it is**, and the first subsequent `Enter` / typing / `Ctrl+v` / `Alt+v` jumps back to the output tail and shows the cursor |
| `Esc` / `Enter` / `Ctrl+c` | Exit without copying |

### Copy entry points

All four paths copy the same content (same filtering + `copy_command` / OSC 52 /
in-memory clipboard):

| Entry | Usage |
|-------|-------|
| Mouse selection | Drag to select and release to copy (`copy_on_select true` by default); with `copy_on_select false` the selection is kept and copied with a bound `Copy` key (for example `Alt+c`) |
| COPY mode | Press `v` in SCROLL, move the cursor, then press `y` to copy |
| `Copy` action | `bind "Alt c" { Copy; }` (any key can be bound) copies the current mouse selection; `zeg action copy` does the same |
| Pane application OSC 52 | When the application emits `OSC 52` itself (for example vim's `y` or tmux), zeg forwards it to the outer terminal and stores it in the in-memory clipboard |

Copying includes visible text only: colors, backgrounds, and other ANSI control
sequences are not written to the clipboard (styles and characters are stored
separately in the grid; styled text provided by plugins/apps is filtered before
copying). By default the selected text is sent to the outer terminal as OSC 52;
with `copy_command` configured it is piped to that command instead. On macOS,
when `copy_command` is unset, `pbcopy` is used as well (Terminal.app does not
support OSC 52, so sending only OSC 52 would leave `Cmd+V` pasting stale
content); both the terminal and `pbcopy` receive the content. In an SSH session
(`SSH_CONNECTION`/`SSH_TTY` present), or when a Web client is attached, zeg
also sends OSC 52 even when `copy_command` is configured (including the default
macOS `pbcopy`) — otherwise the command would only update the local machine's
clipboard and the local `Cmd+V` / `Ctrl+Shift+V` or browser would not receive
the selection.

The terminal's own paste shortcut (macOS `Cmd+V`, `Ctrl+Shift+V` in many
terminals) pastes the system clipboard; zeg's `Ctrl+v` pastes its in-memory
clipboard (see the next section).

### Why `Ctrl+V` is not the default copy key (cross-platform assessment)

`copy_on_select` defaults to `true`: releasing the mouse copies, which is the
only “greatest common denominator” that works across terminal protocols. Every
candidate keyboard shortcut fails on at least one common platform:

| Candidate | macOS Terminal.app | Ghostty | Windows Terminal / WSL | Traditional Linux terminals | Conclusion |
|---|---|---|---|---|---|
| `Ctrl+V` | Reaches the app, but users expect paste; zeg already uses it to paste the in-memory clipboard | Same | Intercepted as **paste** by default; the app usually never sees `^V` | Usually reaches the app | Cannot be the copy key without breaking paste |
| `Ctrl+C` | Sends SIGINT | Sends SIGINT | Sends SIGINT / terminal interrupt | Sends SIGINT | Cannot be the default copy key |
| `Cmd+C` | Native terminal copy, copies the terminal selection rather than zeg's | Same | Doesn't exist | Doesn't exist | macOS-only, intercepted by the terminal |
| `Ctrl+Shift+C` | Often indistinguishable from `Ctrl+C` under legacy protocols; native copy is still `Cmd+C` | Distinguishable with Kitty protocol, but expectations vary | Often intercepted as copy; the app doesn't receive it | Intercepted as copy by many terminals | Not a cross-platform GCD |
| `Alt+C` | Option is not Meta by default; types `ç` | Requires Option-as-Meta | Usually reaches the app | Usually reaches the app | Depends on terminal configuration |
| Mouse release | **Available** (`pbcopy` / OSC 52) | **Available** (`pbcopy` / OSC 52) | **Available** (`clip.exe` / OSC 52) | **Available** (OSC 52 / `copy_command`) | **The GCD** |

Therefore `Ctrl+v` remains paste of the in-memory clipboard by default. For
manual copying, bind `Copy` to a key your terminal actually delivers to zeg
(on macOS, usually `Alt+c` after enabling Option-as-Meta), or rely on
`copy_on_select true` and release-to-copy.

### `copy_on_select false`: `Alt+c` / `Alt+v` pairing

With `copy_on_select false`, releasing the mouse does not copy automatically;
you bind a copy key yourself. zeg treats `Copy` and `Paste` as a pair: after
binding `Copy` in a mode (conventionally `Alt c`), `Alt v` in the same mode is
automatically bound to `Paste`:

```kdl
keybinds {
    normal {
        // Copy the current mouse selection; Alt v becomes Paste automatically
        bind "Alt c" { Copy; }
    }
    // To copy while scrolling/searching, bind it separately per mode
    scroll {
        bind "Alt c" { Copy; }
    }
    search {
        bind "Alt c" { Copy; }
    }
}
```

**Note: bindings are per mode.** A key bound in `normal` is not inherited by
`scroll` / `search`. If “`Alt+c` does nothing in scroll/search”, the mode
usually has no binding; add `bind "Alt c" { Copy; }` to each relevant
`scroll { }` / `search { }` block.

On **macOS Terminal.app / Ghostty** with default settings, Option is not Meta,
so `Alt+c` types `ç` instead of reaching zeg. On such terminals either enable
Option-as-Meta (see “Alt / Option key” above) or keep `copy_on_select` at its
default `true` so releasing the mouse copies. The one exception is the
status-bar preview: `Ctrl+]` is the standard legacy `0x1d` byte, which
Terminal.app also emits for `Ctrl+=`, so the cycle key works there without a
terminal change. `Alt v` is added automatically,
but in `scroll` / `search` it means **“leave the mode, then paste”** (equivalent
to `SwitchToMode "Normal"; Paste`): it never pastes into a history browser;
the menu closes first and then the clipboard is pasted into the pane like a
normal-mode paste.

Rules and exceptions:

- Only modes that bind `Copy` automatically receive `Alt v`; without `Copy`,
  `Alt v` stays free.
- In `normal` and similar modes `Alt v` is an ordinary paste; in `scroll` /
  `search` it exits first, then pastes.
- `enter_search` (typing a search query) is not paired: that is text input and
  nothing is pasted into it implicitly.
- If the config explicitly sets `Alt v` (to another key, `Unbind;` to give it
  back to the pane application, or `SwitchToMode "Normal"; Paste`), your
  configuration wins; auto-pairing never overrides it.
- `Alt p` (FocusNextPane) is unaffected and still works normally.

## Paste

zeg keeps a copy of the **clipboard in memory**: every copy (mouse selection
release, COPY-mode `y`, or an OSC 52 copy from a pane application) writes to it,
up to 1 MiB; larger text is truncated.

| Source | Behavior |
|--------|----------|
| `Ctrl+v` (NORMAL mode) | Paste the in-memory clipboard into the focused pane as a bracketed paste; synchronized panes paste into all panes. When empty, the status bar shows ` Clipboard is empty ` |
| `Alt+v` (when `Copy` pairing is configured) | The paste key for the same mode; in `scroll` / `search` it leaves the menu first and then pastes (see above) |
| Terminal's own paste (`Cmd+V` / `Ctrl+Shift+V`) | Pastes the system clipboard; the content is delivered to the pane as ordinary input |
| Web terminal paste, `zeg action paste` | Delivered directly to the pane as a bracketed paste |

In NORMAL mode zeg takes over `Ctrl+v`, so it is no longer sent to the pane as
`^V` (quoted-insert). If an application (for example vim's visual block) needs
the raw `^V`, remove the default binding with zeg's `Unbind` extension, or move
paste to another key:

```kdl
keybinds {
    normal {
        // Give Ctrl+v back to the pane application (raw ^V)
        bind "Ctrl v" { Unbind; }
        // Or: move the in-memory paste to Alt+v
        // bind "Alt v" { Paste; }
    }
}
```

All paste paths (including `Ctrl+v`) filter the content first: ANSI escape
sequences (colors, backgrounds, cursor movement, OSC titles/hyperlinks, DCS,
etc.) and control characters other than newline/Tab are removed, leaving only
visible text; CRLF / lone CR are normalized to LF, and the text is wrapped in
`ESC[200~ … ESC[201~` only if the pane enabled bracketed paste
(`CSI ? 2004 h`).

## MOVE (move pane mode)

Enter / exit: `Ctrl+h`

| Key | Action |
|-----|--------|
| `h / ←`, `l / →`, `j / ↓`, `k / ↑` | Move the pane in that direction |
| `n` / `Tab` | Cycle to the next position |
| `p` | Cycle backwards |
| `Enter` / `Esc` | Return to NORMAL |

## SESSION (session mode)

Enter / exit: `Ctrl+o`

| Key | Action |
|-----|--------|
| `Ctrl+s` | Enter SCROLL mode (`s` there opens the search prompt) |
| `t` | Edit the session title (display name; Enter submits) |
| `d` | Detach (the session keeps running) |
| `h` | Show `zeg --help` in a floating Help pane (no shell prompt) |
| `q` | Quit zeg (ends the whole session) |
| `Enter` | Return to NORMAL |
| `Esc` | Return to NORMAL |

`h Help` opens a floating pane showing `zeg --help`; after the output ends the
pane stays static, shows no shell prompt, and accepts no shell commands. Help
is transient: **losing focus, pressing `Esc`, or pressing `Ctrl+C` closes and
deletes it immediately**; it never stays in the background. It does not count
toward the normal four floating-pane limit and does not participate in `Alt+a`
arrange.

The session title is only a display name: the tab bar and `zeg ls` show
`name: title`, while the socket/session name never changes. Submitting an empty
title clears it. Tab names, pane titles, and session titles are limited to 30
characters without splitting multibyte characters. Long pane titles keep both
ends with `…` in the middle, so a file opened from the explorer still shows its
file name (`Vim: /Users…/file_tree.zig`) even in a narrow pane; other titles
are truncated from the end.

## File-tree explorer (Ctrl+e)

`Ctrl+e` works in any non-locked mode:

- No explorer pane in the current tab: create a normal terminal pane on the
  right running `zeg file-tree --root . --target-role editor` (the root is the
  focused pane's cwd). This is a **manually started** explorer: `q` / `Ctrl+C`
  / `Esc` exit it, and `q` closes the pane. If the tab has no `editor` role,
  the pane focused before creation is registered as `editor`, so pressing Enter
  on a file opens a stacked editor there.
- An explorer exists but is not focused: focus it (a hidden stacked pane is
  raised to the visible layer).
- The explorer is focused: close it (unrelated to Detach).
- A preset `role="explorer"` pane from the IDE/vscode/dashboard layouts is
  reused instead of creating another one.

Keys inside the explorer: `j/k` / arrows move, `h/l` / left/right collapse or
expand directories, `Enter` opens (text files via `zeg edit --stacked`;
directories become the file-tree root), and `y` copies the complete path of the
selected file or directory, and `d` downloads the selected regular file through
the web gateway (browser download in a web terminal; `zeg attach --url` saves
it into `<user Downloads>/zeg` and shows the absolute path or error in the
status bar). Opening a file that is already being edited
switches to and focuses that pane instead of creating another editor. When the
tab has no `editor` pane, the editor is stacked beside the explorer (right
neighbour first, then left); with no horizontal neighbour it opens as a split
on the explorer's right. `Ctrl+x` reaches the editor unchanged (it is not a
zeg binding), so nano/pico need no LOCKED mode.
Copied paths go to both the system clipboard and
zeg's in-memory clipboard; both `Cmd+V` and `Ctrl+V` can paste them. A manually
started explorer exits with `q` / `Ctrl+C` / `Esc`. The bottom hint line is
always shown.

**Explorers created by `-l ide` and similar layouts do not respond to those
exit keys**: the server automatically appends `--no-quit`, so they live for the
whole zeg session. Close one with `Ctrl+e` (closes the pane when the explorer
is focused) or another pane-close action. The file tree can only run inside a
zeg pane; it cannot start from a plain shell and does not accept
`-s/--session` or `--socket`. Click a row to select it; click the selected
directory again to toggle expand/collapse; click the selected `..` to go to the
parent directory; double-click a file to open it.

## RENAME (rename mode)

Enter: press `t` in PANE or TAB.

| Key | Action |
|-----|--------|
| Printable characters | Append to the name |
| `Backspace` | Delete the last character |
| `Enter` | Confirm; TAB rename returns to NORMAL, PANE rename returns to PANE |
| `Esc` | Cancel and return to the original menu |
| `Ctrl+c` | Cancel and return to NORMAL |

Status-bar text inputs (rename, Session title, search, export filename) accept
only printable characters and `Backspace`; arrows, Tab, function keys, Esc, and
ANSI escape sequences in pasted content are ignored and never insert garbled
characters. Input areas are enclosed in `[ ... ]`; the edited text and
insertion cursor stay inside the brackets.

## EXPORT (export pane content)

Enter: press `e` in PANE (menu item `e Export pane`).

- The status bar shows an `Export to: ` input; editing works like rename.
  `Enter` confirms; `Esc` / `Ctrl+c` cancels.
- The default filename is `<pane title>.txt` (`/ : * ? " < > |` in the title
  are replaced with `-`; with no title it is `pane-<id>.txt`). Typed text is
  appended to the default name; `Backspace` deletes one character.
- Filenames accept only letters, digits, spaces, `.` `_` `-` `(` `)` `+` `,`
  `@` `#` `%` `=`, and UTF-8 text; `~`, `/`, quotes, backslashes, brackets,
  colons, wildcards, pipes, etc. are ignored. Only a **plain filename** is
  supported, saved in the pane's working directory (falling back to the session
  start directory, then `$HOME`).
- Exported content is the pane's full text (scrollback + visible area, minus
  trailing blank lines). If the pane runs a full-screen TUI (`pi`/`vim`/`less`,
  etc.), the application owns its history and the terminal side can only export
  the currently visible screen; the status bar then notes
  `TUI: visible screen only`.
- On success the status bar shows `Exported N lines to <path>` for about 4
  seconds.

## TMUX (tmux-compatible mode)

Enter / exit: `Ctrl+b` (`Esc` / `Enter` also exit)

| Key | Action |
|-----|--------|
| `h / ←`, `l / →`, `j / ↓`, `k / ↑` | Move focus |
| `o` | Next pane |
| `c` | New tab |
| `,` | Rename tab |
| `n` / `p` | Next / previous tab |
| `"` / `%` | Split down / right |
| `z` | Toggle fullscreen |
| `x` | Close pane |
| `[` | Enter SCROLL |
| `d` | Detach |
| `Ctrl+b` | Send `Ctrl+b` to the terminal program |

## THEME (theme picker)

Enter: press `Ctrl+y` in any non-locked mode. The status bar lists built-in
theme numbers; press `1`–`9` to apply one and return to NORMAL. `Esc` / `q` /
`Ctrl+y` / `Enter` close the menu (`Enter` does not change the theme).

You can also skip the menu and press `Ctrl+1`–`Ctrl+9` in any non-locked mode
to switch to the corresponding theme (numbers match the table below); pressing
`Ctrl+digit` inside the THEME menu also closes it. `Ctrl+digit` requires the
terminal to report them as distinct modified keys (Kitty keyboard protocol;
supported by kitty, Ghostty, WezTerm, foot, etc.). Traditional terminals cannot
distinguish `Ctrl+1`/`Ctrl+9` from bare digits, send ESC for `Ctrl+3`, and send
Backspace for `Ctrl+8`; use `Ctrl+y` → digit on those terminals.

Built-in themes (number = key):

| Key | Theme | Key | Theme | Key | Theme |
|---|---|---|---|---|---|
| `1` | Default | `4` | Meadow | `7` | Celadon |
| `2` | Solarized Dark | `5` | Dracula | `8` | Gruvbox |
| `3` | Solarized Light | `6` | Synthwave | `9` | Crimson |

When the status bar is narrow and theme names must be shortened, Solarized
Dark/Light are shown as `Dark`/`Light`.

`Celadon` (formerly `One Dark`) uses a sky-blue selection bar (44), distinct
from `Solarized Dark`'s blue selection bar (32).

`Meadow` is a spring-grass light-green theme: the status bar is light green
(194), ordinary menu items use light green (157/158), and the selection bar is
grass green (40) with dark text.

Selecting a theme updates the status/tab bars and pane-frame colors and writes
`<config_dir>/theme` for the next startup; an explicit `theme "<name>"` in the
config takes precedence (matched by name, independent of numbering, so
renumbering does not break existing configs).

`Synthwave` (item 6) is the only **dual-hue** theme and the only one with a
“dark selection bar + inverted light text”: near-black content background
(234) + a separate deep-violet tab/status-bar band (54), whose unselected
status-bar items also use the band so the background is continuous, + deep
indigo selection bar (61, with light cyan-white text 195) + electric cyan
accent (51), with violet pane frames (98). Compared with the other monochrome themes (blue,
purple, pink, sand, teal) and the previous bright-magenta selection bar, it
looks more restrained. Other themes keep `bg` for the bars.

`Crimson` (item 9) is the only **warm red** theme: near-black background (233)
+ coral selection bar (167, with black text) + rose body text (224) + pale gold
hint keys (222), with brick-red pane frames (131). No other theme in the list
uses red, so its indicator color is immediately distinct from `Celadon`
(sky-blue selection bar).

These two replace the earlier `Nord` and `Tokyo Night` (both were replaced for
being too close to neighboring themes); old `theme "Nord"` / `theme "Tokyo
Night"` entries still parse and resolve to `Synthwave` / `Crimson`.

`Celadon` was originally `One Dark`; it was renamed after the selection bar
became sky-blue. Old `theme "One Dark"` configs still parse and resolve to
`Celadon`. `Meadow` was originally `Catppuccin` and was renamed when it became
a spring light-green theme; old `theme "Catppuccin"` resolves to `Meadow`.

When the status bar is narrow, the theme menu compacts in stages: first theme
names are shortened to a common length; if they still do not fit, only the
`1`–`9` number options are shown. Clicking a number still selects it directly.

### Quit vs. detach

Double-tapping `Ctrl+q`, `d` in SESSION mode, or a plugin/CLI `detach` all
detach the current terminal and leave the session running.

**Quit** (ending the session and its pane processes) is only available from
`q` in the SESSION menu (`Ctrl+o` → `q`), from `zeg action quit` /
`zeg kill-session`, and implicitly when the last pane or tab is closed.

`q` quits outright: it does not check whether other terminals are attached to
the session and does not try to detach first — the session and every attached
terminal go away together. Set `quit_detach_when_shared true` in
`config.kdl` to restore the older, protective behaviour for shared sessions
(detach the requester instead of destroying the session while others are still
attached).

One-shot CLI connections (`zeg action …`, `zeg ls`, etc.) do not count as
“attached terminals”. Conversely, an explicit command such as `zeg action quit`
always ends the session.

A detach always leaves the session in **NORMAL** mode, never in the menu it
was triggered from: `Ctrl+o` then `d` (SESSION), `d` in TMUX mode or a
plugin/CLI `detach` all return to NORMAL first. A session outlives its
clients, so the next `zeg attach` would otherwise resume that menu — the first
plain `d` would detach again instead of reaching the pane.

## Status bar and narrow screens

The first status-bar line is the `Ctrl +` mode menu (`q LOCK`, `p PANE`,
`t TAB`, `s SEARCH/SCROLL`, `r RESIZE`, `h MOVE`, `y THEME`, `u MOUSE`,
`q x2 DETACH`, `o SESSION`) followed by a `] SWITCH` hint for `Ctrl+]`; the right
side shows the `ALT +` global shortcuts (`p PANE`, `t TAB`, `f FLOATING`,
`a ARRANGE`, `CTRL+f NEW`).
The second line shows the active mode's key hints; menu items are clickable
(clicking is equivalent to pressing the advertised key).

Floating panes are not in the first-line `Ctrl +` menu; they are offered by the
`ALT +` hints on the right: `f FLOATING` (`Alt+f` cycle/show) and `a ARRANGE`
(`Alt+a` tile/restore the current tab's floating panes in 2×2). `Ctrl+f` is
the global fullscreen toggle and is deliberately not in the first-line menu.

When the window narrows, keeping all shortcuts visible (the left `CTRL +` menu
and the right `ALT +` hints) takes priority. In the normal, unpreviewed state
the left mode names outrank the `ALT +` hint labels; the ALT preview below
reverses that priority. Labels give way before keys, and the `ALT +` block
collapses to a single clickable `ALT +` token before a mode name disappears:

1. Hide the `ALT +` labels, leaving only `p | t | f | a | CTRL+f`.
2. Change `s SEARCH/SCROLL` to the short form **`s SEARCH`** (dropping
   `/SCROLL` saves 7 columns). This is the only first-line item whose name is
   long enough to need a short form; other items drop straight to keys, so
   abbreviations such as `Lo`/`Pa` are not introduced.
3. Collapse the right-hand `ALT +` block to just ` ALT + `. The freed columns
   first bring the full names back (`s SEARCH/SCROLL`), then keep the short
   `s SEARCH` form.
4. While `ALT +` is collapsed, hide labels in this order: `] SWITCH` (the
   hint keeps its `]` key) → `r RESIZE` → `h MOVE` → `y THEME` → `u MOUSE` →
   `q x2 DETACH` (one at a time; keys and click regions remain). At the
   narrowest widths `] SWITCH` is still kept as a plain ` ] ` tile.
5. Hide labels for the remaining `CTRL` menu items (`q LOCK`, `p PANE`,
   `t TAB`, `s SEARCH`, `o SESSION`), leaving only keys.
6. With no name left, show the compact `ALT +` hints again (`p | t | f | a |
   CTRL+f`); they collapse back to the token when they no longer fit, and the
   token is the last thing to go.

A single key controls the preview, deliberately avoiding common typing keys:

**`Ctrl+]`** cycles the first line through
**NORMAL → CTRL → ALT → NORMAL**, restarting the 3-second timer at every step.

- **CTRL**: the right-hand `ALT +` block is dropped and the mode menu takes the
  whole line, so its names come back (full names first, `SEARCH` next, then the
  usual key-only fallback on very narrow bars).
- **ALT**: the right-hand `ALT +` block owns the line. Its labelled form
  (`p PANE`, `t TAB`, `f FLOATING`, `a ARRANGE`, `CTRL+f NEW`) is preferred
  over the key-only form `p | t | f | a | CTRL+f`, and the `CTRL` menu only
  gets the columns that remain: its names go first, then its keys are
  truncated. On an 80-column terminal this keeps the `FLOATING` / `ARRANGE` /
  `NEW` names readable, which the normal ladder would have dropped in favour
  of the mode names. Only when even the key-only label-less hints cannot be
  shown next to a `CTRL` menu does the block fall back to the collapsed
  ` ALT + ` token.
- **NORMAL**: the regular compaction ladder above applies again.

Clicking the ` CTRL + ` prefix previews CTRL directly, clicking a collapsed
`ALT +` token previews ALT, and clicking the `] SWITCH` tile advances the cycle
like the key; clicking the toggle of the active side again closes the preview. While a side is previewed its prefix is drawn with
the selected colours (` CTRL + ` / ` ALT + `), the same highlight the web
client uses for armed modifiers.

No other keys are involved: `Alt+]` keeps its next-swap-layout meaning, and
`Alt+=` / `Alt+-` keep growing/shrinking a pane. On terminals without the
Kitty keyboard protocol `Ctrl+]` arrives as the standard `0x1d` byte
(Terminal.app sends that byte for `Ctrl+=` as well), so the cycle key works
there without extra configuration. In the web client, tapping ` CTRL + ` arms
Ctrl and previews the main menu, while tapping a collapsed `ALT +` token
previews the hints.

The preview ends immediately on the next key press or status-bar menu click
(pressing `Ctrl+]` again advances it); otherwise it collapses back after
3 seconds.

If it still does not fit, the key menu is truncated by width. The collapsed
token keeps its room while at least one mode key still fits next to it; at the
narrowest the bar keeps only the `CTRL` prefix (and never shows a lone `ALT +`
token without a mode key).
The `Ctrl+s` entry opens the combined search/scroll menu (`SEARCH/SCROLL`).

## Links

For `http`/`https`, `mailto:`, and email-address detection in the terminal,
mouse highlighting, and click opening (including Web clients and SSH with
`ZEG_OPEN_URL_COMMAND`), see [`links.md`](links.md).
