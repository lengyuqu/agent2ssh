#!/usr/bin/env python3
"""Drive audit insertion and recording playback in an isolated copy of a built Mac app."""
import argparse
from contextlib import ExitStack
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
from urllib.request import Request, urlopen

from smoke import DEFAULT_APP, fixture_daemon, fixture_environment, release, reserve_port


def wait_for(check, label):
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        if check():
            return
        time.sleep(0.1)
    raise AssertionError(f"Timeout waiting for {label}")


def run(app, lock_root, named=False, files=False):
    lock_root.mkdir(exist_ok=True, parents=True)
    lock = lock_root / "ui.lock"
    with tempfile.TemporaryDirectory(prefix="a2s-local-", dir="/private/tmp") as tmp, ExitStack() as stack:
        root = Path(tmp)
        driver = root / "driver"
        subprocess.run(["swiftc", Path(__file__).with_suffix(".swift"), "-o", driver], check=True)
        package = root / "Local Terminal Fixture.app"
        shutil.copytree(app, package, symlinks=True)
        subprocess.run(["/usr/libexec/PlistBuddy", "-c",
                        "Set :CFBundleIdentifier org.agent2ssh.native-fixture.l1",
                        package / "Contents/Info.plist"], check=True)
        subprocess.run(["codesign", "--force", "--sign", "-", package], check=True)
        subprocess.run(["codesign", "--verify", "--deep", "--strict", package], check=True)
        profile = root / "profile"
        profile.mkdir(mode=0o700)
        (profile / "native-lifecycle.json").write_text('{"showStatusItem":false}')
        (profile / "hosts.json").write_text('{"schema_version":1,"hosts":[]}')
        (profile / "recording.json").write_text('{"enabled":true}')
        with reserve_port() as sk:
            addr = f"127.0.0.1:{sk.getsockname()[1]}"
        base = "http://" + addr
        helpers = package / "Contents/Helpers"
        env = fixture_environment(root, profile, addr)
        env.update(AGENT2SSH_NATIVE_CLI=str(helpers / "agent2ssh"),
                   AGENT2SSH_LOCAL_SHELL="/bin/zsh", ZDOTDIR=str(root / "home"))

        target = "local:mac-dev" if named else "local"
        if named:
            directory = root / "开发 环境"
            directory.mkdir()
            (profile / "environments.toml").write_text(f"""[[environment]]
id = "mac-dev"
base = "zsh"
cwd = "{directory}"
prelude = "export PREPARED=$SAMPLE && echo ready >> starts"
[environment.env]
SAMPLE = "isolated"
""")
            (root / "environment").write_text(target)

        if files:
            initial = directory if named else root / "home"
            (initial / "local-probe.txt").write_text("initial")
            folder = root / "工作 目录"
            folder.mkdir()
            (folder / "located.txt").write_text("position")
            # Generate OSC 7 in the actual shell. Avoid passing escape bytes
            # to the application's key event driver as if they were typed.
            report = root / "report"
            report.write_text("printf '\\033]7;file://localhost" + folder.as_uri()[7:].replace("%", "%%") +
                              "\\007'\n")

        def start(argv):
            proc = subprocess.Popen(argv, env=env)
            stack.callback(release, proc)
            return proc

        daemon = start([helpers / "agent2ssh-daemon"])
        wait_for(lambda: fixture_daemon(base, profile) == daemon.pid, "fixture daemon")
        token = (profile / "daemon.token").read_text().strip()

        def api(path, body=None):
            req = Request(base + path, data=None if body is None else json.dumps(body).encode(),
                          headers={"Authorization": "Bearer " + token, "Content-Type": "application/json"})
            with urlopen(req, timeout=6) as response:
                return json.load(response)

        def audit():
            return [json.loads(line) for line in (profile / "audit.jsonl").read_text().splitlines()]

        health = api("/health")
        assert "terminal.local" in health["capabilities"]
        if named:
            assert "terminal.local.environments" in health["capabilities"]
            assert any(item["id"] == target and item.get("terminal_available")
                       for item in api("/local-environments")["environments"])
        # One real exec creates the audit source. The only subsequent write
        # must come from a manual Return in the target PTY.
        command = f"echo local-audit >> '{root}/receipt'"
        result = api("/local-exec", {"host": "local", "command": command, "source": "native"})
        assert result["exit_code"] == 0 and (root / "receipt").read_text() == "local-audit\n"
        entry = next(e for e in audit() if e["command"] == command)
        (root / "audit-id").write_text(entry["id"])

        lock.mkdir()
        stack.callback(lock.rmdir)
        owner = lock / "owner"
        owner.write_text(f"Local terminal UI PID {os.getpid()}")
        stack.callback(owner.unlink)

        exe = package / "Contents/MacOS/Agent2SSHNative"
        gui = start([exe, "-AppleLanguages", "(zh-Hans)"])

        def drive(stage):
            assert gui.poll() is None and fixture_daemon(base, profile) == daemon.pid
            subprocess.run([driver, str(gui.pid), exe, root, stage], check=True, timeout=55)

        drive("open")
        if named:
            assert (directory / "starts").read_text() == "ready\n"
            assert (directory / "observed").read_text() == "isolated\n"
        drive("audit")
        if files:
            drive("files")
            assert not api("/connections"), "Local browsing opened an SSH connection"
            assert not any((e.get("action") or "").startswith("sftp_") for e in audit())
            print("PASS local files without configured hosts, SSH connections or SFTP operations")
        drive("finish")
        wait_for(lambda: not api("/sessions/usage")["sessions"], "terminal close")
        recording, = api("/recordings")
        assert recording["host"] == target and recording["localShell"] == "zsh"
        (root / "rid").write_text(recording["id"])
        drive("play")
        assert not api("/sessions/usage")["sessions"]
        opened = [e["host"] for e in audit() if e.get("action") == "terminal_open"]
        assert opened == [target], opened
        delivered = [e["host"] for e in audit()
                     if e.get("action") == "terminal_send" and "echo local-audit" in e["command"]]
        assert delivered == [target], delivered
        assert (root / "receipt").read_text() == "local-audit\n" * 2
        print("PASS playback opened no PTY and executed no commands")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=DEFAULT_APP)
    parser.add_argument("--lock-root", type=Path, default=Path(tempfile.gettempdir()) / "agent2ssh-l1")
    parser.add_argument("--named", action="store_true", help="exercise a custom zsh environment")
    parser.add_argument("--files", action="store_true", help="browse a local pane with no SSH inventory")
    args = parser.parse_args()
    run(args.app.resolve(), args.lock_root.resolve(), args.named, args.files)
