#!/usr/bin/env bash
# Internal helper. install.sh validates the hostname and installs apt prerequisites.
set -euo pipefail
domain=$1
[[ $domain =~ ^[a-z0-9][a-z0-9.-]*[a-z0-9]$ ]] || exit 2
email=$2
die() { echo "Error: $*" >&2; exit 1; }
nginx -t
systemctl enable --now nginx
systemctl is-active --quiet nginx
plugins=$(/usr/bin/certbot plugins)
grep -qw nginx <<< "$plugins" || die "Check python3-certbot-nginx"
systemctl enable --now certbot.timer
systemctl is-active --quiet certbot.timer
config=$(nginx -T)
if awk -v host="$domain" '$1=="server_name" {
    for(i=2;i<=NF;i++) {sub(/;$/, "", $i); if ($i==host) found=1}
  } END {exit !found}' <<< "$config"; then
  echo "Existing site detected. Checking it without changing its configuration."
  echo "If verification fails, see README.md for the existing site repair."
  python3 -I verify.py https "$domain"
  echo "Public health URL: https://$domain/health"
  exit 0
fi
[[ -n $email ]] || die "For a new certificate provide --email and review the Let's Encrypt terms in README.md"
site=/etc/nginx/sites-available/vps-agent-gateway
enabled=/etc/nginx/sites-enabled/vps-agent-gateway
for path in "$site" "$enabled"; do
  [[ ! -e $path && ! -L $path ]] || die "Review existing $path before continuing"
done
grep -Eq '^[[:space:]]*include[[:space:]]+/etc/nginx/sites-enabled/\*;' <<< "$config" ||
  die "Expected Ubuntu/Debian sites-enabled layout"
cert=/etc/letsencrypt/live/$domain
/usr/bin/certbot certonly --nginx --non-interactive --agree-tos --email "$email" \
  --keep-until-expiring --cert-name "$domain" -d "$domain"
[[ -s $cert/fullchain.pem && -s $cert/privkey.pem ]] || die "Certificate files missing"
# The nginx authenticator handles challenges. Reload on renewal to serve the new cert.
hook=/etc/letsencrypt/renewal-hooks/deploy/vps-agent-gateway
install -d -m 0755 "$(dirname "$hook")"
if [[ ! -e $hook && ! -L $hook ]]; then
  printf '%s\n' '#!/bin/sh' 'nginx -t && systemctl reload nginx' > "$hook"
  chmod 0755 "$hook"
fi
rollback() {
  echo "Removing newly created gateway site after failure" >&2
  if [[ $(readlink "$enabled" || true) == "$site" ]]; then unlink "$enabled"; fi
  unlink "$site"
  nginx -t && systemctl reload nginx
}
set -C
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

    location = /health {
        limit_except GET { deny all; }
        proxy_set_header Authorization "";
        proxy_pass http://127.0.0.1:8787/health;
    }
    location / { return 404; }
}
NGINX
trap rollback EXIT
ln -s "$site" "$enabled"
nginx -t
systemctl reload nginx
curl -q --noproxy '*' --resolve "$domain:443:127.0.0.1" --retry 4 --retry-all-errors \
  --max-time 8 -fsS -o /dev/null "https://$domain/health"
python3 -I verify.py https "$domain"
trap - EXIT
echo "Public health URL: https://$domain/health"
