#!/bin/sh
# Render and load the zeg-web and frpc LaunchAgents for the current user.
#
# Environment overrides:
#   ZEG_BIN       absolute path to zeg (default: `command -v zeg`)
#   FRPC_BIN      absolute path to frpc (default: `command -v frpc`)
#   FRPC_CONFIG   frpc config path (default: /etc/frpc.toml)
#   ZEG_PORT      gateway port (default: 2010)
#   WORKDIR       working directory for the gateway (default: dirname of ZEG_BIN)
#   LOG_DIR       launchd stdout/stderr directory (default: /tmp)
#   LAUNCH_DIR    LaunchAgents directory (default: ~/Library/LaunchAgents)
#
# The script also unloads the legacy com.gamemaxi.zeg-web / com.gamemaxi.frpc
# labels so that only one gateway tries to bind the port.
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

ZEG_BIN=${ZEG_BIN:-$(command -v zeg || true)}
FRPC_BIN=${FRPC_BIN:-$(command -v frpc || true)}
FRPC_CONFIG=${FRPC_CONFIG:-/etc/frpc.toml}
ZEG_PORT=${ZEG_PORT:-2010}
WORKDIR=${WORKDIR:-}
LOG_DIR=${LOG_DIR:-/tmp}
LAUNCH_DIR=${LAUNCH_DIR:-$HOME/Library/LaunchAgents}
DRY_RUN=${DRY_RUN:-0}

if [ -z "$ZEG_BIN" ] || [ ! -x "$ZEG_BIN" ]; then
    echo "install-launchd: zeg binary not found; set ZEG_BIN=/path/to/zeg" >&2
    exit 1
fi
if [ -z "$FRPC_BIN" ] || [ ! -x "$FRPC_BIN" ]; then
    echo "install-launchd: frpc binary not found; set FRPC_BIN=/path/to/frpc" >&2
    exit 1
fi
# `zeg-out/bin/zeg` built while the repo-root tools/measure-vendor-size.sh is
# running links
# stub dependencies and is NOT a working binary (its KDL stub never reaches
# `.eof`, so config parsing loops forever: 100% CPU + unbounded memory).
# Refuse to supervise a binary whose package still points at the stubs.
ZEG_PKG_DIR=$(CDPATH= cd -- "$(dirname -- "$ZEG_BIN")/../.." 2>/dev/null && pwd || true)
if [ -n "$ZEG_PKG_DIR" ] && [ -f "$ZEG_PKG_DIR/build.zig.zon" ] &&
    grep -q 'vendor-size-probe' "$ZEG_PKG_DIR/build.zig.zon"; then
    echo "install-launchd: $ZEG_PKG_DIR/build.zig.zon uses ablation stubs (interrupted measure-vendor-size.sh?); rebuild with 'zig build' first" >&2
    exit 1
fi
if [ ! -r "$FRPC_CONFIG" ]; then
    echo "install-launchd: frpc config not readable: $FRPC_CONFIG" >&2
    exit 1
fi
if [ -z "$WORKDIR" ]; then
    WORKDIR=$(dirname "$ZEG_BIN")
fi
if [ ! -d "$WORKDIR" ]; then
    echo "install-launchd: working directory does not exist: $WORKDIR" >&2
    exit 1
fi

mkdir -p "$LAUNCH_DIR" "$LOG_DIR"

FRPC_SCRIPT="$LAUNCH_DIR/io.zeg.launch-frpc.sh"
UID_NUM=$(id -u)

# Escape characters that have special meaning in sed replacement text.
sed_escape() {
    printf '%s' "$1" | sed 's/[\\&|]/\\&/g'
}

render() {
    src=$1
    dst=$2
    sed \
        -e "s|@ZEG_BIN@|$(sed_escape "$ZEG_BIN")|g" \
        -e "s|@ZEG_PORT@|$(sed_escape "$ZEG_PORT")|g" \
        -e "s|@WORKDIR@|$(sed_escape "$WORKDIR")|g" \
        -e "s|@LOG_DIR@|$(sed_escape "$LOG_DIR")|g" \
        -e "s|@FRPC_BIN@|$(sed_escape "$FRPC_BIN")|g" \
        -e "s|@FRPC_CONFIG@|$(sed_escape "$FRPC_CONFIG")|g" \
        -e "s|@FRPC_SCRIPT@|$(sed_escape "$FRPC_SCRIPT")|g" \
        "$src" > "$dst"
}

render "$SCRIPT_DIR/launch-frpc.sh.in" "$FRPC_SCRIPT"
chmod 755 "$FRPC_SCRIPT"

render "$SCRIPT_DIR/io.zeg.web.plist.in" "$LAUNCH_DIR/io.zeg.web.plist"
render "$SCRIPT_DIR/io.zeg.frpc.plist.in" "$LAUNCH_DIR/io.zeg.frpc.plist"
chmod 644 "$LAUNCH_DIR/io.zeg.web.plist" "$LAUNCH_DIR/io.zeg.frpc.plist"

if [ "$DRY_RUN" = "1" ]; then
    echo "dry-run: rendered $LAUNCH_DIR/io.zeg.web.plist and $LAUNCH_DIR/io.zeg.frpc.plist"
    exit 0
fi

# Stop legacy agents and disable their plists so launchd does not load them
# again at the next login. Ignore "not loaded".
for old in com.gamemaxi.zeg-web com.gamemaxi.frpc; do
    launchctl bootout "gui/$UID_NUM/$old" 2>/dev/null || true
    old_plist="$LAUNCH_DIR/$old.plist"
    if [ -f "$old_plist" ]; then
        mv -f "$old_plist" "$old_plist.disabled"
    fi
done
for old in io.zeg.web io.zeg.frpc; do
    launchctl bootout "gui/$UID_NUM/$old" 2>/dev/null || true
done

launchctl bootstrap "gui/$UID_NUM" "$LAUNCH_DIR/io.zeg.frpc.plist"
launchctl bootstrap "gui/$UID_NUM" "$LAUNCH_DIR/io.zeg.web.plist"

echo "installed io.zeg.web (port $ZEG_PORT) and io.zeg.frpc"
echo "logs: $LOG_DIR/zeg-web.{stdout,stderr}.log, $LOG_DIR/zeg-frpc.{stdout,stderr}.log"
echo "status: launchctl print gui/$UID_NUM/io.zeg.web"
