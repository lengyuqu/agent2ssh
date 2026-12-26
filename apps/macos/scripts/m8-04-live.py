#!/usr/bin/env python3
"""Drive native macOS keyboard and window interactions in a disposable app profile."""

import argparse
from contextlib import contextmanager
import json
from pathlib import Path
import plistlib
import shlex
import runpy
import shutil
import subprocess
import time
import uuid


HERE = Path(__file__).resolve().parent
FIXTURE = runpy.run_path(str(HERE / "execution-fixture.py"))
AX = runpy.run_path(str(HERE / "m03-palette-fixture.py"))
SMOKE = runpy.run_path(str(HERE / "smoke.py"))


@contextmanager
def foreground(parent, wait):
    lock = parent.resolve() / "ui.lock"
    if not AX["acquire_lock"](lock, wait):
        raise RuntimeError(f"Foreground reserved by another run: {lock}")
    try:
        if AX["screen_locked"]():
            raise RuntimeError("The macOS screen is locked")
        yield
    finally:
        AX["release_lock"](lock)


def isolate_ssh_shells(fixture, home):
    # sshd initializes the interactive shell's home from the local account.
    # Start its fixture command in the disposable home before it reads input.
    for shell in fixture.root.glob("*/shell"):
        shebang, commands = shell.read_text().split("\n", 1)
        shell.write_text(f'{shebang}\nexport HOME={shlex.quote(str(home))}\ncd "$HOME" || exit 1\n{commands}')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--lock-root", type=Path, required=True)
    parser.add_argument("--evidence", type=Path, required=True)
    parser.add_argument("--wait-lock", type=float, default=0)
    parser.add_argument("--language", choices=["en", "zh-Hans"], default="en")
    args = parser.parse_args()
    app = args.app.resolve()
    evidence = args.evidence.resolve()
    evidence.mkdir(parents=True, exist_ok=False)
    subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
    driver = evidence / "ax-driver"
    subprocess.run(["xcrun", "swiftc", HERE / "m8-04-ui.swift", "-o", driver], check=True, timeout=60)

    fixture = FIXTURE["Fixture"](app, evidence=evidence / "fixture", sftp=True)
    try:
        fixture.__enter__()
        home = fixture.root / "home"
        isolate_ssh_shells(fixture, home)
        (home / "m804-preview.txt").write_text("m804 original\nline for search\n")
        with foreground(args.lock_root, args.wait_lock):
            copy = fixture.root / "M8-04 Fixture.app"
            shutil.copytree(app, copy, symlinks=True)
            info = copy / "Contents/Info.plist"
            plist = plistlib.loads(info.read_bytes())
            plist["CFBundleIdentifier"] = f"org.agent2ssh.native.m804-{uuid.uuid4().hex}"
            info.write_bytes(plistlib.dumps(plist))
            subprocess.run(["codesign", "--force", "--sign", "-", copy], check=True)
            (fixture.profile / "native-lifecycle.json").write_text('{"keepRunning":true,"showStatusItem":false}')
            env = fixture.env | {
                "CFFIXED_USER_HOME": str(home),
                "AGENT2SSH_NATIVE_CLI": str(copy / "Contents/Helpers/agent2ssh"),
            }
            meta = {"candidate": str(app), "bundle_id": plist["CFBundleIdentifier"],
                    "profile": str(fixture.profile), "daemon_pid": fixture.daemon.pid,
                    "locale": args.language}
            (evidence / "run.json").write_text(json.dumps(meta, indent=2))
            with (evidence / "app.log").open("wb") as log:
                process = subprocess.Popen(
                    [copy / "Contents/MacOS/Agent2SSHNative", "-AppleLanguages", f"({args.language})"],
                    env=env, cwd=fixture.root, stdout=log, stderr=subprocess.STDOUT,
                )
                try:
                    time.sleep(1.5)
                    subprocess.run([driver, str(process.pid), str(home), args.language],
                                   check=True, timeout=140)
                    process.wait(timeout=10)
                    if process.returncode != 0:
                        raise RuntimeError(f"App quit with status {process.returncode}")
                    if (home / "m804-preview.txt").read_text() != "m804 original\nline for search\n":
                        raise AssertionError("The file changed during preview/discard")
                finally:
                    SMOKE["release"](process)
    finally:
        for name in ("daemon.log", "sshd.log"):
            source = fixture.root / name
            if source.exists():
                shutil.copyfile(source, evidence / name)
        fixture.__exit__()


if __name__ == "__main__":
    main()
