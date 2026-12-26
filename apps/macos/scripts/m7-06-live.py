#!/usr/bin/env python3
"""Exercise approval draft crash recovery and quit choices in a real candidate app."""
import argparse
from contextlib import ExitStack
import json
from pathlib import Path
import select
import signal
import subprocess
import tempfile
import time

from smoke import fixture_daemon, fixture_environment, release, reserve_port


ORIGINAL = '''[[approval.policies]]
name = "M7 policy first"
requires_approval = true

[[approval.policies]]
name = "M7 policy second"
requires_approval = false
'''


def wait_for(predicate, label, timeout=25):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.1)
    raise AssertionError(f"Timed out waiting for {label}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True, help="path to the isolated candidate bundle")
    args = parser.parse_args()
    app = args.app.resolve()
    executable = app / "Contents/MacOS/Agent2SSHNative"
    daemon_executable = app / "Contents/Helpers/agent2ssh-daemon"
    ax_source = Path(__file__).with_name("m7-06-approval-ui.swift")
    if not executable.is_file() or not daemon_executable.is_file():
        parser.error("the candidate must contain the native app executable and bundled daemon")

    with ExitStack() as stack:
        root = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="a2s-m706-", dir="/private/tmp")))
        driver = root / "m7-06-approval-ui"
        subprocess.run(["swiftc", str(ax_source), "-o", str(driver)], check=True, timeout=45)
        profile = root / "profile"
        profile.mkdir(mode=0o700)
        policy = profile / "policy.toml"
        initial = ORIGINAL.encode()
        policy.write_bytes(initial)

        ssh = stack.enter_context(reserve_port())
        ssh.listen()
        (profile / "hosts.json").write_text(json.dumps({"schema_version": 1, "hosts": [
            {"name": "approval-fixture", "host": "127.0.0.1", "port": ssh.getsockname()[1], "user": "probe"}
        ]}))
        with reserve_port() as port:
            addr = f"127.0.0.1:{port.getsockname()[1]}"
        env = fixture_environment(root, profile, addr)
        env["AGENT2SSH_SECRETS_BACKEND"] = "encrypted"
        log = stack.enter_context((root / "fixture.log").open("w"))
        daemon = subprocess.Popen([daemon_executable], env=env, stdout=log, stderr=log)
        stack.callback(release, daemon)
        wait_for(lambda: fixture_daemon(f"http://{addr}", profile) == daemon.pid, "isolated daemon")

        def launch():
            process = subprocess.Popen([executable], env=env, stdout=log, stderr=log)
            stack.callback(release, process)
            return process

        def drive(process, stage):
            subprocess.run([driver, str(process.pid), stage], check=True, timeout=75)

        def drafts():
            return list((profile / "native-work-recovery-local").glob("*.draft-v1"))

        first = launch()
        drive(first, "checkpoint")
        wait_for(lambda: len(drafts()) == 1, "encrypted approval draft")
        time.sleep(0.5)  # Let the observation and recovery writer process the final form edit.
        assert b"M7 unapplied synthetic edit" not in drafts()[0].read_bytes()
        assert policy.read_bytes() == initial, "checkpoint changed the policy file"
        first.send_signal(signal.SIGKILL)
        assert first.wait(timeout=8) == -signal.SIGKILL

        second = launch()
        drive(second, "restore-keep")
        assert second.wait(timeout=12) == 0
        assert len(drafts()) == 1 and policy.read_bytes() == initial

        changed = initial.replace(b"M7 policy first", b"M7 external policy change")
        policy.write_bytes(changed)
        third = launch()
        drive(third, "restore-conflict-discard")
        assert third.wait(timeout=12) == 0
        assert not drafts(), "explicit discard left an active recovery copy"
        assert policy.read_bytes() == changed, "recovery overwrote the changed source"

        final = launch()
        drive(final, "empty")
        assert not select.select([ssh], [], [], 0)[0], "recovery tried to connect to an SSH host"
        assert fixture_daemon(f"http://{addr}", profile) == daemon.pid
        assert policy.read_bytes() == changed
        print("PASS early-process kill, unsaved order and form, explicit keep, changed source, discard, no policy writes or SSH connections")


if __name__ == "__main__":
    main()
