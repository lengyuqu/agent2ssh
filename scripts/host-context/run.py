"""Run the independent HM-12 acceptance checks against offline worker processes."""

import argparse
import json
import queue
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path


STUB = Path(__file__).with_name("stub.py").resolve()
HOST = "hm12-example"
OTHER_ACCOUNT = "hm12-example-second-account"
BODY = "# 运维约定\n甲配置：修改模板后先检查，留空行。\n\n保留最后的换行。\n"
BODY_EDITED = BODY + "补充：检查测试实例。\n"
TITLE = "合成运维约定"
TIMEOUT = 15


class Session:
    def __init__(self, config, principal, accept_stale_entry):
        cmd = [sys.executable, "-B", str(STUB), str(config), principal]
        if accept_stale_entry:
            cmd.append("--accept-stale-entry")
        self.proc = subprocess.Popen(
            cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
            encoding="utf-8", bufsize=1, cwd=config,
        )
        self.lines = queue.Queue()
        self.reader = threading.Thread(target=self.read_lines, daemon=True)
        self.reader.start()

    def read_lines(self):
        for line in self.proc.stdout:
            self.lines.put(line)
        self.lines.put(None)

    def send(self, operation, request, **controls):
        command = {"operation": operation, "request": request, **controls}
        self.proc.stdin.write(json.dumps(command, ensure_ascii=False) + "\n")
        self.proc.stdin.flush()

    def receive(self):
        try:
            line = self.lines.get(timeout=TIMEOUT)
        except queue.Empty as exc:
            raise AssertionError("fixture worker did not answer before the deadline") from exc
        if line is None:
            raise EOFError("fixture worker closed stdout before replying")
        value = json.loads(line)
        if not isinstance(value, dict):
            raise AssertionError(f"expected a JSON object, got {value!r}")
        return value

    def call(self, operation, request, **controls):
        self.send(operation, request, **controls)
        return self.receive()

    def release(self):
        self.proc.stdin.write("go\n")
        self.proc.stdin.flush()

    def close(self):
        self.proc.stdin.close()
        try:
            self.proc.wait(timeout=TIMEOUT)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait(timeout=TIMEOUT)
            raise
        finally:
            self.reader.join(timeout=TIMEOUT)
            self.proc.stdout.close()
        if self.proc.returncode != 0:
            raise AssertionError(f"fixture worker exited with {self.proc.returncode}")


def selection(host=HOST, **fields):
    return {"host": host, **fields}


def profile_write(profile, request_id, patch, host=HOST):
    return selection(
        host, binding=profile["binding"], expected_revision=profile["profile"]["revision"],
        request_id=request_id, patch=patch,
    )


def memory_write(binding, request_id, action, host=HOST, **fields):
    return selection(host, scope="connection", binding=binding, request_id=request_id, action=action, **fields)


def memory_selection(binding, host=HOST, **fields):
    return selection(host, binding=binding, scope="connection", **fields)


def entry_target(entry):
    return {"entry_id": entry["entry_id"], "expected_revision": entry["revision"]}


class Acceptance(unittest.TestCase):
    accept_stale_entry = False

    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="a2s-hm12-")
        self.addCleanup(temp.cleanup)
        self.config_a = Path(temp.name) / "config-a"
        self.config_b = Path(temp.name) / "config-b"
        self.config_a.mkdir()
        self.config_b.mkdir()
        self.alpha = self.start(self.config_a, "alpha")
        self.assertEqual(self.alpha.call("fixture_host", selection(action="add")), {"ok": True})
        self.profile = self.alpha.call("host_info", selection())
        self.binding = self.profile["binding"]

    def start(self, config, principal="beta"):
        session = Session(config, principal, self.accept_stale_entry)
        self.addCleanup(session.close)
        return session

    def create(self, request_id, body=BODY, title=TITLE):
        response = self.alpha.call(
            "memory_write", memory_write(self.binding, request_id, "create", body=body, title=title),
        )
        self.assertEqual(response.get("outcome"), "applied", response)
        return response

    def read(self, client, entry, host=HOST, *, binding=None):
        request = memory_selection(binding or self.binding, host, entry_id=entry["entry_id"])
        return client.call("memory_read", request)

    def error(self, response, code):
        self.assertEqual(response.get("error", {}).get("code"), code, response)

    def race(self, beta, left, right):
        clients = (self.alpha, beta)
        self.assertNotEqual(self.alpha.proc.pid, beta.proc.pid)
        for client, request in zip(clients, (left, right)):
            client.send("memory_write", request, hold=True)
        for client in clients:
            self.assertEqual(client.receive(), {"ready": True})
        for client in clients:
            client.release()
        return tuple(client.receive() for client in clients)

    def test_H04_profile_updates(self):
        beta = self.start(self.config_a)
        self.alpha.call("fixture_host", selection(OTHER_ACCOUNT, action="add"))
        other = beta.call("host_info", selection(OTHER_ACCOUNT))
        self.assertNotEqual(other["binding"], self.binding)
        unknown = {"identity": "unknown", "sudo": "unknown", "su": "unknown"}
        self.assertEqual(self.profile["profile"], {**unknown, "revision": self.profile["profile"]["revision"]})
        self.assertEqual(other["profile"], {**unknown, "revision": other["profile"]["revision"]})
        first_request = profile_write(self.profile, "sudo-change", {"sudo": "available"})
        first = self.alpha.call("profile_patch", first_request)
        after_first = beta.call("host_info", selection())
        first_revision = first["receipt"]["revision"]
        self.assertEqual(after_first["profile"], {**unknown, "sudo": "available", "revision": first_revision})
        self.assertEqual(first["profile"], after_first["profile"])
        second = beta.call("profile_patch", profile_write(after_first, "su-change", {"su": "unavailable"}))
        second_revision = second["receipt"]["revision"]
        self.assertNotEqual(first_revision, second_revision)
        stale = profile_write(self.profile, "late-result", {"sudo": "unavailable"})
        response = self.alpha.call("profile_patch", stale)
        self.error(response, "revision_conflict")
        self.assertEqual(response["error"]["current_revision"], second_revision)
        final = beta.call("host_info", selection())
        self.assertEqual(final["profile"], {
            **unknown, "sudo": "available", "su": "unavailable", "revision": second_revision,
        })
        self.assertEqual(beta.call("host_info", selection(OTHER_ACCOUNT)), other)
        replay = self.alpha.call("profile_patch", first_request)
        self.assertEqual(replay, {"profile": final["profile"], "receipt": first["receipt"]})
        no_change = profile_write(final, "same-state", {"sudo": "available"})
        same = beta.call("profile_patch", no_change)["receipt"]
        self.assertEqual((same["revision"], same["outcome"]), (second_revision, "unchanged"))
        for bad_field in ("source", "updated_at", "evidence", "author", "confidence", "history", "password", "username"):
            with self.subTest(field=bad_field):
                malformed = profile_write(final, f"bad-{bad_field}", {"su": "available", bad_field: "synthetic"})
                self.error(beta.call("profile_patch", malformed), "invalid_request")
        malformed = profile_write(final, "bad-state-shape", {"sudo": {"state": "available"}})
        self.error(beta.call("profile_patch", malformed), "invalid_request")
        malformed = profile_write(final, "bad-state-value", {"sudo": "probable"})
        self.error(beta.call("profile_patch", malformed), "invalid_request")
        self.assertEqual(beta.call("host_info", selection()), final)
        self.assertEqual(set(first["receipt"]), {"operation", "request_id", "outcome", "revision"})

    def test_H05_cross_session_and_config(self):
        created = self.create("handoff-create")
        self.alpha.close()
        self.assertIsNotNone(self.alpha.proc.returncode)
        beta = self.start(self.config_a)
        # Only an alias and search term are shared with the fresh process.
        found = beta.call("memory_search", memory_selection(self.binding, query="运维"))["entries"]
        self.assertEqual(len(found), 1, found)
        entry = self.read(beta, found[0])
        self.assertEqual(entry_target(entry), entry_target(created))
        self.assertEqual(entry["body"], BODY)
        profile = beta.call("host_info", selection())
        edited = beta.call("memory_write", memory_write(
            profile["binding"], "handoff-edit", "replace", **entry_target(entry), title=TITLE, body=BODY_EDITED,
        ))
        self.assertEqual(edited.get("outcome"), "applied", edited)
        beta.close()
        self.assertIsNotNone(beta.proc.returncode)
        reopened = self.start(self.config_a, "alpha")
        search = reopened.call("memory_search", memory_selection(self.binding, query="测试实例"))["entries"]
        self.assertEqual(len(search), 1, search)
        latest = self.read(reopened, search[0])
        self.assertEqual(entry_target(latest), entry_target(edited))
        self.assertEqual(latest["body"], BODY_EDITED)
        isolated = self.start(self.config_b)
        isolated.call("fixture_host", selection(action="add"))
        other_binding = isolated.call("host_info", selection())["binding"]
        self.assertNotEqual(other_binding, self.binding)
        self.assertEqual(isolated.call("memory_search", memory_selection(other_binding, query="运维"))["entries"], [])
        self.error(self.read(isolated, entry), "binding_conflict")
        self.error(self.read(isolated, entry, binding=other_binding), "not_found")

    def test_H06_concurrent_writes(self):
        first = self.create("race-first")
        second = self.create("race-second", title="另一条合成笔记")
        beta = self.start(self.config_a)
        drafts = ("甲的独立新正文", "乙的独立新正文")
        left_entry = self.read(self.alpha, first)
        right_entry = self.read(beta, first)
        self.assertEqual(entry_target(left_entry), entry_target(right_entry))
        left = memory_write(self.binding, "race-left", "replace", **entry_target(left_entry), title=TITLE, body=drafts[0])
        right = memory_write(self.binding, "race-right", "replace", **entry_target(right_entry), title=TITLE, body=drafts[1])
        race = self.race(beta, left, right)
        outcomes = [reply.get("outcome", reply.get("error", {}).get("code")) for reply in race]
        self.assertCountEqual(
            outcomes, ["applied", "revision_conflict"],
            f"H06 expected one applied and one revision_conflict, observed {outcomes!r}",
        )
        winner = outcomes.index("applied")
        loser = 1 - winner
        latest = self.read(self.alpha, first)
        self.assertEqual(latest["body"], drafts[winner])
        self.assertEqual(latest["revision"], race[winner]["revision"])
        self.assertEqual(race[loser]["error"]["current_revision"], latest["revision"])
        self.assertEqual((left, right)[loser]["body"], drafts[loser])
        current = self.read(beta, second)
        left = memory_write(self.binding, "separate-left", "replace", **entry_target(latest), title=TITLE, body="\n".join(drafts))
        right = memory_write(self.binding, "separate-right", "replace", **entry_target(current), title=current["title"], body="乙改另一条")
        separate = self.race(beta, left, right)
        self.assertEqual([reply.get("outcome") for reply in separate], ["applied", "applied"], separate)
        for client, request, receipt in zip((self.alpha, beta), (left, right), separate):
            stored = self.read(client, request)
            self.assertEqual((stored["body"], stored["revision"]), (request["body"], receipt["revision"]))

    def test_H07_fixed_archive_restore(self):
        created = self.create("pinned-create")
        user = self.start(self.config_a, "user")
        pinned = user.call("fixture_pin", selection(**entry_target(created), pinned=True))
        self.assertNotEqual(pinned["revision"], created["revision"])
        for action, fields in (
            ("replace", {"title": TITLE, "body": "修改固定条目"}),
            ("archive", {}),
            ("restore", {"restore_revision": created["revision"]}),
        ):
            request = memory_write(self.binding, f"fixed-{action}", action, **entry_target(pinned), **fields)
            self.error(self.alpha.call("memory_write", request), "pinned_entry")
        self.assertEqual(self.read(self.alpha, created)["revision"], pinned["revision"])
        unlocked = user.call("fixture_pin", selection(**entry_target(pinned), pinned=False))
        archived = self.alpha.call("memory_write", memory_write(self.binding, "archive", "archive", **entry_target(unlocked)))
        self.assertEqual(archived.get("outcome"), "applied", archived)
        self.assertEqual(self.alpha.call("memory_search", memory_selection(self.binding, query="运维"))["entries"], [])
        restore = memory_write(self.binding, "restore", "restore", **entry_target(archived), restore_revision=created["revision"])
        restored = self.alpha.call("memory_write", restore)
        self.assertEqual(restored.get("outcome"), "applied", restored)
        entry = self.read(self.alpha, restored)
        self.assertEqual((entry["entry_id"], entry["body"], entry["archived"]), (created["entry_id"], BODY, False))
        history = user.call("memory_history", memory_selection(self.binding, entry_id=created["entry_id"]))["revisions"]
        self.assertEqual([item["revision"] for item in history], [
            item["revision"] for item in (restored, archived, unlocked, pinned, created)
        ])
        for version in history:
            self.assertEqual(set(version), {"entry_id", "revision", "title", "summary", "tags", "pinned", "archived"})
        profile = self.alpha.call("host_info", selection())
        self.assertEqual(profile["profile"], self.profile["profile"])
        self.assertEqual(profile["memory"], {"count": 1})

    def test_H08_response_loss_and_replay(self):
        original = memory_write(self.binding, "lost-response", "create", title=TITLE, body=BODY)
        with self.assertRaises(EOFError):
            self.alpha.call("memory_write", original, disconnect_after_commit=True)
        self.alpha.close()
        restarted = self.start(self.config_a, "alpha")
        lookup = selection(operation="memory_write", request_id=original["request_id"])
        receipt = restarted.call("receipt_lookup", lookup)
        self.assertEqual(receipt.get("outcome"), "applied", receipt)
        self.assertEqual(restarted.call("memory_write", original), receipt)
        latest = self.read(restarted, receipt)
        self.assertEqual(latest["revision"], receipt["revision"])
        changed = memory_write(
            self.binding, original["request_id"], "replace", **entry_target(latest), title=TITLE, body=BODY_EDITED,
        )
        self.error(restarted.call("memory_write", {**original, "body": BODY_EDITED}), "request_id_conflict")
        self.error(restarted.call("memory_write", changed), "request_id_conflict")
        self.assertEqual(self.read(restarted, receipt), latest)
        self.assertEqual(len(restarted.call("memory_search", memory_selection(self.binding, query="运维"))["entries"]), 1)
        self.error(self.start(self.config_a).call("receipt_lookup", lookup), "result_unknown")

        restarted.call("fixture_host", selection(OTHER_ACCOUNT, action="add"))
        other_binding = restarted.call("host_info", selection(OTHER_ACCOUNT))["binding"]
        other_lookup = {**lookup, "host": OTHER_ACCOUNT}
        self.error(restarted.call("receipt_lookup", other_lookup), "result_unknown")
        other_write = {**original, "host": OTHER_ACCOUNT, "binding": other_binding, "body": BODY_EDITED}
        self.error(restarted.call("memory_write", other_write), "request_id_conflict")
        self.error(restarted.call("receipt_lookup", other_lookup), "result_unknown")
        self.assertEqual(
            restarted.call("memory_search", memory_selection(other_binding, OTHER_ACCOUNT))["entries"], [],
        )
        self.assertEqual(restarted.call("receipt_lookup", lookup), receipt)

        isolated = self.start(self.config_b, "alpha")
        isolated.call("fixture_host", selection(action="add"))
        self.error(isolated.call("receipt_lookup", lookup), "result_unknown")
        isolated_binding = isolated.call("host_info", selection())["binding"]
        isolated_receipt = isolated.call("memory_write", {**original, "binding": isolated_binding})
        self.assertEqual(isolated_receipt.get("outcome"), "applied", isolated_receipt)
        self.assertEqual(isolated.call("receipt_lookup", lookup), isolated_receipt)
        self.assertEqual(restarted.call("receipt_lookup", lookup), receipt)

    def test_H09_rename_and_same_name_recreate(self):
        entry = self.create("old-host-memory")
        changed = self.alpha.call("profile_patch", profile_write(self.profile, "old-host-state", {"su": "available"}))
        self.assertEqual(changed.get("receipt", {}).get("outcome"), "applied", changed)
        renamed = "hm12-renamed"
        self.alpha.call("fixture_host", selection(action="rename", new_host=renamed))
        self.error(self.alpha.call("host_info", selection()), "not_found")
        info = self.alpha.call("host_info", selection(renamed))
        self.assertEqual((info["binding"], info["profile"]["su"]), (self.binding, "available"))
        self.assertEqual(self.read(self.alpha, entry, renamed)["body"], BODY)
        self.alpha.call("fixture_host", selection(renamed, action="remove"))
        self.alpha.call("fixture_host", selection(renamed, action="add"))
        rebuilt = self.alpha.call("host_info", selection(renamed))
        self.assertNotEqual(rebuilt["binding"], self.binding)
        self.assertEqual(rebuilt["profile"]["su"], "unknown")
        self.assertEqual(self.alpha.call("memory_search", memory_selection(rebuilt["binding"], renamed))["entries"], [])
        stale = profile_write({**rebuilt, "binding": self.binding}, "stale-binding", {"su": "available"}, renamed)
        self.error(self.alpha.call("profile_patch", stale), "binding_conflict")
        self.error(self.read(self.alpha, entry, renamed), "binding_conflict")
        self.error(self.read(self.alpha, entry, renamed, binding=rebuilt["binding"]), "not_found")
        self.error(self.alpha.call("receipt_lookup", selection(
            renamed, operation="profile_patch", request_id="old-host-state",
        )), "result_unknown")
        self.assertEqual(self.alpha.call("host_info", selection(renamed)), rebuilt)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--case", choices=("H04", "H05", "H06", "H07", "H08", "H09"))
    parser.add_argument("--accept-stale-entry", action="store_true", help="enable the H06 two-winner mutation")
    args = parser.parse_args()
    Acceptance.accept_stale_entry = args.accept_stale_entry
    names = unittest.defaultTestLoader.getTestCaseNames(Acceptance)
    selected = [Acceptance(name) for name in names if args.case is None or name.startswith(f"test_{args.case}_")]
    print("HM-12 offline substitute" + (" (accept-stale-entry mutation)" if args.accept_stale_entry else ""), flush=True)
    result = unittest.TextTestRunner(verbosity=2).run(unittest.TestSuite(selected))
    return 0 if result.wasSuccessful() else 1


if __name__ == "__main__":
    sys.exit(main())
