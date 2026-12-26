#!/usr/bin/env python3
"""Loopback TCP relay with per-direction byte throttling and a cut switch.

Used by the Windows managed-batch verification (F25/F29) to put a real
rate limit in front of an isolated sshd and to interrupt TCP in the middle of a
managed upload. Test-only; loopback only.

  managed-batch-relay.py --listen PORT --target PORT --control PORT \
      [--up-rate BYTES_PER_SEC] [--down-rate BYTES_PER_SEC]

Control (HTTP on 127.0.0.1:CONTROL):
  GET  /stats -> {connections, active, blocked, bytes_up, bytes_down}
  POST /cut   -> RST every active connection and refuse new ones until /open
  POST /open  -> accept new connections again
  POST /reset -> zero the byte counters
"""
import argparse
import json
import socket
import struct
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class Relay:
    def __init__(self, listen_port, target_host, target_port, up_rate, down_rate):
        self.listen_port = listen_port
        self.target = (target_host, target_port)
        self.up_rate = up_rate
        self.down_rate = down_rate
        self.lock = threading.Lock()
        self.connections = 0
        self.active = set()
        self.blocked = False
        self.bytes_up = 0
        self.bytes_down = 0

    def stats(self):
        with self.lock:
            return {
                "connections": self.connections,
                "active": len(self.active),
                "blocked": self.blocked,
                "bytes_up": self.bytes_up,
                "bytes_down": self.bytes_down,
            }

    def cut(self):
        with self.lock:
            self.blocked = True
            sockets = list(self.active)
            self.active.clear()
        for sock in sockets:
            hard_close(sock)

    def open(self):
        with self.lock:
            self.blocked = False

    def reset_counters(self):
        with self.lock:
            self.bytes_up = 0
            self.bytes_down = 0


def hard_close(sock):
    try:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
    except OSError:
        pass
    try:
        sock.shutdown(socket.SHUT_RDWR)
    except OSError:
        pass
    try:
        sock.close()
    except OSError:
        pass


def pump(relay, src, dst, direction, rate):
    """Copy until EOF. `direction` is \"up\" (client->sshd) or \"down\"."""
    try:
        while True:
            try:
                chunk = src.recv(16384)
            except socket.timeout:
                continue
            except OSError:
                break
            if not chunk:
                break
            try:
                dst.sendall(chunk)
            except OSError:
                break
            with relay.lock:
                if direction == "up":
                    relay.bytes_up += len(chunk)
                else:
                    relay.bytes_down += len(chunk)
            if rate > 0:
                time.sleep(len(chunk) / rate)
    finally:
        try:
            dst.shutdown(socket.SHUT_WR)
        except OSError:
            pass


def handle(relay, client):
    with relay.lock:
        if relay.blocked:
            accepted = False
        else:
            accepted = True
            relay.connections += 1
            relay.active.add(client)
    if not accepted:
        hard_close(client)
        return
    try:
        upstream = socket.create_connection(relay.target, timeout=10)
    except OSError:
        with relay.lock:
            relay.active.discard(client)
        hard_close(client)
        return
    upstream.settimeout(0.2)
    with relay.lock:
        relay.active.add(upstream)
    client.settimeout(0.2)
    up = threading.Thread(target=pump, args=(relay, client, upstream, "up", relay.up_rate), daemon=True)
    down = threading.Thread(target=pump, args=(relay, upstream, client, "down", relay.down_rate), daemon=True)
    up.start()
    down.start()
    up.join()
    down.join()
    with relay.lock:
        relay.active.discard(client)
        relay.active.discard(upstream)
    for sock in (client, upstream):
        try:
            sock.close()
        except OSError:
            pass


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--listen", type=int, required=True)
    parser.add_argument("--target", type=int, required=True)
    parser.add_argument("--target-host", default="127.0.0.1")
    parser.add_argument("--control", type=int, required=True)
    parser.add_argument("--up-rate", type=int, default=0)
    parser.add_argument("--down-rate", type=int, default=0)
    args = parser.parse_args()
    relay = Relay(args.listen, args.target_host, args.target, args.up_rate, args.down_rate)

    class Control(BaseHTTPRequestHandler):
        def log_message(self, fmt, *a):
            pass

        def _send(self, obj):
            data = json.dumps(obj).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            if self.path == "/stats":
                self._send(relay.stats())
            else:
                self.send_error(404)

        def do_POST(self):
            length = int(self.headers.get("Content-Length", 0) or 0)
            if length:
                self.rfile.read(length)
            if self.path == "/cut":
                relay.cut()
                self._send({"ok": True, **relay.stats()})
            elif self.path == "/open":
                relay.open()
                self._send({"ok": True, **relay.stats()})
            elif self.path == "/reset":
                relay.reset_counters()
                self._send({"ok": True, **relay.stats()})
            else:
                self.send_error(404)

    ctrl = ThreadingHTTPServer(("127.0.0.1", args.control), Control)
    ctrl.daemon_threads = True
    threading.Thread(target=ctrl.serve_forever, daemon=True).start()

    listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(("127.0.0.1", args.listen))
    listener.listen(64)
    print(f"relay ready 127.0.0.1:{args.listen} -> {args.target_host}:{args.target} "
          f"ctrl={args.control} up_rate={args.up_rate} down_rate={args.down_rate}", flush=True)
    while True:
        client, _ = listener.accept()
        threading.Thread(target=handle, args=(relay, client), daemon=True).start()


if __name__ == "__main__":
    main()
