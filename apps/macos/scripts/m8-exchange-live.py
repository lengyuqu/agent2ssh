#!/usr/bin/env python3
"""Recover a real exchange after SIGKILL of an isolated loopback daemon."""
import argparse
import hashlib
import json
import subprocess
import runpy
import time
import uuid
from pathlib import Path

fx = runpy.run_path(str(Path(__file__).with_name("m7-02-live.py")))
bind, request = fx["bind"], fx["request"]


def wait(read, predicate, seconds=100):
    limit = time.monotonic() + seconds
    while time.monotonic() < limit:
        row = read()
        if predicate(row):
            return row
        if row.get("status") in {"failed", "unknown"}:
            raise AssertionError((row.get("status"), row.get("error")))
        time.sleep(0.02)
    raise AssertionError("Timed out waiting for transfer")


def digest(file):
    with file.open("rb") as stream:
        sha = hashlib.sha256()
        for chunk in iter(lambda: stream.read(256 * 1024), b""):
            sha.update(chunk)
        return sha.hexdigest()


def restart(local, peer, prefix):
    prior = peer.health["instance_id"]
    assert fx["FIXTURE"]["fixture_daemon"](peer.url, peer.profile) == peer.process.pid
    peer.process.kill()
    peer.process.wait(timeout=12)
    # Use the production checked cleanup path for the dead fixture process.
    cleanup = [peer.helpers / "agent2ssh", "daemon", "clear-stale", "--expect-pid", str(peer.process.pid)]
    record = peer.profile / "daemon.instance.json"
    if record.exists():
        cleanup.extend(["--expect-instance", json.loads(record.read_text())["instance_id"]])
    subprocess.run(cleanup, env=peer.env, check=True, timeout=15, stdout=peer.log)
    peer.start()
    assert peer.health["instance_id"] != prior
    request(local, prefix + "/transfers", status=409)
    return bind(local)[1]


def run(helpers, gui=None):
    with fx["isolated_pair"](helpers) as (local, peer):
        binding, prefix = bind(local)
        routes = {item["host"]: {k: item[k] for k in ("profiles", "proxies")} for item in binding["routes"]}
        source = peer.files / "large.bin"
        with source.open("wb") as file:
            for i in range(112):
                file.write(bytes([i]) * 1024 * 1024)
        expected = digest(source)
        target = local.files / "result.bin"
        job = str(uuid.uuid4())
        op = {"operation": "exchange", "host": "poc", "path": str(source), "transfer_id": job,
              "destination_host": "other-ssh", "destination_path": str(target),
              "expected_routes": [routes["poc"], routes["other-ssh"]]}
        data = peer.profile / "managed-exchanges" / job
        path = "/transfers/" + job

        def read():
            return request(local, prefix + path)

        request(local, prefix + "/transfers", op)
        wait(read, lambda row: row["phase"] == "downloading" and row["bytes"] > 0)
        prefix = restart(local, peer, prefix)
        recovered = read()
        partial = (data / (".agent2ssh-" + job + ".resume.part")).stat().st_size
        assert 0 < partial < source.stat().st_size and not target.exists()
        assert recovered["status"] == "paused" and recovered["recovered_after_restart"]
        assert recovered["bytes"] == partial
        time.sleep(0.35)
        assert read()["bytes"] == partial
        request(local, prefix + path + "/resume", {})
        downloading = wait(read, lambda row: row["resumed_from"] == partial)
        assert downloading["attempt"] == 2
        print("PASS restarted daemon picked up source at", partial)
        wait(read, lambda row: row["phase"] == "uploading" and row["bytes"] > 0)
        request(local, prefix + path + "/pause", {})
        pause = wait(read, lambda row: row["status"] == "paused")
        written = pause["bytes"]
        landed=(target.parent/(".agent2ssh-" + job + ".resume.part")).stat().st_size
        print("paused bytes",written,"remote partial",landed)
        assert 0 < written < source.stat().st_size
        prefix = restart(local, peer, prefix)
        assert read()["bytes"] == written and not target.exists()
        if gui:
            fx["restart_gui"](gui, local, job)
        else:
            request(local, prefix + path + "/resume", {})
        completed = wait(read, lambda row: row["status"] == "succeeded")
        print("resumed",completed["resumed_from"],"attempt",completed["attempt"])
        assert completed["resumed_from"] == written and completed["attempt"] == 3
        assert completed["sha256"] == expected == digest(target)
        assert not data.exists()
        print("PASS upload resumed at", written, "of", target.stat().st_size, "verified bytes; local staging removed")

        # A receipt with an in-progress publication marker must never restart.
        job = str(uuid.uuid4())
        path = "/transfers/" + job
        op.update(transfer_id=job, destination_path=str(local.files / "unknown.bin"))
        request(local, prefix + "/transfers", op)
        request(local, prefix + path + "/pause", {})
        wait(read, lambda row: row["status"] == "paused")
        (peer.profile / "managed-exchanges" / job / "publishing").write_text(json.dumps(job))
        prefix = restart(local, peer, prefix)
        assert read()["status"] == "unknown"
        request(local, prefix + path + "/resume", {}, status=409)
        assert not (local.files / "unknown.bin").exists()
        print("PASS simulated interrupted rename stays unknown, no replay")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--helpers", type=Path)
    group.add_argument("--app", type=Path)
    parser.add_argument("--gui", action="store_true")
    args = parser.parse_args()
    run((args.helpers or args.app / "Contents/Helpers").resolve(), args.app if args.gui else None)
