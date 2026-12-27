#!/usr/bin/env python3
"""Check one macOS candidate using isolated OpenSSH, daemon and release fixtures."""

import argparse
from contextlib import suppress
import hashlib
import json
import os
from pathlib import Path
import plistlib
import signal
import subprocess
import sys
import time


SCRIPT = Path(__file__).resolve().parent
HELPERS = ("agent2ssh", "agent2ssh-daemon", "agent2ssh-mcp", "NativeInstaller")


def python_script(name, *arguments):
    return [sys.executable, "-B", "-u", SCRIPT / name, *arguments]


def system_check(app):
    contents = app / "Contents"
    with (contents / "Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    macos = subprocess.check_output(["/usr/bin/sw_vers", "-productVersion"], text=True).strip()
    minimum = info["LSMinimumSystemVersion"]
    running_version = tuple(map(int, macos.split(".")))
    minimum_version = tuple(map(int, minimum.split(".")))
    if running_version < minimum_version:
        raise ValueError(f"Candidate requires macOS {minimum}; fixture is on {macos}")
    if minimum != "14.0" or info["CFBundlePackageType"] != "APPL":
        raise ValueError(f"Unexpected native app metadata: minimum {minimum}, type {info['CFBundlePackageType']}")
    print(f"macOS {macos}; bundle {info['CFBundleIdentifier']}, build {info['CFBundleVersion']}, minimum {minimum}")

    executables = [contents / "MacOS" / info["CFBundleExecutable"]]
    executables.extend(contents / "Helpers" / name for name in HELPERS)
    for path in executables:
        if not path.is_file() or not os.access(path, os.X_OK):
            raise ValueError(f"Missing executable {path}")
        arch = subprocess.check_output(["/usr/bin/lipo", "-archs", path], text=True).strip()
        if arch != "arm64":
            raise ValueError(f"Expected native arm64 executable {path}, got {arch}")
        digest = hashlib.sha256()
        with path.open("rb") as stream:
            for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(chunk)
        print(f"{path.relative_to(app)} executable, {arch}, SHA-256 {digest.hexdigest()}")

    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", "--verbose=2", app], check=True)
    subprocess.run(["/usr/bin/codesign", "--display", "--verbose=2", app], check=True)
    # A read-only status check does not submit this ad hoc candidate for assessment.
    assessment = subprocess.run(["/usr/sbin/spctl", "--status"], check=False)
    print(f"Gatekeeper status command exit {assessment.returncode}; production assessment unverified.")
    subprocess.run(python_script("smoke.py", "--app", app, "--first-launch"), check=True, timeout=90)


def run_stage(command, log, deadline):
    with subprocess.Popen(command, stdout=log, stderr=subprocess.STDOUT, start_new_session=True) as child:
        try:
            return child.wait(timeout=deadline)
        except (subprocess.TimeoutExpired, KeyboardInterrupt) as error:
            if isinstance(error, subprocess.TimeoutExpired):
                log.write(f"\nTimed out after {deadline} seconds. Sending a fixture cleanup interrupt.\n".encode())
                log.flush()
            with suppress(ProcessLookupError):
                os.killpg(child.pid, signal.SIGINT)
            try:
                child.wait(timeout=30)
            except subprocess.TimeoutExpired:
                with suppress(ProcessLookupError):
                    os.killpg(child.pid, signal.SIGKILL)
                child.wait()
            if isinstance(error, KeyboardInterrupt):
                raise
            return 124


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "--check-bundle":
        system_check(Path(sys.argv[2]))
        return
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", required=True, type=Path)
    parser.add_argument("--out", required=True, type=Path, help="new directory for logs and summary")
    parser.add_argument("--seconds", type=int, default=120, help="real SSH idle observation duration")
    parser.add_argument("--fault-seconds", type=int, default=28, help="silent SSH detection deadline")
    parser.add_argument("--cycles", type=int, default=12, help="two terminals and a file round-trip per cycle")
    parser.add_argument("--swift-live", action="store_true",
                        help="compile current source and inject simulated system events against the candidate daemon")
    parser.add_argument("--tool", type=Path,
                        default=SCRIPT.parent / ".build/out/Products/Debug/NativeUpdateFeed")
    parser.add_argument("--transport-only", action="store_true", help="run only terminal/SFTP and recovery")
    parser.add_argument("--ui", action="store_true", help="exercise the isolated updater using the shared UI lock")
    parser.add_argument("--lock-root", type=Path, help="existing shared handoff directory used with --ui")
    args = parser.parse_args()
    if not __debug__:
        parser.error("run without Python optimization so fixture assertions are active")
    if sys.platform != "darwin" or sys.version_info < (3, 9):
        parser.error("requires macOS and Python 3.9+")
    if not (1 <= args.seconds <= 3600 and 1 <= args.fault_seconds <= 90 and 1 <= args.cycles <= 100):
        parser.error("use 1–3600 idle seconds, 1–90 fault seconds and 1–100 cycles")

    app, out, tool = args.app.resolve(), args.out.resolve(), args.tool.resolve()
    if not app.is_dir() or not (app / "Contents/Info.plist").is_file():
        parser.error("provide an existing candidate bundle")
    if out.exists() or not out.parent.is_dir() or out.is_relative_to(app):
        parser.error("--out must be a new directory outside the candidate bundle")
    if not args.transport_only and not os.access(tool, os.X_OK):
        parser.error("provide an executable NativeUpdateFeed with --tool")
    if args.ui and (args.transport_only or args.lock_root is None or not args.lock_root.is_dir()):
        parser.error("--ui requires distribution checks and an existing shared --lock-root")

    out.mkdir(mode=0o700)
    transport = python_script("m8-05-live.py", "--app", app, "--seconds", str(args.seconds),
                              "--fault-seconds", str(args.fault_seconds), "--cycles", str(args.cycles))
    if args.swift_live:
        transport.extend(("--swift-live", "--swift-live-filter", "M9SystemConnectionLiveTests"))
    stages = [("transport", transport, args.seconds + args.fault_seconds + args.cycles * 20 + 400)]
    if not args.transport_only:
        stages.append(("installation", python_script("m9-06-live.py", "--check-bundle", app), 120))
        stages.append(("distribution", python_script("m8-06-live.py", "--app", app, "--tool", tool), 480))
    if args.ui:
        update = python_script("native-update-fixture.py", "--app", app, "--tool", tool, "--out", out / "updater",
                               "--lock-root", args.lock_root.resolve(), "--ui", "--quit-guard")
        stages.append(("update-ui", update, 900))

    results = {}
    for name, command, deadline in stages:
        started = time.monotonic()
        evidence = out / f"{name}.log"
        with evidence.open("xb") as log:
            status = run_stage(command, log, deadline)
        results[name] = {"exit_code": status, "seconds": round(time.monotonic() - started, 2), "log": evidence.name}
        print(f"{name}: {'PASS' if status == 0 else 'FAIL'} ({evidence})", flush=True)

    summary = {
        "candidate": str(app),
        "checks": results,
        "simulation": "loopback SSH/SSE transport faults, plus injected app wake/path events when --swift-live is set",
        "manual_only": ["physical sleep/wake", "system network switching", "minimum macOS device",
                        "production Gatekeeper, Developer ID and notarization"],
    }
    (out / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
    if any(check["exit_code"] != 0 for check in results.values()):
        sys.exit(1)


if __name__ == "__main__":
    main()
