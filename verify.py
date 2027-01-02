"""Verify the gateway without executing commands or displaying audit data."""
import http.client
import json
import sys
import time
from pathlib import Path


def check(conn, path, status, key=None, method="GET"):
    headers = {"Authorization": "Bearer " + key} if key else {}
    try:
        conn.request(method, path, headers=headers)
        response = conn.getresponse()
        if response.status != status:
            raise SystemExit(f"❌ {method} {path}: expected {status}, got {response.status}")
        if path == "/health":
            data = json.loads(response.read(4096))
            if data != {"ok": True, "service": "vps-agent-gateway"}:
                raise SystemExit("❌ Unexpected health response")
    finally:
        conn.close()


def local(env_file):
    settings = dict(line.split("=", 1) for line in Path(env_file).read_text().splitlines()
                    if "=" in line and not line.startswith("#"))
    conn = http.client.HTTPConnection("127.0.0.1", int(settings["VPS_AGENT_PORT"]), timeout=4)
    for attempt in range(30):
        try:
            check(conn, "/health", 200)
            break
        except ConnectionRefusedError:
            if attempt == 29:
                raise
            time.sleep(0.2)
    check(conn, "/v1/exec", 401, method="POST")
    check(conn, "/v1/audit", 401)
    check(conn, "/v1/audit", 200, settings["VPS_AGENT_KEY"])
    print("✅ Local health, authentication and audit access passed")


if __name__ == "__main__":
    if sys.argv[1] == "local":
        local(sys.argv[2])
    elif sys.argv[1] == "https":
        import urllib.error
        import urllib.request

        class NoRedirect(urllib.request.HTTPRedirectHandler):
            def redirect_request(self, *args):
                return None

        opener = urllib.request.build_opener(NoRedirect)
        base = "https://" + sys.argv[2]
        with opener.open(base + "/health", timeout=10) as response:
            if response.status != 200 or json.loads(response.read(4096)) != {
                "ok": True, "service": "vps-agent-gateway"
            }:
                raise SystemExit("❌ Unexpected HTTPS health response")
        for path, method in (("/v1/audit", "GET"), ("/v1/exec", "POST")):
            request = urllib.request.Request(base + path, method=method)
            try:
                with opener.open(request, timeout=10):
                    raise SystemExit(f"❌ Unauthenticated access to {path}")
            except urllib.error.HTTPError as error:
                if error.code != 401:
                    raise
        print("✅ HTTPS health passed and API routes rejected requests without a key")
    else:
        raise SystemExit("ℹ️  Use local ENV_FILE or https HOSTNAME")
