#!/usr/bin/env python3
"""Round-trip the actual desktop and CLI WebDAV protocols on loopback only."""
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
        self.assertIn("webdav.host_context.v1", s.health["capabilities"])
        return s

    def configure(self, service):
        service.call("/secrets/unlock", {"intent": "initialize", "password": uuid4().hex})
        service.call("/webdav/config", {**self.target, "sync_password": self.password}, method="PUT")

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

    def sync(self, s, expected=200):
        result = s.call("/webdav/push", {"expected_target": self.target, "sync_context": True}, expected=expected)
        if expected == 200:
            self.assertTrue(result["last_success"])
        else:
            self.assertEqual(result["code"], "webdav_sync_conflict")
        return result

    def pair(self):
        for s in self.a, self.b:
            self.configure(s)
        first = self.add(self.a)
        self.a.call("/webdav/push", {"expected_target": self.target})
        self.b.call("/webdav/restore", {"expected_target": self.target})
        self.assertEqual(self.read(self.b, first)["body"], BODY)
        return first

    def test_manual_backup_download_restore_and_undo(self):
        for s in self.a, self.b:
            self.configure(s)
        first = self.add(self.a)
        update = self.edit(self.a, "replace", **entry_target(first), title="新版", body="current")
        self.edit(self.a, "archive", **entry_target(update))
        pinned = self.add(self.a, "pin")
        self.a.call("/desktop/host-context/memory/pin", {
            "host": HOST, "binding": self.info(self.a)["binding"], **entry_target(pinned),
            "request_id": "private-request", "pinned": True}, desktop=True)
        self.patch(self.a, sudo="available", su="unavailable")
        self.a.call("/webdav/push", {"expected_target": self.target})
        self.assertNotIn(BODY.encode(), self.dav.objects[OBJECT][1])
        self.b.put_host({"name": HOST, "user": "old", "host": "192.0.2.20"})
        local = self.add(self.b, "previous")
        before = self.info(self.b)
        vault = (self.b.directory / "secrets.enc").read_bytes()
        download = self.b.call("/webdav/pull", {"expected_target": self.target})
        self.assertIn("host-context.v1.json", download["comparison"]["changed"])
        self.assertEqual(download["comparison"]["memories"], 3)
        self.assertNotIn("previous", json.dumps(download["comparison"]))
        self.assertNotIn("private-request", json.dumps(download["comparison"]))
        self.assertEqual(self.info(self.b), before)
        self.dav.objects.clear()
        result = self.b.call("/webdav/restore", {"download_id": download["id"]})
        after = self.info(self.b)
        self.assertNotEqual(after["binding"], before["binding"])
        self.assertNotEqual(after["binding"], self.info(self.a)["binding"])
        self.assertEqual(after["profile"], self.info(self.a)["profile"])
        self.assertEqual(self.info(self.b, "second")["memory"]["count"], 0)
        self.assertEqual(after["memory"]["count"], 1)
        self.assertTrue(self.read(self.b, first)["archived"])
        self.assertEqual(self.read(self.b, first, revision=first["revision"])["body"], BODY)
        self.assertTrue(self.read(self.b, pinned)["pinned"])
        self.assertNotIn("private-request", (self.b.directory/"host_context/memory-v1.json").read_text())
        self.assertEqual(vault, (self.b.directory/"secrets.enc").read_bytes())
        self.b.stop()
        self.b.start()
        self.assertEqual(self.info(self.b), after)
        self.b.call(f"/config/snapshots/{result['backup_id']}/restore", {})
        self.assertEqual(self.read(self.b, local)["body"], "previous")
        self.assertEqual(self.info(self.b)["profile"], before["profile"])

    def test_restore_preserves_memory_order_and_pages(self):
        items = [self.add(self.a, str(i)) for i in range(4)]
        self.edit(self.a, "archive", **entry_target(items[1]))
        # Give the fixture a known non-UUID order regardless of random IDs.
        self.a.stop()
        path = self.a.directory / "host_context/memory-v1.json"
        state = json.loads(path.read_text())
        entries, = state["connections"].values()
        entries.sort(key=lambda entry: entry["id"], reverse=True)
        path.write_text(json.dumps(state))
        self.a.start()
        for s in self.a, self.b:
            self.configure(s)
        expected = self.order(self.a)
        self.assertEqual(expected, sorted(item["entry_id"] for item in items))
        self.a.call("/webdav/push", {"expected_target": self.target})
        self.b.call("/webdav/restore", {"expected_target": self.target})
        self.assertEqual(self.order(self.b), expected)
        page = self.page(self.b, limit=2)
        tail = self.page(self.b, limit=2, cursor=page["next_cursor"])
        self.assertEqual([e["entry_id"] for e in page["entries"] + tail["entries"]], expected)
        self.patch(self.a, sudo="available")
        self.sync(self.a)
        self.sync(self.b)
        self.assertEqual(self.order(self.b), expected)

    def test_concurrent_appends_follow_publication_order(self):
        first = self.pair()
        left = [self.add(self.a, str(i)) for i in range(2)]
        right = [self.add(self.b, str(i)) for i in range(2)]
        stable = self.page(self.a, limit=1)["next_cursor"]
        cursor = self.page(self.b, limit=1)["next_cursor"]
        self.assertEqual(self.sync(self.a)["sync_effect"], "uploaded")
        self.assertEqual(self.sync(self.b)["sync_effect"], "merged")
        self.assertEqual(self.sync(self.a)["sync_effect"], "received")
        expected = [e["entry_id"] for e in reversed([first, *left, *right])]
        for s in self.a, self.b:
            self.assertEqual(self.order(s), expected)
        # A only appended. B's old offset now falls inside a different sequence.
        tail = self.page(self.a, limit=1, cursor=stable)
        self.assertEqual(tail["entries"][0]["entry_id"], left[0]["entry_id"])
        rejected = self.b.call("/host-context/memory/search", memory_selection(
            self.info(self.b)["binding"], HOST, include_archived=True, limit=1,
            cursor=cursor), expected=400)
        self.assertEqual(rejected["error"]["code"], "invalid_request")
        writes = len(self.dav.writes)
        self.assertEqual(self.sync(self.b)["sync_effect"], "unchanged")
        self.assertEqual(self.sync(self.a)["sync_effect"], "unchanged")
        self.assertEqual(len(self.dav.writes), writes)

    def test_history_cursor_after_remote_insert(self):
        self.pair()
        self.add(self.a, "published")
        right = self.add(self.b, "unpublished")
        self.edit(self.b, "replace", **entry_target(right), title="edited", body="revision")
        payload = memory_selection(self.info(self.b)["binding"], HOST, entry_id=right["entry_id"], limit=1)
        route = "/host-context/memory/history"
        page = self.b.call(route, payload)
        self.sync(self.a)
        self.sync(self.b)
        stale = self.b.call(route, dict(payload, cursor=page["next_cursor"]), expected=400)
        self.assertEqual(stale["error"]["code"], "invalid_request")
        fresh = self.b.call(route, payload)
        self.assertEqual(fresh["revisions"], page["revisions"])
        tail = self.b.call(route, dict(payload, cursor=fresh["next_cursor"]))
        self.assertEqual(len(tail["revisions"]), 1)

    def test_merge_and_conflict(self):
        item = self.pair()
        self.patch(self.a, sudo="available")
        self.patch(self.b, su="unavailable")
        left, right = self.add(self.a, "left"), self.add(self.b, "right")
        self.sync(self.a)
        self.sync(self.b)
        self.assertEqual(self.read(self.b, left)["body"], "left")
        self.sync(self.a)
        self.assertEqual(self.read(self.a, right)["body"], "right")
        self.assertEqual(self.info(self.a)["profile"], self.info(self.b)["profile"])
        self.assertEqual(self.info(self.a)["profile"]["su"], "unavailable")
        self.assertEqual(self.info(self.a)["profile"]["sudo"], "available")
        self.assertTrue(self.dav.writes[1][1])
        for s, body in [(self.a,"winner"), (self.b,"draft")]:
            self.edit(s,"replace", **entry_target(item), title="交接", body=body)
        self.sync(self.a)
        saved = self.dav.objects[OBJECT]
        self.sync(self.b, 409)
        self.assertEqual(self.read(self.b, item)["body"], "draft")
        self.assertEqual(self.dav.objects[OBJECT], saved)

    def test_remote_race_and_local_edit_during_upload(self):
        first = self.pair()
        self.patch(self.a, su="available")
        self.dav.contend = True
        old = self.dav.objects[OBJECT]
        self.sync(self.a, 409)
        self.assertEqual(old, self.dav.objects[OBJECT])
        self.sync(self.a)
        self.add(self.b,"local upload")
        self.dav.on_put = lambda: self.patch(self.b, sudo="unavailable")
        self.sync(self.b, 409)
        self.assertEqual(self.info(self.b)["profile"]["sudo"], "unavailable")
        self.sync(self.b)
        self.assertEqual(self.info(self.b)["profile"]["su"], "available")
        self.assertEqual(self.read(self.b, first)["body"], BODY)

    def test_poll_does_not_rewrite_and_missing_etag_is_rechecked(self):
        self.pair()
        before = len(self.dav.writes)
        self.assertEqual(self.sync(self.b)["last_action"], "sync")
        self.assertEqual(len(self.dav.writes), before)
        self.assertEqual(self.sync(self.b)["last_action"], "sync")
        self.assertEqual(self.dav.not_modified, 1)
        self.dav.hide_tag = True
        new = self.add(self.a, "offline peer")
        self.sync(self.a)
        self.assertEqual(self.dav.writes[-1], (OBJECT, "*"))
        self.assertEqual(self.sync(self.b)["last_action"], "sync")
        self.assertEqual(self.read(self.b, new)["body"], "offline peer")
        self.assertEqual(len(self.dav.writes), before + 1)

    def test_first_auto_backup_conflicting_profile_and_changed_account(self):
        for service in (self.a, self.b):
            self.configure(service)
        self.add(self.a)
        self.sync(self.a)
        self.b.call("/webdav/restore", {"expected_target":self.target})
        self.patch(self.a, sudo="available")
        self.patch(self.b, sudo="unavailable")
        self.sync(self.a)
        prior = self.dav.objects[OBJECT]
        self.sync(self.b,409)
        self.assertEqual(prior, self.dav.objects[OBJECT])
        self.assertEqual(self.info(self.b)["profile"]["sudo"],"unavailable")
        self.b.put_host({"name":HOST,"host":"192.0.2.14","user":"replacement"},original=HOST)
        self.sync(self.b,409)
        self.assertEqual(self.info(self.b)["memory"]["count"],0)
        self.assertEqual(self.dav.objects[OBJECT],prior)

    def test_two_clients_racing_to_publish_the_same_etag(self):
        self.pair()
        left = self.add(self.a, "first peer")
        right = self.add(self.b, "second peer")
        self.dav.barrier = Barrier(2)

        def upload(s):
            from live import request
            return request(s.port, "/webdav/push", token=s.token,
                           body={"expected_target": self.target, "sync_context": True})

        with ThreadPoolExecutor(max_workers=2) as pool:
            replies = list(pool.map(upload, [self.a, self.b]))
        self.dav.barrier = None
        self.assertEqual(sorted(code for code, _ in replies), [200, 409])
        rejected = next(data for code, data in replies if code == 409)
        self.assertEqual(rejected["code"], "webdav_sync_conflict")
        self.assertEqual(len(self.dav.writes), 2)
        # The next check merges the losing edit without overwriting the winner.
        for peer in (self.a, self.b, self.a):
            self.sync(peer)
        for peer in (self.a, self.b):
            self.assertEqual(self.read(peer, left)["body"], "first peer")
            self.assertEqual(self.read(peer, right)["body"], "second peer")

    def test_offline_preflight_and_edit_during_restore(self):
        self.pair()
        self.dav.fail_read = True
        before = len(self.dav.writes)
        result = self.a.call("/webdav/push", {"expected_target": self.target, "sync_context": True}, expected=424)
        self.assertEqual(result["code"], "webdav_check_failed")
        self.assertEqual(len(self.dav.writes), before)
        self.dav.fail_read = False
        self.sync(self.a)
        self.dav.on_read = lambda: self.patch(self.b, su="unavailable")
        changed = self.b.call("/webdav/restore", {"expected_target": self.target}, expected=409)
        self.assertEqual(changed["code"], "webdav_sync_conflict")
        self.assertEqual(self.info(self.b)["profile"]["su"], "unavailable")
        self.assertEqual(self.b.call("/webdav/config")["status"]["sync_state"],"diverged")

    def test_short_write_never_advances_the_baseline(self):
        self.pair()
        anchor = self.a.directory / "webdav_context_base.json"
        prior = anchor.read_bytes()
        self.dav.truncate = True
        self.patch(self.a, su="available")
        error = self.a.call("/webdav/push", {"expected_target": self.target, "sync_context": True}, expected=502)
        self.assertIn("verification failed", str(error))
        self.assertEqual(anchor.read_bytes(), prior)
        self.assertEqual(self.a.call("/webdav/config")["status"]["sync_state"],"local_ahead")
        self.assertEqual(self.info(self.a)["profile"]["su"], "available")

    def test_empty_or_recreated_collection_cannot_replace_remote_notes(self):
        self.pair()
        before = self.dav.objects[OBJECT]
        self.a.call(f"/hosts/{HOST}", method="DELETE")
        self.sync(self.a,409)
        self.a.put_host({"name":HOST,"user":"synthetic","host":"192.0.2.14"})
        self.assertEqual(self.info(self.a)["memory"]["count"], 0)
        self.sync(self.a,409)
        self.assertEqual(self.dav.objects[OBJECT], before)

    def test_cli_versioned_backup(self):
        def cli(s, action, *, short_write=False):
            result = subprocess.run([self.helpers/self.cli, "webdav", action, "--url", self.url, "--json"],
                env=child_env(s.directory, s.port, AGENT2SSH_ALLOW_HTTP_WEBDAV="1", AGENT2SSH_SYNC_PASSWORD=self.password),
                capture_output=True, text=True, timeout=45)
            if short_write:
                self.assertNotEqual(result.returncode,0)
                self.assertIn("upload verification failed", result.stdout+result.stderr)
                self.assertEqual(json.loads(result.stdout)["error"]["code"], "webdav_upload_verification_failed")
                self.assertNotIn(self.url, result.stdout + result.stderr)
                self.assertNotIn(self.password, result.stdout + result.stderr)
                return
            self.assertEqual(result.returncode, 0, result.stdout[:400]+result.stderr[:400])
            return json.loads(result.stdout)
        item = self.add(self.a)
        self.patch(self.a, sudo="available")
        pushed = cli(self.a, "push")
        self.assertIn("host-context.v1.json", [f["path"] for f in pushed["files"]])
        for _, data in self.dav.objects.values():
            self.assertNotIn(BODY.encode(), data)
        marker = self.dav.objects["/sync_version.json"]
        self.dav.truncate = True
        cli(self.a, "push", short_write=True)
        self.dav.truncate = False
        self.assertEqual(marker, self.dav.objects["/sync_version.json"])
        cli(self.b, "pull")
        self.assertEqual(self.read(self.b, item)["body"], BODY)
        self.assertEqual(cli(self.b, "status")["state"], "in_sync")
        self.patch(self.b, su="available")
        self.assertEqual(cli(self.b, "status")["state"], "local_ahead")
        cli(self.b,"push")
        cli(self.a,"pull")
        self.assertEqual(self.info(self.a)["profile"]["su"], "available")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--helpers", type=Path, required=True)
    args, rest = parser.parse_known_args()
    Sync.helpers = args.helpers.resolve()
    suffix = ".exe" if os.name == "nt" else ""
    Sync.daemon = "agent2ssh-daemon"+suffix
    Sync.cli = "agent2ssh"+suffix
    unittest.main(argv=[__file__, *rest], verbosity=2)
