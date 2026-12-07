#!/bin/sh
# Build cross-platform zeg release archives.
#
# Produces, under dist/:
#   zeg-<version>-<os>-<arch>.tar.gz
#   SHA256SUMS
#
# Each archive contains:
#   bin/zeg                release executable (default plugins embedded)
#   share/zeg/...          web page + deployment templates
#   share/doc/zeg/*.md     user documentation
#
# Usage:
#   sh packaging/make-release.sh
#   ZIG=zig MAKE=make sh packaging/make-release.sh
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO_DIR=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)
cd "$REPO_DIR"

ZIG=${ZIG:-zig}
MAKE=${MAKE:-make}
export ZIG

VERSION=$(sed -n 's/^pub const VERSION: \[\]const u8 = "\(.*\)";/\1/p' \
    src/utils/consts.zig | head -n 1)
if [ -z "$VERSION" ]; then
    echo "error: could not read VERSION from src/utils/consts.zig" >&2
    exit 1
fi

# Archives from an earlier naming scheme must not ride along: `dist/site` is
# assembled from `dist/*.tar.gz` and published with `rsync --delete`, so every
# file left here is advertised. Both patterns are regenerated below (and by
# `make installers`).
rm -f dist/*.tar.gz dist/*-install.sh

# target|os|arch|libc (`libc` is `none` for macOS, `gnu`/`musl` for Linux)
TARGETS='
aarch64-macos|macos|aarch64|none
x86_64-macos|macos|x86_64|none
x86_64-linux-gnu|linux|x86_64|gnu
aarch64-linux-gnu|linux|aarch64|gnu
x86_64-linux-musl|linux|x86_64|musl
aarch64-linux-musl|linux|aarch64|musl
'

# User-facing documentation only: developer notes, troubleshooting records and
# upstream references stay out of release packages.
DOCS='
keyboard-shortcuts.md
layouts.md
zeg-web.md
automation-actions.md
links.md
update.md
'

# User-facing docs live inside the build root (`docs/`); this repository is
# self-contained, nothing is read from outside it.
DOCS_DIR="$REPO_DIR/docs"
if [ ! -d "$DOCS_DIR" ]; then
    echo "make-release: $DOCS_DIR not found" >&2
    exit 1
fi

mkdir -p dist/package
rm -f dist/SHA256SUMS

if command -v shasum >/dev/null 2>&1; then
    SHA="shasum -a 256"
elif command -v sha256sum >/dev/null 2>&1; then
    SHA="sha256sum"
else
    SHA=""
fi

# macOS bsdtar stores extended attributes (com.apple.provenance, quarantine,
# ...) in PAX headers. GNU tar on Linux then prints
#   tar: Ignoring unknown extended header keyword 'LIBARCHIVE.xattr.com.apple...'
# for every entry when the archive is extracted. Strip them at archive time;
# GNU tar already omits xattrs, but accepts the flag too. COPYFILE_DISABLE
# additionally keeps ._ AppleDouble files out on macOS.
TAR_OPTS=
if tar --no-xattrs -cf /dev/null -T /dev/null 2>/dev/null; then
    TAR_OPTS=--no-xattrs
fi

echo "zeg $VERSION release packages"

for entry in $TARGETS; do
    target=${entry%%|*}
    rest=${entry#*|}
    os=${rest%%|*}
    rest=${rest#*|}
    arch=${rest%%|*}
    libc=${rest#*|}
    # Naming: the static musl build is the DEFAULT for Linux and carries no
    # libc suffix; the dynamically linked glibc build says so explicitly.
    # (Zig target triples above keep their own `-musl`/`-gnu` names — those are
    # compiler triples, not package names.)
    name="zeg-$VERSION-$os-$arch"
    label="$os $arch"
    musl_note=
    if [ "$libc" = gnu ]; then
        name="$name-gnu"
        label="$os $arch (glibc)"
        musl_note='
This package is dynamically linked against the host glibc (built for
GLIBC_2.28). Use it when you want the distribution libc — DNS/NSS modules
(LDAP, mDNS, split DNS) then behave exactly like the rest of the system. If
you are unsure, take the unsuffixed package: that one is the static musl
build and runs on glibc hosts too, with no libc floor at all.
'
    else
        label="$os $arch (static musl)"
        musl_note='
This package is statically linked against musl libc: it runs on musl
distributions (Alpine, Void musl, ...) and on glibc distributions without
requiring the host glibc at all. It is the default Linux download.
'
    fi

    echo
    echo "==> $name (target: $target)"

    if [ ! -x "dist/$target/bin/zeg" ]; then
        $MAKE "dist/$target/.done"
    fi
    if [ ! -x "dist/$target/bin/zeg" ]; then
        echo "error: missing dist/$target/bin/zeg" >&2
        exit 1
    fi

    stage="dist/package/$name"
    rm -rf "$stage"
    mkdir -p "$stage"

    # Only the executable goes into the package: the default WASM plugins are
    # embedded in the binary, so shipping the .wasm copies is redundant.
    mkdir -p "$stage/bin"
    cp "dist/$target/bin/zeg" "$stage/bin/zeg"
    cp -R "dist/$target/share" "$stage/"

    mkdir -p "$stage/share/doc/zeg"
    for doc in $DOCS; do
        cp "$DOCS_DIR/$doc" "$stage/share/doc/zeg/"
    done

    cat > "$stage/README.md" <<EOF
# zeg $VERSION ($label)

A Zeg-compatible terminal multiplexer written in Zig.
$musl_note
## Install

\`\`\`sh
install -m 755 bin/zeg ~/.local/bin/zeg
\`\`\`

Use /usr/local/bin instead if that is in your PATH. The default plugins are
embedded in the binary; no separate \`.wasm\` files are required.

### Windows / WSL

There is no native Windows build: on Windows, install this Linux package inside
WSL (WSL2) and run zeg from a WSL shell (not from cmd.exe/PowerShell). Keep
config, data and session sockets on the WSL filesystem - \`/mnt/c\` (Windows
drives) has no Unix sockets and no filesystem notifications, so sessions
started from there fail or crawl. \`zeg setup --check\` reports the detected
terminal (Windows Terminal version, true color, clipboard helpers) and warns
when a directory sits on a Windows drive. \`wsl --shutdown\` ends every running
session; EXITED sessions can be resurrected with \`zeg attach <name>\`. The
release archives are Linux/macOS packages, not Windows binaries. The systemd
units under \`share/zeg/systemd/\` only work when WSL runs systemd
(\`[boot] systemd=true\` in \`/etc/wsl.conf\`).

Shell completion (also available for zsh/fish):

\`\`\`sh
zeg setup --generate-completion bash > ~/.local/share/bash-completion/completions/zeg
\`\`\`

## Quick start

\`\`\`sh
zeg                 # pick a running session or create one
zeg -s work         # attach to (or create) the "work" session
zeg ls              # list running + EXITED sessions
zeg a work          # re-attach after detaching
\`\`\`

Inside a session:

- \`Ctrl+p\` PANE menu: \`n\`/\`d\`/\`s\` split, \`x\` close, \`t\` rename,
  \`e\` export the focused pane's content to a file
- \`Ctrl+s\` scroll mode: browse with \`j\`/\`k\`; press \`s\` for the search
  prompt, type a query and press \`Enter\` (after a search, \`Ctrl+s\` returns
  to scroll mode, \`Enter\` to normal)
- \`Ctrl+t\` TAB menu (new/close/rename/sync), \`Ctrl+o\` SESSION menu
- \`Ctrl+q\` twice detaches (the session keeps running); \`Ctrl+q\` locks

## Scripting and automation

Work against a running session from the shell or CI:

\`\`\`sh
zeg --session work action list-panes --json
zeg --session work action list-tabs --json
zeg --session work action new-pane --name logs -- tail -f /tmp/app.log
zeg --session work action dump-screen --full --pane-id terminal_1

# Wait for a command and propagate its exit code (blocking pane):
zeg --session work run --blocking -- sh -c 'make test'
echo "exit=\$?"

# Stream pane output as JSON (one object per update):
zeg --session work subscribe -p terminal_1 --format json
\`\`\`

Run \`zeg help action\` for the full action list.

## Layouts

\`zeg -l\` applies a KDL layout only when creating a new session:

\`\`\`sh
zeg -l ide -s work          # built-in layout: default|ide|ide-bottom|columns|quad|dashboard
zeg -l ./dev.kdl -s work    # custom KDL layout file
\`\`\`

See \`share/doc/zeg/layouts.md\` for the supported KDL subset.

## Web gateway

One port serves every session; each session uses its own token:

\`\`\`sh
zeg web --serve                                  # 127.0.0.1:2010
zeg web --status                                 # page/WS URLs for live sessions
zeg --session work web --status                  # filter one session
\`\`\`

Open the printed page URL, or
\`http://127.0.0.1:2010/?session=work#token=<TOKEN>\`.
Templates for nginx/TLS, frp, launchd and systemd are under \`share/zeg/\`;
see \`share/zeg/packaging/README.md\`.

## Configuration

The config file is \`~/.config/zeg/config.kdl\` (run
\`zeg setup --dump-config\` for the commented template). Commonly used
top-level options:

- \`default_shell\`, \`default_cwd\`
- \`pane_frames\`, \`mouse_mode\`, \`theme\` / \`theme_dark\` / \`theme_light\`
- \`copy_command\`, \`copy_clipboard\`, \`copy_on_select\`
- \`exited_sessions_limit\` (0-99, default 10)
- \`keybinds { ... }\`, \`themes { ... }\`, \`plugins { ... }\`

EXITED session snapshots are stored in
\`\${XDG_CACHE_HOME:-~/.cache}/zeg/sessions\` (legacy
\`~/.local/share/zeg/sessions\` is migrated automatically).

## Documentation and package contents

\`\`\`text
bin/zeg                 executable (default plugins embedded)
share/doc/zeg/          keyboard shortcuts, layouts, web gateway, automation
share/zeg/              web page, deployment templates, install.sh
README.md               this file
\`\`\`
EOF
    rm -f "dist/$name.tar.gz"
    # shellcheck disable=SC2086
    COPYFILE_DISABLE=1 tar $TAR_OPTS -czf "dist/$name.tar.gz" -C dist/package "$name"

    if [ -n "$SHA" ]; then
        # shellcheck disable=SC2086
        (cd dist && $SHA "$name.tar.gz" >>SHA256SUMS)
    fi
done

echo
# Release feed metadata: `zeg update` reads latest.txt, SHA256SUMS and the
# per-platform archives straight from this directory.
printf '%s\n' "$VERSION" >dist/latest.txt

# Publishable site tree: what `https://zeg.joey.net.cn/` serves.
#
#   <site>/install.sh            one-liner installer (packaging/install.sh)
#   <site>/releases/latest.txt   version `zeg update`/`--version latest` reads
#   <site>/releases/SHA256SUMS   checksums of every archive
#   <site>/releases/<archives>   the release tarballs
#
# Copy it to the server's /data/zeg (mounted read-only into the portal as
# /srv/releases) with:
#   rsync -av --delete dist/site/releases/ <host>:/data/zeg/releases/
#   cp dist/site/install.sh <host>:…/releases/install.sh   (`make deploy` does both)
SITE=dist/site
rm -rf "$SITE"
mkdir -p "$SITE/releases"
cp packaging/install.sh "$SITE/install.sh"
chmod 755 "$SITE/install.sh"
cp "$SITE/install.sh" "$SITE/releases/install.sh"
cp dist/*.tar.gz "$SITE/releases/"
[ -f dist/SHA256SUMS ] && cp dist/SHA256SUMS "$SITE/releases/"
cp dist/latest.txt "$SITE/releases/latest.txt"

echo "==> dist/"
ls -lh dist/*.tar.gz
echo "latest.txt: $VERSION"
if [ -f dist/SHA256SUMS ]; then
    echo
    echo "SHA256SUMS:"
    cat dist/SHA256SUMS
fi
echo
echo "==> dist/site/ (publishable)"
find "$SITE" -maxdepth 2 -type f | sort
echo
echo "publish to https://zeg.joey.net.cn/:"
echo "  rsync -av --delete $SITE/releases/ <host>:/data/zeg/releases/"
echo "  (install.sh is published as releases/install.sh and served as /install.sh)"
echo "verify:"
echo "  curl -fsSL https://zeg.joey.net.cn/releases/latest.txt"
echo "  curl -fsSL https://zeg.joey.net.cn/install.sh | sh -s -- --dry-run"
