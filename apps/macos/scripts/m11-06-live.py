#!/usr/bin/env python3
"""Recheck native build identity and both local packaging paths without opening the app."""

import argparse
import json
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile

import smoke


SCRIPT = Path(__file__).resolve().with_name("package-local.py")
ZIP_NAME = "Agent2SSH-Native-arm64.zip"


def read_plist(app):
    with (app / "Contents/Info.plist").open("rb") as stream:
        return plistlib.load(stream)


def run(*command):
    return subprocess.run(command, check=True, capture_output=True, text=True, timeout=180).stdout.strip()


def check_refusal(archive, output, revision, flag, value, message):
    result = subprocess.run(
        [sys.executable, "-B", SCRIPT, "--zip", archive, "--output", output,
         "--revision", revision, flag, value],
        capture_output=True, text=True, timeout=60,
    )
    if result.returncode != 1 or message not in result.stderr or output.exists():
        raise RuntimeError(f"Expected {message!r}, got {result.returncode}: {result.stderr}")


def verify(args, scratch):
    app = args.app.resolve(strict=True)
    info = read_plist(app)
    revision = args.revision or info.get("Agent2SSHSourceRevision")
    if not revision:
        raise RuntimeError("The candidate lacks its source revision.")

    original_output = args.output or scratch / "from-app"
    run(sys.executable, "-B", SCRIPT, "--app", app, "--revision", revision, "--output", original_output)
    archive = original_output / ZIP_NAME
    checksums = (original_output / "SHA256SUMS").read_text(encoding="utf-8")
    digest = checksums.splitlines()[0].split()[0]
    from_zip = scratch / "from-zip"
    run(sys.executable, "-B", SCRIPT, "--zip", archive, "--sha256", digest,
        "--revision", revision, "--output", from_zip)
    run("/usr/bin/cmp", archive, from_zip / ZIP_NAME)
    for packaged in (original_output, from_zip):
        subprocess.run(["/usr/bin/shasum", "-a", "256", "-c", "SHA256SUMS"], cwd=packaged,
                       check=True, timeout=60)
    expected = json.loads((original_output / "build-info.json").read_text(encoding="utf-8"))
    actual = json.loads((from_zip / "build-info.json").read_text(encoding="utf-8"))
    if actual != expected or (actual["revision"], actual["build"], actual["version"]) != (
        revision, int(info["CFBundleVersion"]), info["CFBundleShortVersionString"],
    ):
        raise RuntimeError("App, ZIP, and DMG build identities differ.")
    print(f"PASS app, ZIP, DMG mount/copy: {actual['version']} build {actual['build']} {revision}")

    wrong_revision = ("0" if revision[0] != "0" else "1") + revision[1:]
    wrong_digest = ("0" if digest[0] != "0" else "1") + digest[1:]
    check_refusal(archive, scratch / "wrong-revision", wrong_revision,
                  "--sha256", digest, "Expected source revision")
    check_refusal(archive, scratch / "wrong-digest", revision,
                  "--sha256", wrong_digest, "ZIP SHA-256 differs")
    print("PASS mismatched source revision and ZIP checksum rejected")

    with smoke.reserve_port() as port:
        addr = f"127.0.0.1:{port.getsockname()[1]}"
    env = smoke.fixture_environment(scratch, scratch / "profile", addr)
    version = info.get("Agent2SSHHelperVersion", info["CFBundleShortVersionString"])
    for helper in ("agent2ssh", "agent2ssh-daemon"):
        line = subprocess.run([app / "Contents/Helpers" / helper, "--version"],
                              env=env, check=True, capture_output=True, text=True, timeout=10)
        if line.stdout.strip() != f"{helper} {version}":
            raise RuntimeError(f"Unexpected {helper} version: {line.stdout}")
    print(f"PASS CLI and daemon retain version {version}")

    if args.baseline is not None:
        baseline = read_plist(args.baseline)
        legacy_version = baseline["CFBundleShortVersionString"]
        legacy_build = int(baseline["CFBundleVersion"])
        legacy_revision = baseline.get("Agent2SSHSourceRevision", "unavailable")
        if actual["build"] <= legacy_build:
            raise RuntimeError(f"Candidate build {actual['build']} did not advance past {legacy_build}.")
        print(f"PASS baseline {legacy_version} build {legacy_build} ({legacy_revision}) can be distinguished")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--revision", help="expected Git SHA, defaulting to the bundle's own revision")
    parser.add_argument("--baseline", type=Path, help="compare the candidate against an older app")
    parser.add_argument("--output", type=Path, help="retain the primary artifacts in a new directory")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="a2s-build-check-", dir="/private/tmp") as name:
        verify(args, Path(name))


if __name__ == "__main__":
    main()
