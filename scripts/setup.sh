#!/bin/bash
# Prepare the monitoring server. Run it as root from the clone in /opt/monitoring:
#   bash scripts/setup.sh
# App servers don't need this; they only run the agent (README, "Add a server").

if [ "$1" = "-h" ] || [ "$1" = "--help" ]; then
  echo "Prepares the monitoring server. Each step is optional:"
  echo "- Installs Docker"
  echo "- Creates the env file (default /opt/monitoring/.env) with new random secrets"
  echo "- Installs nginx and certbot, the monitoring site, and an empty list of agents"
  echo "- Gets the HTTPS certificate (DNS must point at this server first)"
  echo ""
  echo "Usage: bash $0"
  exit 0
fi

set -euo pipefail

[ "$(id -u)" = 0 ] || { echo "Run this as root." >&2; exit 1; }

ask_for_confirmation() {
  read -rp "$1 (Y/n): " choice
  case "$choice" in
    ""|y|Y) return 0 ;;
    n|N) return 1 ;;
    *) ask_for_confirmation "$1" ;;
  esac
}

# Set KEY=value in an env file, keeping the file's owner and mode.
set_env() {
  local file="$1" key="$2" value="$3" tmp
  tmp="$(mktemp)"
  KEY="$key" VALUE="$value" awk -F= '$1 == ENVIRON["KEY"] { print ENVIRON["KEY"] "=" ENVIRON["VALUE"]; next } { print }' "$file" > "$tmp"
  cat "$tmp" > "$file"
  rm -f "$tmp"
}

cd "$(dirname "$0")/.."

echo ""
if ask_for_confirmation "Do you want to install Docker?"; then
  . ./scripts/setup/install_docker.sh
else
  echo "Skipping Docker."
fi

echo ""
read -rp "Where should the env files live? [/opt/monitoring]: " env_dir
env_dir="${env_dir:-/opt/monitoring}"
env_file="$env_dir/.env"
mkdir -p "$env_dir"

default_domain="$(sed -n 's/^MONITORING_DOMAIN=//p' .env.example)"
if [ -f "$env_file" ]; then
  echo "$env_file already exists; leaving it as it is."
  domain="$(sed -n 's/^MONITORING_DOMAIN=//p' "$env_file")"
else
  read -rp "The monitoring server's domain [$default_domain]: " domain
  domain="${domain:-$default_domain}"

  (umask 077 && cp .env.example "$env_file")
  set_env "$env_file" MONITORING_DOMAIN "$domain"
  set_env "$env_file" GRAFANA_ADMIN_PASSWORD "$(openssl rand -hex 24)"
  set_env "$env_file" GRAFANA_SECRET_KEY "$(openssl rand -hex 24)"

  echo "Alerts go to Slack. Paste the channel's incoming webhook URL (it isn't shown),"
  read -rsp "or press Enter to add it to $env_file later: " webhook
  echo ""
  if [ -n "$webhook" ]; then
    set_env "$env_file" SLACK_WEBHOOK_URL "$webhook"
  else
    echo "No webhook yet: alerts can't be sent until SLACK_WEBHOOK_URL is set in $env_file and you run make up again."
  fi
  echo "Created $env_file with new random secrets. Grafana's admin password is GRAFANA_ADMIN_PASSWORD in it."
fi

echo ""
if ask_for_confirmation "Do you want to install nginx and the monitoring site for $domain?"; then
  apt-get update
  apt-get install -y nginx certbot python3-certbot-nginx

  site=/etc/nginx/sites-available/monitoring
  if [ ! -f "$site" ] || ask_for_confirmation "$site exists. Replace it with nginx/monitoring.conf? (Answer yes to the certificate next, to add HTTPS again.)"; then
    sed "s/REPL_DOMAIN/$domain/g" nginx/monitoring.conf > "$site"
  fi
  ln -sf "$site" /etc/nginx/sites-enabled/monitoring

  # One line per server that may push (make add-agent). nginx reads it as www-data.
  htpasswd=/etc/nginx/monitoring-agents.htpasswd
  [ -f "$htpasswd" ] || install -m 640 -o root -g www-data /dev/null "$htpasswd"

  nginx -t
  systemctl reload nginx
  echo "nginx serves $domain over HTTP for now."

  echo ""
  echo "certbot needs $domain to point at this server already."
  if ask_for_confirmation "Do you want to get the HTTPS certificate for $domain now?"; then
    certbot --nginx -d "$domain" --redirect
    echo "Certificates renew through certbot's systemd timer: systemctl list-timers 'certbot*'"
  else
    echo "Skipping the certificate. Later: certbot --nginx -d $domain --redirect"
  fi
else
  echo "Skipping nginx."
fi

echo ""
echo "Setup is done. As the deploy user, start the stack with: make up ENV_DIR=$env_dir"
