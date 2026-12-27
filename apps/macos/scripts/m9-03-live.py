#!/usr/bin/env python3
"""Verify M9-03 against the candidate helpers and isolated loopback OpenSSH."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import hashlib
import json
from pathlib import Path
import runpy
import subprocess
import tempfile
from urllib.error import HTTPError
from uuid import uuid4

SCRIPTS = Path(__file__).resolve().parent
SFTP = runpy.run_path(str(SCRIPTS / "sftp-smoke.py"))
EXCHANGE = runpy.run_path(str(SCRIPTS / "m8-exchange-live.py"))
PAIR = EXCHANGE["fx"]
request, bind = EXCHANGE["request"], EXCHANGE["bind"]
MIB = 1024 * 1024


def ordinary_download(app):
    with SFTP["fixture"](app, slow=True) as (root, env, addr, _, _, send, relays):
        assert "sftp.terminal.large_download" in send("/health")["capabilities"]
        tab = SFTP["Terminal"](addr, env["AGENT2SSH_CONFIG_DIR"], "a")
        try:
            source = root / "a/remote/large download.bin"
            target = root / "home/download.bin"
            expected = hashlib.sha256()
            with source.open("wb") as stream:
                for index in range(104):
                    block = bytes([index]) * MIB
                    stream.write(block)
                    expected.update(block)
            job = str(uuid4())
            payload = {"operation": "download", "path": str(source), "local_path": str(target),
                       "transfer_id": job, "resume": True}
            SFTP["assert_status"](400, lambda: send(tab.route, payload), "capped at 100 MiB")
            assert not target.exists()
            SFTP["assert_status"](400, lambda: send(
                tab.route, payload | {"resume": False, "large_file": True}), "resumable staging")
            payload["large_file"] = True
            progress = tab.route + "/transfers/" + job
            with ThreadPoolExecutor(max_workers=1) as pool:
                download = pool.submit(send, tab.route, payload)

                def middle():
                    if download.done():
                        raise AssertionError(f"Download ended before cancellation: {download.result()}")
                    try:
                        state = send(progress)
                        return 0 < state["bytes"] < state["total"] == 104 * MIB
                    except HTTPError as error:
                        if error.code != 404:
                            raise
                        return False

                SFTP["wait"](middle, "large download intermediate progress")
                assert send(progress, {})["ok"]
                SFTP["assert_status"](410, download.result)
            partial = target.with_name(f".agent2ssh-{job}.resume.part")
            offset = partial.stat().st_size
            assert 0 < offset < 104 * MIB and not target.exists()
            relays[0].slow.clear()
            done = send(tab.route, payload)
            assert done["resumed_from"] == offset and offset + done["bytes"] == 104 * MIB
            assert EXCHANGE["digest"](target) == expected.hexdigest() == done["sha256"]
            assert not partial.exists()
            print(f"PASS ordinary 104 MiB download resumed at {offset}, SHA-256 {done['sha256']}", flush=True)
        finally:
            tab.close()


def load_registry(endpoint, alias, other):
    registry = endpoint.profile / "remotes.toml"
    with registry.open("a") as stream:
        stream.write(f'\n[[remotes]]\nalias = "{alias}"\nurl = "{other.url}"\ntoken = "{other._token}"\n')


def remote_tree(helpers, legacy_helpers, swift):
    with PAIR["isolated_pair"](helpers) as (local, peer), ExitStack() as stack:
        if legacy_helpers:
            legacy = PAIR["FIXTURE"]["Endpoint"](stack, legacy_helpers, local.root.parent, "legacy")
            legacy.start()
            load_registry(local, "legacy-peer", legacy)
            legacy_binding, legacy_prefix = bind(local, "legacy-peer")
            assert not legacy_binding.get("managed_exchange_tree")
            assert "sftp.managed_exchange" in legacy_binding["health"]["capabilities"]
            for route in ("entries", "file", "mkdir"):
                error = request(local, legacy_prefix + "/sftp/" + route, {"host": "poc"}, status=412)
                assert error["code"] == "remote_exchange_tree_unsupported"
            print("PASS legacy binding keeps file exchange without tree support", flush=True)

        binding, prefix = bind(local)
        assert binding["managed_exchange_tree"] is True
        routes = {row["host"]: {key: row[key] for key in ("profiles", "proxies")} for row in binding["routes"]}
        source = peer.files / "source-tree"
        destination = local.files / "target-tree"
        (source / "中文 目录" / "empty").mkdir(parents=True)
        destination.mkdir()
        all_files = [source / "中文 目录" / f"entry-{index:02}.bin" for index in range(35)]
        for index, path in enumerate(all_files):
            size = 3 * MIB if index < 6 else 600
            path.write_bytes(bytes([index]) * size)

        source_body = {"host": "poc", "path": str(source), "expected_route": routes["poc"]}
        request(local, prefix + "/sftp/entries", source_body | {"expected_route": None}, status=400)
        error = request(local, prefix + "/sftp/entries", source_body | {"expected_route": routes["other-ssh"]}, status=409)
        assert error["code"] == "route_changed"
        request(local, prefix + "/sftp/file", source_body | {"action": "chmod", "mode": 511}, status=400)
        request(local, prefix + "/sftp/mkdir", source_body | {"exclusive": False}, status=400)
        assert Path(request(local, prefix + "/sftp/file", source_body | {"action": "resolve"})["path"]).samefile(source)
        print("PASS selected-service route pin, read-only resolve and exclusive mkdir validation", flush=True)

        edited = local.files / "changed-since-preview.bin"
        edited.write_bytes(b"new destination content")
        job = str(uuid4())
        request(local, prefix + "/transfers", {
            "operation": "exchange", "host": "poc", "path": str(all_files[0]), "transfer_id": job,
            "destination_host": "other-ssh", "destination_path": str(edited), "replace": True,
            "expected_routes": [routes["poc"], routes["other-ssh"]],
            "expected_destination": {"size": 1, "modified_unix": 1},
        })
        rejection = EXCHANGE["wait"](lambda: request(local, prefix + "/transfers/" + job),
                                     lambda row: row["status"] == "failed")
        assert "changed since preview" in rejection["error"]
        assert edited.read_bytes() == b"new destination content"
        print("PASS changed destination is preserved after a previously selected overwrite", flush=True)

        if swift:
            package = SCRIPTS.parent
            env = local.env | {
                "AGENT2SSH_M9_03_SOURCE": str(source),
                "AGENT2SSH_M9_03_DESTINATION": str(destination),
                "AGENT2SSH_M9_03_LEGACY": str(legacy_helpers is not None),
            }
            subprocess.run(["swift", "test", "--package-path", package, "--jobs", "3",
                            "--disable-automatic-resolution", "--filter", "M903RemoteTreeLiveTests"],
                           env=env, check=True, timeout=420)
            output = destination / "中文 目录"
            assert (output / "empty").is_dir()
            for path in all_files:
                assert EXCHANGE["digest"](path) == EXCHANGE["digest"](output / path.name)
            assert len(list(output.iterdir())) == 36
            print("PASS native 35-file tree, empty directory, 32+3 dispatch and every output SHA-256", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--legacy-app", type=Path)
    parser.add_argument("--backend-only", action="store_true")
    args = parser.parse_args()
    app = args.app.resolve()
    helpers = app / "Contents/Helpers"
    assert all((helpers / binary).is_file() for binary in ("agent2ssh", "agent2ssh-daemon"))
    ordinary_download(app)
    remote_tree(helpers, args.legacy_app.resolve() / "Contents/Helpers" if args.legacy_app else None,
                swift=not args.backend_only)
    EXCHANGE["run"](helpers)
