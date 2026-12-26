#!/usr/bin/env python3
"""Exercise the native M6-05 models with the packaged helpers and loopback OpenSSH."""
import argparse
import hashlib
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
PROJECT = HERE.parent.parent.parent
SPEC = importlib.util.spec_from_file_location("palette_fixture", HERE / "m03-palette-fixture.py")
fixture = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(fixture)


def file_hash(path):
    with path.open("rb") as data:
        return hashlib.file_digest(data, "sha256").hexdigest()


def run(app, evidence):
    with fixture.ef.Fixture(app, evidence=evidence, sftp=True) as fx:
        status, health = fixture.ef.request(fx, "GET", "/health")
        assert status == 200
        assert {"sftp.batch.bound_route", "sftp.batch.stop_on_error"} <= set(health["capabilities"])
        relay = fixture.CountingRelay(
            "127.0.0.1", int(fx.addr.split(":")[1]), drop_binary_reply=True, drop_batch_reply=True)
        relay.start()
        try:
            env = dict(fx.env, AGENT2SSH_M605_ROOT=str(fx.root),
                       AGENT2SSH_M506_BINARY_ROOT=str(fx.root),
                       AGENT2SSH_DAEMON_ADDR=f"127.0.0.1:{relay.port}")
            process = subprocess.run([
                "swift", "test", "--package-path", str(PROJECT / "apps/macos"),
                "--disable-automatic-resolution", "--jobs", "3", "--filter",
                "M605FileWorkflowLiveTests|M506BinaryFileLiveTests",
            ], cwd=PROJECT, env=env, capture_output=True, text=True, timeout=360)
            log = process.stdout + process.stderr
            (evidence / "swift-live.log").write_text(log)
            if process.returncode:
                raise RuntimeError(f"Swift live tests failed. Read {evidence / 'swift-live.log'}")
            assert "with 3 tests" in log, log
            writes = [row for row in relay.requests if row["method"] == "POST" and row["path"] == "/sftp/write"]
            batches = [row for row in relay.requests if row["method"] == "POST" and row["path"] == "/sftp/batch"]
            queries = [row for row in relay.requests
                       if row["method"] == "GET" and row["path"].startswith("/sftp/batch/")]
            assert len(writes) == 7 and relay.dropped_binary_replies == 1, writes
            assert len(batches) == 1 and relay.dropped_batch_replies == 1 and len(queries) >= 2, (batches, queries)
            summary = {
                "app": str(app),
                "sha256": {name: file_hash(app / "Contents/Helpers" / name)
                           for name in ("agent2ssh", "agent2ssh-daemon", "agent2ssh-mcp")},
                "swift_tests": 3,
                "file_write_posts": len(writes),
                "lost_file_replies": relay.dropped_binary_replies,
                "batch_posts": len(batches),
                "lost_batch_replies": relay.dropped_batch_replies,
                "batch_receipt_gets": len(queries),
            }
            print(json.dumps(summary, indent=2, ensure_ascii=False))
            (evidence / "summary.json").write_text(json.dumps(summary, indent=2, ensure_ascii=False))
        finally:
            relay.stop = True
            relay.sock.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--evidence", type=Path)
    args = parser.parse_args()
    assert all((args.app / "Contents/Helpers" / name).is_file()
               for name in ("agent2ssh", "agent2ssh-daemon", "agent2ssh-mcp"))
    if args.evidence:
        args.evidence.mkdir(parents=True, exist_ok=True)
        run(args.app, args.evidence)
    else:
        with tempfile.TemporaryDirectory(prefix="a2s-m605-evidence-") as folder:
            try:
                run(args.app, Path(folder))
            except RuntimeError:
                print((Path(folder) / "swift-live.log").read_text())
                raise


if __name__ == "__main__":
    main()
