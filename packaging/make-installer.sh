#!/bin/sh
# Build the small universal installer.
#
# Unlike the per-platform self-extracting scripts, this one detects the host
# OS/architecture and downloads the matching release tarball, so a single
# ~16 KB file works for macOS and Linux on both aarch64 and x86_64.
#
# Output: dist/zeg-install.sh
# Optional: ZEG_DEFAULT_REPO=OWNER/REPO bakes in the default release repo,
#           ZEG_DEFAULT_BASE_URL URL bakes in the release feed
#           (default: https://zeg.joey.net.cn/releases).
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO_DIR=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)
cd "$REPO_DIR"

VERSION=$(sed -n 's/^pub const VERSION: \[\]const u8 = "\(.*\)";/\1/p' \
    src/utils/consts.zig | head -n 1)
[ -n "$VERSION" ] || {
    echo "error: could not read VERSION from src/utils/consts.zig" >&2
    exit 1
}

DEFAULT_REPO=${ZEG_DEFAULT_REPO:-}
DEFAULT_BASE_URL=${ZEG_DEFAULT_BASE_URL:-}
case "$DEFAULT_REPO" in
    *"|"*)
        echo "error: ZEG_DEFAULT_REPO must not contain '|'" >&2
        exit 1
        ;;
esac

mkdir -p dist
out=dist/zeg-install.sh
sed \
    -e "s/^DEFAULT_VERSION=.*/DEFAULT_VERSION=\"$VERSION\"/" \
    -e "s|^DEFAULT_REPO=.*|DEFAULT_REPO=\"$DEFAULT_REPO\"|" \
    ${DEFAULT_BASE_URL:+-e "s|^DEFAULT_BASE_URL=.*|DEFAULT_BASE_URL=\"$DEFAULT_BASE_URL\"|"} \
    packaging/install.sh >"$out"
chmod 755 "$out"
sh -n "$out" || {
    echo "error: generated installer has a syntax error" >&2
    exit 1
}

echo "==> $out"
ls -lh "$out"

# The remaining messages only matter when the installer is published next to the
# release archives. `make install-dist` regenerates it for a local install and
# sets ZEG_PUBLISH_HINTS=0 to keep the output quiet.
if [ "${ZEG_PUBLISH_HINTS:-1}" -eq 1 ]; then
    if [ -n "$DEFAULT_REPO" ]; then
        echo "default repository: $DEFAULT_REPO"
    else
        echo "note: no default repository baked in; use ZEG_REPO/--repo or ZEG_BASE_URL/--base-url"
    fi

    # This wrapper downloads the release tarballs instead of embedding them, so
    # a stale dist/ is not a bug here - but publishing an installer next to
    # archives built before the current source is, and it looks exactly like
    # "the installer did not pick up my change". Warn instead of letting it
    # surprise anyone.
    stale_src=
    for path in src build.zig build.zig.zon; do
        [ -e "$path" ] || continue
        for pkg in dist/zeg-*-*.tar.gz; do
            [ -f "$pkg" ] || continue
            if [ -n "$(find "$path" -newer "$pkg" -print -quit 2>/dev/null)" ]; then
                stale_src=$path
                break 2
            fi
        done
    done
    if [ -n "$stale_src" ]; then
        echo "warning: dist/*.tar.gz are older than $stale_src; run 'make packages' before publishing" >&2
    fi
fi
