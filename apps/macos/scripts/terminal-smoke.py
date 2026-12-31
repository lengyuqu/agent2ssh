#!/usr/bin/env python3
"""Check raw PTY bytes, approval cards, and audit against real loopback SSH."""
import argparse
from contextlib import contextmanager, ExitStack
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import time
from urllib.error import HTTPError
from urllib.parse import quote
from urllib.request import Request, urlopen

import websocket

from smoke import DEFAULT_APP, fixture_daemon, make_fixture, release, reserve_port, wait_sshd

MARK = "echo A2S_MARK"
CHINESE = MARK + " 中文"
OTHER = "echo A2S_OTHER"
CURSOR_REPORT = b"\x1b[4;7R"
PASTE_START = b"\x1b[200~"
PASTE_END = b"\x1b[201~"
CASES = [
    ("line-approve", "plain", "line", "approve"),
    ("line-reject", "plain", "line", "reject"),
    ("query-then-split-reject", "query", "split", "reject"),
    ("query-then-split-approve", "query", "split", "approve"),
    ("paste-chinese-approve", "plain", "paste", "approve"),
    ("bracket-paste-chinese-reject", "bracket", "paste", "reject"),
    ("bracket-paste-chinese-approve", "bracket", "paste", "approve"),
    ("split-chinese-codepoint-reject", "plain", "utf8split", "reject"),
    ("split-chinese-codepoint-approve", "plain", "utf8split", "approve"),
    ("split-approve", "plain", "split", "approve"),
    ("split-reject", "plain", "split", "reject"),
    ("split-timeout", "plain", "split", "timeout"),
]

# The forced program recognizes fixed synthetic records. The byte file
# independently reports input accepted by the remote PTY.
REMOTE = r'''
import os
from pathlib import Path
import subprocess
import tty

root = Path(__file__).resolve().parent
mode = (root / "mode").read_text()
tty.setraw(0)
if mode == "query":
    os.write(1, b"\x1b[4;7H\x1b[6n")
if mode == "bracket":
    os.write(1, b"\x1b[?2004h")
os.write(1, b"\r\nPOC_READY> ")
query_pending = mode == "query"
line = bytearray()
while byte := os.read(0, 1):
    with (root / "received").open("ab", buffering=0) as record:
        record.write(byte)
    if query_pending:
        if byte == b"R":
            assert line == b"\x1b[4;7", line.hex()
            line.clear()
            query_pending = False
            os.write(1, b"\r\nCPR_RECEIVED> ")
        else:
            line.extend(byte)
        continue
    if byte == b"\x03":
        line.clear()
        continue
    if byte not in (b"\r", b"\n"):
        line.extend(byte)
        continue
    received = bytes(line)
    line.clear()
    if mode == "bracket":
        assert received.startswith(b"\x1b[200~") and received.endswith(b"\x1b[201~")
        received = received[6:-6]
    if mode == "danger-review":
        # Record a synthetic command as data. Never hand it to a shell.
        assert received == b"mkfs.agent2ssh-fixture"
        with (root / "executed").open("ab", buffering=0) as record:
            record.write(received + b"\n")
        os.write(1, b"RUN:fixture\r\n")
        continue
    assert received in (b"echo A2S_MARK", "echo A2S_MARK 中文".encode(), b"echo A2S_OTHER")
    result = subprocess.run(["/bin/sh", "-c", received.decode()], check=True, capture_output=True)
    with (root / "executed").open("ab", buffering=0) as record:
        record.write(result.stdout)
    os.write(1, b"\r\nRUN:" + result.stdout.strip() + b"\r\n")
'''


def until(check, seconds=5):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if value := check():
            return value
        time.sleep(0.025)
    raise AssertionError(f"timed out: {check.__name__}")


def contents(root, name):
    path = root / name
    return path.read_bytes() if path.is_file() else b""


@contextmanager
def fixture(app, mode="plain", remote=REMOTE):
    helpers = app / "Contents/Helpers"
    with tempfile.TemporaryDirectory(prefix="a2s-terminal-", dir="/private/tmp") as directory, ExitStack() as stack:
        root = Path(directory)
        with reserve_port() as ssh, reserve_port() as daemon_port:
            ssh_port = ssh.getsockname()[1]
            addr = f"127.0.0.1:{daemon_port.getsockname()[1]}"
            profile, config = make_fixture(root, ssh_port)
        (root / "mode").write_text(mode)
        (root / "remote.py").write_text(remote)
        (root / "home").mkdir(mode=0o700)
        (root / "bin").mkdir(mode=0o700)
        shim = root / "bin/security"
        shim.write_text("#!/bin/sh\nexit 1\n")
        shim.chmod(0o700)
        shell = root / "fixture-shell"
        shell.write_text("#!/bin/sh\n"
                         f"export HOME={shlex.quote(str(root / 'home'))} LC_ALL=en_US.UTF-8\n"
                         "case ${SSH_ORIGINAL_COMMAND:-} in\n"
                         "  'echo A2S_MARK') exec /bin/sh -c 'echo A2S_MARK' ;;\n"
                         "  '') ;;\n"
                         "  *) exit 1 ;;\n"
                         "esac\n"
                         f"exec {shlex.quote(sys.executable)} -I {root / 'remote.py'}\n")
        configure(root, "ask")
        env = {key: value for key, value in os.environ.items() if not key.startswith("AGENT2SSH_")}
        env.update(HOME=str(root / "home"), AGENT2SSH_CONFIG_DIR=str(profile),
                   AGENT2SSH_DAEMON_ADDR=addr, AGENT2SSH_AUTO_UNLOCK="0",
                   PATH=f"{root / 'bin'}:{os.environ.get('PATH', os.defpath)}")
        for key in ("SSH_AUTH_SOCK", "SSH_AGENT_PID"):
            env.pop(key, None)
        ssh_log = root / "sshd.log"
        with ssh_log.open("w") as output:
            sshd = subprocess.Popen(["/usr/sbin/sshd", "-D", "-e", "-f", config], env=env,
                                    stdout=output, stderr=subprocess.STDOUT, start_new_session=True)
        stack.callback(release, sshd, True)
        wait_sshd(sshd, ssh_port, ssh_log)
        subprocess.run([helpers / "agent2ssh", "known-hosts", "import", "--path", root / "known_hosts"],
                       env=env, check=True, stdout=subprocess.DEVNULL)
        with (root / "daemon.log").open("w") as output:
            daemon = subprocess.Popen([helpers / "agent2ssh-daemon"], env=env,
                                      stdout=output, stderr=subprocess.STDOUT)
        stack.callback(release, daemon)
        base = f"http://{addr}"
        assert until(lambda: fixture_daemon(base, profile)) == daemon.pid
        token = (profile / "daemon.token").read_text().strip()

        def api(path, body=None):
            request = Request(base + path, data=body, headers={
                "Authorization": f"Bearer {token}", "Content-Type": "application/json",
            })
            with urlopen(request, timeout=4) as response:
                return json.load(response)

        yield root, stack, env, daemon, addr, token, api
        assert api("/health")["pid"] == daemon.pid


def configure(root, mode, approval=True):
    path = root / "profile/approval_policies.toml"
    policy = "" if not approval else '''
[[policies]]
name = "Approve every synthetic line"
hosts = ["poc"]
requires_approval = true
ttl_secs = 3
'''
    stage = path.with_suffix(".tmp")
    stage.write_text(f'mode = "{mode}"\n' + policy)
    stage.replace(path)


class Terminal:
    def __init__(self, stack, addr, token, cancel_line=False):
        # Browser-era handshake shape with query token and resize text frame.
        self.ws = websocket.create_connection(f"ws://{addr}/terminal?host=poc&token={quote(token)}",
                                              header=["X-Agent2SSH-Cancel-Line: ctrl-c"] if cancel_line else [],
                                              timeout=2, suppress_origin=True)
        stack.callback(self.ws.close, timeout=0.2)
        self.received = bytearray()
        self.errors = []
        opcode, first = self.ws.recv_data()
        assert opcode == websocket.ABNF.OPCODE_TEXT
        connected = json.loads(first)
        assert connected["type"] == "connected" and connected["terminal_id"]
        assert "recording_id" in connected and connected["host"] == "poc"
        # Short polling begins after the daemon has completed the SSH handshake.
        self.ws.settimeout(0.08)
        self.ws.send('{"type":"resize","cols":80,"rows":24}')
        self.wait_output(b"POC_READY> ")

    def send(self, data):
        self.ws.send_binary(data)

    def pump(self):
        try:
            opcode, payload = self.ws.recv_data()
        except websocket.WebSocketTimeoutException:
            return
        if opcode == websocket.ABNF.OPCODE_BINARY:
            self.received.extend(payload)
        elif opcode == websocket.ABNF.OPCODE_TEXT:
            control = json.loads(payload)
            if control["type"] == "error":
                self.errors.append(control["error"])

    def wait_output(self, marker):
        def received():
            self.pump()
            return marker in self.received
        until(received)


def pending(api, text):
    def request():
        cards = [card for card in api("/approvals") if card["status"] == "pending"]
        if cards:
            assert len(cards) == 1 and cards[0]["command"] == text, cards
            return cards[0]["id"]
        return None
    return until(request)


def respond(api, card, decision):
    assert api(f"/approvals/{card}/{decision}", b"")["ok"]
    try:
        api(f"/approvals/{card}/{decision}", b"")
        raise AssertionError("a repeated decision succeeded")
    except HTTPError as error:
        assert error.code == 400


def audit(api, command, decision, decided_by, delivery=False):
    command = "terminal command " + command if delivery else command

    def entry():
        return next((row for row in api("/audit?host=poc&limit=50")
                     if row["command"] == command and row["decision"] == decision), None)
    row = until(entry)
    assert row["decided_by"] == decided_by
    if delivery:
        assert (row["action"], row["outcome"], row["exit_code"]) == ("terminal_send", "submitted", None)
    return row


def verify_case(app, name, mode, style, decision):
    with fixture(app, mode) as (root, stack, _, _, addr, token, api):
        terminal = Terminal(stack, addr, token)
        cpr = CURSOR_REPORT if mode == "query" else b""
        if cpr:
            assert b"\x1b[6n" in terminal.received
            for part in [cpr[:3], cpr[3:]]:
                terminal.send(part)
            terminal.wait_output(b"CPR_RECEIVED> ")
        text = CHINESE if style in ("paste", "utf8split") else MARK
        command = text.encode()
        if style == "paste":
            prefix = PASTE_START + command + PASTE_END if mode == "bracket" else command
            terminal.send(prefix)
        elif style in ("utf8split", "split"):
            prefix = command
            for byte in command:
                terminal.send(bytes([byte]))
        else:
            prefix = b""
        if cpr + prefix:
            until(lambda: contents(root, "received") == cpr + prefix)
        assert api("/approvals") == []
        terminal.send((command if style == "line" else b"") + b"\r")
        card = pending(api, text)
        assert contents(root, "received") == cpr + prefix
        if decision != "timeout":
            respond(api, card, decision)
        if decision == "approve":
            terminal.wait_output(b"RUN:")
            audit(api, text, "approved", "human", delivery=True)
            final_bytes = cpr + (command if style == "line" else prefix) + b"\r"
            executions = [text.removeprefix("echo ").encode()]
        else:
            def expected_error():
                terminal.pump()
                label = "rejected" if decision == "reject" else "timed out"
                return any(label in error for error in terminal.errors)
            until(expected_error)
            audit(api, text, "rejected" if decision == "reject" else "timed_out",
                  "human" if decision == "reject" else "timeout")
            final_bytes = cpr + prefix
            executions = []
        assert len(api("/approvals")) == 1
        rows = api("/audit?host=poc&limit=50")
        assert sum(row["outcome"] == "submitted" for row in rows) == len(executions)
        assert contents(root, "received") == final_bytes
        assert contents(root, "executed").splitlines() == executions
        print(f"PASS {name}: card={text!r} decision={decision} bytes={final_bytes.hex()} runs={len(executions)}")


def verify_frame_rejection_and_attribution(app):
    with fixture(app) as (root, stack, _, _, addr, token, api):
        terminal = Terminal(stack, addr, token)
        # One frame with an approval, a refusal and a trailing fragment.
        terminal.send(f"{MARK}\r{OTHER}\recho unsent".encode())
        respond(api, pending(api, MARK), "approve")
        respond(api, pending(api, OTHER), "reject")
        audit(api, OTHER, "rejected", "human")
        assert contents(root, "received") == b""
        assert not any(row["outcome"] == "submitted" for row in api("/audit?host=poc&limit=50"))

        for count, (mode, policy) in enumerate([("auto", True), ("full", True), ("ask", False)], start=1):
            configure(root, mode, policy)
            terminal.send(MARK.encode() + b"\r")
            until(lambda: len(contents(root, "executed").splitlines()) == count)
            result = api("/exec", json.dumps({"host": "poc", "command": MARK}).encode())
            assert result["exit_code"] == 0
            until(lambda: sum(row["outcome"] == "submitted" for row in api("/audit?host=poc&limit=50"))
                  == count)
        assert len(api("/approvals")) == 2
        rows = [row for row in api("/audit?host=poc&limit=50") if row["command"].endswith(MARK)]
        assert len(rows) == 6
        assert all((row["decision"], row["decided_by"]) == ("auto_allowed", "rule") for row in rows)
        assert sum(row["outcome"] == "submitted" and row["exit_code"] is None for row in rows) == 3
        assert contents(root, "received") == (MARK.encode() + b"\r") * 3
        assert contents(root, "executed").splitlines() == [b"A2S_MARK"] * 3
        print("PASS rejected multi-line frame submitted nothing and leaked no approval to same-host/same-command WS or exec under auto/full/ask")


def verify_danger_review(app):
    with fixture(app, "danger-review") as (root, stack, _, _, addr, token, api):
        configure(root, "full", approval=False)
        terminal = Terminal(stack, addr, token, cancel_line=True)
        command = b"mkfs.agent2ssh-fixture"
        for decision in ("reject", "approve"):
            terminal.send(command)
            terminal.send(b"\r")
            card = pending(api, command.decode())
            assert not contents(root, "executed")
            respond(api, card, decision)
            if decision == "reject":
                until(lambda: contents(root, "received") == command + b"\x03")
                audit(api, command.decode(), "rejected", "human")
        terminal.wait_output(b"RUN:fixture")
        assert contents(root, "received") == command + b"\x03" + command + b"\r"
        assert contents(root, "executed") == command + b"\n"
        audit(api, command.decode(), "approved", "human", delivery=True)
        print("PASS critical SSH line: reject cleared the prefix, one approval delivered exactly one line")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=DEFAULT_APP)
    parser.add_argument("--case")
    args = parser.parse_args()
    if args.case in (None, "danger-review"):
        verify_danger_review(args.app)
    for row in CASES:
        if args.case is None or args.case == row[0]:
            verify_case(args.app, *row)
    if args.case in (None, "frame-attribution"):
        verify_frame_rejection_and_attribution(args.app)


if __name__ == "__main__":
    main()
