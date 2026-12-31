#!/usr/bin/env python3
"""Exercise the real WebDAV V2 CLI, two daemons and disposable WebDAV."""
import argparse
import json
import os
import subprocess
import sys
import unittest
from pathlib import Path
from uuid import uuid4

import live
from webdav_v2_daemon import HEAD, HOST, Exchange, Server


class ListingServer(Server):
    def do_PROPFIND(self):
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if self.headers.get("Depth") != "1" or not self.path.endswith("/backups/"):
            return self.respond(403)
        paths = sorted(path for path in self.server.objects if path.startswith(self.path))
        children = "".join(f"<D:response><D:href>{path}</D:href></D:response>" for path in paths)
        self.respond(207, f'<D:multistatus xmlns:D="DAV:">{children}</D:multistatus>'.encode())


class CliExchange(Exchange):
    def setUp(self):
        super().setUp()
        self.dav.RequestHandlerClass = ListingServer
        self.sensitive = [self.password, *(self.masters.values()), self.a.token, self.b.token,
                          self.a.alt_token, self.b.alt_token]

    def cli(self, s, *args, code=0, prefix=("webdav", "v2"), overrides=None):
        env = live.child_env(s.directory, s.port, **(overrides or {}))
        command = [self.cli_bin, *prefix, *args, "--json"]
        result = subprocess.run(command, check=False, env=env, capture_output=True, text=True, timeout=45)
        for marker in self.sensitive:
            self.assertFalse(marker in result.stdout or marker in result.stderr, "CLI disclosed a fixture value")
        self.assertEqual(result.returncode, code, result.stderr)
        return json.loads(result.stdout)

    def submit(self, s, plan, request_id=None, code=0, decisions=None):
        args = ["apply", "--plan-id", plan["plan_id"], "--scope", ",".join(plan["scope"]),
                "--request-id", request_id or str(uuid4())]
        if decisions is not None:
            path = self.root / "reviewed-decisions.json"
            path.write_text(json.dumps(decisions), encoding="utf-8")
            args.extend(["--decisions-file", str(path)])
        return self.cli(s, *args, code=code)

    def lookup(self, s, request_id):
        return self.cli(s, "operation", "--request-id", request_id)

    def test_cli_and_daemon_exchange_partial_and_resolved_changes(self):
        a, b = self.a, self.b
        self.assertEqual(self.cli(a, "configure", "--url", self.url, "--remote-path", HEAD,
                                  "--sync-password-env", "AGENT2SSH_TEST_SYNTHETIC_SYNC",
                                  overrides={"AGENT2SSH_TEST_SYNTHETIC_SYNC": self.password})[
                                      "expected_target"], self.targets[a])

        def edit_password(service):
            password = uuid4().hex
            self.sensitive.append(password)
            service.put_host({"name": HOST, "host": "192.0.2.14", "user": "synthetic",
                              "password": password}, original=HOST)

        edit_password(a)
        shared = self.add(a, "CLI-created dataset, native reader")
        plan = self.cli(a, "diff", "--action", "join")
        self.assertEqual(self.writes(), 0)
        created = self.submit(a, plan)
        self.assertEqual(created["remote"]["status"], "verified_head")
        self.apply(b, self.plan(b, "join"))
        self.assertEqual(self.read(b, shared)["body"], "CLI-created dataset, native reader")
        self.assertNotEqual(self.hosts(a)[HOST]["password"], self.hosts(b)[HOST]["password"])

        edit_password(a)
        edit_password(b)
        independent = self.add(b, "independent despite conflict")
        self.apply(a, self.plan(a))
        plan = self.cli(b, "plan")
        self.assertEqual([c["reason"] for c in plan["conflicts"]], ["credential_changed"])
        tag_before = self.hosts(b)[HOST]["password"]
        partial = self.submit(b, plan)
        self.assertEqual(partial["status"], "partial")
        self.assertEqual(partial["remaining"]["conflicts"], 1)
        self.assertEqual(self.hosts(b)[HOST]["password"], tag_before)
        self.assertEqual(self.lookup(b, partial["operation_id"]), partial)
        self.assertEqual(self.cli(b, "status")["state"], "conflict")
        self.apply(a, self.plan(a))
        self.assertEqual(self.read(a, independent)["body"], "independent despite conflict")

        plan = self.cli(b, "plan")
        selection = [{"conflict_id": plan["conflicts"][0]["conflict_id"],
                      "choice": {"type": "use_remote"}}]
        result = self.submit(b, plan, decisions=selection)
        self.assertEqual(result["status"], "completed")
        self.assertNotEqual(self.hosts(b)[HOST]["password"], tag_before)

    def test_backup_restore_undo_and_legacy_cli_migration(self):
        a, b = self.a, self.b
        self.apply(a, self.plan(a, "join"))
        joined = self.submit(b, self.cli(b, "plan", "--action", "join"))
        self.assertEqual(joined["sync_effect"], "received")
        memo = self.add(a, "CLI backup and restore")
        plan = self.cli(a, "backup", "plan")
        request_id = str(uuid4())
        writes_before = self.writes()
        receipt = self.submit(a, plan, request_id)
        self.assertEqual(receipt["remote"]["status"], "verified_backup")
        self.assertEqual(self.submit(a, plan, request_id), receipt)
        self.assertEqual(self.submit(a, plan, code=1)["error"]["code"], "plan_stale")
        listing = self.cli(b, "backup", "list")
        backup_id = receipt["remote"]["backup_id"]
        self.assertEqual([backup["backup_id"] for backup in listing["backups"]], [backup_id])
        self.assertEqual(self.action(b, "backups"), listing)
        download = self.cli(b, "download", "backup", backup_id)
        restore = self.cli(b, "restore", "--download-id", download["download_id"])
        self.assertEqual(self.info(b)["memory"]["count"], 0)
        restored = self.submit(b, restore)
        self.assertEqual(restored["local"], "applied")
        self.assertEqual(self.read(b, memo)["body"], "CLI backup and restore")
        undone = self.cli(b, "undo", "--request-id", restored["operation_id"])
        self.assertTrue(undone["undone"])
        self.assertEqual(self.info(b)["memory"]["count"], 0)
        self.reconnect(b)
        self.assertEqual(self.cli(b, "undo", "--request-id", restored["operation_id"]), undone)
        self.assertEqual(self.writes(), writes_before)

        legacy_url = self.url + "/archive"
        overrides = {"AGENT2SSH_SYNC_PASSWORD": self.password}
        legacy = ("webdav", "legacy")
        self.cli(a, "push", "--url", legacy_url, prefix=legacy, overrides=overrides)
        marker = self.dav.objects["/archive/sync_version.json"]
        # The daemon, rather than the V2 CLI process, reads V1 migration settings.
        live.private_text(b.directory / "webdav.toml", f'url = "{legacy_url}"\n'
                          f'sync_password = "{self.password}"\n')
        download = self.cli(b, "download", "legacy-cli", "--url", legacy_url)
        restored = self.submit(b, self.cli(b, "restore", "--download-id", download["download_id"]))
        self.assertEqual(restored["status"], "completed")
        self.assertEqual(self.read(b, memo)["body"], "CLI backup and restore")
        self.assertEqual(self.dav.objects["/archive/sync_version.json"], marker)
        self.assertEqual(self.writes(), writes_before)

    def test_desktop_v1_import_exposes_missing_material_without_modifying_original(self):
        a, b = self.a, self.b
        for s in (a, b):
            s.call("/webdav/config", {**self.target, "sync_password": self.password}, method="PUT")
        password = uuid4().hex
        self.sensitive.append(password)
        a.put_host({"name": HOST, "host": "192.0.2.14", "user": "synthetic",
                    "password": password}, original=HOST)
        memo = self.add(a, "legacy desktop V1")
        a.call("/webdav/push", {"expected_target": self.target})
        path = "/" + self.target["remote_path"]
        original = self.dav.objects[path]
        copy = b.call("/webdav/pull", {"expected_target": self.target})
        download = self.cli(b, "download", "legacy-desktop", copy["id"])
        self.assertGreater(download["needs_credentials"], 0)
        self.assertFalse((b.directory / "hosts.json").exists())
        preview = self.cli(b, "restore", "--download-id", download["download_id"])
        receipt = self.submit(b, preview)
        self.assertEqual(receipt["status"], "partial")
        self.assertGreater(receipt["remaining"]["needs_credentials"], 0)
        self.assertFalse(self.hosts(b)[HOST].get("password"))
        self.assertEqual(self.read(b, memo)["body"], "legacy desktop V1")
        self.assertEqual(self.dav.objects[path], original)
        self.assertEqual(self.writes(), 0)

    def test_rotate_passphrase_and_recover_original_request(self):
        a = self.a
        self.apply(a, self.plan(a, "join"))
        new_passphrase = uuid4().hex
        self.sensitive.append(new_passphrase)
        request_id = str(uuid4())
        self.dav.lose_readback = True
        pending = self.cli(a, "rotate", "--request-id", request_id,
                           "--new-sync-password-env", "AGENT2SSH_TEST_SYNTHETIC_SYNC",
                           overrides={"AGENT2SSH_TEST_SYNTHETIC_SYNC": new_passphrase})
        self.assertEqual(pending["status"], "outcome_unknown")
        self.assertEqual(self.writes(), 2)
        self.dav.fail_read = False
        self.reconnect(a)
        receipt = self.cli(a, "rotate", "--request-id", request_id)
        self.assertEqual(receipt["status"], "completed")
        self.assertEqual(self.cli(a, "rotate", "--request-id", request_id), receipt)
        self.assertGreater(self.cli(a, "download", "backup", receipt["backup_id"])["objects"], 0)
        self.assertEqual(self.cli(a, "status")["state"], "in_sync")
        self.assertEqual(self.writes(), 2)

    def test_unknown_reply_restart_lookup_and_selected_daemon_only(self):
        a, b = self.a, self.b
        plan = self.cli(a, "plan", "--action", "join")
        request_id = str(uuid4())
        self.dav.lose_readback = True
        unknown = self.submit(a, plan, request_id)
        self.assertEqual(unknown["status"], "outcome_unknown")
        self.assertEqual(unknown["operation_id"], request_id)
        self.assertEqual(self.writes(), 1)
        self.dav.fail_read = False
        a.stop()
        offline = self.cli(a, "operation", "--request-id", request_id, code=1)
        self.assertEqual(offline["error"]["code"], "daemon_unavailable")
        a.start()
        a.call("/secrets/unlock", {"intent": "unlock", "password": self.masters[a]})
        resolved = self.lookup(a, request_id)
        self.assertEqual(resolved["status"], "completed")
        self.assertEqual(self.submit(a, plan, request_id), resolved)
        self.assertEqual(self.writes(), 1)
        self.assertEqual(self.cli(b, "operation", "--request-id", request_id, code=1)["error"]["code"],
                         "operation_not_found")

        live.private_text(a.directory / "remotes.toml", '[[remotes]]\nalias = "other"\n'
                          f'url = "http://127.0.0.1:{b.port}"\ntoken = "{b.token}"\n')
        self.assertEqual(self.cli(a, "config", prefix=("--daemon", "other", "webdav", "v2"))[
                             "expected_target"], self.targets[b])
        live.private_text(a.directory / "remotes.toml", '[[remotes]]\nalias = "other"\n'
                          f'url = "http://127.0.0.1:{b.port}"\ntoken = "{b.alt_token}"\n')
        rejected = self.cli(a, "status", code=1, prefix=("--daemon", "other", "webdav", "v2"))
        self.assertEqual(rejected["error"]["code"], "access_denied")
        rejected = self.cli(a, "status", code=1, prefix=("--daemon", "other", "webdav", "legacy"))
        self.assertEqual(rejected["error"]["code"], "unsupported")
        self.assertEqual(self.writes(), 1)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--helpers", type=Path, required=True, help="Directory containing the daemon")
    parser.add_argument("--cli", type=Path, help="Built CLI, if outside the helpers directory")
    args = parser.parse_args()
    live.TIMEOUT = 45
    CliExchange.helpers = args.helpers.resolve()
    suffix = ".exe" if os.name == "nt" else ""
    CliExchange.daemon = "agent2ssh-daemon" + suffix
    CliExchange.cli_bin = (args.cli or CliExchange.helpers / ("agent2ssh" + suffix)).resolve()
    names = [name for name in vars(CliExchange) if name.startswith("test_")]
    result = unittest.TextTestRunner(verbosity=2).run(unittest.TestSuite(CliExchange(name) for name in names))
    sys.exit(not result.wasSuccessful())
