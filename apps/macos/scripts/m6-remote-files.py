#!/usr/bin/env python3
"""Verify native remote-file routes using two isolated daemons and two sshd endpoints."""
import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
from pathlib import Path
import runpy
import socket
import subprocess
import time
import uuid

import websocket

from smoke import DEFAULT_APP, release

PAGE = 512 * 1024
SIZE = 17 * 1024 * 1024 + 411
FIXTURE = runpy.run_path(str(Path(__file__).with_name("m5-remote-workflow.py")))


def digest(path):
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def bind(local, peer):
    reply = subprocess.run(
        [local.helpers / "agent2ssh", "daemon", "registry", "list"],
        env=local.env, check=True, capture_output=True, timeout=10,
    )
    registry = json.loads(reply.stdout)["snapshot"]["revision"]
    binding = local.request("/remote-workflow/bind", {"alias": "qa-peer", "registry": registry})
    assert binding["files"] and binding["terminal"] and binding["terminal_bound_route"]
    assert set(binding["file_extensions"]) >= {
        "sftp.terminal.client_stream", "sftp.terminal.advanced", "sftp.terminal.editor",
    }
    instance = binding["health"]["instance_id"]
    assert instance == peer.health["instance_id"]
    expected = next(route for route in binding["routes"] if route["host"] == "poc")
    assert expected["profiles"][0]["port"] == peer.ssh_port
    assert expected["profiles"][0]["port"] != local.ssh_port
    return f"/remote-workflow/qa-peer/{registry}/{instance}", {
        "profiles": expected["profiles"], "proxies": expected["proxies"],
    }


def drop_reply(local, path, payload, was_processed):
    """Send one complete request and disconnect before reading any response."""
    body = json.dumps(payload).encode()
    address, port = local.addr.split(":")
    with socket.create_connection((address, int(port)), timeout=5) as wire:
        wire.sendall(
            f"POST {path} HTTP/1.1\r\nHost: {local.addr}\r\n"
            f"Authorization: Bearer {local._token}\r\nContent-Type: application/json\r\n"
            f"Content-Length: {len(body)}\r\nConnection: close\r\n\r\n".encode() + body
        )
        deadline = time.monotonic() + 15
        while not was_processed() and time.monotonic() < deadline:
            time.sleep(0.015)
        assert was_processed(), "The request never reached the SSH attachment"
        # The fixture closes without consuming the receipt. Allowing the
        # daemon to see the full request first removes a TCP scheduling race.


class Streams:
    def __init__(self, local, route, expected):
        self.local = local
        self.route = route + "/client-stream?host=poc"
        self.expected = expected

    def post(self, identifier, operation, status=200, **fields):
        return self.local.request(self.route, {
            "operation": operation, "transfer_id": identifier, **fields,
        }, status=status)

    def begin(self, identifier, direction, path, replace=False, size=None, status=200):
        return self.post(identifier, "begin", status, direction=direction, path=str(path),
                         replace=replace, size=size, expected_route=self.expected)

    def chunk(self, identifier, chunk, offset, *, processed=None):
        body = {"offset": offset, "content_base64": base64.b64encode(chunk).decode()}
        if processed is not None:
            drop_reply(self.local, self.route, {
                "operation": "upload_chunk", "transfer_id": identifier, **body,
            }, processed)
            return None
        return self.post(identifier, "upload_chunk", **body)


def upload_download(local, peer, streams):
    source = local.files / "synthetic source.bin"
    with source.open("wb") as output:
        for index in range(0, SIZE, PAGE):
            page = hashlib.shake_256(f"m6 synthetic block {index}".encode()).digest(min(PAGE, SIZE - index))
            output.write(page)
    expected = digest(source)
    remote = peer.files / "large 远端.bin"
    upload_id = str(uuid.uuid4())
    stage = peer.files / f".agent2ssh-client-{upload_id}.part"
    assert streams.begin(upload_id, "upload", remote, size=SIZE)["total"] == SIZE
    assert stage.is_file() and not remote.exists()
    sent_offsets = []
    with source.open("rb") as input_file:
        for offset in range(0, PAGE * 4, PAGE):
            chunk = input_file.read(PAGE)
            sent_offsets.append(offset)
            result = streams.chunk(upload_id, chunk, offset,
                                   processed=(lambda: stage.stat().st_size == PAGE * 4)
                                   if offset == PAGE * 3 else None)
            if result is not None:
                assert result["bytes"] == offset + len(chunk)
        checkpoint = streams.post(upload_id, "status")
        assert checkpoint["bytes"] == PAGE * 4, checkpoint
        assert streams.post(upload_id, "pause")["status"] == "paused"
        assert stage.stat().st_size == checkpoint["bytes"] and not remote.exists()
        streams.post(upload_id, "upload_chunk", 410, offset=PAGE * 4, content_base64="eA==")
        resumed = streams.post(upload_id, "resume")
        assert resumed["resumed_from"] == PAGE * 4
        for offset in range(resumed["resumed_from"], SIZE, PAGE):
            chunk = input_file.read(PAGE)
            sent_offsets.append(offset)
            assert streams.chunk(upload_id, chunk, offset)["bytes"] == offset + len(chunk)
    assert sent_offsets == list(range(0, SIZE, PAGE))
    assert not remote.exists() and digest(stage) == expected
    queued = {"operation": "finish", "transfer_id": upload_id, "sha256": expected}
    drop_reply(local, streams.route, queued, remote.exists)
    receipt = streams.post(upload_id, "verify")
    assert receipt["status"] == "finished", receipt
    assert digest(remote) == expected and not stage.exists()
    assert set(p.name for p in local.files.iterdir()).isdisjoint({remote.name, stage.name})
    print(f"PASS {SIZE} byte upload, lost chunk and publish replies, resumed at {PAGE * 4} with unique offsets")

    download_id = str(uuid.uuid4())
    partial = local.files / ".download.part"
    destination = local.files / "download.bin"
    assert streams.begin(download_id, "download", remote)["total"] == SIZE
    requested = []
    for start, end in ((0, PAGE * 3), (PAGE * 3, SIZE)):
        with partial.open("ab") as output:
            assert output.tell() == start
            for offset in range(start, end, PAGE):
                page = streams.post(download_id, "download_chunk", offset=offset)
                requested.append(page["offset"])
                content = base64.b64decode(page["content_base64"], validate=True)
                assert len(content) <= PAGE and page["next_offset"] == offset + len(content)
                assert page["sha256"] == hashlib.sha256(content).hexdigest()
                output.write(content)
        if start == 0:
            streams.post(download_id, "pause")
            assert partial.stat().st_size == end and not destination.exists()
            assert streams.post(download_id, "resume")["resumed_from"] == end
    assert requested == list(range(0, SIZE, PAGE))
    assert streams.post(download_id, "finish")["status"] == "finished"
    partial.rename(destination)
    assert digest(destination) == expected
    print(f"PASS {SIZE} byte download, resumed at {PAGE * 3} with unique offsets")


def conflicts(local, peer, streams, route):
    data = b"replacement"
    target = peer.files / "conflict.txt"
    target.write_bytes(b"first user content")
    identifier = str(uuid.uuid4())
    streams.begin(identifier, "upload", target, replace=True, size=len(data))
    streams.chunk(identifier, data, 0)
    target.write_bytes(b"external writer wins")
    streams.post(identifier, "finish", 409, sha256=hashlib.sha256(data).hexdigest())
    assert target.read_bytes() == b"external writer wins"
    identifier = str(uuid.uuid4())
    streams.begin(identifier, "download", target)
    target.write_bytes(b"download source changed size")
    streams.post(identifier, "download_chunk", 409, offset=0)

    identifier = str(uuid.uuid4())
    new_name = peer.files / "bound-target"
    streams.begin(identifier, "upload", new_name, size=1)
    assert local.request(route + "/client-stream?host=poc-b", {
        "operation": "finish", "transfer_id": identifier, "sha256": hashlib.sha256(b"x").hexdigest(),
    }, status=410)
    profile = peer.profile / "hosts.json"
    original = profile.read_bytes()
    changed = json.loads(original)
    next(host for host in changed["hosts"] if host["name"] == "poc")["port"] = local.ssh_port
    profile.write_text(json.dumps(changed))
    try:
        refusal = streams.post(identifier, "upload_chunk", 409, offset=0, content_base64="eA==")
        assert refusal["code"] == "route_changed"
    finally:
        profile.write_bytes(original)
    assert not new_name.exists() and not (local.files / new_name.name).exists()
    print("PASS upload collision, source change, wrong terminal host and changed SSH route")


def editor_and_advanced(local, peer, route, expected):
    editor_route = route + "/editor?host=poc"
    advanced_route = route + "/advanced?host=poc"
    text_file = peer.files / "sample.sql"
    body = {"host": "poc", "path": str(text_file), "expected_route": expected}
    original = local.request(editor_route, body | {"operation": "read"})
    assert original["sha256"] == digest(text_file)
    new_text = b"SELECT 42 AS m6_file_fixture;\n"
    write = body | {
        "operation": "write", "expected_canonical_path": original["canonical_path"],
        "content_base64": base64.b64encode(new_text).decode(), "expected_sha256": original["sha256"],
    }
    assert local.request(editor_route, write)["verified"]
    assert text_file.read_bytes() == new_text and (local.files / text_file.name).read_bytes() != new_text
    assert local.request(editor_route, write, status=409)["code"] == "sftp_conflict"
    search = local.request(advanced_route, {
        "operation": "search", "path": str(peer.files), "pattern": "*.sql", "expected_route": expected,
    })
    assert any(item["name"] == text_file.name for item in search["entries"])
    link = peer.files / "link.sql"
    link.symlink_to(text_file.name)
    for operation in ("readlink", "resolve"):
        result = local.request(advanced_route, {
            "operation": operation, "path": str(link), "expected_route": expected,
        })
        assert result, operation
        assert text_file.name in json.dumps(result)
    selected = local.request(advanced_route, {
        "operation": "stat", "paths": [str(text_file)], "expected_route": expected,
    })["entries"][0]["target"]
    grant = local.request(advanced_route, {
        "operation": "prepare_chmod", "targets": [selected], "mode": 0o640, "expected_route": expected,
    })["grant"]
    reply = local.request(advanced_route, {
        "operation": "commit_chmod", "grant": grant, "expected_route": expected,
    })
    assert reply["items"][0]["verified"] and (text_file.stat().st_mode & 0o777) == 0o640
    print("PASS attached editor read, verified atomic save, stale CAS conflict, glob, links, resolve and chmod")


def approvals(local, peer, streams):
    policy_file = peer.profile / "approval_policies.toml"
    with policy_file.open("a") as config:
        config.write('''
[[policies]]
name = "M6 isolated upload approval"
hosts = ["poc"]
command_pattern = "sftp upload *approval-*.bin"
requires_approval = true
ttl_secs = 20
''')
    for approve in (False, True):
        target = peer.files / ("approval-allow.bin" if approve else "approval-reject.bin")
        identifier = str(uuid.uuid4())
        with ThreadPoolExecutor(max_workers=1) as worker:
            start = worker.submit(streams.begin, identifier, "upload", target, False, 0,
                                  200 if approve else 403)
            deadline = time.monotonic() + 10
            pending = None
            while time.monotonic() < deadline and not start.done():
                approvals = peer.request("/approvals")
                pending = next((item for item in approvals if item.get("status") == "pending" and str(target) in item.get("command", "")), None)
                if pending:
                    break
                time.sleep(0.05)
            assert pending, start.result() if start.done() else "No peer approval appeared"
            assert not target.exists() and not (peer.files / f".agent2ssh-client-{identifier}.part").exists()
            assert not local.request("/approvals")
            decision = "approve" if approve else "reject"
            peer.request(f"/approvals/{pending['id']}/{decision}", {})
            start.result()
        if approve:
            assert streams.post(identifier, "finish", sha256=hashlib.sha256(b"").hexdigest())["status"] == "finished"
            assert target.read_bytes() == b""
        else:
            assert not target.exists() and not (peer.files / f".agent2ssh-client-{identifier}.part").exists()
    print("PASS rejected and approved upload on peer; no SFTP staging before its decision")


def restored_terminal(local, prefix, expected):
    def connect(route, target=prefix):
        value = base64.b64encode(json.dumps(route).encode()).decode()
        return websocket.create_connection(
            f"ws://{local.addr}{target}/terminal?host=poc", timeout=12, suppress_origin=True,
            header={"Authorization": f"Bearer {local._token}", "X-Agent2SSH-Terminal-Route": value},
        )

    changed = json.loads(json.dumps(expected))
    changed["profiles"][0]["port"] = local.ssh_port
    for target, stale in [("", expected), (prefix, changed)]:
        try:
            unexpected = connect(stale, target)
        except websocket.WebSocketBadStatusException as exc:
            assert exc.status_code == 409 and b"route_changed" in exc.resp_body
        else:
            unexpected.close()
            raise AssertionError("A stale alias opened a terminal")
    print("PASS changed route rejected before local and relayed terminal upgrades")
    return connect(expected)


def run(helpers):
    with FIXTURE["isolated_pair"](helpers) as (local, peer):
        FIXTURE["verify_pair"](local, peer)
        prefix, expected = bind(local, peer)
        terminal = restored_terminal(local, prefix, expected)
        try:
            hello = json.loads(terminal.recv())
            assert hello["type"] == "connected", hello
            route = prefix + "/sftp/terminal/" + hello["terminal_id"]
            streams = Streams(local, route, expected)
            upload_download(local, peer, streams)
            conflicts(local, peer, streams, route)
            editor_and_advanced(local, peer, route, expected)
            approvals(local, peer, streams)
            (local.profile / "remotes.toml").write_text("# registration removed\n")
            assert streams.post(str(uuid.uuid4()), "status", 409)["code"] == "remote_registry_changed"
            local.register(peer)
            release(peer.process)
            peer.start()
            assert streams.post(str(uuid.uuid4()), "status", 409)["code"] == "remote_instance_changed"
            print("PASS stale registry and restarted service cannot route an attachment request")
        finally:
            terminal.close(timeout=1)


def swift_live(helpers):
    with FIXTURE["isolated_pair"](helpers) as (local, _):
        environment = local.env | {"AGENT2SSH_M6_FILES_FIXTURE": str(local.root.parent)}
        subprocess.run([
            "swift", "test", "--package-path", str(Path(__file__).resolve().parents[1]),
            "--disable-automatic-resolution", "--jobs", "3", "--filter", "RemoteStreamFilesLiveTests",
        ], env=environment, timeout=600, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=DEFAULT_APP)
    parser.add_argument("--helpers", type=Path, help="Directory containing the CLI and daemon sidecars")
    parser.add_argument("--swift-live", action="store_true", help="Also exercise the native Swift client")
    args = parser.parse_args()
    helpers = (args.helpers or args.app / "Contents/Helpers").resolve()
    run(helpers)
    if args.swift_live:
        swift_live(helpers)


if __name__ == "__main__":
    main()
