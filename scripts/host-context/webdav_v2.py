#!/usr/bin/env python3
"""Run independent WDV-18 verification against real, isolated Agent2SSH helpers."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from hashlib import sha256
import http.client
import json
import os
import sys
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch
from uuid import uuid4

import live
from fixtures_v2.dav import Dav
from fixtures_v2.oracle import ObservationMismatch, Secrets, expect_auth, expect_inventory, expect_outcome, snapshot
from fixtures_v2.ssh import Endpoint, Proxy
from run import entry_target, memory_selection, memory_write, profile_write

HEAD = "/dataset-v2/matrix/head.a2ssh-v2"
OTHER_HEAD = "/dataset-v2/other/head.a2ssh-v2"
V2 = "/webdav/v2/"
HOST = "shared"
SCOPE = ["connection", "group", "proxy", "profile", "memory", "managed_key",
         "credential", "snippet", "playbook", "preference"]
BUSINESS = ("hosts.json", "secrets.enc", "host_context/profiles.json", "host_context/memory-v1.json",
            "snippets.json", "playbooks.toml", "app_preferences.json", "approval_policies.toml",
            "known_hosts.json")


def emit(**record):
    print(json.dumps(record, sort_keys=True), flush=True)


child_env = live.child_env


def isolated(config, port, **overrides):
    env = child_env(config, port, **overrides)
    home = config.parent / "home"
    tmp = home / "tmp"
    tmp.mkdir(mode=0o700, parents=True, exist_ok=True)
    keep = {"PATH", "SYSTEMROOT", "SystemRoot", "WINDIR"}
    return {**{k: v for k, v in env.items() if k in keep or k.startswith("AGENT2SSH_")},
            **dict.fromkeys(("HOME", "USERPROFILE", "APPDATA", "LOCALAPPDATA", "XDG_CONFIG_HOME",
                            "XDG_DATA_HOME", "XDG_CACHE_HOME"), str(home)),
            **dict.fromkeys(("TMPDIR", "TEMP", "TMP"), str(tmp)),
            "AGENT2SSH_ALLOW_HTTP_WEBDAV": "1", "NO_PROXY": "127.0.0.1"}


class Matrix(unittest.TestCase):
    def setUp(self):
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        self.root = Path(self.stack.enter_context(tempfile.TemporaryDirectory(prefix="wdv18-", dir="/tmp" if sys.platform == "darwin" else None)))
        self.dav = self.stack.enter_context(live.running(Dav()))
        self.secrets = Secrets()
        self.password = self.secret("sync password")
        self.masters = {}
        self.targets = {}
        self.dev = []

    def secret(self, name):
        return self.secrets.remember(name, uuid4().hex)

    def helper(self, name, old=False):
        directory = self.legacy_helpers if old else self.helpers
        return directory / (name + (".exe" if os.name == "nt" else ""))

    def start(self, service):
        with patch("live.child_env", return_value=isolated(service.directory, service.port)):
            service.start()

    def device(self, name, *, path=HEAD, old=False):
        parent = self.root / name
        parent.mkdir(mode=0o700)
        service = live.Service(self.helper("agent2ssh-daemon", old), parent / "config")
        service.name = name
        self.addCleanup(service.stop)
        self.dev.append(service)
        self.start(service)
        self.assertEqual("webdav.dataset.v2" in service.health["capabilities"], not old)
        self.assertFalse((service.directory / "secrets.enc").exists())
        self.masters[service] = self.secret(f"{name} master password")
        self.call(service, "/secrets/unlock", {"intent": "initialize", "password": self.masters[service]})
        if not old:
            self.configure(service, path)
        return service

    def reconnect(self, service):
        service.stop()
        old = service.health["instance_id"]
        self.start(service)
        self.assertNotEqual(service.health["instance_id"], old)
        self.call(service, "/secrets/unlock", {"intent": "unlock", "password": self.masters[service]})
        self.targets[service] = self.v2(service, "config")["expected_target"]

    def configure(self, service, path=HEAD, *, password=None):
        body = {"enabled": True, "url": self.dav.url, "remote_path": path[1:]}
        if service not in self.targets or password is not None:
            body["sync_password"] = password or self.password
        self.targets[service] = self.v2(service, "config", body, method="PUT")["expected_target"]

    def call(self, service, path, body=None, *, method=None, expected=200, code=None, scoped=False, instance=None):
        headers = {"Authorization": f"Bearer {service.alt_token if scoped else service.token}",
                   "X-Agent2SSH-Workflow-Instance": instance or service.health["instance_id"]}
        if body is not None:
            headers["Content-Type"] = "application/json"
            body = json.dumps(body, ensure_ascii=False).encode()
        conn = http.client.HTTPConnection("127.0.0.1", service.port, timeout=45)
        try:
            conn.request(method or ("POST" if body is not None else "GET"), path, body, headers)
            reply = conn.getresponse()
            data = reply.read()
        finally:
            conn.close()
        self.secrets.check(path, data)
        value = json.loads(data) if "json" in reply.getheader("Content-Type", "") else {}
        actual_code = value.get("code") if isinstance(value, dict) else None
        if isinstance(value, dict) and isinstance(value.get("error"), dict):
            actual_code = value["error"].get("code", actual_code)
        self.assertIn(reply.status, expected if isinstance(expected, tuple) else (expected,),
                      f"{path}: HTTP {reply.status} code={actual_code}")
        if code is not None:
            self.assertEqual(actual_code, code, path)
        return value

    def v2(self, service, action, body=None, **options):
        return self.call(service, V2 + action, body, **options)

    def plan(self, service, operation="sync", *, scope=SCOPE, **params):
        checks = {k: params.pop(k) for k in ("expected", "code") if k in params}
        return self.v2(service, "plan", {"operation": operation, "expected_target": self.targets[service],
                                        "scope": scope, **params}, **checks)

    def request(self, plan, decisions=()):
        return {"plan_id": plan["plan_id"], "operation_id": str(uuid4()),
                "confirmed_scope": plan["scope"], "decisions": list(decisions)}

    def apply(self, service, plan=None, *, operation="sync", decisions=(), status="completed", verified=None):
        request = self.request(plan or self.plan(service, operation), decisions)
        receipt = self.v2(service, "apply", request)
        if verified is None:
            self.assertEqual(receipt["status"], status, f"code={receipt['error']}, remaining={receipt['remaining']}")
        else:
            expect_outcome(receipt, status, verified)
        counts = self.head_counts()
        self.assertEqual(self.v2(service, "operations/" + request["operation_id"]), receipt)
        self.assertEqual(self.v2(service, "apply", request), receipt)
        self.assertEqual(self.head_counts(), counts, "receipt replay wrote to HEAD")
        return receipt

    def head_counts(self):
        return self.dav.attempts[HEAD], self.dav.commits[HEAD]

    def report(self, **facts):
        emit(case=self._testMethodName, head_attempts=self.dav.attempts[HEAD],
             head_commits=self.dav.commits[HEAD], **facts)

    def put(self, service, name, *, address="192.0.2.17", user="alpha", original=None, **fields):
        body = {"host": {"name": name, "host": address, "user": user, **fields},
                "intent": "create" if original is None else "update"}
        if original:
            body["original_name"] = original
        return self.call(service, "/hosts", body, method="PUT")

    def file_hosts(self, service):
        path = service.directory / "hosts.json"
        return {row["name"]: row for row in json.loads(path.read_bytes())["hosts"]} if path.exists() else {}

    def inventory(self, service):
        return {alias: (host["host"], host.get("user"), host.get("jump_host"))
                for alias, host in self.file_hosts(service).items()}

    def identity(self, service, alias=HOST):
        data = self.file_hosts(service)[alias]["_host_context"]
        return data["connection_id"], data["epoch"]

    def group(self, service, name):
        return self.call(service, "/host-groups", {"id": name, "name": name.title(),
                                                   "color": "#64748B", "sort_order": 5})

    def info(self, service, alias=HOST):
        return self.call(service, "/host-context/get", {"host": alias})

    def profile(self, service, **fields):
        return self.call(service, "/host-context/patch", profile_write(self.info(service), uuid4().hex, fields, HOST))

    def memo(self, service, body, *, action="create", base=None):
        attrs = entry_target(base) if base else {}
        if action in {"create", "replace"}:
            attrs.update(title="Fixture memory", body=body)
        return self.call(service, "/host-context/memory/write",
                         memory_write(self.info(service)["binding"], uuid4().hex, action, HOST, **attrs))

    def memory(self, service, item, *, revision=None):
        attrs = {"entry_id": item["entry_id"]}
        if revision is not None:
            attrs["revision"] = revision
        return self.call(service, "/host-context/memory/read",
                         memory_selection(self.info(service)["binding"], HOST, **attrs))

    def page(self, service, **options):
        return self.call(service, "/host-context/memory/search",
                         memory_selection(self.info(service)["binding"], HOST, include_archived=True, **options))

    def no_write_round(self, *services):
        before = self.head_counts()
        for service in services:
            receipt = self.apply(service, verified=False)
            self.assertEqual(receipt["sync_effect"], "unchanged")
            self.assertEqual(self.v2(service, "status")["state"], "in_sync")
        self.assertEqual(self.head_counts(), before)

    def test_t01_t03_independent_vault_and_live_authentication(self):
        passwd = self.secret("SSH login alpha")
        other = self.secret("SSH login beta")
        proxy_password = self.secret("proxy password")
        ssh = self.stack.enter_context(live.running(Endpoint({"alpha": passwd, "beta": other})))
        proxy = self.stack.enter_context(live.running(Proxy(ssh, "proxy-account", proxy_password)))
        a, b = (self.device(side) for side in ("a", "b"))
        self.assertTrue(self.masters[a] != self.masters[b])
        salts = [json.loads((side.directory / "secrets.enc").read_bytes())["salt"] for side in (a, b)]
        self.assertTrue(salts[0] != salts[1])
        group = self.group(a, "fleet")
        self.call(a, "/proxies", {"id": "relay", "name": "Relay", "protocol": "http", "host": "127.0.0.1",
                                   "port": proxy.port, "username": "proxy-account", "password": proxy_password})
        self.put(a, HOST, address="127.0.0.1", port=ssh.port, group=group["id"], proxy_id="relay",
                 password=passwd)
        self.put(a, "same-endpoint-other-user", address="127.0.0.1", port=ssh.port, user="beta", password=other)
        self.profile(a, sudo="available", su="unavailable")
        memory = self.memo(a, "Verified across independent vaults.")
        self.trust(a, HOST, expected=False)
        self.review_synthetic_routes(a)
        preferences = b.directory / "app_preferences.json"
        preferences.write_text('{"fixturePrivateSetting":"preserve-me"}', encoding="utf-8")
        self.apply(a, operation="join", verified=True)
        counts = self.head_counts()
        before = snapshot(b.directory, BUSINESS)
        plan = self.plan(b, "join")
        self.assertEqual(snapshot(b.directory, BUSINESS), before)
        self.assertEqual(self.head_counts(), counts)
        self.apply(b, plan, verified=False)
        self.assertEqual(self.head_counts(), counts)
        expect_inventory(self.inventory(b), {HOST: ("127.0.0.1", "alpha", None),
                         "same-endpoint-other-user": ("127.0.0.1", "beta", None)})
        imported = self.file_hosts(b)[HOST]
        self.assertEqual(self.identity(a), self.identity(b))
        self.assertFalse(imported["ai_allowed"])
        group_row = next(row for row in self.call(b, "/host-groups") if row["id"] == imported["group"])
        self.assertEqual((group_row["name"], group_row["color"], group_row["sort_order"]), ("Fleet", "#64748B", 5))
        relay = self.call(b, "/proxies")
        self.assertEqual([(row["id"], row["username"], row["port"]) for row in relay],
                         [(imported["proxy_id"], "proxy-account", proxy.port)])
        with self.subTest(check="profile and memory"):
            self.assertEqual(self.info(b)["memory"]["count"], 1)
            self.assertEqual(self.memory(b, memory)["body"], "Verified across independent vaults.")
            profile = self.info(b)["profile"]
            self.assertEqual((profile["sudo"], profile["su"]), ("available", "unavailable"))
        self.assertEqual(json.loads(preferences.read_bytes()), {"fixturePrivateSetting": "preserve-me"})
        self.assertTrue(self.file_hosts(a)[HOST]["password"] != imported["password"])
        self.reconnect(b)
        blocked = {"host": HOST, "command": "printf wdv18-auth"}
        before = len(ssh.events)
        blocked_result = self.call(b, "/exec", blocked, expected=400)
        self.assertIn("restricted to human operators", blocked_result["error"])
        self.assertEqual(len(ssh.events), before)
        self.trust(b, HOST, expected=False)
        self.trust(b, "same-endpoint-other-user", expected=True)
        self.review_synthetic_routes(b)
        for alias, user in ((HOST, "alpha"), ("same-endpoint-other-user", "beta")):
            row = self.file_hosts(b)[alias]
            safe = {key: row[key] for key in ("port", "group", "proxy_id") if row.get(key) is not None}
            self.put(b, alias, original=alias, address="127.0.0.1", user=user, ai_allowed=True, **safe)
            before = len(ssh.events)
            result = self.call(b, "/exec", {**blocked, "host": alias})
            self.assertEqual((result["exit_code"], result["stdout"]), (0, "wdv18-auth"))
            expect_auth(set(ssh.events[before:]), {(user, "password", True)})
        self.assertIn(True, proxy.accepted)
        self.no_write_round(a, b)
        self.report(independent_vaults=2, authenticated_accounts=2, proxy_authenticated=True, host_trust_local=True)

    def review_synthetic_routes(self, service, aliases=(HOST, "same-endpoint-other-user")):
        # Both synthetic accounts use a single loopback server. Explicit trust
        # enrollment suspends their prior bindings. Test the normal review flow.
        for alias in aliases:
            self.assertEqual(self.file_hosts(service)[alias]["host"], "127.0.0.1")
            self.call(service, "/host-context/get", {"host": alias}, expected=409, code="binding_suspended")
            review = self.call(service, "/desktop/host-context/route/review", {"host": alias})
            self.assertEqual(review["host"], alias)
            self.call(service, "/desktop/host-context/route/confirm",
                      {"host": alias, "review_token": review["review_token"]})

    def trust(self, service, alias, *, expected):
        received = self.call(service, f"/hosts/{alias}/fingerprint", {})
        self.assertEqual(received["trusted"], expected)
        if not expected:
            self.call(service, f"/hosts/{alias}/trust", {"address": received["address"],
                      "expected_fingerprint_sha256": received.get("expectedFingerprintSha256"),
                      "host_key_algorithm": received["hostKeyAlgorithm"],
                      "fingerprint_sha256": received["fingerprintSha256"]})

    def test_t03_independent_su_slot(self):
        a, b = self.device("a"), self.device("b")
        self.put(a, HOST, password=self.secret("login also used for sudo"))
        route = "/desktop/host-privileges"

        def state(service):
            return self.call(service, route + "/state", {"host": HOST})

        def replace():
            host = next(h for h in self.call(a, "/hosts") if h["name"] == HOST)
            request = {"intent": "update", "original_name": HOST, "expected": host, "host": host}
            self.call(a, route, {"write": request, "expected_revision": state(a)["revision"],
                      "action": "replace", "replacement": self.secret(str(uuid4()))}, method="PUT")

        def references(service):
            host = self.file_hosts(service)[HOST]
            return host["password"], host["su_password"]["credential"]["reference"]

        replace()
        for service in a, b:
            self.apply(service, operation="join")
            self.assertEqual(state(service)["su_password"], "configured")
        original = references(b)
        self.assertTrue(len(set(original + references(a))) == 4)
        replace()
        self.apply(a, verified=True)
        self.apply(b, verified=False)
        self.reconnect(b)
        self.assertEqual(state(b)["su_password"], "configured")
        changed = references(b)
        self.assertTrue(changed[0] == original[0] and changed[1] != original[1])
        self.no_write_round(a, b)
        self.report(su_configured=True, separate_slots=True, login_unchanged=True)

    def test_t03_protected_key_collision_and_lock(self):
        from base64 import b64decode
        from cryptography.hazmat.primitives import serialization as enc
        from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

        ssh = self.stack.enter_context(live.running(Endpoint({})))
        a, b = self.device("a"), self.device("b")
        unlock = self.secret("protected synthetic key")
        for service in a, b:
            (service.directory / "keys").mkdir(exist_ok=True)
        key = Ed25519PrivateKey.generate()
        public = key.public_key().public_bytes(enc.Encoding.OpenSSH, enc.PublicFormat.OpenSSH)
        ssh.keys["alpha"] = b64decode(public.split()[1])
        source = a.directory / "keys" / "managed"
        source.write_bytes(key.private_bytes(enc.Encoding.PEM, enc.PrivateFormat.OpenSSH,
                                             enc.BestAvailableEncryption(unlock.encode())))
        source.chmod(0o600)
        source.with_suffix(".pub").write_bytes(public)
        occupied = b.directory / "keys" / "MANAGED"
        original = b"existing private local file"
        occupied.write_bytes(original)
        self.put(a, HOST, address="127.0.0.1", port=ssh.port, key_path=str(source), passphrase=unlock)
        self.apply(a, operation="join", verified=True)
        self.apply(b, operation="join", verified=False)
        target = Path(self.file_hosts(b)[HOST]["key_path"])
        self.assertEqual(target.parent.resolve(), (b.directory / "keys").resolve())
        self.assertNotEqual(target.name.casefold(), occupied.name.casefold())
        self.assertTrue(occupied.read_bytes() == original)
        self.assertTrue(target.read_bytes() == source.read_bytes())
        self.reconnect(b)
        self.trust(b, HOST, expected=False)
        self.review_synthetic_routes(b, aliases=(HOST,))
        result = self.call(b, "/exec", {"host": HOST, "source": "cli", "command": "printf wdv18-auth"})
        self.assertEqual(result["stdout"], "wdv18-auth")
        expect_auth(set(ssh.events), {("alpha", "publickey", True)})
        self.no_write_round(b, a)
        before = self.head_counts(), self.dav.fingerprint(HEAD)
        b.stop()
        self.start(b)  # Auto-unlock disabled, retain the locked state.
        self.targets[b] = self.v2(b, "config")["expected_target"]
        self.plan(b, expected=423, code="locked")
        self.assertEqual((self.head_counts(), self.dav.fingerprint(HEAD)), before)
        self.report(key_authenticated=True, collision_preserved=True, locked_no_put=True)

    def test_t02_t05_same_value_requires_association_and_different_value_conflicts(self):
        for equal in (True, False):
            with self.subTest(equal=equal):
                prefix = "same" if equal else "different"
                path = f"/dataset-v2/{prefix}/head.a2ssh-v2"
                a, b = (self.device(prefix + name, path=path) for name in ("-a", "-b"))
                login_a = self.secret(prefix + " source login")
                login_b = login_a if equal else self.secret(prefix + " target login")
                self.put(a, HOST, password=login_a)
                self.put(b, HOST, password=login_b)
                local_tag = self.file_hosts(b)[HOST]["password"]
                self.assertTrue(self.file_hosts(a)[HOST]["password"] != local_tag)
                self.assertNotEqual(self.identity(a), self.identity(b))
                self.apply(a, operation="join", verified=True)
                before = snapshot(b.directory, BUSINESS)
                remote = self.dav.fingerprint(path)
                plan = self.plan(b, "join")
                association, = [row for row in plan["conflicts"] if row["reason"] == "association_required"]
                choice, = [choice for choice in association["decisions"] if choice["type"] == "associate"]
                plan = self.plan(b, "join")  # abandon first preview
                self.assertEqual(snapshot(b.directory, BUSINESS), before)
                self.assertEqual(self.dav.fingerprint(path), remote)
                association, = [row for row in plan["conflicts"] if row["reason"] == "association_required"]
                receipt = self.apply(b, plan, decisions=[{"conflict_id": association["conflict_id"], "choice": choice}],
                                     status="completed" if equal else "partial")
                self.assertEqual(receipt["remaining"]["conflicts"], 0 if equal else 1)
                self.assertTrue(self.file_hosts(b)[HOST]["password"] == local_tag)
                expect_inventory(self.inventory(b), {HOST: ("192.0.2.17", "alpha", None)})
                self.report(equal_passwords=equal, association_offered=True, conflicts=receipt["remaining"]["conflicts"])

    def test_t05_t06_independent_definitions_and_route_graph(self):
        a, b = self.device("a"), self.device("b")
        self.put(a, "jump-a", address="192.0.2.24")
        self.put(a, HOST, jump_host="jump-a")
        self.put(b, "jump-b", address="192.0.2.25")
        self.put(b, "same-account-different-route", jump_host="jump-b")
        self.put(b, "same-address-different-account", user="beta")
        self.apply(a, operation="join", verified=True)
        before = snapshot(b.directory, BUSINESS), self.head_counts()
        plan = self.plan(b, "join")
        candidate, = plan["conflicts"]
        self.assertEqual(candidate["reason"], "association_required")
        self.assertEqual((snapshot(b.directory, BUSINESS), self.head_counts()), before)
        self.apply(b, plan, decisions=[{"conflict_id": candidate["conflict_id"], "choice": {"type": "keep_both"}}],
                   verified=True)
        self.apply(a, verified=False)
        stable = self.identity(a)
        self.put(a, "renamed", original=HOST, jump_host="jump-a")
        a_group = self.group(a, "new-group")
        self.put(a, "a-only", address="192.0.2.18", group=a_group["id"])
        group = self.group(b, "operations")
        self.put(b, HOST, original=HOST, group=group["id"], jump_host="jump-a")
        self.put(b, "b-only", address="192.0.2.19")
        self.call(a, "/snippets", {"name": "from-a", "command": "printf 'no execution'"})
        self.call(b, "/playbooks", {"name": "from-b", "description": "fixture", "steps": ["printf 'one'", "printf 'two'"]})
        self.call(b, "/proxies", {"id": "relay", "name": "Relay", "protocol": "socks5",
                                   "host": "192.0.2.22", "port": 1080})
        self.apply(a, verified=True)
        self.apply(b, verified=True)
        self.apply(a, verified=False)
        self.no_write_round(a, b)
        expected = {"jump-a": ("192.0.2.24", "alpha", None), "jump-b": ("192.0.2.25", "alpha", None),
                    "renamed": ("192.0.2.17", "alpha", "jump-a"),
                    "same-account-different-route": ("192.0.2.17", "alpha", "jump-b"),
                    "same-address-different-account": ("192.0.2.17", "beta", None),
                    "a-only": ("192.0.2.18", "alpha", None), "b-only": ("192.0.2.19", "alpha", None)}
        for service in a, b:
            expect_inventory(self.inventory(service), expected)
            self.assertEqual(self.identity(service, "renamed")[0], stable[0])
            group_id = self.file_hosts(service)["renamed"]["group"]
            row = next(row for row in self.call(service, "/host-groups") if row["id"] == group_id)
            self.assertEqual(row["name"], "Operations")
            self.assertEqual([(row["name"], row["command"]) for row in self.call(service, "/snippets")],
                             [("from-a", "printf 'no execution'")])
            self.assertEqual([(row["name"], row["steps"]) for row in self.call(service, "/playbooks")],
                             [("from-b", ["printf 'one'", "printf 'two'"])])
            self.assertEqual([(row["name"], row["port"]) for row in self.call(service, "/proxies")], [("Relay", 1080)])
        self.report(connections=len(expected), stable_identity=True, independent_definitions=5, additional_puts=0)

    def test_t07_credential_conflict_partial_stale_decision_and_resolution(self):
        a, b = self.device("a"), self.device("b")
        self.put(a, HOST, password=self.secret("initial login"))
        self.apply(a, operation="join", verified=True)
        self.apply(b, operation="join", verified=False)
        self.put(a, HOST, original=HOST, password=self.secret("first login change"))
        self.apply(a, verified=True)
        self.apply(b, verified=False)
        self.assertTrue(self.file_hosts(a)[HOST]["password"] != self.file_hosts(b)[HOST]["password"])
        self.put(a, HOST, original=HOST, password=self.secret("source parallel login"))
        self.put(b, HOST, original=HOST, password=self.secret("destination parallel login"))
        self.apply(a, verified=True)
        local_tag = self.file_hosts(b)[HOST]["password"]
        self.put(b, "independent", address="192.0.2.18")
        plan = self.plan(b)
        self.assertEqual([row["reason"] for row in plan["conflicts"]], ["credential_changed"])
        self.apply(b, plan, status="partial", verified=True)
        self.assertTrue(self.file_hosts(b)[HOST]["password"] == local_tag)
        self.apply(a, verified=False)
        self.assertIn("independent", self.inventory(a))
        retry = self.plan(b)
        conflict, = retry["conflicts"]
        self.assertEqual(conflict["reason"], "credential_changed")
        stale = self.request(retry, [{"conflict_id": conflict["conflict_id"], "choice": {"type": "use_remote"}}])
        self.memo(b, "a later local edit")
        before = self.head_counts()
        self.v2(b, "apply", stale, expected=409, code="plan_stale")
        self.assertEqual(self.head_counts(), before)
        fresh = self.plan(b)
        conflict, = fresh["conflicts"]
        self.apply(b, fresh, decisions=[{"conflict_id": conflict["conflict_id"], "choice": {"type": "use_remote"}}], verified=True)
        self.assertTrue(self.file_hosts(b)[HOST]["password"] != local_tag)
        self.apply(a, verified=False)
        self.no_write_round(a, b)
        self.report(first_edit_received=True, independent_connection_published=True, stale_decision_rejected=True, additional_puts=0)

    def test_t08_t16_three_way_memory_profile_history_and_zero_put(self):
        a, b, c = (self.device(side) for side in ("a", "b", "c"))
        self.put(a, HOST)
        common = self.memo(a, "common base")
        self.apply(a, operation="join", verified=True)
        for service in b, c:
            self.apply(service, operation="join", verified=False)
        old = self.memo(c, "one old-only entry")
        self.reconnect(c)
        self.profile(a, sudo="available")
        self.profile(b, su="unavailable")
        left = self.memo(a, "first fork body", action="replace", base=common)
        right = self.memo(b, "second fork body", action="replace", base=common)
        extra_a = self.memo(a, "independently appended on A")
        extra_b = self.memo(b, "independently appended on B")
        cursor = self.page(b, limit=1)["next_cursor"]
        self.assertTrue(bool(cursor))
        self.apply(a, verified=True)
        branch = self.plan(b)
        self.report(stage="branch preview", conflicts=[(row["object"]["kind"], row["reason"])
                                                       for row in branch["conflicts"]])
        conflicts = [row for row in branch["conflicts"] if row["object"]["kind"] == "memory"]
        self.assertLessEqual(len(conflicts), 1)
        decisions = [{"conflict_id": row["conflict_id"], "choice": {"type": "use_remote"}} for row in conflicts]
        self.apply(b, branch, decisions=decisions, verified=True)
        self.apply(c, verified=True)
        self.apply(a, verified=False)
        self.apply(b, verified=False)
        self.call(b, "/host-context/memory/search", memory_selection(self.info(b)["binding"], HOST,
                  include_archived=True, cursor=cursor, limit=1), expected=(400, 409))
        current = self.memory(a, common)
        self.call(a, "/desktop/host-context/memory/pin", {"host": HOST, "binding": self.info(a)["binding"],
                  **entry_target(current), "request_id": uuid4().hex, "pinned": True})
        self.memo(a, "", action="archive", base=self.memory(a, extra_a))
        self.apply(a, verified=True)
        for service in c, b:
            self.apply(service, verified=False)
        orders = []
        for service in a, b, c:
            expect_inventory(self.inventory(service), {HOST: ("192.0.2.17", "alpha", None)})
            self.assertEqual(self.identity(service), self.identity(a))
            order = [row["entry_id"] for row in self.page(service)["entries"]]
            self.assertEqual(set(order), {m["entry_id"] for m in (common, extra_a, extra_b, old)})
            self.assertTrue(self.memory(service, common)["pinned"])
            self.assertTrue(self.memory(service, extra_a)["archived"])
            for item, body in ((common, "common base"), (left, "first fork body"), (right, "second fork body")):
                self.assertEqual(self.memory(service, item, revision=item["revision"])["body"], body)
            profile = self.info(service)["profile"]
            self.assertEqual((profile["sudo"], profile["su"]), ("available", "unavailable"))
            orders.append(order)
        self.assertEqual(orders[1:], orders[:1] * 2)
        self.no_write_round(c, a, b)
        self.report(devices=3, preserved_revisions=3, matching_order=True, stale_cursor_refused=True, additional_puts=0)

    def test_t09_delete_and_late_return_without_resurrection(self):
        a, b, c = (self.device(side) for side in ("a", "b", "c"))
        self.put(a, HOST)
        self.put(a, "retired", address="192.0.2.29")
        former = self.identity(a, "retired")
        self.apply(a, operation="join", verified=True)
        for service in b, c:
            self.apply(service, operation="join", verified=False)
        self.call(a, "/hosts/retired", method="DELETE")
        self.apply(a, verified=True)
        self.apply(b, verified=False)
        self.assertNotIn("retired", self.inventory(b))
        self.put(c, "retired", original="retired", address="192.0.2.29", role="edited-offline")
        plan = self.plan(c)
        conflicts = [row for row in plan["conflicts"] if row["reason"] == "delete_versus_edit"]
        self.assertEqual(len(conflicts), 1)
        self.apply(c, plan, decisions=[{"conflict_id": conflicts[0]["conflict_id"], "choice": {"type": "use_remote"}}])
        self.assertNotIn("retired", self.inventory(c))
        self.put(b, "retired", address="192.0.2.29")
        self.apply(b, verified=True)
        self.apply(c, verified=False)
        self.apply(a, verified=False)
        for service in a, b, c:
            self.assertNotEqual(self.identity(service, "retired"), former)
            self.assertEqual(self.identity(service, "retired"), self.identity(b, "retired"))
        self.no_write_round(c, b, a)
        self.report(devices=3, offline_edit_detected=True, recreated_identity=True, additional_puts=0)

    def test_t10_conditional_competition_and_unsafe_servers(self):
        a, b, foreign = (self.device(name, path=OTHER_HEAD if name == "foreign" else HEAD)
                         for name in ("a", "b", "foreign"))
        self.put(a, HOST)
        self.apply(a, operation="join", verified=True)
        self.apply(b, operation="join", verified=False)
        self.put(foreign, "different-dataset", address="192.0.2.33")
        self.apply(foreign, operation="join", verified=True)
        self.put(a, "first-writer", address="192.0.2.20")
        self.put(b, "second-writer", address="192.0.2.21")
        stale = self.request(self.plan(b))
        self.apply(a, verified=True)
        before = self.head_counts()
        self.v2(b, "apply", stale, expected=409, code="remote_changed")
        self.assertEqual(self.head_counts(), before)

        # A late precondition failure arrives after all preview and readback
        # checks. It must never be retried with an unconditional publication.
        before = self.head_counts(), self.dav.fingerprint(HEAD)
        self.dav.next_put[HEAD] = "late-precondition"
        failed = self.v2(b, "apply", self.request(self.plan(b)), expected=(200, 409))
        self.assertEqual(failed.get("error") or failed.get("code"), "remote_changed")
        self.assertEqual(self.head_counts(), (before[0][0] + 1, before[0][1]))
        self.assertEqual(self.dav.fingerprint(HEAD), before[1])
        self.assertEqual(self.dav.events["PUT", HEAD, 412], 1)

        for mode in ("weak", "missing"):
            with self.subTest(validator=mode):
                self.dav.validators[HEAD] = mode
                before = self.head_counts(), self.dav.fingerprint(HEAD)
                self.v2(b, "apply", self.request(self.plan(b)), expected=(200, 412))
                self.assertEqual((self.head_counts(), self.dav.fingerprint(HEAD)), before)
        self.dav.validators.clear()
        self.dav.ignore_conditions = True
        before = self.head_counts(), self.dav.fingerprint(HEAD)
        refused = self.v2(b, "apply", self.request(self.plan(b)), expected=(200, 412))
        self.assertIn(refused.get("error") or refused.get("code"), ("conditional_write_unsupported",))
        self.assertEqual((self.head_counts(), self.dav.fingerprint(HEAD)), before)
        self.dav.ignore_conditions = False

        for status, product_code, http in ((401, "access_denied", 403), (403, "access_denied", 403),
                                          (404, "remote_missing", 409), (304, "unreachable", 502),
                                          (503, "unreachable", 502)):
            with self.subTest(remote_status=status):
                self.dav.read_errors[HEAD] = status
                before = self.head_counts(), self.dav.fingerprint(HEAD)
                self.plan(b, expected=http, code=product_code)
                self.assertEqual((self.head_counts(), self.dav.fingerprint(HEAD)), before)
        self.dav.read_errors.clear()
        original = self.dav.objects[HEAD][1]
        self.dav.replace(HEAD, self.dav.objects[OTHER_HEAD][1])
        before = self.head_counts(), self.dav.fingerprint(HEAD)
        self.plan(b, expected=409, code="target_changed")
        self.assertEqual((self.head_counts(), self.dav.fingerprint(HEAD)), before)
        self.dav.replace(HEAD, original)
        self.apply(b, verified=True)
        self.apply(a, verified=False)
        self.no_write_round(a, b)
        self.report(stale_plan_rejected=True, unsafe_validators_refused=3, absent_and_foreign_refused=True)

    @staticmethod
    def replica_state(service):
        root = service.directory / "webdav-v2" / "state"
        return {p.name: sha256(p.read_bytes()).digest() for p in root.glob("*.bin")}

    def test_t12_verified_remote_and_failed_local_commit(self):
        a = self.device("blocked")
        self.put(a, HOST)
        request = self.request(self.plan(a, "join"))
        directory = a.directory / "webdav-v2" / "state"
        publish = self.dav.replace

        def block_local_state(path, data):
            tag = publish(path, data)
            if path == HEAD:
                # Prevent state installation after the DAV commit. This is a
                # fresh fixture with no previous local side table.
                directory.write_bytes(b"simulated unavailable directory")
            return tag

        with patch.object(self.dav, "replace", side_effect=block_local_state):
            receipt = self.v2(a, "apply", request)
        self.assertEqual(receipt["status"], "recovery_required")
        self.assertEqual(receipt["remote"]["status"], "verified_head")
        self.assertEqual(receipt["local"], "recovery_required")
        self.assertEqual(self.head_counts(), (1, 1))
        self.assertTrue(directory.is_file())
        directory.unlink()
        self.reconnect(a)
        confirmed = self.v2(a, "operations/" + request["operation_id"])
        expect_outcome(confirmed, "completed", True)
        self.assertTrue(self.replica_state(a))
        self.assertEqual(self.v2(a, "apply", request), confirmed)
        self.no_write_round(a)
        self.assertEqual(self.head_counts(), (1, 1))
        self.report(verified_remote=True, local_recovery=True, additional_puts=0)

    def test_t10_t12_short_write_and_failed_readback(self):
        for fault in ("short", "lose"):
            with self.subTest(fault=fault):
                path = f"/dataset-v2/{fault}/head.a2ssh-v2"
                a = self.device(fault, path=path)
                self.put(a, HOST)
                self.dav.next_put[path] = fault
                request = self.request(self.plan(a, "join"))
                baseline_before = self.replica_state(a)
                receipt = self.v2(a, "apply", request)
                expect_outcome(receipt, "outcome_unknown", False)
                self.assertEqual(self.dav.attempts[path], 1)
                self.assertEqual(self.dav.commits[path], 1)
                self.assertEqual(self.replica_state(a), baseline_before)
                self.dav.read_errors.clear()
                self.reconnect(a)
                resolved = self.v2(a, "operations/" + request["operation_id"])
                expected = "completed" if fault == "lose" else "outcome_unknown"
                expect_outcome(resolved, expected, fault == "lose")
                self.assertEqual(self.v2(a, "apply", request), resolved)
                self.assertEqual(self.dav.attempts[path], 1, "unknown outcome was resent")
                self.report(fault=fault, attempts=self.dav.attempts[path], confirmed_after_restart=fault == "lose")

    def test_t11_duplicate_submit_target_switch_and_locally_stale_plan(self):
        a = self.device("a")
        self.put(a, HOST)
        cancelled = self.request(self.plan(a, "join"))
        self.put(a, "late-edit", address="192.0.2.43")
        self.v2(a, "apply", cancelled, expected=409, code="plan_stale")
        self.assertEqual(self.head_counts(), (0, 0))
        old_target = self.request(self.plan(a, "join"))
        self.configure(a, OTHER_HEAD, password=self.password)
        self.v2(a, "apply", old_target, expected=409, code="target_changed")
        self.assertIsNone(self.dav.fingerprint(HEAD))
        self.assertIsNone(self.dav.fingerprint(OTHER_HEAD))
        self.configure(a, password=self.password)
        req = self.request(self.plan(a, "join"))
        with ThreadPoolExecutor(max_workers=2) as calls:
            results = list(calls.map(lambda _: self.v2(a, "apply", req), range(2)))
        self.assertEqual({row["operation_id"] for row in results}, {req["operation_id"]})
        self.assertTrue(all(row["status"] in {"completed", "in_progress"} for row in results))
        expect_outcome(self.v2(a, "operations/" + req["operation_id"]), "completed", True)
        self.assertEqual(self.head_counts(), (1, 1))
        self.no_write_round(a)
        self.report(concurrent_submissions=2, target_switch_rejected=True, stale_edit_rejected=True)

    def cli(self, service, *args, old=False, **env):
        result = subprocess.run([self.helper("agent2ssh", old), *args],
                                env=isolated(service.directory, service.port, **env), capture_output=True, timeout=45)
        self.secrets.check("CLI stdout", result.stdout)
        self.secrets.check("CLI stderr", result.stderr)
        return result

    def legacy_target(self, service, *, path="/legacy/desktop.a2s", password=None):
        target = {"enabled": True, "url": self.dav.url.rstrip("/"), "remote_path": path[1:], "username": ""}
        self.call(service, "/webdav/config", {**target, "sync_password": password or self.password}, method="PUT")
        return target

    def test_t04_t13_legacy_desktop_and_cli_file_set(self):
        old = self.device("legacy", old=True)
        new = self.device("v2")
        self.v2(old, "config", expected=404)
        self.put(old, HOST, password=self.secret("legacy tagged login"))
        self.profile(old, su="available")
        memo = self.memo(old, "legacy history")
        target = self.legacy_target(old)
        same_target = self.legacy_target(new)
        self.call(old, "/webdav/push", {"expected_target": target})
        frozen_desktop = self.dav.fingerprint("/legacy/desktop.a2s")
        desktop = self.call(new, "/webdav/pull", {"expected_target": same_target})
        record = self.v2(new, "download", {"expected_target": self.targets[new], "legacy_download_id": desktop["id"]})
        self.assertEqual(record["needs_credentials"], 1)
        before = snapshot(new.directory, BUSINESS)
        plan = self.plan(new, "restore_merge", download_id=record["download_id"])
        self.assertEqual(snapshot(new.directory, BUSINESS), before)
        self.apply(new, plan, status="partial", verified=False)
        self.assertFalse(self.file_hosts(new)[HOST].get("password"))
        self.assertEqual(self.memory(new, memo)["body"], "legacy history")
        self.assertEqual(self.info(new)["profile"]["su"], "available")
        self.assertEqual(self.dav.fingerprint("/legacy/desktop.a2s"), frozen_desktop)

        archive_url = self.dav.url + "legacy-cli"
        result = self.cli(old, "webdav", "push", "--url", archive_url, "--json", old=True,
                          AGENT2SSH_SYNC_PASSWORD=self.password)
        self.assertEqual(result.returncode, 0)
        marker_path = "/legacy-cli/sync_version.json"
        frozen_marker = self.dav.fingerprint(marker_path)
        marker = json.loads(self.dav.objects[marker_path][1])
        self.assertGreater(len(marker["files"]), 1)
        path = "/legacy-cli/" + (marker.get("object_prefix") or "files/") + "hosts.json"
        self.assertIn(path, self.dav.objects.keys())
        holder = self.device("v2-cli")
        config = f'url = "{archive_url}"\nsync_password = "{self.password}"\n'
        live.private_text(holder.directory / "webdav.toml", config)
        req = {"expected_target": self.targets[holder], "legacy_cli_url": archive_url}
        self.dav.read_errors[path] = 404
        self.v2(holder, "download", req, expected=409, code="remote_missing")
        self.assertFalse(self.file_hosts(holder))
        self.dav.read_errors.clear()
        live.private_text(holder.directory / "webdav.toml", config.replace(self.password, self.secret("wrong CLI password")))
        self.v2(holder, "download", req, expected=(400, 412), code="authentication_failed")
        self.assertFalse(self.file_hosts(holder))
        live.private_text(holder.directory / "webdav.toml", config)
        record = self.v2(holder, "download", req)
        self.assertEqual(record["needs_credentials"], 1)
        self.apply(holder, self.plan(holder, "restore_merge", download_id=record["download_id"]), status="partial", verified=False)
        self.assertEqual(self.memory(holder, memo)["body"], "legacy history")
        self.assertEqual(self.dav.fingerprint(marker_path), frozen_marker)
        self.assertEqual(self.head_counts(), (0, 0))
        self.report(legacy_formats=2, missing_cli_member_refused=True, wrong_cli_password_refused=True,
                    original_desktop_and_marker_retained=True)

    def test_t13_t14_credentials_out_of_scope_redaction_and_limits(self):
        a, b = self.device("a"), self.device("b")
        self.put(a, HOST, password=self.secret("portable SSH login"))
        self.memo(a, "A recoverable synthetic note")
        self.apply(a, operation="join", verified=True)
        before = self.head_counts(), self.dav.fingerprint(HEAD)
        self.v2(b, "config", instance=a.health["instance_id"], expected=409)
        self.v2(b, "config", scoped=True, expected=403)
        scope = [kind for kind in SCOPE if kind != "credential"]
        self.apply(b, self.plan(b, "join", scope=scope), verified=False)
        self.assertFalse(self.file_hosts(b)[HOST].get("password"))
        self.assertEqual((self.head_counts(), self.dav.fingerprint(HEAD)), before)
        self.apply(b, verified=False)
        self.assertTrue(self.file_hosts(b)[HOST]["password"].startswith("$agent2ssh-secret$:"))
        self.call(b, "/config/export")
        self.call(b, "/diagnostics")
        mcp_bin = self.helper("agent2ssh-mcp")
        with patch("live.child_env", side_effect=isolated):
            mcp = live.Mcp(mcp_bin, b.directory, b.port, source=live.MCP_SOURCES[0])
        self.addCleanup(mcp.close)
        tools = mcp.exchange("tools/list", {})
        self.secrets.check("MCP response", json.dumps(tools).encode())
        wrong = self.device("wrong", path=OTHER_HEAD)
        # A different isolated vault may select the target using a wrong passphrase.
        self.v2(wrong, "config", {"enabled": True, "url": self.dav.url, "remote_path": OTHER_HEAD[1:],
                                 "clear_sync_password": True}, method="PUT", expected=400, code="invalid_request")
        self.configure(wrong, password=self.secret("wrong V2 sync password"))
        self.plan(wrong, "join", expected=400, code="authentication_failed")
        self.assertEqual((self.head_counts(), self.dav.fingerprint(HEAD)), before)
        original = self.dav.objects[HEAD][1]
        self.dav.replace(HEAD, b"AGENT2SSH_ENCRYPTED_DATASET_V2" + bytes(20 * 1024 * 1024))
        self.plan(b, expected=413, code="package_too_large")
        self.assertEqual(self.head_counts(), before[0])
        self.dav.replace(HEAD, original)
        data = self.root / "dataset.a2ssh-v2"
        data.write_bytes(original)
        old = self.device("old", old=True)
        output = self.root / "old-decrypted.json"
        result = self.cli(old, "webdav", "decrypt", str(data), str(output), old=True,
                          AGENT2SSH_SYNC_PASSWORD=self.password)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(output.exists())
        for service in self.dev:
            for path in service.directory.parent.rglob("*"):
                # The old CLI sync-password configuration uses a legacy plaintext TOML slot.
                if path.is_file() and path.name not in {"daemon.token", "daemon_tokens.toml", "mcp_bindings.json"}:
                    self.secrets.check(f"device file {path.relative_to(service.directory.parent)}", path.read_bytes())
        for _, raw in self.dav.objects.values():
            self.secrets.check("WebDAV object", raw)
        self.report(wrong_instance=True, scoped_token_refused=True, excluded_credentials_then_received=True,
                    oversized_read_refused=True, legacy_decrypt_refused=True, surfaces_redacted=True)

    def test_t15_backup_history_download_restore_undo_is_local(self):
        a, b = self.device("a"), self.device("b")
        self.put(a, HOST)
        self.apply(a, operation="join", verified=True)
        self.apply(b, operation="join", verified=False)
        memo = self.memo(a, "history snapshot, unpublished local change")
        backup = self.apply(a, operation="create_backup", verified=True)["remote"]
        before = self.head_counts(), self.dav.fingerprint(HEAD)
        rows = self.v2(b, "backups")["backups"]
        self.assertEqual({item["backup_id"] for item in rows}, {backup["backup_id"]})
        self.assertEqual(rows[0]["commit_id"], backup["commit_id"])
        downloaded = self.v2(b, "download", {"expected_target": self.targets[b], "backup_id": backup["backup_id"]})
        self.assertEqual(self.info(b)["memory"]["count"], 0)
        snapshot_before = snapshot(b.directory, BUSINESS)
        plan = self.plan(b, "restore_merge", download_id=downloaded["download_id"])
        self.assertEqual(snapshot(b.directory, BUSINESS), snapshot_before)
        restored = self.apply(b, plan, verified=False)
        self.assertEqual(self.memory(b, memo)["body"], "history snapshot, unpublished local change")
        self.reconnect(b)
        undo = {"expected_target": self.targets[b], "operation_id": restored["operation_id"]}
        receipt = self.v2(b, "undo", undo)
        self.assertEqual(receipt, {"operation_id": undo["operation_id"], "undone": True})
        self.assertEqual(self.v2(b, "undo", undo), receipt)
        self.assertEqual(self.info(b)["memory"]["count"], 0)
        self.assertEqual((self.head_counts(), self.dav.fingerprint(HEAD)), before)
        self.assertEqual(self.v2(b, "backups")["backups"], rows)
        self.report(backup_downloaded=True, repeat_undo_replayed=True, history_preserved=True, additional_puts=0)

    def test_negative_controls_reject_lost_update_mixed_credential_and_false_success(self):
        self.assertRaisesRegex(ObservationMismatch, "missing=\\['lost'\\]", expect_inventory,
                               {"retained": ("192.0.2.1", "alpha", None)},
                               {"retained": ("192.0.2.1", "alpha", None), "lost": ("192.0.2.2", "beta", None)})
        self.assertRaisesRegex(ObservationMismatch, "wrong account", expect_auth,
                               {("beta", "password", False)}, {("beta", "password", True)})
        self.assertRaisesRegex(ObservationMismatch, "completed/verified_head", expect_outcome,
                               {"status": "completed", "remote": {"status": "verified_head"}}, "outcome_unknown", False)
        self.report(rejected_controls=["lost update", "misbound credential", "false success"])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--helpers", required=True, type=Path, help="candidate daemon, CLI and MCP binaries")
    parser.add_argument("--legacy-helpers", required=True, type=Path, help="pre-V2 daemon and CLI binaries")
    parser.add_argument("--case", action="append", default=[], help="run tests whose names contain this string")
    args = parser.parse_args()
    Matrix.helpers = args.helpers.resolve()
    Matrix.legacy_helpers = args.legacy_helpers.resolve()
    identity = {"candidate": {}, "legacy": {}}
    for old, name, members in ((False, "candidate", ("agent2ssh", "agent2ssh-daemon", "agent2ssh-mcp")),
                               (True, "legacy", ("agent2ssh", "agent2ssh-daemon"))):
        for member in members:
            binary = Matrix().helper(member, old)
            if not binary.is_file():
                parser.error(f"missing {name} helper {binary}")
            identity[name][member] = sha256(binary.read_bytes()).hexdigest()
    emit(helpers=identity)
    names = unittest.defaultTestLoader.getTestCaseNames(Matrix)
    selected = [name for name in names if not args.case or any(part in name for part in args.case)]
    if not selected:
        parser.error("no tests match --case")
    result = unittest.TextTestRunner(verbosity=2).run(unittest.TestSuite(Matrix(name) for name in selected))
    raise SystemExit(not result.wasSuccessful())
