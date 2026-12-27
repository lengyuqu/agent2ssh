#!/usr/bin/env python3
"""Drive the independent file pane against packaged helpers and two loopback SSH services."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import runpy
import subprocess
from threading import Event

HERE = Path(__file__).resolve().parent
FIXTURE = runpy.run_path(str(HERE / "m5-remote-workflow.py"))
SAMPLES = {"approval-reject.txt": "reject", "approval-allow.txt": "approve"}


def resolve_approvals(peer, done):
    processed = {}
    while not done.is_set() and len(processed) < len(SAMPLES):
        for approval in peer.request("/approvals"):
            if approval["status"] != "pending":
                continue
            target = peer.files / Path(approval["command"].split()[-1]).name
            decision = SAMPLES.get(target.name)
            if decision and target.name not in processed:
                assert target.read_text() == "fixture " + target.name + "\n"
                peer.request(f"/approvals/{approval['id']}/{decision}", {})
                processed[target.name] = decision
        done.wait(0.05)
    return processed


def run(app, evidence):
    helpers = app.resolve() / "Contents/Helpers"
    with FIXTURE["isolated_pair"](helpers) as (local, peer):
        for sample in SAMPLES:
            (peer.files / sample).write_text(f"fixture {sample}\n")
        with (peer.profile / "approval_policies.toml").open("a") as policies:
            policies.write("""
[[policies]]
name = "M10 independent files deletion"
hosts = ["poc"]
command_pattern = "sftp rm *approval-*.txt"
requires_approval = true
ttl_secs = 30
""")
        fixture = local.root.parent
        command = ["swift", "test", "--package-path", str(HERE.parent),
                   "--disable-automatic-resolution", "--jobs", "3", "--filter", "IndependentFileLiveTests"]
        done = Event()
        with ThreadPoolExecutor(max_workers=1) as worker:
            decisions = worker.submit(resolve_approvals, peer, done)
            try:
                result = subprocess.run(command, env=local.env | {"AGENT2SSH_M10_02_FIXTURE": str(fixture)},
                                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=420)
            finally:
                done.set()
            approved_and_rejected = decisions.result()

        if evidence:
            evidence.mkdir(parents=True, exist_ok=True)
            (evidence / "swift-live.log").write_text(result.stdout)
        if result.returncode or "Test run with 1 test" not in result.stdout or "✘" in result.stdout:
            print(result.stdout)
            if result.returncode:
                result.check_returncode()
            raise RuntimeError("The independent file live test did not report a pass")
        assert approved_and_rejected == SAMPLES, approved_and_rejected
        assert not local.request("/approvals")
        summary = {
            "app": str(app),
            "local_instance": local.health["instance_id"],
            "registered_instance": peer.health["instance_id"],
            "approvals": approved_and_rejected,
            "tests": 1,
        }
        print(json.dumps(summary, indent=2))
        if evidence:
            (evidence / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--evidence", type=Path)
    args = parser.parse_args()
    run(args.app, args.evidence)


if __name__ == "__main__":
    main()
