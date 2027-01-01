#!/usr/bin/env bash
set -euo pipefail

base=/opt/vps-agent-gateway
env_file=/etc/vps-agent-gateway.env
rotate=0
if [[ "${1:-}" == "--reinstall" ]]; then rotate=1; fi
install -d -m 0755 "$base" /var/log/vps-agent-gateway
if ! id -u vps-agent >/dev/null 2>&1; then useradd --system --home-dir "$base" --shell /usr/sbin/nologin vps-agent; fi
cp -a vps_agent systemd "$base/"
chown -R root:root "$base"
chmod 0755 "$base/vps_agent/server.py"
chown vps-agent:vps-agent /var/log/vps-agent-gateway
chmod 0750 /var/log/vps-agent-gateway
first_install=0
if [[ ! -e "$env_file" || "$rotate" == 1 ]]; then
  first_install=1
  install -m 0600 /dev/null "$env_file"
  key=$(openssl rand -hex 32)
  printf 'VPS_AGENT_KEY=%s\nVPS_AGENT_HOST=127.0.0.1\nVPS_AGENT_PORT=8787\n' "$key" > "$env_file"
fi
chown root:vps-agent "$env_file"
chmod 0640 "$env_file"
cp "$base/systemd/vps-agent-gateway.service" /etc/systemd/system/vps-agent-gateway.service
systemctl daemon-reload
systemctl enable vps-agent-gateway
systemctl restart vps-agent-gateway
if [[ "$first_install" == 1 ]]; then
  key=$(sed -n 's/^VPS_AGENT_KEY=//p' "$env_file")
  host=$(sed -n 's/^VPS_AGENT_HOST=//p' "$env_file")
  port=$(sed -n 's/^VPS_AGENT_PORT=//p' "$env_file")
  echo
  echo "VPS AGENT CREDENTIALS — COPY THESE NOW; THEY ARE SHOWN ONLY ONCE"
  echo "VPS_AGENT_URL=http://${host}:${port}"
  echo "VPS_AGENT_KEY=${key}"
  echo
  echo "The listener is localhost-only by default. Use a private tunnel or set VPS_AGENT_HOST before reinstalling for remote agents."
else
  echo "Already configured. The key was not displayed. Run ./install.sh --reinstall to rotate and display a new key once."
fi
