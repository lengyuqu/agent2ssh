#!/usr/bin/env python3
"""Minimal loopback Webhook receiver fixture for Agent2SSH Windows U5 acceptance tests.

Records every POST (path, lower-case headers, raw body, receipt time) and can respond with a
configured status/delay or drop the connection to exercise the daemon's delivery classification.
/__ctl/* endpoints (loopback only, no auth) expose the captured requests and change behaviour.
Synthetic data only; never binds a non-loopback address.
"""
import argparse
import hashlib
import json
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class State:
    def __init__(self):
        self.lock = threading.Lock()
        self.requests = []
        self.behavior = {"mode": "respond", "status": 204, "delay_ms": 0, "body": ""}


def make_handler(state):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):
            return

        def _send(self, code, body=b"", ctype="application/json"):
            if isinstance(body, str):
                body = body.encode("utf-8")
            self.send_response(code)
            if code != 204:
                self.send_header("Content-Type", ctype)
                self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.end_headers()
            if body and code != 204:
                self.wfile.write(body)
            self.close_connection = True

        def _read_body(self):
            length = int(self.headers.get("Content-Length") or 0)
            if length:
                return self.rfile.read(length)
            te = (self.headers.get("Transfer-Encoding") or "").lower()
            if "chunked" in te:
                chunks = []
                while True:
                    line = self.rfile.readline().strip()
                    if not line:
                        continue
                    size = int(line.split(b";")[0], 16)
                    if size == 0:
                        while self.rfile.readline() not in (b"\r\n", b"\n", b""):
                            pass
                        break
                    chunks.append(self.rfile.read(size))
                    self.rfile.read(2)
                return b"".join(chunks)
            return b""

        def _handle_ctl(self, method):
            if self.path == "/__ctl/state" and method == "GET":
                with state.lock:
                    data = {
                        "behavior": dict(state.behavior),
                        "count": len(state.requests),
                        "requests": list(state.requests),
                    }
                self._send(200, json.dumps(data))
                return
            if self.path == "/__ctl/set" and method == "POST":
                raw = self._read_body()
                try:
                    incoming = json.loads(raw.decode("utf-8") or "{}")
                except Exception:
                    self._send(400, json.dumps({"error": "invalid json"}))
                    return
                with state.lock:
                    for key in ("mode", "status", "delay_ms", "body"):
                        if key in incoming:
                            state.behavior[key] = incoming[key]
                    data = dict(state.behavior)
                self._send(200, json.dumps(data))
                return
            if self.path == "/__ctl/reset" and method == "POST":
                with state.lock:
                    state.requests.clear()
                    state.behavior = {"mode": "respond", "status": 204, "delay_ms": 0, "body": ""}
                self._send(200, json.dumps({"ok": True}))
                return
            self._send(404, json.dumps({"error": "unknown control route"}))

        def _handle(self, method):
            if self.path.startswith("/__ctl/"):
                self._handle_ctl(method)
                return
            body = self._read_body()
            headers = {k.lower(): v for k, v in self.headers.items()}
            record = {
                "method": method,
                "path": self.path,
                "headers": headers,
                "body": body.decode("utf-8", "replace"),
                "body_sha256": hashlib.sha256(body).hexdigest(),
                "received_at": time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime()) + "Z",
            }
            with state.lock:
                state.requests.append(record)
                behavior = dict(state.behavior)
            if behavior.get("mode") == "drop":
                # Accept the request, then close without a response (delivery outcome unknown).
                try:
                    self.connection.close()
                except Exception:
                    pass
                self.close_connection = True
                return
            delay_ms = int(behavior.get("delay_ms") or 0)
            if delay_ms > 0:
                time.sleep(delay_ms / 1000.0)
            status = int(behavior.get("status") or 204)
            self._send(status, behavior.get("body") or "")

        def do_POST(self):
            self._handle("POST")

        def do_GET(self):
            self._handle("GET")

        def do_PUT(self):
            self._handle("PUT")

        def do_DELETE(self):
            self._handle("DELETE")

    return Handler


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=0)
    args = parser.parse_args()
    state = State()
    server = ThreadingHTTPServer(("127.0.0.1", args.port), make_handler(state))
    server.daemon_threads = True
    print(f"READY {server.server_address[1]}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
