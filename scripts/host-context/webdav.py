#!/usr/bin/env python3
"""Loopback WebDAV and two-device fixture for dataset sync tests."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from threading import Barrier, Lock
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from uuid import uuid4

from live import Service, child_env, running
from run import memory_write, memory_selection, entry_target, profile_write

HOST = "portable"
BODY = "合成共享记忆\n\n第二行 " + uuid4().hex
OBJECT = "/test/memory.a2s"


class DAV(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def respond(self, code, data=b""):
        self.send_response(code)
        if self.path in self.server.objects and not self.server.hide_tag:
            self.send_header("ETag", self.server.objects[self.path][0])
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_MKCOL(self):
        self.respond(201)

    def do_GET(self):
        if self.server.fail_read:
            self.respond(503)
            return
        if self.server.on_read:
            fn, self.server.on_read = self.server.on_read, None
            fn()
        item = self.server.objects.get(self.path)
        if item and not self.server.hide_tag and self.headers.get("If-None-Match") == item[0]:
            self.server.not_modified += 1
            self.respond(304)
        elif item is None:
            self.respond(404)
        else:
            self.respond(200, item[1])

    def do_PUT(self):
        data = self.rfile.read(int(self.headers["Content-Length"]))
        if self.server.barrier:
            self.server.barrier.wait(timeout=10)
        with self.server.commit_lock:
            self.commit(data)

    def commit(self, data):
        old = self.server.objects.get(self.path)
        if self.server.contend:
            self.server.contend = False
            self.respond(412)
            return
        if old and self.headers.get("If-None-Match") == "*":
            self.respond(412)
            return
        tag = self.headers.get("If-Match")
        if tag and (not old or tag not in ("*", old[0])):
            self.respond(412)
            return
        self.server.writes.append((self.path, tag))
        if self.server.truncate:
            data = data[:len(data)//2]
        self.server.objects[self.path] = ('"' + uuid4().hex + '"', data)
        if self.server.on_put:
            callback, self.server.on_put = self.server.on_put, None
            callback()
        self.respond(201)


class Sync(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="a2s-sync-")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        server = ThreadingHTTPServer(("127.0.0.1", 0), DAV)
        server.objects, server.writes = {}, []
        server.hide_tag = server.contend = False
        server.on_put = None
        server.truncate = False
        server.barrier = None
        server.commit_lock = Lock()
        server.not_modified = 0
        server.fail_read = False
        server.on_read = None
        self.dav = self.enterContext(running(server))
        self.url = f"http://127.0.0.1:{server.server_port}"
        self.password = uuid4().hex
        self.target = dict(url=self.url, remote_path=OBJECT[1:], enabled=True, username="")
        self.a, self.b = self.service("a"), self.service("b")
        self.a.put_host({"name": HOST, "user": "synthetic", "host": "192.0.2.14"})
        self.a.put_host({"name": "second", "user": "other", "host": "192.0.2.14"})

    def service(self, name):
        s = Service(self.helpers / self.daemon, self.root / name)
        self.addCleanup(s.stop)
        s.start()
        return s

    def info(self, s, host=HOST):
        return s.call("/host-context/get", {"host": host})

    def patch(self, s, **fields):
        return s.call("/host-context/patch", profile_write(self.info(s), uuid4().hex, fields, HOST))

    def edit(self, s, action="create", **fields):
        return s.call("/host-context/memory/write",
                      memory_write(self.info(s)["binding"], uuid4().hex, action, HOST, **fields))

    def add(self, s, body=BODY):
        return self.edit(s, title="交接", body=body, category="文档", tags=["服务"])

    def page(self, s, **options):
        return s.call("/host-context/memory/search", memory_selection(
            self.info(s)["binding"], HOST, include_archived=True, **options))

    def order(self, s):
        return [row["entry_id"] for row in self.page(s)["entries"]]

    def read(self, s, entry, **fields):
        return s.call("/host-context/memory/read",
                      memory_selection(self.info(s)["binding"], HOST, entry_id=entry["entry_id"], **fields))
