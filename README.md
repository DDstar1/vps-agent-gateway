# VPS Agent Gateway

A systemd service that lets an AI agent administer an Ubuntu 22.04+ or
Debian 12+ server through an HTTPS REST API and one bearer key. There is no
native MCP transport.

> **The key is root access.** Commands run as `vps-agent`, which has
> passwordless `sudo`. Anyone who gets the key controls the whole server and
> can erase its logs. Use a server you can afford to lose, keep backups it
> cannot reach, and rotate the key if it may have leaked.

Give an agent two variables: `VPS_AGENT_URL=https://YOUR_HOST` and
`VPS_AGENT_KEY`. It should use `sudo -n` for root tasks.

## Install or upgrade

From a trusted checkout on the VPS, run:

```sh
sudo ./install.sh
```

For an upgrade, first run `git pull --ff-only origin main` from the checkout.
Normal installation preserves the key and restarts the service. Schedule
upgrades when no commands are running. Core installation checks systemd,
apt, Python and the listener, installs missing packages, creates the service
account and audit directory, and enables the service at boot. It checks
health, rejects unauthenticated requests and verifies authenticated audit
access on 127.0.0.1:8787. The installer expects the default listener.
Custom configurations need manual review.

On a terminal the installer prints a newly generated key once. Keep it in
a secret manager. The root-only file is `/etc/vps-agent-gateway.env`.
To invalidate the current key and generate its replacement, run
`sudo ./install.sh --reinstall` and update all clients. Never paste a key
into chat. Rotation changes the file before restart, so check service
status if the installation is interrupted.

## Public HTTPS API

Use a dedicated hostname pointing to the VPS. For example, for an IPv4
address of 192.0.2.10 the free sslip.io pattern is
`vps-mcp.192-0-2-10.sslip.io`. Substitute your actual address.
Check DNS and listeners first. Allow inbound TCP 80 and 443 for HTTP
validation and HTTPS. Keep 8787 closed; Nginx forwards to it. The installer leaves firewalls
unchanged. Use an IPv4 A record without an AAAA record for the generated site.

```sh
host=vps-mcp.192-0-2-10.sslip.io
getent ahostsv4 "$host"
sudo ss -ltpn '( sport = :80 or sport = :443 )'
```

For a **new** site, review the [Let's Encrypt subscriber agreement](https://letsencrypt.org/repository/).
Running the next command accepts the agreement when registering. Supply
your real email and hostname.

```sh
sudo ./install.sh --https "$host" --email admin@example.org
```

This installs missing apt packages including Nginx, Certbot and
python3-certbot-nginx, checks the plugin, validates Nginx, enables the
renewal timer and obtains a certificate with the Nginx authenticator.
It creates a dedicated site, enables it, tests and reloads Nginx, checks
TLS locally and tests the public URL. A failed check after linking removes
the newly created site. Packages, certificates and the local service remain.
The generated deployment hook reloads Nginx on renewal.

To upgrade a site this installer generated earlier, run:

```sh
sudo ./install.sh --https "$host"
```

For a site you configured yourself, the same command writes
`/etc/nginx/snippets/vps-agent-gateway.conf`. Remove any old `/health`
location, add `include /etc/nginx/snippets/vps-agent-gateway.conf;` to the
port 443 server block, then run `sudo nginx -t && sudo systemctl reload nginx`.

Only `/health`, `/v1/exec` and `/v1/audit` are forwarded. The last two are
limited to 10 requests per second per address. To repeat the checks:

```sh
sudo python3 -I verify.py local /etc/vps-agent-gateway.env
python3 -I verify.py https "$host"
sudo systemctl status vps-agent-gateway certbot.timer
sudo nginx -t
```

For local failures inspect `sudo journalctl -u vps-agent-gateway -n 50`.

## API

Keep the key out of logs and shell history. GET /health needs no key. Audit
logs include command text, so avoid embedding secrets in commands. The
examples use the local address; remote clients use `https://YOUR_HOST`.

Execute a command:

```sh
curl -X POST http://127.0.0.1:8787/v1/exec \
  -H 'Authorization: Bearer YOUR_KEY' \
  -H 'Content-Type: application/json' \
  -d '{"command":"df -h /","timeout":120}'
```

The response contains `id`, `stdout`, `stderr`, `exit_code`, `timed_out`,
`duration_ms`, `stdout_truncated` and `stderr_truncated`. Commands run with
`/bin/bash -lc` in `/var/lib/vps-agent-gateway` unless `cwd` is supplied.
`cwd` must be an existing absolute path. Responses include up to 2 MiB per
stream and execution is capped at 1 hour. A timeout kills the command's
process group; processes that start their own session survive.

Restarting or upgrading the gateway stops everything it started. For work
that must outlive it, including upgrading the gateway itself, use
`sudo -n systemd-run --collect ...`.

List recent audit records:

```sh
curl http://127.0.0.1:8787/v1/audit \
  -H 'Authorization: Bearer YOUR_KEY'
```

Each command writes a `started` record before it runs and a `finished`
record with the result. The log does not contain the bearer key. It is not
tamper-proof, because the key grants root.

## Development checks

Run `bash test-install.sh` for local authentication and simulated Nginx
installation and rollback tests. Full installation requires a systemd VPS
and public DNS for certificate issuance.

## License

MIT. See [LICENSE](LICENSE).
