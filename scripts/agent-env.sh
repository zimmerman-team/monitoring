#!/bin/bash
# Create this server's agent env file, with a new random password, and print the
# line the monitoring server needs to let it push. Run it through make:
#   make agent-env ENV_DIR=/opt/monitoring
#
# The password stays in the env file on this server. The line printed holds only
# its hash, which is what the monitoring server keeps (make add-agent there).
# Running it again prints the line for the same password again.

set -euo pipefail

file="${1:?Usage: $0 <path to .env.agent>}"
cd "$(dirname "$0")/.."

value() { sed -n "s/^$1=//p" "$file" | tail -1; }

if [ -f "$file" ]; then
  echo "$file already exists; printing its line again."
else
  default_name="$(hostname -s | tr '[:upper:]' '[:lower:]')"
  read -rp "This server's name in Grafana [$default_name]: " name
  name="${name:-$default_name}"
  [[ "$name" =~ ^[a-z0-9][a-z0-9-]*$ ]] || { echo "Use lowercase letters, digits and dashes." >&2; exit 1; }

  read -rp "Its project (dx, aida, tgf, website, monitoring): " project
  [[ "$project" =~ ^[a-z0-9][a-z0-9-]*$ ]] || { echo "Use lowercase letters, digits and dashes." >&2; exit 1; }

  default_url="$(sed -n 's/^MONITORING_URL=//p' agents/.env.example)"
  read -rp "The monitoring server's address [$default_url]: " url
  url="${url:-$default_url}"
  url="${url%/}"

  mkdir -p "$(dirname "$file")"
  (
    umask 077
    sed -e "s|^SERVER_NAME=.*|SERVER_NAME=$name|" \
        -e "s|^PROJECT=.*|PROJECT=$project|" \
        -e "s|^MONITORING_URL=.*|MONITORING_URL=$url|" \
        -e "s|^AGENT_PASSWORD=.*|AGENT_PASSWORD=$(openssl rand -hex 24)|" \
        agents/.env.example > "$file"
  )
  echo "Created $file."
fi

name="$(value SERVER_NAME)"
password="$(value AGENT_PASSWORD)"
[ -n "$password" ] && [ "$password" != change-me ] || { echo "AGENT_PASSWORD isn't set in $file." >&2; exit 1; }
hash="$(printf '%s' "$password" | openssl passwd -6 -stdin)"

echo
echo "On the monitoring server, run make add-agent as root and paste this line:"
echo
echo "$name:$hash"
echo
echo "Then start the agent here: make agent-up ENV_DIR=$(dirname "$file")"
