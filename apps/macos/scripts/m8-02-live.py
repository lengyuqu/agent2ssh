#!/usr/bin/env python3
"""Kill and relaunch the native transfer engine and daemon over loopback OpenSSH.

Use --app for a package containing the candidate sidecars, or --helpers for
the directory containing a local Rust build. The native engine is the Swift
test target for the same checkout, driven headlessly without touching windows.
"""
import argparse
import base64
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import runpy
import signal
import subprocess
import time
import uuid

M6 = runpy.run_path(str(Path(__file__).with_name("m6-remote-operations.py")))
request, bind = (M6[key] for key in ("request", "bind"))
FIXTURE = M6["FIXTURE"]
PACKAGE = Path(__file__).resolve().parents[1]
PAGE = 512 * 1024
OFFSET = 3 * PAGE


@contextmanager
def terminal(local, prefix):
    socket = local.terminal(prefix)
    try:
        hello = json.loads(socket.recv())
        assert hello["type"] == "connected", hello
        assert hello["terminal_id"]
        yield (
            prefix + "/sftp/terminal/" + hello["terminal_id"] + "/client-stream?host=poc",
            hello["terminal_id"],
        )
    finally:
        socket.close(timeout=1)


def run_client(local, endpoint, route, transfer_id, upload, source, target, phase):
    fixture_dir = local.root / "native-fixture"
    fixture_dir.mkdir(exist_ok=True, mode=0o700)
    spec = fixture_dir / f"{transfer_id}-{phase}.json"
    trace = spec.with_suffix(".trace")
    log = spec.with_suffix(".log")
    spec.touch(mode=0o600)
    spec.write_text(json.dumps({
        "phase": phase, "endpoint": local.url + endpoint, "token": local._token,
        "profile": local.profile.as_uri(), "local_path": str(source if upload else target),
        "remote_path": str(target if upload else source), "route": route, "id": transfer_id,
        "upload": upload, "offset": OFFSET, "trace": trace.as_uri(),
    }))
    with log.open("wb") as output:
        client = subprocess.Popen(
            ["swift", "test", "--package-path", str(PACKAGE), "--jobs", "3",
             "--skip-build", "--filter", "StreamRecoveryLiveTests/liveClient"],
            env=local.env | {"M8_02_MODEL_FIXTURE": str(spec)}, stdout=output, stderr=output,
            start_new_session=True,
        )
        try:
            if phase == "interrupt":
                cutoff = time.monotonic() + 90
                while time.monotonic() < cutoff and client.poll() is None:
                    if trace.exists() and "ready-for-sigkill" in trace.read_text():
                        os.killpg(client.pid, signal.SIGKILL)
                        assert client.wait(10) == -signal.SIGKILL
                        return trace.read_text().splitlines()
                    time.sleep(0.05)
                raise AssertionError("Native client did not reach the acknowledged checkpoint")
            assert client.wait(120) == 0, "Native client failed"
            return trace.read_text().splitlines()
        except BaseException:
            print(log.read_text(), flush=True)
            raise
        finally:
            if client.poll() is None:
                os.killpg(client.pid, signal.SIGKILL)
                client.wait(10)


def restart(peer, before_start=None):
    pid, http_instance = peer.process.pid, peer.health["instance_id"]
    identity = json.loads((peer.profile / "daemon.instance.json").read_text())
    assert identity["pid"] == pid
    peer.process.kill()
    assert peer.process.wait(10) == -signal.SIGKILL
    # macOS requires explicit cleanup of the exact exited daemon identity.
    subprocess.run([peer.helpers / "agent2ssh", "daemon", "clear-stale",
                    "--expect-pid", str(pid), "--expect-instance", identity["instance_id"]],
                   env=peer.env, check=True, capture_output=True, timeout=20)
    if before_start:
        before_start()
    peer.start()
    assert peer.process.pid != pid and peer.health["instance_id"] != http_instance


def make_file(path):
    seed = hashlib.shake_256(b"M8-02 isolated transfer test").digest(PAGE * 2)
    with path.open("wb") as stream:
        for _ in range(21):
            stream.write(seed)
        stream.write(seed[:101])
    assert path.stat().st_size > 16 * 1024 * 1024


def digest_file(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for data in iter(lambda: stream.read(PAGE), b""):
            digest.update(data)
    return digest.hexdigest()


def direction(local, peer, upload):
    transfer_id = str(uuid.uuid4())
    src, dst = (local.files, peer.files) if upload else (peer.files, local.files)
    src = src / ("upload-source.bin" if upload else "download-source.bin")
    dst = dst / ("upload-target.bin" if upload else "download-target.bin")
    make_file(src)
    original = digest_file(src)

    def op(endpoint, name, expected=200, **kwargs):
        return request(local, endpoint, {"operation": name, "transfer_id": transfer_id,
                                         "recoverable": True} | kwargs, status=expected)

    binding, prefix = bind(local)
    assert "sftp.terminal.client_stream_recovery" in binding["file_extensions"]
    route = next({"profiles": row["profiles"], "proxies": row["proxies"]}
                 for row in binding["routes"] if row["host"] == "poc")
    with terminal(local, prefix) as (endpoint, old_terminal):
        before = run_client(local, endpoint, route, transfer_id, upload, src, dst, "interrupt")
        partial = op(endpoint, "status")
        assert partial["bytes"] == OFFSET and partial["status"] == "staged", partial
        assert not dst.exists()
        restart(peer)
    _, prefix = bind(local)
    with terminal(local, prefix) as (endpoint, new_terminal):
        assert new_terminal != old_terminal
        inspected = op(endpoint, "verify")
        assert inspected["bytes"] == OFFSET and inspected["status"] == "paused", inspected
        assert not dst.exists()
        if upload:
            request(peer, "/gate/pause", {"reason": "isolated M8-02 check"})
            try:
                op(endpoint, "verify")
                op(endpoint, "recover", expected=423, offset=OFFSET, sha256=partial["sha256"])
            finally:
                request(peer, "/gate/resume", {})
            op(endpoint, "upload_chunk", expected=409, offset=OFFSET,
               content_base64=base64.b64encode(b"must not write").decode())
            dst.write_bytes(b"conflicting destination")
            op(endpoint, "verify", expected=409)
            op(endpoint, "recover", expected=409, offset=OFFSET, sha256=partial["sha256"])
            assert dst.read_bytes() == b"conflicting destination"
            dst.unlink()
        else:
            op(endpoint, "download_chunk", expected=409, offset=OFFSET)
            metadata = src.stat()
            with src.open("r+b") as stream:
                first = stream.read(1)
                stream.seek(0)
                stream.write(bytes([first[0] ^ 1]))
            os.utime(src, ns=(metadata.st_atime_ns, metadata.st_mtime_ns))
            op(endpoint, "verify", expected=409)
            with src.open("r+b") as stream:
                stream.write(first)
            os.utime(src, ns=(metadata.st_atime_ns, metadata.st_mtime_ns))
        after = run_client(local, endpoint, route, transfer_id, upload, src, dst, "resume")
        assert op(endpoint, "status")["status"] == "finished"
    page_operation = "upload_chunk" if upload else "download_chunk"
    offsets = lambda entries: [int(row.split()[1]) for row in entries if row.startswith(page_operation)]
    assert offsets(before) == list(range(0, OFFSET + PAGE, PAGE))
    assert offsets(after) == list(range(OFFSET, src.stat().st_size, PAGE)), after
    assert after[:3] == ["verify -", "status -", f"recover {OFFSET}"], after
    assert dst.stat().st_size == src.stat().st_size and digest_file(dst) == original
    print(f"PASS {'upload' if upload else 'download'}: SIGKILL native client and daemon; "
          f"new attachment resumed at {OFFSET}; exact {dst.stat().st_size} bytes; no confirmed page resent", flush=True)


def expired_checkpoint(local, peer):
    transfer_id = str(uuid.uuid4())
    source = peer.files / "expired-source.bin"
    source.write_bytes(b"read-only validation after expiry")
    binding, prefix = bind(local)
    route = next({"profiles": row["profiles"], "proxies": row["proxies"]}
                 for row in binding["routes"] if row["host"] == "poc")
    base = {"transfer_id": transfer_id, "recoverable": True}

    def age():
        path = peer.profile / "terminal-client-stream-v1" / (transfer_id + ".json")
        record = json.loads(path.read_text())
        record["updated"]["secs_since_epoch"] -= 8 * 24 * 60 * 60
        path.write_text(json.dumps(record))

    with terminal(local, prefix) as (endpoint, _):
        request(local, endpoint, base | {"operation": "begin", "direction": "download",
                                        "path": str(source), "replace": False, "expected_route": route})
        restart(peer, before_start=age)

    _, prefix = bind(local)
    with terminal(local, prefix) as (endpoint, _):
        result = request(local, endpoint, base | {"operation": "verify"})
        assert result["status"] == "paused" and not result["recoverable"], result
        refused = request(local, endpoint, base | {"operation": "recover", "offset": 0,
                                                   "sha256": hashlib.sha256(b"").hexdigest()}, status=409)
        assert "expired" in refused["error"], refused
    print("PASS expired checkpoint permits read-only verification and rejects explicit resume", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    targets = parser.add_mutually_exclusive_group(required=True)
    targets.add_argument("--app", type=Path)
    targets.add_argument("--helpers", type=Path)
    args = parser.parse_args()
    helpers = args.helpers or args.app / "Contents" / "Helpers"
    for binary in ("agent2ssh", "agent2ssh-daemon"):
        assert (helpers / binary).is_file(), helpers / binary
    with FIXTURE["isolated_pair"](helpers.resolve()) as (local, peer):
        direction(local, peer, upload=True)
        direction(local, peer, upload=False)
        expired_checkpoint(local, peer)
