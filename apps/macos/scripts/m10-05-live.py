#!/usr/bin/env python3
"""Run directory queue recovery against an isolated candidate daemon and loopback sshd."""

import argparse
from contextlib import ExitStack
import json
import os
from pathlib import Path
import plistlib
import runpy
import shutil
import subprocess
import tempfile
import time
from urllib.request import Request, urlopen
import uuid

from smoke import PROJECT, fixture_daemon, fixture_environment, make_fixture, release, reserve_port, wait_sshd


def swift_phase(env, phase, root):
    command = ["swift", "test", "--package-path", PROJECT, "--jobs", "3",
               "--disable-automatic-resolution", "--filter", "M10DirectoryQueueLiveTests"]
    log = root / f"swift-{phase}.log"
    with log.open("wb") as output:
        result = subprocess.run(command, env=env | {"AGENT2SSH_M10_05_PHASE": phase},
                                stdout=output, stderr=subprocess.STDOUT, timeout=900)
    if result.returncode:
        print(log.read_text(errors="replace")[-8000:], flush=True)
        result.check_returncode()
    print(f"PASS Swift {phase}: {log}", flush=True)


def verify_files(root, original_times, continued):
    for name in ("managed", "terminal"):
        target = root / name
        assert (target / "complete").read_bytes() == b"complete"
        assert (target / "complete").stat().st_mtime_ns == original_times[name], f"{name}: replayed complete file"
        assert not (target / "uncertain").exists(), f"{name}: replayed uncertain file"
        if continued:
            assert (target / "waiting").read_bytes() == b"waiting", f"{name}: waiting file missing"
        else:
            assert not (target / "waiting").exists(), f"{name}: resumed automatically"


def verify_ids(root, url, profile):
    manifest = json.loads((root / "queues.json").read_text())
    token = (profile / "daemon.token").read_text().strip()
    with urlopen(Request(url + "/transfers", headers={"Authorization": "Bearer " + token}), timeout=10) as response:
        rows = {row["transfer_id"].lower(): row for row in json.load(response)["transfers"]}
    for name in ("managedIDs", "terminalIDs"):
        complete, uncertain, waiting = (value.lower() for value in manifest[name])
        assert uncertain not in rows, f"{name}: missing receipt was resubmitted"
        assert rows[waiting]["status"] == "succeeded", f"{name}: waiting UUID changed"
        assert complete not in rows or rows[complete]["recovered_after_restart"], f"{name}: completed UUID was resubmitted"


def wait_for_output(root, timeout=30):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if all((root / name / "waiting").is_file() for name in ("managed", "terminal")):
            return
        time.sleep(0.1)
    raise AssertionError("One or both confirmed queues did not publish their waiting file")


def ui_reopen(app, env, root, stack, lock_root, restart_daemon, assert_idle):
    driver = root / "m10-05-ui"
    subprocess.run(["swiftc", "-o", driver, PROJECT / "scripts/m10-05-ui.swift"], check=True)
    isolated = root / "Directory Queue Fixture.app"
    shutil.copytree(app, isolated, symlinks=True)
    info = isolated / "Contents/Info.plist"
    plist = plistlib.loads(info.read_bytes())
    plist["CFBundleIdentifier"] = "org.agent2ssh.fixture.m1005-" + uuid.uuid4().hex
    info.write_bytes(plistlib.dumps(plist))
    subprocess.run(["codesign", "--force", "--sign", "-", isolated], check=True)
    subprocess.run(["codesign", "--verify", "--deep", "--strict", isolated], check=True)
    foreground = runpy.run_path(str(PROJECT / "scripts/m8-04-live.py"))["foreground"]
    stack.enter_context(foreground(lock_root, 180))

    def launch(phase):
        log = stack.enter_context((root / f"app-{phase}.log").open("wb"))
        process = subprocess.Popen([isolated / "Contents/MacOS/Agent2SSHNative", "-AppleLanguages", "(en)"],
                                   env=env, stdout=log, stderr=subprocess.STDOUT)
        stack.callback(release, process)
        subprocess.run([driver, str(process.pid), isolated, root, phase], check=True, timeout=80)
        return process

    clean = launch("quit")
    clean.wait(timeout=15)
    assert clean.returncode == 0, "Candidate did not complete a normal exit"
    assert_idle()
    interrupted = launch("inspect")
    assert_idle()
    interrupted.kill()
    interrupted.wait(timeout=10)
    restart_daemon()
    launch("continue")
    wait_for_output(root)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True, help="Candidate .app providing the CLI and daemon")
    parser.add_argument("--ui", action="store_true", help="Also drive normal quit, process kill, and resume in the packaged app")
    parser.add_argument("--lock-root", type=Path, help="Handoff directory containing ui.lock, required for --ui")
    args = parser.parse_args()
    if args.ui and (not args.lock_root or not args.lock_root.is_dir()):
        parser.error("--ui requires a valid --lock-root")
    app = args.app.resolve(strict=True)
    helpers = app / "Contents/Helpers"
    root = Path(tempfile.mkdtemp(prefix="a2s-m10-05-", dir="/private/tmp"))
    print(f"Isolated fixture and logs: {root}", flush=True)
    try:
        with ExitStack() as stack:
            with reserve_port() as ssh, reserve_port() as daemon:
                ssh_port = ssh.getsockname()[1]
                address = f"127.0.0.1:{daemon.getsockname()[1]}"
            url = f"http://{address}"
            profile, config = make_fixture(root, ssh_port)
            config.write_text(config.read_text() + "Subsystem sftp /usr/libexec/sftp-server\n")
            env = fixture_environment(root, profile, address)
            env.update(AGENT2SSH_NATIVE_CLI=str(helpers / "agent2ssh"), AGENT2SSH_M10_05_ROOT=str(root),
                       AGENT2SSH_SECRETS_BACKEND="encrypted")
            output = stack.enter_context((root / "sshd.log").open("wb"))
            sshd = subprocess.Popen(["/usr/sbin/sshd", "-D", "-e", "-f", config], env=env,
                                    stdout=output, stderr=subprocess.STDOUT, start_new_session=True)
            stack.callback(release, sshd, True)
            wait_sshd(sshd, ssh_port, root / "sshd.log")
            subprocess.run([helpers / "agent2ssh", "known-hosts", "import", "--path", root / "known_hosts"],
                           env=env, check=True)
            daemon_process = None
            launches = 0

            def restart_daemon():
                nonlocal daemon_process, launches
                if daemon_process:
                    release(daemon_process)
                launches += 1
                log = stack.enter_context((root / f"daemon-{launches}.log").open("wb"))
                daemon_process = subprocess.Popen([helpers / "agent2ssh-daemon"], env=env,
                                                  stdout=log, stderr=subprocess.STDOUT)
                stack.callback(release, daemon_process)
                for _ in range(100):
                    if fixture_daemon(url, profile) == daemon_process.pid:
                        return
                    if daemon_process.poll() is not None:
                        break
                    time.sleep(0.1)
                raise RuntimeError("Isolated candidate daemon did not start")

            restart_daemon()
            swift_phase(env, "seed", root)
            originals = {name: (root / name / "complete").stat().st_mtime_ns for name in ("managed", "terminal")}
            verify_files(root, originals, continued=False)
            if args.ui:
                ui_reopen(app, env, root, stack, args.lock_root, restart_daemon,
                          lambda: verify_files(root, originals, continued=False))
            else:
                restart_daemon()
                swift_phase(env, "resume", root)
            verify_files(root, originals, continued=True)
            verify_ids(root, url, profile)
            print("PASS original transfer UUIDs, new daemon instance, and no implicit replay", flush=True)
    except BaseException:
        for path in sorted(root.glob("daemon-*.log")) + [root / "sshd.log"]:
            if path.is_file():
                print(f"{path.name}\n{path.read_text(errors='replace')[-3000:]}", flush=True)
        raise
    shutil.rmtree(root)


if __name__ == "__main__":
    main()
