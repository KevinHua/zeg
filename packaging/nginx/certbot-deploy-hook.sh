#!/bin/sh
# Certbot deploy hook: reload the TLS terminator after renewal.
# Install as /etc/letsencrypt/renewal-hooks/deploy/reload-zeg-proxy.sh
# (mode 0755).
set -eu

if command -v systemctl >/dev/null 2>&1; then
    systemctl reload openresty 2>/dev/null || systemctl reload nginx 2>/dev/null || true
else
    # Non-systemd hosts (e.g. macOS/Homebrew).
    openresty -s reload 2>/dev/null || nginx -s reload 2>/dev/null || true
fi
