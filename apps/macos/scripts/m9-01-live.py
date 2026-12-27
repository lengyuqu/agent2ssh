#!/usr/bin/env python3
"""Verify OSC 52 over a real loopback SSH PTY and the candidate's sidecars.

The model test uses an independent pasteboard. The optional packaged UI test
runs under the shared foreground lock managed by INT and only declines writes.
"""
import argparse
from contextlib import ExitStack
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import time

from smoke import DEFAULT_APP, PROJECT, fixture_daemon, fixture_environment, make_fixture, release, reserve_port, wait_sshd

REMOTE = r'''
import os
from pathlib import Path
import select
import time
import tty

root = Path(__file__).resolve().parent
pane = root / f"pty-{os.getpid()}"
pane.mkdir(mode=0o700)
tty.setraw(0)
os.write(1, b"\x1b]7;file://localhost" + os.fsencode(pane) + b"\x07M9_PTY_READY\r\n")
commands = pane / "commands"
working = pane / "working"
while True:
    if commands.exists():
        commands.rename(working)
        for line in working.read_text().splitlines():
            if line == "exit":
                raise SystemExit(0)
            os.write(1, bytes.fromhex(line))
            time.sleep(0.12)
        working.unlink()
    if select.select([0], [], [], 0.03)[0]:
        data = os.read(0, 4096)
        if not data:
            raise SystemExit(0)
        with (pane / "received").open("ab") as log:
            log.write(data)
'''


def fixture(root, helpers, stack):
    with reserve_port() as ssh, reserve_port() as daemon:
        ssh_port = ssh.getsockname()[1]
        address = f"127.0.0.1:{daemon.getsockname()[1]}"
        profile, config = make_fixture(root, ssh_port)
    env = fixture_environment(root, profile, address)
    env["AGENT2SSH_NATIVE_CLI"] = str(helpers / "agent2ssh")
    env["AGENT2SSH_M9_01_ROOT"] = str(root)
    (root / "pty.py").write_text(REMOTE)
    (root / "fixture-shell").write_text(
        "#!/bin/sh\n"
        "test -z \"${SSH_ORIGINAL_COMMAND:-}\" || exit 1\n"
        f"export HOME={shlex.quote(env['HOME'])} LC_ALL=en_US.UTF-8\n"
        f"exec {shlex.quote(sys.executable)} -I {shlex.quote(str(root / 'pty.py'))}\n"
    )
    (profile / "copy_redact_rules.json").write_text(
        '[{"pattern":"M9_SECRET","replacement":"[redacted]"}]'
    )
    ssh_log = root / "sshd.log"
    sshd = subprocess.Popen(
        ["/usr/sbin/sshd", "-D", "-e", "-f", config], env=env,
        stdout=stack.enter_context(ssh_log.open("wb")), stderr=subprocess.STDOUT, start_new_session=True,
    )
    stack.callback(release, sshd, True)
    wait_sshd(sshd, ssh_port, ssh_log)
    subprocess.run([helpers / "agent2ssh", "known-hosts", "import", "--path", root / "known_hosts"],
                   env=env, check=True)
    service = subprocess.Popen(
        [helpers / "agent2ssh-daemon"], env=env,
        stdout=stack.enter_context((root / "daemon.log").open("wb")), stderr=subprocess.STDOUT,
    )
    stack.callback(release, service)
    deadline = time.monotonic() + 15
    base_url = f"http://{address}"
    while service.poll() is None and time.monotonic() < deadline:
        if fixture_daemon(base_url, profile) == service.pid:
            return env
        time.sleep(0.05)
    raise RuntimeError("Could not identify the isolated loopback daemon")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=DEFAULT_APP)
    parser.add_argument("--ui", action="store_true",
                        help="verify the candidate window while INT holds the shared UI lock")
    args = parser.parse_args()
    app = args.app.resolve(strict=True)
    helpers = app / "Contents/Helpers"
    with tempfile.TemporaryDirectory(prefix="a9-01-", dir="/private/tmp") as directory, ExitStack() as stack:
        root = Path(directory)
        try:
            env = fixture(root, helpers, stack)
            if args.ui:
                binary = root / "m9-01-ui"
                subprocess.run(["swiftc", "-o", binary, PROJECT / "scripts/m9-01-ui.swift"], check=True)
                process = subprocess.Popen(
                    [app / "Contents/MacOS/Agent2SSHNative", "-AppleLanguages", "(en)"], env=env,
                    stdout=stack.enter_context((root / "app.log").open("wb")), stderr=subprocess.STDOUT,
                )
                stack.callback(release, process)
                subprocess.run([binary, str(process.pid), app, root], check=True, timeout=60)
            else:
                subprocess.run(
                    ["swift", "test", "--package-path", PROJECT, "--jobs", "3",
                     "--disable-automatic-resolution", "--filter", "M9Clipboard"],
                    env=env, check=True,
                )
        except BaseException:
            for name in ("sshd.log", "daemon.log", "app.log"):
                path = root / name
                if path.is_file():
                    print(f"{name}\n{path.read_text(errors='replace')[-6000:]}", file=sys.stderr)
            raise


if __name__ == "__main__":
    main()
