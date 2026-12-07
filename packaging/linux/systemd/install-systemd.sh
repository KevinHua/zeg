#!/bin/sh
# Render and enable zeg-web + frpc as systemd user units.
#
# Environment overrides: ZEG_BIN, FRPC_BIN, FRPC_CONFIG, ZEG_PORT, WORKDIR,
# UNIT_DIR (default: ~/.config/systemd/user).
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

ZEG_BIN=${ZEG_BIN:-$(command -v zeg || true)}
FRPC_BIN=${FRPC_BIN:-$(command -v frpc || true)}
FRPC_CONFIG=${FRPC_CONFIG:-/etc/frp/frpc.toml}
ZEG_PORT=${ZEG_PORT:-2010}
WORKDIR=${WORKDIR:-}
UNIT_DIR=${UNIT_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user}
DRY_RUN=${DRY_RUN:-0}

if [ -z "$ZEG_BIN" ] || [ ! -x "$ZEG_BIN" ]; then
    echo "install-systemd: zeg binary not found; set ZEG_BIN=/path/to/zeg" >&2
    exit 1
fi
if [ -z "$FRPC_BIN" ] || [ ! -x "$FRPC_BIN" ]; then
    echo "install-systemd: frpc binary not found; set FRPC_BIN=/path/to/frpc" >&2
    exit 1
fi
if [ ! -r "$FRPC_CONFIG" ]; then
    echo "install-systemd: frpc config not readable: $FRPC_CONFIG" >&2
    exit 1
fi
if [ -z "$WORKDIR" ]; then
    WORKDIR=$(dirname "$ZEG_BIN")
fi
if [ ! -d "$WORKDIR" ]; then
    echo "install-systemd: working directory does not exist: $WORKDIR" >&2
    exit 1
fi

mkdir -p "$UNIT_DIR"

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
        -e "s|@FRPC_BIN@|$(sed_escape "$FRPC_BIN")|g" \
        -e "s|@FRPC_CONFIG@|$(sed_escape "$FRPC_CONFIG")|g" \
        "$src" > "$dst"
}

render "$SCRIPT_DIR/io.zeg.web.service.in" "$UNIT_DIR/io.zeg.web.service"
render "$SCRIPT_DIR/io.zeg.frpc.service.in" "$UNIT_DIR/io.zeg.frpc.service"
chmod 644 "$UNIT_DIR/io.zeg.web.service" "$UNIT_DIR/io.zeg.frpc.service"

if [ "$DRY_RUN" = "1" ]; then
    echo "dry-run: rendered $UNIT_DIR/io.zeg.web.service and $UNIT_DIR/io.zeg.frpc.service"
    exit 0
fi

systemctl --user daemon-reload
systemctl --user enable --now io.zeg.frpc.service io.zeg.web.service

echo "installed io.zeg.web (port $ZEG_PORT) and io.zeg.frpc"
echo "status: systemctl --user status io.zeg.web.service io.zeg.frpc.service"
echo "logs:   journalctl --user -u io.zeg.web.service -f"
