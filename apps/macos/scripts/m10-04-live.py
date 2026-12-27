#!/usr/bin/env python3
"""Run managed merge acceptance with the candidate CLI/daemon and isolated loopback SSH."""
import argparse
from contextlib import ExitStack
from pathlib import Path
import runpy
import subprocess

SCRIPTS = Path(__file__).resolve().parent
PAIR = runpy.run_path(str(SCRIPTS / "m7-02-live.py"))


def verify(app, legacy_app):
    helpers = app.resolve() / "Contents/Helpers"
    assert all((helpers / binary).is_file() for binary in ("agent2ssh", "agent2ssh-daemon"))
    test = ["swift", "test", "--package-path", str(SCRIPTS.parent), "--jobs", "3",
            "--disable-automatic-resolution", "--filter", "M1004ManagedMergeLiveTests"]
    with PAIR["isolated_pair"](helpers) as (local, peer), ExitStack() as stack:
        binding, _ = PAIR["bind"](local)
        assert binding["managed_batch_preview"] is True
        env = local.env | {"AGENT2SSH_M10_04_ROOT": str(local.root.parent),
                           "AGENT2SSH_M10_04_REMOTE_SOURCE": str(peer.files),
                           "AGENT2SSH_M10_04_REMOTE_TARGET": str(local.files)}
        subprocess.run(test, env=env, check=True, timeout=600)
        if legacy_app:
            legacy = PAIR["FIXTURE"]["Endpoint"](stack, legacy_app.resolve() / "Contents/Helpers",
                                                local.root.parent, "legacy")
            legacy.start()
            assert "sftp.managed_transfers" in legacy.health["capabilities"]
            assert "sftp.managed_batch_preview" not in legacy.health["capabilities"]
            subprocess.run(test, env=legacy.env | {"AGENT2SSH_M10_04_ROOT": str(local.root.parent),
                                                   "AGENT2SSH_M10_04_LEGACY": "1"},
                           check=True, timeout=600)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--legacy-app", type=Path)
    args = parser.parse_args()
    verify(args.app, args.legacy_app)
