#!/bin/bash
# Which servers may push to this monitoring server. Run as root, through make:
#   make add-agent                     paste the line make agent-env printed on that server
#   make remove-agent name=dx-staging
#   make list-agents
#
# nginx checks every push against this file: one line per server, its name and
# the hash of its password (the password itself never leaves that server).

set -euo pipefail

HTPASSWD=/etc/nginx/monitoring-agents.htpasswd

[ "$(id -u)" = 0 ] || { echo "Run this as root." >&2; exit 1; }
[ -f "$HTPASSWD" ] || { echo "$HTPASSWD is missing. Set up nginx first: bash scripts/setup.sh" >&2; exit 1; }

# Write the file without the server's line, plus any new line, keeping its owner and mode.
replace_line() {
  local name="$1" line="${2:-}" tmp
  tmp="$(mktemp)"
  grep -v "^$name:" "$HTPASSWD" > "$tmp" || true
  [ -z "$line" ] || echo "$line" >> "$tmp"
  cat "$tmp" > "$HTPASSWD"
  rm -f "$tmp"
}

reload_nginx() {
  nginx -t -q && systemctl reload nginx
}

case "${1:-}" in
  add)
    read -rp "Paste the line make agent-env printed on that server: " line
    [[ "$line" =~ ^([a-z0-9][a-z0-9-]*):(\$6\$[^:[:space:]]+)$ ]] || {
      echo "That isn't a line from make agent-env (name:\$6\$...)." >&2; exit 1;
    }
    name="${BASH_REMATCH[1]}"
    grep -q "^$name:" "$HTPASSWD" && echo "Replacing $name's existing password."
    replace_line "$name" "$line"
    reload_nginx
    echo "$name can push now. Start its agent: make agent-up ENV_DIR=/opt/monitoring (on that server)"
    ;;
  remove)
    name="${2:-}"
    [ -n "$name" ] || { echo "Usage: make remove-agent name=<server>" >&2; exit 1; }
    grep -q "^$name:" "$HTPASSWD" || { echo "$name isn't in $HTPASSWD." >&2; exit 1; }
    replace_line "$name"
    reload_nginx
    echo "$name can't push any more. Stop its agent on that server: make agent-down ENV_DIR=/opt/monitoring"
    ;;
  list)
    cut -d: -f1 "$HTPASSWD"
    ;;
  *)
    echo "Usage: $0 add | remove <server> | list" >&2
    exit 1
    ;;
esac
