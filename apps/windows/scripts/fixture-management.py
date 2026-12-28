"""Loopback-only SSH authentication and proxy fixtures for WinUI management tests."""

import base64
import json
import logging
import selectors
import socket
import socketserver
import struct
import sys
import threading
import time

import paramiko

logging.getLogger("paramiko").setLevel(logging.CRITICAL)


class Interactive(paramiko.ServerInterface):
    def __init__(self):
        self.stage = 0
        self.shell = threading.Event()

    def get_allowed_auths(self, username):
        return "password" if username == "fixture-password" else "keyboard-interactive"

    def check_auth_password(self, username, password):
        if username == "fixture-password" and password == "fixture-saved-pass":
            return paramiko.AUTH_SUCCESSFUL
        return paramiko.AUTH_FAILED

    def check_auth_interactive(self, username, submethods):
        if username != "fixture-2fa":
            return paramiko.AUTH_FAILED
        return paramiko.InteractiveQuery("WinUI test", "", ("Fixture password:", False))

    def check_auth_interactive_response(self, responses):
        if self.stage == 0 and responses == ["fixture-auth-pass"]:
            self.stage = 1
            return paramiko.InteractiveQuery("WinUI test", "",
                                             ("Fixture code:", False), ("Fixture backup:", False))
        if self.stage == 1 and responses == ["fixture-code", "fixture-backup"]:
            return paramiko.AUTH_SUCCESSFUL
        return paramiko.AUTH_FAILED

    def check_channel_request(self, kind, chanid):
        return paramiko.OPEN_SUCCEEDED if kind == "session" else paramiko.OPEN_FAILED_ADMINISTRATIVELY_PROHIBITED

    def check_channel_pty_request(self, *args):
        return True

    def check_channel_shell_request(self, channel):
        self.shell.set()
        return True


class SshHandler(socketserver.BaseRequestHandler):
    def handle(self):
        with paramiko.Transport(self.request) as transport:
            transport.add_server_key(self.server.key)
            auth = Interactive()
            transport.start_server(server=auth)
            channel = transport.accept(40)
            if channel and auth.shell.wait(5):
                channel.sendall(b"WinUI SSH authentication succeeded\r\n")
                while transport.is_active() and not channel.closed:
                    time.sleep(.05)


class ProxyHandler(socketserver.StreamRequestHandler):
    def handle(self):
        self.request.settimeout(8)
        first = self.rfile.read(1)
        if first == b"\x05":
            target = self.socks()
            success = b"\x05\x00\x00\x01" + b"\x00" * 6
        elif first == b"C":
            target = self.http(first)
            success = b"HTTP/1.1 200 Connection established\r\n\r\n"
        else:
            return
        if target != f"127.0.0.1:{self.server.ssh_port}":
            return
        with socket.create_connection(("127.0.0.1", self.server.ssh_port), timeout=5) as peer:
            self.request.sendall(success)
            with selectors.DefaultSelector() as watcher:
                watcher.register(self.request, selectors.EVENT_READ, peer)
                watcher.register(peer, selectors.EVENT_READ, self.request)
                while True:
                    for selection, _ in watcher.select():
                        data = selection.fileobj.recv(8192)
                        if not data:
                            return
                        selection.data.sendall(data)

    def http(self, first):
        line = first + self.rfile.readline(4096)
        headers = {}
        while header := self.rfile.readline(4096).strip():
            name, value = header.split(b":", 1)
            headers[name.lower()] = value.strip()
        expected = b"Basic " + base64.b64encode(b"fixture:fixture-proxy-pass")
        if headers.get(b"proxy-authorization") != expected or not line.startswith(b"CONNECT "):
            self.request.sendall(b"HTTP/1.1 407 Proxy Authentication Required\r\n\r\n")
            return None
        return line.split()[1].decode("ascii")

    def socks(self):
        methods = self.rfile.read(self.rfile.read(1)[0])
        if b"\x02" not in methods:
            self.request.sendall(b"\x05\xff")
            return None
        self.request.sendall(b"\x05\x02")
        if self.rfile.read(1) != b"\x01":
            return None
        username = self.rfile.read(self.rfile.read(1)[0])
        password = self.rfile.read(self.rfile.read(1)[0])
        if (username, password) != (b"fixture", b"fixture-proxy-pass"):
            self.request.sendall(b"\x01\x01")
            return None
        self.request.sendall(b"\x01\x00")
        header = self.rfile.read(4)
        if header == b"\x05\x01\x00\x01":
            host = socket.inet_ntoa(self.rfile.read(4))
        elif header == b"\x05\x01\x00\x03":
            host = self.rfile.read(self.rfile.read(1)[0]).decode("ascii")
        else:
            return None
        port, = struct.unpack("!H", self.rfile.read(2))
        return f"{host}:{port}"


class FixtureServer(socketserver.ThreadingTCPServer):
    daemon_threads = True

    def handle_error(self, request, client_address):
        # A fingerprint probe closes before requesting authentication.
        pass


if __name__ == "__main__":
    with (FixtureServer(("127.0.0.1", 0), SshHandler) as ssh,
          FixtureServer(("127.0.0.1", 0), ProxyHandler) as proxy):
        ssh.key = paramiko.RSAKey.generate(2048)
        proxy.ssh_port = int(sys.argv[1])
        for server in (ssh, proxy):
            threading.Thread(target=server.serve_forever, daemon=True).start()
        print(json.dumps({"promptPort": ssh.server_address[1], "proxyPort": proxy.server_address[1]}), flush=True)
        sys.stdin.readline()
        for server in (ssh, proxy):
            server.shutdown()
