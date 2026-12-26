#!/usr/bin/env python3
"""Validate confirmed probes and alias deletion on an isolated pair of actual daemons."""
import argparse
import copy
from pathlib import Path
import runpy
import uuid

OPS = runpy.run_path(str(Path(__file__).with_name("m6-remote-operations.py")))
request = OPS["request"]


def accepted(service):
    return (service.root / "ssh.log").read_text().count("Accepted publickey")


def probe(local, peer):
    binding, prefix = OPS["bind"](local)
    route = next(item for item in binding["routes"] if item["host"] == "poc")
    expected = {key: route[key] for key in ("profiles", "proxies")}
    assert route["profiles"][0]["port"] == peer.ssh_port != local.ssh_port
    assert "health.collect.bound_routes" in binding["health"]["capabilities"]
    payload = {"hosts": ["poc"], "expected_instance": peer.health["instance_id"],
               "expected_routes": [expected], "timeout_secs": 5}
    stale = copy.deepcopy(payload)
    stale["expected_routes"][0]["profiles"][0]["port"] = local.ssh_port
    start = accepted(local), accepted(peer)
    for service, path in [(peer, "/health-snapshot"), (local, prefix + "/health-snapshot")]:
        assert request(service, path).get("error")
        request(service, path, stale, status=409)
        request(service, path, payload | {"hosts": "poc"}, status=400)
        request(service, path, payload | {"hosts": [], "expected_routes": []}, status=400)
        request(service, path, payload | {"timeout_secs": 0}, status=400)
        request(service, path, payload | {"expected_instance": str(uuid.uuid4())}, status=409)
    assert (accepted(local), accepted(peer)) == start
    path = prefix + "/health-snapshot"
    snapshot = request(local, path, payload)
    assert [item["host"] for item in snapshot["hosts"]] == ["poc"]
    assert snapshot["hosts"][0]["reachable"]
    assert accepted(local) == start[0] and accepted(peer) == start[1] + 1
    assert snapshot == request(local, path) == request(peer, "/health-snapshot")
    assert request(local, "/health-snapshot").get("error")
    assert accepted(peer) == start[1] + 1
    print("PASS selected peer collected once, readback and ten invalid probes caused zero SSH")


def remove(local, peer):
    _, prefix = OPS["bind"](local)
    for service in [local, peer]:
        assert "hosts.remove_by_name" in service.health["capabilities"]
        for name in ["import", "import-netcatty", ".", ".."]:
            request(service, "/hosts", {"name": name, "host": "127.0.0.1", "port": service.ssh_port})

    def read(service):
        return {host["name"]: host for host in request(service, "/hosts")}

    local_before = read(local)
    for target, path in [(peer, prefix), (local, "")]:
        for name in ["import", "import-netcatty", ".", ".."]:
            before = read(target)
            profile = before[name]
            expected = {"expected": profile, "expected_instance": target.health["instance_id"]}
            route = path + "/host-removals"
            request(local, route, expected | {"expected_instance": str(uuid.uuid4())}, status=409)
            request(local, route, expected | {"expected": profile | {"port": 1}}, status=409)
            assert before == read(target)
            assert request(local, route, expected)["ok"]
            del before[name]
            assert read(target) == before
        if path:
            assert read(local) == local_before
    print("PASS four reserved aliases per service, stale instance and profile refused, other aliases unchanged")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--app", type=Path)
    source.add_argument("--helpers", type=Path)
    parser.add_argument("--probes-only", action="store_true")
    args = parser.parse_args()
    helpers = (args.helpers or args.app / "Contents/Helpers").resolve()
    with OPS["FIXTURE"]["isolated_pair"](helpers) as pair:
        probe(*pair)
        if not args.probes_only:
            remove(*pair)
