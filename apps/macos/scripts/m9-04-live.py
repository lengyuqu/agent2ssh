#!/usr/bin/env python3
"""Verify selected remote service settings with isolated loopback daemons and native controls."""

import argparse
from contextlib import ExitStack
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import plistlib
import runpy
import secrets
import shutil
import socket
import subprocess
import tempfile
from threading import Thread
import time
from urllib.error import HTTPError
from urllib.request import Request, ProxyHandler, build_opener
import uuid

from smoke import fixture_daemon, fixture_environment, release, reserve_port


HERE = Path(__file__).resolve().parent
FIXTURES = runpy.run_path(str(HERE / "pm18-pm23-fixture.py"))
OPENER = build_opener(ProxyHandler({}))
CAPABILITY = "remote.workflow.service_settings"
OLD_APP = Path("/Users/yuqu/Vbercodeing/agent2ssh-mac8-handoff/INT/rc4/unpack/Agent2SSH Native.app")
LABEL = "m904-ui-snapshot"


class Service:
    def __init__(self, stack, root, evidence, label, app):
        directory = root / label
        directory.mkdir(mode=0o700)
        self.profile = directory / "profile"
        self.profile.mkdir(mode=0o700)
        self.helpers = app / "Contents/Helpers"
        with reserve_port() as reserved:
            self.addr = f"127.0.0.1:{reserved.getsockname()[1]}"
        self.url = f"http://{self.addr}"
        self.env = fixture_environment(directory, self.profile, self.addr)
        self.env["AGENT2SSH_SECRETS_BACKEND"] = "encrypted"
        self.env["TMPDIR"] = str(directory)
        self.token = secrets.token_hex(32)
        token_file = self.profile / "daemon.token"
        token_file.touch(mode=0o600)
        token_file.write_text(self.token)
        (self.profile / "hosts.json").write_text('{"hosts": [], "proxies": [], "groups": []}')
        self.log = stack.enter_context((evidence / f"{label}.log").open("wb"))
        self.stack = stack

    def start(self):
        process = subprocess.Popen([self.helpers / "agent2ssh-daemon"], env=self.env,
                                   stdout=self.log, stderr=self.log)
        self.stack.callback(release, process)
        for _ in range(120):
            if process.poll() is not None:
                break
            if fixture_daemon(self.url, self.profile) == process.pid:
                self.health = self.request("/health")
                return
            time.sleep(0.05)
        raise RuntimeError(f"Isolated daemon unavailable on {self.profile}")

    def request(self, path, method="GET", body=None, status=200, token=None):
        request = Request(self.url + path, data=None if body is None else json.dumps(body).encode(),
                          method=method, headers={"Content-Type": "application/json",
                                                  "Authorization": f"Bearer {token or self.token}"})
        try:
            response = OPENER.open(request, timeout=30)
        except HTTPError as error:
            response = error
        with response:
            if response.status != status:
                raise AssertionError(f"{method} {path}: HTTP {response.status}, expected {status}")
            return json.load(response)

    def register(self, registrants):
        registry = self.profile / "remotes.toml"
        registry.touch(mode=0o600)
        registry.write_text("".join(
            f'[[remotes]]\nalias = "{alias}"\nurl = "{url}"\ntoken = "{token}"\n{scope}\n'
            for alias, url, token, scope in registrants))

    def bind(self, alias):
        result = subprocess.run([self.helpers / "agent2ssh", "daemon", "registry", "list"],
                                env=self.env, capture_output=True, check=True, timeout=10)
        revision = json.loads(result.stdout)["snapshot"]["revision"]
        binding = self.request("/remote-workflow/bind", "POST", {"alias": alias, "registry": revision})
        prefix = f"/remote-workflow/{alias}/{revision}/{binding['health']['instance_id']}"
        return binding, prefix


class ReceiptLossRelay:
    """Send one real peer write and discard its response after the peer completed it."""
    def __init__(self, peer):
        self.delivered = 0
        relay = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def forward(self):
                count = int(self.headers.get("Content-Length", "0"))
                body = self.rfile.read(count) if count else None
                with_connection = HTTPConnection(peer.addr, timeout=20)
                try:
                    forwarded = {key: value for key, value in self.headers.items()
                                 if key.lower() in {"content-type", "authorization",
                                                    "x-agent2ssh-workflow-instance"}}
                    with_connection.request(self.command, self.path, body=body, headers=forwarded)
                    response = with_connection.getresponse()
                    payload = response.read()
                    if self.command == "POST" and self.path == "/config/snapshots":
                        relay.delivered += 1
                        self.connection.shutdown(socket.SHUT_RDWR)
                        self.close_connection = True
                        return
                    self.send_response(response.status)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(payload)))
                    self.end_headers()
                    self.wfile.write(payload)
                finally:
                    with_connection.close()

            do_GET = do_POST = forward

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server.server_port}"
        Thread(target=self.server.serve_forever, daemon=True).start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()


def seed_recording(peer, host):
    recording = str(uuid.uuid4())
    directory = peer.profile / "recordings"
    directory.mkdir(mode=0o700, exist_ok=True)
    header = {"version": 2, "width": 80, "height": 24, "timestamp": 1800000000, "host": host}
    transcript = json.dumps(header) + "\n" + json.dumps([0.1, "o", f"{host}\r\n"]) + "\n"
    (directory / f"{recording}.cast").write_text(transcript)
    return recording


def protocol(gateway, first, second, legacy, relay, dav, webhook):
    binding, a = gateway.bind("qa-first")
    second_binding, b = gateway.bind("qa-second")
    old, old_prefix = gateway.bind("qa-legacy")
    assert binding["service_settings"] and second_binding["service_settings"] and not old["service_settings"]
    assert binding["health"]["config_dir"] == str(first.profile)
    assert second_binding["health"]["config_dir"] == str(second.profile)
    assert gateway.request(old_prefix + "/webhook/config", status=412)["code"] == "remote_service_settings_unsupported"
    for alias in ("qa-scoped-registration", "qa-scoped-token"):
        restricted, prefix = gateway.bind(alias)
        assert not restricted["service_settings"]
        assert gateway.request(prefix + "/recordings", status=403)["code"] == "remote_workflow_scoped"

    def send(path, method="GET", body=None, status=200):
        return gateway.request(a + path, method, body, status)

    invalid_prefix = a.rsplit("/", 1)[0] + "/" + second.health["instance_id"]
    assert gateway.request(invalid_prefix + "/recordings/config", "PUT", {"enabled": True}, 409)["code"] == "remote_instance_changed"
    a_defaults = send("/algo/prefs")["prefs"]
    a_algorithms = a_defaults | {"kex": a_defaults["kex"].split(",")[0]}
    assert send("/algo/prefs", "PUT", a_algorithms)["prefs"] == a_algorithms
    assert gateway.request(b + "/algo/prefs")["prefs"] == a_defaults
    assert send("/algo/prefs", "DELETE")["prefs"] == a_defaults

    assert send("/recordings/config", "PUT", {"enabled": True})["enabled"]
    assert not gateway.request(b + "/recordings/config")["enabled"]
    assert not gateway.request("/recordings/config")["enabled"]
    probe = seed_recording(first, "m904-protocol-recording")
    assert [row["id"] for row in send("/recordings")] == [probe]
    assert not gateway.request(b + "/recordings")
    assert "m904-protocol-recording" in send(f"/recordings/{probe}")["content"]
    send(f"/recordings/{probe}", "DELETE", status=400)
    assert send(f"/recordings/{probe}?confirm=delete", "DELETE")["id"] == probe
    assert not send("/recordings")
    send("/recordings/config", "PUT", {"enabled": False})

    redaction = {"pattern": "M904_PRIVATE_[0-9]+", "replacement": "[m904]"}
    assert any(row["pattern"] == redaction["pattern"] for row in send("/redact/rules", "POST", redaction))
    assert not any(row["pattern"] == redaction["pattern"] for row in gateway.request(b + "/redact/rules"))
    send("/redact/rules/update", "POST", redaction | {"replacement": "[changed]"})
    send("/redact/rules/delete", "POST", {"pattern": redaction["pattern"]}, 400)
    send("/redact/rules/delete", "POST", {"pattern": redaction["pattern"], "force": True})
    highlight = {"keyword": "M904_HIGHLIGHT", "name": "M904 Rule", "color": "#FF9900", "enabled": True,
                 "is_regex": False, "is_case_sensitive": True}
    assert any(row["keyword"] == highlight["keyword"] for row in send("/highlight/rules", "POST", highlight))
    assert not any(row["keyword"] == highlight["keyword"] for row in gateway.request(b + "/highlight/rules"))
    send("/highlight/rules/update", "POST", {"keyword": highlight["keyword"], "rule": highlight | {"enabled": False}})
    send("/highlight/rules/delete", "POST", {"keyword": highlight["keyword"], "force": True})

    signature = secrets.token_urlsafe(18)
    original = send("/webhook/config")
    body = {"url": webhook.url, "secret": signature, "events": []}
    saved = send("/webhook/config", "PUT", body | {"expected_revision": original["revision"]})
    assert saved["secret_configured"] and signature not in json.dumps(saved)
    assert signature not in json.dumps(send("/webhook/config"))
    assert send("/webhook/config", "PUT", body | {"expected_revision": original["revision"]}, 409)["code"] == "webhook_config_changed"
    retained = send("/webhook/config", "PUT", {
        "url": webhook.url, "retain_secret": True, "events": [], "expected_revision": saved["revision"],
    })
    assert retained == saved
    assert gateway.request(b + "/webhook/config")["url"] != webhook.url
    assert send("/webhook/test", "POST", {"expected_revision": "stale"}, 409)["code"] == "webhook_config_changed"
    assert not webhook.snapshot()
    send("/webhook/test", "POST", {"expected_revision": saved["revision"]})
    assert len(webhook.snapshot()) == 1
    assert send("/webhook/status")["last_test"]["result"] == "delivered"

    send("/config/snapshots", "POST", {"label": "m904-baseline"})
    snapshot = next(row for row in send("/config/snapshots") if row["label"] == "m904-baseline")
    assert not gateway.request(b + "/config/snapshots")
    restored = send(f"/config/snapshots/{snapshot['id']}/restore", "POST")
    assert restored["restored"]["id"] == snapshot["id"] and restored["rollback_snapshot_id"]
    assert send(f"/config/snapshots/{snapshot['id']}", "DELETE")["deleted"]

    first.request("/secrets/unlock", "POST", {"intent": "initialize", "password": secrets.token_urlsafe(22)})
    backup_password = secrets.token_urlsafe(22)
    configured = send("/webdav/config", "PUT", {
        "enabled": True, "url": dav.base_url, "username": dav.user, "password": dav.password,
        "sync_password": backup_password, "remote_path": "m904-backup.a2s",
    })
    assert configured["password_configured"] and configured["sync_password_configured"]
    assert backup_password not in json.dumps(configured) and dav.password not in json.dumps(configured)
    assert not gateway.request(b + "/webdav/config")["configured"]
    expected = {key: configured[key] for key in ("url", "username", "remote_path", "enabled")}
    target = {"expected_target": expected}
    for operation in ("test", "push", "pull", "restore"):
        send(f"/webdav/{operation}", "POST", {}, 412)
    send("/webdav/push", "POST", {"expected_target": expected | {"remote_path": "stale.a2s"}}, 412)
    assert send("/webdav/test", "POST", target)["last_success"]
    assert send("/webdav/push", "POST", target)["last_success"]
    encrypted = dav.object("/m904-backup.a2s")
    assert encrypted and backup_password.encode() not in encrypted
    downloaded = send("/webdav/pull", "POST", target)
    assert Path(downloaded["path"]).is_relative_to(first.profile)
    restored = send("/webdav/restore", "POST", target | {"download_id": downloaded["id"]})
    assert restored["source"] == "download" and restored["backup_id"]

    _, fault = gateway.bind("qa-receipt")
    lost = gateway.request(fault + "/config/snapshots", "POST", {"label": "m904-lost"}, 502)
    assert lost["code"] == "remote_service_receipt_unknown"
    assert sum(row["label"] == "m904-lost" for row in gateway.request(b + "/config/snapshots")) == relay.delivered == 1
    assert not gateway.request("/config/snapshots")
    assert not [row for row in legacy.request("/config/snapshots") if row["label"] == "m904-lost"]
    print("PASS seven settings families, peer-only writes, drift, scoped and old peers, single write after receipt loss", flush=True)


def native_ui(options, gateway, first, second, fixture, recording):
    driver = options.evidence / "m904-ax"
    subprocess.run(["xcrun", "swiftc", HERE / "m9-04-ui.swift", "-o", driver], check=True, timeout=60)
    lock = runpy.run_path(str(HERE / "m8-04-live.py"))["foreground"]
    with lock(options.lock_root, options.wait_lock):
        copy = fixture / "M9-04 Fixture.app"
        shutil.copytree(options.app, copy, symlinks=True)
        info = copy / "Contents/Info.plist"
        plist = plistlib.loads(info.read_bytes())
        plist["CFBundleIdentifier"] = f"org.agent2ssh.native.m904-{uuid.uuid4().hex}"
        info.write_bytes(plistlib.dumps(plist))
        subprocess.run(["codesign", "--force", "--sign", "-", copy], check=True, capture_output=True)
        (gateway.profile / "native-lifecycle.json").write_text('{"keepRunning":true,"showStatusItem":false}')
        env = gateway.env | {"AGENT2SSH_NATIVE_CLI": str(copy / "Contents/Helpers/agent2ssh")}
        with (options.evidence / "native.log").open("wb") as log:
            process = subprocess.Popen([copy / "Contents/MacOS/Agent2SSHNative", "-AppleLanguages", "(en)"],
                                       env=env, cwd=fixture, stdout=log, stderr=log)
            try:
                subprocess.run([driver, str(process.pid), recording], check=True, timeout=150)
            finally:
                release(process)
    assert any(row["label"] == LABEL for row in first.request("/config/snapshots"))
    assert not any(row["label"] == LABEL for row in second.request("/config/snapshots"))
    assert not any(row["label"] == LABEL for row in gateway.request("/config/snapshots"))
    assert first.request("/recordings/config")["enabled"] != second.request("/recordings/config")["enabled"]
    print("PASS candidate native writes reconciled against the three daemon profiles", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--old-app", type=Path, default=OLD_APP)
    parser.add_argument("--evidence", type=Path, required=True)
    parser.add_argument("--lock-root", type=Path, default=HERE.parents[2].parent / "agent2ssh-mac9-handoff")
    parser.add_argument("--wait-lock", type=float, default=0)
    parser.add_argument("--api-only", action="store_true")
    options = parser.parse_args()
    options.app = options.app.resolve()
    options.old_app = options.old_app.resolve()
    options.evidence = options.evidence.resolve()
    options.evidence.mkdir(mode=0o700, parents=True, exist_ok=False)
    subprocess.run(["codesign", "--verify", "--deep", "--strict", options.app], check=True)
    (options.evidence / "candidate.json").write_text(json.dumps(
        {"candidate": str(options.app), "old_peer": str(options.old_app), "api_only": options.api_only}, indent=2))

    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="a2s-m904-") as path, ExitStack() as stack:
        root = Path(path)
        gateway = Service(stack, root, options.evidence, "gateway", options.app)
        first = Service(stack, root, options.evidence, "first", options.app)
        second = Service(stack, root, options.evidence, "second", options.app)
        legacy = Service(stack, root, options.evidence, "legacy", options.old_app)
        scope_token = secrets.token_hex(32)
        (first.profile / "daemon_tokens.toml").write_text(f'''[[tokens]]
name = "scoped"
token = "{scope_token}"
[tokens.scope]
allowed_hosts = ["m904"]
''')
        relay = ReceiptLossRelay(second)
        stack.callback(relay.close)
        dav = FIXTURES["DavServer"](password=secrets.token_urlsafe(22))
        stack.callback(dav.close)
        webhook = FIXTURES["WebhookServer"]()
        stack.callback(webhook.close)
        gateway.register([
            ("qa-first", first.url, first.token, ""),
            ("qa-second", second.url, second.token, ""),
            ("qa-legacy", legacy.url, legacy.token, ""),
            ("qa-receipt", relay.url, second.token, ""),
            ("qa-scoped-registration", first.url, first.token, '[remotes.scope]\nallowed_hosts = ["m904"]'),
            ("qa-scoped-token", first.url, scope_token, ""),
        ])
        for service in (first, second, legacy, gateway):
            service.start()
        assert CAPABILITY in gateway.health["capabilities"] and CAPABILITY not in legacy.health["capabilities"]
        protocol(gateway, first, second, legacy, relay, dav, webhook)
        if not options.api_only:
            recording = seed_recording(first, "m904-visible-recording")
            native_ui(options, gateway, first, second, root, recording)


if __name__ == "__main__":
    main()
