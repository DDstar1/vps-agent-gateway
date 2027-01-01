#!/usr/bin/env python3
"""Authenticated command bridge for a private VPS automation network."""
from __future__ import annotations

import hmac
import json
import os
import subprocess
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlparse

HOST = os.environ.get("VPS_AGENT_HOST", "127.0.0.1")
PORT = int(os.environ.get("VPS_AGENT_PORT", "8787"))
KEY = os.environ.get("VPS_AGENT_KEY", "")
MAX_BODY = 64 * 1024
MAX_OUTPUT = 2 * 1024 * 1024
MAX_TIMEOUT = 3600
AUDIT = Path(os.environ.get("VPS_AGENT_AUDIT", "/var/log/vps-agent-gateway/audit.jsonl"))
LOCK = threading.Lock()


def json_bytes(value: object) -> bytes:
    return json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode("utf-8")


def append_audit(record: dict[str, object]) -> None:
    AUDIT.parent.mkdir(mode=0o750, parents=True, exist_ok=True)
    line = json_bytes(record) + b"\n"
    with LOCK:
        with AUDIT.open("ab") as stream:
            stream.write(line)
            stream.flush()
            os.fsync(stream.fileno())


def token(request: BaseHTTPRequestHandler) -> str:
    value = request.headers.get("Authorization", "")
    prefix = "Bearer "
    return value[len(prefix):].strip() if value.startswith(prefix) else ""


class Handler(BaseHTTPRequestHandler):
    server_version = "VPSAgentGateway/1.0"

    def log_message(self, *_args: object) -> None:
        return

    def send_json(self, status: int, body: object) -> None:
        raw = json_bytes(body)
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def authorized(self) -> bool:
        return bool(KEY) and hmac.compare_digest(token(self), KEY)

    def do_GET(self) -> None:
        if self.path == "/health":
            self.send_json(200, {"ok": True, "service": "vps-agent-gateway"})
            return
        if not self.authorized():
            self.send_json(401, {"error": "Unauthorized"})
            return
        if self.path == "/v1/audit":
            try:
                lines = AUDIT.read_text(encoding="utf-8").splitlines()[-100:]
                self.send_json(200, {"records": [json.loads(line) for line in lines]})
            except FileNotFoundError:
                self.send_json(200, {"records": []})
            except (OSError, json.JSONDecodeError):
                self.send_json(503, {"error": "Audit log unavailable"})
            return
        self.send_json(404, {"error": "Not found"})

    def do_POST(self) -> None:
        if not self.authorized():
            self.send_json(401, {"error": "Unauthorized"})
            return
        if self.path != "/v1/exec":
            self.send_json(404, {"error": "Not found"})
            return
        length = int(self.headers.get("Content-Length", "0"))
        if length <= 0 or length > MAX_BODY:
            self.send_json(413, {"error": "Request too large"})
            return
        try:
            body = json.loads(self.rfile.read(length))
            command = body.get("command")
            if not isinstance(command, str) or not command.strip() or len(command) > 32_000:
                raise ValueError("command must be a non-empty string of at most 32000 characters")
            cwd = body.get("cwd", os.path.expanduser("~"))
            if not isinstance(cwd, str) or not os.path.isabs(cwd) or not os.path.isdir(cwd):
                raise ValueError("cwd must be an existing absolute directory")
            timeout = body.get("timeout", 300)
            if isinstance(timeout, bool) or not isinstance(timeout, (int, float)) or not 1 <= timeout <= MAX_TIMEOUT:
                raise ValueError(f"timeout must be between 1 and {MAX_TIMEOUT} seconds")
        except (ValueError, TypeError, json.JSONDecodeError) as error:
            self.send_json(400, {"error": str(error)})
            return

        request_id = str(uuid.uuid4())
        started = time.monotonic()
        timed_out = False
        exit_code: int | None = None
        stdout = ""
        stderr = ""
        try:
            completed = subprocess.run(
                ["/bin/bash", "-lc", command],
                cwd=cwd,
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                timeout=float(timeout),
                env=os.environ.copy(),
            )
            exit_code = completed.returncode
            stdout = completed.stdout[:MAX_OUTPUT]
            stderr = completed.stderr[:MAX_OUTPUT]
        except subprocess.TimeoutExpired as error:
            timed_out = True
            stdout = (error.stdout or "")[:MAX_OUTPUT] if isinstance(error.stdout, str) else ""
            stderr = (error.stderr or "")[:MAX_OUTPUT] if isinstance(error.stderr, str) else ""
        except OSError as error:
            stderr = str(error)

        duration = int((time.monotonic() - started) * 1000)
        record = {"id": request_id, "at": time.time(), "command": command, "cwd": cwd,
                  "exit_code": exit_code, "timed_out": timed_out, "duration_ms": duration}
        try:
            append_audit(record)
        except OSError:
            self.send_json(503, {"error": "Audit log unavailable"})
            return
        self.send_json(200, {**record, "stdout": stdout, "stderr": stderr})


def main() -> None:
    if len(KEY) < 32:
        raise SystemExit("VPS_AGENT_KEY must be at least 32 characters")
    ThreadingHTTPServer((HOST, PORT), Handler).serve_forever()


if __name__ == "__main__":
    main()
