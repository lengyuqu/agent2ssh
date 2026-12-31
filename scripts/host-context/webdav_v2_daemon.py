#!/usr/bin/env python3
"""Two real daemons, independent synthetic vaults, one loopback WebDAV collection."""
import argparse
import json
import os
import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import patch
from uuid import uuid4

import live
from webdav import DAV, HOST, Sync
from run import entry_target

SCOPE = ["connection", "group", "proxy", "profile", "memory", "managed_key",
         "credential", "snippet", "playbook", "preference"]
HEAD = "dataset-v2/paired/head.a2ssh-v2"
V2 = "/webdav/v2/"


class Server(DAV):
    def commit(self, data):
        if self.path == "/" + HEAD and getattr(self.server, "lose_readback", False):
            self.server.lose_readback = False
            self.server.fail_read = True
        super().commit(data)

    def do_PROPFIND(self):
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if self.headers.get("Depth") != "1" or not self.path.endswith("/backups/"):
            return self.respond(403)
        if getattr(self.server, "no_listing", False):
            return self.respond(405)
        files = sorted(path for path in self.server.objects if path.startswith(self.path))
        body = "".join(f"<D:response><D:href>{path}</D:href></D:response>" for path in files)
        self.respond(207, f'<D:multistatus xmlns:D="DAV:">{body}</D:multistatus>'.encode())

    def do_DELETE(self):
        if "/.a2ssh-v2-probe-" not in self.path:
            return self.respond(403)
        self.server.objects.pop(self.path, None)
        self.respond(204)


class Exchange(Sync):
    def setUp(self):
        # Only the in-memory server is shared. Neither daemon inherits SSH
        # settings or an existing vault, nor do they share a user directory.
        base = live.child_env

        def isolated(config, port, **overrides):
            home = config.parent / (config.name + "-home")
            home.mkdir(mode=0o700, exist_ok=True)
            env = base(config, port, **overrides)
            return {**{k: v for k, v in env.items() if k.startswith("AGENT2SSH_")
                       or k in {"PATH", "SYSTEMROOT", "SystemRoot", "WINDIR"}},
                    "HOME": str(home), "USERPROFILE": str(home),
                    "APPDATA": str(home), "LOCALAPPDATA": str(home), "NO_PROXY": "127.0.0.1",
                    "AGENT2SSH_ALLOW_HTTP_WEBDAV": "1"}

        self.enterContext(patch("live.child_env", isolated))
        # Use an instance-bound desktop administrator for context changes.
        # A newly joined connection is not automatically available to AI.
        original = live.Service.call

        def desktop_call(service, path, *args, **kwargs):
            if path.startswith("/host-context/"):
                kwargs.setdefault("desktop", True)
            return original(service, path, *args, **kwargs)

        self.enterContext(patch.object(live.Service, "call", desktop_call))
        super().setUp()
        self.dav.RequestHandlerClass = Server
        self.masters = {}
        self.targets = {}
        for s in (self.a, self.b):
            self.assertIn("webdav.dataset.v2", s.health["capabilities"])
            self.assertFalse((s.directory / "secrets.enc").exists())
            self.masters[s] = uuid4().hex
            s.call("/secrets/unlock", {"intent": "initialize", "password": self.masters[s]})
            config = self.action(s, "config", {"enabled": True, "url": self.url + "/",
                                 "remote_path": HEAD, "sync_password": self.password}, method="PUT")
            self.targets[s] = config["expected_target"]
        self.assertNotEqual(self.a.health["instance_id"], self.b.health["instance_id"])
        self.assertTrue(self.vault(self.a)["salt"] != self.vault(self.b)["salt"])

    @staticmethod
    def vault(s):
        return json.loads((s.directory / "secrets.enc").read_bytes())

    def action(self, s, name, body=None, **opts):
        value = s.call(V2 + name, body, desktop=True, **opts)
        self.assertTrue(self.password not in json.dumps(value))
        return value

    def plan(self, s, op="sync", **options):
        return self.action(s, "plan", {"expected_target": self.targets[s],
                           "operation": op, "scope": SCOPE, **options})

    @staticmethod
    def request(plan, decisions=()):
        return {"plan_id": plan["plan_id"], "operation_id": str(uuid4()),
                "confirmed_scope": plan["scope"], "decisions": list(decisions)}

    def writes(self):
        return sum(path == "/" + HEAD for path, _ in self.dav.writes)

    def apply(self, s, plan, decisions=(), status="completed"):
        req = self.request(plan, decisions)
        receipt = self.action(s, "apply", req)
        self.assertEqual(receipt["status"], status, receipt)
        count = self.writes()
        self.assertEqual(self.action(s, "operations/" + req["operation_id"]), receipt)
        self.assertEqual(self.action(s, "apply", req), receipt)
        self.assertEqual(count, self.writes(), "an operation replayed its upload")
        return receipt

    def reconnect(self, s):
        s.stop()
        s.start()
        s.call("/secrets/unlock", {"intent": "unlock", "password": self.masters[s]})
        self.targets[s] = self.action(s, "config")["expected_target"]

    @staticmethod
    def hosts(s):
        return {item["name"]: item for item in json.loads((s.directory / "hosts.json").read_bytes())["hosts"]}

    def test_independent_vaults_join_edit_conflict_and_restart(self):
        a, b = self.a, self.b
        login = uuid4().hex
        def update(service, secret):
            service.put_host({"name": HOST, "host": "192.0.2.14", "user": "synthetic",
                              "password": secret}, original=HOST)
        update(a, login)
        self.patch(a, sudo="available")
        item = self.add(a, "first")
        self.apply(a, self.plan(a, "join"))
        self.assertEqual(self.writes(), 1)
        self.assertTrue(login.encode() not in self.dav.objects["/" + HEAD][1])
        preview = self.plan(b, "join")
        self.assertFalse((b.directory / "hosts.json").exists())
        self.assertEqual(preview["changes"]["conflicts"], 0)
        self.apply(b, preview)
        self.assertEqual(self.writes(), 1)
        ar, br = (self.hosts(s)[HOST]["password"] for s in (a, b))
        self.assertFalse(self.hosts(b)[HOST]["ai_allowed"])
        self.assertTrue(ar != br and all(x.startswith("$agent2ssh-secret$:") for x in (ar, br)))
        self.assertEqual(self.read(b, item)["body"], "first")
        self.assertEqual(self.info(b)["profile"]["sudo"], "available")
        self.reconnect(b)
        self.assertEqual(self.read(b, item)["body"], "first")
        self.assertEqual(self.apply(b, self.plan(b))["sync_effect"], "unchanged")
        self.assertEqual(self.writes(), 1)
        self.patch(a, sudo="unavailable")
        self.patch(b, su="available")
        self.edit(b, "replace", **entry_target(item), title="handoff", body="second")
        self.apply(a, self.plan(a))
        self.apply(b, self.plan(b))
        self.apply(a, self.plan(a))
        for s in a, b:
            profile = self.info(s)["profile"]
            self.assertEqual((profile["sudo"], profile["su"]), ("unavailable", "available"))
            self.assertEqual(self.read(s, item)["body"], "second")
        update(a, uuid4().hex)
        update(b, uuid4().hex)
        self.apply(a, self.plan(a))
        new = self.add(b, "independent")
        local_tag = self.hosts(b)[HOST]["password"]
        conflict = self.plan(b)
        self.assertEqual([c["reason"] for c in conflict["conflicts"]], ["credential_changed"])
        self.apply(b, conflict, status="partial")
        self.assertTrue(self.hosts(b)[HOST]["password"] == local_tag)
        self.apply(a, self.plan(a))
        self.assertEqual(self.read(a, new)["body"], "independent")
        retry = self.plan(b)
        choose = {"conflict_id": retry["conflicts"][0]["conflict_id"], "choice": {"type": "use_remote"}}
        self.apply(b, retry, [choose])
        self.assertTrue(self.hosts(b)[HOST]["password"] != local_tag)
        self.reconnect(a)
        count = self.writes()
        # The resolution has a new revision even on the side whose
        # value won. A receives that metadata once without rotating its slot.
        previous = self.hosts(a)[HOST]["password"]
        self.assertEqual(self.apply(a, self.plan(a))["sync_effect"], "received")
        self.assertTrue(self.hosts(a)[HOST]["password"] == previous)
        for s in a, b:
            self.assertEqual(self.apply(s, self.plan(s))["sync_effect"], "unchanged")
            self.assertEqual(self.action(s, "status")["state"], "in_sync")
        self.assertEqual(self.writes(), count)

    def test_disjoint_additions_and_historical_restore(self):
        a, b = self.a, self.b
        self.apply(a, self.plan(a, "join"))
        b.put_host({"name": "unique", "host": "192.0.2.21", "user": "local"})
        self.apply(b, self.plan(b, "join"))
        self.apply(a, self.plan(a))
        self.assertEqual(set(self.hosts(a)), {HOST, "second", "unique"})
        self.assertEqual(set(self.hosts(b)), set(self.hosts(a)))
        old = self.add(a, "preserved by point-in-time backup")
        before = self.writes()
        receipt = self.apply(a, self.plan(a, "create_backup"))
        self.assertEqual(self.writes(), before)
        copy = self.action(b, "download", {"expected_target": self.targets[b],
                           "backup_id": receipt["remote"]["backup_id"]})
        self.assertEqual(self.info(b)["memory"]["count"], 0)
        restore = self.plan(b, "restore_merge", download_id=copy["download_id"])
        self.apply(b, restore)
        self.assertEqual(self.read(b, old)["body"], "preserved by point-in-time backup")
        self.assertEqual(self.writes(), before)
        self.reconnect(b)
        self.assertEqual(self.read(b, old)["body"], "preserved by point-in-time backup")

    def test_legacy_import_before_join(self):
        a, b = self.a, self.b
        for s in a, b:
            s.call("/webdav/config", {**self.target, "sync_password": self.password}, method="PUT")
        a.put_host({"name": HOST, "host": "192.0.2.14", "user": "synthetic",
                    "password": uuid4().hex}, original=HOST)
        self.patch(a, su="unavailable")
        memo = self.add(a, "independent of vault")
        a.call("/webdav/push", {"expected_target": self.target})
        original = self.dav.objects["/" + self.target["remote_path"]]
        copy = b.call("/webdav/pull", {"expected_target": self.target})
        item = self.action(b, "download", {"expected_target": self.targets[b],
                           "legacy_download_id": copy["id"]})
        self.assertGreater(item["needs_credentials"], 0)
        self.assertIn("comparison", item)
        self.assertFalse((b.directory / "hosts.json").exists())
        restore = self.plan(b, "restore_merge", download_id=item["download_id"])
        self.apply(b, restore, status="partial")
        self.assertFalse(self.hosts(b)[HOST].get("password"))
        self.assertEqual(self.info(b)["profile"]["su"], "unavailable")
        self.assertEqual(self.read(b, memo)["body"], "independent of vault")
        self.reconnect(b)
        join = self.plan(b, "join")
        self.assertGreater(join["changes"]["needs_credentials"], 0)
        self.apply(b, join, status="partial")
        self.assertEqual(self.dav.objects["/" + self.target["remote_path"]], original)

        self.assertEqual(self.action(b, "status")["state"], "needs_credentials")
        b.put_host({"name": HOST, "host": "192.0.2.14", "user": "synthetic",
                    "password": uuid4().hex}, original=HOST)
        plan = self.plan(b)
        self.assertEqual(plan["changes"]["needs_credentials"], 0)
        self.apply(b, plan)
        self.assertEqual(self.action(b, "status")["state"], "in_sync")
        self.assertEqual(self.apply(b, self.plan(b))["sync_effect"], "unchanged")

    def test_paired_download(self):
        a = self.a
        a.put_host({"name": HOST, "host": "192.0.2.14", "user": "synthetic",
                    "password": uuid4().hex}, original=HOST)
        a.call("/webdav/config", {**self.target, "sync_password": self.password}, method="PUT")
        a.call("/webdav/push", {"expected_target": self.target})
        copy = a.call("/webdav/pull", {"expected_target": self.target})
        params = {"expected_target": self.targets[a], "legacy_download_id": copy["id"]}
        self.assertEqual(self.action(a, "download", params)["needs_credentials"], 1)
        paired = self.action(a, "download", {**params, "use_paired_source": True})
        self.assertEqual(paired["needs_credentials"], 0)
        self.assertEqual(self.writes(), 0)

    def test_rename_with_login(self):
        a, b = self.a, self.b
        host = {"name": HOST, "host": "192.0.2.14", "user": "synthetic"}
        a.put_host({**host, "password": uuid4().hex}, original=HOST)
        self.add(a, "survive rename")
        for s in a, b:
            self.apply(s, self.plan(s, "join"))
        a.put_host({**host, "name": "renamed"}, original=HOST)
        plan = self.plan(a)
        self.assertEqual(plan["conflicts"], [])
        self.apply(a, plan)
        self.apply(b, self.plan(b))
        self.assertNotIn(HOST, self.hosts(b))
        self.assertTrue(self.hosts(b)["renamed"]["password"].startswith("$agent2ssh-secret$:"))
        self.assertEqual(self.info(b, "renamed")["memory"]["count"], 1)
        self.assertEqual(self.apply(b, self.plan(b))["sync_effect"], "unchanged")

    def test_cli_history(self):
        a, b = self.a, self.b
        memo = self.add(a, "from CLI archive")
        url = self.url + "/archive"
        cli = self.helpers / ("agent2ssh.exe" if os.name == "nt" else "agent2ssh")
        env = live.child_env(a.directory, a.port, AGENT2SSH_SYNC_PASSWORD=self.password)
        result = subprocess.run([cli, "webdav", "push", "--url", url, "--json"],
                                env=env, capture_output=True, timeout=45)
        self.assertEqual(result.returncode, 0)
        marker = self.dav.objects["/archive/sync_version.json"]
        (b.directory / "webdav.toml").write_text(
            f'url = "{url}"\nsync_password = "{self.password}"\n', encoding="utf-8")
        item = self.action(b, "download", {"expected_target": self.targets[b],
                           "legacy_cli_url": url})
        self.assertEqual(item["needs_credentials"], 0)
        self.assertFalse((b.directory / "hosts.json").exists())
        self.apply(b, self.plan(b, "restore_merge", download_id=item["download_id"]))
        self.assertEqual(self.read(b, memo)["body"], "from CLI archive")
        self.assertEqual(self.dav.objects["/archive/sync_version.json"], marker)
        self.assertEqual(self.writes(), 0)

    def test_passphrase_rotation(self):
        a = self.a
        self.apply(a, self.plan(a, "join"))
        b = self.b
        self.apply(b, self.plan(b, "join"))
        key = uuid4().hex
        op = {"operation_id": str(uuid4()), "expected_target": self.targets[a]}
        result = self.action(a, "rotate", {**op, "new_sync_password": key})
        self.assertEqual(result["status"], "completed")
        self.assertTrue(key not in json.dumps(result))
        self.assertEqual(self.writes(), 2)
        self.reconnect(a)
        op["expected_target"] = self.targets[a]
        self.assertEqual(self.action(a, "rotate", op), result)
        self.assertEqual(self.writes(), 2)
        old = self.action(a, "download", {"expected_target": self.targets[a],
                          "backup_id": result["backup_id"]})
        self.assertGreater(old["objects"], 0)
        self.apply(a, self.plan(a))
        self.assertEqual(self.writes(), 2)

        # A second installation must be able to adopt the verified new
        # passphrase without initiating a second rotation or publishing.
        settings = {"enabled": True, "url": self.url + "/", "remote_path": HEAD}
        before = list(self.dav.writes)
        wrong = self.action(b, "config", {**settings, "sync_password": uuid4().hex},
                            method="PUT", expected=400)
        self.assertEqual(wrong["code"], "authentication_failed")
        self.action(b, "config", {**settings, "sync_password": key}, method="PUT")
        self.reconnect(b)
        self.assertEqual(self.apply(b, self.plan(b))["sync_effect"], "unchanged")
        self.assertEqual(self.dav.writes, before)

    def test_recover_verified_write_after_restart(self):
        a, b = self.a, self.b
        memo = self.add(a, "single publish")
        request = self.request(self.plan(a, "join"))
        self.dav.lose_readback = True
        unknown = self.action(a, "apply", request)
        self.assertEqual(unknown["status"], "outcome_unknown")
        self.assertEqual(self.writes(), 1)
        self.dav.fail_read = False
        self.reconnect(a)
        resolved = self.action(a, "operations/" + request["operation_id"])
        self.assertEqual(resolved["status"], "completed", resolved)
        self.assertEqual(self.action(a, "apply", request), resolved)
        self.assertEqual(self.apply(a, self.plan(a))["sync_effect"], "unchanged")
        self.apply(b, self.plan(b, "join"))
        self.assertEqual(self.read(b, memo)["body"], "single publish")
        self.assertEqual(self.writes(), 1)

    def test_restore_selected_deletions(self):
        a, b = self.a, self.b
        self.apply(a, self.plan(a, "join"))
        self.apply(b, self.plan(b, "join"))
        backup = self.apply(a, self.plan(a, "create_backup"))
        item = self.action(b, "download", {"expected_target": self.targets[b],
                           "backup_id": backup["remote"]["backup_id"]})
        self.patch(b, sudo="available")
        self.add(b, "newer than backup")
        plan = self.plan(b, "restore_replace_scope", download_id=item["download_id"])
        self.assertEqual(self.info(b)["memory"]["count"], 1)
        self.assertEqual({c["object"]["kind"] for c in plan["conflicts"]}, {"memory", "profile"})
        decisions = [{"conflict_id": c["conflict_id"], "choice": {"type": "use_remote"}}
                     for c in plan["conflicts"]]
        self.apply(b, plan, decisions)
        self.reconnect(b)
        self.assertEqual(self.info(b)["profile"]["sudo"], "unknown")
        self.assertEqual(self.info(b)["memory"]["count"], 0)
        self.assertEqual(self.writes(), 1)

    def test_backup_history_and_local_undo(self):
        a, b = self.a, self.b
        for s in a, b:
            self.apply(s, self.plan(s, "join"))
        memo = self.add(a, "restore then undo")
        preview = self.plan(a, "create_backup")
        created = self.apply(a, preview)["remote"]
        before = list(self.dav.writes)
        duplicate = self.action(a, "apply", self.request(preview), expected=409)
        self.assertEqual(duplicate["code"], "plan_stale")
        self.assertEqual(self.dav.writes, before)
        listing = self.action(b, "backups")
        self.assertEqual(listing["unavailable"], 0)
        self.assertEqual([r["backup_id"] for r in listing["backups"]], [created["backup_id"]])
        self.assertEqual(listing["backups"][0]["commit_id"], created["commit_id"])
        self.dav.no_listing = True
        self.assertEqual(self.action(b, "backups", expected=412)["code"], "unsupported")
        download = self.action(b, "download", {"expected_target": self.targets[b],
                               "backup_id": created["backup_id"]})
        writes = list(self.dav.writes)

        def restore():
            plan = self.plan(b, "restore_merge", download_id=download["download_id"])
            result = self.apply(b, plan)
            self.assertEqual(self.read(b, memo)["body"], "restore then undo")
            return {"expected_target": self.targets[b], "operation_id": result["operation_id"]}

        first = restore()
        self.action(b, "undo", {**first, "expected_target": self.targets[a]}, expected=409)
        undone = self.action(b, "undo", first)
        self.assertEqual(undone, {"undone": True, "operation_id": first["operation_id"]})
        self.reconnect(b)
        first["expected_target"] = self.targets[b]
        self.assertEqual(self.action(b, "undo", first), undone)
        self.assertEqual(self.info(b)["memory"]["count"], 0)
        second = restore()
        self.add(b, "newer local edit")
        self.assertEqual(self.action(b, "undo", second, expected=409)["code"], "plan_stale")
        self.assertEqual(self.info(b)["memory"]["count"], 2)
        self.assertEqual(self.dav.writes, writes)

    def test_confirm_independent_matching_slots(self):
        a, b = self.a, self.b
        login = uuid4().hex
        host = {"name": HOST, "host": "192.0.2.14", "user": "synthetic", "password": login}
        a.put_host(host, original=HOST)
        b.put_host({**host, "port": 22})
        tag = self.hosts(a)[HOST]["password"]
        self.assertTrue(self.hosts(b)[HOST]["password"] != tag)
        self.apply(b, self.plan(b, "join"))
        plan = self.plan(a, "join")
        conflict, = plan["conflicts"]
        self.assertEqual(conflict["reason"], "association_required")
        choice, = [d for d in conflict["decisions"] if d["type"] == "associate"]
        self.apply(a, plan, [{"conflict_id": conflict["conflict_id"], "choice": choice}])
        self.assertTrue(self.hosts(a)[HOST]["password"] == tag)
        self.reconnect(a)
        self.assertEqual(self.apply(a, self.plan(a))["sync_effect"], "unchanged")
        self.apply(b, self.plan(b))
        self.assertEqual(self.apply(b, self.plan(b))["sync_effect"], "unchanged")

    def test_explicit_removal_with_context(self):
        a, b = self.a, self.b
        a.put_host({"name": HOST, "host": "192.0.2.14", "user": "synthetic",
                    "password": uuid4().hex}, original=HOST)
        self.add(a, "local only after explicit deletion")
        self.patch(a, su="available")
        for s in a, b:
            self.apply(s, self.plan(s, "join"))
        a.call(f"/hosts/{HOST}", method="DELETE")
        self.reconnect(a)
        plan = self.plan(a)
        self.assertGreater(plan["changes"]["deletions"], 0)
        self.apply(a, plan)
        self.apply(b, self.plan(b))
        for s in a, b:
            self.assertNotIn(HOST, self.hosts(s))
            self.assertEqual(self.apply(s, self.plan(s))["sync_effect"], "unchanged")

        a.put_host({"name": HOST, "host": "192.0.2.15", "user": "different",
                    "password": uuid4().hex})
        for s in a, b:
            self.apply(s, self.plan(s))
            self.assertEqual(self.hosts(s)[HOST]["user"], "different")
            self.assertEqual(self.info(s)["memory"]["count"], 0)
        self.assertEqual(self.apply(b, self.plan(b))["sync_effect"], "unchanged")

    def test_edit_after_preview(self):
        a = self.a
        plan = self.plan(a, "join")
        self.add(a, "edit after preview")
        error = self.action(a, "apply", self.request(plan), expected=409)
        self.assertIn("plan_stale", str(error))
        self.assertEqual(self.writes(), 0)
        self.apply(a, self.plan(a, "join"))
        self.assertEqual(self.writes(), 1)
        self.assertEqual(self.action(a, "status")["state"], "in_sync")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--helpers", type=Path, required=True)
    args = parser.parse_args()
    live.TIMEOUT = 45
    Exchange.helpers = args.helpers.resolve()
    Exchange.daemon = "agent2ssh-daemon.exe" if os.name == "nt" else "agent2ssh-daemon"
    names = [name for name in vars(Exchange) if name.startswith("test_")]
    result = unittest.TextTestRunner(verbosity=2).run(unittest.TestSuite(Exchange(name) for name in names))
    sys.exit(not result.wasSuccessful())
