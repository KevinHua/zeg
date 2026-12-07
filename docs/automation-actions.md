# zeg automation and scripting

> Last updated: 2026-11-26

zeg provides a full CLI control interface for querying pane state, running
commands, and reading or writing pane contents from shells, CI jobs, and editor
plugins. Every command targets an **already running** session:

```sh
zeg --session work action list-panes
zeg --session work run --blocking -- sh -c 'make test'
```

`--session` (`-s`) can also be written as `zeg --socket <path>`; without a
session argument, zeg uses `$ZEG_SESSION_NAME` or the only live session.

## 1. Querying state

```sh
# Pane list (JSON fields match zeg's PaneListEntry)
zeg --session work action list-panes --json

# Only ids and titles
zeg --session work action list-panes --json | jq -r '.[] | "\(.id)\t\(.title)"'

# Query flags
zeg --session work action list-panes --tab --command --state --geometry --all
zeg --session work action list-tabs  --state --dimensions --panes --layout --all --json
zeg --session work action current-tab-info --json
zeg --session work action list-clients
```

`list-panes` fields include: `id, is_plugin, is_focused, is_fullscreen,
is_floating, is_suppressed, title, exited, exit_status, is_held, pane_x,
pane_content_x, pane_y, pane_content_y, pane_rows, pane_content_rows,
pane_columns, pane_content_columns, terminal_command, plugin_url,
is_selectable, tab_id, tab_position, tab_name, pane_command, pane_cwd`.

## 2. Running commands

```sh
# Run in a new pane (panes are kept by default; the exit status is shown)
zeg --session work run --name build -- cargo build --release

# Working directory / direction / close the pane on exit
zeg --session work run --cwd /path/to/project -d right -- make test
zeg --session work run --close-on-exit -- ./scripts/serve.sh

# Block until the command exits; propagate its exit code as zeg's exit code
zeg --session work run --blocking -- sh -c 'pytest -q'
echo "exit=$?"                     # exit code is propagated unchanged

zeg --session work run --block-until-exit-success -- ./ci.sh
zeg --session work run --block-until-exit-failure -- ./smoke-test.sh
```

See `zeg help run` for every `run` option (floating/stacked/in-place, floating
geometry, naming, blocking, and so on).

## 3. Pane and tab operations

```sh
# Create a pane and run a command (the command follows --)
zeg --session work action new-pane --name logs -- tail -f /tmp/app.log
zeg --session work action new-pane -d right -- sh -c 'npm run dev'

# Operations by id (without moving focus)
zeg --session work action focus-pane-id terminal_3
zeg --session work action close-pane --pane-id terminal_3
zeg --session work action scroll-up --pane-id terminal_3
zeg --session work action scroll-to-bottom --pane-id terminal_3
zeg --session work action rename-pane build --pane-id terminal_3
zeg --session work action dump-screen --full --pane-id terminal_3

# Tabs
zeg --session work action new-tab --name ci -- sh -c 'make test'
zeg --session work action close-tab --tab-id 2
zeg --session work action move-tab left --tab-id 2
zeg --session work action go-to-tab-name ci
```

Pane ids accept `terminal_1`, `plugin_2`, or a bare integer (`3` is equivalent
to `terminal_3`). Without `--pane-id`/`--tab-id`, actions target the focused
pane or active tab.

## 4. Capturing pane output

```sh
# Write the focused pane (including scrollback) to stdout, or to a file
zeg --session work action dump-screen --full
zeg --session work action dump-screen --full --ansi /tmp/pane.txt
zeg --session work action dump-screen --pane-id terminal_2 --full

# Subscribe to render updates live (raw lines, or one JSON event per line)
zeg --session work subscribe -p terminal_1
zeg --session work subscribe -p terminal_1 --scrollback --ansi
zeg --session work subscribe -p terminal_1 --format json | jq -r '.event'
```

A subscription sends one initial snapshot (`is_initial`), then only viewport
changes. Closing a subscribed pane sends `pane_closed`; when all panes are
closed the client exits automatically.

## 5. Layouts

`-l/--layout` only applies to **new sessions**:

```sh
zeg -l ide -s work
zeg -l ./dev.kdl -s work
```

Built-in names: `default`, `ide`, `ide-bottom`, `vscode`, `columns`, `quad`,
`dashboard`. See [`docs/layouts.md`](layouts.md) (or the `/docs/layouts` page on
the website) for the supported KDL subset.

## 6. Pipes and plugins

```sh
zeg --session work action pipe --name my-pipe --payload 'hello'
zeg --session work action pipe --name my-pipe --plugin file:/tmp/my.wasm -- 'data'
```

Plugin URLs may be `file:/path/x.wasm`, `https://...`, or an alias from the
config's `plugins { alias ... }` block. `zeg --session work action
launch-plugin` / `launch-or-focus-plugin` open plugin panes directly.

## 7. A CI/script example

```sh
#!/bin/sh
set -eu

S=ci
# Assume the caller has started or attached session S
zeg --session "$S" action new-pane --name ci -- sh -c 'sleep 3600' >/dev/null
PANE=$(zeg --session "$S" action list-panes --json \
    | jq -r '[.[] | select(.title=="ci")][0].id')

zeg --session "$S" run --blocking -- sh -c 'make test'
# A non-zero exit code makes set -e stop here

zeg --session "$S" action dump-screen --full --pane-id "$PANE" > build.log
zeg --session "$S" action close-pane --pane-id "$PANE"
```

## 8. Compatibility notes and limitations

- Prefer kebab-case subcommands: `zeg action go-to-tab 2`,
  `zeg action write-chars "hello" --pane-id terminal_1`. The older
  `name:value` colon syntax (for example `zeg action go_to_tab:2`) is still
  accepted as a fallback.
- `rename-pane`/`rename-tab` require an explicit `--pane-id`/`--tab-id` (the CLI
  uses a single-message model and does not support interactive renaming).
- `close-tab-by-id`/`rename-tab-by-id` currently fall back to operating on the
  active tab.
- Not yet implemented: `edit-scrollback`, `new-pane --plugin`,
  `new-tab --layout/--layout-string/--layout-dir/--initial-plugin`,
  `change-floating-pane-coordinates`, `override-layout`, and the
  `tab-position/pane-id/layout/cwd` targeting arguments of `switch-session`.
  These actions report an error instead of silently succeeding; see
  `zeg help action` for the full list.
- Full-screen TUIs (`pi`/`vim`/`less`, etc., alternate screen) keep their
  history themselves; `dump-screen` can only capture the currently visible
  screen for them.
