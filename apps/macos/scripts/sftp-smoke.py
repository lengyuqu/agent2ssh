#!/usr/bin/env python3
"""Exercise terminal-bound SFTP against two isolated OpenSSH servers."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
import hashlib
import json
import os
from pathlib import Path
import shlex
import socket
import stat
from socketserver import BaseRequestHandler, ThreadingTCPServer
import subprocess
import tempfile
from threading import Event, Thread
import time
from urllib.error import HTTPError
from urllib.request import Request, urlopen
from uuid import uuid4

import websocket

from smoke import DEFAULT_APP, fixture_daemon, make_fixture, release, reserve_port, wait_sshd


class RelayHandler(BaseRequestHandler):
    def handle(self):
        with socket.create_connection(("127.0.0.1", self.server.target)) as upstream:
            def copy(from_socket, to_socket):
                try:
                    while data := from_socket.recv(16_384):
                        if self.server.slow.is_set():
                            time.sleep(0.004)
                        to_socket.sendall(data)
                except OSError:
                    pass
                finally:
                    try:
                        to_socket.shutdown(socket.SHUT_WR)
                    except OSError:
                        pass

            pending = Thread(target=copy, args=(self.request, upstream), daemon=True)
            pending.start()
            copy(upstream, self.request)
            pending.join(timeout=2)


class Relay(ThreadingTCPServer):
    daemon_threads = True

    def __init__(self, target):
        super().__init__(("127.0.0.1", 0), RelayHandler)
        self.target = target
        self.slow = Event()
        self.count = 0

    def get_request(self):
        self.count += 1
        return super().get_request()


def wait(check, name, timeout=8):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if ready := check():
            return ready
        time.sleep(0.04)
    raise AssertionError(f"timed out: {name}")


MATRIX_LIMITS = "default_source_per_minute = 100\ndefault_host_per_minute = 100\n"


@contextmanager
def fixture(app, slow=False, rate_limits=MATRIX_LIMITS):
    with tempfile.TemporaryDirectory(prefix="a2sf-", dir="/private/tmp") as scratch, ExitStack() as stack:
        root = Path(scratch)
        home = root / "home"
        home.mkdir(mode=0o700)
        shims = root / "bin"
        shims.mkdir(mode=0o700)
        security = shims / "security"
        security.write_text("#!/bin/sh\nexit 1\n")
        security.chmod(0o700)
        tmp = root / "tmp"
        tmp.mkdir(mode=0o700)
        env = {k: v for k, v in os.environ.items() if not k.startswith(("AGENT2SSH_", "SSH_"))}
        env.update(HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(tmp),
                   AGENT2SSH_AUTO_UNLOCK="0", PATH=f"{shims}:{env.get('PATH', os.defpath)}")
        with reserve_port() as daemon_socket:
            addr = f"127.0.0.1:{daemon_socket.getsockname()[1]}"
        env["AGENT2SSH_DAEMON_ADDR"] = addr
        hosts, relays = [], []
        log_path = root / "fixture.log"
        log = stack.enter_context(log_path.open("wb"))
        for suffix in ("a", "b"):
            directory = root / suffix
            directory.mkdir()
            with reserve_port() as ssh_socket:
                port = ssh_socket.getsockname()[1]
                profile, config = make_fixture(directory, port)
            endpoint = directory / "remote"
            endpoint.mkdir()
            (endpoint / "空 目录").mkdir()
            (endpoint / f"fixture-{suffix}.txt").write_text(f"target-{suffix}\n")
            with config.open("a") as fd:
                fd.write(f"Subsystem sftp /usr/libexec/sftp-server -d {endpoint}\n")
            reject_permissions = "-P fsetstat" if suffix == "b" else ""
            shell = directory / "fixture-shell"
            shell.write_text(
                "#!/bin/sh\n"
                f"cd {shlex.quote(str(endpoint))} || exit 1\n"
                f"export HOME={shlex.quote(str(home))} PS1='fixture-{suffix}> '\n"
                'if [ -n "${SSH_ORIGINAL_COMMAND:-}" ]; then\n'
                f"  exec /usr/libexec/sftp-server -d {endpoint} {reject_permissions}\n"
                "fi\n"
                f"printf '\\033]7;file://fixture/{str(endpoint).lstrip('/')}\\007'\n"
                f"printf 'PTY-{suffix} %s\\r\\n' \"$$\"\n"
                "exec /bin/sh -i\n"
            )
            server = subprocess.Popen(["/usr/sbin/sshd", "-D", "-e", "-f", config],
                                      stdout=log, stderr=log, start_new_session=True, env=env)
            stack.callback(release, server, True)
            wait_sshd(server, port, log_path)
            relay = stack.enter_context(Relay(port))
            Thread(target=relay.serve_forever, daemon=True).start()
            stack.callback(relay.shutdown)
            if slow:
                relay.slow.set()
            relays.append(relay)
            host = json.loads((profile / "hosts.json").read_text())["hosts"][0]
            hosts.append(host | {"name": suffix, "port": relay.server_address[1]})
        profile = root / "profile"
        profile.mkdir(mode=0o700)
        (profile / "hosts.json").write_text(json.dumps({"schema_version": 1, "hosts": hosts}))
        # This fixture issues more than twenty operations in one minute.
        # Keep rate limiting enabled and give it a budget for the full matrix.
        if rate_limits is not None:
            (profile / "execution_limits.toml").write_text(rate_limits)
        env["AGENT2SSH_CONFIG_DIR"] = str(profile)
        daemon_path = app / "Contents" / "Helpers" / "agent2ssh-daemon"
        def launch_daemon():
            daemon = subprocess.Popen([daemon_path], env=env, stdout=log, stderr=log)
            stack.callback(release, daemon)
            wait(lambda: fixture_daemon(f"http://{addr}", profile) == daemon.pid, "daemon")
            return daemon
        daemon = launch_daemon()

        def request(path, payload=None):
            data = None if payload is None else json.dumps(payload).encode()
            token = (profile / "daemon.token").read_text().strip()
            req = Request(f"http://{addr}{path}", data=data, headers={
                "Authorization": f"Bearer {token}", "Content-Type": "application/json",
            })
            with urlopen(req, timeout=90) as response:
                return json.load(response)

        yield root, env, addr, daemon, launch_daemon, request, relays


class Terminal:
    def __init__(self, addr, profile, host):
        token = (Path(profile) / "daemon.token").read_text().strip()
        self.ws = websocket.create_connection(f"ws://{addr}/terminal?host={host}",
                                             header={"Authorization": f"Bearer {token}"},
                                             timeout=4, suppress_origin=True)
        connected = json.loads(self.ws.recv())
        assert connected["type"] == "connected", connected
        self.route = "/sftp/terminal/" + connected["terminal_id"]
        self.output = b""
        self.expect(f"PTY-{host}".encode())

    def expect(self, marker):
        deadline = time.monotonic() + 4
        while marker not in self.output and time.monotonic() < deadline:
            value = self.ws.recv()
            if isinstance(value, bytes):
                self.output += value
        assert marker in self.output

    def close(self):
        self.ws.close(timeout=0.2)


def assert_status(status, callback, contains=None):
    try:
        callback()
    except HTTPError as error:
        assert error.code == status, (error.code, error.read().decode())
        if contains:
            assert contains in error.read().decode()
    else:
        raise AssertionError(f"expected HTTP {status}")


def run(app):
    with fixture(app) as (root, env, addr, daemon, restart, request, relays), ExitStack() as stack:
        def open_tab(host):
            tab = Terminal(addr, env["AGENT2SSH_CONFIG_DIR"], host)
            stack.callback(tab.close)
            return tab
        one, two, other = open_tab("a"), open_tab("a"), open_tab("b")

        def operate(tab, operation, path=".", **fields):
            return request(tab.route, {"operation": operation, "path": str(path), **fields})

        a, b = root / "a/remote", root / "b/remote"
        for tab, directory, suffix in [(one, a, "a"), (two, a, "a"), (other, b, "b")]:
            listing = operate(tab, "list")
            assert Path(listing["path"]).resolve() == directory.resolve(), listing
            assert {row["name"] for row in listing["entries"]} == {"空 目录", f"fixture-{suffix}.txt"}
        assert [relay.count for relay in relays] == [2, 1], "SFTP must reuse the PTY connections"
        directory = a / "含 空格 目录"
        assert operate(one, "mkdir", directory)["ok"]
        renamed = a / "重命名 -> 目录"
        assert operate(two, "rename", directory, to=str(renamed))["ok"]
        assert renamed.is_dir() and not directory.exists()
        local = root / "home" / "sample"
        local.write_bytes(bytes(range(256)) * 32768)
        destination = renamed / "文件 中文.txt"
        assert operate(one, "upload", destination, local_path=str(local), transfer_id=str(uuid4()))["bytes"] == local.stat().st_size
        def hash_file(path):
            return hashlib.sha256(path.read_bytes()).hexdigest()
        assert hash_file(destination) == hash_file(local)
        download = root / "home" / "download"
        assert operate(two, "download", destination, local_path=str(download), transfer_id=str(uuid4()))["bytes"] == local.stat().st_size
        assert hash_file(download) == hash_file(local)
        print("PASS structured browse, two destinations, shared SSH transport, mkdir, rename and SHA-256", hash_file(local), flush=True)
        assert_status(409, lambda: operate(one, "upload", destination, local_path=str(local), transfer_id=str(uuid4())))
        assert_status(409, lambda: operate(one, "download", destination, local_path=str(download), transfer_id=str(uuid4())))
        assert_status(400, lambda: operate(one, "download", a / "missing", local_path=str(download), transfer_id=str(uuid4()), replace=True))
        assert hash_file(download) == hash_file(local)
        link = a / "symlink"
        link.symlink_to(destination)
        assert_status(409, lambda: operate(one, "upload", link, local_path=str(local), transfer_id=str(uuid4()), replace=True))
        assert link.is_symlink()
        def mode(path):
            return stat.S_IMODE(path.stat().st_mode)

        for before in (0o755, 0o600, 0o1755):
            local.write_bytes(f"replacement {before:o}".encode())
            local.chmod(0o640)
            destination.chmod(before)
            download.chmod(before)
            assert mode(destination) == mode(download) == before
            assert operate(one, "upload", destination, local_path=str(local), transfer_id=str(uuid4()), replace=True)["bytes"] == local.stat().st_size
            assert operate(one, "download", destination, local_path=str(download), transfer_id=str(uuid4()), replace=True)["bytes"] == local.stat().st_size
            assert download.read_bytes() == destination.read_bytes() == local.read_bytes()
            assert mode(destination) == mode(download) == (before & 0o777)

        rejected = b / "fixture-b.txt"
        rejected.chmod(0o755)
        assert_status(400, lambda: operate(other, "upload", rejected, local_path=str(local),
                                          transfer_id=str(uuid4()), replace=True), "destination file permissions")
        assert mode(rejected) == 0o755 and rejected.read_bytes() == b"target-b\n"
        assert not list(b.glob(".agent2ssh-*.part"))
        assert_status(400, lambda: operate(one, "download", a / "missing", local_path=str(download),
                                          transfer_id=str(uuid4()), replace=True))
        assert mode(download) == 0o755 and download.read_bytes() == local.read_bytes()
        original = local.read_bytes()
        download.chmod(0o600)
        print("PASS both directions preserve destination 0755/0600, strip sticky bit, and preserve original after FSETSTAT or source failure", flush=True)

        relays[0].slow.set()
        source = root / "home/big"
        source.write_bytes(os.urandom(24 * 1_048_576))
        with ThreadPoolExecutor() as pool:
            transfer = str(uuid4())
            progress_route = one.route + f"/transfers/{transfer}"
            future = pool.submit(operate, one, "upload", destination, local_path=str(source),
                                 transfer_id=transfer, replace=True)
            def middle():
                if future.done():
                    try:
                        result = future.result()
                    except HTTPError as error:
                        raise AssertionError(f"transfer ended early: HTTP {error.code} {error.read().decode()}") from error
                    raise AssertionError(f"transfer ended before intermediate progress: {result}")
                try:
                    value = request(progress_route)
                    if value["total"] and 0 < value["bytes"] < value["total"]:
                        return value
                except HTTPError as error:
                    if error.code != 404:
                        raise
            snapshot = wait(middle, "intermediate transfer progress")
            stages = list(renamed.glob(".agent2ssh-*.part"))
            assert len(stages) == 1 and mode(stages[0]) == 0o600
            assert operate(other, "list")["entries"]
            assert_status(404, lambda: request(other.route + f"/transfers/{transfer}"))
            assert request(progress_route, {})["ok"]
            assert_status(410, future.result)
            assert mode(destination) == 0o755 and destination.read_bytes() == original
            assert not list(renamed.glob(".agent2ssh-*.part"))
            assert [relay.count for relay in relays] == [2, 1]
            transfer = str(uuid4())
            progress_route = one.route + f"/transfers/{transfer}"
            future = pool.submit(operate, one, "upload", destination, local_path=str(source),
                                 transfer_id=transfer, replace=True)
            wait(middle, "progress before close")
            one.close()
            assert_status(410, future.result)
            assert mode(destination) == 0o755 and destination.read_bytes() == original
            assert not list(renamed.glob(".agent2ssh-*.part"))
            assert_status(404, lambda: operate(one, "mkdir", a / "wrong"))
            remote_source = a / "big-download"
            remote_source.write_bytes(source.read_bytes())
            transfer = str(uuid4())
            progress_route = two.route + f"/transfers/{transfer}"
            future = pool.submit(operate, two, "download", remote_source, local_path=str(download),
                                 transfer_id=transfer, replace=True)
            wait(middle, "download progress before cancel")
            assert request(progress_route, {})["ok"]
            assert_status(410, future.result)
            assert mode(download) == 0o600 and download.read_bytes() == original
            assert not list(download.parent.glob(".agent2ssh-*.part"))
            transfer = str(uuid4())
            progress_route = two.route + f"/transfers/{transfer}"
            future = pool.submit(operate, two, "download", remote_source, local_path=str(download),
                                 transfer_id=transfer, replace=True)
            wait(middle, "download progress before source changed")
            with remote_source.open("r+b") as stream:
                stream.truncate(1)
            assert_status(400, future.result, "changed size")
            assert mode(download) == 0o600 and download.read_bytes() == original
            assert not list(download.parent.glob(".agent2ssh-*.part"))
        for tab in (two, other):
            tab.ws.send_binary(b"echo \"PT\"\"Y_STILL_ALIVE\"\n")
            tab.expect(b"\r\nPTY_STILL_ALIVE")
        print("PASS staged bytes observed, both directions preserve contents and mode after cancel; changed download source and tab close preserve originals; PTYs still alive", snapshot, flush=True)
        relays[0].slow.clear()

        assert operate(two, "remove", link)["ok"]
        assert not link.exists() and destination.is_file()
        with ThreadPoolExecutor() as pool:
            future = pool.submit(operate, two, "remove", renamed, directory=True, recursive=True)
            def card():
                return next((item for item in request("/approvals") if item["status"] == "pending"), None)
            approval = wait(card, "recursive remove approval")
            assert approval["command"].startswith("sftp rm-rf ")
            request(f"/approvals/{approval['id']}/reject", {})
            assert_status(403, future.result)
            assert destination.exists()
            future = pool.submit(operate, two, "remove", renamed, directory=True, recursive=True)
            approval = wait(card, "recursive remove approval on explicit retry")
            request(f"/approvals/{approval['id']}/approve", {})
            assert future.result()["ok"]
            assert not renamed.exists()
        paused = request("/gate/pause", {"reason": "SFTP test"})
        assert paused["mode"] != "running", paused
        assert_status(423, lambda: operate(two, "mkdir", a / "wrong"), "paused")
        assert not (a / "wrong").exists()
        request("/gate/resume", {})
        assert any(row["command"].startswith("sftp rm-rf ") for row in request("/audit?limit=100"))
        config = Path(env["AGENT2SSH_CONFIG_DIR"]) / "hosts.json"
        hosts = json.loads(config.read_text())
        hosts["hosts"][0]["port"] = hosts["hosts"][1]["port"]
        stage = config.with_suffix(".fixture")
        stage.write_text(json.dumps(hosts))
        stage.replace(config)
        assert_status(410, lambda: operate(two, "mkdir", a / "stale"), "settings changed")
        assert not (a / "stale").exists()
        assert not (b / "stale").exists()
        release(daemon)
        restart()
        assert_status(404, lambda: operate(two, "mkdir", a / "restarted"))
        assert not (a / "restarted").exists()
        print("PASS approval reject/approve, pause, audit, stale host and daemon restart", flush=True)


def run_rate_contract(app):
    limits = "window_secs = 2\ndefault_host_per_minute = 1\n"
    with fixture(app, rate_limits=limits) as (root, env, addr, _, _, request, _), ExitStack() as stack:
        tab = Terminal(addr, env["AGENT2SSH_CONFIG_DIR"], "a")
        stack.callback(tab.close)
        directory = root / "a/remote"
        path = directory / "first denied"
        # Reads and writes have independent budgets. The list must not
        # consume the first write, and the next write must not reach sshd.
        assert request(tab.route, {"operation": "list", "path": "."})["entries"]
        allowed = directory / "first allowed"
        assert request(tab.route, {"operation": "mkdir", "path": str(allowed)})["ok"]
        assert allowed.is_dir()
        operation = {"operation": "mkdir", "path": str(path)}
        try:
            request(tab.route, operation)
        except HTTPError as error:
            assert error.code == 429, error.code
            body = json.load(error)
            assert body["sftp_retry_after_secs"] == 2, body
        else:
            raise AssertionError("expected the terminal SFTP rate guard to refuse the write")
        assert not path.exists()
        time.sleep(body["sftp_retry_after_secs"])
        assert request(tab.route, operation)["ok"]
        assert path.is_dir()
        print("PASS independent read/write limits, HTTP 429 before second mkdir and recovery after 2 seconds", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=DEFAULT_APP)
    app = parser.parse_args().app.resolve()
    run(app)
    run_rate_contract(app)
