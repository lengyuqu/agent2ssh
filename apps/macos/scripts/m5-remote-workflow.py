#!/usr/bin/env python3
"""Two isolated daemons with different SSH endpoints under identical aliases.

No Docker, user profile or installed app required. All examples use loopback.
"""
import argparse
import base64
from contextlib import ExitStack, contextmanager
import hashlib
import json
from pathlib import Path
import secrets
import selectors
import shlex
import socket
import socketserver
import subprocess
import tempfile
import threading
import time
import uuid
from urllib.error import HTTPError
from urllib.request import build_opener, HTTPRedirectHandler, ProxyHandler, Request

import websocket  # websocket-client, also used by sftp-smoke.py

from smoke import (
    DEFAULT_APP, fixture_daemon, fixture_environment, make_fixture, release,
    reserve_port, wait_sshd,
)


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def address():
    with reserve_port() as socket:
        return socket.getsockname()[1]


class Endpoint:
    def __init__(self, stack, helpers, root, label):
        self.root = root / label
        self.root.mkdir(mode=0o700)
        self.helpers = helpers
        self.label = label
        self.log = stack.enter_context((self.root / "service.log").open("wb"))
        self.addr = f"127.0.0.1:{address()}"
        self.url = f"http://{self.addr}"
        self.ssh_port = address()
        self.profile, config = make_fixture(self.root, self.ssh_port, extended=True)
        self.env = fixture_environment(self.root, self.profile, self.addr)
        self.env["AGENT2SSH_NATIVE_CLI"] = str(helpers / "agent2ssh")
        self.env["TMPDIR"] = str(self.root)
        self.files = self.root / "files"
        self.files.mkdir(mode=0o700)
        self.payload = b"\0\xff" + label.encode() + bytes(range(256)) * 21
        (self.files / "bytes 远程.bin").write_bytes(self.payload)
        (self.files / "service.txt").write_text(label + "\n")
        (self.files / "sample.sql").write_text("SELECT 1 AS sentence; -- 测试\n" * 3)
        self.expected = self.files / "events"
        subsystem = f"/usr/libexec/sftp-server -d {self.files}"
        with config.open("a") as stream:
            stream.write(f"Subsystem sftp {subsystem}\n")
        (self.root / "fixture-shell").write_text(
            "#!/bin/sh\n"
            f"cd {shlex.quote(str(self.files))} || exit 1\n"
            f"export HOME={shlex.quote(str(self.root / 'home'))} PS1='{label}> '\n"
            'case "$SSH_ORIGINAL_COMMAND" in\n'
            f"  {shlex.quote(subsystem)}) exec {subsystem} ;;\n"
            '  "") ;;\n'
            '  *) exec /bin/sh -c "$SSH_ORIGINAL_COMMAND" ;;\n'
            "esac\n"
            f"printf '\\033]7;file://fixture{self.files}\\007'\n"
            f"echo PTY-{label}\n"
            "exec /bin/sh -i\n"
        )
        log = self.root / "ssh.log"
        with log.open("wb") as output:
            self.ssh = subprocess.Popen(
                ["/usr/sbin/sshd", "-D", "-e", "-f", config],
                env=self.env, stdout=output, stderr=output, start_new_session=True,
            )
        stack.callback(release, self.ssh, True)
        wait_sshd(self.ssh, self.ssh_port, log)
        subprocess.run(
            [helpers / "agent2ssh", "known-hosts", "import", "--path", self.root / "known_hosts"],
            env=self.env, check=True, stdout=self.log, stderr=self.log, timeout=20,
        )
        (self.profile / "execution_limits.toml").write_text(
            "default_host_per_minute = 300\ndefault_source_per_minute = 300\n"
        )
        self._token = secrets.token_hex(32)
        token = self.profile / "daemon.token"
        token.touch(mode=0o600)
        token.write_text(self._token)
        self.stack = stack
        self.opener = build_opener(ProxyHandler({}), NoRedirect())

    def terminal(self, prefix):
        return websocket.create_connection(
            f"ws://{self.addr}{prefix}/terminal?host=poc",
            header={"Authorization": f"Bearer {self._token}"}, timeout=12, suppress_origin=True,
        )

    def register(self, other):
        registry = self.profile / "remotes.toml"
        registry.touch(mode=0o600)
        registry.write_text(
            '[[remotes]]\nalias = "qa-peer"\n'
            f'url = "{other.url}"\ntoken = "{other._token}"\n'
        )

    def start(self):
        self.process = subprocess.Popen(
            [self.helpers / "agent2ssh-daemon"], env=self.env,
            stdout=self.log, stderr=self.log,
        )
        self.stack.callback(release, self.process)
        for _ in range(120):
            if self.process.poll() is not None:
                break
            if fixture_daemon(self.url, self.profile) == self.process.pid:
                self.health = self.request("/health")
                return
            time.sleep(0.05)
        raise RuntimeError(f"Could not verify isolated {self.label} service")

    def request(self, path, body=None, *, status=200):
        assert self.process.poll() is None and fixture_daemon(self.url, self.profile) == self.process.pid
        req = Request(self.url + path, data=None if body is None else json.dumps(body).encode(),
                      headers={"Content-Type": "application/json", "Authorization": f"Bearer {self._token}"})
        try:
            response = self.opener.open(req, timeout=30)
        except HTTPError as error:
            response = error
        with response:
            if response.status != status:
                raise AssertionError(f"{path}: HTTP {response.status}, expected {status}")
            return json.load(response)

    def markers(self):
        return self.expected.read_text().splitlines() if self.expected.exists() else []


@contextmanager
def isolated_pair(helpers):
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="a5-") as directory, ExitStack() as stack:
        root = Path(directory)
        peer = Endpoint(stack, helpers, root, "peer")
        peer.start()
        local = Endpoint(stack, helpers, root, "local")
        local.register(peer)
        local.start()
        assert peer.health["instance_id"] != local.health["instance_id"]
        yield local, peer


def verify_pair(local, peer):
    for endpoint in [local, peer]:
        hosts = endpoint.request("/hosts")
        assert next(h for h in hosts if h["name"] == "poc")["port"] == endpoint.ssh_port
        response = endpoint.request("/sftp/read", {
            "host": "poc", "path": str(endpoint.files / "bytes 远程.bin"),
        })
        assert base64.b64decode(response["content_base64"], validate=True) == endpoint.payload
        assert response["sha256"] == hashlib.sha256(endpoint.payload).hexdigest()
    print("PASS isolated profiles, two poc routes and distinct binary SFTP payloads")


def workflow(local, peer):
    reply = subprocess.run(
        [local.helpers / "agent2ssh", "daemon", "registry", "list"],
        env=local.env, check=True, capture_output=True, timeout=10,
    )
    registry = json.loads(reply.stdout)["snapshot"]["revision"]
    registration = {"alias": "qa-peer", "registry": registry}
    binding = local.request("/remote-workflow/bind", registration)
    assert binding["terminal"] and binding["files"]
    instance = binding["health"]["instance_id"]
    assert instance == peer.health["instance_id"]
    prefix = f"/remote-workflow/qa-peer/{registry}/{instance}"
    assert local.request(prefix + "/health")["instance_id"] == instance
    assert all(host["port"] == peer.ssh_port for host in local.request(prefix + "/hosts"))
    inventory = local.request(prefix + "/access")
    assert inventory["routes"] == binding["routes"]
    routes = {item["host"]: {"profiles": item["profiles"], "proxies": item["proxies"]}
              for item in inventory["routes"]}
    assert all(routes[host]["profiles"][0]["port"] == peer.ssh_port for host in ("poc", "poc-b"))
    print("PASS remote binding and identical aliases resolved on the selected service")

    socket = local.terminal(prefix)
    try:
        hello = json.loads(socket.recv())
        assert hello["type"] == "connected"
        route = prefix + "/sftp/terminal/" + hello["terminal_id"]
        socket.send_binary(b"echo interactive >> events; cat service.txt\r")
        deadline = time.monotonic() + 10
        while not peer.markers() and time.monotonic() < deadline:
            socket.recv()
        assert peer.markers() == ["interactive"] and local.markers() == []
        print("PASS interactive SSH wrote exactly once on the peer")
        path = peer.files / "bytes 远程.bin"
        endpoint = route + "/client-bytes?host=poc"
        result = local.request(endpoint, {"operation": "download", "path": str(path),
                                          "transfer_id": str(uuid.uuid4())})
        assert result["ok"] and result["bytes"] == len(peer.payload)
        assert base64.b64decode(result["content_base64"], validate=True) == peer.payload
        upload = peer.files / "Mac 上传.bin"
        result = local.request(endpoint, {
            "operation": "upload", "path": str(upload), "transfer_id": str(uuid.uuid4()),
            "content_base64": base64.b64encode(local.payload).decode(), "replace": False,
        })
        assert result["ok"] and result["bytes"] == len(local.payload)
        assert upload.read_bytes() == local.payload and not (local.files / upload.name).exists()
        assert path.read_bytes() == peer.payload
        print("PASS binary download and exclusive upload on the terminal attachment")
    finally:
        socket.close(timeout=1)

    local.request(prefix + "/exec-multi", {
        "hosts": ["poc", "poc-b"], "command": "echo batch >> events",
        "expected_routes": [routes["poc"], routes["poc-b"]],
    })
    assert peer.markers() == ["interactive", "batch", "batch"] and not local.markers()
    print("PASS two-host batch dispatched once per alias on the peer")
    task = local.request(prefix + "/tasks", {
        "host": "poc", "command": "echo job >> events; cat service.txt", "request_id": str(uuid.uuid4()),
        "expected_route": routes["poc"],
    })
    task_id = task["task_id"]
    deadline = time.monotonic() + 15
    while not task["finished"] and time.monotonic() < deadline:
        time.sleep(0.15)
        task = local.request(prefix + "/tasks/" + task_id)
    assert task["status"] == "succeeded"
    assert any(item["task_id"] == task_id for item in local.request(prefix + "/tasks")["tasks"])
    assert all(item["task_id"] != task_id for item in local.request("/tasks")["tasks"])
    assert peer.markers() == ["interactive", "batch", "batch", "job"] and not local.markers()
    print("PASS peer task submitted, observed and completed independently")

    def stop_task(command, checkpoint):
        task = local.request(prefix + "/tasks", {
            "host": "poc", "command": command, "request_id": str(uuid.uuid4()),
        })
        route = prefix + "/tasks/" + task["task_id"]
        deadline = time.monotonic() + 6
        while not checkpoint(task) and not task["finished"] and time.monotonic() < deadline:
            time.sleep(0.05)
            task = local.request(route)
        assert checkpoint(task) and not task["finished"], task["status"]
        task = local.request(route + "/stop", {})
        deadline = time.monotonic() + 10
        while not task["finished"] and time.monotonic() < deadline:
            time.sleep(0.1)
            task = local.request(route)
        assert task["finished"] and not local.request("/tasks")["tasks"]
        return task

    waiting = stop_task("echo A2S_POC_STOP >> events", lambda row: row["status"] == "waiting_approval")
    assert waiting["status"] == "cancelled" and not waiting["dispatched"]
    print("PASS stopped pending peer task before dispatch")
    # The transport cannot assert an already-dispatched process has stopped.
    running = stop_task("sleep 6", lambda row: row["dispatched"])
    assert running["status"] == "unknown" and running["outcome_unknown"]
    print("PASS stopped live channel without claiming the remote process was killed")

    # A real restart at the same address must invalidate the original selection.
    release(peer.process)
    peer.start()
    assert instance != peer.health["instance_id"]
    local.request(prefix + "/exec", {"host": "poc", "command": "echo stale >> events"}, status=409)
    rebound = local.request("/remote-workflow/bind", registration)
    assert rebound["health"]["instance_id"] == peer.health["instance_id"]
    (local.profile / "remotes.toml").write_text("# removed test registration\n")
    local.request("/remote-workflow/bind", registration, status=409)
    assert peer.markers() == ["interactive", "batch", "batch", "job"] and not local.markers()
    print("PASS replaced instance and removed registration, no stale or fallback execution")


@contextmanager
def loopback_connect_proxy(peer):
    expected = f"127.0.0.1:{peer.ssh_port}".encode()
    requests = []

    class Handler(socketserver.StreamRequestHandler):
        def handle(self):
            method, target, _ = self.rfile.readline(4096).rstrip().split(b" ", 2)
            if method != b"CONNECT" or target != expected:
                return
            while self.rfile.readline(4096) not in (b"\r\n", b"", b"\n"):
                pass
            requests.append(target)
            with socket.create_connection(("127.0.0.1", peer.ssh_port), timeout=4) as remote:
                remote.settimeout(None)
                self.connection.sendall(b"HTTP/1.1 200 Connection established\r\n\r\n")
                with selectors.DefaultSelector() as ready:
                    ready.register(remote, selectors.EVENT_READ, self.connection)
                    ready.register(self.connection, selectors.EVENT_READ, remote)
                    while True:
                        for event, _ in ready.select():
                            content = event.fileobj.recv(65536)
                            if not content:
                                return
                            event.data.sendall(content)

    with socketserver.ThreadingTCPServer(("127.0.0.1", 0), Handler) as server:
        server.daemon_threads = True
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            path = peer.profile / "hosts.json"
            config = json.loads(path.read_text())
            host = next(host for host in config["hosts"] if host["name"] == "poc-b")
            host["proxy_id"] = "fixture-connect"
            config["proxies"] = [{
                "id": "fixture-connect", "name": "Loopback test proxy",
                "protocol": "http", "host": "127.0.0.1", "port": server.server_address[1],
            }]
            path.write_text(json.dumps(config))
            yield requests
        finally:
            server.shutdown()
            thread.join()


def refuse_stale_proxy_route(local, peer):
    registry = subprocess.run(
        [local.helpers / "agent2ssh", "daemon", "registry", "list"],
        env=local.env, check=True, capture_output=True,
    )
    revision = json.loads(registry.stdout)["snapshot"]["revision"]
    binding = local.request("/remote-workflow/bind", {"alias": "qa-peer", "registry": revision})
    instance = binding["health"]["instance_id"]
    prefix = f"/remote-workflow/qa-peer/{revision}/{instance}"
    route = next(route for route in binding["routes"] if route["host"] == "poc-b")
    assert route["proxies"][0]["name"] == "Loopback test proxy"

    path = peer.profile / "hosts.json"
    current = path.read_text()
    updated = json.loads(current)
    updated["proxies"][0]["port"] += 1
    path.write_text(json.dumps(updated))
    try:
        local.request(prefix + "/tasks/multi", {
            "hosts": ["poc-b"], "command": "echo wrong-route >> events",
            "expected_routes": [{"profiles": route["profiles"], "proxies": route["proxies"]}],
        }, status=409)
        assert not peer.markers(), "A mismatched route reached SSH"
    finally:
        path.write_text(current)
    print("PASS changed remote proxy rejected a stale expectation before SSH dispatch")


def swift_live(helpers):
    with isolated_pair(helpers) as (local, peer), loopback_connect_proxy(peer) as proxied:
        refuse_stale_proxy_route(local, peer)
        env = local.env | {"AGENT2SSH_M5_05_FIXTURE": str(local.root.parent)}
        subprocess.run([
            "swift", "test", "--package-path", str(Path(__file__).resolve().parents[1]),
            "--disable-automatic-resolution", "--jobs", "3",
            "--filter", "RemoteWorkflowLiveTests",
        ], env=env, timeout=600, check=True)
        assert proxied, "Expected the Swift batch to use the registered HTTP proxy"
        print(f"PASS peer SSH via HTTP CONNECT ({len(proxied)} connections)")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=DEFAULT_APP)
    parser.add_argument("--helpers", type=Path, help="Directory containing matching daemon and CLI")
    parser.add_argument("--swift-live", action="store_true",
                        help="Also run the Swift client integration against a second isolated pair")
    args = parser.parse_args()
    helpers = (args.helpers or args.app / "Contents/Helpers").resolve()
    with isolated_pair(helpers) as (local, peer):
        verify_pair(local, peer)
        workflow(local, peer)
    if args.swift_live:
        swift_live(helpers)


if __name__ == "__main__":
    main()
