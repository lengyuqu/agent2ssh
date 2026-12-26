#!/usr/bin/env python3
"""Exercise stopped-profile maintenance. Never read or change the installed service."""
import argparse
from contextlib import ExitStack
import json
from pathlib import Path
import runpy
import subprocess
import tempfile

fixture = runpy.run_path(str(Path(__file__).with_name("m5-remote-workflow.py")))


def run(helpers):
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="m8-rotation-") as directory, ExitStack() as stack:
        service = fixture["Endpoint"](stack, helpers, Path(directory), "isolated")
        path = service.profile / "daemon.token"
        before = path.read_bytes()

        def rotate(*opts, refusal=False):
            result = subprocess.run([helpers / "agent2ssh", "daemon", "rotate-token", "--json", *opts],
                                    capture_output=True, env=service.env, timeout=15)
            assert (result.returncode != 0) == refusal
            assert before not in result.stdout and path.read_bytes() not in result.stdout
            if not refusal:
                return json.loads(result.stdout)

        preview = rotate("--dry-run")
        assert not preview["rotated"] and preview["exists"] and path.read_bytes() == before
        assert rotate("--expected-revision", preview["revision"])["rotated"]
        after = path.read_bytes()
        assert before != after and not path.stat().st_mode & 0o077
        rotate("--expected-revision", preview["revision"], refusal=True)
        assert path.read_bytes() == after
        service._token = after.decode().strip()
        service.start()
        rotate("--dry-run", refusal=True)
        rotate(refusal=True)
        assert path.read_bytes() == after and service.process.poll() is None
        assert service.request("/hosts")
        print("PASS offline preview, one confirmed rotation, stale revision and live service refused, restarted with the new token")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    src = parser.add_mutually_exclusive_group(required=True)
    src.add_argument("--app", type=Path)
    src.add_argument("--helpers", type=Path)
    args = parser.parse_args()
    run((args.helpers or args.app / "Contents/Helpers").resolve())
