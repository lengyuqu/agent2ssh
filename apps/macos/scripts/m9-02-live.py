#!/usr/bin/env python3
"""Exercise M9-02's guarded copy and recovery against the candidate's bundled daemon."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import hashlib
import os
from pathlib import Path
from urllib.error import HTTPError
from uuid import uuid4

import runpy

sftp = runpy.run_path(str(Path(__file__).with_name("sftp-smoke.py")))
Terminal, assert_status, fixture, wait = (sftp[k] for k in ("Terminal", "assert_status", "fixture", "wait"))


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def source_version(path, remote=False):
    info = path.stat()
    return {"size": info.st_size, "modified_unix": int(info.st_mtime) if remote else info.st_mtime}


def run(app):
    limits = "default_source_per_minute = 300\ndefault_host_per_minute = 300\n"
    with fixture(app, rate_limits=limits) as (root, env, addr, _, _, request, relays), ExitStack() as stack:
        assert "sftp.terminal.directory_copy" in request("/health")["capabilities"]

        def open_terminal():
            terminal = Terminal(addr, env["AGENT2SSH_CONFIG_DIR"], "a")
            stack.callback(terminal.close)
            return terminal

        terminal = open_terminal()

        def operation(operation, remote, tab=terminal, **fields):
            return request(tab.route, {"operation": operation, "path": str(remote), **fields})

        def copy(direction, local, remote, tab=terminal, transfer_id=None, overwrite_hash=None, version=None):
            source = local if direction == "upload" else remote
            condition = {"source": version or source_version(source, remote=direction == "download")}
            if overwrite_hash is not None:
                condition["overwrite_hash"] = overwrite_hash
            return operation(direction, remote, tab=tab, local_path=str(local), directory_copy=condition,
                             transfer_id=transfer_id or str(uuid4()), resume=True, replace=overwrite_hash is not None)

        def mkdir(path, tab=terminal):
            return operation("mkdir", path, tab=tab, directory_copy={})

        source = root / "home" / "source"
        destination = root / "a" / "remote" / "source"
        (source / "nested").mkdir(parents=True)
        (destination / "nested").mkdir(parents=True)
        original = destination / "unrelated.txt"
        original.write_bytes(b"preserve me")
        local = source / "nested" / "report.bin"
        local.write_bytes(bytes(range(256)) * 32768)
        remote = destination / "nested" / "report.bin"
        remote.write_bytes(b"old target")
        fingerprint = operation("directory_fingerprint", remote)["sha256"]
        assert fingerprint == digest(remote)

        # Same size and same SFTP timestamp as the preview, with different bytes.
        prior = remote.stat()
        remote.write_bytes(b"new target")
        os.utime(remote, ns=(prior.st_atime_ns, prior.st_mtime_ns))
        assert_status(409, lambda: copy("upload", local, remote, overwrite_hash=fingerprint), "destination changed")
        assert remote.read_bytes() == b"new target"
        fingerprint = operation("directory_fingerprint", remote)["sha256"]
        assert copy("upload", local, remote, overwrite_hash=fingerprint)["bytes"] == local.stat().st_size
        assert digest(local) == digest(remote)
        assert original.read_bytes() == b"preserve me"
        assert mkdir(destination / "empty")["ok"]
        assert not list((destination / "empty").iterdir())
        assert_status(400, lambda: mkdir(destination / "empty"))

        conflict = destination / "nested" / "late.bin"
        conflict.write_bytes(b"new conflict")
        assert_status(409, lambda: copy("upload", local, conflict))
        assert conflict.read_bytes() == b"new conflict"
        assert copy("upload", local, destination / "nested" / "late (1).bin")["ok"]
        assert digest(destination / "nested" / "late (1).bin") == digest(local)
        assert_status(409, lambda: copy("upload", local, destination / "empty"))
        link = destination / "link"
        link.symlink_to(original)
        assert_status(400, lambda: operation("directory_fingerprint", link))
        assert_status(409, lambda: copy("upload", local, link))
        alias = destination / "alias"
        alias.symlink_to(destination / "nested", target_is_directory=True)
        assert_status(400, lambda: mkdir(alias / "unexpected-dir"), "directory location changed")
        assert_status(400, lambda: copy("upload", local, alias / "unexpected-file"), "directory location changed")
        assert not any((destination / "nested" / name).exists() for name in ("unexpected-dir", "unexpected-file"))
        assert link.is_symlink() and original.read_bytes() == b"preserve me"

        download = root / "home" / "download"
        download.mkdir()
        output = download / "report.bin"
        output.write_bytes(b"before")
        before = digest(output)
        output.write_bytes(b"edited")
        assert_status(409, lambda: copy("download", output, remote, overwrite_hash=before), "destination changed")
        assert output.read_bytes() == b"edited"
        assert copy("download", output, remote, overwrite_hash=digest(output))["bytes"] == local.stat().st_size
        assert digest(output) == digest(local)
        the_link = download / "link"
        the_link.symlink_to(output)
        assert_status(409, lambda: copy("download", the_link, remote))
        assert the_link.is_symlink()
        print("PASS upload/download bytes, pinned overwrite, late conflicts, link refusal, empty directory", flush=True)

        incoming = source / "large.bin"
        incoming.write_bytes(bytes(range(256)) * 65536)
        pending = destination / "large.bin"
        transfer_id = str(uuid4())
        version = source_version(incoming)
        relays[0].slow.set()
        executor = stack.enter_context(ThreadPoolExecutor(max_workers=1))
        reply = executor.submit(copy, "upload", incoming, pending, transfer_id=transfer_id, version=version)
        transfer_uri = terminal.route + "/transfers/" + transfer_id

        def active_bytes():
            try:
                return request(transfer_uri)["bytes"]
            except HTTPError as error:
                if error.code == 404:
                    return 0
                raise

        wait(active_bytes, "a nonempty staged partial", timeout=30)
        assert request(transfer_uri, {})["ok"]
        try:
            reply.result(timeout=30)
        except HTTPError as error:
            assert error.code == 410, (error.code, error.read().decode())
        else:
            raise AssertionError("Cancelled copy returned success")
        paused = request(f"/transfers/{transfer_id}")
        assert paused["status"] == "paused" and paused["bytes"] > 0 and not pending.exists(), paused
        # Re-open an attachment to the same loopback host and resume the owned
        # partial with the original id. The previous destination remains untouched.
        terminal.close()
        relays[0].slow.clear()
        second = open_terminal()
        final = copy("upload", incoming, pending, tab=second, transfer_id=transfer_id, version=version)
        assert final["resumed_from"] > 0
        assert final["resumed_from"] + final["bytes"] == incoming.stat().st_size
        assert digest(pending) == digest(incoming)
        assert request(f"/transfers/{transfer_id}")["status"] == "succeeded"
        assert_status(409, lambda: copy("upload", incoming, pending, tab=second,
                                        transfer_id=transfer_id, version=version), "completed")
        assert digest(remote) == digest(local) and original.read_bytes() == b"preserve me"
        assert mkdir(destination / "remaining-empty", tab=second)["ok"]
        assert not list((destination / "remaining-empty").iterdir())
        assert not list(destination.glob(".agent2ssh-*.resume.*"))
        print(f"PASS cancelled {paused['bytes']} staged bytes, reattached and resumed from {final['resumed_from']}, completed id rejected on replay", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    arguments = parser.parse_args()
    run(arguments.app.resolve(strict=True))
