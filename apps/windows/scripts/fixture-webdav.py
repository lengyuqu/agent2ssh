#!/usr/bin/env python3
"""Minimal loopback WebDAV fixture for Agent2SSH Windows acceptance tests.

Supports what the desktop encrypted backup client uses: Basic auth, MKCOL, PROPFIND,
PUT, GET and DELETE. /__ctl/* endpoints (no auth, loopback only) expose stored objects
and inject faults for failure-path tests. Synthetic data only; never binds non-loopback.
"""
import argparse
import base64
import json
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import time


class State:
    def __init__(self, user, password):
        self.user = user
        self.password = password
        self.lock = threading.Lock()
        self.objects = {}
        self.requests = []
        self.fault = None  # {"status": int, "methods": [..], "count": int}


def make_handler(state):
    expected = "Basic " + base64.b64encode(f"{state.user}:{state.password}".encode()).decode()

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):
            return

        def _send(self, code, body=b"", ctype="application/octet-stream"):
            if isinstance(body, str):
                body = body.encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.end_headers()
            if body:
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

        def _ctl(self):
            return self.path.startswith("/__ctl/")

        def _handle_ctl(self, method):
            if self.path == "/__ctl/state" and method == "GET":
                with state.lock:
                    data = {
                        "objects": {k: len(v) for k, v in state.objects.items()},
                        "requests": list(state.requests[-100:]),
                        "fault": state.fault,
                    }
                self._send(200, json.dumps(data), "application/json")
                return
            if self.path.startswith("/__ctl/dump"):
                path = self.path.split("path=", 1)[1] if "path=" in self.path else ""
                from urllib.parse import unquote
                path = unquote(path)
                with state.lock:
                    blob = state.objects.get(path)
                if blob is None:
                    self._send(404, b"", "application/json")
                else:
                    self._send(200, blob, "application/octet-stream")
                return
            if self.path == "/__ctl/fault" and method == "POST":
                body = self._read_body()
                try:
                    state.fault = json.loads(body.decode("utf-8")) if body else None
                except Exception:
                    state.fault = None
                self._send(200, b"{}", "application/json")
                return
            if self.path == "/__ctl/reset" and method == "POST":
                with state.lock:
                    state.objects.clear()
                    state.requests.clear()
                    state.fault = None
                self._send(200, b"{}", "application/json")
                return
            self._send(404, b"", "application/json")

        def _method(self, method):
            if self._ctl():
                self._handle_ctl(method)
                return
            body = self._read_body()
            with state.lock:
                state.requests.append([method, self.path])
            if self.headers.get("Authorization") != expected:
                self._send(401, "unauthorized", "text/plain")
                return
            with state.lock:
                fault = state.fault
                if fault and method in fault.get("methods", [method]) and fault.get("count", 1) > 0:
                    fault["count"] = fault.get("count", 1) - 1
                    status = int(fault.get("status", 500))
                    if state.fault and state.fault.get("count", 0) <= 0:
                        state.fault = None
                    self._send(status, "injected fault", "text/plain")
                    return
            if method == "MKCOL":
                self._send(201, b"")
            elif method == "PROPFIND":
                self._send(207, b"", "application/xml")
            elif method == "PUT":
                with state.lock:
                    state.objects[self.path] = body
                self._send(201, b"")
            elif method == "GET":
                with state.lock:
                    blob = state.objects.get(self.path)
                if blob is None:
                    self._send(404, b"")
                else:
                    self._send(200, blob)
            elif method == "DELETE":
                with state.lock:
                    existed = state.objects.pop(self.path, None) is not None
                self._send(204 if existed else 404, b"")
            else:
                self._send(405, b"method not allowed", "text/plain")

        def do_GET(self):
            self._method("GET")

        def do_PUT(self):
            self._method("PUT")

        def do_POST(self):
            self._method("POST")

        def do_DELETE(self):
            self._method("DELETE")

        def do_MKCOL(self):
            self._method("MKCOL")

        def do_PROPFIND(self):
            self._method("PROPFIND")

    return Handler


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--user", default="davuser")
    parser.add_argument("--password", default="davpass")
    args = parser.parse_args()
    state = State(args.user, args.password)
    server = ThreadingHTTPServer(("127.0.0.1", args.port), make_handler(state))
    print(f"READY {server.server_address[1]}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
