#!/usr/bin/env python3
"""Loopback fault proxy for Windows client regression tests (P3 rectification).

Sits between the WinUI client and a real local daemon. Forwards every request
verbatim (full body, chunked included), then applies a per-path rule:

  pass     forward and return the upstream response unchanged
  delay    forward upstream (side effect happens), wait `seconds`, then reply
  drop     forward upstream (side effect happens), then reset the client socket
  exact    same as drop, only when the request path equals the rule key
  respond  do not contact upstream; return status/body/content_type

Rules are longest-prefix matched, with exact keys taking priority. A rule may
filter a JSON `operation`, or set `times` to apply only to the first N matches.
The control endpoint can switch the upstream to a second daemon (instance
replacement), arm rules, read counters and reset them. Test-only; loopback only.
"""
import argparse
import hashlib
import http.client
import json
import socket
import struct
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class State:
    def __init__(self):
        self.lock = threading.Lock()
        self.requests = []
        self.rules = {}
        self.upstream = None
        self.semantic_trace = False
        self.count_terminal_frames = False

    @staticmethod
    def _normalize(spec):
        return {
            "mode": spec.get("mode", "pass"),
            "seconds": float(spec.get("seconds", 0)),
            "times": spec.get("times"),
            "used": 0,
            "method": (spec.get("method") or "").upper(),
            "operation": spec.get("operation"),
            "exact": bool(spec.get("exact", False)),
            "status": int(spec.get("status", 200)),
            "body": spec.get("body", ""),
            "content_type": spec.get("content_type", "application/json"),
        }

    def action_for(self, path, method="", operation=None):
        clean = path.split("?")[0]
        method = method.upper()
        with self.lock:
            def allowed(spec):
                return ((not spec.get("method") or spec["method"] == method) and
                        (spec["operation"] is None or spec["operation"] == operation))
            chosen = None
            if clean in self.rules and allowed(self.rules[clean]):
                chosen = self.rules[clean]
            else:
                best = None
                for prefix, spec in self.rules.items():
                    if allowed(spec) and not spec.get("exact") and clean.startswith(prefix) and (best is None or len(prefix) > len(best[0])):
                        best = (prefix, spec)
                chosen = best[1] if best else None
            if chosen is None:
                return {"mode": "pass", "seconds": 0}
            times = chosen.get("times")
            if times is not None and chosen["used"] >= times:
                return {"mode": "pass", "seconds": 0}
            chosen["used"] += 1
            return dict(chosen)

    def record(self, method, path, body_len, body_sha, action, semantic=None):
        with self.lock:
            row = {
                "method": method,
                "path": path,
                "bytes": body_len,
                "sha256": body_sha[:16],
                "mode": action.get("mode", "pass"),
                "seconds": action.get("seconds", 0),
                "upstream": self.upstream,
                "at": time.time(),
            }
            if semantic is not None:
                row["semantic"] = semantic
            self.requests.append(row)

    def set_upstream(self, host, port):
        with self.lock:
            self.upstream = (host, port)


STATE = State()


class TerminalFrameCounter:
    """Count client binary frames without unmasking or retaining their payload."""

    def __init__(self, path):
        self.path = path
        self.header = bytearray()
        self.remaining = 0
        self.binary_message = False

    def observe(self, data):
        offset = 0
        while offset < len(data):
            if self.remaining:
                skipped = min(self.remaining, len(data) - offset)
                offset += skipped
                self.remaining -= skipped
                continue

            self.header.append(data[offset])
            offset += 1
            if len(self.header) < 2:
                continue
            kind = self.header[0] & 0x0f
            length = self.header[1] & 0x7f
            size_bytes = 2 if length == 126 else 8 if length == 127 else 0
            mask_bytes = 4 if self.header[1] & 0x80 else 0
            if len(self.header) < 2 + size_bytes + mask_bytes:
                continue

            self.remaining = int.from_bytes(self.header[2:2 + size_bytes], 'big') if size_bytes else length
            if kind in (1, 2):
                self.binary_message = kind == 2
            if self.binary_message and kind in (0, 2) and self.remaining:
                STATE.record('WS', self.path, self.remaining, '', {'mode': 'pass'}, 'terminal-binary-input')
            self.header.clear()


def force_reset(handler):
    """Close the client socket with RST immediately.

    socket.close() alone is deferred while rfile/wfile still reference the fd, which
    leaves the client waiting for its own timeout instead of seeing a reset.
    """
    sock = handler.connection
    try:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
    except OSError:
        pass
    try:
        sock.shutdown(socket.SHUT_RDWR)
    except OSError:
        pass
    # BaseHTTPRequestHandler flushes its unbuffered wfile after do_POST.
    # Closing it here raises ValueError after the intended socket failure.
    try:
        handler.rfile.close()
    except OSError:
        pass
    try:
        sock.close()
    except OSError:
        pass
    handler.close_connection = True


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def handle_one_request(self):
        try:
            super().handle_one_request()
        except (ConnectionResetError, ConnectionAbortedError, BrokenPipeError):
            # A canceled read or a closed WinUI window can end a keep-alive connection.
            self.close_connection = True

    def log_message(self, fmt, *args):
        pass

    def _read_body(self):
        length = self.headers.get("Content-Length")
        if length:
            return self.rfile.read(int(length))
        if self.headers.get("Transfer-Encoding", "").lower() == "chunked":
            body = bytearray()
            while True:
                line = self.rfile.readline().strip()
                size = int(line.split(b";")[0], 16)
                if size == 0:
                    self.rfile.readline()
                    break
                body += self.rfile.read(size)
                self.rfile.readline()
            return bytes(body)
        return b""

    def _upstream_call(self, method, body):
        with STATE.lock:
            host, port = STATE.upstream
        conn = http.client.HTTPConnection(host, port, timeout=180)
        headers = {
            k: v for k, v in self.headers.items()
            if k.lower() not in ("host", "content-length", "transfer-encoding", "connection")
        }
        conn.request(method, self.path, body=body, headers=headers)
        resp = conn.getresponse()
        payload = resp.read()
        status = resp.status
        reason = resp.reason
        resp_headers = resp.getheaders()
        conn.close()
        return status, reason, resp_headers, payload

    def _tunnel_stream(self):
        """Pass an SSE stream through without buffering its whole body."""
        with STATE.lock:
            host, port = STATE.upstream
        upstream = socket.create_connection((host, port), timeout=15)
        upstream.settimeout(None)
        try:
            lines = [f"{self.command} {self.path} HTTP/1.1\r\n"]
            for key, value in self.headers.items():
                if key.lower() == "host":
                    value = f"{host}:{port}"
                lines.append(f"{key}: {value}\r\n")
            lines.append("\r\n")
            upstream.sendall("".join(lines).encode("latin-1"))
            buffer = b""
            while b"\r\n\r\n" not in buffer:
                chunk = upstream.recv(4096)
                if not chunk:
                    break
                buffer += chunk
            header, _, rest = buffer.partition(b"\r\n\r\n")
            self.connection.sendall(header + b"\r\n\r\n")
            if rest:
                self.connection.sendall(rest)
            if b" 200 " not in header.split(b"\r\n", 1)[0] + b" ":
                return
            try:
                while True:
                    data = upstream.recv(65536)
                    if not data:
                        break
                    self.connection.sendall(data)
            except OSError:
                pass
        finally:
            try:
                upstream.close()
            except OSError:
                pass
        self.close_connection = True

    def _tunnel_websocket(self):
        with STATE.lock:
            host, port = STATE.upstream
        upstream = socket.create_connection((host, port), timeout=15)
        upstream.settimeout(None)
        lines = [f"{self.command} {self.path} HTTP/1.1\r\n"]
        for key, value in self.headers.items():
            if key.lower() == "host":
                value = f"{host}:{port}"
            lines.append(f"{key}: {value}\r\n")
        lines.append("\r\n")
        upstream.sendall("".join(lines).encode("latin-1"))
        buffer = b""
        while b"\r\n\r\n" not in buffer:
            chunk = upstream.recv(4096)
            if not chunk:
                break
            buffer += chunk
        header, _, rest = buffer.partition(b"\r\n\r\n")
        self.connection.sendall(header + b"\r\n\r\n")
        if rest:
            self.connection.sendall(rest)
        if b" 101 " not in header.split(b"\r\n", 1)[0] + b" ":
            try:
                upstream.close()
            except OSError:
                pass
            return

        path = self.path.split("?", 1)[0]
        counter = TerminalFrameCounter(path) if STATE.count_terminal_frames and path.endswith('/terminal') else None

        def pipe(src, dst, observer=None):
            try:
                while True:
                    data = src.recv(65536)
                    if not data:
                        break
                    dst.sendall(data)
                    if observer is not None:
                        observer.observe(data)
            except OSError:
                pass
            try:
                dst.shutdown(socket.SHUT_WR)
            except OSError:
                pass

        client = self.connection
        thread = threading.Thread(target=pipe, args=(client, upstream, counter), daemon=True)
        thread.start()
        pipe(upstream, client)
        thread.join(timeout=5)
        try:
            upstream.close()
        except OSError:
            pass
        self.close_connection = True

    def _handle(self, method):
        if (self.headers.get("Upgrade") or "").lower() == "websocket":
            if STATE.semantic_trace:
                STATE.record(method, self.path.split("?")[0], 0, "", {"mode": "pass"}, "websocket")
            try:
                self._tunnel_websocket()
            except OSError:
                pass
            return
        body = self._read_body()
        operation = None
        if method == "POST" and self.path.startswith("/sftp/terminal/"):
            try:
                operation = json.loads(body).get("operation")
            except (ValueError, AttributeError):
                pass
        action = STATE.action_for(self.path, method, operation)
        mode = action.get("mode", "pass")
        digest = hashlib.sha256(body).hexdigest()
        semantic = None
        if STATE.semantic_trace and method == "POST" and self.path.startswith("/sftp/terminal/"):
            if self.path.split("?")[0].endswith("/advanced") and operation in (
                "stat", "search", "readlink", "resolve", "prepare_chmod", "commit_chmod"
            ):
                semantic = operation
            else:
                semantic = operation if operation in ("list", "read") else "mutation"
        if STATE.semantic_trace and method == "POST" and self.path.split("?")[0] == "/snippets/run":
            try:
                semantic = "snippet-preview" if json.loads(body).get("preview") is True else "snippet-execute"
            except (ValueError, AttributeError):
                semantic = "snippet-invalid"
        if mode == "pass" and self.path.split("?")[0] == "/events/stream":
            if STATE.semantic_trace:
                semantic = {"client_port": self.client_address[1]}
            STATE.record(method, self.path, len(body), digest, action, semantic)
            try:
                self._tunnel_stream()
            except OSError:
                pass
            return
        try:
            if mode == "respond":
                STATE.record(method, self.path, len(body), digest, action, semantic)
                payload = str(action.get("body", "")).encode("utf-8")
                self.send_response(int(action.get("status", 200)))
                self.send_header("Content-Type", str(action.get("content_type", "application/json")))
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                return
            if mode in ("drop", "exact"):
                self._upstream_call(method, body)
                STATE.record(method, self.path, len(body), digest, action, semantic)
                force_reset(self)
                return
            status, reason, headers, payload = self._upstream_call(method, body)
            STATE.record(method, self.path, len(body), digest, action, semantic)
            if mode == "delay":
                seconds = float(action.get("seconds", 1))
                end = time.time() + seconds
                while time.time() < end:
                    time.sleep(min(0.2, max(0, end - time.time())))
            self.send_response(status, reason)
            for key, value in headers:
                if key.lower() in ("transfer-encoding", "connection", "content-length"):
                    continue
                self.send_header(key, value)
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            try:
                self.wfile.write(payload)
            except (BrokenPipeError, ConnectionResetError, OSError):
                pass
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as error:  # noqa: BLE001 - fixture diagnostics are returned to the test
            try:
                self.send_error(502, f"fixture-proxy upstream error: {error!r}")
            except Exception:
                pass

    def do_GET(self):
        self._handle("GET")

    def do_POST(self):
        self._handle("POST")

    def do_PUT(self):
        self._handle("PUT")

    def do_DELETE(self):
        self._handle("DELETE")

    def do_PATCH(self):
        self._handle("PATCH")

    def do_HEAD(self):
        self._handle("HEAD")


class Server(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--listen", type=int, required=True)
    parser.add_argument("--upstream", required=True, help="host:port of the real daemon")
    parser.add_argument("--control", type=int, required=True)
    parser.add_argument("--semantic-trace", action="store_true",
                        help="identify file reads, snippet previews and WebSocket opens without retaining request bodies")
    parser.add_argument("--count-terminal-frames", action="store_true",
                        help="count forwarded client terminal binary frames without retaining input bytes")
    args = parser.parse_args()
    STATE.semantic_trace = args.semantic_trace
    STATE.count_terminal_frames = args.count_terminal_frames
    host, port = args.upstream.rsplit(":", 1)
    STATE.set_upstream(host, int(port))

    class Control(BaseHTTPRequestHandler):
        def log_message(self, fmt, *args):
            pass

        def _send(self, obj, status=200):
            data = json.dumps(obj).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            if self.path == "/stats":
                with STATE.lock:
                    self._send({"requests": STATE.requests})
            else:
                self._send({"error": "unknown"}, 404)

        def do_POST(self):
            length = int(self.headers.get("Content-Length", 0))
            try:
                body = json.loads(self.rfile.read(length) or b"{}")
            except Exception:
                self._send({"error": "bad json"}, 400)
                return
            op = body.get("op")
            if op == "set":
                with STATE.lock:
                    for key, spec in body.get("rules", {}).items():
                        STATE.rules[key] = State._normalize(spec)
                self._send({"ok": True, "rules": STATE.rules})
            elif op == "clear":
                with STATE.lock:
                    STATE.rules.clear()
                self._send({"ok": True})
            elif op == "reset":
                with STATE.lock:
                    STATE.requests.clear()
                    if body.get("rules", True):
                        STATE.rules.clear()
                self._send({"ok": True})
            elif op == "upstream":
                host, port = body["upstream"].rsplit(":", 1)
                STATE.set_upstream(host, int(port))
                self._send({"ok": True, "upstream": body["upstream"]})
            elif op == "stats":
                with STATE.lock:
                    self._send({"requests": STATE.requests, "rules": STATE.rules})
            else:
                self._send({"error": "unknown op"}, 400)

    ctrl = ThreadingHTTPServer(("127.0.0.1", args.control), Control)
    ctrl.daemon_threads = True
    threading.Thread(target=ctrl.serve_forever, daemon=True).start()
    server = Server(("127.0.0.1", args.listen), Handler)
    print(f"fixture-proxy ready 127.0.0.1:{args.listen} -> {args.upstream} ctrl={args.control}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
