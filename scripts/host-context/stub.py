"""Offline worker for HM-12. Its JSONL framing and fixture controls are test-only."""

import argparse
import hashlib
import json
import sqlite3
import sys
import uuid
from pathlib import Path


STATES = {"unknown", "available", "unavailable"}
WRITES = {"profile_patch", "memory_write"}


def encode(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True)


class Rejected(Exception):
    def __init__(self, code, **fields):
        self.error = {"code": code, **fields}


class Stub:
    def __init__(self, db, principal, allow_stale_entry):
        self.db = db
        self.principal = principal
        self.allow_stale_entry = allow_stale_entry
        self.db.executescript("""
            CREATE TABLE IF NOT EXISTS hosts (
                alias TEXT PRIMARY KEY, binding TEXT NOT NULL,
                revision INTEGER NOT NULL, profile TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS versions (
                binding TEXT, entry_id TEXT, version INTEGER, entry TEXT NOT NULL,
                PRIMARY KEY (binding, entry_id, version)
            );
            CREATE TABLE IF NOT EXISTS receipts (
                principal TEXT, operation TEXT, request_id TEXT,
                binding TEXT NOT NULL, fingerprint TEXT NOT NULL, response TEXT NOT NULL,
                PRIMARY KEY (principal, operation, request_id)
            );
        """)

    def call(self, operation, request):
        # Take the write lock before reading revisions so both independent workers
        # test each other's real committed state, even during the barrier race.
        self.db.execute("BEGIN IMMEDIATE" if operation in WRITES | {"fixture_host", "fixture_pin"} else "BEGIN")
        try:
            result = self.dispatch(operation, request)
        except Rejected as exc:
            self.db.rollback()
            return {"error": exc.error}
        self.db.commit()
        return result

    def dispatch(self, operation, request):
        if operation == "fixture_host":
            return self.fixture_host(request)
        host = self.db.execute(
            "SELECT binding, revision, profile FROM hosts WHERE alias=?", (request["host"],)
        ).fetchone()
        if host is None:
            raise Rejected("not_found")
        binding, version, profile = host
        if operation == "host_info":
            return {
                "host": request["host"], "binding": binding,
                "profile": self.snapshot(version, json.loads(profile)),
                "memory": {"count": len(self.find_entries(binding, {}))},
            }
        if operation.startswith("memory_") and request.get("scope") != "connection":
            raise Rejected("invalid_request")
        if operation.startswith("memory_") or operation == "profile_patch":
            if request.get("binding") != binding:
                raise Rejected("binding_conflict")
        if operation in WRITES or operation == "receipt_lookup":
            return self.receipt(operation, request, binding, version, json.loads(profile))
        if operation == "memory_search":
            return {"entries": self.find_entries(binding, request)}
        entry_id = request["entry_id"]
        version, entry = self.entry(binding, entry_id, request.get("revision"))
        if operation == "memory_read":
            return entry
        if operation == "memory_history":
            revisions = self.db.execute(
                "SELECT entry FROM versions WHERE binding=? AND entry_id=? ORDER BY version DESC",
                (binding, entry_id),
            )
            return {"entry_id": entry_id, "revisions": [self.summary(json.loads(row[0])) for row in revisions]}
        if operation == "fixture_pin":
            if self.principal != "user":
                raise Rejected("forbidden")
            self.check_revision(request, entry["revision"])
            entry["pinned"] = request["pinned"]
            return self.save_entry(binding, entry_id, version + 1, entry)
        raise ValueError(f"unknown fixture operation {operation}")

    @staticmethod
    def snapshot(version, profile):
        return {"revision": f"p{version}", **profile}

    @staticmethod
    def summary(entry):
        body = entry["body"]
        return {**{key: value for key, value in entry.items() if key != "body"}, "summary": body[:240]}

    def find_entries(self, binding, request):
        rows = self.db.execute(
            "SELECT DISTINCT entry_id FROM versions WHERE binding=? ORDER BY entry_id", (binding,)
        )
        query = request.get("query", "").casefold()
        entries = []
        for (entry_id,) in rows:
            _, entry = self.entry(binding, entry_id)
            if entry["archived"] and not request.get("include_archived"):
                continue
            if query in (entry["title"] + "\n" + entry["body"]).casefold():
                entries.append(self.summary(entry))
        return entries

    def fixture_host(self, request):
        alias = request["host"]
        match request["action"]:
            case "add":
                profile = {"identity": "unknown", "sudo": "unknown", "su": "unknown"}
                self.db.execute("INSERT INTO hosts VALUES (?, ?, 1, ?)", (alias, uuid.uuid4().hex, encode(profile)))
            case "rename":
                self.db.execute("UPDATE hosts SET alias=? WHERE alias=?", (request["new_host"], alias))
            case "remove":
                self.db.execute("DELETE FROM hosts WHERE alias=?", (alias,))
            case _:
                raise ValueError("unknown fixture host action")
        return {"ok": True}

    @staticmethod
    def check_revision(request, actual):
        if request["expected_revision"] != actual:
            raise Rejected("revision_conflict", current_revision=actual)

    def receipt(self, operation, request, binding, version, profile):
        is_lookup = operation == "receipt_lookup"
        write_operation = request["operation"] if is_lookup else operation
        request_id = request["request_id"]
        # The per-configuration database supplies the service namespace. The
        # binding controls which connection can see and replay a stored receipt.
        key = (self.principal, write_operation, request_id)
        row = self.db.execute(
            "SELECT binding, fingerprint, response FROM receipts WHERE principal=? AND operation=? AND request_id=?",
            key,
        ).fetchone()
        if is_lookup:
            if row is None or row[0] != binding:
                raise Rejected("result_unknown")
            return json.loads(row[2])
        fingerprint = hashlib.sha256(encode(request).encode("utf-8")).hexdigest()
        if row is not None:
            stored_binding, stored_fingerprint, stored_response = row
            if stored_binding != binding or stored_fingerprint != fingerprint:
                raise Rejected("request_id_conflict")
            original = json.loads(stored_response)
            if operation == "profile_patch":
                return {"profile": self.snapshot(version, profile), "receipt": original}
            return original
        response = {"operation": operation, "request_id": request_id, "outcome": "applied"}
        if operation == "profile_patch":
            patch = request["patch"]
            if not patch or any(
                key not in {"sudo", "su"} or not isinstance(value, str) or value not in STATES
                for key, value in patch.items()
            ):
                raise Rejected("invalid_request")
            self.check_revision(request, f"p{version}")
            updated = profile | patch
            if updated != profile:
                version += 1
                self.db.execute(
                    "UPDATE hosts SET revision=?, profile=? WHERE binding=?", (version, encode(updated), binding)
                )
            else:
                response["outcome"] = "unchanged"
            response["revision"] = f"p{version}"
        else:
            response.update(self.memory_write(binding, request))
        self.db.execute(
            "INSERT INTO receipts (principal, operation, request_id, binding, fingerprint, response) VALUES (?, ?, ?, ?, ?, ?)",
            (*key, binding, fingerprint, encode(response)),
        )
        if operation == "profile_patch":
            return {"profile": self.snapshot(version, updated), "receipt": response}
        return response

    def entry(self, binding, entry_id, revision=None):
        if revision is None:
            row = self.db.execute(
                "SELECT version, entry FROM versions WHERE binding=? AND entry_id=? ORDER BY version DESC LIMIT 1",
                (binding, entry_id),
            ).fetchone()
        else:
            row = self.db.execute(
                "SELECT version, entry FROM versions WHERE binding=? AND entry_id=? AND version=?",
                (binding, entry_id, int(revision.removeprefix("e"))),
            ).fetchone()
        if row is None:
            raise Rejected("not_found")
        return row[0], json.loads(row[1])

    def save_entry(self, binding, entry_id, version, entry):
        revision = f"e{version}"
        self.db.execute(
            "INSERT INTO versions VALUES (?, ?, ?, ?)",
            (binding, entry_id, version, encode({**entry, "entry_id": entry_id, "revision": revision})),
        )
        return {"entry_id": entry_id, "revision": revision}

    def memory_write(self, binding, request):
        action = request["action"]
        if action == "create":
            entry = {"title": request["title"], "body": request["body"], "pinned": False, "archived": False, "tags": []}
            return self.save_entry(binding, uuid.uuid4().hex, 1, entry)
        entry_id = request["entry_id"]
        version, entry = self.entry(binding, entry_id)
        if entry["pinned"] and self.principal != "user":
            raise Rejected("pinned_entry")
        if not (self.allow_stale_entry and action == "replace"):
            self.check_revision(request, entry["revision"])
        match action:
            case "replace":
                entry.update(title=request["title"], body=request["body"])
            case "archive":
                entry["archived"] = True
            case "restore":
                _, old = self.entry(binding, entry_id, request["restore_revision"])
                entry.update(title=old["title"], body=old["body"], archived=False)
            case _:
                raise ValueError(f"unknown fixture action {action}")
        return self.save_entry(binding, entry_id, version + 1, entry)


def emit(value):
    print(encode(value), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("config", type=Path)
    parser.add_argument("principal", choices=("alpha", "beta", "user"))
    parser.add_argument("--accept-stale-entry", action="store_true")
    args = parser.parse_args()
    with sqlite3.connect(args.config / "stub.sqlite3", timeout=10, isolation_level=None) as db:
        stub = Stub(db, args.principal, args.accept_stale_entry)
        for line in sys.stdin:
            command = json.loads(line)
            if command.get("hold"):
                emit({"ready": True})
                if sys.stdin.readline().strip() != "go":
                    raise ValueError("fixture barrier wasn't released")
            response = stub.call(command["operation"], command["request"])
            if command.get("disconnect_after_commit"):
                return
            emit(response)


if __name__ == "__main__":
    main()
