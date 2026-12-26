#!/usr/bin/env python3
"""Exercise the native M8-03 model and CLI bridge with real isolated sidecars."""

import argparse
from contextlib import ExitStack
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import runpy
import secrets
import subprocess
import tempfile
from threading import Thread

from smoke import DEFAULT_APP, reserve_port


PROJECT = Path(__file__).resolve().parents[1]
REMOTE = runpy.run_path(str(Path(__file__).with_name("m6-remote-operations.py")))
FIXTURE = REMOTE["FIXTURE"]
DAV = runpy.run_path(str(Path(__file__).with_name("pm18-pm23-fixture.py")))["DavServer"]
PAYLOAD = b"M8-03 native forwards\x00\xff\n"


def make_forward_fixture(root, ssh_port, extended=False):
    profile, config = FIXTURE["make_fixture"](root, ssh_port, extended)
    config.write_text(config.read_text().replace("AllowTcpForwarding no", "AllowTcpForwarding yes"))
    return profile, config


class PayloadHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Length", str(len(PAYLOAD)))
        self.end_headers()
        self.wfile.write(PAYLOAD)

    def log_message(self, *_):
        pass


def seed_backup(endpoint, root, stack):
    fixture = DAV()
    stack.callback(fixture.close)
    master = secrets.token_urlsafe(20)
    password = secrets.token_urlsafe(20)
    request = REMOTE["request"]
    request(endpoint, "/secrets/unlock", {"intent": "initialize", "password": master})
    request(endpoint, "/webdav/config", {
        "enabled": True, "url": fixture.base_url, "username": "user", "password": "pass",
        "sync_password": password, "remote_path": "offline.a2s",
    }, method="PUT")
    result = request(endpoint, "/webdav/push", {})
    assert result["last_success"]
    source = root / "already-downloaded.a2s"
    payload = fixture.object("/offline.a2s")
    assert payload and b"127.0.0.1" not in payload
    source.write_bytes(payload)
    return source, password


def seed_legacy_credential(helpers, root, environment):
    # An isolated, offline legacy profile. Never mutate the running fixture's vault.
    directory = root / "legacy"
    directory.mkdir(mode=0o700)
    master = secrets.token_urlsafe(24)
    marker = secrets.token_urlsafe(18)
    env = environment | {"AGENT2SSH_CONFIG_DIR": str(directory), "AGENT2SSH_SECRETS_BACKEND": "encrypted",
                         "AGENT2SSH_AUTO_UNLOCK": "0"}
    cli = helpers / "agent2ssh"
    subprocess.run([cli, "secrets", "set-password"], input=(master+"\n").encode(),
                   env=env, capture_output=True, check=True, timeout=12)
    subprocess.run([cli, "host", "add", "legacy", "--host", "127.0.0.1", "--password-stdin"],
                   input=marker.encode(), env=env | {"AGENT2SSH_MASTER_PASSWORD": master},
                   capture_output=True, check=True, timeout=12)
    hosts = directory / "hosts.json"
    vault = directory / "secrets.enc"
    rows = json.loads(hosts.read_text())
    rows["hosts"][0]["password"] = "$agent2ssh-secret$"
    hosts.write_text(json.dumps(rows))
    store = json.loads(vault.read_text())
    for item in store["entries"].values():
        item["tag"] = ""
    vault.write_text(json.dumps(store))
    return master


def exercise(helpers):
    # Reuse the existing two-daemon fixture on loopback, with port forwarding
    # enabled only for these short-lived sshd instances.
    endpoint_factory = FIXTURE["Endpoint"]
    endpoint_factory.__init__.__globals__["make_fixture"] = make_forward_fixture
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="a8-03-") as directory, ExitStack() as stack:
        root = Path(directory)
        local = endpoint_factory(stack, helpers, root, "local")
        peer = endpoint_factory(stack, helpers, root, "peer")
        stale = endpoint_factory(stack, helpers, root, "stale")
        local.register(peer)

        configuration = peer.profile / "hosts.json"
        data = json.loads(configuration.read_text())
        bastion = json.loads((local.profile / "hosts.json").read_text())["hosts"][0]
        data["hosts"].append(bastion | {"name": "m8-bastion"})
        configuration.write_text(json.dumps(data))
        subprocess.run([helpers / "agent2ssh", "known-hosts", "import", "--path", local.root / "known_hosts"],
                       env=peer.env, stdout=peer.log, stderr=peer.log, timeout=20, check=True)

        with reserve_port() as reserved:
            approval_port = reserved.getsockname()[1]
        (peer.profile / "approval_policies.toml").write_text(
            '[[policies]]\nname = "M8 fixture approval"\nhosts = ["poc"]\n'
            f'command_pattern = "forward local {approval_port}*"\nrequires_approval = true\nttl_secs = 20\n'
        )
        peer.start()
        local.start()
        stale.start()
        stale.process.kill()
        stale.process.wait(timeout=5)
        assert (stale.profile / "daemon.instance.json").exists()

        target = ThreadingHTTPServer(("127.0.0.1", 0), PayloadHandler)
        thread = Thread(target=target.serve_forever, daemon=True)
        thread.start()
        stack.callback(target.server_close)
        stack.callback(target.shutdown)
        backup, password = seed_backup(local, root, stack)
        env = local.env | {
            "AGENT2SSH_M803_ROOT": str(root),
            "AGENT2SSH_M803_LEGACY_PASSWORD": seed_legacy_credential(helpers, root, local.env),
            "AGENT2SSH_M803_TARGET_PORT": str(target.server_port),
            "AGENT2SSH_M803_APPROVAL_PORT": str(approval_port),
            "AGENT2SSH_M803_STALE_ADDR": stale.addr,
            "AGENT2SSH_M803_BACKUP_PATH": str(backup),
            "AGENT2SSH_M803_BACKUP_PASSWORD": password,
        }
        try:
            subprocess.run(["swift", "test", "--package-path", PROJECT, "--jobs", "3",
                            "--disable-automatic-resolution", "--filter", "M803LiveTests"],
                           env=env, check=True, timeout=480)
        except subprocess.CalledProcessError:
            raise RuntimeError("M8-03 native live suite failed") from None
        assert local.request("/forwards") == []
        assert len(peer.request("/forwards")) == 4
        assert not (stale.profile / "daemon.pid").exists()
        assert not (stale.profile / "daemon.instance.json").exists()
        legacy = root / "legacy"
        assert json.loads((legacy / "hosts.json").read_text())["hosts"][0]["password"].startswith("$agent2ssh-secret$:")
        print("PASS legacy store preview, locked/wrong password refusal, confirmed local stdin migration")
        print("PASS isolated sidecars, native batch forwarding and approvals, stale recovery, offline backup and completions")


if __name__ == "__main__":
    argp = argparse.ArgumentParser(description=__doc__)
    argp.add_argument("--app", type=Path, default=DEFAULT_APP)
    options = argp.parse_args()
    exercise(options.app.resolve() / "Contents/Helpers")
