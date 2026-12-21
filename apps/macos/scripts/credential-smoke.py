#!/usr/bin/env python3
"""Isolated macOS M2 acceptance using real daemon and loopback SSH protocols.

Install paramiko and websocket-client in a virtualenv. Synthetic passwords,
answers and the auto-unlock fixture wrap never leave the temporary directory
or loopback requests.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import json
import logging
import os
from pathlib import Path
import secrets
import socket
import subprocess
import tempfile
import threading
import time
from urllib.error import HTTPError
from urllib.request import Request, urlopen

import paramiko
import websocket

from smoke import DEFAULT_APP, fixture_daemon, make_fixture, release, reserve_port, wait_sshd

logging.getLogger("paramiko").setLevel(logging.CRITICAL)


def until(check, seconds=10):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        result = check()
        if result:
            return result
        time.sleep(0.05)
    raise AssertionError("fixture condition did not become true")


class Challenges(paramiko.ServerInterface):
    def __init__(self, fixture):
        self.fixture = fixture
        self.user = None
        self.stage = 0

    def get_allowed_auths(self, username):
        return "keyboard-interactive"

    def check_auth_interactive(self, username, submethods):
        if username not in self.fixture.passwords:
            return paramiko.AUTH_FAILED
        self.user = username
        return paramiko.InteractiveQuery("SSH fixture", "", (f"Password for {username}:", False))

    def check_auth_interactive_response(self, responses):
        if self.stage == 0:
            self.stage += 1
            if responses != [self.fixture.passwords[self.user]]:
                return paramiko.AUTH_FAILED
            return paramiko.InteractiveQuery(
                "SSH fixture", "", (f"One-time password ({self.user}):", False),
                (f"Backup code ({self.user}):", False),
            )
        expected = self.fixture.answers[self.user]
        return paramiko.AUTH_SUCCESSFUL if responses == expected else paramiko.AUTH_FAILED

    def check_channel_request(self, kind, chanid):
        return paramiko.OPEN_SUCCEEDED if kind == "session" else paramiko.OPEN_FAILED_ADMINISTRATIVELY_PROHIBITED

    def check_channel_exec_request(self, channel, command):
        # Exercises the SSH exec channel. The requested command is never run.
        if command != b"printf fixture-ok":
            return False
        def complete():
            channel.sendall(b"fixture-ok")
            channel.send_exit_status(0)
            channel.shutdown_write()
            channel.close()

        # Let Paramiko acknowledge the exec request before closing its channel.
        completion = threading.Timer(0.05, complete)
        completion.daemon = True
        completion.start()
        return True


class Fixture:
    def __init__(self, app):
        self.app = app.resolve()
        self.exit_stack = ExitStack()
        self.passwords = {name: secrets.token_hex(9) for name in ("stored-a", "stored-b", "manual")}
        self.answers = {name: [secrets.token_hex(9), secrets.token_hex(9)] for name in self.passwords}
        self.master = secrets.token_hex(12)
        self.token = secrets.token_hex(24)
        self.scoped = secrets.token_hex(24)

    def __enter__(self):
        try:
            self.setup()
            return self
        except BaseException:
            self.exit_stack.close()
            raise

    def __exit__(self, *args):
        self.exit_stack.close()

    def setup(self):
        self.root = Path(self.exit_stack.enter_context(tempfile.TemporaryDirectory(prefix="a2s-m2-", dir="/private/tmp")))
        with reserve_port() as sshd, reserve_port() as daemon:
            sshd_port = sshd.getsockname()[1]
            self.addr = f"127.0.0.1:{daemon.getsockname()[1]}"
            self.profile, config = make_fixture(self.root, sshd_port)
        server_log = self.exit_stack.enter_context((self.root / "sshd.log").open("wb"))
        sshd = subprocess.Popen(["/usr/sbin/sshd", "-D", "-e", "-f", config],
                                stdin=subprocess.DEVNULL, stdout=server_log, stderr=server_log,
                                start_new_session=True)
        self.exit_stack.callback(release, sshd, True)
        wait_sshd(sshd, sshd_port, self.root / "sshd.log")

        server = self.exit_stack.enter_context(socket.socket())
        server.bind(("127.0.0.1", 0))
        server.listen()
        self.ssh_port = server.getsockname()[1]
        key = paramiko.RSAKey.generate(2048)

        def serve(sock):
            with paramiko.Transport(sock) as transport:
                transport.add_server_key(key)
                transport.start_server(server=Challenges(self))
                channel = transport.accept(35)
                if channel:
                    while transport.is_active() and not channel.closed:
                        time.sleep(0.05)

        def accept():
            while True:
                try:
                    sock, _ = server.accept()
                except OSError:
                    return
                threading.Thread(target=serve, args=(sock,), daemon=True).start()

        threading.Thread(target=accept, daemon=True).start()
        self.config = json.loads((self.profile / "hosts.json").read_text())
        self.config["hosts"] += [
            dict(name=name, host="127.0.0.1", port=self.ssh_port, user=name,
                 **({"password": self.passwords[name]} if name.startswith("stored-") else {}))
            for name in self.passwords
        ]
        self.hosts = self.profile / "hosts.json"
        self.hosts.write_text(json.dumps(self.config))
        (self.profile / "daemon.token").write_text(self.token)
        (self.profile / "daemon_tokens.toml").write_text(f"""
[[tokens]]
name = "credential-smoke"
token = "{self.scoped}"

[tokens.scope]
allowed_hosts = ["*"]
allowed_commands = ["*"]
""")
        home = self.root / "home"
        home.mkdir()
        stub_bin = self.root / "bin"
        stub_bin.mkdir()
        # The Rust macOS autounlock shim uses "security" through PATH.
        # This substitute has no system-security fallback. It recognizes only
        # the exact autounlock commands and stores the synthetic wrap locally.
        stub = stub_bin / "security"
        stub.write_text("""#!/bin/sh
set -eu
umask 077
case "$#" in 5|6|8) ;; *) exit 1 ;; esac
[ "$2" = "-a" ] && [ "$3" = "agent2ssh" ] &&
    [ "$4" = "-s" ] || exit 1
case "$5" in "agent2ssh autounlock"|"agent2ssh autounlock-"*) ;; *) exit 1 ;; esac
case "$1:$#" in
    add-generic-password:8)
        [ "$6" = "-w" ] && [ "$8" = "-U" ] || exit 1
        printf '%s' "$7" > "$A2S_FIXTURE_WRAP-$5"
        printf '%s\n' store >> "$A2S_FIXTURE_WRAP.log"
        ;;
    find-generic-password:6)
        [ "$6" = "-w" ] || exit 1
        printf '%s\n' load >> "$A2S_FIXTURE_WRAP.log"
        /bin/cat "$A2S_FIXTURE_WRAP-$5"
        ;;
    delete-generic-password:5)
        /bin/rm -f "$A2S_FIXTURE_WRAP-$5"
        printf '%s\n' clear >> "$A2S_FIXTURE_WRAP.log"
        ;;
    *) exit 1 ;;
esac
""")
        stub.chmod(0o700)
        self.env = {
            "HOME": str(home), "PATH": f"{stub_bin}:/usr/bin:/bin:/usr/sbin:/sbin",
            "A2S_FIXTURE_WRAP": str(self.root / "wrap"),
            "AGENT2SSH_CONFIG_DIR": str(self.profile), "AGENT2SSH_DAEMON_ADDR": self.addr,
            "AGENT2SSH_AUTO_UNLOCK": "0", "AGENT2SSH_LOG": "warn",
        }

    def start(self, auto_unlock=False):
        log = self.exit_stack.enter_context((self.root / "daemon.log").open("ab"))
        binary = self.app / "Contents" / "Helpers" / "agent2ssh-daemon"
        env = self.env | {"AGENT2SSH_AUTO_UNLOCK": str(int(auto_unlock))}
        process = subprocess.Popen([binary], env=env, stdin=subprocess.DEVNULL, stdout=log, stderr=log)
        self.exit_stack.callback(release, process)
        until(lambda: process.poll() is None and fixture_daemon(f"http://{self.addr}", self.profile) == process.pid)
        self.automatic = auto_unlock
        self.daemon = process
        return process.pid

    def stop(self):
        release(self.daemon)
        assert self.daemon.poll() is not None

    def request(self, path, body=None, auth="admin", expected=200):
        token = {"admin": self.token, "scoped": self.scoped, "none": None}[auth]
        headers = {"Authorization": f"Bearer {token}"} if token else {}
        payload = None
        if body is not None:
            headers["Content-Type"] = "application/json"
            payload = json.dumps(body).encode()
        try:
            response = urlopen(Request(f"http://{self.addr}{path}", data=payload, headers=headers), timeout=45)
        except HTTPError as error:
            response = error
        with response:
            result = json.load(response)
            if response.status != expected:
                detail = result.get("error", "") if isinstance(result, dict) else ""
                synthetic = [self.master, self.token, self.scoped, *self.passwords.values(),
                             *(value for pair in self.answers.values() for value in pair)]
                for value in synthetic:
                    detail = detail.replace(value, "[fixture value]")
                raise AssertionError(f"{path}: HTTP {response.status}, expected {expected}: {detail}")
            return result

    def unlock(self, intent, password, expected=200, auth="admin"):
        return self.request("/secrets/unlock", dict(intent=intent, password=password),
                            expected=expected, auth=auth)

    def status(self, initialized, unlocked):
        expected = dict(initialized=initialized, unlocked=unlocked)
        if self.automatic:
            expected["automatic"] = True
        assert self.request("/secrets/status") == expected

    def exec(self, user, seconds=15, expected=200):
        body = dict(host=user, command="printf fixture-ok", timeout_secs=seconds)
        return self.request("/exec", body, expected=expected)

    def pending(self):
        snapshot = self.request("/prompts/pending")
        assert snapshot["count"] == len(snapshot["pending"])
        return {prompt["prompt_text"]: prompt["nonce"] for prompt in snapshot["pending"]}

    def respond(self, nonce, answer, expected=200):
        return self.request("/prompts/respond", dict(nonce=nonce, answer=answer), expected=expected)

    def pty(self):
        terminal = websocket.create_connection(
            f"ws://{self.addr}/terminal?host=poc", header={"Authorization": f"Bearer {self.token}"}, timeout=8,
        )
        self.exit_stack.callback(terminal.close)
        first = json.loads(terminal.recv())
        assert first["type"] == "connected"
        return terminal

    @staticmethod
    def pty_check(terminal):
        marker = secrets.token_hex(6)
        terminal.send_binary(f"printf 'CHECK_%s:%s\\n' '{marker}' \"$$\"\r".encode())
        content = bytearray()
        while f"CHECK_{marker}:".encode() not in content:
            data = terminal.recv()
            assert isinstance(data, bytes) and data
            content.extend(data)
        import re
        return until_pid(terminal, content, re.compile(fr"CHECK_{marker}:(\d+)\r?\n".encode()))


def until_pid(terminal, content, pattern):
    while not (match := pattern.search(content)):
        block = terminal.recv()
        assert isinstance(block, bytes) and block
        content.extend(block)
    return match.group(1)


def run(app):
    with Fixture(app) as fixture, ThreadPoolExecutor(max_workers=4) as pool:
        pid = fixture.start()
        assert "secrets.unlock" in fixture.request("/health", auth="none")["capabilities"]
        fixture.status(False, False)
        saved_hosts = fixture.hosts.read_bytes()
        for auth, status in (("none", 401), ("scoped", 403)):
            fixture.request("/secrets/status", expected=status, auth=auth)
            fixture.unlock("initialize", fixture.master, expected=status, auth=auth)
        assert "not been initialized" in fixture.unlock("unlock", fixture.master, expected=409)["error"]
        assert "must not be empty" in fixture.unlock("initialize", "", expected=400)["error"]
        assert not (fixture.profile / "secrets.enc").exists()
        assert fixture.hosts.read_bytes() == saved_hosts
        print("PASS discovery, status, admin gate, and absent-store unlock conflict")

        terminal = fixture.pty()
        shell_pid = fixture.pty_check(terminal)
        raced = [pool.submit(fixture.unlock, "initialize", fixture.master) for _ in range(2)]
        winners, conflicts = 0, 0
        for future in raced:
            try:
                assert future.result()["unlocked"]
                winners += 1
            except AssertionError as error:
                assert "HTTP 409" in str(error)
                conflicts += 1
        assert (winners, conflicts) == (1, 1)
        fixture.status(True, True)
        assert fixture.request("/health")["pid"] == pid
        assert fixture.pty_check(terminal) == shell_pid
        assert all(password.encode() not in fixture.hosts.read_bytes() for password in fixture.passwords.values())
        terminal.close()
        print("PASS concurrent initialization performed once, plaintext migration and same live PTY")

        fixture.stop()
        fixture.start(auto_unlock=True)
        fixture.status(True, False)
        terminal = fixture.pty()
        shell_pid = fixture.pty_check(terminal)
        fixture.request("/hosts")
        before = fixture.hosts.read_bytes()
        locked_error = fixture.exec("stored-a", expected=400)
        assert "unresolved app-managed secret reference" in locked_error["error"]
        assert "supplied master password" in fixture.unlock("unlock", secrets.token_hex(12), expected=400)["error"]
        fixture.status(True, False)
        assert "already initialized" in fixture.unlock("initialize", fixture.master, expected=409)["error"]
        assert fixture.unlock("unlock", fixture.master)["unlocked"]
        fixture.status(True, True)
        assert before == fixture.hosts.read_bytes()
        assert fixture.pty_check(terminal) == shell_pid

        operations = [pool.submit(fixture.exec, name) for name in ("stored-a", "stored-b")]
        def four_prompts():
            items = fixture.pending()
            return items if len(items) == 4 else None
        prompts = until(four_prompts)
        for name in ("stored-b", "stored-a"):
            otp, backup = fixture.answers[name]
            fixture.respond(prompts[f"Backup code ({name}):"], backup)
            nonce = prompts[f"One-time password ({name}):"]
            fixture.respond(nonce, otp)
            assert "stale prompt nonce" in fixture.respond(nonce, otp, expected=404)["error"]
        for operation in operations:
            result = operation.result()
            assert result["exit_code"] == 0 and result["stdout"] == "fixture-ok"
        assert not fixture.pending()
        print("PASS warmed locked host cache refresh, same PTY, two concurrent multi-question SSH authentications")

        manual = pool.submit(fixture.exec, "manual")
        prompts = until(fixture.pending)
        fixture.respond(prompts["Password for manual:"], fixture.passwords["manual"])
        def manual_round():
            prompts = fixture.pending()
            return prompts if len(prompts) == 2 else None
        prompts = until(manual_round)
        otp, backup = fixture.answers["manual"]
        fixture.respond(prompts["Backup code (manual):"], backup)
        fixture.respond(prompts["One-time password (manual):"], otp)
        assert manual.result()["exit_code"] == 0

        abandoned = pool.submit(fixture.exec, "stored-a", 3, 400)
        nonce = until(fixture.pending)["One-time password (stored-a):"]
        assert "timed out" in abandoned.result()["error"]
        assert not fixture.pending()
        fixture.respond(nonce, fixture.answers["stored-a"][0], expected=404)
        print("PASS manual SSH password followed by OTP, timeout cleanup and stale reply")

        terminal.close()
        fixture.stop()
        fixture.start(auto_unlock=True)
        fixture.status(True, True)
        assert "load" in (fixture.root / "wrap.log").read_text().splitlines()
        fixture.stop()
        fixture.start()
        fixture.status(True, False)
        # A migration failure must preserve a successful unlock and expose a warning.
        fixture.hosts.write_text("{broken json")
        warning = fixture.unlock("unlock", fixture.master)["migration_warning"]
        assert "migration" in warning
        fixture.status(True, True)
        assert fixture.hosts.read_text() == "{broken json"
        print("PASS restart auto-unlock enabled and disabled with isolated OS-store substitute, migration warning")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=DEFAULT_APP)
    run(parser.parse_args().app)
