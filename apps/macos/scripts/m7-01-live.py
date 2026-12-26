#!/usr/bin/env python3
"""Exercise instance-bound management with separate local and peer profiles and sshd."""
import argparse
import json
from pathlib import Path
import runpy
import secrets
import subprocess
import uuid


M6 = runpy.run_path(str(Path(__file__).with_name("m6-remote-operations.py")))
FIXTURE = M6["FIXTURE"]
request = M6["request"]
bind = M6["bind"]


def host(endpoint, name, prefix=""):
    return next(row for row in request(endpoint, prefix + "/hosts") if row["name"] == name)


def names(endpoint, prefix=""):
    return {row["name"] for row in request(endpoint, prefix + "/hosts")}


def update(local, prefix, before, **fields):
    return request(local, prefix + "/hosts", {
        "intent": "update", "original_name": before["name"],
        "expected": before, "host": before | fields,
    }, method="PUT")


def remove(local, prefix, expected, *, status=200):
    return request(local, prefix + "/host-removals",
                   {"expected": expected, "expected_instance": prefix.rsplit("/", 1)[-1]},
                   status=status)


def hosts_and_routes(local, peer, prefix):
    local_poc = host(local, "poc")
    peer_poc = host(local, "poc", prefix)
    assert local_poc["port"] == local.ssh_port and peer_poc["port"] == peer.ssh_port
    assert not peer_poc.get("password") and not peer_poc.get("passphrase")

    group = {"id": "m7-proof", "name": "M7 proof", "color": "#4971BA", "sort_order": 2}
    proxy = {"id": "m7-proxy", "name": "M7 Proxy", "protocol": "http", "host": "127.0.0.1", "port": 3128}
    assert request(local, prefix + "/host-groups", group)["id"] == group["id"]
    assert request(local, prefix + "/proxies", proxy)["id"] == proxy["id"]
    assert request(local, prefix + "/proxies", proxy | {"password": "synthetic"}, status=400)
    assert all(row["id"] != group["id"] for row in request(local, "/host-groups"))
    assert not request(local, "/proxies")
    new = {"name": "m7-route", "host": "127.0.0.1", "port": peer.ssh_port,
           "group": group["id"], "proxy_id": proxy["id"], "jump_host": "poc-b"}
    created = request(local, prefix + "/hosts", {"intent": "create", "host": new}, method="PUT")
    assert created["jump_host"] == "poc-b" and created["proxy_id"] == proxy["id"]
    assert "m7-route" not in names(local)
    route = next(row for row in request(local, prefix + "/access")["routes"] if row["host"] == created["name"])
    assert [profile["name"] for profile in route["profiles"]] == ["m7-route", "poc-b"]
    assert {item["id"] for item in route["proxies"]} == {proxy["id"]}

    request(local, prefix + "/hosts", {"intent": "create", "host": new}, method="PUT", status=409)
    request(local, prefix + "/hosts", {
        "intent": "update", "original_name": "poc", "host": peer_poc | {"env": "forged"},
    }, method="PUT", status=400)
    request(local, prefix + "/hosts", {
        "intent": "update", "original_name": "poc", "expected": peer_poc,
        "host": peer_poc | {"password": "synthetic"},
    }, method="PUT", status=400)
    changed = update(local, prefix, peer_poc, env="m7-peer")
    assert changed["env"] == "m7-peer"
    request(local, prefix + "/hosts", {
        "intent": "update", "original_name": "poc", "expected": peer_poc, "host": peer_poc | {"env": "stale"},
    }, method="PUT", status=409)
    assert remove(local, prefix, peer_poc, status=409)["code"] == "host_conflict"
    assert host(local, "poc") == local_poc and host(peer, "poc") == changed

    assert remove(local, prefix, host(local, "poc-b", prefix), status=409)["code"] == "host_referenced"
    assert remove(local, prefix, created)["ok"]
    assert request(local, prefix + "/host-groups/" + group["id"], method="DELETE")["removed"]
    assert request(local, prefix + "/proxies/" + proxy["id"], method="DELETE")["removed"]
    assert "m7-route" not in names(peer)
    print("PASS peer-only host create/edit/remove, optimistic conflicts, jump, group and proxy", flush=True)


def import_and_trust(local, peer, prefix):
    # Each daemon's HOME carries a different default configuration. Omitting a
    # path must therefore select the peer's file, including for same-OS peers.
    for endpoint in (local, peer):
        default = Path(endpoint.env["HOME"]) / ".ssh/config"
        default.parent.mkdir(mode=0o700, exist_ok=True)
        default.write_text(f"Host import-{endpoint.label}\n  HostName 127.0.0.1\n  Port {endpoint.ssh_port}\n")
    request(local, prefix + "/hosts/import", {"path": "relative/config"}, status=400)
    imported = request(local, prefix + "/hosts/import", {})
    assert [item["name"] for item in imported] == ["import-peer"]
    named_file = peer.root / "chosen ssh config"
    named_file.write_text(f"Host explicit-peer\n  HostName 127.0.0.1\n  Port {peer.ssh_port}\n")
    assert request(local, prefix + "/hosts/import", {"path": str(named_file)})[0]["name"] == "explicit-peer"
    assert {"import-peer", "import-local", "explicit-peer"}.isdisjoint(names(local))
    assert {"import-peer", "explicit-peer"} <= names(peer)
    for name in ("import-peer", "explicit-peer"):
        assert remove(local, prefix, host(local, name, prefix))["ok"]

    # The fixture has already imported public keys for command execution.
    # Start trust checks from an empty peer trust store with local trust intact.
    local_trust = local.profile / "known_hosts.json"
    peer_trust = peer.profile / "known_hosts.json"
    local_baseline = local_trust.read_bytes()
    peer_trust.unlink()
    seen = request(local, prefix + "/hosts/poc/fingerprint", {})
    assert seen["address"] != request(local, "/hosts/poc/fingerprint", {})["address"]
    assert not seen["trusted"]
    proposed = {
        "address": seen["address"],
        "host_key_algorithm": seen["hostKeyAlgorithm"],
        "fingerprint_sha256": seen["fingerprintSha256"],
        "expected_fingerprint_sha256": seen["expectedFingerprintSha256"],
    }
    request(local, prefix + "/hosts/poc/trust", proposed | {"address": "stale.invalid:22"}, status=409)
    assert not request(local, prefix + "/hosts/poc/fingerprint", {})["trusted"]
    assert request(local, prefix + "/hosts/poc/trust", proposed)["trusted"]
    peer_trust.unlink()
    source = {"path": str(peer.root / "known_hosts")}
    preview = request(local, prefix + "/known-hosts/import", source | {"preview": True})
    assert preview["imported"] > 0 and not peer_trust.exists()
    result = request(local, prefix + "/known-hosts/import", source | {"preview": False})
    assert result["imported"] == preview["imported"]
    assert request(local, prefix + "/hosts/poc/fingerprint", {})["trusted"]
    assert local_trust.read_bytes() == local_baseline
    print("PASS peer HOME and explicit SSH config imports, trust probe/conflict/confirm and read-only preview", flush=True)


def review_and_audit(local, peer, prefix):
    local_mode = request(local, "/approval/mode")
    assert request(local, prefix + "/approval/mode", {"mode": "full"}, method="PUT")["mode"] == "full"
    assert request(peer, "/approval/mode")["mode"] == "full"
    assert request(local, "/approval/mode") == local_mode
    local_policies = request(local, "/approval/policies/editor")
    before = request(local, prefix + "/approval/policies/editor")
    rule = {"enabled": True, "policy": {"name": "m7-proof", "hosts": ["poc"],
                                       "command_pattern": "echo m7-policy", "requires_approval": True}}
    edit = {"revision": before["revision"], "rules": before["rules"] + [rule]}
    saved = request(local, prefix + "/approval/policies/editor", edit, method="PUT")
    assert any(item["policy"]["name"] == "m7-proof" for item in saved["rules"])
    assert request(local, "/approval/policies/editor") == local_policies
    request(local, prefix + "/approval/policies/editor", edit, method="PUT", status=409)
    request(local, prefix + "/approval/policies/preview", {
        "rules": saved["rules"], "host": "poc", "command": "echo m7-policy",
    })

    assert request(local, prefix + "/gate/pause", {"reason": "peer m7"})["mode"] == "paused"
    assert request(local, "/gate")["mode"] == "active"
    assert request(local, prefix + "/gate/resume", {})["mode"] == "active"

    for endpoint in (local, peer):
        entry = {
            "id": str(uuid.uuid4()), "ts": "2026-01-01T00:00:00Z", "host": "poc",
            "command": f"echo {endpoint.label}", "exit_code": 0, "duration_ms": 1, "risk_level": "low",
        }
        (endpoint.profile / "audit.jsonl").write_text(json.dumps(entry) + "\n")
    ready = {"action": "rotate", "expected_config_dir": peer.health["config_dir"], "confirm": True}
    request(local, prefix + "/audit/maintenance", ready | {"confirm": False}, status=400)
    assert (peer.profile / "audit.jsonl").stat().st_size and not (peer.profile / "audit.jsonl.1").exists()
    error = request(local, prefix + "/audit/maintenance",
                    ready | {"expected_config_dir": local.health["config_dir"]}, status=409)
    assert error["code"] == "remote_audit_target_changed"
    assert request(local, prefix + "/audit/maintenance", ready)["changed"]
    assert (peer.profile / "audit.jsonl.1").exists()
    assert request(local, prefix + "/audit/maintenance", ready | {"action": "clear"})["changed"]
    assert not (peer.profile / "audit.jsonl.1").exists()
    assert (local.profile / "audit.jsonl").stat().st_size and not (local.profile / "audit.jsonl.1").exists()
    print("PASS peer-only approval mode, policy revision conflict/preview, gate and confirmed audit maintenance", flush=True)


def restrictions(local, peer, prefix):
    FIXTURE["release"](peer.process)
    peer.start()
    proposal = {"intent": "create", "host": {"name": "stale-write", "host": "127.0.0.1"}}
    assert request(local, prefix + "/hosts", proposal, method="PUT",
                   status=409)["code"] == "remote_instance_changed"
    assert "stale-write" not in names(peer)
    _, prefix = bind(local)
    token = secrets.token_hex(16)
    tokens = peer.profile / "daemon_tokens.toml"
    tokens.touch(mode=0o600)
    tokens.write_text(f'[[tokens]]\nname = "m7-restricted"\ntoken = "{token}"\n[tokens.scope]\nallowed_hosts = ["poc"]\n')
    with (local.profile / "remotes.toml").open("a") as handle:
        handle.write(f'\n[[remotes]]\nalias = "receiver-scope"\nurl = "{peer.url}"\ntoken = "{token}"\n'
                     f'\n[[remotes]]\nalias = "registration-scope"\nurl = "{peer.url}"\ntoken = "{peer._token}"\n'
                     '[remotes.scope]\nallowed_hosts = ["poc"]\n')
    assert request(local, prefix + "/hosts", proposal, method="PUT",
                   status=409)["code"] == "remote_registry_changed"
    for alias in ("registration-scope", "receiver-scope"):
        binding, scoped_prefix = bind(local, alias)
        assert not binding["management"]
        assert not request(local, scoped_prefix + "/access")["management"]
        assert request(local, scoped_prefix + "/hosts", proposal, method="PUT",
                       status=403)["code"] == "remote_workflow_scoped"
    assert "stale-write" not in names(peer) | names(local)
    print("PASS restarted instance, changed registry and both scopes refuse management", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=FIXTURE["DEFAULT_APP"])
    parser.add_argument("--helpers", type=Path, help="Directory with agent2ssh and agent2ssh-daemon")
    parser.add_argument("--swift-live", action="store_true", help="Also run the native Workspace test against a fresh pair")
    args = parser.parse_args()
    helpers = (args.helpers or args.app / "Contents/Helpers").resolve()
    with FIXTURE["isolated_pair"](helpers) as (local, peer):
        binding, prefix = bind(local)
        assert binding["management"]
        assert "remote.workflow.management" in binding["health"]["capabilities"]
        assert request(local, prefix + "/access")["management"]
        hosts_and_routes(local, peer, prefix)
        import_and_trust(local, peer, prefix)
        review_and_audit(local, peer, prefix)
        restrictions(local, peer, prefix)
    if args.swift_live:
        with FIXTURE["isolated_pair"](helpers) as (local, _):
            subprocess.run([
                "swift", "test", "--package-path", str(Path(__file__).resolve().parents[1]),
                "--disable-automatic-resolution", "--jobs", "3", "--filter", "RemoteManagementTests",
            ], env=local.env | {"AGENT2SSH_M7_01_FIXTURE": "1"}, timeout=600, check=True)


if __name__ == "__main__":
    main()
