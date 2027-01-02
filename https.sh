#!/usr/bin/env bash
# Internal helper. install.sh validates the hostname and installs apt prerequisites.
set -euo pipefail
domain=$1
[[ $domain =~ ^[a-z0-9][a-z0-9.-]*[a-z0-9]$ ]] || exit 2
email=$2
die() { echo "❌ Error: $*" >&2; exit 1; }
nginx -t
systemctl enable --now nginx
systemctl is-active --quiet nginx
plugins=$(/usr/bin/certbot plugins)
grep -qw nginx <<< "$plugins" || die "Check python3-certbot-nginx"
systemctl enable --now certbot.timer
systemctl is-active --quiet certbot.timer
config=$(nginx -T)
site=/etc/nginx/sites-available/vps-agent-gateway
enabled=/etc/nginx/sites-enabled/vps-agent-gateway
snippet=/etc/nginx/snippets/vps-agent-gateway.conf
limits=/etc/nginx/conf.d/vps-agent-gateway-limits.conf
install -d -m 0755 /etc/nginx/snippets /etc/nginx/conf.d
cat > "$limits" <<'NGINX'
limit_req_zone $binary_remote_addr zone=vps_agent:1m rate=10r/s;
NGINX
cat > "$snippet" <<'NGINX'
location = /health {
    limit_except GET { deny all; }
    proxy_set_header Authorization "";
    proxy_pass http://127.0.0.1:8787/health;
}
location = /v1/exec {
    limit_except POST { deny all; }
    limit_req zone=vps_agent burst=20 nodelay;
    limit_req_status 429;
    client_max_body_size 64k;
    proxy_read_timeout 3660s;
    proxy_pass http://127.0.0.1:8787/v1/exec;
}
location = /v1/audit {
    limit_except GET { deny all; }
    limit_req zone=vps_agent burst=20 nodelay;
    limit_req_status 429;
    proxy_pass http://127.0.0.1:8787/v1/audit;
}
NGINX

# A site this installer generated earlier is safe to regenerate.
managed=0
if [[ -f $site && -L $enabled ]] && grep -Fq "server_name $domain;" "$site"; then managed=1; fi
if ((!managed)); then
  if awk -v host="$domain" '$1=="server_name" {
      for(i=2;i<=NF;i++) {sub(/;$/, "", $i); if ($i==host) found=1}
    } END {exit !found}' <<< "$config"; then
    if ! grep -Fq "include $snippet;" <<< "$config"; then
      echo "⚠️  Existing site detected. Its configuration was not changed."
      echo "👉 In its port 443 server block, remove any /health location, add:"
      echo "    include $snippet;"
      echo "then run: nginx -t && systemctl reload nginx"
    fi
    nginx -t && systemctl reload nginx
    python3 -I verify.py https "$domain"
    echo "🌐 Public API URL: https://$domain"
    exit 0
  fi
  for path in "$site" "$enabled"; do
    [[ ! -e $path && ! -L $path ]] || die "Review existing $path before continuing"
  done
fi
grep -Eq '^[[:space:]]*include[[:space:]]+/etc/nginx/sites-enabled/\*;' <<< "$config" ||
  die "Expected Ubuntu/Debian sites-enabled layout"
cert=/etc/letsencrypt/live/$domain
if ((!managed)); then
  [[ -n $email ]] || die "For a new certificate provide --email and review the Let's Encrypt terms in README.md"
  /usr/bin/certbot certonly --nginx --non-interactive --agree-tos --email "$email" \
    --keep-until-expiring --cert-name "$domain" -d "$domain"
fi
[[ -s $cert/fullchain.pem && -s $cert/privkey.pem ]] || die "Certificate files missing"
# The nginx authenticator handles challenges. Reload on renewal to serve the new cert.
hook=/etc/letsencrypt/renewal-hooks/deploy/vps-agent-gateway
install -d -m 0755 "$(dirname "$hook")"
if [[ ! -e $hook && ! -L $hook ]]; then
  printf '%s\n' '#!/bin/sh' 'nginx -t && systemctl reload nginx' > "$hook"
  chmod 0755 "$hook"
fi
backup=
if ((managed)); then backup=$(mktemp); cat "$site" > "$backup"; fi
rollback() {
  echo "↩️  Reverting gateway site after failure" >&2
  if [[ -n $backup ]]; then
    cat "$backup" > "$site"
  else
    if [[ $(readlink "$enabled" || true) == "$site" ]]; then unlink "$enabled"; fi
    unlink "$site"
  fi
  nginx -t && systemctl reload nginx
}
trap rollback EXIT
cat > "$site" <<NGINX
server {
    listen 80;
    server_name $domain;
    return 301 https://$domain\$request_uri;
}
server {
    listen 443 ssl;
    server_name $domain;
    ssl_certificate $cert/fullchain.pem;
    ssl_certificate_key $cert/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;

    include $snippet;
    location / { return 404; }
}
NGINX
if ((!managed)); then ln -s "$site" "$enabled"; fi
nginx -t
systemctl reload nginx
curl -q --noproxy '*' --resolve "$domain:443:127.0.0.1" --retry 4 --retry-all-errors \
  --max-time 8 -fsS -o /dev/null "https://$domain/health"
python3 -I verify.py https "$domain"
trap - EXIT
if [[ -n $backup ]]; then rm -f "$backup"; fi
echo "🌐 Public API URL: https://$domain"
