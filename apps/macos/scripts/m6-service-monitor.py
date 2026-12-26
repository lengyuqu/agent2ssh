#!/usr/bin/env python3
"""Verify the native monitor against two isolated daemons and their loopback SSH fixtures."""

import argparse
import importlib.util
import json
from pathlib import Path
import subprocess
import time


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


def run_swift(local, peer, inputs):
    command = ["swift", "test", "--package-path", str(HERE.parent), "--disable-automatic-resolution",
               "--jobs", "3", "--filter", "ServiceMonitorTests|PM25PaletteTests"]
    with subprocess.Popen(command, env=local.env | {"AGENT2SSH_M6_03_FIXTURE": str(inputs)}) as process:
        deadline = time.monotonic() + 330
        restart = inputs.parent / "monitor-restart"
        ready = inputs.parent / "monitor-peer-ready"
        try:
            while process.poll() is None and time.monotonic() < deadline:
                if restart.is_file() and not ready.exists():
                    peer.process.wait(timeout=5)
                    instance = peer.health["instance_id"]
                    peer.start()
                    assert peer.health["instance_id"] != instance
                    ready.touch()
                time.sleep(0.05)
            if process.poll() is None:
                raise TimeoutError("Native monitor tests did not finish in 330 seconds")
            if process.returncode:
                raise subprocess.CalledProcessError(process.returncode, command)
            assert ready.exists()
        finally:
            if process.poll() is None:
                workflow.release(process)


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
        run_swift(local, peer, inputs)
        assert [file_state(service) for service in [local, peer]] == before
        assert peer.request("/metrics")["exec_total"] == 0
        assert local.request("/metrics")["exec_total"] == expected["local"]["exec_total"]
        print("PASS isolated monitor reads, audit buckets, diagnostic probes, outage and restart, redacted export, unchanged fixture files")


if __name__ == "__main__":
    main()
