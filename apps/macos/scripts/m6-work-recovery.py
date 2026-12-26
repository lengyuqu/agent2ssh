#!/usr/bin/env python3
"""SIGKILL and reopen the native work recovery client, with real loopback daemon traffic."""
import argparse
from contextlib import ExitStack
import json
import os
from pathlib import Path
import select
import signal
import socket
from socketserver import StreamRequestHandler, ThreadingTCPServer
import subprocess
import tempfile
import threading
import time

from smoke import PROJECT, fixture_daemon, fixture_environment, release, reserve_port


class CountedRequest(StreamRequestHandler):
    def handle(self):
        self.connection.settimeout(5)
        request = self.rfile.readline()
        parts = request.split()
        if len(parts) != 3:
            return
        self.server.requests.append(tuple(parts[:2]))
        headers = []
        length = 0
        while line := self.rfile.readline():
            if line == b"\r\n":
                break
            field, _, value = line.partition(b":")
            if field.lower() == b"content-length":
                length = int(value)
            if field.lower() != b"connection":
                headers.append(line)
        with socket.create_connection(("127.0.0.1", self.server.backend), timeout=5) as upstream:
            upstream.sendall(request + b"".join(headers) + b"Connection: close\r\n\r\n" + self.rfile.read(length))
            while True:
                ready, _, _ = select.select([upstream, self.connection], [], [], 1)
                if self.connection in ready:
                    # No request pipelining is needed by this fixture. EOF
                    # also releases the daemon's live SSE streaming connection.
                    return
                if upstream in ready:
                    response = upstream.recv(65536)
                    if not response:
                        return
                    try:
                        self.connection.sendall(response)
                    except OSError:
                        return


class Relay(ThreadingTCPServer):
    daemon_threads = True

    def __init__(self, backend):
        super().__init__(("127.0.0.1", 0), CountedRequest)
        self.backend = backend
        self.requests = []


def descendant(pid, ancestor):
    while pid > 1:
        parent = subprocess.check_output(["/bin/ps", "-o", "ppid=", "-p", str(pid)], text=True)
        pid = int(parent)
        if pid == ancestor:
            return True
    return False


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--helpers", type=Path, required=True, help="directory of existing CLI and daemon binaries")
    parser.add_argument("--build-system", default="native")
    args = parser.parse_args()
    helpers = args.helpers.resolve()

    with ExitStack() as stack:
        root = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="a2s-m606-", dir="/private/tmp")))
        profile = root / "profile"
        profile.mkdir(mode=0o700)
        ssh = stack.enter_context(reserve_port())
        ssh.listen()
        with reserve_port() as reserved:
            daemon_port = reserved.getsockname()[1]
        addr = f"127.0.0.1:{daemon_port}"
        env = fixture_environment(root, profile, addr)
        env["AGENT2SSH_NATIVE_CLI"] = str(helpers / "agent2ssh")
        (profile / "hosts.json").write_text(json.dumps({"schema_version": 1, "hosts": [
            {"name": "recovery-target", "host": "127.0.0.1", "port": ssh.getsockname()[1], "user": "probe"}
        ]}))
        log = stack.enter_context((root / "daemon.log").open("w"))
        daemon = subprocess.Popen([helpers / "agent2ssh-daemon"], env=env, stdout=log, stderr=log)
        stack.callback(release, daemon)
        for _ in range(120):
            if fixture_daemon(f"http://{addr}", profile) == daemon.pid:
                break
            if daemon.poll() is not None:
                raise RuntimeError("The isolated daemon exited")
            time.sleep(0.05)
        else:
            raise RuntimeError("The isolated daemon did not become ready")

        relay = stack.enter_context(Relay(daemon_port))
        threading.Thread(target=relay.serve_forever, daemon=True).start()
        stack.callback(relay.shutdown)
        env["AGENT2SSH_DAEMON_ADDR"] = f"127.0.0.1:{relay.server_address[1]}"
        command = ["swift", "test", "--package-path", PROJECT, "--skip-build",
                   "--disable-automatic-resolution", "--jobs", "3",
                   "--build-system", args.build_system, "--filter", "WorkRecoveryProcessTests"]

        seed = subprocess.Popen(command, env=env | {"AGENT2SSH_M606_STAGE": "checkpoint"}, start_new_session=True)
        stack.callback(release, seed, True)
        ready = profile / "m606-kill-pid"
        for _ in range(300):
            if ready.is_file():
                break
            if seed.poll() is not None:
                raise RuntimeError("The checkpoint subprocess exited before SIGKILL preparation")
            time.sleep(0.1)
        else:
            raise RuntimeError("The checkpoint subprocess timed out")
        pid = int(ready.read_text())
        if not descendant(pid, seed.pid):
            raise RuntimeError("The checkpoint worker was not launched by the isolated Swift test runner")
        os.kill(pid, signal.SIGKILL)
        if seed.wait(timeout=15) == 0:
            raise RuntimeError("The checkpoint worker unexpectedly exited successfully")
        print(f"Checkpoint worker {pid} stopped with SIGKILL", flush=True)

        for stage in ("restore", "empty"):
            subprocess.run(command, check=True, timeout=40, env=env | {"AGENT2SSH_M606_STAGE": stage})

        forbidden = [(method, path) for method, path in relay.requests
                     if method not in (b"GET", b"HEAD") or path.split(b"?")[0] == b"/terminal"]
        assert any(path == b"/hosts" for _, path in relay.requests), "No live host requests reached the fixture"
        assert not forbidden, f"Unexpected operations: {forbidden!r}"
        assert not select.select([ssh], [], [], 0)[0], "A restored draft opened an SSH connection"
        assert fixture_daemon(f"http://{addr}", profile) == daemon.pid, "The daemon left its profile or stopped"
        print(f"{len(relay.requests)} read requests, zero writes or terminal upgrades, zero SSH connections")


if __name__ == "__main__":
    main()
