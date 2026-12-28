#!/bin/sh
# Installs dependencies, writes the config once, and registers the module with the Menu Services host. Safe to re-run.
set -e
cd "$(dirname "$0")"
uv sync --locked --managed-python --python 3.13

conf=~/.config/menu-services/agent-gateway.toml
if [ ! -f "$conf" ]; then
  mkdir -p "$(dirname "$conf")"
  name=$(tailscale status --json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["Self"]["DNSName"].strip("."))' 2>/dev/null || true)
  umask 077
  cat > "$conf" <<EOF
# Agent gateway. Steps: gateway/README.md in the menu-services repo. The module picks this up within 5 s of the first
# complete save; restart it after later edits.
public_url = "${name:+https://$name}"

# GitHub > Settings > Developer settings > OAuth Apps. Callback URL: <public_url>/auth/callback
github_client_id = ""
github_client_secret = ""

# The only GitHub account allowed in, as a number: https://api.github.com/users/<name>, field "id".
owner_github_id = 0

# Tools each agent may use, one by one. Applies at once.
[grants]
muse = []
claude = []
EOF
  echo "wrote $conf"
fi

host=~/.local/bin/menu-services
if [ -x "$host" ]; then "$host" install "$PWD"; else echo "menu-services not installed; then run: menu-services install $PWD"; fi
