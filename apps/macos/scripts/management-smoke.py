#!/usr/bin/env python3
"""Exercise M5 against real daemons, real SSH transports and isolated fixtures."""
import argparse
import base64
from collections import Counter
from contextlib import ExitStack
import getpass
import hashlib
import hmac
import json
import logging
import os
from pathlib import Path
import secrets
import socket
import socketserver
import struct
import subprocess
import tempfile
import threading
import time
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen

import paramiko

from smoke import DEFAULT_APP, make_fixture, release, reserve_port, wait_sshd

logging.getLogger("paramiko").setLevel(logging.CRITICAL)


def encode(raw):
    return base64.b64encode(raw).decode()


def exact(stream, size):
    result = stream.read(size)
    if len(result) != size:
        raise EOFError("fixture request was incomplete")
    return result


def relay(left, right):
    def copy(source, target):
        try:
            while block := source.recv(65536):
                target.sendall(block)
        except (EOFError, OSError):
            pass
        finally:
            try:
                target.shutdown(socket.SHUT_WR)
            except (EOFError, OSError):
                pass

    reader = threading.Thread(target=copy, args=(left, right), daemon=True)
    reader.start()
    copy(right, left)
    reader.join(2)


class Listener(socketserver.ThreadingTCPServer):
    daemon_threads = True


class Fixture:
    def __init__(self, root, cleanup, app):
        self.root = root
        self.cleanup = cleanup
        self.app = app
        self.home = root / "home"
        self.home.mkdir()
        bindir = root / "bin"
        bindir.mkdir()
        stub = bindir / "security"
        stub.write_text("""#!/bin/sh
umask 077
case "$1:$#" in
    add-generic-password:8) printf '%s' "$7" > "$FIXTURE_KEYCHAIN-$5";;
    find-generic-password:6) cat "$FIXTURE_KEYCHAIN-$5";;
    delete-generic-password:5) rm -f "$FIXTURE_KEYCHAIN-$5";;
    *) exit 44;;
esac
""")
        stub.chmod(0o700)
        self.env = {name: value for name, value in os.environ.items()
                    if not name.startswith("AGENT2SSH_") and
                    name not in {"SSH_AUTH_SOCK", "SSH_AGENT_PID", "SSH_ASKPASS", "SSH_ASKPASS_REQUIRE"}}
        self.env.update(HOME=str(self.home), CFFIXED_USER_HOME=str(self.home), TMPDIR=str(root),
                        PATH=f"{bindir}:{self.env['PATH']}", AGENT2SSH_AUTO_UNLOCK="0",
                        FIXTURE_KEYCHAIN=str(root / "keychain.stub"))
        self.old, self.new, self.third, self.password, self.replacement = [secrets.token_hex(15) for _ in range(5)]
        self.secret_values = (self.old, self.new, self.third, self.password, self.replacement)
        self.scope_token = secrets.token_hex(24)
        self.counts = Counter()
        with reserve_port() as port:
            self.ssh_port = port.getsockname()[1]
            self.profile, config = make_fixture(root, self.ssh_port)
        (self.profile / "daemon_tokens.toml").write_text(f"""
[[tokens]]
name = "management-fixture"
token = "{self.scope_token}"
[tokens.scope]
allowed_hosts = ["*"]
allowed_commands = ["*"]
""")
        log = root / "sshd.log"
        with log.open("wb") as output:
            sshd = subprocess.Popen(["/usr/sbin/sshd", "-D", "-e", "-f", config], env=self.env,
                                    stdout=output, stderr=output, start_new_session=True)
        cleanup.callback(release, sshd, True)
        wait_sshd(sshd, self.ssh_port, log)
        self.base_host = {"name": "poc", "host": "127.0.0.1", "port": self.ssh_port,
                          "user": getpass.getuser(), "key_path": str(root / "client")}

    def listen(self, handler):
        listener = self.cleanup.enter_context(Listener(("127.0.0.1", 0), handler))
        thread = threading.Thread(target=listener.serve_forever, daemon=True)
        thread.start()
        self.cleanup.callback(listener.shutdown)
        return listener.server_address[1]

    def env_for(self, profile, port):
        return self.env | {"AGENT2SSH_CONFIG_DIR": str(profile), "AGENT2SSH_DAEMON_ADDR": f"127.0.0.1:{port}"}

    def daemon(self, profile=None, app=None, automatic=False):
        profile, app = profile or self.profile, app or self.app
        with reserve_port() as listener:
            port = listener.getsockname()[1]
        env = self.env_for(profile, port)
        if automatic:
            env["AGENT2SSH_AUTO_UNLOCK"] = "1"
        with (self.root / f"daemon-{port}.log").open("wb") as output:
            process = subprocess.Popen([app / "Contents/Helpers/agent2ssh-daemon"], env=env,
                                       stdout=output, stderr=output)
        self.cleanup.callback(release, process)
        daemon = Daemon(f"http://127.0.0.1:{port}", profile, process, self.secret_values)
        for _ in range(200):
            try:
                health = daemon.send("/health", authenticated=False)
                assert health["pid"] == process.pid and Path(health["config_dir"]).resolve() == profile.resolve()
                return daemon
            except URLError:
                if process.poll() is not None:
                    raise AssertionError("isolated daemon exited before readiness")
                time.sleep(.05)
        raise AssertionError("isolated daemon did not become ready")

    def rotate_from_cli(self, profile, old, new):
        cli = self.app / "Contents/Helpers/agent2ssh"
        env = self.env_for(profile, 65534) | {"AGENT2SSH_MASTER_PASSWORD": old, "AGENT2SSH_AUTO_UNLOCK": "1"}
        result = subprocess.run([cli, "secrets", "set-password", "--password", new],
                                env=env, capture_output=True)
        assert result.returncode == 0, "isolated CLI password rotation did not succeed"

    def proxy(self, protocol, credentials):
        fixture = self
        target = ("127.0.0.1", self.ssh_port)

        class Proxy(socketserver.BaseRequestHandler):
            def handle(self):
                self.request.settimeout(8)
                with self.request.makefile("rb") as stream:
                    if protocol == "http":
                        fields = stream.readline().decode().split()
                        assert fields == ["CONNECT", f"{target[0]}:{target[1]}", "HTTP/1.1"]
                        headers = {}
                        while (line := stream.readline().decode().strip()):
                            key, value = line.split(":", 1)
                            headers[key.lower()] = value.strip()
                        accepted = headers.get("proxy-authorization") == (
                            "Basic " + encode(f"fixture:{credentials[protocol]}".encode()))
                        self.request.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n" if accepted
                                             else b"HTTP/1.1 407 Authentication Required\r\n\r\n")
                    else:
                        version, count = exact(stream, 2)
                        assert version == 5 and 2 in exact(stream, count)
                        self.request.sendall(b"\x05\x02")
                        version, size = exact(stream, 2)
                        assert version == 1
                        user = exact(stream, size)
                        password = exact(stream, exact(stream, 1)[0])
                        accepted = user == b"fixture" and password == credentials[protocol].encode()
                        self.request.sendall(b"\x01\x00" if accepted else b"\x01\x01")
                        if accepted:
                            version, command, reserved, family = exact(stream, 4)
                            assert (version, command, reserved) == (5, 1, 0)
                            address = (socket.inet_ntoa(exact(stream, 4)) if family == 1
                                       else exact(stream, exact(stream, 1)[0]).decode())
                            port = struct.unpack("!H", exact(stream, 2))[0]
                            assert (address, port) == target
                            self.request.sendall(b"\x05\x00\x00\x01\x7f\x00\x00\x01\x00\x00")
                    if accepted:
                        fixture.counts[protocol] += 1
                        with socket.create_connection(target, timeout=8) as upstream:
                            relay(self.request, upstream)
                    else:
                        fixture.counts[f"{protocol}_rejected"] += 1
        return self.listen(Proxy)

    def ssh_password_server(self, allow_jump):
        fixture = self
        server_key = paramiko.RSAKey.generate(2048)
        target = ("127.0.0.1", self.ssh_port)

        class Server(paramiko.ServerInterface):
            def get_allowed_auths(self, username):
                return "password"

            def check_auth_password(self, username, password):
                if username == "fixture" and password == fixture.password:
                    return paramiko.AUTH_SUCCESSFUL
                return paramiko.AUTH_FAILED

            def check_channel_direct_tcpip_request(self, chanid, origin, destination):
                if allow_jump and destination == target:
                    fixture.counts["jump"] += 1
                    return paramiko.OPEN_SUCCEEDED
                return paramiko.OPEN_FAILED_ADMINISTRATIVELY_PROHIBITED

            def check_channel_request(self, kind, chanid):
                return paramiko.OPEN_SUCCEEDED if not allow_jump and kind == "session" else paramiko.OPEN_FAILED_ADMINISTRATIVELY_PROHIBITED

            def check_channel_exec_request(self, channel, command):
                if command != b"printf fixture-ok":
                    return False

                def complete():
                    channel.sendall(b"fixture-ok")
                    channel.send_exit_status(0)
                    channel.shutdown_write()
                    try:
                        channel.close()
                    except EOFError:
                        # The client may close its transport after receiving
                        # stdout, exit status and EOF, ahead of our final close.
                        # The client still checks the exact output and status.
                        pass
                worker = threading.Timer(.06, complete)
                worker.daemon = True
                worker.start()
                return True

        class SSH(socketserver.BaseRequestHandler):
            def handle(self):
                with paramiko.Transport(self.request) as transport:
                    transport.add_server_key(server_key)
                    transport.start_server(server=Server())
                    if channel := transport.accept(8):
                        with channel:
                            if allow_jump:
                                with socket.create_connection(target, timeout=8) as upstream:
                                    relay(channel, upstream)
                            else:
                                while transport.is_active() and not channel.closed:
                                    time.sleep(.03)
        return self.listen(SSH), server_key


class Daemon:
    def __init__(self, address, profile, process, secret_values):
        self.address = address
        self.profile = profile
        self.process = process
        self.secret_values = secret_values

    def send(self, path, method="GET", data=None, code=200, reason=None, authenticated=True, token=None):
        request = Request(self.address + path, method=method,
                          data=json.dumps(data).encode() if data is not None else None,
                          headers={"Content-Type": "application/json"})
        if authenticated:
            request.add_header("Authorization", "Bearer " + (
                token or (self.profile / "daemon.token").read_text().strip()))
        try:
            with urlopen(request, timeout=18) as response:
                raw, status = response.read(), response.status
        except HTTPError as error:
            raw, status = error.read(), error.code
        assert all(value.encode() not in raw for value in self.secret_values), "credential exposed"
        assert status == code, (method, path, status, code, raw)
        value = json.loads(raw)
        if reason:
            assert reason.lower() in value["error"].lower(), value
        return value

    def post(self, path, body, code=200, reason=None):
        return self.send(path, "POST", body, code, reason)

    def stop(self):
        release(self.process)

    def unlock(self, value, intent="unlock", code=200):
        return self.post("/secrets/unlock", {"password": value, "intent": intent}, code)

    def write(self, host, alias=None):
        return self.send("/hosts", "PUT", {"intent": "update" if alias else "create",
                                          "original_name": alias, "host": host})

    def exec(self, name, command="printf fixture-ok", code=200):
        result = self.post("/exec", {"host": name, "command": command, "timeout_secs": 8}, code)
        if code == 200:
            assert result["stdout"].strip() == "fixture-ok" and result["exit_code"] == 0, result


def groups_and_proxies(fixture, daemon):
    for ident in ("b", "a"):
        assert daemon.post("/host-groups", {"id": ident, "name": "Same", "color": "#00aa44",
                                            "sort_order": -1})["color"] == "#00AA44"
    assert [group["id"] for group in daemon.send("/host-groups")][:2] == ["a", "b"]
    unauthenticated = daemon.send("/host-groups", "POST", {"id": "x"}, code=401, authenticated=False)
    assert "error" in unauthenticated
    daemon.write(fixture.base_host | {"name": "http-client", "group": "a"})
    daemon.post("/host-groups", {"id": "a", "name": "Renamed", "color": "#ffaa00", "sort_order": 4})
    assert [row["group"] for row in daemon.send("/hosts") if row["name"] == "http-client"] == ["a"]
    daemon.send("/host-groups/default", "DELETE", code=400, reason="default group cannot be deleted")
    assert daemon.send("/host-groups/a", "DELETE") == {"removed": True}
    assert daemon.send("/host-groups/a", "DELETE") == {"removed": False}
    assert [row["group"] for row in daemon.send("/hosts") if row["name"] == "http-client"] == ["default"]
    print("M5a-01 stable tie order a/b, renamed member retained, default refused, cascade verified", flush=True)

    credentials = {"http": fixture.password, "socks5": fixture.password}
    for protocol in credentials:
        settings = {"id": protocol, "name": protocol, "host": "127.0.0.1", "protocol": protocol,
                    "port": fixture.proxy(protocol, credentials), "username": "fixture"}
        assert daemon.post("/proxies", settings | {"password": fixture.password}) == settings
        daemon.write(fixture.base_host | {"name": protocol, "proxy_id": protocol})
        daemon.exec(protocol)
        settings["name"] += "-renamed"
        daemon.post("/proxies", settings)
        daemon.exec(protocol)
        settings["name"] += "-null"
        daemon.post("/proxies", settings | {"password": None})
        daemon.exec(protocol)
        credentials[protocol] = fixture.replacement
        daemon.post("/proxies", settings | {"password": fixture.replacement})
        daemon.exec(protocol)
        daemon.post("/proxies", settings | {"password": ""})
        daemon.exec(protocol, code=400)
        daemon.post("/proxies", settings | {"password": fixture.password})
        credentials[protocol] = fixture.password

    jump_port, _ = fixture.ssh_password_server(True)
    daemon.write({"name": "jump", "host": "127.0.0.1", "port": jump_port, "user": "fixture",
                  "password": fixture.password})
    daemon.write(fixture.base_host | {"name": "jump-target", "jump_host": "jump"})
    daemon.exec("jump-target")
    assert fixture.counts == {"http": 4, "socks5": 4, "jump": 1, "http_rejected": 1, "socks5_rejected": 1}

    daemon.stop()
    daemon = fixture.daemon()
    daemon.send("/proxies/http", "DELETE", code=409, reason="unlock")
    assert daemon.unlock(fixture.old)["unlocked"]
    daemon.exec("http")
    daemon.exec("socks5")
    assert daemon.send("/proxies/http", "DELETE") == {"removed": True}
    snapshot = {row["name"]: row for row in daemon.send("/hosts")}
    # Deleting a proxy leaves the host explicitly unrouteable until the
    # operator selects another route. A missing proxy is not a direct route.
    assert snapshot["http"]["proxy_id"] == "http" and snapshot["socks5"]["proxy_id"] == "socks5"
    daemon.exec("http", code=400)
    daemon.write(snapshot["http"] | {"proxy_id": None}, "http")
    assert "proxy:http" not in json.loads((fixture.profile / "secrets.enc").read_bytes())["entries"]
    daemon.exec("http")
    daemon.exec("socks5")
    assert fixture.counts == {"http": 5, "socks5": 6, "jump": 1, "http_rejected": 1, "socks5_rejected": 1}
    print("M5a-02 HTTP CONNECT=5 SOCKS5=6 jump=1, both clear attempts rejected; direct and locked deletion verified", flush=True)
    return daemon


def permissions(fixture, daemon):
    group = {"id": "scoped", "name": "Scoped", "color": "#64748B", "sort_order": 0}
    proxy = {"id": "scoped", "name": "Scoped", "protocol": "http", "host": "127.0.0.1", "port": 7}
    for method, route, body in [
        ("POST", "/host-groups", group),
        ("DELETE", "/host-groups/scoped", None),
        ("POST", "/proxies", proxy),
        ("DELETE", "/proxies/scoped", None),
        ("DELETE", "/keys/by-name/scoped", None),
        ("POST", "/known-hosts/import", {}),
        ("POST", "/known-hosts/system/forget",
         {"host_name": "127.0.0.1", "expected_path": str(fixture.home / ".ssh/known_hosts")}),
        ("POST", "/secrets/change-password", {"new_password": fixture.new}),
    ]:
        daemon.send(route, method, body, code=401, authenticated=False)
        daemon.send(route, method, body, code=403, token=fixture.scope_token)
    print("All eight M5 methods require the unrestricted admin token.", flush=True)


def keys(fixture, daemon):
    source = fixture.root / "client"
    before = hashlib.sha256(source.read_bytes()).digest()
    copied = daemon.post("/keys/import", {"name": "import", "source_path": str(source)})
    assert daemon.post("/keys/generate", {"name": "generate"})["name"] == "generate"
    managed = Path(copied["private_path"])
    link = fixture.home / "linked"
    link.symlink_to(managed)
    inside = fixture.home / "managed"
    inside.symlink_to(managed.parent)
    daemon.write(fixture.base_host | {"name": "tilde", "key_path": "~/managed/import"})
    daemon.write(fixture.base_host | {"name": "symlink", "key_path": str(link)})
    daemon.exec("tilde")
    daemon.exec("symlink")
    daemon.send("/keys/by-name/import", "DELETE", code=409, reason="symlink, tilde")
    daemon.send("/keys/by-name/import.pub", "DELETE", code=400, reason="cannot end")
    assert managed.exists() and Path(copied["public_path"]).exists()
    for name in ("tilde", "symlink"):
        daemon.write(fixture.base_host | {"name": name}, alias=name)
    assert daemon.send("/keys/by-name/import", "DELETE") == {"removed": True}
    assert not managed.exists() and not Path(copied["public_path"]).exists()
    assert hashlib.sha256(source.read_bytes()).digest() == before
    daemon.send("/keys/by-name/import", "DELETE", code=404, reason="not found")
    (fixture.profile / "keys/generate.pub").unlink()
    assert daemon.send("/keys/by-name/generate", "DELETE") == {"removed": True}
    print("M5b-01 advised refs tilde/symlink, protected .pub, deleted import/generate and preserved external source", flush=True)


def known_hosts(fixture, daemon):
    port = fixture.ssh_port
    # This is the only absolute scope supplied to the confirmed operation.
    directory = fixture.home / ".ssh"
    directory.mkdir()
    path = directory / "known_hosts"
    backup = path.with_suffix(".bak")
    correct = (fixture.root / "server.pub").read_text().split()[:2]
    other = (fixture.root / "client.pub").read_text().split()[:2]
    salt = secrets.token_bytes(20)
    host_field = f"[127.0.0.1]:{port}"
    tag = hmac.digest(salt, host_field.encode(), "sha1")
    public = " ".join(correct)
    original = (f"{host_field},aux.example {public}\n"
                f"{host_field} {' '.join(other)}\n"
                f"127.0.0.1 {public}\n"
                f"|1|{encode(salt)}|{encode(tag)} {public}\n"
                f"@revoked {host_field} {' '.join(other)}\n")
    path.write_text(original)
    request = {"host_name": "127.0.0.1", "port": port, "expected_path": str(path)}
    summary = daemon.post("/known-hosts/import", {"path": str(path)})
    assert summary == {"imported": 2, "skipped": 4, "conflicts": 1}, summary
    daemon.exec("poc")
    daemon.post("/known-hosts/system/forget", request | {"expected_path": str(fixture.root/"known_hosts")},
                code=409, reason="displayed file")
    preview = daemon.post("/known-hosts/system/forget", request)
    assert preview["matching"] == 3 and preview["removed"] == 0
    assert Path(preview["path"]).resolve() == path.resolve()
    assert not backup.exists() and path.read_text() == original
    confirm = request | {"confirm_revision": preview["revision"]}
    daemon.post("/known-hosts/system/forget", confirm | {"port": 22}, code=409, reason="changed")
    path.write_text(original + "# intervening change\n")
    daemon.post("/known-hosts/system/forget", confirm, code=409, reason="changed")
    assert not backup.exists()
    path.write_text(original)
    assert daemon.post("/known-hosts/system/forget", confirm)["removed"] == 3
    assert path.read_text() == f"aux.example {public}\n127.0.0.1 {public}\n@revoked {host_field} {' '.join(other)}\n"
    assert backup.read_bytes() == original.encode()
    path.write_bytes(backup.read_bytes())
    assert path.read_text() == original
    saved = directory / "known_hosts.fixture"
    path.rename(saved)
    path.symlink_to(saved)
    daemon.post("/known-hosts/system/forget", request, code=409, reason="regular file")
    assert saved.read_text() == original
    path.unlink()
    saved.rename(path)
    print("M5b-02 fixture scope export: added 2, skipped 4 incl. conflict; 3 matches removed; other port and alias stayed; .bak byte restoration", flush=True)


def automatic_password(fixture, *, fallback=False):
    profile = fixture.root / ("automatic-fallback" if fallback else "automatic")
    profile.mkdir(mode=0o700)
    port, _ = fixture.ssh_password_server(False)
    daemon = fixture.daemon(profile=profile, automatic=True)
    status = daemon.send("/secrets/status")
    assert status == {"initialized": False, "unlocked": False, "automatic": True}, status
    assert not (profile / "secrets.enc").exists()
    daemon.write({"name": "automatic", "host": "127.0.0.1", "port": port,
                  "user": "fixture", "password": fixture.password})
    daemon.exec("automatic")
    daemon.stop()

    keys = list(profile.glob("secrets-*.key"))
    if fallback:
        assert len(keys) == 1 and keys[0].stat().st_mode & 0o777 == 0o600
    else:
        assert not keys, "expected the isolated OS key store"
    saved = {name: (profile / name).read_bytes() for name in ("hosts.json", "secrets.enc")}
    assert all(fixture.password.encode() not in data for data in saved.values())

    reopened = fixture.daemon(profile=profile, automatic=True)
    reopened.exec("automatic")
    reopened.stop()
    if fallback:
        unavailable = fixture.root / "unavailable-fallback.key"
        keys[0].rename(unavailable)
        missing = fixture.daemon(profile=profile, automatic=True)
        assert missing.send("/secrets/status")["key_missing"]
        missing.send("/hosts", "PUT", {"intent": "create", "host": {
            "name": "blocked-write", "host": "127.0.0.1", "port": port,
            "user": "fixture", "password": fixture.password,
        }}, code=409, reason="unlock the credential store")
        missing.stop()
        assert {name: (profile / name).read_bytes() for name in saved} == saved
        unavailable.rename(keys[0])
        restored = fixture.daemon(profile=profile, automatic=True)
        restored.exec("automatic")
        restored.stop()
        print("PASS private-file fallback, missing-key refusal, and SSH after restoring the original key", flush=True)
    else:
        print("PASS isolated Keychain substitute and password authentication before and after daemon restart", flush=True)


def password_rotation(fixture, daemon, legacy):
    port, _ = fixture.ssh_password_server(False)
    body = {"name": "stored", "host": "127.0.0.1", "port": port,
            "user": "fixture", "password": fixture.password}
    daemon.write(body)
    daemon.exec("stored")
    vault = fixture.profile / "secrets.enc"
    hosts = fixture.profile / "hosts.json"
    old = vault.read_bytes()
    old_hosts = hosts.read_bytes()
    marker = json.loads((fixture.profile / "config_pair_index.json").read_text())["pairs"]
    daemon.post("/secrets/change-password", {"new_password": fixture.new})
    new = vault.read_bytes()
    before, after = map(json.loads, (old, new))
    assert before["generation"] == after["generation"] and before["salt"] != after["salt"]
    assert {k: v["tag"] for k, v in before["entries"].items()} == {k: v["tag"] for k, v in after["entries"].items()}
    daemon.stop()
    fresh = fixture.daemon()
    fresh.unlock(fixture.old, code=400)
    fresh.unlock(fixture.new)
    fresh.exec("stored")
    fixture.rotate_from_cli(fixture.profile, fixture.new, fixture.third)
    rotated = vault.read_bytes()
    assert fresh.send("/secrets/status") == {"initialized": True, "unlocked": False}
    fresh.exec("stored", code=400)
    fresh.send("/hosts", "PUT", {"intent": "update", "original_name": "stored",
                                 "host": body | {"password": fixture.replacement}}, code=409, reason="unlock")
    assert vault.read_bytes() == rotated and hosts.read_bytes() == old_hosts
    fresh.stop()
    wrapped = fixture.daemon(automatic=True)
    assert wrapped.send("/secrets/status")["unlocked"]
    wrapped.exec("stored")
    wrapped.stop()
    cli = fixture.app / "Contents/Helpers/agent2ssh"
    result = subprocess.run([cli, "config-repair", "--restore-pair", str(len(marker)-1), "--confirm"],
                            env=fixture.env_for(fixture.profile, 65534), capture_output=True)
    assert result.returncode == 0, result.stderr
    assert vault.read_bytes() == old and hosts.read_bytes() == old_hosts
    restored = fixture.daemon()
    restored.unlock(fixture.new, code=400)
    restored.unlock(fixture.old)
    restored.exec("stored")
    restored.stop()
    print(f"M5c-01 changed salt, stable generation {after['generation']} and tags; stale writes refused; fresh and wrapped SSH; paired restore SSH", flush=True)

    for version in ("current", "M4"):
        if version == "M4" and legacy is None:
            continue
        profile = fixture.root / f"empty-{version}"
        profile.mkdir()
        writer = fixture.daemon(profile=profile, app=legacy if version == "M4" else None)
        writer.unlock(fixture.old, "initialize")
        empty = profile / "secrets.enc"
        assert set(json.loads(empty.read_bytes())["entries"]) == {"__agent2ssh_key_check__"}
        fixture.rotate_from_cli(profile, fixture.old, fixture.new)
        rotated = empty.read_bytes()
        writer.send("/hosts", "PUT", {"intent": "create", "host": body},
                    code=400 if version == "M4" else 409)
        assert empty.read_bytes() == rotated and writer.send("/hosts") == []
        writer.stop()
        after_restart = fixture.daemon(profile=profile, app=legacy if version == "M4" else None)
        after_restart.unlock(fixture.old, code=400)
        after_restart.unlock(fixture.new)
        after_restart.write(body)
        after_restart.exec("stored")
        after_restart.stop()
        print(f"M5c-01 empty vault: {version} stale first write refused byte-for-byte; fresh writer SSH", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=DEFAULT_APP)
    parser.add_argument("--legacy-app", type=Path)
    parser.add_argument("--automatic-credentials-only", action="store_true")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="a5m-", dir="/private/tmp") as directory, ExitStack() as cleanup:
        fixture = Fixture(Path(directory), cleanup, args.app.resolve())
        automatic_password(fixture)
        if args.automatic_credentials_only:
            (fixture.root / "bin/security").write_text("#!/bin/sh\nexit 1\n")
            automatic_password(fixture, fallback=True)
        else:
            # This suite measures each new proxy authentication. Retained
            # connections are exercised separately by m8-05-live.py.
            fixture.env["AGENT2SSH_AUTO_REUSE"] = "0"
            daemon = fixture.daemon()
            permissions(fixture, daemon)
            daemon.unlock(fixture.old, "initialize")
            daemon = groups_and_proxies(fixture, daemon)
            keys(fixture, daemon)
            known_hosts(fixture, daemon)
            password_rotation(fixture, daemon, args.legacy_app)
    print("Fixture processes and temporary state cleaned.", flush=True)


if __name__ == "__main__":
    main()
