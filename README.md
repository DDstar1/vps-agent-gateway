# VPS Agent Gateway

`vps-agent-gateway` is a small, self-hosted command bridge for AI agents and automation tools. Install it on a VPS and give each trusted agent an API key. An authenticated caller can execute a command, receive its output and exit code, and inspect an audit record.

This project deliberately supports unrestricted shell commands because that is the requested operating model. A key is equivalent to shell access as the service user. If the service runs as `root`, a leaked key is equivalent to a root password. Keep the gateway on a private network (Tailscale, WireGuard or an SSH tunnel) whenever possible; do not expose it directly to the public internet without TLS, firewall rules and a key rotation plan.

## Install on the VPS

The installer creates a long random key automatically and prints the URL and key once at the end of the first installation. Copy them into the trusted AI agent's secret settings immediately; the installer does not print the existing key again.

```sh
Copy this project to the VPS, then install it. The installer creates a dedicated `vps-agent` user, a root-owned environment file, enables the service and starts it:

```sh
sudo ./install.sh
```

```sh
sudo systemctl status vps-agent-gateway
```

To rotate the key and display a new URL/key pair once:

```sh
sudo ./install.sh --reinstall
```

The default listener is `127.0.0.1:8787`, so remote agents need a private tunnel or reverse proxy. This keeps a newly installed unrestricted shell bridge from being exposed accidentally. If you intentionally need a directly reachable listener, set `VPS_AGENT_HOST=0.0.0.0` in `/etc/vps-agent-gateway.env`, add TLS/firewall protection, and restart the service. Never put the key in a public repository or frontend bundle.

## API

Every request needs:

```http
Authorization: Bearer <VPS_AGENT_KEY>
```

Health check:

```sh
curl http://127.0.0.1:8787/health
```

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

## Connecting AI agents

Store these as server-side secrets in each AI agent:

```text
VPS_AGENT_URL=http://private-vps-address:8787
VPS_AGENT_KEY=...
```

Agents can call the REST API directly. An MCP adapter can wrap `/v1/exec`, `/v1/audit` and `/health` as tools without putting this gateway inside any application repository.

## Security and operations

- Use one key per agent and rotate by restarting the service with a new key.
- Never put `VPS_AGENT_KEY` in frontend code, a browser bundle, a public repository, a URL or a command log.
- Prefer a dedicated service user. Grant `sudo` only if the agent must manage Docker or system services.
- If root-level access is required, understand that this service becomes a root shell API.
- Put the listener behind a private network or an allowlisted reverse proxy.
- Inspect `journalctl -u vps-agent-gateway` and `/var/log/vps-agent-gateway/audit.jsonl` after setup.
- The gateway does not manage provider credentials; those remain in the VPS service environment.

## License

MIT. See [LICENSE](LICENSE).
