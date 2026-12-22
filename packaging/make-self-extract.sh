#!/bin/sh
# Build self-contained, self-extracting installer scripts.
#
# Each output contains packaging/install.sh plus a base64-encoded release
# tarball. Running it requires no network access:
#   sh zeg-<version>-<os>-<arch>[-gnu]-install.sh [install.sh options]
#
# Outputs:
#   dist/zeg-<version>-macos-aarch64-install.sh
#   dist/zeg-<version>-macos-x86_64-install.sh
#   dist/zeg-<version>-linux-x86_64-install.sh
#   dist/zeg-<version>-linux-aarch64-install.sh
#   dist/zeg-<version>-linux-x86_64-install.sh        (static musl, default)
#   dist/zeg-<version>-linux-x86_64-gnu-install.sh    (host glibc)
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

# target|os|arch|libc (`libc` is `none` for macOS, `gnu`/`musl` for Linux)
TARGETS='
aarch64-macos|macos|aarch64|none
x86_64-macos|macos|x86_64|none
x86_64-linux-gnu|linux|x86_64|gnu
aarch64-linux-gnu|linux|aarch64|gnu
x86_64-linux-musl|linux|x86_64|musl
aarch64-linux-musl|linux|aarch64|musl
'

if command -v shasum >/dev/null 2>&1; then
    SHA="shasum -a 256"
elif command -v sha256sum >/dev/null 2>&1; then
    SHA="sha256sum"
else
    echo "error: shasum or sha256sum is required" >&2
    exit 1
fi

if [ ! -f packaging/install.sh ]; then
    echo "error: packaging/install.sh not found" >&2
    exit 1
fi
if ! command -v base64 >/dev/null 2>&1; then
    echo "error: base64 is required to build self-extracting installers" >&2
    exit 1
fi

# A self-extracting installer *embeds* the release tarball, so shipping one
# built from out-of-date archives silently installs a stale zeg (that is how a
# freshly added `zeg setup` behaviour once went missing from an installer test).
# Compare the archives against every file that can end up in the binary.
archives_stale() {
    [ -f "$1" ] || return 0
    for path in src build.zig build.zig.zon; do
        [ -e "$path" ] || continue
        if [ -n "$(find "$path" -newer "$1" -print -quit 2>/dev/null)" ]; then
            return 0
        fi
    done
    return 1
}

need_packages=0
stale=0
for entry in $TARGETS; do
    # Same field order as the emit loop below: target|os|arch|libc. The glibc
    # archive carries a `-gnu` suffix; the static musl one is the unsuffixed
    # default (see make-release.sh). Getting this wrong here made every run
    # report "archives missing" (and rebuild all six targets) even when
    # `make packages` had just written them.
    rest=${entry#*|}
    os=${rest%%|*}
    rest=${rest#*|}
    arch=${rest%%|*}
    libc=${rest#*|}
    pkg="zeg-$VERSION-$os-$arch.tar.gz"
    if [ "$libc" = gnu ]; then
        pkg="zeg-$VERSION-$os-$arch-gnu.tar.gz"
    fi
    [ -f "dist/$pkg" ] || need_packages=1
done
if [ "$need_packages" -eq 0 ] && archives_stale "dist/zeg-$VERSION-macos-x86_64.tar.gz"; then
    echo "==> release archives are older than the source tree"
    stale=1
fi
if [ "$need_packages" -eq 1 ]; then
    echo "==> release archives missing; running 'make packages'"
    make packages
elif [ "$stale" -eq 1 ]; then
    echo "==> running 'make packages' so the embedded binaries match src/"
    make packages
fi

mkdir -p dist
rm -f dist/self-extract-SHA256SUMS
printf 'Building self-extracting installers for zeg %s\n' "$VERSION"

for entry in $TARGETS; do
    target=${entry%%|*}
    rest=${entry#*|}
    os=${rest%%|*}
    rest=${rest#*|}
    arch=${rest%%|*}
    libc=${rest#*|}
    pkg="zeg-$VERSION-$os-$arch.tar.gz"
    out="dist/zeg-$VERSION-$os-$arch-install.sh"
    if [ "$libc" = gnu ]; then
        pkg="zeg-$VERSION-$os-$arch-gnu.tar.gz"
        out="dist/zeg-$VERSION-$os-$arch-gnu-install.sh"
    fi

    if [ ! -f "dist/$pkg" ]; then
        echo "error: missing dist/$pkg" >&2
        exit 1
    fi

    echo "==> $out ($target)"
    sha=$($SHA "dist/$pkg" | awk '{print $1}')

    tmp="$out.tmp"
    # Pin the installer to this release version.
    sed "s/^DEFAULT_VERSION=.*/DEFAULT_VERSION=\"$VERSION\"/" \
        packaging/install.sh >"$tmp"

    # install.sh ends with `exit 0`; the payload is placed after it inside a
    # here-doc so the whole file remains valid for `sh -n`.
    {
        printf '\n# __ZEG_PAYLOAD_VERSION=%s\n' "$VERSION"
        printf '# __ZEG_PAYLOAD_PACKAGE=%s\n' "$pkg"
        printf '# __ZEG_PAYLOAD_SHA256=%s\n' "$sha"
        printf ": <<'__ZEG_SELF_EXTRACT_PAYLOAD__'\n"
        printf '__ZEG_PAYLOAD_BEGIN__\n'
        base64 <"dist/$pkg"
        printf '__ZEG_PAYLOAD_END__\n'
        printf '__ZEG_SELF_EXTRACT_PAYLOAD__\n'
    } >>"$tmp"

    chmod 755 "$tmp"
    sh -n "$tmp" || {
        echo "error: generated installer has a syntax error" >&2
        rm -f "$tmp"
        exit 1
    }
    mv "$tmp" "$out"
    base_out=$(basename "$out")
    (cd dist && $SHA "$base_out") >>dist/self-extract-SHA256SUMS
done

echo
echo "==> self-extracting installers:"
ls -lh dist/zeg-*-install.sh
echo
echo "SHA256SUMS:"
cat dist/self-extract-SHA256SUMS
