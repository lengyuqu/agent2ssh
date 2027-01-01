#!/usr/bin/env python3
"""G5 regression gates. Real daemons and isolated, disposable loopback storage."""

import argparse
import json
import os
import subprocess
import sys
import unittest
from http.client import HTTPConnection
from pathlib import Path
from queue import Empty, Queue
from threading import Thread
from uuid import uuid4

import live
from webdav_v2_daemon import HEAD, HOST, SCOPE, Exchange

PROFILE = {"name": HOST, "host": "192.0.2.14", "user": "synthetic"}


class Regressions(Exchange):
    def join(self):
        for service in self.a, self.b:
            self.apply(service, self.plan(service, "join"))

    def stable(self):
        before = self.writes()
        for service in self.a, self.b:
            self.assertEqual(
                self.apply(service, self.plan(service))["sync_effect"], "unchanged"
            )
            self.assertEqual(self.action(service, "status")["state"], "in_sync")
        self.assertEqual(self.writes(), before)

    def changes(self, service):
        self.assertIn("webdav.local_changes.v1", service.health["capabilities"])
        connection = HTTPConnection("127.0.0.1", service.port, timeout=live.TIMEOUT)
        connection.request("GET", "/events/stream",
                           headers={"Authorization": "Bearer " + service.token})
        stream = connection.getresponse()
        self.assertEqual(stream.status, 200)
        events = Queue()

        def read():
            with stream:
                for line in iter(stream.readline, b""):
                    if not line.startswith(b"data:"):
                        continue
                    event = json.loads(line[5:])
                    if event["event_type"] in ("stream_connected", "webdav_local_changed"):
                        events.put(event["data"])

        thread = Thread(target=read, daemon=True)
        thread.start()
        self.addCleanup(connection.close)
        self.addCleanup(thread.join, 5)
        self.addCleanup(service.stop)
        self.assertEqual(events.get(timeout=5)["message"], "event stream connected")
        return events

    def test_local_changes_cover_scope_on_first_configuration(self):
        a = self.a
        events = self.changes(a)
        a.call("/host-groups", {"id": "team", "name": "Team", "color": "#ABCDEF", "sort_order": 2})
        self.assertIn("group", events.get(timeout=5)["kinds"])
        a.call("/proxies", {"id": "relay", "name": "Relay", "protocol": "http",
                            "host": "192.0.2.24", "port": 8080})
        self.assertIn("proxy", events.get(timeout=5)["kinds"])
        a.call("/playbooks", {"name": "steps", "description": "fixture", "steps": ["echo example"]})
        self.assertEqual(events.get(timeout=5), {"kinds": ["playbook"]})
        prefs = a.directory / "app_preferences.json"
        prefs.write_text('{"fixturePrivateSetting":true}', encoding="utf-8")
        cli = self.helpers / ("agent2ssh.exe" if os.name == "nt" else "agent2ssh")
        key = subprocess.check_output([cli, "keys", "generate", "observer"],
                                      env=live.child_env(a.directory, a.port), text=True).strip()
        with self.assertRaises(Empty):
            events.get(timeout=0.6)
        a.put_host({**PROFILE, "key_path": key, "tags": ["updated"]}, original=HOST)
        changed = events.get(timeout=5)["kinds"]
        self.assertIn("managed_key", changed)
        self.assertIn("connection", changed)
        prefs.write_text('{"closeWindowAction":"quit_application"}', encoding="utf-8")
        self.assertEqual(events.get(timeout=5), {"kinds": ["preference"]})

    def test_local_changes_after_unreadable_startup_snapshot(self):
        a = self.a
        a.stop()
        snippets = a.directory / "snippets.json"
        snippets.write_text("[", encoding="utf-8")
        a.start()
        events = self.changes(a)
        snippets.write_text('[{"name":"fixed","command":"echo recovered"}]', encoding="utf-8")
        self.assertIn("snippet", events.get(timeout=5)["kinds"])
        a.call("/snippets", {"name": "fixed", "command": "echo next"})
        self.assertEqual(events.get(timeout=5), {"kinds": ["snippet"]})

    def test_local_changes_across_processes(self):
        self.join()
        a, b = self.a, self.b
        events = self.changes(a)
        peer = self.changes(b)
        suffix = ".exe" if os.name == "nt" else ""
        cli = self.helpers / ("agent2ssh" + suffix)
        subprocess.run([cli, "snippet", "save", "one", "echo example"], check=True,
                       env=live.child_env(a.directory, live.free_port()), capture_output=True, timeout=15)
        self.assertEqual(events.get(timeout=5), {"kinds": ["snippet"]})
        a.call("/snippets", {"name": "one", "command": "echo example"})
        a.call("/snippets")
        with self.assertRaises(Empty):
            events.get(timeout=0.6)
        a.call("/snippets/one", method="DELETE")
        self.assertEqual(events.get(timeout=5), {"kinds": ["snippet"]})
        mcp = live.Mcp(self.helpers / ("agent2ssh-mcp" + suffix), a.directory, a.port,
                       source=live.MCP_SOURCES[0])
        self.addCleanup(mcp.close)
        binding = mcp.call("host_info", live.selection(HOST))["binding"]
        receipt = mcp.call("memory_write", live.memory_write(
            binding, uuid4().hex, "create", HOST, title="example", body="example"))
        self.assertEqual(receipt["outcome"], "applied")
        self.assertIn("memory", events.get(timeout=5)["kinds"])
        self.patch(a, sudo="available")
        self.assertIn("profile", events.get(timeout=5)["kinds"])
        a.put_host({**PROFILE, "password": uuid4().hex}, original=HOST)
        self.assertIn("credential", events.get(timeout=5)["kinds"])
        self.apply(a, self.plan(a))
        self.apply(b, self.plan(b))
        self.assertEqual(self.info(b)["memory"]["count"], 1)
        # A remote projection and the upload's own metadata must stay quiet.
        for stream in (peer, events):
            with self.assertRaises(Empty):
                stream.get(timeout=0.8)

    def test_reenabling_credentials_after_narrow_sync_keeps_verified_revisions(self):
        a = self.a
        a.put_host({**PROFILE, "password": uuid4().hex}, original=HOST)
        self.join()
        before = (a.directory / "secrets.enc").read_bytes()
        a.call("/snippets", {"name": "narrow", "command": "echo synthetic"})
        self.apply(a, self.plan(a, scope=[kind for kind in SCOPE if kind != "credential"]))
        self.reconnect(a)
        self.assertTrue((a.directory / "secrets.enc").read_bytes() == before)
        plan = self.plan(a)
        self.assertEqual(plan["changes"]["received"], 0)
        self.assertEqual(plan["changes"]["published"], 0)
        self.assertFalse(plan["conflicts"])
        # Changes made while the credential was hidden must still surface.
        a.put_host({**PROFILE, "password": uuid4().hex}, original=HOST)
        a.call("/snippets", {"name": "narrow", "command": "echo changed"})
        self.apply(a, self.plan(a, scope=[kind for kind in SCOPE if kind != "credential"]))
        self.assertEqual(self.plan(a)["changes"]["published"], 1)

    def test_snippet_only_commit_preserves_managed_keys_and_memory_cursors(self):
        a = self.a
        cli = self.helpers / ("agent2ssh.exe" if os.name == "nt" else "agent2ssh")
        key = subprocess.check_output([cli, "keys", "generate", "narrow-scope"],
                                      env=live.child_env(a.directory, a.port), text=True).strip()
        a.put_host({**PROFILE, "key_path": key}, original=HOST)
        self.add(a, "unrelated memory")
        a.call("/snippets", {"name": "temporary", "command": "echo before"})
        self.apply(a, self.plan(a, "join"))
        files = ["hosts.json", "host_context/memory-v1.json", "host_context/profiles.json"]
        saved = {f: (a.directory / f).read_bytes() if (a.directory / f).exists() else None for f in files}
        a.call("/snippets/temporary", method="DELETE")
        self.apply(a, self.plan(a, scope=["snippet"]))
        self.reconnect(a)
        plan = self.plan(a)
        self.assertEqual(plan["changes"]["received"], 0)
        self.assertEqual(plan["changes"]["published"], 0)
        self.assertFalse(plan["conflicts"])
        for f, data in saved.items():
            path = a.directory / f
            self.assertTrue((path.read_bytes() if path.exists() else None) == data, f)

    def test_local_restore_preserves_snippet_order_and_cloud_head(self):
        a = self.a
        for label in ["zulu", "one", "beta", "alpha", "last", "fixture"]:
            a.call("/snippets", {"name": label, "command": "echo " + label})
        original = a.call("/snippets")
        self.apply(a, self.plan(a, "join"))
        before = self.writes()
        version = self.action(a, "local-backups")["backups"][0]
        a.call("/snippets", {"name": "fixture", "command": "echo changed"})
        preview = self.plan(a, "restore_merge", scope=["snippet"], download_id=version["download_id"])
        self.assertEqual(len(preview["conflicts"]), 1)
        decision = {"conflict_id": preview["conflicts"][0]["conflict_id"],
                    "choice": {"type": "use_remote"}}
        result = self.apply(a, preview, [decision])
        self.assertEqual(result["local"], "applied")
        self.assertEqual(self.writes(), before)
        self.assertEqual(a.call("/snippets"), original)

    def test_local_history_after_local_deletion(self):
        self.restore_deleted_host(publish_deletion=False)

    def test_local_history_after_synced_deletion(self):
        self.restore_deleted_host(publish_deletion=True)

    def restore_deleted_host(self, *, publish_deletion):
        a, b = self.a, self.b
        a.put_host({**PROFILE, "password": uuid4().hex}, original=HOST)
        self.patch(a, sudo="available")
        self.add(a, "preserve this with the restored host")
        self.join()
        point = self.action(a, "local-backups")["backups"][0]
        a.call(f"/hosts/{HOST}", method="DELETE")
        self.assertNotIn(HOST, self.hosts(a))
        if publish_deletion:
            self.apply(a, self.plan(a))
            self.apply(b, self.plan(b))
            self.assertNotIn(HOST, self.hosts(b))
        before = self.writes()
        self.reconnect(a)
        preview = self.plan(a, "restore_merge", download_id=point["download_id"])
        receipt = self.apply(a, preview)
        self.assertEqual(receipt["local"], "applied")
        self.assertEqual(self.writes(), before)
        self.assertIn(HOST, self.hosts(a))
        self.assertTrue(self.hosts(a)[HOST].get("password"))
        self.assertEqual(self.info(a)["memory"]["count"], 1)
        self.assertEqual(self.info(a)["profile"]["sudo"], "available")
        again = self.plan(a, "restore_merge", download_id=point["download_id"])
        self.assertEqual(again["changes"]["received"], 0)
        self.assertFalse(again["conflicts"])
        # Only an explicitly applied new sync carries the replacement to B.
        self.apply(a, self.plan(a))
        self.apply(b, self.plan(b))
        for s in a, b:
            self.assertTrue(self.hosts(s)[HOST].get("password"))
            self.assertEqual(self.info(s)["memory"]["count"], 1)
            self.assertEqual(self.info(s)["profile"]["sudo"], "available")
            self.assertEqual(self.apply(s, self.plan(s))["sync_effect"], "unchanged")

    def test_clear_login_is_a_change_not_a_missing_slot(self):
        a, b = self.a, self.b
        a.put_host({**PROFILE, "password": uuid4().hex}, original=HOST)
        self.join()
        for s in a, b:
            self.assertTrue(self.hosts(s)[HOST].get("password"))
        a.put_host({**PROFILE, "password": ""}, original=HOST)
        self.assertFalse(self.hosts(a)[HOST].get("password"))
        self.reconnect(a)
        before = self.writes()
        plan = self.plan(a)
        self.assertGreater(plan["changes"]["published"], 0)
        self.assertEqual(self.apply(a, plan)["sync_effect"], "uploaded")
        self.assertEqual(self.apply(b, self.plan(b))["sync_effect"], "received")
        self.assertEqual(self.writes(), before + 1)
        for s in a, b:
            self.reconnect(s)
            self.assertFalse(self.hosts(s)[HOST].get("password"))
        self.stable()
        b.put_host({**PROFILE, "password": uuid4().hex}, original=HOST)
        self.apply(b, self.plan(b))
        self.apply(a, self.plan(a))
        self.assertTrue(self.hosts(a)[HOST].get("password"))
        self.stable()

    def groups(self, svc):
        return {row["name"]: row["id"] for row in svc.call("/host-groups")}

    def set_group(self, svc, group):
        svc.put_host({**PROFILE, "group": group}, original=HOST)

    def test_group_concurrent_member_move(self):
        a, b = self.a, self.b
        for name in "original", "retarget":
            a.call(
                "/host-groups",
                {"id": name, "name": name, "color": "#ABCDEF", "sort_order": 2},
            )
        self.set_group(a, "original")
        self.join()
        self.assertEqual(self.hosts(b)[HOST]["group"], self.groups(b)["original"])
        a.call("/host-groups/original", method="DELETE")
        self.assertEqual(self.hosts(a)[HOST]["group"], "default")
        self.set_group(b, self.groups(b)["retarget"])
        self.apply(b, self.plan(b))
        plan = self.plan(a)
        conflict = next(
            c for c in plan["conflicts"] if c["reason"] == "concurrent_edit"
        )
        self.assertEqual(conflict["object"]["kind"], "connection")
        self.apply(a, plan, status="partial")
        self.assertEqual(self.hosts(a)[HOST]["group"], "default")
        self.assertEqual(self.hosts(b)[HOST]["group"], self.groups(b)["retarget"])
        retry = self.plan(a)
        conflict = next(
            c for c in retry["conflicts"] if c["reason"] == "concurrent_edit"
        )
        self.apply(
            a,
            retry,
            [
                {
                    "conflict_id": conflict["conflict_id"],
                    "choice": {"type": "use_remote"},
                }
            ],
        )
        self.apply(b, self.plan(b))
        self.assertEqual(self.hosts(a)[HOST]["group"], self.groups(a)["retarget"])
        for svc in a, b:
            self.assertNotIn("original", self.groups(svc))

    def test_proxy_credential_retirement_and_recreate(self):
        a, b = self.a, self.b
        proxy = {
            "id": "relay",
            "name": "Relay",
            "protocol": "http",
            "host": "192.0.2.24",
            "port": 8080,
            "username": "fixture",
        }
        a.call("/proxies", {**proxy, "password": uuid4().hex})
        self.join()
        old_id = b.call("/proxies")[0]["id"]
        self.assertTrue("proxy:relay" in self.vault(a)["entries"])
        self.assertTrue("proxy:" + old_id in self.vault(b)["entries"])
        a.call("/proxies/relay", method="DELETE")
        self.assertFalse("proxy:relay" in self.vault(a)["entries"])
        a.call("/proxies", {**proxy, "name": "Relay new", "password": uuid4().hex})
        self.reconnect(a)
        before = self.writes()
        plan = self.plan(a)
        self.assertEqual(plan["changes"]["deletions"], 2)
        self.apply(a, plan)
        self.apply(b, self.plan(b))
        self.assertEqual(self.writes(), before + 1)
        for svc in a, b:
            self.reconnect(svc)
        self.assertFalse("proxy:" + old_id in self.vault(b)["entries"])
        rows = b.call("/proxies")
        self.assertEqual([r["name"] for r in rows], ["Relay new"])
        new_id = rows[0]["id"]
        self.assertNotEqual(old_id, new_id)
        self.assertTrue("proxy:" + new_id in self.vault(b)["entries"])
        self.assertTrue("proxy:relay" in self.vault(a)["entries"])
        for svc in a, b:
            self.assertEqual(
                self.apply(svc, self.plan(svc))["sync_effect"], "unchanged"
            )
        self.assertEqual(self.writes(), before + 1)

    @unittest.skipUnless(
        os.name == "posix" and os.geteuid() != 0, "requires POSIX permissions"
    )
    def test_definition_write_failure_and_retry(self):
        a, b = self.a, self.b
        a.call("/snippets", {"name": "fixture", "command": "echo before"})
        self.join()
        snapshot = (a.directory / "snippets.json").read_bytes()
        folder = a.directory / "webdav-v2/local"
        original_mode = folder.stat().st_mode & 0o777
        folder.chmod(0o500)
        try:
            code, _ = live.request(
                a.port, "/snippets/fixture", method="DELETE", token=a.token
            )
        finally:
            folder.chmod(original_mode)
        self.assertGreaterEqual(code, 400)
        self.assertEqual((a.directory / "snippets.json").read_bytes(), snapshot)
        self.reconnect(a)
        self.assertEqual(self.plan(a)["changes"]["deletions"], 0)
        self.assertTrue(a.call("/snippets/fixture", method="DELETE"))
        self.reconnect(a)
        self.assertEqual(self.plan(a)["changes"]["deletions"], 1)
        self.apply(a, self.plan(a))
        self.apply(b, self.plan(b))
        self.assertEqual(b.call("/snippets"), [])

    def test_delete_definitions_is_not_an_import(self):
        a, b = self.a, self.b
        group = a.call(
            "/host-groups",
            {
                "id": "fixture-group",
                "name": "Group",
                "color": "#64748B",
                "sort_order": 5,
            },
        )
        a.call("/snippets", {"name": "sample", "command": "printf synthetic"})
        a.call(
            "/proxies",
            {
                "name": "Relay",
                "id": "fixture",
                "protocol": "http",
                "host": "192.0.2.24",
                "port": 8080,
            },
        )
        a.call(
            "/playbooks",
            {"name": "book", "description": "synthetic", "steps": ["echo marker"]},
        )
        paths = [
            ("/host-groups", "Group"),
            ("/snippets", "sample"),
            ("/proxies", "Relay"),
            ("/playbooks", "book"),
        ]

        def present(service):
            return {
                path
                for path, name in paths
                if any(r["name"] == name for r in service.call(path))
            }

        self.join()
        self.assertEqual(present(b), {path for path, _ in paths})
        for (path, _), suffix in zip(
            paths, (group["id"], "sample", "fixture", "book"), strict=True
        ):
            a.call(f"{path}/{suffix}", method="DELETE")
        self.assertFalse(present(a))
        self.reconnect(a)
        self.assertFalse(present(a))
        before = self.writes()
        plan = self.plan(a)
        self.assertEqual(plan["changes"]["deletions"], 4)
        self.apply(a, plan)
        self.apply(b, self.plan(b))
        self.assertEqual(self.writes(), before + 1)
        for s in a, b:
            self.reconnect(s)
            self.assertFalse(present(s))
        self.stable()

    @unittest.skipUnless(
        os.name == "posix" and os.geteuid() != 0, "requires POSIX permissions"
    )
    def test_failed_removal_journal_preserves_pair_and_binding_for_retry(self):
        a, b = self.a, self.b
        a.put_host({**PROFILE, "password": uuid4().hex}, original=HOST)
        memo = self.add(a, "retained when a delete fails")
        self.join()
        before = self.writes()
        folder = a.directory / "webdav-v2"
        files = [
            "hosts.json",
            "secrets.enc",
            "host_context/bindings.json",
            "host_context/memory-v1.json",
        ]
        snapshot = {f: (a.directory / f).read_bytes() for f in files}
        mode = folder.stat().st_mode & 0o777
        folder.chmod(0o500)
        try:
            code, _ = live.request(
                a.port, f"/hosts/{HOST}", method="DELETE", token=a.token
            )
        finally:
            folder.chmod(mode)
        self.assertGreaterEqual(code, 400)
        for path, data in snapshot.items():
            self.assertTrue((a.directory / path).read_bytes() == data, path)
        self.reconnect(a)
        self.assertIn(HOST, self.hosts(a))
        self.assertEqual(self.read(a, memo)["body"], "retained when a delete fails")
        self.stable()
        a.call(f"/hosts/{HOST}", method="DELETE")
        self.reconnect(a)
        plan = self.plan(a)
        self.assertGreater(plan["changes"]["deletions"], 0)
        self.apply(a, plan)
        self.apply(b, self.plan(b))
        for s in a, b:
            self.assertNotIn(HOST, self.hosts(s))
        self.assertEqual(self.writes(), before + 1)
        self.stable()

    def test_uncertain_upload_can_be_reconciled_after_peer_rotation(self):
        a, b = self.a, self.b
        self.join()
        memo = self.add(a, "confirmed by the peer after rotation")
        request = self.request(self.plan(a))
        self.dav.lose_readback = True
        before = self.writes()
        uncertain = self.action(a, "apply", request)
        self.assertEqual(uncertain["status"], "outcome_unknown")
        self.assertEqual(self.writes(), before + 1)
        self.dav.fail_read = False
        password = uuid4().hex
        rotated = self.action(
            b,
            "rotate",
            {
                "operation_id": str(uuid4()),
                "expected_target": self.targets[b],
                "new_sync_password": password,
            },
        )
        self.assertEqual(rotated["status"], "completed")
        self.apply(b, self.plan(b))
        self.assertEqual(
            self.read(b, memo)["body"], "confirmed by the peer after rotation"
        )
        self.reconnect(a)
        lookup = "operations/" + request["operation_id"]
        writes = list(self.dav.writes)
        self.assertEqual(self.action(a, lookup)["status"], "outcome_unknown")
        self.action(
            a,
            "config",
            {
                "enabled": True,
                "url": self.url + "/",
                "remote_path": HEAD,
                "sync_password": password,
            },
            method="PUT",
        )
        recovered = self.action(a, lookup)
        self.assertEqual(recovered["operation_id"], request["operation_id"])
        self.assertEqual(recovered["remote"]["status"], "verified_head")
        self.assertIn(recovered["status"], {"completed", "blocked"})
        if recovered["status"] == "blocked":
            self.assertEqual(recovered["error"], "plan_stale")
            self.assertEqual(recovered["local"], "not_required")
        self.assertEqual(self.action(a, "apply", request), recovered)
        self.assertEqual(self.dav.writes, writes)
        self.assertNotIn(
            self.action(a, "status")["state"], {"outcome_unknown", "recovery_required"}
        )
        self.apply(a, self.plan(a))
        self.assertEqual(
            self.read(a, memo)["body"], "confirmed by the peer after rotation"
        )
        self.stable()
        self.assertEqual(self.writes(), before + 2)

    def test_pending_deletions_and_clear_survive_peer_rotation(self):
        a, b = self.a, self.b
        a.put_host({**PROFILE, "password": uuid4().hex}, original=HOST)
        other = {**PROFILE, "name": "second", "user": "other"}
        a.put_host({**other, "password": uuid4().hex}, original="second")
        a.call("/snippets", {"name": "gone", "command": "echo fixture"})
        a.call(
            "/proxies",
            {
                "name": "only",
                "id": "agent",
                "host": "192.0.2.33",
                "port": 8118,
                "protocol": "http",
                "password": uuid4().hex,
            },
        )
        self.join()
        a.put_host({**PROFILE, "password": ""}, original=HOST)
        a.call("/snippets/gone", method="DELETE")
        a.call("/hosts/second", method="DELETE")
        a.call("/proxies/agent", method="DELETE")
        self.reconnect(a)
        req = self.request(self.plan(a))
        # The peer rotates immediately after the cloud write, before A has a receipt.
        self.dav.lose_readback = True
        first = self.action(a, "apply", req)
        self.assertEqual(first["status"], "outcome_unknown")
        self.dav.fail_read = False
        key = uuid4().hex
        self.assertEqual(
            self.action(
                b,
                "rotate",
                {
                    "operation_id": str(uuid4()),
                    "expected_target": self.targets[b],
                    "new_sync_password": key,
                },
            )["status"],
            "completed",
        )
        self.apply(b, self.plan(b))
        self.reconnect(a)
        self.action(
            a,
            "config",
            {
                "enabled": True,
                "url": self.url + "/",
                "remote_path": HEAD,
                "sync_password": key,
            },
            method="PUT",
        )
        res = self.action(a, "operations/" + req["operation_id"])
        self.assertEqual(res["remote"]["status"], "verified_head")
        self.apply(a, self.plan(a))
        for s in [a, b]:
            self.reconnect(s)
            self.assertFalse(self.hosts(s)[HOST].get("password"))
            self.assertNotIn("second", self.hosts(s))
            self.assertEqual(s.call("/proxies"), [])
            self.assertEqual(s.call("/snippets"), [])
        self.stable()
        self.assertEqual(
            self.writes(), 3
        )  # Initial join, original publication and rotation.


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--helpers", type=Path, required=True)
    parser.add_argument("--case", default="")
    args = parser.parse_args()
    live.TIMEOUT = 45
    Regressions.helpers = args.helpers.resolve()
    Regressions.daemon = (
        "agent2ssh-daemon.exe" if os.name == "nt" else "agent2ssh-daemon"
    )
    names = [n for n in vars(Regressions) if n.startswith("test_") and args.case in n]
    if not names:
        parser.error("no matching regression")
    result = unittest.TextTestRunner(verbosity=2).run(
        unittest.TestSuite(Regressions(n) for n in names)
    )
    sys.exit(not result.wasSuccessful())
