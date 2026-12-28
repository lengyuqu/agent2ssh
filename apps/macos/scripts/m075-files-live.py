#!/usr/bin/env python3
"""Verify a terminal conflict, a stale drop and an SFTP round trip with packaged helpers."""
import argparse
from pathlib import Path
import runpy
import subprocess

HERE = Path(__file__).resolve().parent
Fixture = runpy.run_path(str(HERE / "execution-fixture.py"))["Fixture"]


def run(app):
    with Fixture(app, sftp=True) as fx:
        name = "版本 075.txt"
        local = fx.root / "home"
        download = local / "download"
        download.mkdir(parents=True)
        beta = fx.root / "beta/remote" / name
        alpha = fx.root / "alpha/remote" / name
        (local / name).write_bytes(b"source-A")
        beta.write_bytes(b"remote-A")
        alpha.write_bytes(b"untouched")
        env = fx.env | {"AGENT2SSH_M075_ROOT": str(fx.root), "CFFIXED_USER_HOME": str(local)}
        result = subprocess.run(
            ["swift", "test", "--package-path", str(HERE.parent), "--disable-automatic-resolution",
             "--no-parallel", "--filter", "M075FileWorkflowLiveTests"],
            cwd=HERE.parent, env=env, timeout=360, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT, text=True,
        )
        if result.returncode or "recheckAndRoundTripOnTheOriginalPane() passed" not in result.stdout:
            print(result.stdout)
            raise RuntimeError("The file workflow test failed or did not run")
        assert beta.read_bytes() == (download / name).read_bytes() == b"source-A"
        assert alpha.read_bytes() == b"untouched"
        print("PASS stale overwrite refused, explicit confirmation, expired drag and SFTP round trip")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    run(parser.parse_args().app)
