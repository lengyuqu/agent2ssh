#!/usr/bin/env python3
"""Validate an Agent2SSH Native .app with isolated credentials, IME, and notifications."""

import argparse
from contextlib import ExitStack
import json
import os
from pathlib import Path
import plistlib
import pwd
import re
import runpy
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from uuid import UUID, uuid4

from smoke import fixture_daemon, release

HERE = Path(__file__).resolve().parent
BUNDLE_PREFIX = "org.agent2ssh.fixture.m1105-"
SERVICE = re.compile(r"agent2ssh autounlock-[0-9a-f]{32}")
SECURITY = "/usr/bin/security"
KEYCHAIN_ACCOUNT = "agent2ssh"
KEYCHAIN_NOT_FOUND = 44


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def record(message):
    print(message, flush=True)


def run_probe(driver, *args, env=None):
    return json.loads(subprocess.check_output([driver, *args], env=env, text=True, timeout=15))


def system_keychain_environment():
    # The isolated daemon must keep its fixture home. Only the scoped security
    # subprocess needs the logged-in user's real Keychain search path.
    env = dict(os.environ)
    env.pop("CFFIXED_USER_HOME", None)
    env["HOME"] = pwd.getpwuid(os.getuid()).pw_dir
    return env


def safe_security(operation, service):
    require(SERVICE.fullmatch(service), "Invalid synthetic credential service")
    return subprocess.run([SECURITY, operation, "-a", KEYCHAIN_ACCOUNT, "-s", service],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=6,
                          env=system_keychain_environment()).returncode


def security_proxy(journal, args):
    """Allow only the app's per-salt synthetic item through to the real Keychain."""
    if len(args) not in (6, 8) or args[1:4] != ["-a", KEYCHAIN_ACCOUNT, "-s"]:
        return 44
    operation, service = args[0], args[4]
    if not SERVICE.fullmatch(service):
        return 44
    marker = journal / service.removeprefix("agent2ssh autounlock-")
    if operation == "add-generic-password" and len(args) == 8 and args[5] == "-w" and args[7] == "-U":
        if not re.fullmatch(r"[0-9a-f]{64}", args[6]) or marker.exists():
            return 44
        if safe_security("find-generic-password", service) != KEYCHAIN_NOT_FOUND:
            return 44
        marker.touch(mode=0o600, exist_ok=False)
    elif operation != "find-generic-password" or args[5:] != ["-w"] or not marker.is_file():
        return 44
    try:
        return subprocess.run([SECURITY, *args], timeout=8, env=system_keychain_environment()).returncode
    except subprocess.TimeoutExpired:
        return 44


def cleanup_system_keychain(journal):
    for marker in sorted(journal.iterdir()):
        service = f"agent2ssh autounlock-{marker.name}"
        result = safe_security("delete-generic-password", service)
        require(result in (0, KEYCHAIN_NOT_FOUND), f"Unable to delete the synthetic item {service}")
        require(safe_security("find-generic-password", service) == KEYCHAIN_NOT_FOUND,
                f"Synthetic Keychain item remains: {service}")
        marker.unlink()
        record("PASS synthetic system Keychain item deletion verified")


def credentials(app, driver, evidence, system):
    command = [sys.executable, HERE / "management-smoke.py", "--app", app, "--automatic-credentials-only"]
    subprocess.run(command, check=True, timeout=130)
    if not system:
        record("SKIP real Keychain item: --system-keychain reserved for the system run")
        return
    if run_probe(driver, "--probe")["default_keychain"] != "unlocked":
        record("SKIP real Keychain item: the existing default keychain is not available and unlocked")
        return
    journal = evidence / "synthetic-keychain-items"
    journal.mkdir(mode=0o700, exist_ok=False)
    management = runpy.run_path(str(HERE / "management-smoke.py"))
    try:
        with tempfile.TemporaryDirectory(prefix="a2s-m11-keychain-", dir="/private/tmp") as directory, ExitStack() as stack:
            fixture = management["Fixture"](Path(directory), stack, app)
            stub = fixture.root / "bin/security"
            runner = [sys.executable, str(Path(__file__).resolve()), "--security-proxy", str(journal)]
            stub.write_text("#!/bin/sh\nexec " + shlex.join(runner) + ' "$@"\n')
            management["automatic_password"](fixture)
            services = list(journal.iterdir())
            require(len(services) == 1, "Expected one new synthetic system Keychain item")
            service = f"agent2ssh autounlock-{services[0].name}"
            require(safe_security("find-generic-password", service) == 0, "Synthetic Keychain item was not persisted")
            record("PASS real system Keychain, automatic password SSH before and after daemon restart")
    finally:
        cleanup_system_keychain(journal)


def isolated_copy(app, root, bundle_id, driver, notifications):
    candidate = root / "M11-05 Fixture.app"
    shutil.copytree(app, candidate, symlinks=True)
    info = candidate / "Contents/Info.plist"
    data = plistlib.loads(info.read_bytes())
    data.update(CFBundleIdentifier=bundle_id, CFBundleName="Agent2SSH M11-05 Fixture",
                CFBundleDisplayName="Agent2SSH M11-05 Fixture")
    info.write_bytes(plistlib.dumps(data))
    helper = candidate / "Contents/MacOS/M11SystemProbe"
    if notifications:
        shutil.copy2(driver, helper)
        subprocess.run(["codesign", "--force", "--sign", "-", helper], check=True, timeout=15)
    subprocess.run(["codesign", "--force", "--sign", "-", candidate], check=True, timeout=20)
    subprocess.run(["codesign", "--verify", "--deep", "--strict", candidate], check=True, timeout=20)
    return candidate, helper


def wait_until(predicate, seconds=12):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        result = predicate()
        if result:
            return result
        time.sleep(0.2)
    return None


def observe_locked_notification(driver, pending, evidence):
    attempt = evidence / "locked-action-observed"
    record("If the existing session becomes locked, observe the fixture action while it is still locked.")
    record(f"Create {attempt} out of band only if the action was attempted and the Mac required authentication.")
    record("Leave the session locked when recording the observation.")

    def observed_while_locked():
        if not attempt.is_file():
            return False
        state = subprocess.check_output([driver, "--screen-state"], text=True, timeout=4).strip()
        return state == "locked"

    if not wait_until(observed_while_locked, 17):
        record("SKIP lock-screen action: no observed attempt in an already locked session")
        return
    require(pending(), "The synthetic approval was decided during the locked action")
    record("PASS operator observed authentication at the lock screen and the fixture approval remained pending")


def real_notifications(fixture, request, driver, helper, pid, bundle_id, evidence, mode, env):
    settings = run_probe(helper, "--notification-status", bundle_id, env=env)
    record(f"Fixture notification settings {json.dumps(settings, sort_keys=True)}")
    if not settings["can_alert"]:
        record("SKIP real notifications: the dedicated fixture bundle has no existing alert authorization")
        return
    record("Enable only the fixture app's notification switch in Settings > Notifications, then close Settings.")
    record("Do not change system authorization. The driver waits for the fixture switch to be on.")
    marker = evidence / "notifications-ready"
    record(f"Create {marker} once the fixture switch is on and Settings is closed.")
    if not wait_until(marker.is_file, 75):
        record("SKIP real notifications: fixture switch was not enabled in time")
        return

    command = f"echo A2S_PM03_M11_{uuid4().hex}"
    outcome = []
    worker = threading.Thread(target=lambda: outcome.append(request(fixture, "POST", "/exec", {
        "host": "alpha", "command": command, "source": "native",
    }, timeout=45)), daemon=True)
    worker.start()

    def pending():
        status, rows = request(fixture, "GET", "/approvals", timeout=2)
        if status == 200:
            return next((row for row in rows if row.get("command") == command and row.get("status") == "pending"), None)
        return None

    card = wait_until(pending)
    require(card, "Synthetic approval did not appear")
    request_id = str(UUID(card["id"]))
    try:
        if mode == "locked":
            observe_locked_notification(driver, pending, evidence)
        else:
            if mode == "body":
                record("Click the body of the synthetic alert. Leave its approval undecided.")
                control = f"approval-revealed-{request_id}"
            else:
                record("Click Review and Reject on the synthetic alert. Leave the confirmation sheet open.")
                control = "approval-notification-confirm"
            subprocess.run([driver, "--inspect", str(pid), bundle_id, control], check=True, timeout=16)
            require(pending(), "Opening the synthetic notification decided its approval")
            record("PASS real notification opened the expected UI while the approval remained pending")
    finally:
        subprocess.run([helper, "--clear-notifications", bundle_id, f"approval-{request_id}"],
                       env=env, check=True, timeout=15)
    worker.join(timeout=50)
    require(outcome and outcome[0][0] != 200, "The synthetic approval unexpectedly executed")


def gui(app, driver, caps, evidence, args):
    if caps["screen"] != "unlocked" or not caps["displays"] or not caps["accessibility"]:
        record("SKIP GUI: no unlocked desktop with existing Accessibility authorization")
        return
    if not (caps["known_pinyin"] and caps["post_events"]) and not args.notification_mode:
        record("SKIP system candidate: no supported active Pinyin source or existing event-posting authorization")
        return
    harness = runpy.run_path(str(HERE / "m8-04-live.py"))
    foreground = harness["foreground"]
    shell_home = harness["isolate_ssh_shells"]
    fixture_code = harness["FIXTURE"]
    fixture = fixture_code["Fixture"](app)
    bundle_id = args.notification_bundle or BUNDLE_PREFIX + uuid4().hex
    try:
        with foreground(args.lock_root, 0), ExitStack() as stack:
            stack.callback(fixture.__exit__)
            fixture.__enter__()
            home = fixture.root / "home"
            shell_home(fixture, home)
            (fixture.profile / "native-lifecycle.json").write_text('{"keepRunning":true,"showStatusItem":false}')
            candidate, helper = isolated_copy(app, fixture.root, bundle_id, driver, bool(args.notification_mode))
            env = fixture.env | {"CFFIXED_USER_HOME": str(home),
                                 "AGENT2SSH_NATIVE_CLI": str(candidate / "Contents/Helpers/agent2ssh")}
            log = stack.enter_context((evidence / "app.log").open("wb"))
            process = subprocess.Popen([candidate / "Contents/MacOS/Agent2SSHNative", "-AppleLanguages", "(en)"],
                                       env=env, cwd=fixture.root, stdout=log, stderr=subprocess.STDOUT)
            stack.callback(release, process)
            require(fixture_daemon(f"http://{fixture.addr}", fixture.profile) == fixture.daemon.pid,
                    "Unexpected candidate daemon identity")
            if caps["known_pinyin"] and caps["post_events"]:
                marker = home / "m1105-ime-candidate"
                result = subprocess.run([driver, "--ime", str(process.pid), bundle_id, marker], timeout=60)
                if result.returncode != 3:
                    result.check_returncode()
                if marker.is_file():
                    (evidence / "ime-committed.txt").write_bytes(marker.read_bytes())
            else:
                record("SKIP system candidate: no supported active Pinyin source or existing event-posting authorization")
            if args.notification_mode:
                real_notifications(fixture, fixture_code["request"], driver, helper, process.pid, bundle_id,
                                   evidence, args.notification_mode, env)
            else:
                record("SKIP real notification activation: no dedicated pre-authorized fixture selected")
    finally:
        if args.notification_mode != "locked":
            record("SKIP lock-screen action: an already locked session and the dedicated locked notification mode are required")


def interrupted(_signal, _frame):
    raise SystemExit(130)


def main():
    parser = argparse.ArgumentParser(description=__doc__, epilog="Credential tests use the existing Paramiko SSH fixture.")
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--evidence", type=Path, help="New directory for capabilities and GUI evidence")
    parser.add_argument("--capabilities-only", action="store_true")
    parser.add_argument("--system-keychain", action="store_true", help="INT only: use one synthetic system Keychain item and verify its deletion")
    parser.add_argument("--ui", action="store_true", help="INT only: run the isolated AppKit candidate drive")
    parser.add_argument("--lock-root", type=Path, help="Handoff directory that owns ui.lock")
    parser.add_argument("--notification-mode", choices=("body", "review", "locked"))
    parser.add_argument("--notification-bundle", help="Dedicated pre-authorized org.agent2ssh.fixture.m1105-* bundle identity")
    args = parser.parse_args()
    if args.ui and (not args.lock_root or not args.lock_root.is_dir()):
        parser.error("--ui needs the existing handoff --lock-root")
    if args.notification_mode and (not args.ui or not re.fullmatch(r"org\.agent2ssh\.fixture\.m1105-[a-z0-9-]+", args.notification_bundle or "")):
        parser.error("--notification-mode requires --ui and a dedicated --notification-bundle")
    if args.capabilities_only and (args.system_keychain or args.ui):
        parser.error("--capabilities-only cannot drive system scenarios")

    app = args.app.resolve(strict=True)
    for name in ("MacOS/Agent2SSHNative", "Helpers/agent2ssh", "Helpers/agent2ssh-daemon"):
        require(os.access(app / "Contents" / name, os.X_OK), f"Missing candidate executable: {name}")
    subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True, timeout=20)
    evidence = args.evidence or Path(tempfile.mkdtemp(prefix="a2s-m11-05-evidence-", dir="/private/tmp"))
    if args.evidence:
        evidence.mkdir(mode=0o700, parents=True, exist_ok=False)
    evidence = evidence.resolve()
    record(f"Evidence {evidence}")
    driver = evidence / "m11-05-ui"
    with (evidence / "probe-build.log").open("wb") as log:
        subprocess.run(["xcrun", "swiftc", HERE / "m11-05-ui.swift", "-o", driver],
                       stdout=log, stderr=subprocess.STDOUT, check=True, timeout=60)
    caps = run_probe(driver, "--probe")
    (evidence / "capabilities.json").write_text(json.dumps({"app": str(app), **caps}, indent=2) + "\n")
    record(json.dumps(caps, sort_keys=True))
    if args.capabilities_only:
        return
    credentials(app, driver, evidence, args.system_keychain)
    if args.ui:
        gui(app, driver, caps, evidence, args)
    else:
        record("SKIP system IME, notification activation and lock-screen action: --ui reserved for INT")


if __name__ == "__main__":
    if sys.argv[1:2] == ["--security-proxy"]:
        sys.exit(security_proxy(Path(sys.argv[2]), sys.argv[3:]))
    signal.signal(signal.SIGTERM, interrupted)
    main()
