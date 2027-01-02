#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
bash -n install.sh
bash -n https.sh
if bash install.sh --https 'bad;domain' 2>/dev/null; then exit 1; fi
dir=$(mktemp -d)
trap 'if [[ -n ${pid:-} ]]; then kill "$pid"; fi; rm -rf "$dir"' EXIT
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
export VPS_AGENT_PORT="$port" VPS_AGENT_HOST=127.0.0.1 VPS_AGENT_AUDIT="$dir/audit"
VPS_AGENT_KEY=$(openssl rand -hex 32)
export VPS_AGENT_KEY
printf 'VPS_AGENT_KEY=%s\nVPS_AGENT_PORT=%s\n' "$VPS_AGENT_KEY" "$port" > "$dir/env"
python3 -I vps_agent/server.py &
pid=$!
python3 -I verify.py local "$dir/env"
sed -i 's/^VPS_AGENT_KEY=.*/VPS_AGENT_KEY=wrong/' "$dir/env"
if python3 -I verify.py local "$dir/env" 2>"$dir/error"; then exit 1; fi
grep -q 'expected 200, got 401' "$dir/error"
[[ ! -e $dir/audit ]]
echo "✅ Wrong key rejected and no command executed"

# Run the HTTPS helper against temporary paths and stubbed service commands.
mkdir -p "$dir/nginx"/sites-{available,enabled} "$dir/letsencrypt/live/example.org"
for file in fullchain.pem privkey.pem; do
  echo placeholder > "$dir/letsencrypt/live/example.org/$file"
done
sed -e "s|/etc/|$dir/|g" -e 's|/usr/bin/certbot|certbot|g' https.sh > "$dir/helper"
nginx() {
  if [[ $1 == -T ]]; then
    echo "include $dir/nginx/sites-enabled/*;"
    if [[ -n ${existing:-} ]]; then echo "    server_name example.org;"; fi
  fi
  return 0
}
systemctl() { :; }
certbot() { echo nginx; }
curl() { :; }
python3() { [[ -z ${fail:-} ]]; }
export -f nginx systemctl certbot curl python3
export dir
site="$dir/nginx/sites-enabled/vps-agent-gateway"
existing=yes bash "$dir/helper" example.org ''
[[ ! -e $site ]]
if fail=yes bash "$dir/helper" example.org test@example.org; then exit 1; fi
[[ ! -L $site && ! -e $dir/nginx/sites-available/vps-agent-gateway ]]
bash "$dir/helper" example.org test@example.org
grep -Fq 'location = /health' "$dir/nginx/snippets/vps-agent-gateway.conf"
grep -Fq 'https://example.org$request_uri' "$site"
grep -Fq "include $dir/nginx/snippets/vps-agent-gateway.conf;" "$site"
[[ $(grep -c proxy_pass "$dir/nginx/snippets/vps-agent-gateway.conf") == 3 ]]
# Upgrading a generated site must work without an email.
bash "$dir/helper" example.org ''
echo "✅ Simulated existing site, rollback and new site passed"
