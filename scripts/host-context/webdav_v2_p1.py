#!/usr/bin/env python3
"""G5 regression gates. Real daemons and isolated, disposable loopback storage."""

import argparse
import os
import sys
import unittest
from pathlib import Path
from uuid import uuid4

import live
from webdav_v2_daemon import HEAD, HOST, Exchange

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
