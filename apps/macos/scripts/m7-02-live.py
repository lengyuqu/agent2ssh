#!/usr/bin/env python3
"""Verify advanced remote workflow against two isolated daemons and two loopback sshds."""
import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
import hashlib
import json
from pathlib import Path
import runpy
import secrets
import shutil
import subprocess
import tempfile
import uuid


M6 = runpy.run_path(str(Path(__file__).with_name("m6-remote-operations.py")))
FIXTURE = M6["FIXTURE"]
request, bind, poll = (M6[name] for name in ("request", "bind", "poll"))


@contextmanager
def isolated_pair(helpers):
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="a7-02-") as directory, ExitStack() as stack:
        root = Path(directory)
        peer = FIXTURE["Endpoint"](stack, helpers, root, "peer")
        local = FIXTURE["Endpoint"](stack, helpers, root, "local")
        local.register(peer)

        hosts_path = peer.profile / "hosts.json"
        config = json.loads(hosts_path.read_text())
        other = json.loads((local.profile / "hosts.json").read_text())["hosts"][0]
        config["hosts"].append(other | {"name": "other-ssh"})
        hosts_path.write_text(json.dumps(config))
        subprocess.run(
            [helpers / "agent2ssh", "known-hosts", "import", "--path", local.root / "known_hosts"],
            env=peer.env, check=True, stdout=peer.log, stderr=peer.log, timeout=20,
        )
        for endpoint in (peer, local):
            (endpoint.profile / "environments.toml").write_text(
                '[[environment]]\nid = "m7-proof"\nbase = "default"\n'
                f'cwd = "{endpoint.files}"\n'
            )
            endpoint.start()
        yield local, peer


def decode_base64(receipt):
    data = base64.b64decode(receipt["content_base64"], validate=True)
    assert receipt["sha256"] == hashlib.sha256(data).hexdigest()
    return data


def base64_and_batch(local, peer, prefix, routes):
    path = peer.files / "bytes 远程.bin"
    body = {"host": "poc", "path": str(path), "expected_route": routes["poc"], "max_bytes": 7}
    reply = request(local, prefix + "/sftp/read", body | {"offset": 2})
    assert (reply["offset"], reply["next_offset"]) == (2, 9)
    assert decode_base64(reply) == peer.payload[2:9]
    reply = request(local, prefix + "/sftp/read", body | {"tail_bytes": 7})
    assert decode_base64(reply) == peer.payload[-7:]
    assert reply["next_offset"] == len(peer.payload)
    request(local, prefix + "/sftp/read", body | {"expected_route": None}, status=400)
    refused = request(local, prefix + "/sftp/read", body | {"expected_route": routes["other-ssh"]}, status=409)
    assert refused["code"] == "route_changed"

    local_file = local.files / "same-name.bin"
    local_file.write_bytes(b"untouched local file")
    target = peer.files / local_file.name
    batch_id = str(uuid.uuid4())
    payload = b"peer mixed batch\0\xff"
    item = {"host": "poc", "path": str(target), "expected_route": routes["poc"]}
    steps = [
        item | {"id": "write", "operation": "write", "verify": True,
                "content_base64": base64.b64encode(payload).decode()},
        item | {"id": "read", "operation": "read", "max_bytes": 5},
        item | {"id": "stat", "operation": "stat"},
    ]
    bad = {"batch_id": str(uuid.uuid4()), "items": [steps[0], steps[1] | {"host": "local"}]}
    request(local, prefix + "/sftp/batch", bad, status=403)
    assert not target.exists()
    report = request(local, prefix + "/sftp/batch", {"batch_id": batch_id, "items": steps, "stop_on_error": True})
    assert report["finished"] and report["successful"] == 3, report
    assert [row["id"] for row in report["results"]] == ["write", "read", "stat"]
    assert report["results"][0]["result"]["verified"]
    assert decode_base64(report["results"][1]["result"]) == payload[:5]
    assert request(local, prefix + "/sftp/batch/" + batch_id) == report
    assert target.read_bytes() == payload and local_file.read_bytes() == b"untouched local file"
    print("PASS Base64 offset and tail, route refusal, ordered mixed batch and selected-service-only write", flush=True)


def execute_and_ping(local, peer, prefix, routes):
    body = {"hosts": ["poc", "other-ssh"], "expected_routes": [routes["poc"], routes["other-ssh"]]}
    results = request(local, prefix + "/ping", body)
    assert {row["host"]: row["reachable"] for row in results} == {"poc": True, "other-ssh": True}, results
    request(local, prefix + "/ping", body | {"hosts": ["local"]}, status=403)
    request(local, prefix + "/ping", body | {"expected_routes": [routes["other-ssh"]]}, status=409)
    run = {"host": "local:m7-proof", "command": "cat service.txt"}
    assert request(local, "/local-exec", run)["stdout"] == "local\n"
    assert request(local, prefix + "/local-exec", run)["stdout"] == "peer\n"
    request(local, prefix + "/local-exec", run | {"host": "poc"}, status=400)
    request(local, prefix + "/local-exec", run | {"force": True}, status=403)
    assert not local.markers() and not peer.markers()
    print("PASS route-bound batch Ping and read-only execution in the selected daemon's named environment", flush=True)


def restart_gui(app, local, job_id):
    fixture = local.root / "Agent2SSH M7-02 Fixture.app"
    shutil.copytree(app, fixture, symlinks=True)
    subprocess.run([
        "/usr/libexec/PlistBuddy", "-c", "Set :CFBundleIdentifier org.agent2ssh.native-m702-fixture",
        fixture / "Contents/Info.plist",
    ], check=True)
    subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", fixture], check=True)
    pids = []
    for stage in ("observe", "resume"):
        with (local.root / f"gui-{stage}.log").open("wb") as log:
            env = local.env.copy()
            env.pop("AGENT2SSH_NATIVE_CLI", None)
            process = subprocess.Popen([fixture / "Contents/MacOS/Agent2SSHNative"], env=env,
                                       stdout=log, stderr=log)
            pids.append(process.pid)
            try:
                subprocess.run(["swift", str(Path(__file__).with_name("m7-02-ui.swift")),
                                str(process.pid), job_id, stage], check=True, timeout=75)
            finally:
                FIXTURE["release"](process)
    assert pids[0] != pids[1]
    print("PASS two isolated packaged GUI processes reopened the same paused daemon job", flush=True)


def transfers(local, peer, prefix, routes, app=None):
    source = peer.files / "bytes 远程.bin"
    destination_dir = local.files / "copies"
    destination_dir.mkdir()

    def body(name, path=source):
        return {"operation": "exchange", "host": "poc", "path": str(path),
                "destination_host": "other-ssh", "destination_path": str(destination_dir / name),
                "transfer_id": str(uuid.uuid4()), "expected_routes": [routes["poc"], routes["other-ssh"]]}

    def start(data):
        started = request(local, prefix + "/transfers", data)
        assert started["transfer_id"] == data["transfer_id"] and started["status"] == "running", started
        return started

    def status(data, path=prefix):
        return request(local, path + "/transfers/" + data["transfer_id"])

    def wait(data, desired, path=prefix):
        row = poll(lambda: status(data, path),
                   lambda result: result["status"] != "running", desired)
        assert row["status"] == desired, row
        return row

    rejected = body("outside.bin")
    sentinel = local.files / "mac-only.bin"
    sentinel.write_bytes(b"Mac sentinel")
    request(local, prefix + "/transfers", rejected | {"local_path": str(sentinel)}, status=400)
    request(local, prefix + "/transfers", rejected | {"operation": "download", "local_path": str(sentinel)}, status=400)
    request(local, prefix + "/transfers", rejected | {"expected_routes": [routes["poc"]]}, status=409)
    assert sentinel.read_bytes() == b"Mac sentinel" and not (destination_dir / "outside.bin").exists()

    existing = peer.files / "peer-local-upload.bin"
    server_only = request(peer, "/transfers", {
        "host": "poc", "operation": "upload", "path": str(existing),
        "local_path": str(source), "transfer_id": str(uuid.uuid4()),
    })
    hidden_path = prefix + "/transfers/" + server_only["transfer_id"]
    request(local, hidden_path, status=404)
    request(local, hidden_path + "/pause", {}, status=404)

    copies = [body("parallel-one.bin"), body("parallel-two.bin")]
    with ThreadPoolExecutor(max_workers=2) as executor:
        launched = list(executor.map(start, copies))
    assert {row["transfer_id"] for row in launched} == {item["transfer_id"] for item in copies}
    for copy in copies:
        row = wait(copy, "succeeded")
        assert row["sha256"] == hashlib.sha256(peer.payload).hexdigest()
        assert Path(copy["destination_path"]).read_bytes() == peer.payload

    large = peer.files / "resume-source.bin"
    with large.open("wb") as stream:
        stream.truncate(24 * 1024 * 1024)
    paused = body("resumed.bin", large)
    start(paused)
    job = "/transfers/" + paused["transfer_id"]
    request(local, prefix + job + "/pause", {})
    wait(paused, "paused")
    peer_instance = peer.health["instance_id"]
    before = {item["transfer_id"] for item in request(local, prefix + "/transfers")["transfers"]}
    # Rebind as a fresh client. Both jobs and partial staging belong to the
    # existing receiver; the client supplies no file paths to resume.
    binding, rebound = bind(local)
    assert binding["health"]["instance_id"] == peer_instance
    assert paused["transfer_id"] in before
    assert paused["transfer_id"] in {item["transfer_id"] for item in request(local, rebound + "/transfers")["transfers"]}
    assert server_only["transfer_id"] not in before
    if app:
        restart_gui(app, local, paused["transfer_id"])
    else:
        request(local, rebound + job + "/resume", {})
    result = wait(paused, "succeeded", rebound)
    assert result["attempt"] == 2
    assert Path(paused["destination_path"]).read_bytes() == large.read_bytes()
    assert peer.process.poll() is None and local.process.poll() is None
    assert not request(local, "/transfers")["transfers"]
    print("PASS parallel SSH-to-SSH jobs, hidden daemon-local files, pause and resume after fresh client binding", flush=True)


def restrictions(local, peer, prefix):
    stale = prefix.rsplit("/", 1)[0] + "/" + str(uuid.uuid4())
    assert request(local, stale + "/transfers", status=409)["code"] == "remote_instance_changed"
    restricted = secrets.token_hex(16)
    tokens = peer.profile / "daemon_tokens.toml"
    tokens.touch(mode=0o600)
    tokens.write_text(f'[[tokens]]\nname = "m7-scoped"\ntoken = "{restricted}"\n[tokens.scope]\nallowed_hosts = ["poc"]\n')
    with (local.profile / "remotes.toml").open("a") as handle:
        handle.write(
            f'\n[[remotes]]\nalias = "receiving-token"\nurl = "{peer.url}"\ntoken = "{restricted}"\n'
            f'\n[[remotes]]\nalias = "registration"\nurl = "{peer.url}"\ntoken = "{peer._token}"\n'
            '[remotes.scope]\nallowed_hosts = ["poc"]\n'
        )
    for alias in ("receiving-token", "registration"):
        binding, scoped = bind(local, alias)
        assert not binding["advanced"]
        assert request(local, scoped + "/transfers", status=403)["code"] == "remote_workflow_scoped"
        assert request(local, scoped + "/local-exec", {}, status=403)["code"] == "remote_workflow_scoped"
    assert request(local, prefix + "/transfers", status=409)["code"] == "remote_registry_changed"
    print("PASS wrong instance, changed registration and both scope restrictions", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=FIXTURE["DEFAULT_APP"])
    parser.add_argument("--helpers", type=Path, help="Directory containing the daemon and CLI binaries")
    parser.add_argument("--gui", action="store_true",
                        help="Drive two isolated launches of the supplied app with macOS Accessibility")
    args = parser.parse_args()
    helpers = (args.helpers or args.app / "Contents/Helpers").resolve()
    with isolated_pair(helpers) as (local, peer):
        binding, prefix = bind(local)
        assert binding["advanced"]
        assert binding["health"]["instance_id"] == peer.health["instance_id"]
        assert peer.health["instance_id"] != local.health["instance_id"]
        assert "remote.workflow.managed_transfers" in binding["health"]["capabilities"]
        routes = {row["host"]: {"profiles": row["profiles"], "proxies": row["proxies"]}
                  for row in binding["routes"]}
        assert routes["poc"]["profiles"][0]["port"] == peer.ssh_port
        assert routes["other-ssh"]["profiles"][0]["port"] == local.ssh_port
        base64_and_batch(local, peer, prefix, routes)
        execute_and_ping(local, peer, prefix, routes)
        transfers(local, peer, prefix, routes, args.app.resolve() if args.gui else None)
        restrictions(local, peer, prefix)


if __name__ == "__main__":
    main()
