# Link detection and opening

> Last updated: 2026-12-22

zeg detects HTTP/HTTPS URLs, `mailto:` links, and bare email addresses in
terminal output. Hovering highlights them; left-clicking opens them according
to the current client type. This document covers client differences, SSH
handling, and configuring `ZEG_OPEN_URL_COMMAND`.

Related code:

- `zeg/src/server/panes/link_detector.zig` — URL/email scanning across physical rows and soft-wrapped logical lines
- `zeg/src/server/screen.zig` — highlight rendering, hit testing, click routing
- `zeg/src/server/background_jobs.zig` — platform opener / custom command
- `zeg-web-gateway/src/assets/index.html` — Web client `open_url` handling
- `zeg/src/default-plugins/link/main.zig` — optional `HighlightClicked` adapter plugin

---

## 1. Scope

| Type | Example |
|---|---|
| HTTP / HTTPS | `http://example.com`, `https://example.com/a?b=1` |
| `mailto:` | `mailto:user@example.com` |
| Bare email address | `user.name+tag@example.co.uk` |

Behavior:

- Links are shown with an **underline + bright cyan**; hovering makes them bold
  and reverse-video.
- Trailing `. , ; : ! ? ' "` characters are trimmed; paired brackets are kept,
  while unmatched `)`/`]`/`}` are trimmed.
- A trailing period on an email address is not included.
- If an application enables mouse reporting, clicks still go to the
  application and are not stolen by links.
- Detection follows **soft-wrapped logical lines**: a URL wrapped onto the next
  terminal row by auto-wrap is highlighted and opened as one link. A hard
  newline still ends the link.

> Link detection is a native host feature and does not require loading the
> `link` plugin. If the `link` plugin is loaded, it only calls the host's
> `open_url` through the `HighlightClicked` event path.

---

## 2. How each client opens links

| Client | Click behavior |
|---|---|
| Native zeg on the local machine | Calls the platform opener: `open` on macOS, `xdg-open` on Linux/WSL |
| Web client (`zeg web`) | The server sends the URL to the browser, which opens it in a new tab (falling back to the current tab if a popup is blocked) |
| Native zeg over SSH, no command configured | Does not attempt to open on the server; copies the URL to the clicking user's local clipboard via **OSC 52** and shows a status hint |
| Native zeg over SSH with `ZEG_OPEN_URL_COMMAND` | Runs the custom command (for example a local bridge that opens it on the user's machine) |

SSH detection uses `SSH_CONNECTION` / `SSH_TTY` / `SSH_CLIENT`.

> OSC 52 requires the local terminal to support clipboard writes. If the
> terminal disables OSC 52, the hint still appears but the clipboard is not
> updated; configure `ZEG_OPEN_URL_COMMAND` in that case.

---

## 3. `ZEG_OPEN_URL_COMMAND`

### 3.1 Semantics

The **server process** reads `ZEG_OPEN_URL_COMMAND` and uses it instead of the
platform opener:

- The command is executed through `/bin/sh -c`.
- `{}` is replaced with the **shell-quoted URL**.
- With no `{}`, the URL is appended as the final argument.
- Multiple `{}` occurrences are all replaced.
- Do not add quotes around `{}`: `--url={}` becomes `--url='https://…'`, which
  is correct; `--url="{}"` would put literal single quotes into the argument.

Examples:

```sh
# A script/program receiving --url <URL>
export ZEG_OPEN_URL_COMMAND='my-opener --url={}'

# No placeholder: the URL is appended as the last argument
export ZEG_OPEN_URL_COMMAND='my-opener'
# Effective command: my-opener 'https://example.com'
```

After setting it, **restart the session** or create a new one; a running server
does not reread the environment:

```sh
zeg kill-session <name>
zeg
```

### 3.2 Local examples

```sh
# macOS: use the system open command (usually no explicit config needed)
export ZEG_OPEN_URL_COMMAND='open'

# Linux: explicitly use xdg-open
export ZEG_OPEN_URL_COMMAND='xdg-open'
```

---

## 4. Complete macOS-local + remote-zeg-over-SSH example

Scenario: you SSH from macOS to a remote Linux host running zeg. Clicking a URL
should open it in the **Mac's default browser**, not run `xdg-open` on the
remote host.

Overall chain:

```text
remote zeg
  → ZEG_OPEN_URL_COMMAND runs curl
  → remote 127.0.0.1:17890
  → SSH -R reverse tunnel
  → Mac 127.0.0.1:17890
  → macOS open <URL>
```

### 4.1 Start the opener on the Mac

Save this as `~/bin/zeg-open-url-local.py`:

```python
#!/usr/bin/env python3
import http.server
import socketserver
import subprocess
from urllib.parse import urlparse, parse_qs


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        parsed = urlparse(self.path)
        if parsed.path != "/open":
            self.send_error(404)
            return

        url = parse_qs(parsed.query).get("url", [""])[0]
        scheme = url.split(":", 1)[0].lower() if ":" in url else ""
        if scheme not in ("http", "https", "mailto"):
            self.send_error(400)
            return

        subprocess.Popen(["open", url])
        self.send_response(204)
        self.end_headers()

    def log_message(self, *args):
        pass


class Server(socketserver.TCPServer):
    allow_reuse_address = True


with Server(("127.0.0.1", 17890), Handler) as server:
    server.serve_forever()
```

```sh
chmod +x ~/bin/zeg-open-url-local.py
~/bin/zeg-open-url-local.py
```

The service listens only on `127.0.0.1:17890`, is not exposed to the LAN, only
accepts `http`/`https`/`mailto`, and then calls macOS `open`. It requires a
working `python3` (Xcode Command Line Tools or Homebrew are both fine).

### 4.2 Open a reverse tunnel when connecting over SSH

On your Mac:

```sh
ssh -R 17890:127.0.0.1:17890 user@remote-host
```

If remote port `17890` is already in use, choose another port (the local opener
and remote command must use the same port).

### 4.3 Verify on the remote host

Run this on the remote host:

```sh
printf %s 'https://example.com' | \
  curl -fsS --get --data-urlencode url@- http://127.0.0.1:17890/open
```

If the Mac browser opens example.com, the chain works. The remote host needs
`curl`.

### 4.4 Configure remote zeg

Option A: a one-line command with no remote script:

```sh
export ZEG_OPEN_URL_COMMAND='printf %s {} | curl -fsS --get --data-urlencode url@- http://127.0.0.1:17890/open'
zeg
```

`{}` is replaced with the shell-quoted URL, equivalent to:

```sh
printf %s 'https://example.com/a?b=1&c=2' | \
  curl -fsS --get --data-urlencode url@- http://127.0.0.1:17890/open
```

Option B: use `--url={}` with a remote script at
`/usr/local/bin/zeg-open-url`:

```sh
#!/bin/sh
[ "$1" = "--url" ] || { echo "usage: $0 --url URL" >&2; exit 2; }
url=$2
printf %s "$url" | \
  curl -fsS --get --data-urlencode url@- http://127.0.0.1:17890/open >/dev/null
```

```sh
chmod +x /usr/local/bin/zeg-open-url
export ZEG_OPEN_URL_COMMAND='zeg-open-url --url={}'
zeg
```

Effective command:

```sh
zeg-open-url --url 'https://example.com'
```

The script receives `$1=--url` and `$2=https://example.com`.

### 4.5 If the remote host can SSH back to the Mac

If the remote host can reach the Mac over SSH (static address/VPN), the setup
can be simpler:

```sh
export ZEG_OPEN_URL_COMMAND='ssh mac.local open'
```

There is no placeholder, so the URL is appended as the final argument. This
requires Remote Login on the Mac and name resolution/reachability for
`mac.local` from the remote host.

---

## 5. Security and limitations

- The local opener must bind to `127.0.0.1`; `ssh -R` also binds to remote
  loopback by default.
- **Do not** bind the opener to `0.0.0.0`; otherwise anyone on the same network
  could open URLs on your Mac.
- On a multi-user remote host, other users may also be able to reach the
  remote `127.0.0.1:17890`. Add a random token/header between the opener and
  curl, or use this only on a machine you exclusively control.
- The local opener only permits `http`/`https`/`mailto`, preventing unexpected
  targets such as `file:` or `javascript:`.
- A Web client's `window.open` may be blocked by the browser's popup policy;
  the page then falls back to opening in the current tab.
- Only terminal soft-wrap (automatic line wrapping) is joined. A URL split by
  an explicit newline is not joined.

---

## 6. Troubleshooting

| Symptom | Check |
|---|---|
| Clicking over SSH only shows “URL copied” and does not open | This is the expected OSC 52 fallback; configure `ZEG_OPEN_URL_COMMAND` with a bridge |
| `ZEG_OPEN_URL_COMMAND` is set but behavior is unchanged | The variable must be inherited by the server; restart/create a session, since a running server does not pick it up dynamically |
| The reverse tunnel cannot be established | Does remote sshd allow `AllowTcpForwarding`? Is remote port `17890` in use? |
| Remote curl times out / connection refused | Is the local opener running? Did SSH include `-R 17890:127.0.0.1:17890`? |
| Nothing opens on the Mac | Run `zeg-open-url --url 'https://example.com'` manually; inspect curl's exit code and the local script's logs |
| HTTP 400 | The URL scheme is not http/https/mailto, or the URL parameter was not encoded correctly |
| Clicking does nothing | Does the terminal application enable mouse reporting? Is the URL split by an explicit newline? |
| A Web click does not open a new tab | Browser popup blocking; the page falls back to the current tab, or allow popups for the site |
