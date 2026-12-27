#!/usr/bin/env python3
"""Verify remote automation, sessions, and review through two isolated daemons and sshd."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import runpy
import secrets
import subprocess
import time
from urllib.error import HTTPError
from urllib.parse import urlencode
from urllib.request import Request
import uuid


FIXTURE = runpy.run_path(str(Path(__file__).with_name("m5-remote-workflow.py")))


def request(endpoint, path, body=None, *, status=200, method=None, token=None):
    req = Request(endpoint.url + path, data=None if body is None else json.dumps(body).encode(),
                  method=method,
                  headers={"Content-Type": "application/json",
                           "Authorization": f"Bearer {token or endpoint._token}"})
    try:
        response = endpoint.opener.open(req, timeout=25)
    except HTTPError as error:
        response = error
    with response:
        raw = response.read()
        if response.status != status:
            raise AssertionError(f"{req.get_method()} {path}: HTTP {response.status}, expected {status}: {raw!r}")
        return json.loads(raw)


def poll(read, accepts, label):
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        value = read()
        if accepts(value):
            return value
        time.sleep(0.1)
    raise AssertionError(f"Timed out waiting for {label}")


def bind(local, alias="qa-peer"):
    output = subprocess.run(
        [local.helpers / "agent2ssh", "daemon", "registry", "list"],
        env=local.env, check=True, capture_output=True, timeout=10,
    )
    revision = json.loads(output.stdout)["snapshot"]["revision"]
    binding = request(local, "/remote-workflow/bind", {"alias": alias, "registry": revision})
    prefix = f"/remote-workflow/{alias}/{revision}/{binding['health']['instance_id']}"
    return binding, prefix


def playbooks_and_snippets(local, peer, prefix, routes):
    playbook = "same playbook"
    request(local, "/playbooks", {"name": playbook, "description": "local fixture", "steps": ["echo local >> events"]})
    saved = request(local, prefix + "/playbooks", {
        "name": playbook, "description": "peer fixture", "steps": ["echo peer-book >> events", "cat service.txt"],
    })
    assert any(row["name"] == playbook and row["steps"] == saved["steps"]
               for row in request(local, prefix + "/playbooks"))
    preview = request(local, prefix + "/playbooks/same%20playbook/dry-run",
                      {"expected_playbook": saved})
    assert preview["steps"][0]["command_resolved"] == "echo peer-book >> events"
    body = {"playbook": playbook, "host": "poc", "expected_playbook": saved, "expected_route": routes["poc"]}
    request(local, prefix + "/playbooks/runs", body | {"force": True}, status=403)
    request(local, prefix + "/playbooks/runs", body | {"host": "missing"}, status=403)
    old_route = {"profiles": [routes["poc"]["profiles"][0] | {"port": local.ssh_port}],
                 "proxies": routes["poc"]["proxies"]}
    refused = request(local, prefix + "/playbooks/runs", body | {"expected_route": old_route}, status=409)
    assert refused["code"] == "route_changed"
    assert peer.markers() == local.markers() == []
    run_id = str(uuid.uuid4())
    run_path = prefix + "/playbooks/runs/" + run_id
    submitted = request(local, prefix + "/playbooks/runs", body | {"run_id": run_id})
    assert submitted["run_id"] == run_id
    run = poll(lambda: request(local, run_path), lambda row: row["finished"], "playbook result")
    assert run["outcome"]["result"]["steps_completed"][-1]["result"]["stdout"] == "peer\n"
    assert peer.markers() == ["peer-book"] and not local.markers()
    request(local, prefix + "/playbooks/runs", body | {"run_id": run_id})
    assert peer.markers() == ["peer-book"] and not local.markers()
    request(local, prefix + "/playbooks/same%20playbook", method="DELETE")
    assert any(row["name"] == playbook for row in request(local, "/playbooks"))
    assert all(row["name"] != playbook for row in request(local, prefix + "/playbooks"))

    snippet = "same snippet"
    request(local, "/snippets", {"name": snippet, "command": "echo local >> events"})
    request(local, prefix + "/snippets", {"name": snippet, "command": "echo peer-snippet >> events"})
    body = {"name": snippet, "hosts": ["poc"], "params": {}, "expected_routes": [routes["poc"]]}
    preview = request(local, prefix + "/snippets/run", body | {"preview": True})
    assert preview["command"] == "echo peer-snippet >> events"
    request(local, prefix + "/snippets/run", body |
            {"expected_snippet": preview["snippet"], "expected_routes": [old_route]}, status=409)
    assert peer.markers() == ["peer-book"]
    result = request(local, prefix + "/snippets/run", body | {"expected_snippet": preview["snippet"]})
    assert result["result"]["results"][0]["result"]["exit_code"] == 0
    assert peer.markers().count("peer-snippet") == 1 and not local.markers()
    request(local, prefix + "/snippets/same%20snippet", method="DELETE")
    assert any(row["name"] == snippet for row in request(local, "/snippets"))
    assert all(row["name"] != snippet for row in request(local, prefix + "/snippets"))
    print("PASS same-name playbooks and snippets, remote CRUD, preview, result and execution counts", flush=True)


def terminals_and_sessions(local, peer, prefix, routes):
    sockets = [local.terminal(prefix), local.terminal(prefix)]
    try:
        targets = []
        for connection in sockets:
            announced = json.loads(connection.recv())
            assert announced["type"] == "connected"
            targets.append({"terminal_id": announced["terminal_id"], "host": "poc"})
        body = {"targets": targets, "command": "echo peer-broadcast >> events", "all_or_nothing": True}
        preview = request(local, prefix + "/terminal/broadcast/preview", body)
        assert not preview["enqueued_any"]
        assert all(row["authorized"] and not row["sent"] for row in preview["targets"])
        result = request(local, prefix + "/terminal/broadcast", body)
        assert result["enqueued_any"] and all(row["sent"] for row in result["targets"])
        poll(peer.markers, lambda rows: rows.count("peer-broadcast") == 2, "broadcast count")
        assert not local.markers()
    finally:
        for connection in sockets:
            connection.close(timeout=1)

    created = request(local, prefix + "/sessions", {"host": "poc", "expected_route": routes["poc"]})
    sid = created["id"]
    target = prefix + "/sessions/" + sid
    try:
        assert any(row["id"] == sid for row in request(local, prefix + "/sessions"))
        assert all(row["id"] != sid for row in request(local, "/sessions"))
        request(local, target + "/write", {"input": "echo peer-pty >> events; cat service.txt\n"})
        poll(peer.markers, lambda rows: rows.count("peer-pty") == 1, "persistent PTY count")
        output = request(local, target + "/read?timeout_ms=1500")
        assert "peer" in output["output"]
    finally:
        request(local, target, method="DELETE")

    # A named synthetic environment starts in the peer daemon's isolated directory.
    (peer.profile / "environments.toml").write_text(
        f'[[environment]]\nid = "m6-proof"\nbase = "default"\ncwd = "{peer.files}"\n'
    )
    shells = request(local, prefix + "/local-environments")
    assert any(env["id"] == "m6-proof" or env["id"] == "local:m6-proof" for env in shells["environments"])
    shell = request(local, prefix + "/resident-sessions", {"host": "local:m6-proof"})
    target = prefix + "/resident-sessions/" + shell["id"]
    try:
        assert not request(local, "/resident-sessions")
        run = request(local, target + "/exec", {
            "command": "export M6_PROOF=peer; echo peer-resident >> events",
        })
        assert run["exit_code"] == 0
        run = request(local, target + "/exec", {"command": 'echo "$M6_PROOF"'})
        assert run["stdout"].strip() == "peer"
        assert request(local, target)["host"] == "local:m6-proof"
        assert peer.markers().count("peer-resident") == 1
    finally:
        request(local, target, method="DELETE")
    assert not local.markers()
    print("PASS two-terminal broadcast, persistent PTY, named resident shell and once-only writes", flush=True)


def forwards(local, prefix, routes):
    body = {"host": "poc", "direction": "local", "bind_port": 0,
            "target_host": "127.0.0.1", "target_port": 8222, "expected_route": routes["poc"]}
    rule = request(local, prefix + "/forwards", body)
    path = prefix + "/forwards/" + rule["id"]
    try:
        assert any(row["id"] == rule["id"] for row in request(local, prefix + "/forwards/stats"))
        assert all(row["id"] != rule["id"] for row in request(local, "/forwards"))
        request(local, path + "/stop", {})
        request(local, path + "/start", {})
    finally:
        request(local, path, method="DELETE")
    assert all(row["id"] != rule["id"] for row in request(local, prefix + "/forwards"))
    print("PASS forwarding list, create, stats, start, stop and delete on the peer only", flush=True)


def review(local, peer, prefix):
    with ThreadPoolExecutor(max_workers=1) as executor:
        for decision in ("approve", "reject"):
            marker = f"A2S_POC_M6_{decision}"
            command = f"echo {marker} >> events"
            pending = executor.submit(request, local, prefix + "/exec", {"host": "poc", "command": command},
                                      status=200 if decision == "approve" else 403)
            matching = lambda: [row for row in request(local, prefix + "/approvals")
                                if row["command"] == command and row["status"] == "pending"]
            card = poll(matching, bool, "selected-service approval")[0]
            assert all(row["id"] != card["id"] for row in request(local, "/approvals"))
            assert card["host"] == "poc"
            path = prefix + f"/approvals/{card['id']}/{decision}"
            invalid = {"command": "echo rewritten"}
            if decision == "approve":
                invalid["force"] = True
            request(local, path, invalid, status=400)
            assert request(local, path, method="POST")["ok"]
            pending.result(timeout=15)
            assert peer.markers().count(marker) == (1 if decision == "approve" else 0)
            query = "/audit?" + urlencode({"host": "poc", "agent": "native-remote", "search": marker})
            rows = request(local, prefix + query)
            assert rows and all(row["host"] == "poc" for row in rows)
            assert not request(local, query)
    request(peer, "/gate/pause", {"reason": "M6 test"})
    try:
        assert request(local, prefix + "/gate")["mode"] == "paused"
        assert request(local, "/gate")["mode"] != "paused"
        request(local, prefix + "/exec", {"host": "poc", "command": "echo gate-escaped >> events"}, status=423)
    finally:
        request(peer, "/gate/resume", {})
    assert "gate-escaped" not in peer.markers()
    assert not local.markers()
    print("PASS bound human approve/reject, service-local audit filters, and gate refusal", flush=True)


def restrictions(local, peer, prefix):
    for operation in ("/shutdown", "/gate/pause", "/secrets/unlock", "/secrets/change-password"):
        request(local, prefix + operation, method="GET", status=404)
    for operation in ("/secrets/unlock", "/secrets/change-password"):
        request(local, prefix + operation, {}, method="POST", status=404)
    if "remote.workflow.extended_settings" in peer.health["capabilities"]:
        status = request(local, prefix + "/secrets/status")
        assert status == request(peer, "/secrets/status")
        assert isinstance(status["unlocked"], bool)
        assert request(local, prefix + "/prompts/pending")["count"] == 0
    else:
        request(local, prefix + "/secrets/status", status=404)
    request(local, prefix + "/audit?token=ignored", status=400)
    request(local, prefix + "/audit?host=poc&host=poc-b", status=400)

    stale_instance = peer.health["instance_id"]
    FIXTURE["release"](peer.process)
    peer.start()
    assert peer.health["instance_id"] != stale_instance
    assert request(local, prefix + "/approvals", status=409)["code"] == "remote_instance_changed"
    _, prefix = bind(local)

    scoped = secrets.token_hex(16)
    tokens = peer.profile / "daemon_tokens.toml"
    tokens.touch(mode=0o600)
    tokens.write_text(f'[[tokens]]\nname = "m6-restricted"\ntoken = "{scoped}"\n[tokens.scope]\nallowed_hosts = ["poc"]\n')
    wrong_instance = prefix.rsplit("/", 1)[0] + "/" + str(uuid.uuid4())
    assert request(local, wrong_instance + "/approvals", status=409)["code"] == "remote_instance_changed"
    with (local.profile / "remotes.toml").open("a") as handle:
        handle.write(
            f'\n[[remotes]]\nalias = "receiver-scope"\nurl = "{peer.url}"\ntoken = "{scoped}"\n'
            f'\n[[remotes]]\nalias = "registration-scope"\nurl = "{peer.url}"\ntoken = "{peer._token}"\n'
            '[remotes.scope]\nallowed_hosts = ["poc"]\n'
        )
    for alias in ("receiver-scope", "registration-scope"):
        binding, scoped_prefix = bind(local, alias)
        assert not binding["non_file"]
        assert len(binding["hosts"]) == 1
        assert request(local, scoped_prefix + "/audit", status=403)["code"] == "remote_workflow_scoped"
        if "remote.workflow.extended_settings" in peer.health["capabilities"]:
            for operation in ("/secrets/status", "/prompts/pending", "/doctor", "/config/export"):
                refused = request(local, scoped_prefix + operation, status=403)
                assert refused["code"] == "remote_workflow_scoped"
        assert not request(local, scoped_prefix + "/access")["non_file"]
    assert request(local, prefix + "/approvals", status=409)["code"] == "remote_registry_changed"
    assert local.process.poll() is None and peer.process.poll() is None
    print("PASS operation allowlist, both scopes, stale instance and changed registry", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=FIXTURE["DEFAULT_APP"])
    parser.add_argument("--helpers", type=Path, help="Directory containing the built daemon and CLI")
    parser.add_argument("--swift-live", action="store_true", help="Also run the Swift client against a fresh pair")
    args = parser.parse_args()
    helpers = (args.helpers or args.app / "Contents/Helpers").resolve()
    with FIXTURE["isolated_pair"](helpers) as (local, peer):
        binding, prefix = bind(local)
        assert binding["non_file"] and binding["health"]["instance_id"] == peer.health["instance_id"]
        assert local.health["instance_id"] != peer.health["instance_id"]
        assert request(local, prefix + "/access")["non_file"]
        routes = {item["host"]: {"profiles": item["profiles"], "proxies": item["proxies"]}
                  for item in binding["routes"]}
        assert routes["poc"]["profiles"][0]["port"] == peer.ssh_port
        playbooks_and_snippets(local, peer, prefix, routes)
        terminals_and_sessions(local, peer, prefix, routes)
        forwards(local, prefix, routes)
        review(local, peer, prefix)
        restrictions(local, peer, prefix)
    if args.swift_live:
        with FIXTURE["isolated_pair"](helpers) as (local, _):
            subprocess.run([
                "swift", "test", "--package-path", str(Path(__file__).resolve().parents[1]),
                "--disable-automatic-resolution", "--jobs", "3", "--filter", "RemoteNonFileTests",
            ], env=local.env | {"AGENT2SSH_M6_02_FIXTURE": "1"}, timeout=600, check=True)


if __name__ == "__main__":
    main()
