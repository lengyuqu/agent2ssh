#!/usr/bin/env python3
"""Run the isolated macOS distribution checks against one candidate bundle."""

import argparse
from pathlib import Path
import subprocess
import sys


SCRIPT = Path(__file__).resolve().parent


def run(script, *arguments):
    subprocess.run([sys.executable, "-B", "-u", SCRIPT / script, *arguments], check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--tool", type=Path, default=SCRIPT.parent / ".build/out/Products/Debug/NativeUpdateFeed")
    parser.add_argument("--ui", action="store_true", help="also run the real AppKit updater under the shared UI lock")
    parser.add_argument("--lock-root", type=Path, help="existing handoff directory containing the shared UI lock")
    parser.add_argument("--out", type=Path, help="new directory for GUI fixture evidence")
    args = parser.parse_args()
    if not __debug__:
        parser.error("run without Python optimization so fixture assertions are active")
    app, tool = args.app.resolve(), args.tool.resolve()
    if not app.is_dir() or not tool.is_file():
        parser.error("provide a candidate app and a built NativeUpdateFeed")
    if args.ui:
        if args.lock_root is None or not args.lock_root.is_dir() or args.out is None:
            parser.error("--ui requires an existing --lock-root and a new --out directory")
        if args.out.exists() or not args.out.parent.is_dir() or args.out.resolve().is_relative_to(app):
            parser.error("--out must be a new directory outside the candidate bundle")

    run("test-official-release.py")
    run("official-release-smoke.py", "--app", app, "--tool", tool)
    run("management-smoke.py", "--app", app, "--automatic-credentials-only")
    if args.ui:
        run("native-update-fixture.py", "--app", app, "--tool", tool, "--out", args.out,
            "--lock-root", args.lock_root, "--ui", "--quit-guard")


if __name__ == "__main__":
    main()
