#!/usr/bin/env python3
"""Authenticated remote command bridge. The bearer key grants root on the host."""
from __future__ import annotations

import hmac
import json
import os
import signal
import subprocess
import tempfile
import threading
import time
import uuid
from collections import deque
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
# systemd sets STATE_DIRECTORY; it is the writable home for commands.
HOME = os.environ.get("STATE_DIRECTORY") or os.path.expanduser("~")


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


def read_output(stream) -> tuple[str, bool]:
    stream.seek(0)
    data = stream.read(MAX_OUTPUT + 1)
    return data[:MAX_OUTPUT].decode("utf-8", errors="replace"), len(data) > MAX_OUTPUT


def kill_group(pgid: int) -> None:
    # sudo is needed to stop children that the command started as root.
    try:
        subprocess.run(["sudo", "-n", "kill", "-KILL", "--", f"-{pgid}"],
                       stdin=subprocess.DEVNULL, capture_output=True, timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        pass
    try:
        os.killpg(pgid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass


def run_command(command: str, cwd: str, timeout: float) -> dict[str, object]:
    env = {name: value for name, value in os.environ.items() if name != "VPS_AGENT_KEY"}
    env["HOME"] = HOME
    exit_code: int | None = None
    timed_out = False
    # Files rather than pipes: partial output survives a timeout, memory stays
    # bounded, and background processes cannot hold the request open.
    with tempfile.TemporaryFile() as out, tempfile.TemporaryFile() as err:
        try:
            process = subprocess.Popen(
                ["/bin/bash", "-lc", command], cwd=cwd, env=env,
                stdin=subprocess.DEVNULL, stdout=out, stderr=err,
                start_new_session=True,
            )
        except (OSError, ValueError) as error:
            return {"exit_code": None, "timed_out": False, "stdout": "", "stderr": str(error),
                    "stdout_truncated": False, "stderr_truncated": False}
        try:
            exit_code = process.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            timed_out = True
            kill_group(process.pid)
            try:
                process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                pass
        stdout, stdout_truncated = read_output(out)
        stderr, stderr_truncated = read_output(err)
    return {"exit_code": exit_code, "timed_out": timed_out, "stdout": stdout, "stderr": stderr,
            "stdout_truncated": stdout_truncated, "stderr_truncated": stderr_truncated}


class Handler(BaseHTTPRequestHandler):
    server_version = "VPSAgentGateway/2.0"
    timeout = 30  # drop clients that stall while sending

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
        return bool(KEY) and hmac.compare_digest(token(self).encode(), KEY.encode())

    def do_GET(self) -> None:
        if self.path == "/health":
            self.send_json(200, {"ok": True, "service": "vps-agent-gateway"})
            return
        if not self.authorized():
            self.send_json(401, {"error": "Unauthorized"})
            return
        if self.path == "/v1/audit":
            try:
                with AUDIT.open(encoding="utf-8", errors="replace") as stream:
                    lines = deque(stream, maxlen=100)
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
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            self.send_json(400, {"error": "Invalid Content-Length"})
            return
        if length > MAX_BODY:
            self.send_json(413, {"error": "Request too large"})
            return
        try:
            if length <= 0:
                raise ValueError("request body is required")
            body = json.loads(self.rfile.read(length))
            if not isinstance(body, dict):
                raise ValueError("body must be a JSON object")
            command = body.get("command")
            if not isinstance(command, str) or not command.strip() or len(command) > 32_000:
                raise ValueError("command must be a non-empty string of at most 32000 characters")
            cwd = body.get("cwd", HOME)
            if not isinstance(cwd, str) or not os.path.isabs(cwd) or not os.path.isdir(cwd):
                raise ValueError("cwd must be an existing absolute directory")
            timeout = body.get("timeout", 300)
            if isinstance(timeout, bool) or not isinstance(timeout, (int, float)) or not 1 <= timeout <= MAX_TIMEOUT:
                raise ValueError(f"timeout must be between 1 and {MAX_TIMEOUT} seconds")
        except (ValueError, TypeError) as error:
            self.send_json(400, {"error": str(error)})
            return

        request_id = str(uuid.uuid4())
        record = {"id": request_id, "at": time.time(), "event": "started",
                  "command": command, "cwd": cwd}
        try:
            append_audit(record)
        except (OSError, UnicodeError):
            self.send_json(503, {"error": "Audit log unavailable; command not run"})
            return

        started = time.monotonic()
        result = run_command(command, cwd, float(timeout))
        record.update(event="finished", exit_code=result["exit_code"], timed_out=result["timed_out"],
                      duration_ms=int((time.monotonic() - started) * 1000))
        try:
            append_audit(record)
        except OSError:
            # The command already ran. Return its result so the client does not retry it.
            record["audit_error"] = True
        self.send_json(200, {**record, **result})


def main() -> None:
    if len(KEY) < 32:
        raise SystemExit("❌ VPS_AGENT_KEY must be at least 32 characters")
    ThreadingHTTPServer((HOST, PORT), Handler).serve_forever()


if __name__ == "__main__":
    main()
