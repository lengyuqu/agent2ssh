#!/usr/bin/env python3
"""Run the native local file panel against two isolated OpenSSH servers, without a window.

Build the Swift tests before running this script. Pass --app /path/to/Candidate.app.
"""
import argparse
import importlib.util
from pathlib import Path
import subprocess
import time

from smoke import DEFAULT_APP, PROJECT


def run(app):
    spec = importlib.util.spec_from_file_location("sftp_smoke", PROJECT / "scripts" / "sftp-smoke.py")
    sftp = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(sftp)
    limits = "default_source_per_minute = 500\ndefault_host_per_minute = 500\n"
    with sftp.fixture(app, rate_limits=limits) as (root, env, _, daemon, _, request, relays):
        env["AGENT2SSH_L2_PEER_ROOT"] = str(root)
        env["AGENT2SSH_NATIVE_CLI"] = str(app / "Contents" / "Helpers" / "agent2ssh")
        print("fixture", app, daemon.pid, request("/health")["instance_id"], flush=True)
        (root / "profile" / "approval_policies.toml").write_text("""
[[policies]]
name = "L2 synthetic close during approval"
hosts = ["a"]
command_pattern = "sftp upload *approval-disconnect.bin"
requires_approval = true
ttl_secs = 30
""")
        command = ["/usr/bin/swift", "test", "--skip-build", "--package-path", str(PROJECT),
                   "--disable-automatic-resolution", "--no-parallel", "--filter", "L2PeerTransferLiveTests"]
        process = subprocess.Popen(command, env=env)
        # Two panes on A, one on B. Borrowing A adds no connections. A file-only
        # link on B and an explicit reopen of the first A pane each add one.
        checkpoints = [("attached", [2, 1]), ("borrowed", [2, 1]), ("owned", [2, 2]), ("pending", [3, 2]),
                       ("closed", [3, 2]), ("disconnect", [3, 2])]
        pending = None
        try:
            deadline = time.monotonic() + 240
            while process.poll() is None:
                if time.monotonic() > deadline:
                    raise RuntimeError("Timed out waiting for native transfers")
                if checkpoints:
                    name, expected = checkpoints[0]
                    if (root / name).exists():
                        counts = [relay.count for relay in relays]
                        print("relay counts", name, counts, flush=True)
                        if counts != expected:
                            raise AssertionError((counts, expected))
                        if name == "attached":
                            relays[0].slow.set()
                        elif name == "borrowed":
                            relays[0].slow.clear()
                        elif name == "pending":
                            def find_request():
                                return next((card for card in request("/approvals")
                                             if card["status"] == "pending" and
                                             card["command"].endswith("/approval-disconnect.bin")), None)
                            pending = sftp.wait(find_request, "synthetic upload approval")
                        elif name == "closed":
                            # Only the synthetic fixture, after the source is gone.
                            time.sleep(0.25)
                            request(f"/approvals/{pending['id']}/approve", {})
                        checkpoints.pop(0)
                        (root / (name + ".ok")).touch()
                time.sleep(0.02)
            if process.returncode or checkpoints:
                raise AssertionError((process.returncode, checkpoints))
        finally:
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=10)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=DEFAULT_APP)
    run(parser.parse_args().app.resolve())
