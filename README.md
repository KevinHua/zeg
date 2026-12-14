# zeg

A terminal multiplexer written in [Zig](https://ziglang.org/), inspired by
[Zellij](https://zellij.dev/), with a similar layout and operating habits —
sessions, tabs, tiled and floating panes, KDL configuration and mode-based key
bindings — but a much smaller dependency footprint and a single self-contained
binary. See the [zeg homepage](https://zeg.joey.net.cn/) for more.

```
zeg 0.1.0 — A tiny terminal multiplexer, made with Zig and built for ease.
```

## Highlights

- **Tiny footprint.** One self-contained binary holds the client, the session
  server, the built-in plugins and the browser terminal. Release builds are
  ~3.5 MB on Linux x86_64 (sizes vary slightly by target). The comparison below
  uses one session with one shell pane; Zellij is 0.44.3 from Homebrew:

  | | zeg 0.1.0 | Zellij 0.44.3 |
  | --- | ---: | ---: |
  | Binary size (release, stripped) | **~3.5 MB** | 39 MB |
  | Server RSS (`ps`) | **~8.5 MB** | ~95 MB |

  RSS is the session server process for one pane (measured on macOS arm64); the
  client is separate and smaller. Numbers vary by platform and workload.

- **Correct wide text.** Wide glyphs get the right number of cells — emoji and
  flags, skin-tone modifiers, zero-width joiners and variation selectors, and
  CJK — so cursors, selection and scrollback stay aligned instead of drifting
  a column.
- **Themes built in.** Nine themes (Default, Solarized Dark/Light, Meadow,
  Dracula, Synthwave, Celadon, Gruvbox, Crimson), live preview with `Ctrl+y`,
  direct switching with `Ctrl+1`–`Ctrl+9` on terminals that report modified
  digits (Kitty keyboard protocol), automatic `theme_dark`/`theme_light`
  selection, and your own themes in `config.kdl` or `*.kdl` theme files.
- **Two-level, clickable menus.** The first status-bar line is the mode menu
  (`Ctrl +` entries) with the `ALT +` global shortcuts on the right; the second
  line shows the keys of the active mode. Every entry can be clicked, `Ctrl+]`
  (or the `] SWITCH` tile) cycles a 3-second preview of the left menu / right
  hints on narrow bars, and
  the same actions are available as CLI commands (`zeg action ...`), so
  keyboard, mouse and scripts behave the same way.
- **Seven preset layouts.** `default`, `ide`, `ide-bottom`, `vscode`,
  `columns`, `quad` and `dashboard`, plus custom KDL layouts, floating panes
  and swap layouts.
- **LAN / intranet first.** `zeg web --serve` is a self-hosted WebSocket
  gateway with login and read-only tokens, binds to any address (for example
  `0.0.0.0`), and ships nginx/frp TLS templates — no external service or
  account.
- **Works on phones and tablets.** The browser terminal has a responsive
  layout, sticky `CTRL`/`ALT`/`SHIFT` keys for soft keyboards, and touch/mouse
  input for panes and menus.
- **Small dependency surface.** Three libraries only: `zchan` (channels),
  `wasmz` (WebAssembly) and `zig-kdl` (KDL); the protobuf wire codec is
  hand-written.

## Status

zeg is under active development and usable for daily work:

- session daemon + client, detach/attach, multiple named sessions
- tiled and floating panes, tabs (up to 16), panes per tab (up to 32),
  resizes, mouse, scrollback, selection, copy
- KDL config (`config.kdl`), key bindings, themes, layouts, tmux-style mode
- WebAssembly plugins via [wasmz](https://github.com/KevinHua/wasmz)
- built-in `status-bar`, `compact-bar`, `tab-bar` and `link` plugins embedded
  in the binary
- multi-session web terminal gateway (`zeg web --serve`)

## Requirements

- **Zig 0.17.0** or newer (`minimum_zig_version` in `build.zig.zon`);
  0.17.0 and 0.17.1 are both supported — pick one with `make build ZIG=zig-0.17.1`
  (or put that compiler first on `PATH` and run plain `zig build`)
- macOS (arm64/x86_64) or Linux (glibc or musl; the default Linux package is
  the static musl build, which runs on both, with `-gnu` published for hosts
  that prefer the distribution libc)
- **Windows via WSL**: run the Linux build inside WSL (WSL2). Keep zeg's
  config, data and session sockets on the WSL filesystem — Unix sockets and
  inotify do not work under `/mnt/c`. `zeg setup --check` reports WSL issues.

## Build

The gateway archive (`libzeg_web_gateway.a` — one per Zig version and target)
lives in the `zeg-web-gateway-lib` submodule and is what `build.zig` links, so it
must be on disk **before** the first build:

```sh
git clone --recurse-submodules https://github.com/KevinHua/zeg.git
cd zeg

make lib-pull                   # (re)fetch the archive submodule; prints the Zig versions it has
zig build                       # Debug build  -> zig-out/bin/zeg
zig build -Doptimize=ReleaseSmall
zig build test                  # unit tests
zig build install --prefix ~/.local   # install into ~/.local/bin

make build ZIG=zig-0.17.1       # same flows with Zig 0.17.1 (`ZIG=` takes a name or a path)
```

Already cloned without `--recurse-submodules`? `make lib-pull` is the fix: it
runs the submodule checkout and then reports the available Zig versions, so a
mismatch shows up before the compiler does. It checks out the commit `zeg`
records (`LIB_LATEST=1` follows the lib's own branch instead). A populated
checkout is left alone: `make build`, `make release`, `make test`, `make dist`
and `make packages` only pull when `zeg-web-gateway-lib/vendor` is empty, so a
plain clone builds with `make build` and an offline checkout never touches the
network. The archive's Zig version, target, libc and CPU baseline must match
this build; if the exact patch version is missing, `build.zig` falls back to an
older patch of the same minor and prints a warning. Building from a full
checkout of the private workspace, `make submodules` (repository root) does the
same plus `zeg-web-gateway`.

The Makefile wraps the common flows:

```sh
make            # debug build
make release    # ReleaseSmall
make test
make install    # build + install on this machine (zig-out/bin/zeg)
make dist       # cross-compile for aarch64/x86_64 macOS and Linux
make packages   # dist/ + .tar.gz release archives
make install-dist  # make packages, then install from dist/ (checksums verified)
make installer  # dist/zeg-install.sh (downloads the right archive)
```

`make install` never downloads anything: it runs the release build and installs
that binary, so it cannot pick up a stale archive from `dist/`. Extra installer
flags go through `INSTALL_ARGS` (`--user`, `--dry-run`, `--with-share`, ...).
`make installer REPO=OWNER/REPO` bakes a default release repository into
`dist/zeg-install.sh`; without it the script needs `--repo`/`--base-url`.

The WASM plugins are built as part of `zig build` and embedded into the binary,
so `zig-out/bin/zeg` is self-contained. `packaging/` contains service/tunnel
templates, installers and release scripts; see
[`packaging/README.md`](packaging/README.md).

Installed builds update themselves from the release feed (see
[Updating](https://zeg.joey.net.cn/docs/update); `zeg upgrade` is an alias):

```sh
zeg update --check     # current vs latest, changes nothing
zeg update             # download, verify SHA-256, swap the binary in
zeg update --from DIR  # local mirror / air-gapped release directory
```

## Usage

```sh
zeg                     # create a session, or pick from the running ones
zeg -s work             # create/attach a session named "work"
zeg ls                  # list sessions
zeg k                   # pick a running session to kill
zeg d                   # pick a live/EXITED session to delete
zeg attach work         # attach
zeg run -- htop         # run a command in a new pane
zeg edit src/main.zig   # open a file in a new pane
zeg file-tree           # browse files and open them in a stacked pane
zeg action new-tab      # send an action to the running session
zeg options theme Dracula   # change a runtime option
zeg subscribe -p terminal_1 --format json   # stream pane renders
zeg watch work          # read-only mirror of a session
zeg setup --check       # environment diagnostics
```

zeg uses modes: normal typing goes to the focused pane, and a mode key opens a
menu of single-key commands.

| Keys | Action |
| --- | --- |
| `Ctrl+q` | lock / unlock |
| `Ctrl+q` `Ctrl+q` | detach (double tap within 400 ms; the session keeps running) |
| `Ctrl+v` | paste zeg's in-memory clipboard into the focused pane |
| `Ctrl+e` | toggle the built-in file-tree explorer pane |
| `Ctrl+p` | pane mode |
| `Ctrl+t` | tab mode |
| `Ctrl+r` | resize mode |
| `Ctrl+s` | scroll mode (`s` there opens the search prompt) |
| `Ctrl+o` | session mode |
| `Ctrl+h` | move mode |
| `Ctrl+b` | tmux-style mode |
| `Ctrl+y` | theme picker |
| `Ctrl+1`–`Ctrl+9` | apply built-in theme 1–9 directly (Kitty keyboard protocol terminals) |
| `Ctrl+f` | toggle fullscreen for the focused pane (tiled or floating) |
| `Ctrl+]` | cycle the status-bar preview: NORMAL → CTRL (left menu) → ALT (right hints) → NORMAL, 3 seconds per step (the `] SWITCH` tile does the same) |
| `Alt+Ctrl+f` | new floating pane |
| `Alt+f` | cycle floating panes (create if none) |
| `Alt+a` | tile floating panes 2×2 / restore |
| `Alt+n` / `Alt+r` | new pane (direction chosen automatically) |
| `Alt+d` | new pane below (always splits the focused pane down) |
| `Alt+s` | new stacked pane on top of the focused pane |
| `Alt+m` | toggle mouse mode |
| `Alt+h` / `Alt+l` | focus left/right, or previous/next tab |
| `Alt+j` / `Alt+k` | focus down/up |
| `Alt+i` / `Alt+o` | move tab left/right |
| `Alt+=` / `Alt+-` | grow / shrink pane |
| `Alt+[` / `Alt+]` | previous / next swap layout |
| `Alt+p` | next pane (hides floating) |
| `Alt+t` | next tab |
| `Alt+Shift+p` | toggle pane group marking |
| `Ctrl+o` then `q` | quit zeg (ends the session; also happens when the last pane closes) |

In NORMAL mode, `Ctrl+C` is not intercepted: it reaches the focused pane as
`^C` / SIGINT. SCROLL, SEARCH, COPY and rename modes keep their own `Ctrl+C`
actions (scroll to bottom, leave the mode, cancel, etc.).

In a secondary mode menu, an unbound key is ignored and the menu title flashes
twice to signal that the key was not accepted.

Common mode commands:

| Mode | Keys |
| --- | --- |
| pane (`Ctrl+p`) | `n`/`r` split right, `d` split down, `s` stacked, `x` close, `f` fullscreen (then normal), `b` frames, `t` rename, `i` pinned |
| tab (`Ctrl+t`) | `n` new, `x` close, `t` rename, `h`/`l` switch, `s` sync, `b` break pane, `1`–`9` jump |
| resize (`Ctrl+r`) | `h`/`j`/`k`/`l` increase, `H`/`J`/`K`/`L` decrease, `=`/`-` grow/shrink |
| scroll (`Ctrl+s`) | `s` search prompt, `Enter` back to normal, `v` copy mode, `j`/`k` scroll |
| move (`Ctrl+h`) | `h`/`j`/`k`/`l` move pane, `n`/`p` move forward/backward |
| session (`Ctrl+o`) | `h` help, `d` detach, `q` quit |
| tmux (`Ctrl+b`) | `%` split right, `"` split down, `c` new tab, `n`/`p` switch, `z` fullscreen, `d` detach |

`zeg setup --dump-config` prints the default config (including the built-in
global bindings) and every supported option; the full key reference is in
[Keyboard shortcuts](https://zeg.joey.net.cn/docs/keyboard-shortcuts).

## Configuration

zeg reads KDL configuration. Lookup order:

1. `-c/--config <FILE>`
2. `--config-dir <DIR>/config.kdl`
3. `$XDG_CONFIG_HOME/zeg/config.kdl` (default `~/.config/zeg/config.kdl`)
4. built-in defaults (`--clean` forces this)

The first of those that is missing is **created** with the annotated default
config: by `zeg setup` (every form, including `--check`; `--no-create` opts
out) and by the first session start. An existing file is never overwritten —
it is only read (and, for the auto-created path, migrated off the legacy
`Ctrl d`/`Ctrl e`/`Ctrl x` detach bindings). The release installer already runs
`zeg setup` for you, so `~/.config/zeg/config.kdl` exists right after install.

```kdl
keybinds {
    normal {
        bind "Alt n" { NewPane "Right"; }
        bind "Alt d" { NewPane "Down"; }
        bind "Alt m" { ToggleMouseMode; }
        bind "Ctrl q" { SwitchToMode "Locked"; }
    }
    pane {
        bind "f" { ToggleFocusFullscreen; }
    }
}

plugins {
    tab-bar location="zeg:tab-bar"
    status-bar location="zeg:status-bar"
    compact-bar location="zeg:compact-bar"
}

default_mode "normal"
pane_frames true
copy_on_select true
exited_sessions_limit 10
theme "default"
web_bind_port 2010
```

`Alt+n` / `Alt+r`, `Alt+d` and `Alt+s` are global pane-creation shortcuts:
`Alt+n`/`Alt+r` pick a direction automatically, `Alt+d` always splits the
focused pane downwards, and `Alt+s` stacks a new pane on top of it. All are
bound in every non-locked mode.

Run `zeg setup --dump-config` for every supported key binding, plugin alias and
option with comments. Unsupported options are ignored, so a config can be
trimmed gradually.

Layouts are KDL too, either by name or by file:

```sh
zeg -l default          # default | ide | ide-bottom | vscode | columns | quad | dashboard
zeg -l ./my-layout.kdl
```

Sessions keep their state on disk (layout metadata, plugins, scrollback
settings), and `zeg delete-session` removes it.

## Plugins

Plugins are WebAssembly modules loaded through `wasmz`. The host/plugin wire
format is protobuf-compatible, implemented by hand under
`src/utils/plugin_api/`, so no code generation or extra runtime is needed. The
plugin SDK is exposed as the `tile` module for Zig plugins.

```sh
zeg plugin file:./my-plugin.wasm
zeg plugin https://example.com/plugin.wasm
zeg plugin tab-bar              # built-in tag
```

External plugin files are looked up in the data dir (default
`~/.local/share/zeg/plugins`, override with `--data-dir`). Plugin aliases
defined in the `plugins { ... }` block can be launched by name
(`zeg plugin <alias>`), and built-in plugins use the `zeg:<tag>` pseudo path.
Copying a plugin into the data dir or next to the executable overrides a
built-in one.

## Web terminal

```sh
zeg web --serve --ip 127.0.0.1 --port 2010    # multi-session WebSocket gateway
zeg web --session work --up                    # enable the session's web channel
zeg web --status                               # gateway address + per-session URLs
zeg web --session work --down                  # disable the channel again
zeg web --create-token --token-name NAME       # login token (also: --create-read-only-token)
zeg web --list-tokens
zeg web --revoke-token NAME

# hosted portal onboarding: validate a tunnel token, then run frpc + gateway
zeg web --login                                # paste the token, Enter
zeg web --logout [--forget]                    # disconnect (--forget drops the credential)

# public access through frp, end to end (installs frpc, writes its tunnel
# config, and enables web_bind_ip/web_bind_port in config.kdl)
zeg web --install --frp-server frp.example.com   # token: --frp-token or $ZEG_FRP_TOKEN
zeg web --install --dry-run                      # preview, changes nothing
```

A session has **no browser access** until `zeg web --session <name> --up`
enables its channel and writes `~/.local/share/zeg/remote_tokens/<session>.json`
(mode 0600); `--down` removes it. `zeg web --serve` is the single gateway for
all sessions and reads those files on every connection. Global login tokens
live in `~/.config/zeg/tokens/` (mode 0600), work for every session whose web
channel is on, and a read-only token makes the gateway drop input frames.

`zeg web --install` pulls `frpc` from Homebrew (macOS) or the official
fatedier/frp release archive (SHA-256 verified), writes `<config-dir>/frpc.toml`
(0600) with the `zeg-web` proxy and never overwrites a config you already
customized — run `zeg help web` for all options.

## Documentation

- `zeg --help`, `zeg help <COMMAND>` — CLI reference (section titles and
  option/parameter names are colorized on capable terminals; `NO_COLOR` or
  `ZEG_NO_COLOR` disables it)
- [Keyboard shortcuts](https://zeg.joey.net.cn/docs/keyboard-shortcuts)
- [Layouts](https://zeg.joey.net.cn/docs/layouts)
- [Web terminal](https://zeg.joey.net.cn/docs/web-terminal)
- [Automation](https://zeg.joey.net.cn/docs/automation)
- [Links](https://zeg.joey.net.cn/docs/links)

## License

MIT — see [LICENSE](LICENSE).
