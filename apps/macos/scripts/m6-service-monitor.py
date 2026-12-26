#!/usr/bin/env python3
"""Verify the native monitor against two isolated daemons and their loopback SSH fixtures."""

import argparse
import importlib.util
import json
from pathlib import Path
import subprocess


HERE = Path(__file__).resolve().parent
fixture_spec = importlib.util.spec_from_file_location("m5_workflow", HERE / "m5-remote-workflow.py")
workflow = importlib.util.module_from_spec(fixture_spec)
fixture_spec.loader.exec_module(workflow)


def seed(service, count):
    for _ in range(count):
        result = service.request("/exec", {"host": "poc", "command": "echo synthetic-monitor >> events"})
        assert result["exit_code"] == 0, result
    if service.label == "peer":
        result = service.request("/exec", {"host": "poc", "command": "false"})
        assert result["exit_code"] == 1, result
    snapshot = service.request("/health-snapshot", {"hosts": ["poc"]})
    assert [host["host"] for host in snapshot["hosts"]] == ["poc"]
    trend = service.request("/metrics/trend?period=24h")
    metrics = service.request("/metrics")
    assert metrics["exec_total"] == count + (service.label == "peer")
    assert trend["total_executions"] == metrics["exec_total"]
    assert trend["failure_count"] == (service.label == "peer")
    return {"exec_total": metrics["exec_total"], "ssh_reused": metrics["ssh_auto_reuse"]["reused_channels"],
            "total": trend["total_executions"], "failures": trend["failure_count"],
            "first_bucket": trend["hourly_breakdown"][0]["hour"], "snapshot": True}


def file_state(service):
    paths = [service.profile / name for name in ["hosts.json", "remotes.toml", "audit.jsonl", "health_snapshot.json",
                                                 "approvals.jsonl"]]
    paths.append(service.expected)
    return [(path.read_bytes(), path.stat().st_mtime_ns) if path.exists() else None for path in paths]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--app", type=Path, help="agent2ssh and agent2ssh-daemon are in Contents/Helpers")
    source.add_argument("--helpers", type=Path, help="directory with agent2ssh and agent2ssh-daemon")
    parser.add_argument("--legacy-snapshot-proxy", action="store_true", help="expect the bound snapshot to be unsupported")
    args = parser.parse_args()
    helpers = args.helpers if args.helpers else args.app / "Contents/Helpers"
    with workflow.isolated_pair(helpers.resolve()) as (local, peer):
        assert "remote.workflow.metrics" in local.health["capabilities"]
        registry = local.profile / "remotes.toml"
        with registry.open("a") as stream:
            stream.write(f'\n[[remotes]]\nalias = "qa-limited"\nurl = "{peer.url}"\ntoken = "{peer._token}"\n'
                         '[remotes.scope]\nallowed_hosts = ["poc"]\n')
        expected = {"local": seed(local, 4), "peer": seed(peer, 1)}
        expected["peer"]["snapshot"] = not args.legacy_snapshot_proxy
        before = [file_state(service) for service in [local, peer]]
        inputs = local.root.parent / "monitor-input.json"
        inputs.write_text(json.dumps(expected))
        subprocess.run(["swift", "test", "--package-path", str(HERE.parent), "--disable-automatic-resolution",
                        "--jobs", "3", "--filter", "ServiceMonitorTests"],
                       env=local.env | {"AGENT2SSH_M6_03_FIXTURE": str(inputs)}, check=True, timeout=330)
        assert [file_state(service) for service in [local, peer]] == before
        assert peer.process.poll() is not None
        assert local.request("/metrics")["exec_total"] == expected["local"]["exec_total"]
        print("PASS isolated monitor reads, audit buckets, offline preservation, export redaction, unchanged fixture files")


if __name__ == "__main__":
    main()
