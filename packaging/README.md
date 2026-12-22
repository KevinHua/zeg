# zeg deployment packaging

This directory contains distribution-friendly service and tunnel examples.
They are installed by `zig build` under `zig-out/share/zeg/` (and under
`dist/<target>/share/zeg/` for cross builds made by `make dist`).

Nothing here contains a real token or certificate. Copy the `.example`
files, replace placeholders, and keep secrets outside the repository.

## One-line install (curl/wget)

The installer detects macOS/Linux and the architecture, downloads the matching
release archive, verifies `SHA256SUMS`, and installs `zeg`. By default it asks
the release directory for `latest.txt` and installs the newest version; pin a
specific version with `--version X.Y.Z` (or `ZEG_VERSION=X.Y.Z`). On non-root macOS
it installs to `~/.local/bin` and never writes into Homebrew/system prefixes;
on Linux it uses a writable `/usr/local/bin` (or `~/.local/bin`). `--system`
installs to `/usr/local/bin` with sudo, and `--user` / `--prefix` / `--bin-dir`
override the choice.

Once releases are published (set `DEFAULT_REPO` in `install.sh`, or pass
`ZEG_REPO=OWNER/REPO`):

```sh
curl -fsSL https://raw.githubusercontent.com/OWNER/REPO/main/packaging/install.sh \
  | ZEG_REPO=OWNER/REPO sh

wget -qO- https://raw.githubusercontent.com/OWNER/REPO/main/packaging/install.sh \
  | ZEG_REPO=OWNER/REPO sh
```

Useful variants:

```sh
# force a user-local install and pin a version
curl -fsSL https://raw.githubusercontent.com/OWNER/REPO/main/packaging/install.sh \
  | ZEG_REPO=OWNER/REPO sh -s -- --user --version 0.1.1

# install from a local dist/ directory (source checkout)
ZEG_BASE_URL=$PWD/dist sh packaging/install.sh --bin-dir /tmp/zeg/bin

# install the binary you just built, without touching dist/ or the network
sh packaging/install.sh --local-dir zig-out --user

# inspect detection without downloading
ZEG_BASE_URL=$PWD/dist sh packaging/install.sh --dry-run
```

`--local-dir DIR` (or `ZEG_LOCAL_DIR`) installs `DIR/bin/zeg` from an already
built tree — the layout produced by `zig build` (`zig-out/`). It takes
precedence over the automatic `dist/` discovery next to the script, so a stale
release archive can never be picked up by accident; an explicit `--base-url`
still wins over it. `make install` is exactly this path.

After installing, the installer checks whether the destination is in `PATH`.
If it is not, it appends a guarded `PATH` line to the startup file the current
shell actually reads (`~/.bashrc` / `~/.bash_profile`, `~/.zshrc`,
`~/.config/fish/config.fish`, or `~/.profile`), so new terminals just work.
The append is idempotent (a marker line plus a `case` guard) and **silent**:
the install summary stays four lines whether or not a file was touched. Use
`--no-modify-path` (`ZEG_NO_MODIFY_PATH=1`) to leave the files alone; a failure
to write one is reported on stderr, because silence would hide an install that
only breaks at the next login.

A script cannot change the environment of the shell that ran it, so for the
*current* shell use `--print-path`: everything human-readable goes to stderr and
stdout carries only the export, which makes it eval-able:

```sh
eval "$(curl -fsSL https://zeg.joey.net.cn/releases/install.sh | sh -s -- --print-path)"
```

The installer picks the package for the host automatically: the static musl
build is the unsuffixed default (it runs on Alpine and on glibc hosts alike),
and a glibc host downloads the explicitly suffixed `-gnu` package.
`--libc`/`ZEG_LIBC` overrides the choice.
Termux/Android is not supported by the prebuilt packages (build from source
there). To use another download location, set `ZEG_BASE_URL`/`--base-url` to
the directory containing the archives.

Inside WSL the installer detects the distro (`$WSL_DISTRO_NAME` or a
`-microsoft` kernel release) and prints a short hint before installing: use the
Linux build from a WSL shell and keep zeg's data (`~/.config/zeg`,
`~/.local/share/zeg`, session sockets) on the WSL filesystem — Unix sockets and
inotify do not work on `/mnt/c`. The hint never changes what or where anything
is installed; `--dry-run` also reports `WSL: yes (<distro>)`. After installing,
`zeg setup --check` prints the Windows Terminal version, true-color support,
clipboard helpers and per-directory DrvFs warnings.

The installer also bootstraps the user configuration: it runs a silent
`zeg setup` for the invoking user (for a `sudo` install: the user who ran
`sudo`, never `/root`), so `~/.config/zeg/config.kdl` exists — and is printed as
`config:` in the install summary — right after the first install. An existing
config is never overwritten, so upgrades and re-installs keep user changes.

## Publishing the release feed

`make deploy` runs `make installers` — archives, the universal
`dist/zeg-install.sh` and the per-platform self-extractors — and publishes the
resulting `dist/site/` tree to the directory `https://zeg.joey.net.cn/` serves
(`/install.sh` plus archives and `-install.sh` self-extractors under
`/releases/`):

```sh
make deploy                          # this machine -> /data/zeg
make deploy DEPLOY_HOST=user@node    # remote node (ssh + rsync)
make deploy DEPLOY_ROOT=/srv/zeg     # a different mount
```

It rsyncs `dist/site/releases/` with `--delete` (so old archives disappear from
the feed); the one-liner installer is published *inside* that directory as
`releases/install.sh` and served by the portal as `/install.sh` (nginx alias),
so a release is a single rsync and the mount only needs one subdirectory. It
then prints the two `curl` commands that verify the deployment.

## Universal small installer

`make installer` (or `sh packaging/make-installer.sh`) creates
`dist/zeg-install.sh` (~16 KB). It detects the host OS/architecture and
downloads the matching `zeg-<version>-<os>-<arch>.tar.gz`, so one file covers
macOS/Linux on aarch64/x86_64. It accepts the same options as `install.sh`.

```sh
# with ZEG_REPO set (or bake it in with ZEG_DEFAULT_REPO=OWNER/REPO)
ZEG_REPO=OWNER/REPO sh dist/zeg-install.sh

# or point it at another release directory
ZEG_BASE_URL=https://downloads.example.com/zeg sh dist/zeg-install.sh --user
```

From the Makefile: `make installer` builds it, `make installer
REPO=OWNER/REPO` bakes the default repository in, and `make install-dist`
rebuilds every archive first (`make packages`) and installs from `dist/` with
checksums verified. The publishing hints (missing default repo, archives older
than the sources) only appear when the installer is meant to be published: set
`ZEG_PUBLISH_HINTS=0` to silence them, as `make install-dist` does.

## Self-extracting installers

`make installers` (or `sh packaging/make-self-extract.sh` after `make packages`)
creates per-platform scripts that contain the release tarball:

```text
dist/zeg-<version>-macos-aarch64-install.sh
dist/zeg-<version>-macos-x86_64-install.sh
dist/zeg-<version>-linux-aarch64-install.sh        # static musl (default)
dist/zeg-<version>-linux-x86_64-install.sh         # static musl (default)
dist/zeg-<version>-linux-aarch64-gnu-install.sh    # dynamically linked glibc
dist/zeg-<version>-linux-x86_64-gnu-install.sh     # dynamically linked glibc
dist/self-extract-SHA256SUMS
```

The Linux installers embed one specific archive, and the unsuffixed (static
musl) one is accepted on a glibc host too — it runs there without the host
libc. An installer carrying a `-gnu` archive still refuses to run on a musl
host, and an explicit `--libc` is never overridden.

They need no network access and accept the same options as `install.sh`,
including `--with-docs` and `--with-share`:

```sh
sh dist/zeg-<version>-macos-aarch64-install.sh --user
sh dist/zeg-<version>-linux-x86_64-install.sh --system
sh dist/zeg-<version>-linux-x86_64-install.sh --bin-dir /tmp/zeg/bin

# also install docs and web/deployment templates
sh dist/zeg-<version>-linux-x86_64-install.sh --system --with-docs --with-share
```

`--with-docs` installs to `/usr/local/share/doc/zeg` (system/prefix) or
`${XDG_DATA_HOME:-~/.local/share}/doc/zeg` (user); `--with-share` installs the
web page + deployment templates to `/usr/local/share/zeg` or
`${XDG_DATA_HOME:-~/.local/share}/zeg`.

The embedded tarball is checked against the SHA-256 header before extraction;
running an installer for the wrong OS/architecture is rejected.

## Release packages

`make packages` cross-compiles release binaries and creates, under `dist/`:

```text
zeg-<version>-macos-aarch64.tar.gz
zeg-<version>-macos-x86_64.tar.gz
zeg-<version>-linux-aarch64.tar.gz          # static musl (default)
zeg-<version>-linux-x86_64.tar.gz           # static musl (default)
zeg-<version>-linux-aarch64-gnu.tar.gz      # dynamically linked glibc
zeg-<version>-linux-x86_64-gnu.tar.gz       # dynamically linked glibc
SHA256SUMS
```

Each archive contains `bin/zeg` (the default plugins are embedded in the
binary), `share/zeg/` (web page + deployment templates) and `share/doc/zeg/`
(user documentation).
The Linux packages come in two flavours: the unsuffixed default is statically
linked musl, and `-gnu` is the dynamically linked glibc build (built for
`GLIBC_2.28`). The unsuffixed build also runs on glibc distributions because it
does not depend on the host libc at all, which is why it is the default; the
`-gnu` one is for hosts that want the distribution libc (NSS/LDAP/split DNS
modules behave exactly like the rest of the system). The macOS packages are
unsigned Mach-O binaries (arm64 and x86_64).

## Layout

```text
share/zeg/
├── frp/
│   ├── frpc.toml.example      # client running next to zeg web
│   └── frps.toml.example      # public relay
├── nginx/
│   ├── zeg-web.conf.example   # TLS reverse proxy in front of frps
│   └── certbot-deploy-hook.sh
├── launchd/                   # macOS only
│   ├── io.zeg.web.plist.in
│   ├── io.zeg.frpc.plist.in
│   ├── launch-frpc.sh.in
│   └── install-launchd.sh
└── systemd/                   # Linux only
    ├── io.zeg.web.service.in
    ├── io.zeg.frpc.service.in
    └── install-systemd.sh
```

The `.in` files contain `@PLACEHOLDER@` values. The install scripts render
them for the current user. Always pass `--no-daemonize` under
launchd or systemd: the supervisor must own the foreground process.

## Typical topology

```text
browser
  │ HTTPS / WSS
  ▼
nginx (TLS, :443)
  │ HTTP/WS to frps remote port
  ▼
frps (:7000, public)
  │ frp tunnel
  ▼
frpc (private host)
  │ frps :2010 → zeg gateway 127.0.0.1:2010
  ▼
zeg web --serve --port 2010
```

`zeg web --serve` is a single gateway for all sessions. Session names are
carried in the URL; do not expose the gateway directly without TLS and a
token. The hosted portal signs its requests with an `X-Zeg-Auth` header;
whether a gateway insists on it is controlled by `--require-signed-auth` /
`--no-require-signed-auth` (and `web_auth_require_signed` in `config.kdl`).
How the header is produced and checked, and where the key material lives, is
maintainer documentation and is deliberately not shipped.

## macOS: LaunchAgent

1. Install `zeg` and `frpc` somewhere stable, for example
   `/usr/local/bin/zeg` and `/opt/homebrew/bin/frpc`.
2. Create the frp client config outside the repository (release package path
   shown; from a source checkout use `packaging/frp/frpc.toml.example`):

   ```sh
   sudo install -m 600 share/zeg/frp/frpc.toml.example /etc/frpc.toml
   sudoedit /etc/frpc.toml        # serverAddr, auth.token, ports
   ```

   Or let `zeg web --install` do it: it installs `frpc` (`brew install frpc` on
   macOS, the GitHub release archive otherwise), writes
   `~/.config/zeg/frpc.toml` (0600) with the `zeg-web` proxy, and enables
   `web_bind_ip`/`web_bind_port` in `config.kdl`:

   ```sh
   ZEG_FRP_TOKEN=... zeg web --install --frp-server frp.example.com
   sudo install -m 600 ~/.config/zeg/frpc.toml /etc/frpc.toml   # for the agent
   ```

   It never overwrites an existing `frpc.toml` that already has a `zeg-web`
   proxy (use `--frp-force`) and only fills in config values you have not set
   yourself. Run `zeg web --install --dry-run` to preview the changes, or
   `zeg help web` for every option.

3. Render and load both agents:

   ```sh
   ZEG_BIN=/usr/local/bin/zeg \
   FRPC_BIN=/opt/homebrew/bin/frpc \
   FRPC_CONFIG=/etc/frpc.toml \
   ZEG_PORT=2010 \
   share/zeg/launchd/install-launchd.sh
   ```

   From a source checkout use `zig-out/bin/zeg` and
   `packaging/macos/launchd/install-launchd.sh` instead.

The installer writes `~/Library/LaunchAgents/io.zeg.web.plist` and
`~/Library/LaunchAgents/io.zeg.frpc.plist`. It stops the older
`com.gamemaxi.zeg-web` / `com.gamemaxi.frpc` agents if they are loaded and
renames their plists to `*.plist.disabled`, so two gateways do not fight
over port 2010 after a reboot either. Logs go to `/tmp/zeg-web.*.log`
and `/tmp/zeg-frpc.*.log` by default (`LOG_DIR` can override this).

Useful commands:

```sh
launchctl print gui/$(id -u)/io.zeg.web
launchctl kickstart -k gui/$(id -u)/io.zeg.web
launchctl bootout gui/$(id -u)/io.zeg.web
```

## Linux: systemd user units

```sh
ZEG_BIN=/usr/local/bin/zeg \
FRPC_BIN=/usr/local/bin/frpc \
FRPC_CONFIG=/etc/frp/frpc.toml \
ZEG_PORT=2010 \
share/zeg/systemd/install-systemd.sh
```

From a source checkout, run `packaging/linux/systemd/install-systemd.sh`
instead (and `packaging/macos/launchd/install-launchd.sh` for launchd).

The units are installed in `~/.config/systemd/user/`:

```sh
systemctl --user status io.zeg.web.service io.zeg.frpc.service
journalctl --user -u io.zeg.web.service -f
```

For a system-wide package, adapt the rendered units and install them under
`/etc/systemd/system/` instead.

## nginx / TLS

`nginx/zeg-web.conf.example` is an OpenResty/nginx virtual host template.
Replace `zeg.example.com` and the upstream address, then obtain a
certificate with certbot (or your ACME client). The example keeps the
gateway access log off because URLs may contain session names, and forwards
WebSocket upgrade headers for `/ws`.

`certbot-deploy-hook.sh` reloads nginx/OpenResty after renewal. Install it
under `/etc/letsencrypt/renewal-hooks/deploy/` and make it executable.

## Security

- Never commit `auth.token`, TLS private keys, or generated plists that
  contain them. The templates use `REPLACE_WITH_FRP_TOKEN`.
- Prefer `auth.method = "token"` plus TLS between frpc and frps, and expose
  only the remote ports you need (`allowPorts`).
- `frpc.toml` should be mode `0600`; `zeg` token files are already created
  as `0600` under `~/.local/share/zeg/remote_tokens/`.
- Restrict the frps remote port at the firewall so only nginx can reach it.
- Use a per-session URL token; read-only sharing is not implemented.
