#!/bin/sh
# zeg installer for macOS and Linux (glibc and musl).
#
# Usage:
#   sh install.sh [OPTIONS]
#   curl -fsSL <install.sh URL> | sh
#   curl -fsSL <install.sh URL> | sh -s -- --user
#   wget -qO- <install.sh URL> | sh
#
# The installer detects the OS/architecture (and, on Linux, the libc),
# downloads the matching zeg-<version>-<os>-<arch>[-gnu].tar.gz from the
# release directory, verifies SHA256SUMS when available, and installs bin/zeg.
#
# Default install locations (auto mode):
#   macOS  root: /usr/local/bin; non-root: ~/.local/bin
#          (Homebrew/system directories are never touched without --system)
#   Linux  root/writable /usr/local/bin, else ~/.local/bin
# Use --system / --user / --prefix / --bin-dir to override.
# --with-docs / --with-share additionally install documentation and the
# web page / deployment templates.
#
# Inside WSL the script prints a short hint (use the Linux build from a WSL
# shell, keep zeg's data off /mnt/c) and installs exactly as on Linux. The
# maintainer-level details live in docs/windows-wsl.md (not shipped).
set -eu

# Default to the newest published release (read from latest.txt) so routine
# releases do not require editing this script. Pin a version with
# --version VERSION or ZEG_VERSION.
DEFAULT_VERSION="latest"
# Release endpoints can be overridden with ZEG_VERSION / ZEG_REPO / ZEG_BASE_URL
# or the options below.
# Hosted release directory (flat layout: latest.txt, SHA256SUMS and the
# zeg-<version>-<os>-<arch>[-gnu].tar.gz archives). This is where
# `packaging/make-release.sh` publishes and what `zeg update` uses by default.
DEFAULT_BASE_URL="https://zeg.joey.net.cn/releases"
# Optional GitHub fallback for `--repo OWNER/REPO` (GitHub API for "latest",
# https://github.com/<repo>/releases/download/v<version> for the archives).
DEFAULT_REPO=""

VERSION=${ZEG_VERSION:-$DEFAULT_VERSION}
REPO=${ZEG_REPO:-$DEFAULT_REPO}
BASE_URL=${ZEG_BASE_URL:-}
# Install from an already built tree (bin/zeg, share/...); downloads nothing.
LOCAL_DIR=${ZEG_LOCAL_DIR:-}
MODE=auto
PREFIX_ARG=
BIN_DIR_ARG=
WITH_DOCS=0
WITH_SHARE=0
MODIFY_PATH=${ZEG_NO_MODIFY_PATH:+0}
MODIFY_PATH=${MODIFY_PATH:-1}
PRINT_PATH=0
DRY_RUN=0
# Linux package flavour (`gnu`/`musl`); detected below unless ZEG_LIBC/--libc
# says otherwise. Always `none` on macOS.
LIBC=${ZEG_LIBC:-}
# Set when the flavour came from the user (`--libc`/`ZEG_LIBC`), so the embedded
# payload check below never overrides an explicit request.
LIBC_EXPLICIT=0
[ -n "$LIBC" ] && LIBC_EXPLICIT=1

usage() {
    cat <<EOF
zeg installer

Usage: sh install.sh [OPTIONS]

Options:
  --version VERSION   Release version (default: latest; "latest" reads
                      latest.txt from the release directory, or the GitHub
                      API when --repo is used)
  --repo OWNER/REPO   GitHub repository hosting the releases (alternative to
                      the hosted feed; "latest" then uses the GitHub API)
  --base-url URL      Directory containing the release archives
                      (default: $DEFAULT_BASE_URL; local paths and file:// work)
  --local-dir DIR     Install from an already built tree (DIR/bin/zeg, plus
                      DIR/share/... for --with-docs/--with-share) instead of
                      downloading an archive. `--base-url` still wins.
  --system            Install to /usr/local/bin (uses sudo if needed)
  --user              Install to \${XDG_BIN_HOME:-~/.local/bin}
  --prefix DIR        Install to DIR/bin (and DIR/share with --with-*)
  --bin-dir DIR       Install to exactly DIR
  --libc LIBC         Linux package flavour: musl (static, the default
                      download) or gnu (dynamically linked)
                      (default: musl on musl hosts, gnu on glibc hosts)
  --with-docs         Also install documentation (share/doc/zeg)
  --with-share        Also install the web page/deployment templates
                      (share/zeg: install.sh, nginx/frp, launchd/systemd)
  --dry-run           Print detection/URLs without downloading
  --no-modify-path    Do not touch your shell rc files; just print the line
  --print-path        Install, then print only `export PATH=...` on stdout
                      (human output goes to stderr), for:
                        eval "$(sh install.sh --print-path)"
  -h, --help          Show this help

Notes:
  Inside WSL the installer prints a hint and then installs the Linux build:
  run zeg from a WSL shell and keep its data on the WSL filesystem (/mnt/c
  has no Unix sockets or filesystem notifications).
  On Linux the default package is the static musl build (no libc suffix); it
  runs on both musl and glibc hosts. The dynamically linked glibc build is the
  `-gnu` package, chosen automatically on a glibc host — pass --libc=musl to
  take the static build there instead.

Environment:
  ZEG_VERSION, ZEG_REPO, ZEG_BASE_URL
  ZEG_LOCAL_DIR       Same as --local-dir
  ZEG_OS / ZEG_ARCH   Override detection (mainly for testing)
  ZEG_LIBC            Override the Linux libc flavour (gnu or musl)
  ZEG_SKIP_CHECKSUM=1 Skip SHA256SUMS verification
  ZEG_NO_MODIFY_PATH=1 Same as --no-modify-path
EOF
}

die() {
    printf 'zeg install: %s\n' "$*" >&2
    exit 1
}

need_arg() {
    [ "$#" -ge 2 ] || die "option $1 requires a value"
}

# Self-extracting installers append a base64 tar.gz after an `exit 0` and a
# here-doc (so the trailing block stays syntactically valid for `sh -n`).
has_embedded_payload() {
    [ -f "$0" ] && grep -q '^__ZEG_PAYLOAD_BEGIN__$' "$0" 2>/dev/null
}

embedded_meta() {
    [ -f "$0" ] || return 1
    sed -n "s/^# __ZEG_PAYLOAD_$1=//p" "$0" 2>/dev/null | head -n 1
}

decode_payload() {
    encoded=$1
    out=$2
    # GNU coreutils accepts `--decode`/`-d`, macOS/BSD use `-D`, and BusyBox
    # (Alpine's base64) only understands `-d`. Try each spelling before
    # falling back to openssl.
    if base64 --decode <"$encoded" >"$out" 2>/dev/null; then
        return 0
    fi
    if base64 -D <"$encoded" >"$out" 2>/dev/null; then
        return 0
    fi
    if base64 -d <"$encoded" >"$out" 2>/dev/null; then
        return 0
    fi
    if command -v openssl >/dev/null 2>&1; then
        if openssl base64 -d -A -in "$encoded" -out "$out" 2>/dev/null; then
            return 0
        fi
    fi
    return 1
}

# ── Option parsing ───────────────────────────────────────────────────────────
while [ "$#" -gt 0 ]; do
    case "$1" in
        --version) need_arg "$@"; VERSION=$2; shift 2 ;;
        --version=*) VERSION=${1#*=}; shift ;;
        --repo) need_arg "$@"; REPO=$2; shift 2 ;;
        --repo=*) REPO=${1#*=}; shift ;;
        --base-url) need_arg "$@"; BASE_URL=$2; shift 2 ;;
        --base-url=*) BASE_URL=${1#*=}; shift ;;
        --local-dir) need_arg "$@"; LOCAL_DIR=$2; shift 2 ;;
        --local-dir=*) LOCAL_DIR=${1#*=}; shift ;;
        --system) MODE=system; shift ;;
        --user) MODE=user; shift ;;
        --prefix) need_arg "$@"; PREFIX_ARG=$2; shift 2 ;;
        --prefix=*) PREFIX_ARG=${1#*=}; shift ;;
        --bin-dir) need_arg "$@"; BIN_DIR_ARG=$2; shift 2 ;;
        --bin-dir=*) BIN_DIR_ARG=${1#*=}; shift ;;
        --libc) need_arg "$@"; LIBC=$2; LIBC_EXPLICIT=1; shift 2 ;;
        --libc=*) LIBC=${1#*=}; LIBC_EXPLICIT=1; shift ;;
        --with-docs) WITH_DOCS=1; shift ;;
        --with-share) WITH_SHARE=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        --no-modify-path) MODIFY_PATH=0; shift ;;
        --print-path)
            # `eval "$(sh install.sh --print-path)"`: everything else this
            # script says goes to stderr, stdout carries only the export line.
            PRINT_PATH=1
            exec 3>&1 1>&2
            shift
            ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option: $1 (try --help)" ;;
    esac
done

[ -n "$VERSION" ] || VERSION=$DEFAULT_VERSION

# A local build tree wins over the dist/ autodetection below, so `make install`
# never installs an archive that happens to sit next to the script.
if [ -n "$LOCAL_DIR" ]; then
    [ -d "$LOCAL_DIR" ] || die "local directory does not exist: $LOCAL_DIR"
    LOCAL_DIR=$(CDPATH= cd -- "$LOCAL_DIR" && pwd)
fi

# ── OS / architecture detection ─────────────────────────────────────────────
OS_RAW=${ZEG_OS:-$(uname -s)}
case "$OS_RAW" in
    Darwin|darwin|macos|macOS) OS=macos; OS_LABEL=macOS ;;
    Linux|linux) OS=linux; OS_LABEL=Linux ;;
    *) die "unsupported OS '$OS_RAW' (supported: macOS, Linux)" ;;
esac

ARCH_RAW=${ZEG_ARCH:-$(uname -m)}
case "$ARCH_RAW" in
    arm64|aarch64) ARCH=aarch64 ;;
    x86_64|amd64) ARCH=x86_64 ;;
    *) die "unsupported architecture '$ARCH_RAW' (supported: aarch64, x86_64)" ;;
esac

DISTRO_ID=
DISTRO_NAME=
if [ "$OS" = linux ] && [ -r /etc/os-release ]; then
    # Source in a subshell: /etc/os-release defines VERSION (Debian's is
    # "12 (bookworm)"), which would otherwise overwrite the zeg version and
    # produce archive names like `zeg-12 (bookworm)-linux-x86_64.tar.gz`.
    DISTRO_ID=$(. /etc/os-release 2>/dev/null || true; printf '%s' "${ID:-}")
    DISTRO_NAME=$(. /etc/os-release 2>/dev/null || true; printf '%s' "${PRETTY_NAME:-${NAME:-Linux}}")
fi

is_termux() {
    [ -n "${TERMUX_VERSION:-}" ] || [ -d /data/data/com.termux ]
}

# Windows Subsystem for Linux: the Linux build works, but zeg must run from a
# WSL shell and keep its data on the WSL filesystem (docs/windows-wsl.md).
is_wsl() {
    if [ -n "${WSL_DISTRO_NAME:-}" ] || [ -n "${WSL_INTEROP:-}" ]; then
        return 0
    fi
    if [ -r /proc/sys/kernel/osrelease ] &&
        grep -qi microsoft /proc/sys/kernel/osrelease 2>/dev/null; then
        return 0
    fi
    return 1
}

WSL_DISTRO=
if [ "$OS" = linux ] && is_wsl; then
    WSL_DISTRO=${WSL_DISTRO_NAME:-WSL}
fi

# Hint only: never changes what gets installed where. Printed before the
# libc/Termux checks so an Alpine/musl WSL still sees the context.
if [ -n "$WSL_DISTRO" ]; then
    cat <<EOF
Detected Windows Subsystem for Linux ($WSL_DISTRO).
  Run zeg from a WSL shell (not from cmd.exe/PowerShell) and keep its data on
  the WSL filesystem: Unix sockets and filesystem notifications do not work on
  /mnt/c (Windows drives), so ~/.config/zeg, ~/.local/share/zeg and the session
  sockets must stay inside the distro. After installing, \`zeg setup --check\`
  prints the detected terminal and WSL diagnostics.
EOF
fi

# Linux releases come in two flavours: the static musl build (the unsuffixed
# default, runs on musl *and* glibc hosts) and the dynamically linked glibc
# build (`-linux-<arch>-gnu`). A glibc host gets the `-gnu` package, a musl
# host the default one; ZEG_LIBC/--libc overrides detection (e.g. installing
# into a musl chroot from a glibc host, or forcing the static build on glibc).
if [ "$OS" = linux ] && is_termux; then
    die "Termux/Android is not supported by the prebuilt packages (build zeg from source)"
fi
if [ "$OS" = macos ]; then
    LIBC=none
elif [ -z "$LIBC" ]; then
    LIBC=gnu
    if [ -f /etc/alpine-release ] || ls /lib/ld-musl-*.so.1 >/dev/null 2>&1; then
        LIBC=musl
    elif command -v ldd >/dev/null 2>&1 &&
        ldd --version 2>&1 | head -n 1 | grep -qi musl; then
        LIBC=musl
    fi
fi
case "$LIBC" in
    gnu|musl|none) ;;
    *) die "unsupported libc '$LIBC' (use gnu or musl)" ;;
esac

# ── Install directory selection ─────────────────────────────────────────────
is_writable() { [ -d "$1" ] && [ -w "$1" ]; }

user_bin_dir() {
    if [ -n "${XDG_BIN_HOME:-}" ]; then
        printf '%s\n' "$XDG_BIN_HOME"
    else
        printf '%s\n' "${HOME:-/tmp}/.local/bin"
    fi
}

user_data_dir() {
    if [ -n "${XDG_DATA_HOME:-}" ]; then
        printf '%s\n' "$XDG_DATA_HOME"
    else
        printf '%s\n' "${HOME:-/tmp}/.local/share"
    fi
}

# Documents go to <prefix>/share/doc/zeg (system/--prefix) or
# <user-data>/doc/zeg (user installs); share assets go to <prefix>/share/zeg
# or <user-data>/zeg.
compute_share_destinations() {
    scope=prefix
    if [ "$MODE" = user ]; then
        scope=user
    elif [ "$MODE" = system ] || [ -n "$PREFIX_ARG" ]; then
        scope=prefix
    elif [ -z "$BIN_DIR_ARG" ] && [ "$DEST_DIR" = "$(user_bin_dir)" ]; then
        scope=user
    elif [ -n "${HOME:-}" ] && [ "${DEST_DIR#"$HOME"/}" != "$DEST_DIR" ]; then
        scope=user
    fi

    if [ "$scope" = user ]; then
        data_root=$(user_data_dir)
        DOC_DEST="$data_root/doc/zeg"
        SHARE_DEST="$data_root/zeg"
    else
        prefix_dir=$(dirname "$DEST_DIR")
        DOC_DEST="$prefix_dir/share/doc/zeg"
        SHARE_DEST="$prefix_dir/share/zeg"
    fi
}

detect_install_dir() {
    if [ "$(id -u)" -eq 0 ]; then
        printf '%s\n' /usr/local/bin
        return
    fi
    if [ "$OS" = linux ]; then
        # Immutable/Nix-style systems do not keep /usr/local between updates.
        case "$DISTRO_ID" in
            nixos|*silverblue*|*kinoite*|*ostree*)
                user_bin_dir
                return
                ;;
        esac
    fi
    if [ "$OS" = macos ]; then
        # Never write into Homebrew or other system prefixes without an
        # explicit --system/--prefix; prefer the user's own bin directory.
        user_bin_dir
        return
    fi
    if is_writable /usr/local/bin; then
        printf '%s\n' /usr/local/bin
        return
    fi
    user_bin_dir
}

if [ -n "$BIN_DIR_ARG" ]; then
    DEST_DIR=$BIN_DIR_ARG
elif [ -n "$PREFIX_ARG" ]; then
    DEST_DIR="$PREFIX_ARG/bin"
elif [ "$MODE" = user ]; then
    DEST_DIR=$(user_bin_dir)
elif [ "$MODE" = system ]; then
    DEST_DIR=/usr/local/bin
else
    DEST_DIR=$(detect_install_dir)
fi

compute_share_destinations

# ── Download helpers ────────────────────────────────────────────────────────
if command -v curl >/dev/null 2>&1; then
    DOWNLOADER=curl
elif command -v wget >/dev/null 2>&1; then
    DOWNLOADER=wget
else
    DOWNLOADER=
fi

fetch_to() {
    url=$1
    out=$2
    case "$url" in
        file://*)
            cp "${url#file://}" "$out"
            ;;
        /*)
            cp "$url" "$out"
            ;;
        *)
            [ -n "$DOWNLOADER" ] || die "curl or wget is required to download $url"
            if [ "$DOWNLOADER" = curl ]; then
                curl -fL --retry 3 --connect-timeout 20 -o "$out" "$url"
            else
                wget -q --tries=3 --timeout=20 -O "$out" "$url"
            fi
            ;;
    esac
}

fetch_stdout() {
    url=$1
    case "$url" in
        file://*) cat "${url#file://}" ;;
        /*) cat "$url" ;;
        *)
            [ -n "$DOWNLOADER" ] || die "curl or wget is required to download $url"
            if [ "$DOWNLOADER" = curl ]; then
                curl -fsSL --retry 3 --connect-timeout 20 "$url"
            else
                wget -q --tries=3 --timeout=20 -O - "$url"
            fi
            ;;
    esac
}

github_latest_version() {
    api="https://api.github.com/repos/$REPO/releases/latest"
    json=$(fetch_stdout "$api") || die "could not query $api"
    tag=$(printf '%s\n' "$json" | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"v\{0,1\}\([^"]*\)".*/\1/p' | head -n 1)
    [ -n "$tag" ] || die "could not determine the latest release version from $api"
    printf '%s\n' "$tag"
}

resolve_latest_version() {
    # When a repository is configured without an explicit base URL, ask its
    # GitHub API first (a fork's default repository should not hit the
    # upstream hosted feed).
    if [ -z "${BASE_URL:-}" ] && [ -n "$REPO" ]; then
        github_latest_version
        return 0
    fi
    # latest.txt next to the archives (explicit/local dist or hosted feed).
    for base in "${BASE_URL:-}" "${ZEG_LOCAL_DIST:-}" "$DEFAULT_BASE_URL"; do
        [ -n "$base" ] || continue
        if txt=$(fetch_stdout "$base/latest.txt" 2>/dev/null); then
            tag=$(printf '%s\n' "$txt" | sed -n '1{s/[[:space:]]*$//;p;q;}')
            case "$tag" in
                v[0-9]*) printf '%s\n' "${tag#v}"; return 0 ;;
                [0-9]*) printf '%s\n' "$tag"; return 0 ;;
            esac
        fi
    done
    if [ -n "$REPO" ]; then
        github_latest_version
        return 0
    fi
    die "could not determine the latest version: no latest.txt at ${BASE_URL:-$DEFAULT_BASE_URL} (pass --version or --repo)"
}

# Resolve a self-extracting installer's bundled metadata before touching the
# network: the payload is offline and always pinned to its own version.
EMBEDDED=0
EMBEDDED_PACKAGE=
EMBEDDED_SHA256=
EMBEDDED_VERSION=
if has_embedded_payload; then
    EMBEDDED=1
    EMBEDDED_PACKAGE=$(embedded_meta PACKAGE)
    EMBEDDED_SHA256=$(embedded_meta SHA256)
    EMBEDDED_VERSION=$(embedded_meta VERSION)
fi

script_path=$0
script_dir=
case "$script_path" in
    */*) script_dir=$(CDPATH= cd -- "$(dirname -- "$script_path")" 2>/dev/null && pwd || true) ;;
esac

# Locate a local release directory (ZEG_LOCAL_DIST, next to the script, PWD).
find_local_dist() {
    lookup=$1
    [ -z "$BASE_URL" ] && [ -z "$LOCAL_DIR" ] && [ "$EMBEDDED" -eq 0 ] || return 0
    for candidate in \
        "${ZEG_LOCAL_DIST:-}" \
        "${script_dir:-}" \
        "${script_dir:+$script_dir/../dist}" \
        "${script_dir:+$script_dir/dist}" \
        "$PWD" \
        "$PWD/dist"
    do
        if [ -n "$candidate" ] && [ -d "$candidate" ] && \
           ls "$candidate/$lookup" >/dev/null 2>&1; then
            BASE_URL=$candidate
            return 0
        fi
    done
}

# Running the script from an extracted package: install its bundled binary
# directly instead of downloading anything.
LOCAL_BIN=
if [ "$EMBEDDED" -eq 0 ] && [ -z "$BASE_URL" ] && [ -n "$LOCAL_DIR" ]; then
    [ -x "$LOCAL_DIR/bin/zeg" ] || die "$LOCAL_DIR has no bin/zeg; build it first (zig build)"
    LOCAL_BIN=$LOCAL_DIR/bin/zeg
fi

# Prefer a release directory next to the script/PWD over the network. With the
# default `latest` that directory is identified by latest.txt; an explicit
# version matches its archive directly.
if [ "$VERSION" != latest ]; then
    PACKAGE="zeg-$VERSION-$OS-$ARCH.tar.gz"
    if [ "$OS" = linux ] && [ "$LIBC" = gnu ]; then
        PACKAGE="zeg-$VERSION-$OS-$ARCH-gnu.tar.gz"
    fi
    find_local_dist "$PACKAGE"
else
    find_local_dist latest.txt
fi

# A binary bundled next to the script (extracted package / source tree) also
# avoids the network.
if [ "$EMBEDDED" -eq 0 ] && [ -z "$BASE_URL" ] && [ -z "$LOCAL_DIR" ] && [ -z "$LOCAL_BIN" ]; then
    for candidate in \
        "${script_dir:+$script_dir/../../bin/zeg}" \
        "${script_dir:+$script_dir/bin/zeg}" \
        "$PWD/bin/zeg"
    do
        if [ -n "$candidate" ] && [ -x "$candidate" ]; then
            LOCAL_BIN=$candidate
            break
        fi
    done
fi

was_latest=0
if [ "$VERSION" = latest ]; then
    was_latest=1
    if [ "$EMBEDDED" -eq 1 ]; then
        [ -n "$EMBEDDED_VERSION" ] || die "embedded installer has no version metadata; pass --version VERSION"
        VERSION=$EMBEDDED_VERSION
    elif [ -n "$LOCAL_BIN" ]; then
        # Local build/extracted tree: show the binary's own version instead of
        # the `latest` placeholder (fall back to latest if it cannot report).
        detected=$("$LOCAL_BIN" --version 2>/dev/null | awk '{print $2; exit}')
        [ -n "$detected" ] && VERSION=$detected
    else
        VERSION=$(resolve_latest_version)
    fi
fi

PACKAGE="zeg-$VERSION-$OS-$ARCH.tar.gz"
if [ "$OS" = linux ] && [ "$LIBC" = gnu ]; then
    PACKAGE="zeg-$VERSION-$OS-$ARCH-gnu.tar.gz"
fi

if [ "$EMBEDDED" -eq 1 ]; then
    if [ -n "$EMBEDDED_PACKAGE" ] && [ "$EMBEDDED_PACKAGE" != "$PACKAGE" ]; then
        # The unsuffixed Linux package is the *static musl* build, so an
        # installer carrying it works on a glibc host too — that is the whole
        # point of it being the default download. The other direction is not
        # acceptable: a `-gnu` payload needs the host glibc, so it must never
        # be installed on a musl host. An explicit `--libc=gnu` is a request,
        # not a detection result, and is never silently overridden.
        case "$EMBEDDED_PACKAGE" in
            *-gnu.tar.gz)
                die "this installer contains $EMBEDDED_PACKAGE, but this host needs $PACKAGE"
                ;;
            *)
                if [ "$OS" = linux ] && [ "$LIBC" = gnu ] && [ "$LIBC_EXPLICIT" -eq 0 ]; then
                    LIBC=musl
                    PACKAGE=$EMBEDDED_PACKAGE
                else
                    die "this installer contains $EMBEDDED_PACKAGE, but this host needs $PACKAGE"
                fi
                ;;
        esac
    fi
fi

# If latest was resolved from the network, still prefer a matching archive in
# a local dist/ directory (for directories without latest.txt).
if [ "$was_latest" -eq 1 ] && [ "$VERSION" != latest ]; then
    find_local_dist "$PACKAGE"
fi

if [ "$EMBEDDED" -eq 0 ] && [ -z "$BASE_URL" ] && [ -z "$LOCAL_BIN" ]; then
    if [ -n "$REPO" ]; then
        BASE_URL="https://github.com/$REPO/releases/download/v$VERSION"
    else
        # Default: the hosted release feed (flat layout, same as `zeg update`).
        BASE_URL=$DEFAULT_BASE_URL
    fi
fi

# A local release directory may be given as a relative path.
if [ -d "$BASE_URL" ] && [ "${BASE_URL#file://}" = "$BASE_URL" ]; then
    BASE_URL=$(CDPATH= cd -- "$BASE_URL" && pwd)
fi

ARCHIVE_URL="$BASE_URL/$PACKAGE"
SUMS_URL="$BASE_URL/SHA256SUMS"

# ---- PATH ------------------------------------------------------------------
# A fresh binary in a directory the shell does not search is a broken install:
# `zeg` would report "command not found" and the user has to figure out why.
# So: add the directory to the shell startup file, and make it usable *now*.
#
# "Now" has one hard limit worth knowing: a child process cannot change its
# parent shell's environment. When this file is *sourced* (`. zeg-install.sh`)
# the PATH export below does reach the current shell; when it is executed
# (`sh install.sh`, `curl | sh`) it cannot, and the script prints the exact
# line to paste instead of pretending otherwise.
path_has_dir() {
    case ":${PATH:-}:" in
        *":$1:"*) return 0 ;;
    esac
    return 1
}

# The startup file the user's shell actually reads.
shell_rc_file() {
    shell_name=$(basename "${SHELL:-sh}" 2>/dev/null || echo sh)
    case "$shell_name" in
        zsh)
            printf '%s\n' "${ZDOTDIR:-$HOME}/.zshrc"
            ;;
        fish)
            printf '%s\n' "${XDG_CONFIG_HOME:-$HOME/.config}/fish/config.fish"
            ;;
        bash)
            # Interactive non-login shells read ~/.bashrc; a login shell reads
            # ~/.bash_profile. Cover both when they exist and are not linked.
            if [ -f "$HOME/.bashrc" ] || [ ! -f "$HOME/.bash_profile" ]; then
                printf '%s\n' "$HOME/.bashrc"
            fi
            if [ -f "$HOME/.bash_profile" ] &&
                ! grep -q 'bashrc' "$HOME/.bash_profile" 2>/dev/null; then
                printf '%s\n' "$HOME/.bash_profile"
            fi
            ;;
        *)
            printf '%s\n' "${HOME}/.profile"
            ;;
    esac
}

add_to_rc() {
    rc=$1
    dir=$2
    marker="# zeg: put $dir on PATH (added by the zeg installer)"
    if [ -f "$rc" ] && grep -Fq "$marker" "$rc"; then
        return 1
    fi
    mkdir -p "$(dirname "$rc")" 2>/dev/null || true
    {
        printf '\n%s\n' "$marker"
        case "$rc" in
            */config.fish)
                # fish 3.2+ has `fish_add_path` (idempotent); the comment keeps
                # it readable for anyone who greps their rc files later.
                printf '# (fish) prepend the directory only if it is missing\n'
                printf 'fish_add_path --prepend %s\n' "'$dir'"
                ;;
            *)
                # Guarded so re-sourcing a file that already added the dir (by
                # this or any other tool) cannot stack duplicates.
                printf 'case ":$PATH:" in *":%s:"*) ;; *) PATH="%s:$PATH" ;; esac\n' "$dir" "$dir"
                printf 'export PATH\n'
                ;;
        esac
    } >>"$rc" 2>/dev/null || return 2
    return 0
}


if [ "$DRY_RUN" -eq 1 ]; then
    printf 'OS:          %s (%s)\n' "$OS" "$OS_RAW"
    printf 'Arch:        %s (%s)\n' "$ARCH" "$ARCH_RAW"
    [ "$OS" = linux ] && printf 'Libc:        %s\n' "$LIBC"
    [ -n "$DISTRO_NAME" ] && printf 'Distribution: %s\n' "$DISTRO_NAME"
    [ -n "$WSL_DISTRO" ] && printf 'WSL:         yes (%s)\n' "$WSL_DISTRO"
    printf 'Version:     %s\n' "$VERSION"
    if [ "$EMBEDDED" -eq 1 ]; then
        printf 'Source:      embedded payload (%s)\n' "$PACKAGE"
    elif [ -n "$LOCAL_BIN" ]; then
        if [ -n "$LOCAL_DIR" ]; then
            printf 'Source:      %s (local build)\n' "$LOCAL_BIN"
        else
            printf 'Source:      %s (bundled)\n' "$LOCAL_BIN"
        fi
    else
        printf 'Package:     %s\n' "$PACKAGE"
        printf 'Source:      %s\n' "$ARCHIVE_URL"
    fi
    printf 'Install dir: %s\n' "$DEST_DIR"
    [ "$WITH_DOCS" -eq 1 ] && printf 'Docs:        %s\n' "$DOC_DEST"
    [ "$WITH_SHARE" -eq 1 ] && printf 'Share:       %s\n' "$SHARE_DEST"
    printf 'Path:        %s\n' "$DEST_DIR"
    exit 0
fi

# ── Download and verify ─────────────────────────────────────────────────────
TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/zeg-install.XXXXXX") || die "could not create a temporary directory"
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT INT TERM

if [ "$EMBEDDED" -eq 1 ]; then
    printf 'Extracting embedded %s ...\n' "$PACKAGE"
    awk '/^__ZEG_PAYLOAD_BEGIN__$/{f=1;next} /^__ZEG_PAYLOAD_END__$/{f=0} f' "$0" >"$TMP_DIR/payload.b64"
    [ -s "$TMP_DIR/payload.b64" ] || die "embedded payload is empty"
    decode_payload "$TMP_DIR/payload.b64" "$TMP_DIR/$PACKAGE" || die "could not decode the embedded payload"
    if [ -n "$EMBEDDED_SHA256" ]; then
        if command -v shasum >/dev/null 2>&1; then
            SHA_CMD="shasum -a 256"
        elif command -v sha256sum >/dev/null 2>&1; then
            SHA_CMD="sha256sum"
        else
            SHA_CMD=
        fi
        if [ -n "$SHA_CMD" ]; then
            actual=$(cd "$TMP_DIR" && $SHA_CMD "$PACKAGE" | awk '{print $1}')
            [ "$actual" = "$EMBEDDED_SHA256" ] || die "embedded payload checksum mismatch"
            printf 'Checksum OK\n'
        fi
    fi
    tar -xzf "$TMP_DIR/$PACKAGE" -C "$TMP_DIR" || die "could not extract embedded $PACKAGE"
    # Top-level directory inside the archive; the glibc package appends
    # `-gnu`, so derive it from the package name instead of rebuilding it.
    PKG_ROOT="$TMP_DIR/${PACKAGE%.tar.gz}"
    SRC_BIN="$PKG_ROOT/bin/zeg"
elif [ -n "$LOCAL_BIN" ]; then
    PKG_ROOT=$(CDPATH= cd -- "$(dirname -- "$LOCAL_BIN")/.." && pwd)
    SRC_BIN=$LOCAL_BIN
else
    printf 'Downloading %s ...\n' "$PACKAGE"
    fetch_to "$ARCHIVE_URL" "$TMP_DIR/$PACKAGE" || die "download failed: $ARCHIVE_URL"

    if [ "${ZEG_SKIP_CHECKSUM:-0}" != 1 ]; then
        if fetch_to "$SUMS_URL" "$TMP_DIR/SHA256SUMS" 2>/dev/null; then
            if command -v shasum >/dev/null 2>&1; then
                SHA_CMD="shasum -a 256"
            elif command -v sha256sum >/dev/null 2>&1; then
                SHA_CMD="sha256sum"
            else
                SHA_CMD=
            fi
            if [ -n "$SHA_CMD" ]; then
                expected=$(awk -v f="$PACKAGE" '$2 == f { print $1; exit }' "$TMP_DIR/SHA256SUMS")
                if [ -n "$expected" ]; then
                    # shellcheck disable=SC2086
                    actual=$(cd "$TMP_DIR" && $SHA_CMD "$PACKAGE" | awk '{print $1}')
                    [ "$expected" = "$actual" ] || die "SHA256 mismatch for $PACKAGE"
                    printf 'Checksum OK\n'
                else
                    printf 'warning: %s not listed in SHA256SUMS; skipping checksum\n' "$PACKAGE" >&2
                fi
            fi
        else
            printf 'warning: SHA256SUMS not available; skipping checksum\n' >&2
        fi
    fi

    tar -xzf "$TMP_DIR/$PACKAGE" -C "$TMP_DIR" || die "could not extract $PACKAGE"
    # Top-level directory inside the archive; the glibc package appends
    # `-gnu`, so derive it from the package name instead of rebuilding it.
    PKG_ROOT="$TMP_DIR/${PACKAGE%.tar.gz}"
    SRC_BIN="$PKG_ROOT/bin/zeg"
fi

[ -f "$SRC_BIN" ] || die "package is missing bin/zeg"

# ── Install ─────────────────────────────────────────────────────────────────
SUDO=
if [ ! -d "$DEST_DIR" ]; then
    if [ -w "$(dirname "$DEST_DIR")" ] || [ "$DEST_DIR" = /usr/local/bin ]; then
        if [ -w "$(dirname "$DEST_DIR")" ]; then
            mkdir -p "$DEST_DIR"
        else
            [ "$(id -u)" -eq 0 ] || SUDO=sudo
            $SUDO mkdir -p "$DEST_DIR"
        fi
    else
        mkdir -p "$DEST_DIR" 2>/dev/null || {
            [ "$(id -u)" -eq 0 ] || SUDO=sudo
            $SUDO mkdir -p "$DEST_DIR"
        }
    fi
fi

if [ ! -w "$DEST_DIR" ] && [ "$(id -u)" -ne 0 ]; then
    if [ "$MODE" = system ] || [ "$DEST_DIR" = /usr/local/bin ]; then
        command -v sudo >/dev/null 2>&1 || die "$DEST_DIR is not writable and sudo is unavailable"
        SUDO=sudo
    else
        die "$DEST_DIR is not writable"
    fi
fi

install_tree() {
    src=$1
    dest=$2
    [ -d "$src" ] || die "missing package directory: $src"
    parent=$(dirname "$dest")
    # Create the parent first: a missing ~/.local/share must become a user
    # directory, not a root-owned one created via sudo.
    if mkdir -p "$parent" 2>/dev/null && { [ -w "$parent" ] || [ "$(id -u)" -eq 0 ]; }; then
        mkdir -p "$dest"
        cp -R -p "$src/." "$dest/"
    else
        command -v sudo >/dev/null 2>&1 || die "$parent is not writable and sudo is unavailable"
        sudo mkdir -p "$dest"
        sudo cp -R -p "$src/." "$dest/"
    fi
}

install_binary() {
    if command -v install >/dev/null 2>&1; then
        $SUDO install -m 755 "$SRC_BIN" "$DEST_DIR/zeg"
    else
        $SUDO cp "$SRC_BIN" "$DEST_DIR/zeg"
        $SUDO chmod 755 "$DEST_DIR/zeg"
    fi
}

install_binary || die "could not install to $DEST_DIR"

# ── Default config ──────────────────────────────────────────────────────────
# `zeg` writes ~/.config/zeg/config.kdl the first time a session starts, which
# is easy to miss: nothing tells the user where the file is, and a fresh
# install has no ~/.config/zeg at all. Bootstrap it here with a silent `zeg
# setup` so it can be found and edited right away. `zeg setup` never
# overwrites an existing file (it opens with O_CREAT|O_EXCL), so re-running the
# installer or upgrading leaves a customized config alone.
#
# The config always belongs to the invoking user: a `sudo` install must not
# create /root/.config/zeg/config.kdl, which the user would never see.
create_default_config() {
    [ "$DRY_RUN" -eq 1 ] && return 0
    [ -x "$DEST_DIR/zeg" ] || return 0

    if [ "$(id -u)" -eq 0 ]; then
        # Root install: create the file as the user who ran sudo.
        [ -n "${SUDO_USER:-}" ] || return 0
        [ "$SUDO_USER" != root ] || return 0
        command -v sudo >/dev/null 2>&1 || return 0
        cfg=$(sudo -u "$SUDO_USER" -H sh -c \
            'printf %s "${XDG_CONFIG_HOME:-$HOME/.config}/zeg/config.kdl"' 2>/dev/null) || return 0
        sudo -u "$SUDO_USER" -H "$DEST_DIR/zeg" setup >/dev/null 2>&1 || true
    else
        cfg=${XDG_CONFIG_HOME:-${HOME:-/tmp}/.config}/zeg/config.kdl
        "$DEST_DIR/zeg" setup >/dev/null 2>&1 || true
    fi

    if [ -n "${cfg:-}" ] && [ -f "$cfg" ]; then
        printf '  config: %s\n' "$cfg"
    fi
    return 0
}

if [ "$WITH_DOCS" -eq 1 ]; then
    install_tree "$PKG_ROOT/share/doc/zeg" "$DOC_DEST"
fi
if [ "$WITH_SHARE" -eq 1 ]; then
    install_tree "$PKG_ROOT/share/zeg" "$SHARE_DEST"
fi

# Suggested flags for the `eval` hint: the destination flags, so pasting the line
# installs nothing new (it is already installed) but recomputes the same PATH.
if [ -n "$BIN_DIR_ARG" ]; then
    DEST_DIR_ARG_HINT="--bin-dir $BIN_DIR_ARG"
elif [ -n "$PREFIX_ARG" ]; then
    DEST_DIR_ARG_HINT="--prefix $PREFIX_ARG"
else
    DEST_DIR_ARG_HINT=""
fi

INSTALLED_VERSION=$("$DEST_DIR/zeg" --version 2>/dev/null || true)
printf 'Installed %s\n' "${INSTALLED_VERSION:-zeg $VERSION}"
printf '  binary: %s/zeg\n' "$DEST_DIR"
[ "$WITH_DOCS" -eq 1 ] && printf '  docs:   %s\n' "$DOC_DEST"
[ "$WITH_SHARE" -eq 1 ] && printf '  share:  %s\n' "$SHARE_DEST"
create_default_config


# Quiet by design: the install summary is four lines, whether or not the
# directory was already in PATH and whether or not a startup file was touched.
# Explaining that here would only be noise — `--dry-run`/`--print-path` and
# `--no-modify-path` cover the cases where the details matter. A *failure* to
# write the startup file still goes to stderr, because silence there would hide
# a broken install (command not found after the next login).
if ! path_has_dir "$DEST_DIR" && [ "$MODIFY_PATH" -eq 1 ] && [ "$DRY_RUN" -eq 0 ]; then
    for rc in $(shell_rc_file); do
        # `|| rc_status=$?` keeps `set -e` from treating "already present" (1)
        # or "cannot write" (2) as a fatal error.
        rc_status=0
        add_to_rc "$rc" "$DEST_DIR" || rc_status=$?
        if [ "$rc_status" -eq 2 ]; then
            printf 'zeg install: could not update %s (permissions?); add %s to PATH yourself\n' \
                "$rc" "$DEST_DIR" >&2
        fi
    done
fi

printf '  path:   %s\n' "$DEST_DIR"

# `--print-path`: stdout carries exactly one line the caller can eval.
if [ "$PRINT_PATH" -eq 1 ]; then
    printf 'export PATH="%s:$PATH"\n' "$DEST_DIR" >&3
fi
exit 0
