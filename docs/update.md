# zeg update — self-update

> `zeg upgrade` is an alias for `zeg update`; the two are exactly equivalent.
> This document uses `update`.

> Last updated: 2026-12-22

`zeg update` (alias `zeg upgrade`) replaces the running executable with an
archive from the release directory. `make packages` builds every platform and
assembles a publishable tree (`dist/site/`: `install.sh` + `releases/`), and
`make deploy` publishes it to `https://zeg.joey.net.cn/` (hostPath `/data/zeg`
of the portal node by default, `DEPLOY_HOST=user@node` for a remote one) — the
same flat layout the installer reads, so both entry points are described by one
directory:

```sh
curl -fsSL https://zeg.joey.net.cn/install.sh | sh     # one-liner install (latest)
zeg update                                             # same feed, self-update
```

The one-liner installer defaults to `latest` (read from `latest.txt` next to
the archives), so it does not need editing for each release. Pin a version with
`sh -s -- --version 0.1.1` or `ZEG_VERSION=0.1.1`.

## Usage

```bash
zeg update --check                                 # show current/latest; change nothing
zeg update                                         # install only if a newer version exists
zeg update -f                                      # reinstall even the same version (repair/rollback; --force also works)
zeg update 0.2.0                                   # install a specific version
zeg update --from https://mirror.example.com/zeg   # use a different source
```

## Release directory layout

```text
<base>/latest.txt                     latest version, e.g. "0.1.1"
<base>/SHA256SUMS                     "<sha256>  <archive>" one per line
<base>/zeg-<version>-<os>-<arch>.tar.gz  contains bin/zeg (+ share/, README)
```

`<base>` is resolved in this order: `--from` → `ZEG_RELEASE_BASE_URL` → the
default `https://zeg.joey.net.cn/releases`. `--from` also accepts a local
directory (offline install, intranet mirror, or tests).

## Safety and rollback

- After downloading, the archive's SHA-256 is checked against `SHA256SUMS`.
  A mismatch aborts immediately and the running executable is never touched.
- The new binary is first written as `<zeg>.new`, then swapped with renames:
  `<zeg>` → `<zeg>.old`, `<zeg>.new` → `<zeg>`. Any failure attempts to restore
  the old file.
- Roll back with:
  `mv "$(command -v zeg).old" "$(command -v zeg)"`.
- Running sessions keep using the old process; re-attach or start a new client
  to use the new version.

The install directory must be writable. For system directories such as
`/usr/local/bin`, use `sudo zeg update`, or unpack the archive and install it
manually:

```bash
tar -xzf zeg-0.1.1-linux-x86_64.tar.gz
install -m 755 zeg-0.1.1-linux-x86_64/bin/zeg ~/.local/bin/zeg
```

The unsuffixed Linux archive is the static musl build: it runs on glibc and on
musl distributions (Alpine, Void musl, ...) alike, and `zeg update` picks the
archive matching its own build. A glibc host that prefers the distribution libc
can take the explicit `-gnu` archive instead, for example
`zeg-0.1.1-linux-x86_64-gnu.tar.gz`.

## Proxies

Downloads use the standard proxy environment variables (`std.http.Client`
default behavior):

| Variable | Applies to |
|----------|------------|
| `https_proxy` / `HTTPS_PROXY` / `all_proxy` / `ALL_PROXY` | `https://` requests |
| `http_proxy` / `HTTP_PROXY` / `all_proxy` / `ALL_PROXY` | plain `http://` requests |

Credentials may be included in the URL:
`https_proxy=http://user:pass@proxy.corp:3128`.
A `no_proxy` exclusion list is not currently supported (the standard library
does not provide one); for intranet mirrors, point `--from` at a local
directory instead.

Proxies affect only zeg's own HTTP requests (updates and downloads), not
programs running inside sessions.
