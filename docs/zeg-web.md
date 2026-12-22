# zeg web — use zeg from a browser

> Last updated: 2026-12-22

`zeg web` opens your zeg sessions in a browser: the same panes, tabs, menus and
keyboard shortcuts you get in the terminal, on a laptop, tablet or phone.

Two ways to use it:

| You have… | Use |
|---|---|
| a hosted account (the usual case, e.g. `zeg.joey.net.cn`) | `zeg web --login`, then `zeg web --up` |
| your own server / LAN | `zeg web --serve`, then `zeg web --up` |

Either way the rule is the same: a session is reachable from a browser only
after you turn its web channel on (`zeg web --up`), and you turn it off again
with `zeg web --down`.

Related pages: [`keyboard-shortcuts.md`](keyboard-shortcuts.md) for the keys
inside the terminal, [`links.md`](links.md) for opening links from a pane,
[`update.md`](update.md) for upgrading `zeg`.

---

## 1. Quick start — hosted account

```bash
# 1) Connect this machine once. Paste the token the portal shows under
#    avatar -> My terminal (or pass --token / $ZEG_TOKEN).
zeg web --login

# 2) Check where to open it, and which sessions are reachable
zeg web --status

# 3) Let the browser reach the session you are working in
zeg web --up
#    zeg web: web access on for 'dev'
#      page: https://zeg.joey.net.cn/user/<uid>/?session=dev#token=...
#      ws:   wss://zeg.joey.net.cn/user/<uid>/ws/dev?token=...

# 4) Open that page link in a browser
```

`--login` runs in the background: it keeps the tunnel and the local web gateway
alive and reports this machine to the portal. Later `--login` runs reuse the
saved login and need no token. `zeg web --logout` goes offline again (the saved
login is kept, so the next `--login` is a one-liner).

Inside a zeg pane, `--session` is implied. To change which session is exposed:

```bash
zeg web --session work --up      # enable a session
zeg web --session work --down    # disable it again
zeg web --status                 # page links for every enabled session
zeg -s work web --status         # ask about one session only
```

If the named session is not running, `--up` starts it detached, so the browser
is its first client and the printed link works immediately.

## 2. Quick start — your own server

Run the gateway yourself and open its page on the loopback address:

```bash
# 1) Start the gateway (background by default; --no-daemonize stays here)
zeg web --serve

# 2) Enable the session you want to open in the browser
zeg web --up
#    zeg web: web access on for 'dev'
#      page: http://127.0.0.1:2010/?session=dev#token=...

# 3) Open the page link in a browser

# 4) Stop the gateway when you are done
zeg web --logout
```

To reach it from another machine, put HTTPS/WSS in front of it (nginx, Caddy,
or an frp tunnel) and tell the gateway the address users open:

```bash
zeg web --serve --public-url https://zeg.example.com
# or, behind a path prefix:
zeg web --serve --public-url https://example.com/user/alice
```

`--serve` also works with an frp relay instead of the hosted portal; see
`zeg web --install` in section 3.9.

---

## 3. Command reference

| Command | What it does |
|---|---|
| `zeg web --login [<NAME>]` | Connect this machine to the portal and keep the tunnel + gateway running (background) |
| `zeg web --logout [--forget]` | Go offline: stop the tunnel and the gateway |
| `zeg web --status` | Read-only report: gateway address, and per session `web: on` (with links) or `web: off` |
| `zeg web --up` / `--down` | Turn one session's browser access on / off |
| `zeg web --serve` | Run the web gateway yourself |
| `zeg web --create-token` / `--create-read-only-token` | Make a login token for scripts or self-hosted use |
| `zeg web --list-tokens`, `--revoke-token <NAME>`, `--revoke-all-tokens` | Manage those tokens |
| `zeg web --install` | Self-hosted setup: install `frpc` and write its tunnel config |

Only one command per invocation; the flag combinations below are the complete
set (unlisted combinations are rejected with a hint).

### 3.1 Common options

| Option | Applies to | Meaning |
|---|---|---|
| `--session <NAME>`, `-s <NAME>` | `--status`, `--up`, `--down` | Which session; defaults to `$ZEG_SESSION_NAME` inside a pane, else the only running session |
| `--ip <ADDR>` | `--serve`, `--status` | Listen (or probe) address; default `127.0.0.1` |
| `--port <PORT>` | `--serve`, `--status` | Listen (or probe) port; default `2010` |
| `--public-url <URL>`, `--host <URL>` | `--serve`, `--status`, `--up`, `--create-token`, `--create-read-only-token` | The address users actually open (`host[:port]` or `http(s)://host[:port][/prefix]`) |
| `--no-daemonize`, `--foreground` | `--serve`, `--login` | Stay in the terminal instead of going to the background |

`--status` never starts anything and never creates tokens; it only reports.

### 3.2 `--login`

```bash
zeg web --login                          # asks for the portal token once
zeg web --login --token <TOKEN>          # or use $ZEG_TOKEN
zeg web --login alice                    # optional user name cross-check
zeg web --login --dry-run --token <TOKEN>  # check the token, change nothing
```

| Option | Meaning |
|---|---|
| `--token <TOKEN>` | Portal token (also `$ZEG_TOKEN`); without it, the saved login or a prompt is used |
| `<NAME>`, `--user <NAME>` | Optional user name (also `$ZEG_USER`); the portal derives it from the token |
| `--portal <URL>` | Portal base URL (also `$ZEG_PORTAL`, default `https://zeg.joey.net.cn`) |
| `--dry-run` | Contact the portal, print the result, write nothing |
| `--frp-force` | Rebuild the tunnel config even when it already exists |
| `--frp-bin <PATH>`, `--frp-version <V>`, `--frp-from <DIR\|URL>`, `--frp-no-brew` | Use a specific `frpc` instead of downloading/installing one |
| `--frp-config <PATH>` | Where the tunnel config lives (default next to `config.kdl`) |
| `--key-file <PATH>` | Key used to encrypt the tunnel config and saved login |
| `--credential <PATH>` | Where the saved login is stored |
| `--interval <SEC>`, `--once` | How often to report to the portal / do one pass and exit |
| `--no-gateway`, `--no-frpc` | Do not manage the local gateway / the tunnel (run them yourself) |

A successful login writes the tunnel config, the saved login token, the portal
auth key, and the gateway defaults (`web_bind_ip`, `web_bind_port`,
`web_public_url`, `web_max_connections`) into `config.kdl`. It ends with the
address to open in a browser.

### 3.3 `--logout`

```bash
zeg web --logout             # stop the tunnel and the gateway, keep the login
zeg web --logout --forget    # also delete the saved login (revoked token)
zeg web --logout --dry-run   # print what would be stopped, change nothing
```

Tabs that are already open stop working; sessions themselves keep running.
It stops every local supervisor/gateway/frpc process for this account (also
stale ones whose PID file was lost or overwritten) and clears the gateway state,
so a later `--up` cannot make the public URL work again until `--login`.
`--dry-run` lists the processes it would stop.

### 3.4 `--status`

```bash
zeg web --status                 # everything
zeg web --status -s dev          # one session
zeg web --status --public-url https://zeg.example.com
zeg web --status --ip 127.0.0.1 --port 2010
```

Output has one block per live session:

```text
zeg web: gateway http://127.0.0.1:2010/
  dev
    web: on
      page: http://127.0.0.1:2010/?session=dev#token=...
      ws:   ws://127.0.0.1:2010/ws/dev?token=...
  scratch
    web: off  (enable: zeg web --session scratch --up)
```

- Attached and detached sessions are listed; exited sessions are not (asking
  for one says so).
- When no gateway is reachable it still prints the address it would use, marked
  `(not reachable)`, plus the `zeg web --serve` command that starts it.
- Page links use `--public-url` if given, else the address the running gateway
  advertises, else the configured public URL, else `http://<bind>:<port>`.
  An address derived from the saved login credential is only advertised while
  the tunnel is connected; after `--logout`, status shows the loopback gateway
  as `(not reachable)`.

### 3.5 `--up` / `--down`

```bash
zeg web --up                     # current pane's session (or the only one)
zeg web --session work --up      # a specific one
zeg web --down                   # disable it again
```

`--up` enables browser access, prints the page and `ws` links, and starts a
missing named session detached. `--down` removes the access and says that
already-open tabs keep working until they reload. Both take effect immediately,
without restarting the gateway or the tunnel.

Which address `--up` prints: an explicit `--public-url` on that command first;
otherwise the portal address while the tunnel is actually connected; otherwise
the loopback address. After `zeg web --logout` the loopback link is printed
until `--login` reconnects.

### 3.6 `--serve`

```bash
zeg web --serve                                   # 127.0.0.1:2010, background
zeg web --serve --port 8080                       # another port
zeg web --serve --ip 0.0.0.0                      # expose on the network
zeg web --serve --no-daemonize                    # run in the foreground
zeg web --serve --public-url https://zeg.example.com
zeg web --serve --public-url https://example.com/user/alice --base-path /user/alice
```

| Option | Meaning |
|---|---|
| `--ip <ADDR>` | Bind address; `0.0.0.0` exposes it to the network (put TLS in front) |
| `--port <PORT>` | Bind port, 1-65535 |
| `--public-url <URL>` / `--host <URL>` | Address printed in links and served under; a path prefix makes the gateway answer under that prefix too |
| `--base-path <PATH>` | Override the prefix taken from `--public-url` |
| `--no-daemonize` / `--foreground` | Keep the process in the terminal |
| `--max-connections <N>` | Advisory cap on browser terminals per user (0 = unlimited) |
| `--auth-key-file <PATH>` | Portal-issued auth key file (written by `--login`) |
| `--require-signed-auth` / `--no-require-signed-auth` | Require requests to be signed by the portal, or turn that requirement off |
| `--trusted-proxy-cidr <CIDR[,CIDR]>` | Peers allowed to use the portal shortcuts |

`--cert` / `--key` are not supported: terminate TLS in a reverse proxy (sample:
`share/zeg/nginx/zeg-web.conf.example`).

### 3.7 Login tokens (scripts, self-hosted use)

These are an alternative to per-session links and are handy for scripts or for
watching a session without typing into it. They are local files only: they never
start or contact a server.

```bash
zeg web --create-token --token-name ci             # read-write token
zeg web --create-read-only-token --token-name viewer
zeg web --list-tokens
zeg web --revoke-token ci
zeg web --revoke-all-tokens
```

- A new token is printed once; store it somewhere safe.
- The token works for every session whose web channel is on; it cannot reach a
  session after `--down`.
- Read-only tokens can watch the session (and still resize the shared
  terminal) but cannot type or click.
- `--token-name <NAME>` defaults to the first free `token_<N>` and cannot
  contain `/`, `\`, NUL or control characters.
- `--public-url <URL>` on a create command makes the printed page/ws examples
  use that base.

### 3.8 Files you will see

| Path | Contents |
|---|---|
| `~/.local/share/zeg/remote_tokens/<session>.json` | That session's browser link token (created by `--up`, removed by `--down`) |
| `~/.config/zeg/tokens/<name>.token` | Login tokens from section 3.7 |
| `~/.local/share/zeg/frp/` | Saved login, tunnel config and portal key from `--login` |
| `~/.cache/zeg/gateway.state` | Address of the gateway that is currently running |

Treat tokens like passwords. Page links keep the token in the URL fragment, so
it is not sent in server access logs, but public access must be HTTPS/WSS: over
plain HTTP the token and your terminal content travel in clear text.

### 3.9 `--install` (self-hosted frp relay)

Use this instead of `--login` when the relay is your own `frps`:

```bash
zeg web --install --frp-server frp.example.com --frp-token <TOKEN>
zeg web --install --frp-server frp.example.com --frp-token <TOKEN> \
  --frp-mode http --frp-domain zeg.example.com --frp-path /user/alice/ \
  --frp-user alice --frp-user-token <TOKEN>
zeg web --install --dry-run --frp-server frp.example.com --frp-token <TOKEN>
```

| Option | Meaning |
|---|---|
| `--frp-server <HOST>` | Relay address (also `$ZEG_FRP_SERVER`) |
| `--frp-token <TOKEN>` | Relay auth token (also `$ZEG_FRP_TOKEN`) |
| `--frp-port <PORT>` | Relay port |
| `--frp-remote-port <PORT>` | Fixed public port (TCP mode) |
| `--frp-mode tcp\|http` | Relay mode; `http` needs `--frp-domain`, `--frp-path`, `--frp-user`, `--frp-user-token` |
| `--frp-version <V>`, `--frp-from <DIR\|URL>`, `--frp-bin <PATH>`, `--frp-no-brew` | Where `frpc` comes from |
| `--frp-config <PATH>` | Where the tunnel config is written |
| `--frp-force` / `--force` | Rewrite an existing tunnel config |
| `--dry-run` | Print the plan and change nothing |

It installs `frpc`, writes the tunnel config, and enables the gateway defaults
in `config.kdl`; then start the gateway (`zeg web --serve`) and the tunnel
(`frpc -c <config>` or the packaged service template).

---

## 4. Settings in `config.kdl`

Only these keys matter for `zeg web`; command-line flags win over them, and
`--clean` ignores the file entirely.

```kdl
web_bind_ip "127.0.0.1"                  // alias: web_gateway_ip
web_bind_port 2010                       // alias: web_gateway_port
web_public_url "https://zeg.example.com" // aliases: web_gateway_public_url, web_host
web_max_connections 3                    // 0/unset = unlimited
web_auth_key_file "/home/you/.local/share/zeg/frp/gateway-auth.key"
web_auth_require_signed true
web_auth_trusted_proxy_cidrs "127.0.0.1/32,10.42.0.0/16"
```

`--login` fills the first four for you. If a tunnel already exists, keep
`web_bind_ip`/`web_bind_port` in sync with it: changing the gateway port does not
rewrite the tunnel, so regenerate it with `zeg web --login --frp-force` (or
`--install --frp-force`) and pin `--frp-remote-port` if the public address must
stay the same.

---

## 5. In the browser

The page served by the gateway is a full zeg terminal:

- Enter a session name and token in the top bar, or open the link printed by
  `--up` / `--status`, which fills both in.
- The session dropdown lists the sessions whose web channel is on. A global
  login token (section 3.7) works for all of them, so you can switch sessions
  without renewing the link.
- The token field is hidden after a successful connection and comes back on
  disconnect, so reconnecting does not need a retype.
- The tab title is `Zeg terminal - <session>`, handy with several tabs.
- Typing, keyboard shortcuts, menus, mouse clicks, scrolling and double-click
  copy all work like the desktop client; a read-only connection shows
  `connected (read-only)` and accepts no input.
- After connecting, the **Upload** button in the top bar uploads a file to the
  session's file store (files above the per-file limit are rejected before
  sending) and shows the server-local stored path plus its download address on
  success; read-only connections cannot upload. Opening a download address in
  a browser without the portal session shows a "Sign in to download" page and
  redirects to the portal login after three seconds.
- In the `zeg file-tree` pane, `d` downloads the selected regular file through
  the gateway: a browser terminal starts the download and shows its address,
  and a `zeg attach --url` terminal saves it into `<user Downloads>/zeg` and
  briefly shows `Download saved: <absolute path>` (or `Already downloaded` /
  `Download failed`) on the status bar.
- Phones and tablets have no Ctrl/Alt keys: use the sticky `CTRL +`, `ALT +`,
  `SHIFT +`, `TAB` and `ESC` buttons on the right of the status bar. Tap a
  modifier, then type the key. Detaching is done with a double-tapped `Ctrl+q`
  on a real keyboard or from the SESSION menu.
- Page URL tweaks: `?font=<css font list>`,
  `?fontSize=<6..48>`, `?cjkWidth=natural` (no CJK size scaling) and `?debug=1`
  (overlay of screen/viewport sizes — useful on phones without devtools).

### Transferring files over HTTP

The gateway exposes a small file store per session under the same base path as
the page (for example `/user/<uid>/files/<session>/`). Send the session token
in `Authorization: Bearer <token>` or `X-Zeg-Token: <token>`; login tokens work
too. Behind the portal, use `X-Zeg-Token`: the portal's ForwardAuth treats
`Authorization` as its own login bearer, so a zeg session token there gets
rejected with 401. Read-only tokens may list and download, but uploads/deletes
get 403.

| Request | What it does |
|---|---|
| `GET <base>files/<session>/` | JSON list: `name`, `size`, `mtime`, `etag` |
| `PUT <base>files/<session>/<name>` | Upload a file (raw body; `Content-Length` or `Transfer-Encoding: chunked`; `Expect: 100-continue` supported) |
| `GET` / `HEAD <base>files/<session>/<name>` | Download (`Range`, `If-Range`, `ETag`/`If-None-Match`, `Last-Modified`/`If-Modified-Since`, `Accept-Encoding: gzip` for text) |
| `DELETE <base>files/<session>/<name>` | Delete the file |
| `GET` / `HEAD <base>files/<session>/?path=<abs-path>` | Download a server-local regular file selected by the file tree (`d`); writable credentials only |

The `?path=` form is what the file-tree `d` hotkey uses: a web terminal turns
it into a browser download and shows the address, while `zeg attach --url`
fetches it into `<user Downloads>/zeg` automatically. Read-only tokens get
`403` for arbitrary host paths and remain limited to the incoming store.

```bash
BASE=http://127.0.0.1:2010
TOKEN=... # from `zeg web --status`

# upload / download
curl -T ./report.log -H "Authorization: Bearer $TOKEN" "$BASE/files/dev/report.log"
curl -o report.log -H "Authorization: Bearer $TOKEN" "$BASE/files/dev/report.log"
curl -C - -o report.log -H "Authorization: Bearer $TOKEN" "$BASE/files/dev/report.log"
# list / delete
curl -H "Authorization: Bearer $TOKEN" "$BASE/files/dev/"
curl -X DELETE -H "Authorization: Bearer $TOKEN" "$BASE/files/dev/report.log"
```

Uploads are written atomically (temporary file + rename) and stored under
`<user Downloads>/zeg/<session>/` (Linux: `$XDG_DOWNLOAD_DIR` from
`user-dirs.dirs`, falling back to `~/Downloads`; macOS/Windows: `~/Downloads`).
Defaults: 512 MiB per file, 1 GiB per session, 16
concurrent uploads; exceed them to get `413`/`429`. Uploads with
`?gzip=1` are gzip-compressed bodies that the gateway decompresses before
storing (compressed body up to 64 MiB). Each HTTP request uses
`Connection: close` (no keep-alive). When putting nginx in front, allow large
bodies and disable request buffering (`client_max_body_size` /
`proxy_request_buffering off;`, see `packaging/nginx/zeg-web.conf.example`).

`zeg upload <FILE> [<SHARE-URL>]` uploads from a terminal using the same
endpoint; the remote file name is the local basename. A share URL supplies the
gateway/session/token (also `--url`, `--token`, `--ca-cert`, `--insecure`).
Inside a session pane — including a `zeg attach --url` shell — the URL can be
omitted: `$ZEG_SESSION_NAME` selects the session and the local gateway/session
token are used on that machine.

### Connecting from another `zeg` (share URL)

A `zeg` on another machine can open the same shared session URL directly in
its terminal instead of a browser:

```bash
# page URL printed by --status/--up (token is in the #fragment)
zeg attach 'https://zeg.example.com/user/alice/?session=dev#token=<TOKEN>'

# or directly a WebSocket URL
zeg attach --url 'wss://zeg.example.com/user/alice/ws/dev?token=<TOKEN>'

# shorthand: a URL as the first argument also attaches
zeg 'http://127.0.0.1:2010/?session=dev#token=<TOKEN>'

# read the URL from stdin (keeps it out of shell history)
zeg attach --url -
```

- `--token <TOKEN>` overrides/adds the token if the URL has none.
- `--ca-cert <FILE>` trusts a private CA; `--insecure` skips certificate
  verification (test environments only).
- Remote render output is filtered by default: OSC (window title, hyperlinks,
  OSC 52 clipboard), DCS/APC/PM/SOS and unsafe private modes are stripped.
  `--trust-remote` disables the filter.
- Read-only share tokens still cannot type or click (enforced by the gateway);
  the remote dimension (scrollback/reflow for a smaller local terminal) is not
  locally emulated yet. There is no automatic reconnect: run the command again
  after a disconnect.
- A shared URL uses the session's existing token (from `--up`) or a login token
  (`--create-token` / `--create-read-only-token`), just like the browser page.

---

## 6. Troubleshooting

| Symptom | Fix |
|---|---|
| `zeg web --status` says the gateway is not reachable | Start it: `zeg web --serve`, or `zeg web --login` on a hosted account |
| `--status` lists no sessions | Start or attach a session first (`zeg -s <name>`); exited sessions are not listed |
| A session shows `web: off` | That is the default: `zeg web --session <name> --up` |
| The page says 401 | Wrong/rotated token, or the session's channel is off: run `zeg web --status`, then `--up` for a fresh link |
| A login token gets 401 for one session | That session's channel is off; enable it with `--up` |
| A portal link (`/user/<uid>/?session=<name>`) says 401 | The channel is off, or the page was opened outside the portal (local access needs `?token=`) |
| `--login` says the portal rejected the token | The token was revoked/rotated, or `--user` does not match: get a new token from the portal and `zeg web --login --token <TOKEN>` |
| `--login` fails to reach the portal | Check `--portal` / `$ZEG_PORTAL` and that HTTPS works from this machine |
| `--login` says "the portal disabled this tunnel" | The account's tenant token was revoked/rotated: issue a new one and log in again |
| `--logout` says "already logged out" | Nothing was set up here, or `--credential` points elsewhere |
| `--serve` returns immediately and nothing seems to run | That is the default (it daemonizes); check `zeg web --status`, stop it with `zeg web --logout`, or use `--no-daemonize` |
| `--daemonize` is rejected | It no longer exists: `--serve`/`--login` already daemonize, drop the flag |
| `--up` says the session could not be started | `--up` starts a missing session automatically, so this means that start failed: check `zeg ls` and start it with `zeg -s <name>` |
| The tunnel is online but every request fails after changing `--port`/`--ip` | The tunnel still points at the old address: regenerate it (`zeg web --login --frp-force`, or `--install --frp-force`) |
| The public address changed after changing the gateway port | Pin the public side with `--frp-remote-port` (TCP mode) |
| Portal shows the tunnel offline for a moment, then online | The login supervisor restarted `frpc` or the gateway after a failure; if it repeats, check the tunnel log |
| A daemonized `zeg web --serve` died and stayed down | A standalone `--serve` is not supervised: use systemd/launchd, or run the gateway under `zeg web --login` |
| The page loads but the connection fails | The gateway is down, the reverse proxy backend is unreachable, or the session exited |
| The page opens but input does nothing | Check the tab says `connected`; a read-only token never sends input |
| Clicks in the terminal do nothing | Mouse support is disabled: use the **Enable mouse** button at the top |
| CJK characters break borders or columns | Restart the gateway after upgrading (the page comes from the binary) |
| Disconnects after about a minute | The reverse proxy read timeout is too short (`proxy_read_timeout`) |
