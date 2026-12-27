#!/usr/bin/env python3
"""Exercise same-host managed exchange and native planning with isolated OpenSSH fixtures."""
import argparse
import hashlib
import json
from pathlib import Path
import runpy
import subprocess
from uuid import uuid4

SCRIPTS = Path(__file__).resolve().parent
EXCHANGE = runpy.run_path(str(SCRIPTS / "m8-exchange-live.py"))
PAIR = EXCHANGE["fx"]
request, bind, wait = EXCHANGE["request"], EXCHANGE["bind"], EXCHANGE["wait"]
CAPABILITY = "sftp.managed_exchange_same_host"


def transfer(source, destination, route, **kwargs):
    return {"operation": "exchange", "host": "poc", "path": str(source),
            "destination_host": "poc", "destination_path": str(destination),
            "transfer_id": str(uuid4()), "expected_routes": [route]} | kwargs


def route_for(binding, alias="poc"):
    return next({key: row[key] for key in ("profiles", "proxies")}
                for row in binding["routes"] if row["host"] == alias)


def verify_file(endpoint, prefix, root, route):
    source = root / "bytes 远程.bin"
    target_dir = root / "file-copies"
    target_dir.mkdir()
    target = target_dir / "same-host.bin"
    expected = source.read_bytes()
    path = prefix + "/transfers"
    operation = transfer(source, target, route)
    bad_route = route | {"profiles": [route["profiles"][0] | {"port": 1}, *route["profiles"][1:]]}
    invalid = request(endpoint, path, operation | {"expected_routes": [bad_route]}, status=409)
    assert invalid["code"] == "route_changed"
    assert not target.exists()
    same = request(endpoint, path, operation | {"destination_path": str(source)}, status=400)
    assert "same file" in same["error"]
    request(endpoint, path, operation)
    job = path + "/" + operation["transfer_id"]
    receipt = wait(lambda: request(endpoint, job), lambda row: row["status"] == "succeeded")
    assert receipt["sha256"] == hashlib.sha256(expected).hexdigest()
    assert target.read_bytes() == expected
    before = target.stat().st_mtime_ns
    duplicate = request(endpoint, path, operation, status=409)
    assert "completed" in duplicate["error"]
    assert target.stat().st_mtime_ns == before

    new_bytes = b"replacement\0\xff"
    source.write_bytes(new_bytes)
    stat = target.stat()
    replacement = transfer(source, target, route, replace=True, expected_destination={
        "size": stat.st_size, "modified_unix": int(stat.st_mtime)})
    request(endpoint, path, replacement)
    receipt = wait(lambda: request(endpoint, path + "/" + replacement["transfer_id"]),
                   lambda row: row["status"] == "succeeded")
    assert target.read_bytes() == new_bytes and receipt["sha256"] == hashlib.sha256(new_bytes).hexdigest()

    indirect = root / "same-directory-link"
    indirect.symlink_to(root, target_is_directory=True)
    alias = transfer(source, indirect / source.name, route)
    request(endpoint, path, alias)
    rejected = wait(lambda: request(endpoint, path + "/" + alias["transfer_id"]),
                    lambda row: row["status"] == "failed")
    assert "destination directory changed" in rejected["error"]
    assert source.read_bytes() == new_bytes
    print(f"PASS {'selected' if prefix else 'local'} daemon same-host copy, overwrite, route and path rejection, single publication",
          flush=True)


def verify_unknown(local, peer, prefix, route):
    source = peer.files / "pause.bin"
    with source.open("wb") as stream:
        stream.truncate(96 * 1024 * 1024)
    target = peer.files / "unknown-destination.bin"
    operation = transfer(source, target, route)
    job = operation["transfer_id"]
    request(local, prefix + "/transfers", operation)
    path = "/transfers/" + job
    request(local, prefix + path + "/pause", {})
    wait(lambda: request(local, prefix + path), lambda row: row["status"] == "paused")
    assert not target.exists()
    # Model a crash after the durable publication marker and before the receipt.
    (peer.profile / "managed-exchanges" / job / "publishing").write_text(json.dumps(job))
    prefix = EXCHANGE["restart"](local, peer, prefix)
    assert request(local, prefix + path)["status"] == "unknown"
    request(local, prefix + path + "/resume", {}, status=409)
    request(local, prefix + "/transfers", operation, status=409)
    assert not target.exists()
    print("PASS same-host pause before publication and interrupted publication remains unknown after restart", flush=True)


def run(helpers, backend_only):
    with PAIR["isolated_pair"](helpers) as (local, peer):
        binding, prefix = bind(local)
        assert CAPABILITY in local.health["capabilities"] and CAPABILITY in binding["health"]["capabilities"]
        local_access = request(local, "/remote-workflow/access")
        verify_file(local, "", local.files, route_for(local_access))
        route = route_for(binding)
        verify_file(local, prefix, peer.files, route)
        if not backend_only:
            env = local.env | {"AGENT2SSH_M10_03_LOCAL": str(local.files),
                               "AGENT2SSH_M10_03_PEER": str(peer.files)}
            subprocess.run(["swift", "test", "--package-path", SCRIPTS.parent, "--jobs", "3",
                            "--disable-automatic-resolution", "--filter", "IndependentFileTransfer"],
                           env=env, check=True, timeout=420)
        verify_unknown(local, peer, prefix, route)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--app", type=Path)
    group.add_argument("--helpers", type=Path)
    parser.add_argument("--backend-only", action="store_true")
    args = parser.parse_args()
    run((args.helpers or args.app / "Contents/Helpers").resolve(), args.backend_only)
