#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
die() { echo "❌ Error: $*" >&2; exit 1; }
domain=
email=
rotate=0
while (($#)); do
  case "$1" in
    --https) domain=${2:?Missing hostname}; shift ;;
    --email) email=${2:?Missing email}; shift ;;
    --reinstall) rotate=1 ;;
    --help) echo "sudo ./install.sh [--https hostname --email address] [--reinstall]"; exit ;;
    *) die "Unknown option $1. See --help." ;;
  esac
  shift
done
if [[ -n $domain ]]; then
  label='[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?'
  [[ $domain =~ ^($label\.)+[a-z]{2,63}$ && ${#domain} -le 253 ]] || die "Use a lowercase DNS hostname without scheme or path."
  getent ahostsv4 "$domain" >/dev/null || die "No IPv4 DNS record for $domain"
fi
((EUID == 0)) || die "Run with sudo"
[[ -d /run/systemd/system ]] && command -v apt-get >/dev/null || die "Requires Ubuntu/Debian with systemd and apt"
base=/opt/vps-agent-gateway
env_file=/etc/vps-agent-gateway.env
unit=vps-agent-gateway.service
packages=(openssl ca-certificates python3 curl iproute2 passwd sudo)
if [[ -n $domain ]]; then
  packages+=(nginx certbot python3-certbot-nginx)
  if command -v nginx >/dev/null; then nginx -t; fi
  if command -v ss >/dev/null; then
    listeners=$(ss -Hltpn '( sport = :80 or sport = :443 )')
    if grep -v nginx <<< "$listeners" | grep -q '[^ ]'; then
      die "Another service uses port 80 or 443. Check ss -ltpn."
    fi
  fi
fi
missing=()
for package in "${packages[@]}"; do
  if [[ $(dpkg-query -W -f='${Status}' "$package" 2>/dev/null || true) != 'install ok installed' ]]; then
    missing+=("$package")
  fi
done
if ((${#missing[@]})); then
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y "${missing[@]}"
fi
/usr/bin/python3 -I -c 'import sys; sys.exit(sys.version_info < (3, 9))' || die "Python 3.9+ required"
if ! systemctl is-active --quiet "$unit"; then
  busy=$(ss -Hltn 'sport = :8787')
  [[ -z $busy ]] || die "Port 8787 already occupied"
fi
if [[ -e $env_file ]]; then
  grep -qx 'VPS_AGENT_HOST=127.0.0.1' "$env_file" &&
    grep -qx 'VPS_AGENT_PORT=8787' "$env_file" || die "Review custom listener in $env_file before upgrading"
  if ((!rotate)); then
    grep -Eq '^VPS_AGENT_KEY=[[:alnum:]_-]{32,}$' "$env_file" || die "Check existing key in $env_file"
  fi
fi
if ! id -u vps-agent >/dev/null 2>&1; then
  useradd --system --user-group --home-dir "$base" --shell /usr/sbin/nologin vps-agent
fi
# Full root for the service account: anyone holding the key controls this server.
sudoers=$(mktemp)
printf 'vps-agent ALL=(ALL:ALL) NOPASSWD: ALL\n' >"$sudoers"
visudo -cf "$sudoers" >/dev/null || die "Invalid sudoers rule"
install -m 0440 -o root -g root "$sudoers" /etc/sudoers.d/vps-agent-gateway
rm -f "$sudoers"
install -d -m 0755 "$base" "$base/vps_agent"
install -d -m 0750 -o vps-agent -g vps-agent /var/log/vps-agent-gateway
install -m 0644 vps_agent/server.py "$base/vps_agent/server.py"
install -m 0644 "systemd/$unit" "/etc/systemd/system/$unit"
fresh=0
if [[ ! -e $env_file || $rotate == 1 ]]; then
  fresh=1
  key=$(openssl rand -hex 32)
  tmp=$(mktemp "$env_file.XXXXXX")
  printf 'VPS_AGENT_KEY=%s\nVPS_AGENT_HOST=127.0.0.1\nVPS_AGENT_PORT=8787\n' "$key" >"$tmp"
  mv "$tmp" "$env_file"
fi
chown root:root "$env_file"
chmod 0600 "$env_file"
systemctl daemon-reload
systemctl enable "$unit"
systemctl restart "$unit"
systemctl is-active --quiet "$unit"
python3 -I verify.py local "$env_file" || die "See journalctl -u $unit"
if ((fresh)); then
  if [[ -t 1 ]]; then printf '🔑 Store securely: VPS_AGENT_KEY=%s\n' "$key"; fi
  echo "✅ Key stored in $env_file (root only)"
fi
if [[ -n $domain ]]; then
  bash https.sh "$domain" "$email"
  echo "🌐 VPS_AGENT_URL=https://$domain"
elif ((fresh)); then
  # Find the hostname of the Nginx server block that serves the gateway.
  host=
  if command -v nginx >/dev/null; then
    config=$(nginx -T 2>/dev/null || true)
    host=$(awk '
      /^[[:space:]]*server[[:space:]]*(\{|$)/ {name=""; found=0}
      $1=="server_name" && $2!="_;" {name=$2; sub(/;$/, "", name)}
      $1=="include" && $2=="/etc/nginx/snippets/vps-agent-gateway.conf;" {found=1}
      found && name!="" && !done {print name; done=1}
    ' <<< "$config")
  fi
  if [[ -n $host ]]; then
    echo "🌐 VPS_AGENT_URL=https://$host"
  else
    echo "ℹ️  No public URL found. Local URL: http://127.0.0.1:8787"
  fi
fi
