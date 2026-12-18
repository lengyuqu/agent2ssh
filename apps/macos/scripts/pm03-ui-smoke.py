#!/usr/bin/env python3
"""Launch the real built macOS app against the PM03 fixture and verify the
system-menu entry, focus-mode reachability and singleton execution window.
The execution window screenshot comes from the actual launched app process.
"""
import argparse
import importlib.util
import subprocess
import sys
import time
from pathlib import Path

PROJECT = Path(__file__).resolve().parents[1]
DEFAULT_APP = PROJECT / ".build" / "Agent2SSH Native.app"
FIXTURE = Path(__file__).with_name("execution-fixture.py")


def load_fixture_module():
    spec = importlib.util.spec_from_file_location("execution_fixture", FIXTURE)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=DEFAULT_APP)
    parser.add_argument("--evidence", type=Path, default=None)
    args = parser.parse_args()
    fx = load_fixture_module()
    app = args.app.resolve()
    if args.evidence:
        args.evidence.mkdir(parents=True, exist_ok=True)
    with fx.Fixture(app) as fixture:
        env = dict(fixture.env)
        env["AGENT2SSH_NATIVE_CLI"] = str(app / "Contents/Helpers/agent2ssh")
        env.pop("AGENT2SSH_PM03_ROOT", None)
        process = subprocess.Popen([str(app / "Contents/MacOS/Agent2SSHNative")], env=env)
        try:
            time.sleep(2.5)
            proc = f'first process whose unix id is {process.pid}'

            def osa(script):
                result = subprocess.run(["osascript", "-e", script],
                                        capture_output=True, text=True)
                assert result.returncode == 0, f"{script}: {result.stderr}"
                return result.stdout.strip()

            osa(f'tell application "System Events" to set frontmost of ({proc}) to true')
            time.sleep(0.5)
            osa(f'tell application "System Events" to tell ({proc}) to click menu bar item "工具" of menu bar 1')
            osa(f'tell application "System Events" to tell ({proc}) to click menu item "执行命令…" of menu 1 of menu bar item "工具" of menu bar 1')
            time.sleep(1.0)
            windows = osa(f'tell application "System Events" to tell ({proc}) to get name of every window')
            assert "执行命令 — Agent2SSH" in windows, windows
            assert windows.count("执行命令 — Agent2SSH") == 1, windows
            title = "执行命令 — Agent2SSH"
            if args.evidence:
                position = osa(f'tell application "System Events" to tell ({proc}) to get position of window "{title}"')
                size = osa(f'tell application "System Events" to tell ({proc}) to get size of window "{title}"')
                x, y = [int(v.strip()) for v in position.split(",")]
                w, h = [int(v.strip()) for v in size.split(",")]
                path = args.evidence / "pm03-app-window.png"
                subprocess.run(["/usr/sbin/screencapture", "-x", "-R", f"{x},{y},{w},{h}", str(path)], check=True)
                assert path.stat().st_size > 10_000, "app screenshot is empty"
                print(f"PASS app window screenshot: {path}")

            # Compact (⌥⌘2) and focus (⌥⌘3) modes use the same system Tools menu
            # and must focus the single execution window.
            for key, mode in (("2", "compact"), ("3", "focus")):
                osa(f'tell application "System Events" to keystroke "{key}" using {{option down, command down}}')
                time.sleep(0.8)
                osa(f'tell application "System Events" to tell ({proc}) to click menu bar item "工具" of menu bar 1')
                osa(f'tell application "System Events" to tell ({proc}) to click menu item "执行命令…" of menu 1 of menu bar item "工具" of menu bar 1')
                time.sleep(0.8)
                windows = osa(f'tell application "System Events" to tell ({proc}) to get name of every window')
                assert windows.count("执行命令 — Agent2SSH") == 1, f"{mode}: {windows}"
                print(f"PASS Tools → 执行命令 in {mode} mode; singleton window preserved")
        finally:
            process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()


if __name__ == "__main__":
    main()
