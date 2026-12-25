#!/usr/bin/env python3
"""M04 / F57 isolated loopback fixture for real-window Webhook verification.

Creates a throwaway HOME, an isolated AGENT2SSH_CONFIG_DIR, a high loopback
daemon port, a configurable loopback webhook receiver and a local control
endpoint. Never touches the daily config dir, real credentials or daily
services. Evidence from this fixture contains only controlled fields: event
names, delivery results, HTTP statuses, timestamps and counts. Receiver bodies,
signing secrets, target URLs and commands are never logged or written to disk.
"""
import argparse
import http.client
import http.server
import json
import os
from pathlib import Path
import signal
import socket
import socketserver
import subprocess
import sys
import threading
import time
from urllib.error import HTTPError, URLError
from urllib.parse import urlparse
from urllib.request import Request, urlopen


def reserve_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def http_json(addr, token, method, path, payload=None, timeout=20):
    data = None if payload is None else json.dumps(payload).encode()
    headers = {"Authorization": f"Bearer {token}", "Content-Type": "application/json"}
    request = Request(f"http://{addr}{path}", data=data, method=method, headers=headers)
    try:
        with urlopen(request, timeout=timeout) as response:
            raw = response.read()
            return response.status, (json.loads(raw or b"{}") if raw else {})
    except HTTPError as error:
        raw = error.read()
        try:
            return error.code, json.loads(raw or b"{}")
        except json.JSONDecodeError:
            return error.code, {"error": "non-json error"}


class LoopbackReceiver:
    """Controlled loopback receiver; only records sanitized event names."""

    def __init__(self):
        self.lock = threading.Lock()
        self.mode = "deliver"
        self.requests = []
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt, *args):
                pass

            def _reply(self, status, body=b""):
                self.send_response(status)
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Connection", "close")
                self.end_headers()
                if body:
                    self.wfile.write(body)

            def do_GET(self):
                if self.path == "/__requests":
                    with outer.lock:
                        rows = list(outer.requests)
                    self._reply(200, json.dumps(rows).encode())
                else:
                    self._reply(404)

            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                body = self.rfile.read(length) if length else b""
                if self.path == "/__mode":
                    try:
                        mode = json.loads(body).get("mode")
                    except (ValueError, AttributeError):
                        mode = None
                    if mode not in ("deliver", "reject", "drop", "hang"):
                        self._reply(400, b"{}")
                        return
                    with outer.lock:
                        outer.mode = mode
                    self._reply(200, json.dumps({"mode": mode}).encode())
                    return
                if self.path == "/__reset":
                    with outer.lock:
                        outer.requests.clear()
                    self._reply(200, b"{}")
                    return
                if self.path.startswith("/hook") or self.path.startswith("/other"):
                    event = "unknown"
                    try:
                        payload = json.loads(body or b"{}")
                        if isinstance(payload, dict) and isinstance(payload.get("event"), str):
                            raw_event = payload["event"]
                            if raw_event.replace("_", "").isalnum() and len(raw_event) <= 40:
                                event = raw_event
                    except (ValueError, UnicodeDecodeError):
                        pass
                    with outer.lock:
                        mode = outer.mode
                        outer.requests.append({
                            "at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                            "event": event,
                            "mode": mode,
                            "count": len(outer.requests) + 1,
                        })
                    if mode == "reject":
                        self._reply(503, b'{"error":"fixture receiver refused"}')
                    elif mode == "drop":
                        self.connection.close()
                    elif mode == "hang":
                        time.sleep(15)
                        self._reply(200)
                    else:
                        self._reply(200, b"{}")
                    return
                self._reply(404)

        class Server(socketserver.ThreadingTCPServer):
            allow_reuse_address = True
            daemon_threads = True

        self.server = Server(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        self.url = f"http://127.0.0.1:{self.port}/hook"
        self.alt_url = f"http://127.0.0.1:{self.port}/other"
        self.base = f"http://127.0.0.1:{self.port}"
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def snapshot(self):
        with self.lock:
            return list(self.requests), self.mode

    def close(self):
        self.server.shutdown()
        self.server.server_close()


class ForwardProxy:
    """Old-daemon proxy: removes webhook.test / webhook.status capabilities."""

    def __init__(self, upstream_addr):
        self.upstream = upstream_addr
        self.addr = f"127.0.0.1:{reserve_port()}"
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt, *args):
                pass

            def handle_any(self, method):
                parsed = urlparse(self.path)
                length = int(self.headers.get("Content-Length", "0"))
                body = self.rfile.read(length) if length else b""
                if parsed.path in ("/webhook/test", "/webhook/status"):
                    payload = b'{"error":"old daemon has no webhook test/status"}'
                    self.send_response(404)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(payload)))
                    self.send_header("Connection", "close")
                    self.end_headers()
                    self.wfile.write(payload)
                    return
                conn = http.client.HTTPConnection(outer.upstream, timeout=20)
                headers = {k: v for k, v in self.headers.items()
                           if k.lower() not in ("host", "connection", "content-length")}
                conn.request(method, self.path, body=body or None, headers=headers)
                upstream = conn.getresponse()
                data = upstream.read()
                self.send_response(upstream.status)
                for key, value in upstream.getheaders():
                    if key.lower() not in ("transfer-encoding", "connection", "content-length"):
                        self.send_header(key, value)
                self.send_header("Content-Length", str(len(data)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(data)
                conn.close()

            def do_GET(self): self.handle_any("GET")
            def do_POST(self): self.handle_any("POST")
            def do_PUT(self): self.handle_any("PUT")
            def do_DELETE(self): self.handle_any("DELETE")

        class Server(socketserver.ThreadingTCPServer):
            allow_reuse_address = True
            daemon_threads = True

        self.server = Server(("127.0.0.1", int(self.addr.split(":")[1])), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()


def sanitize_record(record):
    if not record:
        return None
    return {key: record.get(key) for key in ("kind", "event", "at", "result", "http_status", "reason")
            if key in record}


class Fixture:
    def __init__(self, app: Path, root: Path):
        self.app = app.resolve()
        self.daemon_binary = self.app / "Contents/Helpers/agent2ssh-daemon"
        self.cli_binary = self.app / "Contents/Helpers/agent2ssh"
        self.mcp_binary = self.app / "Contents/Helpers/agent2ssh-mcp"
        for binary in (self.daemon_binary, self.cli_binary, self.mcp_binary):
            if not binary.is_file():
                sys.exit(f"missing bundled binary: {binary}")
        self.root = root.resolve()
        self.root.mkdir(parents=True, exist_ok=True)
        self.root.chmod(0o700)
        self.home = self.root / "home"
        self.home.mkdir(mode=0o700)
        self.config = self.root / "config"
        self.config.mkdir(mode=0o700)
        shims = self.root / "bin"
        shims.mkdir(mode=0o700)
        stub = shims / "security"
        stub.write_text("#!/bin/sh\nexit 1\n")
        stub.chmod(0o700)
        base_env = {k: v for k, v in os.environ.items()
                    if not k.startswith(("AGENT2SSH_", "SSH_"))}
        self.env = dict(base_env)
        self.env.update(HOME=str(self.home), CFFIXED_USER_HOME=str(self.home),
                        PATH=f"{shims}:{base_env.get('PATH', os.defpath)}",
                        AGENT2SSH_AUTO_UNLOCK="0",
                        AGENT2SSH_NATIVE_CLI=str(self.cli_binary))
        self.receiver = LoopbackReceiver()
        self.daemon = None
        self.daemon_log = None
        self.proxy = None
        self.addr = f"127.0.0.1:{reserve_port()}"
        self.token = ""
        self.start_daemon(self.addr)
        self.control = self.start_control()

    def start_daemon(self, addr):
        if self.daemon is not None and self.daemon.poll() is None:
            self.daemon.terminate()
            try:
                self.daemon.wait(timeout=8)
            except subprocess.TimeoutExpired:
                self.daemon.kill()
                self.daemon.wait(timeout=5)
        self.addr = addr
        env = dict(self.env)
        env["AGENT2SSH_CONFIG_DIR"] = str(self.config)
        env["AGENT2SSH_DAEMON_ADDR"] = addr
        log_path = self.root / "daemon.log"
        self.daemon_log = log_path.open("ab")
        self.daemon = subprocess.Popen([str(self.daemon_binary)], env=env,
                                       stdout=self.daemon_log, stderr=self.daemon_log,
                                       start_new_session=True)
        deadline = time.time() + 20
        while time.time() < deadline:
            if self.daemon.poll() is not None:
                raise RuntimeError(f"daemon exited: {log_path.read_text()[-1000:]}")
            try:
                status, health = http_json(addr, "", "GET", "/health", timeout=0.5)
            except (URLError, OSError):
                time.sleep(0.05)
                continue
            if status == 200 and health.get("pid") == self.daemon.pid:
                break
            time.sleep(0.05)
        else:
            raise RuntimeError("daemon did not become healthy")
        self.token = (self.config / "daemon.token").read_text().strip()
        return health

    def health(self):
        status, health = http_json(self.addr, "", "GET", "/health")
        return status, health

    @staticmethod
    def daemon_executable(pid):
        try:
            output = subprocess.check_output(["ps", "-p", str(pid), "-o", "comm="], text=True).strip()
            return output
        except (subprocess.CalledProcessError, OSError):
            return ""

    def state(self):
        rows, mode = self.receiver.snapshot()
        status, health = self.health()
        _, config = http_json(self.addr, self.token, "GET", "/webhook/config")
        _, webhook_status = http_json(self.addr, self.token, "GET", "/webhook/status")
        return {
            "daemon_addr": self.addr,
            "health": {
                "pid": health.get("pid"),
                "config_dir": health.get("config_dir"),
                "executable": self.daemon_executable(health.get("pid")),
                "capabilities": [c for c in (health.get("capabilities") or [])
                                 if c.startswith("webhook.")],
            },
            "config_revision": config.get("revision"),
            "events": config.get("events", []),
            "configured": bool((config.get("url") or "").strip()),
            "receiver_mode": mode,
            "receiver_count": len(rows),
            "receiver_events": [r["event"] for r in rows],
            "status": {
                "revision": webhook_status.get("revision"),
                "configured": webhook_status.get("configured"),
                "last_test": sanitize_record(webhook_status.get("last_test")),
                "last_business": sanitize_record(webhook_status.get("last_business")),
            },
        }

    def start_control(self):
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt, *args):
                pass

            def _reply(self, status, payload):
                data = json.dumps(payload).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(data)

            def do_GET(self):
                if self.path == "/__state":
                    self._reply(200, outer.state())
                else:
                    self._reply(404, {"error": "not found"})

            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                body = json.loads(self.rfile.read(length) or b"{}")
                action = body.get("action")
                if action == "mode":
                    outer.receiver.mode = body["mode"]
                    self._reply(200, {"mode": outer.receiver.mode})
                elif action == "reset":
                    outer.receiver.requests.clear()
                    self._reply(200, {"reset": True})
                elif action == "reset_config":
                    status, saved = http_json(outer.addr, outer.token, "PUT", "/webhook/config",
                                              {"url": None, "events": [], "secret": None})
                    outer.receiver.requests.clear()
                    outer.receiver.mode = "deliver"
                    self._reply(status, {"revision": saved.get("revision")})
                elif action == "other_client_url":
                    status, config = http_json(outer.addr, outer.token, "GET", "/webhook/config")
                    payload = {"url": outer.receiver.alt_url,
                               "events": config.get("events", ["exec_completed"]),
                               "secret": config.get("secret")}
                    status, saved = http_json(outer.addr, outer.token, "PUT", "/webhook/config", payload)
                    self._reply(status, {"revision": saved.get("revision"), "status": status})
                elif action == "business":
                    status, result = http_json(outer.addr, outer.token, "POST", "/local-exec",
                                               {"host": "local", "command": "true", "source": "m04-fixture"})
                    self._reply(status, {"status": status, "result": "triggered" if status == 200 else "failed"})
                elif action == "old_daemon":
                    if outer.proxy is None:
                        outer.proxy = ForwardProxy(outer.addr)
                    self._reply(200, {"addr": outer.proxy.addr})
                elif action == "switch_instance":
                    health = outer.start_daemon(f"127.0.0.1:{reserve_port()}")
                    self._reply(200, {"addr": outer.addr, "pid": health.get("pid")})
                elif action == "shutdown":
                    self._reply(200, {"shutdown": True})
                    threading.Thread(target=outer.close, daemon=True).start()
                else:
                    self._reply(400, {"error": "unknown action"})

        class Server(socketserver.ThreadingTCPServer):
            allow_reuse_address = True
            daemon_threads = True

        port = reserve_port()
        self.control = Server(("127.0.0.1", port), Handler)
        self.control_addr = f"127.0.0.1:{port}"
        threading.Thread(target=self.control.serve_forever, daemon=True).start()

    def write_manifest(self):
        manifest = {
            "root": str(self.root),
            "home": str(self.home),
            "config_dir": str(self.config),
            "daemon_addr": self.addr,
            "control_addr": self.control_addr,
            "receiver_url": self.receiver.url,
            "receiver_alt_url": self.receiver.alt_url,
            "app": str(self.app),
            "daemon_binary": str(self.daemon_binary),
            "cli_binary": str(self.cli_binary),
            "mcp_binary": str(self.mcp_binary),
        }
        (self.root / "manifest.json").write_text(json.dumps(manifest, indent=2))
        return manifest

    def close(self):
        for server in (getattr(self, "control", None), getattr(self, "proxy", None),
                       getattr(self, "receiver", None)):
            if server is not None:
                try:
                    server.shutdown()
                    server.server_close()
                except Exception:
                    pass
        if self.daemon is not None and self.daemon.poll() is None:
            self.daemon.terminate()
            try:
                self.daemon.wait(timeout=8)
            except subprocess.TimeoutExpired:
                self.daemon.kill()
                self.daemon.wait(timeout=5)
        if self.daemon_log is not None:
            self.daemon_log.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", required=True)
    parser.add_argument("--root", required=True)
    args = parser.parse_args()
    app = Path(args.app).resolve()
    root = Path(args.root).resolve()
    if not app.exists():
        sys.exit(f"App not found: {app}")
    fixture = Fixture(app, root)
    manifest = fixture.write_manifest()
    print(json.dumps({"manifest": str(root / "manifest.json"),
                      "control_addr": manifest["control_addr"]}), flush=True)
    try:
        while True:
            time.sleep(0.5)
    except KeyboardInterrupt:
        pass
    finally:
        fixture.close()


if __name__ == "__main__":
    main()
