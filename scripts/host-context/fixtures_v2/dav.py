"""Thread-safe loopback DAV with path-specific failures and an independent write journal."""
from collections import Counter
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Lock


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, status, body=b"", tag=None):
        self.server.events[self.command, self.path, status] += 1
        self.send_response(status)
        if tag is not None:
            self.send_header("ETag", tag)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if body:
            try:
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                # Clients reject oversized bodies as soon as the headers arrive.
                if len(body) <= 20 * 1024 * 1024:
                    raise

    def do_MKCOL(self):
        with self.server.lock:
            self.reply(201)

    def do_PROPFIND(self):
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        with self.server.lock:
            if self.headers.get("Depth") != "1" or not self.path.endswith("/backups/"):
                self.reply(403)
                return
            paths = sorted(path for path in self.server.objects if path.startswith(self.path))
            entries = "".join(f"<D:response><D:href>{path}</D:href></D:response>" for path in paths)
            self.reply(207, f'<D:multistatus xmlns:D="DAV:">{entries}</D:multistatus>'.encode())

    def do_DELETE(self):
        with self.server.lock:
            if "/.a2ssh-v2-probe-" not in self.path:
                self.reply(403)
                return
            self.server.objects.pop(self.path, None)
            self.reply(204)

    def do_GET(self):
        with self.server.lock:
            fault = self.server.read_errors.get(self.path)
            if fault:
                self.reply(fault)
                return
            item = self.server.objects.get(self.path)
            if item is None:
                self.reply(404)
                return
            tag, body = item
            mode = self.server.validators.get(self.path, "strong")
            if mode == "missing":
                tag = None
            elif mode == "weak":
                tag = "W/" + tag
            if tag is not None and self.headers.get("If-None-Match") == tag:
                self.reply(304, tag=tag)
            else:
                self.reply(200, body, tag)

    def do_PUT(self):
        data = self.rfile.read(int(self.headers["Content-Length"]))
        with self.server.lock:
            s = self.server
            s.attempts[self.path] += 1
            old = s.objects.get(self.path)
            match = self.headers.get("If-Match")
            absent = self.headers.get("If-None-Match") == "*"
            invalid = (absent and old is not None) or (match and (old is None or match != old[0]))
            if invalid and not s.ignore_conditions:
                self.reply(412)
                return
            mode = s.next_put.pop(self.path, None)
            if mode == "late-precondition":
                self.reply(412)
                return
            if mode == "short":
                data = data[:len(data) // 2]
            tag = s.replace(self.path, data)
            s.commits[self.path] += 1
            if mode == "lose":
                s.read_errors[self.path] = 503
                s.events[self.command, self.path, "connection_closed"] += 1
                self.close_connection = True
                return
            self.reply(201, tag=tag)


class Dav(ThreadingHTTPServer):
    def __init__(self):
        super().__init__(("127.0.0.1", 0), Handler)
        self.objects = {}
        self.events = Counter()
        self.attempts = Counter()
        self.commits = Counter()
        self.validators = {}
        self.read_errors = {}
        self.next_put = {}
        self.ignore_conditions = False
        self.lock = Lock()
        self.generation = 0

    @property
    def url(self):
        return f"http://127.0.0.1:{self.server_port}/"

    def replace(self, path, data):
        # Used under the handler lock or while the fixture is idle.
        self.generation += 1
        tag = f'"r{self.generation}"'
        self.objects[path] = tag, data
        return tag

    def fingerprint(self, path):
        item = self.objects.get(path)
        if item is None:
            return None
        return item[0], sha256(item[1]).digest()
