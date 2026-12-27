#!/usr/bin/env python3
"""Verify a local native upgrade or rollback using its package and snapshot evidence."""

import argparse
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys


def load_script(stem):
    spec = importlib.util.spec_from_file_location(stem, Path(__file__).with_name(f"{stem}.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


UPGRADE = load_script("native-local-upgrade")
PACKAGE = load_script("package-local")


def accepted_manifest(path, revision, candidate):
    with path.open("rb") as stream:
        manifest = json.load(stream)
    expected = {
        "version": candidate["version"],
        "build": candidate["build"],
        "minimum_macos": candidate["minimum_macos"],
        "architecture": "arm64",
        "revision": revision,
        "binary_sha256": {name: identity["sha256"] for name, identity in candidate["executables"].items()},
    }
    UPGRADE.require(set(expected["binary_sha256"]) == set(UPGRADE.BINARIES),
                    "snapshot candidate lacks the complete executable inventory")
    UPGRADE.require(manifest == expected, "package build-info differs from accepted source or snapshot candidate")
    return manifest


def verify(args, report):
    UPGRADE.require(sys.platform == "darwin" and sys.version_info >= (3, 11), "requires macOS and Python 3.11+")
    for name in ("installed", "config_dir", "backup_dir", "build_info"):
        setattr(args, name, UPGRADE.safe_path(getattr(args, name)))
    UPGRADE.run_upgrade(args, report)
    if report["blockers"]:
        return

    UPGRADE.require(report["installed_revision"] == args.expected,
                    f"installed revision is {report['installed_revision']}, expected {args.expected}")
    endpoint = UPGRADE.address(args.daemon_addr)
    receipt = UPGRADE.read_receipt(args.backup_dir, args.installed, args.config_dir, endpoint)
    previous, candidate = receipt["installed"], receipt["candidate"]
    manifest = accepted_manifest(args.build_info, args.source_revision, candidate)
    current = report["installed_app"]
    known = [previous, *receipt["history"]]
    UPGRADE.require(any(current["sha256"] == mapping["sha256"]
                        and current["executables"] == mapping["executables"] for mapping in known),
                    "installed executable identities were not recorded by this snapshot")
    if args.expected == "candidate":
        UPGRADE.require(PACKAGE.verify_app(args.installed, args.source_revision) == manifest,
                        "installed application differs from accepted package metadata or executable hashes")
    report["candidate_build"] = manifest
    report["installed_source_verified"] = args.expected == "candidate"

    previous_app = UPGRADE.bundle(args.backup_dir / UPGRADE.SNAPSHOT_APP)
    UPGRADE.require(previous_app["sha256"] == previous["sha256"], "previous app backup differs from the snapshot")
    profile_backup = UPGRADE.no_symlink(args.backup_dir / UPGRADE.SNAPSHOT_CONFIG)
    UPGRADE.require(profile_backup.is_dir(), "profile backup directory is missing")
    copied_profile = UPGRADE.tree_digest(profile_backup)
    UPGRADE.require(copied_profile["sha256"] == receipt["profile"]["sha256"],
                    "profile backup differs from the snapshot")
    report["backup"] = {"previous_app_sha256": previous_app["sha256"],
                        "profile_sha256": copied_profile["sha256"]}

    daemon = report["daemon"]
    UPGRADE.require(daemon["state"] == args.daemon_state,
                    f"daemon state is {daemon['state']}, expected {args.daemon_state}")
    if args.daemon_state == "matched":
        UPGRADE.require(not daemon["activity_errors"], "daemon activity could not be fully observed")
        # Pre-0.7 bundles used the same version for the app and its helpers.
        with (args.installed / "Contents/Info.plist").open("rb") as stream:
            helper_version = plistlib.load(stream).get("Agent2SSHHelperVersion", current["version"])
        UPGRADE.require(daemon["health"].get("version") == helper_version,
                        "daemon health version differs from the installed helper version")
    gui = [row["pid"] for row in daemon["mapped_processes"]
           if row["binary"] == UPGRADE.EXECUTABLE and row["matches_installed"] and row["uid"] == os.getuid()
           and row["path"] == str(args.installed / UPGRADE.EXECUTABLE)]
    if args.require_gui:
        UPGRADE.require(len(gui) == 1, "expected one GUI process mapping the installed executable")
    report["gui_pids"] = gui


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.set_defaults(operation="verify", app=None)
    parser.add_argument("--installed", required=True, type=Path)
    parser.add_argument("--config-dir", required=True, type=Path)
    parser.add_argument("--backup-dir", required=True, type=Path)
    parser.add_argument("--daemon-addr", required=True)
    parser.add_argument("--build-info", required=True, type=Path)
    parser.add_argument("--source-revision", required=True)
    parser.add_argument("--expected", required=True, choices=("previous", "candidate"))
    parser.add_argument("--daemon-state", required=True, choices=("offline", "matched"))
    parser.add_argument("--require-gui", action="store_true")
    args = parser.parse_args(argv)
    if not re.fullmatch(r"[0-9a-f]{40}", args.source_revision):
        parser.error("--source-revision requires the full lowercase Git SHA")
    report = {"schema": 1, "operation": "verify", "blockers": [], "warnings": []}
    try:
        verify(args, report)
    except (UPGRADE.Refused, OSError, ValueError, KeyError, TypeError,
            subprocess.SubprocessError, plistlib.InvalidFileException) as error:
        detail = error.stderr if isinstance(error, subprocess.CalledProcessError) else None
        report["blockers"].append((detail or str(error)).strip())
    report["ok"] = not report["blockers"]
    print(json.dumps(report, indent=2, sort_keys=True))
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
