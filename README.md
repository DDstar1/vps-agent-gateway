# VPS Agent Gateway

A systemd service for trusted automation on Ubuntu 22.04+ or Debian 12+.
It uses a REST API and one bearer key. Anyone with the key and access to
the private listener can run arbitrary Bash commands as `vps-agent`.
The optional public HTTPS site exposes only the health check. An agent
with just the public URL and key cannot run commands or read audit logs.
There is no native MCP transport.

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

## Optional public health check

Use a dedicated hostname pointing to the VPS. For example, for an IPv4
address of 192.0.2.10 the free sslip.io pattern is
`vps-mcp.192-0-2-10.sslip.io`. Substitute your actual address.
Check DNS and listeners first. Allow inbound TCP 80 and 443 for HTTP
validation and HTTPS. Keep 8787 private. The installer leaves firewalls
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

For an **existing** working site, including one Certbot placed in
`sites-enabled/default`, run:

```sh
sudo ./install.sh --https "$host"
```

An exact active server name triggers verification without rewriting that
site. Keep your existing renewal configuration. Verify from another computer
with `curl https://YOUR_HOST/health`. Expect
`{"ok":true,"service":"vps-agent-gateway"}`. To repeat the checks:

```sh
sudo python3 -I verify.py local /etc/vps-agent-gateway.env
python3 -I verify.py https "$host"
sudo systemctl status vps-agent-gateway certbot.timer
sudo certbot certificates
sudo nginx -t
```

### Existing site repair

If localhost works but HTTPS returns 404, inspect `sudo nginx -T` and
`ls -l /etc/nginx/sites-enabled/`. A file in sites-available alone is
inactive. Back up the active file outside sites-enabled. In the dedicated
hostname's HTTPS server block (listen 443 ssl), add this exact location
once, preserving certificate directives and the HTTP redirect:

```nginx
location = /health {
    limit_except GET { deny all; }
    proxy_set_header Authorization "";
    proxy_pass http://127.0.0.1:8787/health;
}
```

Run `sudo nginx -t && sudo systemctl reload nginx` and repeat verification.
Avoid duplicate server names. If the plugin is missing, check
`sudo /usr/bin/certbot plugins` and use the apt version of Certbot with
python3-certbot-nginx. For local failures inspect
`sudo journalctl -u vps-agent-gateway -n 50`.

## Private API

Use a trusted private connection to the loopback listener. Set
`VPS_AGENT_URL` to the private base URL reachable by that client and
`VPS_AGENT_KEY` to the one shared key. Keep secrets out of logs and shell
history. Examples below use placeholders. GET /health needs no key.
Audit logs include command text, so avoid embedding secrets in commands.

Execute a command:

```sh
curl -X POST http://127.0.0.1:8787/v1/exec \
  -H 'Authorization: Bearer YOUR_KEY' \
  -H 'Content-Type: application/json' \
  -d '{"command":"df -h /","timeout":120}'
```

The response contains `id`, `stdout`, `stderr`, `exit_code`, `timed_out` and `duration_ms`. Commands run with `/bin/bash -lc` in the service user's home directory unless `cwd` is supplied. `cwd` must be an existing absolute path. Output is capped at 2 MiB per stream and execution is capped at 1 hour.

List recent audit records:

```sh
curl http://127.0.0.1:8787/v1/audit \
  -H 'Authorization: Bearer YOUR_KEY'
```

Audit records contain the request ID, timestamp, command, working directory, exit code, timeout state and duration. They do not contain the bearer key.

## Development checks

Run `bash test-install.sh` for local authentication and simulated Nginx
installation and rollback tests. Full installation requires a systemd VPS
and public DNS for certificate issuance.

## License

MIT. See [LICENSE](LICENSE).
