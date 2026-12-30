#!/usr/bin/env python3
"""Exercise managed SHA-256 alternatives on two isolated loopback SSH servers."""
import argparse
import hashlib
from pathlib import Path
import runpy
import shlex
import shutil
import time
import uuid

fx = runpy.run_path(str(Path(__file__).with_name("m7-02-live.py")))


def probe_mode(endpoint, mode):
    # Only change the fixture's exec channel. The SFTP subsystem keeps its
    # original environment, including when the fixture denies all execs.
    shell = endpoint.root / "fixture-shell"
    original = endpoint.root / "original-shell"
    if not original.exists():
        shutil.copyfile(shell, original)
    if mode in ("sha256sum", "shasum", "openssl", "missing"):
        directory = endpoint.root / mode
        directory.mkdir(exist_ok=True)
        if mode != "missing":
            tool = shutil.which(mode)
            if not tool:
                raise RuntimeError(f"{mode} is unavailable for this fixture")
            (directory / mode).symlink_to(tool)
        action = f'PATH={shlex.quote(str(directory))} exec /bin/sh -c "$SSH_ORIGINAL_COMMAND"'
    else:
        action = {
            "denied": "exit 126",
            "timeout": "exec /bin/sleep 15",
            "malformed": "read -r file; echo invalid; exit 0",
            "mismatch": "read -r file; echo " + "0" * 64 + "; exit 0",
            "normal": 'exec /bin/sh -c "$SSH_ORIGINAL_COMMAND"',
        }[mode]
    script = original.read_text()
    default = 'exec /bin/sh -c "$SSH_ORIGINAL_COMMAND"'
    assert script.count(default) == 1
    shell.write_text(script.replace(default, action))


def transfer(peer, **body):
    job = str(uuid.uuid4())
    peer.request("/transfers", {"transfer_id": job, "host": "poc", **body})
    deadline = time.monotonic() + 25
    while time.monotonic() < deadline:
        row = peer.request("/transfers/" + job)
        if row["status"] != "running":
            return row
        time.sleep(.05)
    raise AssertionError("transfer never completed")


def run(helpers):
    with fx["isolated_pair"](helpers) as (local, peer):
        source = peer.files / "source ' $ 远程.bin"
        source.write_bytes(bytes(range(251)) * 4096)
        expected = hashlib.sha256(source.read_bytes()).hexdigest()
        for mode in ("sha256sum", "shasum", "openssl", "missing", "denied", "malformed", "timeout", "mismatch"):
            if mode == "sha256sum" and not shutil.which(mode):
                print("SKIP sha256sum unavailable on this Mac")
                continue
            probe_mode(peer, mode)
            target = local.files / mode
            start = time.monotonic()
            row = transfer(peer, operation="upload", path=str(target), local_path=str(source), replace=True)
            elapsed = time.monotonic() - start
            if mode == "mismatch":
                assert row["status"] == "failed" and "verification failed" in row["error"], row
                assert not target.exists()
                assert (target.parent / f".agent2ssh-{row['transfer_id']}.resume.part").exists()
                assert row["verification_method"] == "remote_sha256"
            else:
                method = "remote_sha256" if mode in ("sha256sum", "shasum", "openssl") else "sftp_readback"
                assert row["status"] == "succeeded" and row["verification_method"] == method, row
                assert row["sha256"] == expected and target.read_bytes() == source.read_bytes()
                if mode == "timeout":
                    assert 9 < elapsed < 15, elapsed
            print("PASS", mode, row["verification_method"], round(elapsed, 2), flush=True)

        binding, _ = fx["bind"](local)
        routes = {r["host"]: {k: r[k] for k in ("profiles", "proxies")} for r in binding["routes"]}
        target = local.files / "existing.bin"
        target.write_bytes(b"original")
        probe_mode(peer, "normal")
        for mode, method in [("normal", "remote_sha256"), ("denied", "sftp_readback")]:
            probe_mode(local, mode)
            row = transfer(peer, operation="exchange", path=str(source), destination_host="other-ssh",
                           destination_path=str(target), replace=True,
                           expected_routes=[routes["poc"], routes["other-ssh"]])
            assert row["status"] == "succeeded" and row["sha256"] == expected, row
            assert row["source_verification_method"] == "remote_sha256", row
            assert row["verification_method"] == row["destination_verification_method"] == method, row
            assert target.read_bytes() == source.read_bytes()
            print("PASS exchange source remote_sha256, destination", method, flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--helpers", type=Path, required=True)
    run(parser.parse_args().helpers.resolve())
