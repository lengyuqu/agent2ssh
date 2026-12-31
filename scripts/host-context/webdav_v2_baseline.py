#!/usr/bin/env python3
"""Pin V1 cross-device behavior with two independent vaults and loopback WebDAV.

Run with --helpers pointing to a directory containing the daemon binary.
Stdout is JSON Lines evidence. The unittest report goes to stderr.
"""

import argparse
from contextlib import ExitStack
from hashlib import sha256
import json
import os
from pathlib import Path
import unittest
from unittest.mock import patch
from uuid import uuid4

import live
from webdav import DAV, HOST, OBJECT, Sync

BASELINE = "webdav_context_base.json"
DOWNLOADS = "webdav-downloads"
STATUS = "webdav_sync_status.json"
VAULT = "secrets.enc"
TAGGED_HOST = "needs-credential"
TAG_PREFIX = "$agent2ssh-secret$:"
HOST_PROFILE = {"name": HOST, "host": "192.0.2.14", "user": "synthetic"}
SECOND_PROFILE = {"name": "second", "host": "192.0.2.14", "user": "other"}
HOST_ADDITIONS = {
    "a": {"name": "a-only", "host": "192.0.2.80", "user": "synthetic"},
    "b": {"name": "b-only", "host": "192.0.2.81", "user": "synthetic"},
}


def emit(**record):
    print(json.dumps(record, sort_keys=True), flush=True)


def changed(before, after):
    return sorted(path for path in before.keys() | after.keys() if before.get(path) != after.get(path))


def file_state(root):
    # Capture both config and HOME. Lock and log files are runtime bookkeeping.
    return {
        path.relative_to(root).as_posix(): sha256(path.read_bytes()).hexdigest()
        for path in root.rglob("*")
        if path.is_file() and path.suffix not in {".lock", ".log"}
    }


class CountingDAV(DAV):
    def do_PUT(self):
        self.server.put_attempts.append(self.path)
        super().do_PUT()


class Baseline(Sync):
    def setUp(self):
        # Sync uses unittest.enterContext, which was added in Python 3.11.
        if not hasattr(self, "enterContext"):
            stack = ExitStack()
            self.addCleanup(stack.close)
            self.enterContext = stack.enter_context
        super().setUp()
        self.dav.put_attempts = []
        self.dav.RequestHandlerClass = CountingDAV
        self.assertNotEqual(self.a.port, self.b.port)
        self.assertTrue(self.a.token != self.b.token, "daemon tokens must be independent")
        self.assertNotEqual(self.a.health["pid"], self.b.health["pid"])
        self.assertNotEqual(self.a.health["instance_id"], self.b.health["instance_id"])
        self.salts = {}
        for service in self.a, self.b:
            self.configure(service)
        self.assertTrue(self.salts["a"] != self.salts["b"], "vault salts must be independent")
        emit(case=self._testMethodName, event="independent_vaults", initialized=["a", "b"],
             distinct_salts=True, isolated_processes=True, isolated_homes=True)

    def service(self, name):
        root = self.root / name
        root.mkdir()
        home = root / "home"
        for directory in (home, home / "config", home / "data", home / "cache", home / "tmp"):
            directory.mkdir()
        service = live.Service(self.helpers / self.daemon, root / "config")
        # Service seeds shared MCP fixture keys. This baseline only uses per-device HTTP tokens.
        (service.directory / "mcp_bindings.json").unlink()
        original_child_env = live.child_env

        def isolated_env(config, port):
            retained = {"PATH", "SystemRoot", "SYSTEMROOT", "WINDIR"}
            env = original_child_env(config, port)
            return {
                **{key: value for key, value in env.items()
                   if key in retained or key.startswith("AGENT2SSH_")},
                "HOME": str(home),
                "USERPROFILE": str(home),
                "APPDATA": str(home / "config"),
                "LOCALAPPDATA": str(home / "data"),
                "XDG_CONFIG_HOME": str(home / "config"),
                "XDG_DATA_HOME": str(home / "data"),
                "XDG_CACHE_HOME": str(home / "cache"),
                "TMPDIR": str(home / "tmp"),
                "TEMP": str(home / "tmp"),
                "TMP": str(home / "tmp"),
            }

        self.addCleanup(service.stop)
        with patch("live.child_env", side_effect=isolated_env):
            service.start()
        self.assertIn("webdav.host_context.v1", service.health["capabilities"])
        return service

    def configure(self, service):
        path = service.directory / VAULT
        self.assertFalse(path.exists())
        unlocked = service.call(
            "/secrets/unlock", {"intent": "initialize", "password": uuid4().hex},
        )
        status = unlocked.get("status", unlocked)
        self.assertTrue(status["initialized"])
        self.assertTrue(status["unlocked"])
        vault = json.loads(path.read_text(encoding="utf-8"))
        self.assertEqual(vault["kdf"], "argon2id")
        self.assertEqual(vault["generation"], 0)
        self.salts[service.directory.parent.name] = vault["salt"]
        service.call("/webdav/config", {**self.target, "sync_password": self.password}, method="PUT")

    def hosts(self, service):
        path = service.directory / "hosts.json"
        if not path.exists():
            return {}
        return {host["name"]: host for host in json.loads(path.read_text(encoding="utf-8"))["hosts"]}

    def tag(self, service):
        reference = self.hosts(service)[TAGGED_HOST]["password"]
        self.assertTrue(reference.startswith(TAG_PREFIX))
        tag = reference.removeprefix(TAG_PREFIX)
        self.assertTrue(len(tag) == 22 and all(
            char.isascii() and (char.isalnum() or char in "-_") for char in tag
        ), "host credential must have a tagged reference")
        return tag

    def remote_state(self):
        return {path: (etag, sha256(data).hexdigest()) for path, (etag, data) in self.dav.objects.items()}

    def round(self, name, device, action, *, http=200, code=None, put=0, refusal=None,
              local_changes=(), **options):
        service = self.a if device == "a" else self.b
        before = {side: file_state(s.directory.parent) for side, s in (("a", self.a), ("b", self.b))}
        remote = self.remote_state()
        attempts, commits = len(self.dav.put_attempts), len(self.dav.writes)
        status, body = live.request(
            service.port, "/webdav/" + action, token=service.token,
            body={"expected_target": self.target, **options},
        )
        after = {side: file_state(s.directory.parent) for side, s in (("a", self.a), ("b", self.b))}
        changes = {side: changed(before[side], after[side]) for side in before}
        remote_after = self.remote_state()
        remote_changes = changed(remote, remote_after)
        puts = self.dav.put_attempts[attempts:]
        writes = self.dav.writes[commits:]
        error = body.get("error", "")
        reason_name, reason_text = refusal or (None, None)
        reason_verified = reason_text in error if reason_text is not None else None
        emit(case=name, device=device, action=action, http=status, code=body.get("code"),
             put_attempts=len(puts), committed_puts=len(writes), local_changes=changes,
             remote_changes=remote_changes, remote_before=remote, remote_after=remote_after,
             refusal_reason=reason_name, refusal_matches=reason_verified,
             sync_effect=body.get("sync_effect"), last_action=body.get("last_action"))

        self.assertEqual(status, http, name)
        self.assertEqual(body.get("code"), code, name)
        if refusal:
            self.assertTrue(reason_verified, f"{name}: expected refusal for {reason_name}")
        self.assertEqual(puts, [OBJECT] * put, name)
        self.assertEqual([path for path, _ in writes], [OBJECT] * put, name)
        self.assertEqual(remote_changes, [OBJECT] if put else [], name)
        if put and OBJECT in remote:
            self.assertNotEqual(remote[OBJECT][0], remote_after[OBJECT][0], name)
            self.assertNotEqual(remote[OBJECT][1], remote_after[OBJECT][1], name)
        inactive = "b" if device == "a" else "a"
        self.assertEqual(changes[inactive], [], name)

        # A download or failed restore writes operational metadata without applying data.
        operational = f"config/{STATUS}"
        downloads = [path for path in changes[device] if path.startswith(f"config/{DOWNLOADS}/")]
        backups = [path for path in changes[device] if path.startswith("config/backups/")]
        data_changes = [path for path in changes[device]
                        if path != operational and path not in downloads and path not in backups]
        self.assertEqual(data_changes, sorted(f"config/{path}" for path in local_changes), name)
        if action == "pull":
            path = f"config/{DOWNLOADS}/{body['id']}.backup"
            self.assertEqual(downloads, [path], name)
            self.assertEqual(after[device][path], remote_after[OBJECT][1], name)
            self.assertEqual(body["remote_path"], self.target["remote_path"], name)
        else:
            self.assertEqual(downloads, [], name)
        if action == "restore" and status == 200:
            self.assertTrue(backups, name)
            self.assertTrue((service.directory / "backups" / body["backup_id"]).is_dir(), name)
        else:
            self.assertEqual(backups, [], name)
        self.assertIn(operational, changes[device], name)
        saved_status = json.loads((service.directory / STATUS).read_text(encoding="utf-8"))
        self.assertEqual(saved_status["lastSuccess"], status == 200, name)
        self.assertEqual(saved_status["lastAction"], {
            "pull": "download", "restore": "restore", "push": "upload",
        }[action], name)
        if put:
            self.assertTrue(body["last_success"], name)
            self.assertEqual(body["last_action"], "upload", name)
            # sync_effect was added after the 2655 package.
            self.assertIn(body.get("sync_effect"), (None, "uploaded"), name)
        return body

    def test_tagged_restores(self):
        profile = {"name": TAGGED_HOST, "host": "192.0.2.45", "user": "fixture",
                   "password": uuid4().hex}
        different_password = uuid4().hex
        self.assertNotEqual(profile["password"], different_password)
        self.a.put_host(profile)
        source_tag = self.tag(self.a)
        note = self.add(self.a, "synthetic backup note")
        self.patch(self.a, sudo="available")
        self.round("tagged_source_backup", "a", "push", put=1, local_changes=(BASELINE,))
        self.assertEqual(self.hosts(self.b), {})
        same_password_tag = None
        for case in ("empty_vault", "same_password_distinct_tag", "different_password"):
            with self.subTest(case=case):
                target_tag = "no matching entry"
                if case == "same_password_distinct_tag":
                    self.b.put_host(profile)
                    same_password_tag = target_tag = self.tag(self.b)
                    self.assertTrue(source_tag != target_tag, "equal passwords must have different local tags")
                elif case == "different_password":
                    self.b.put_host({**profile, "password": different_password}, original=TAGGED_HOST)
                    target_tag = self.tag(self.b)
                    self.assertTrue(target_tag not in (source_tag, same_password_tag),
                                    "the changed password must have a new local tag")
                download = self.round(case, "b", "pull")
                self.round(
                    case, "b", "restore", http=500, code="webdav_storage_error",
                    refusal=(
                        "credential entry missing" if case == "empty_vault" else "credential tag mismatch",
                        f"host '{TAGGED_HOST}' password (account host:{TAGGED_HOST}): "
                        f"expected tag {source_tag}, store has {target_tag}",
                    ),
                    download_id=download["id"],
                )

        self.a.put_host(HOST_ADDITIONS["a"])
        self.assertIn("a-only", self.hosts(self.a))
        restore = self.round("same_vault_control", "a", "restore",
                             local_changes=("hosts.json", BASELINE, "host_context/bindings.json",
                                            "host_context/memory-v1.json"))
        self.assertEqual(restore["source"], "remote")
        self.assertTrue(self.tag(self.a) == source_tag, "restore must retain the source reference")
        self.assertNotIn("a-only", self.hosts(self.a))
        self.assertEqual(self.read(self.a, note)["body"], "synthetic backup note")

    def test_independent_catalogs(self):
        self.b.put_host(HOST_PROFILE)
        self.b.put_host(SECOND_PROFILE)
        self.add(self.a, "synthetic note from A")
        self.add(self.b, "synthetic note from B")
        self.assertNotEqual(self.info(self.a)["binding"], self.info(self.b)["binding"])
        self.round("independent_catalogs_initial_upload", "a", "push", sync_context=True,
                   put=1, local_changes=(BASELINE,))
        self.round("independent_catalogs", "b", "push", sync_context=True, http=409,
                   code="webdav_sync_conflict", refusal=("remote settings changed", "sync conflict: remote settings changed"))

    def test_divergent_after_common_baseline(self):
        note = self.add(self.a, "synthetic note in the common baseline")
        self.round("common_baseline_backup", "a", "push", put=1, local_changes=(BASELINE,))
        self.round("common_baseline_restore", "b", "restore",
                   local_changes=("hosts.json", BASELINE, "host_context/memory-v1.json",
                                  "host_context/bindings.json", "host_context/profiles.json"))
        self.assertEqual(self.read(self.b, note)["body"], self.read(self.a, note)["body"])
        source_base, target_base = (
            json.loads((s.directory / BASELINE).read_text(encoding="utf-8")) for s in (self.a, self.b)
        )
        for digest in ("digest", "config_digest"):
            self.assertEqual(target_base[digest], source_base[digest])
        self.a.put_host(HOST_ADDITIONS["a"])
        self.b.put_host(HOST_ADDITIONS["b"])
        self.patch(self.b, su="unavailable")
        self.round("divergent_a_upload", "a", "push", sync_context=True, put=1,
                   local_changes=(BASELINE,))
        self.round("divergent_b_refusal", "b", "push", sync_context=True, http=409,
                   code="webdav_sync_conflict", refusal=("remote settings changed", "sync conflict: remote settings changed"))
        self.assertEqual(set(self.hosts(self.a)), {HOST, "second", "a-only"})
        self.assertEqual(set(self.hosts(self.b)), {HOST, "second", "b-only"})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--helpers", type=Path, required=True)
    args = parser.parse_args()
    Baseline.helpers = args.helpers.resolve()
    Baseline.daemon = "agent2ssh-daemon.exe" if os.name == "nt" else "agent2ssh-daemon"
    binary = Baseline.helpers / Baseline.daemon
    if not binary.is_file():
        parser.error(f"daemon binary does not exist: {binary}")
    with binary.open("rb") as daemon:
        digest = sha256()
        for chunk in iter(lambda: daemon.read(1024 * 1024), b""):
            digest.update(chunk)
    emit(event="baseline", daemon_sha256=digest.hexdigest())
    suite = unittest.TestSuite(Baseline(test) for test in (
        "test_tagged_restores", "test_independent_catalogs", "test_divergent_after_common_baseline",
    ))
    return 0 if unittest.TextTestRunner(verbosity=2).run(suite).wasSuccessful() else 1


if __name__ == "__main__":
    raise SystemExit(main())
