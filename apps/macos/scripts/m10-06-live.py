#!/usr/bin/env python3
"""Exercise Quick Terminal with the candidate app, bundled daemon/CLI and loopback SSH."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing, ExitStack
import json
from pathlib import Path
import plistlib
import runpy
import secrets
import shlex
import shutil
import subprocess
import tempfile
import time
from urllib.parse import quote
from urllib.request import ProxyHandler, Request, build_opener
import uuid

from smoke import fixture_daemon, fixture_environment, make_fixture, release, reserve_port, wait_sshd


HERE = Path(__file__).resolve().parent
OPENER = build_opener(ProxyHandler({}))
APPROVAL_COMMAND = "echo A2S_M10_APPROVAL >> approval-runs"
AUDIT_COMMAND = "echo A2S_M10_AUDIT >> audit-runs"


def wait_for(label, check, timeout=15):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if result := check():
            return result
        time.sleep(0.05)
    raise AssertionError(f"Timed out waiting for {label}")


class Service:
    def __init__(self, stack, root, helpers, profile):
        self.root, self.profile = root, profile
        with reserve_port() as port:
            address = f"127.0.0.1:{port.getsockname()[1]}"
        self.env = fixture_environment(root, profile, address)
        self.env.update(AGENT2SSH_NATIVE_CLI=str(helpers / "agent2ssh"),
                        AGENT2SSH_SECRETS_BACKEND="encrypted")
        self.address = address
        self.base = "http://" + address
        self.token = secrets.token_hex(32)
        token_file = profile / "daemon.token"
        token_file.touch(mode=0o600)
        token_file.write_text(self.token)
        self.stack, self.helpers = stack, helpers

    def start(self):
        log = self.stack.enter_context((self.root / "daemon.log").open("w"))
        self.process = subprocess.Popen([self.helpers / "agent2ssh-daemon"], env=self.env,
                                        stdout=log, stderr=log)
        self.stack.callback(release, self.process)
        wait_for("isolated daemon", lambda: fixture_daemon(self.base, self.profile) == self.process.pid)

    def request(self, path, body=None, *, timeout=8):
        response = OPENER.open(Request(self.base + path,
                                       data=None if body is None else json.dumps(body).encode(),
                                       headers={"Authorization": "Bearer " + self.token,
                                                "Content-Type": "application/json"}), timeout=timeout)
        with response:
            return json.load(response)

    def terminal_ids(self):
        sessions = self.request("/sessions/usage")["sessions"]
        return [row["id"] for row in sessions if row["kind"] == "terminal" and not row["pending"]]

    def pending(self):
        return next((row for row in self.request("/approvals")
                     if row["command"] == APPROVAL_COMMAND and row["status"] == "pending"), None)


def loopback(stack, root, helpers):
    with reserve_port() as listener:
        ssh_port = listener.getsockname()[1]
    profile, config = make_fixture(root, ssh_port)
    service = Service(stack, root, helpers, profile)
    (profile / "approval_policies.toml").write_text('''mode = "ask"
[[policies]]
name = "M10 only the approval probe"
hosts = ["poc"]
command_pattern = "echo A2S_M10_APPROVAL*"
requires_approval = true
ttl_secs = 90
''')
    (root / "m10-state").mkdir()
    (root / "m10-state" / "remote-state.txt").write_text("M10 attached file\n")
    shell = root / "fixture-shell"
    shell.write_text(
        "#!/bin/sh\n"
        f"cd {shlex.quote(str(root))} || exit 1\n"
        f"export HOME={shlex.quote(str(root / 'home'))} LC_ALL=en_US.UTF-8 PS1='poc> '\n"
        'case "$SSH_ORIGINAL_COMMAND" in\n'
        '  /usr/libexec/sftp-server) exec /usr/libexec/sftp-server ;;\n'
        '  "") exec /bin/sh -i ;;\n'
        '  *) exec /bin/sh -c "$SSH_ORIGINAL_COMMAND" ;;\n'
        'esac\n'
    )
    config.write_text(config.read_text() + "LogLevel VERBOSE\nSubsystem sftp /usr/libexec/sftp-server\n")
    ssh_log = root / "sshd.log"
    sshd = subprocess.Popen(["/usr/sbin/sshd", "-D", "-e", "-f", config], env=service.env,
                            stdout=stack.enter_context(ssh_log.open("w")), stderr=subprocess.STDOUT,
                            start_new_session=True)
    stack.callback(release, sshd, True)
    wait_sshd(sshd, ssh_port, ssh_log)
    subprocess.run([helpers / "agent2ssh", "known-hosts", "import", "--path", root / "known_hosts"],
                   check=True, env=service.env, stdout=subprocess.DEVNULL)
    service.start()
    return service, sshd, ssh_log


def accepted(ssh_log):
    return ssh_log.read_text().count("Accepted publickey for ")


def active_terminal(service):
    ids = wait_for("attached terminal", service.terminal_ids)
    assert len(ids) == 1, ids
    return ids[0]


def start_approval(service, pool, stack):
    request = pool.submit(service.request, "/exec", {"host": "poc", "command": APPROVAL_COMMAND},
                          timeout=110)
    row = wait_for("real pending approval", service.pending)

    def reject():
        if service.pending():
            service.request(f"/approvals/{row['id']}/reject", {})
        try:
            request.result(timeout=5)
        except Exception:
            # Rejection is returned as a failed exec request.
            if service.pending():
                raise
    # Cancel the pending request before the pool joins and the daemon is stopped.
    stack.callback(reject)
    return row["id"]


def attached_files(service, terminal, root):
    directory = root / "m10-state"
    listing = service.request(f"/sftp/terminal/{terminal}", {"operation": "list", "path": str(directory)})
    assert listing["path"] == str(directory.resolve())
    return [entry["name"] for entry in listing["entries"]]


def connection_is_gone(service, shell_pid):
    if service.terminal_ids():
        return False
    return subprocess.run(["/bin/ps", "-p", shell_pid, "-o", "pid="], capture_output=True).returncode != 0


def baseline(service, root, ssh_log):
    import websocket

    url = f"ws://{service.address}/terminal?host=poc&token={quote(service.token)}"
    with closing(websocket.create_connection(url, timeout=5, suppress_origin=True)) as socket:
        hello = json.loads(socket.recv())
        terminal = active_terminal(service)
        assert hello["terminal_id"] == terminal
        assert attached_files(service, terminal, root) == ["remote-state.txt"]
        start = accepted(ssh_log)
        socket.send_binary(b"cd m10-state; echo $$ > ../pid-before; printf 'BASE_%s\\n' BEFORE\r")
        wait_for("baseline shell PID", (root / "pid-before").exists)
        socket.send_binary(b"echo $$ > ../pid-after; pwd > ../cwd-after; printf 'BASE_%s\\n' AFTER\r")
        wait_for("baseline shell state", (root / "cwd-after").exists)
        pid = (root / "pid-before").read_text().strip()
        assert (root / "pid-after").read_text().strip() == pid
        assert (root / "cwd-after").read_text().strip() == str(root.resolve() / "m10-state")
        assert attached_files(service, terminal, root) == ["remote-state.txt"]
        assert service.terminal_ids() == [terminal] and start == accepted(ssh_log) == 1
    wait_for("baseline closed SSH channel", lambda: connection_is_gone(service, pid))
    print(f"PASS baseline terminal_id={terminal} pid={pid}, directory and bound SFTP on one OpenSSH connection; close reclaims both")


def isolated_app(app, root):
    copy = root / "M10-06 Fixture.app"
    shutil.copytree(app, copy, symlinks=True)
    info = copy / "Contents/Info.plist"
    plist = plistlib.loads(info.read_bytes())
    plist["CFBundleIdentifier"] = f"org.agent2ssh.native.m1006-{uuid.uuid4().hex}"
    info.write_bytes(plistlib.dumps(plist))
    subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", copy], check=True, timeout=35)
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", copy], check=True, timeout=35)
    return copy


def seed_audit(service, root):
    result = service.request("/exec", {"host": "poc", "command": AUDIT_COMMAND})
    assert result["exit_code"] == 0 and (root / "audit-runs").read_text().splitlines() == ["A2S_M10_AUDIT"]
    return next(row["id"] for row in service.request("/audit?host=poc&limit=50") if row["command"] == AUDIT_COMMAND)


def drive_app(service, sshd, ssh_log, root, app, stack, peer, language):
    pool = stack.enter_context(ThreadPoolExecutor(max_workers=1))
    audit_id = seed_audit(service, root)
    approval_id = start_approval(service, pool, stack)
    initial = accepted(ssh_log)
    driver = root / "m10-06-ui"
    subprocess.run(["swiftc", HERE / "m10-06-ui.swift", "-o", driver], check=True, timeout=60)
    log = stack.enter_context((root / "app.log").open("w"))
    (service.profile / "native-lifecycle.json").write_text('{"keepRunning":true,"showStatusItem":false}')
    process = subprocess.Popen([app / "Contents/MacOS/Agent2SSHNative", "-AppleLanguages", f"({language})"],
                               env=service.env | {"AGENT2SSH_NATIVE_CLI": str(app / "Contents/Helpers/agent2ssh")},
                               cwd=root, stdout=log, stderr=log)
    stack.callback(release, process)

    def stage(name, detail="-"):
        subprocess.run([driver, str(process.pid), name, detail], check=True, timeout=75)

    stage("approval-open", approval_id)
    terminal = active_terminal(service)
    wait_for("quick shell PID", (root / "pid-before").exists)
    pid = (root / "pid-before").read_text().strip()
    assert service.pending()["id"] == approval_id and not (root / "approval-runs").exists()
    assert attached_files(service, terminal, root) == ["remote-state.txt"]
    assert accepted(ssh_log) == initial + 1
    stage("move")
    wait_for("shell continued after move", (root / "cwd-after").exists)
    assert (root / "pid-after").read_text().strip() == pid
    assert (root / "cwd-after").read_text().strip() == str(root.resolve() / "m10-state")
    assert attached_files(service, terminal, root) == ["remote-state.txt"]
    assert service.terminal_ids() == [terminal] and accepted(ssh_log) == initial + 1
    print(f"PASS approval stays pending; same terminal_id={terminal}, PID={pid}, cwd and one SSH connection after move",
          flush=True)
    stage("close-main")
    wait_for("main tab closes original SSH channel", lambda: connection_is_gone(service, pid))

    stage("audit-cancel", audit_id)
    assert service.terminal_ids() == [] and accepted(ssh_log) == initial + 1
    stage("audit-open", audit_id)
    audit_terminal = active_terminal(service)
    assert audit_terminal != terminal and accepted(ssh_log) == initial + 2
    assert (root / "audit-runs").read_text().splitlines() == ["A2S_M10_AUDIT"]
    stage("audit-insert")
    assert (root / "audit-runs").read_text().splitlines() == ["A2S_M10_AUDIT"], "Audit prefill executed the command"
    stage("close-quick")
    wait_for("quick window releases terminal ID", lambda: not service.terminal_ids())
    print("PASS audit confirmation/cancel, prefill and input-line insert without repeating execution; window close releases ID",
          flush=True)

    stage("approval-open", approval_id)
    switching_terminal = active_terminal(service)
    stage("switch-cancel")
    assert service.terminal_ids() == [switching_terminal]
    stage("switch-confirm")
    wait_for("service switch releases the local quick terminal", lambda: not service.terminal_ids())
    assert service.pending()["id"] == approval_id and not (root / "approval-runs").exists()
    assert accepted(ssh_log) == initial + 3
    assert sshd.poll() is None and peer.process.poll() is None
    print("PASS service switch cancel retains PTY; confirm closes it; approval unchanged", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--evidence", type=Path, help="retain isolated process logs in a fresh directory")
    parser.add_argument("--lock-root", type=Path, help="directory containing the shared foreground ui.lock")
    parser.add_argument("--wait-lock", type=float, default=0)
    parser.add_argument("--language", choices=["en", "zh-Hans"], default="en")
    parser.add_argument("--protocol-only", action="store_true",
                        help="run the loopback PTY baseline without controlling the desktop")
    args = parser.parse_args()
    if not args.protocol_only and args.lock_root is None:
        parser.error("--lock-root is required for the foreground run")
    app = args.app.resolve()
    helpers = app / "Contents/Helpers"
    for executable in (helpers / "agent2ssh", helpers / "agent2ssh-daemon", app / "Contents/MacOS/Agent2SSHNative"):
        if not executable.is_file():
            parser.error(f"Missing candidate executable {executable}")
    if args.evidence:
        args.evidence.mkdir(mode=0o700)
    with tempfile.TemporaryDirectory(prefix="a2s-m1006-", dir="/private/tmp") as directory:
        root = Path(directory)
        try:
            with ExitStack() as stack:
                service, sshd, ssh_log = loopback(stack, root, helpers)
                if args.protocol_only:
                    baseline(service, root, ssh_log)
                    seed_audit(service, root)
                    pool = stack.enter_context(ThreadPoolExecutor(max_workers=1))
                    pending = start_approval(service, pool, stack)
                    assert service.pending()["id"] == pending and not (root / "approval-runs").exists()
                    print("PASS isolated audit row and real pending approval without execution")
                else:
                    peer_root = root / "peer"
                    peer_root.mkdir(mode=0o700)
                    profile = peer_root / "profile"
                    profile.mkdir(mode=0o700)
                    (profile / "hosts.json").write_text('{"hosts":[]}')
                    peer = Service(stack, peer_root, helpers, profile)
                    peer.start()
                    registry = service.profile / "remotes.toml"
                    registry.touch(mode=0o600)
                    registry.write_text(f'[[remotes]]\nalias = "m10-peer"\nurl = "{peer.base}"\ntoken = "{peer.token}"\n')
                    copy = isolated_app(app, root)
                    foreground = runpy.run_path(str(HERE / "m8-04-live.py"))["foreground"]
                    with foreground(args.lock_root, args.wait_lock), ExitStack() as app_stack:
                        drive_app(service, sshd, ssh_log, root, copy, app_stack, peer, args.language)
        finally:
            if args.evidence:
                for name in ("app.log", "daemon.log", "sshd.log", "peer/daemon.log", "pid-before", "pid-after", "cwd-after"):
                    if (root / name).is_file():
                        shutil.copyfile(root / name, args.evidence / name.replace("/", "-"))


if __name__ == "__main__":
    main()
