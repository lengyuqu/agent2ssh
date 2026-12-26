"""Loopback relay for the isolated W4 fixture. Every application route goes to the real daemon."""

import collections
import http.client
import http.server
import json
import pathlib
import socket
import sys
import threading
import time
import urllib.parse


class Relay(http.server.BaseHTTPRequestHandler):
    lock = threading.Lock()
    streams = set()
    posts = collections.Counter()        # POSTs actually forwarded to the daemon
    client_posts = collections.Counter() # all POSTs arriving from the client at the relay
    interrupted = False
    drop_next = None
    fail_next = None
    delay_next = None
    read_fault = None
    dropped_at = None
    reads = []

    def log_message(self, *_args):
        pass

    def reply(self, status, body=b"", mime="application/json"):
        self.send_response(status)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        cls = type(self)
        if self.path == "/__fixture/counts":
            with self.lock:
                self.reply(200, json.dumps(self.posts).encode())
        elif self.path == "/__fixture/client-counts":
            with self.lock:
                self.reply(200, json.dumps(self.client_posts).encode())
        elif self.path in ("/__fixture/cut", "/__fixture/restore"):
            with self.lock:
                cls.interrupted = self.path.endswith("/cut")
                if cls.interrupted:
                    for upstream, downstream in self.streams:
                        for peer in (upstream, downstream):
                            try:
                                peer.shutdown(socket.SHUT_RDWR)
                            except OSError:
                                pass
            self.reply(200, b'{"ok":true}')
        elif self.path.startswith("/__fixture/arm?"):
            mode = self.path.split("?", 1)[1]
            if mode not in ("normal", "history", "transient", "unavailable"):
                self.reply(400)
                return
            with self.lock:
                cls.read_fault = mode
                cls.reads = []
                cls.drop_next = "/gate/pause"
            self.reply(200, b'{"ok":true}')
        elif self.path == "/__fixture/readback":
            with self.lock:
                data = json.dumps(dict(reads=cls.reads, client_posts=cls.client_posts, posts=cls.posts))
            self.reply(200, data.encode())
        elif self.path == "/__fixture/unblock":
            with self.lock:
                cls.read_fault = cls.dropped_at = None
            self.reply(200, b'{"ok":true}')
        elif self.path.startswith("/__fixture/drop?"):
            with self.lock:
                cls.drop_next = self.path.removeprefix("/__fixture/drop?")
            self.reply(200, b'{"ok":true}')
        elif self.path.startswith("/__fixture/fail?"):
            # /__fixture/fail?code=403&path=/gate/pause : next matching POST is refused by the
            # fixture itself (never forwarded to the daemon), verifying explicit-refusal handling.
            query = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query)
            with self.lock:
                cls.fail_next = (int(query["code"][0]), query["path"][0])
            self.reply(200, b'{"ok":true}')
        elif self.path.startswith("/__fixture/delay?"):
            # /__fixture/delay?ms=25000&path=/gate/pause : forward to daemon immediately, then
            # delay the reply so the client hits its own timeout after the daemon already applied.
            query = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query)
            with self.lock:
                cls.delay_next = (int(query["ms"][0]), query["path"][0])
            self.reply(200, b'{"ok":true}')
        else:
            fail = False
            with self.lock:
                if cls.dropped_at is not None and self.path in ("/gate", "/approvals", "/health"):
                    elapsed = time.monotonic() - cls.dropped_at
                    fail = ((cls.read_fault == "history" and self.path == "/approvals") or
                            (cls.read_fault == "transient" and self.path == "/gate" and elapsed < 0.20) or
                            (cls.read_fault == "unavailable" and self.path == "/gate"))
                    cls.reads.append(dict(path=self.path, ms=round(elapsed * 1000), injected=fail))
            if fail:
                self.reply(503, b'{"error":"fixture read unavailable"}')
                return
            self.forward()

    def do_POST(self):
        with self.lock:
            self.client_posts[self.path] += 1
        self.forward()

    def request_body(self):
        if self.headers.get("Transfer-Encoding", "").lower() != "chunked":
            return self.rfile.read(int(self.headers.get("Content-Length", "0")))
        chunks = []
        while True:
            size = int(self.rfile.readline().split(b";", 1)[0], 16)
            if size == 0:
                while self.rfile.readline().strip():
                    pass
                return b"".join(chunks)
            chunks.append(self.rfile.read(size))
            if self.rfile.read(2) != b"\r\n":
                raise ValueError("invalid chunk delimiter")

    def forward(self):
        cls = type(self)
        headers = {key: self.headers[key] for key in ("Authorization", "Content-Type", "Accept") if key in self.headers}
        body = self.request_body()
        if self.command == "POST":
            with self.lock:
                if cls.fail_next is not None and self.path == cls.fail_next[1]:
                    status, _ = cls.fail_next
                    cls.fail_next = None
                    self.reply(status, json.dumps({"error": f"fixture forced HTTP {status}", "code": "fixture_forced"}).encode())
                    return
        if self.command == "POST":
            with self.lock:
                cls.posts[self.path] += 1
        upstream = http.client.HTTPConnection("127.0.0.1", int(sys.argv[1]), timeout=45)
        is_stream = self.path == "/events/stream"
        try:
            if is_stream:
                with self.lock:
                    if self.interrupted:
                        self.reply(503)
                        return
            upstream.request(self.command, self.path, body, headers)
            response = upstream.getresponse()
            mime = response.getheader("Content-Type", "application/json")
            if is_stream and response.status == 200:
                peers = (upstream.sock, self.connection)
                with self.lock:
                    if self.interrupted:
                        self.reply(503)
                        return
                    self.streams.add(peers)
                try:
                    self.send_response(response.status)
                    self.send_header("Content-Type", mime)
                    self.end_headers()
                    while data := response.read1(4096):
                        self.wfile.write(data)
                finally:
                    with self.lock:
                        self.streams.discard(peers)
            else:
                data = response.read()
                with self.lock:
                    if self.command == "POST" and self.path == self.drop_next and 200 <= response.status < 300:
                        cls.drop_next = None
                        if cls.read_fault is not None:
                            cls.dropped_at = time.monotonic()
                        # The daemon has handled the request, but the client sees EOF.
                        return
                delay_ms = 0
                with self.lock:
                    if self.command == "POST" and cls.delay_next is not None and self.path == cls.delay_next[1]:
                        delay_ms, _ = cls.delay_next
                        cls.delay_next = None
                if delay_ms > 0:
                    threading.Event().wait(delay_ms / 1000.0)
                try:
                    self.reply(response.status, data, mime)
                except OSError:
                    self.close_connection = True
        except (OSError, http.client.HTTPException):
            self.close_connection = True
        finally:
            upstream.close()


if __name__ == "__main__":
    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Relay) as relay:
        pathlib.Path(sys.argv[2]).write_text(str(relay.server_port), encoding="ascii")
        relay.serve_forever()
