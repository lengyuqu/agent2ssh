#!/usr/bin/env python3
"""Exercise remote management against isolated native daemon processes.

The Docker fixture validates discovery and capture argv without accessing any
container runtime on the developer machine. No GUI or global config is used.
"""
import argparse
from contextlib import ExitStack
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import secrets
import shlex
import socket
import subprocess
import tempfile
import threading
import time
from urllib.error import HTTPError
from urllib.request import build_opener, ProxyHandler, Request
from types import SimpleNamespace
import uuid

from smoke import DEFAULT_APP, fixture_daemon, fixture_environment, release, reserve_port


class Service:
    def __init__(self, stack, root, name, helpers):
        self.root = root / name
        self.root.mkdir(mode=0o700)
        self.profile = self.root / "profile"
        self.profile.mkdir(mode=0o700)
        self.helpers = helpers
        self.name = name
        self.token = secrets.token_hex(32)
        token_file = self.profile / "daemon.token"
        token_file.write_text(self.token)
        token_file.chmod(0o600)
        with reserve_port() as listener:
            address = f"127.0.0.1:{listener.getsockname()[1]}"
        self.url = "http://" + address
        self.env = fixture_environment(self.root, self.profile, address)
        self.env = {k: v for k, v in self.env.items() if not k.startswith(("DOCKER_", "KUBE"))}
        self.env["PATH"] = f"{self.root / 'bin'}:/usr/bin:/bin:/usr/sbin:/sbin"
        self.env["AGENT2SSH_CONTAINER_RUNTIME"] = "docker"
        self.env["AGENT2SSH_NATIVE_CLI"] = str(helpers / "agent2ssh")
        self.env["TMPDIR"] = str(self.root)
        self.log = stack.enter_context((self.root / "daemon.log").open("wb"))
        self.stack = stack
        self.environments = self.profile / "environments.toml"
        self.environments.write_text(
            '[[environment]]\nid = "same"\n'
            f'description = "{name}"\nprelude = "printf {name}-prelude"\n'
            f'[environment.env]\nSYNTHETIC = "fixture-{name}-value"\n'
        )
        self.container_id = hashlib.sha256(name.encode()).hexdigest()[:12]
        self.container_list = self.root / "containers.jsonl"
        self.container_status("Up 1 minute")
        row_source = shlex.quote(str(self.container_list))
        docker = self.root / "bin" / "docker"
        docker.write_text(f'''#!/bin/sh
case "$1" in
ps) /bin/cat {row_source} ;;
exec)
  [ "$2" = "{self.container_id}" ] && [ "$3" = '/bin/sh' ] && [ "$4" = '-c' ] || exit 55
  [ "$5" = 'printf probe' ] || exit 56
  printf 'capture-{self.name}' ;;
*) exit 57 ;;
esac
''')
        docker.chmod(0o700)
        self.backup = self.root / "Netcatty backup.json"
        self.write_backup("same-import")
        self.opener = build_opener(ProxyHandler({}))

    def start(self):
        self.process = subprocess.Popen([self.helpers / "agent2ssh-daemon"], env=self.env,
                                        stdout=self.log, stderr=self.log)
        self.stack.callback(release, self.process)
        deadline = time.monotonic() + 15
        while self.process.poll() is None and time.monotonic() < deadline:
            if fixture_daemon(self.url, self.profile) == self.process.pid:
                self.health = self.request("/health")
                return
            time.sleep(0.05)
        raise RuntimeError(f"Could not verify isolated service {self.name}")

    def request(self, path, body=None, *, method=None, status=200, binding=None):
        assert fixture_daemon(self.url, self.profile) == self.process.pid
        headers = {"Content-Type": "application/json", "Authorization": f"Bearer {self.token}"}
        if binding:
            headers["X-Agent2SSH-Workflow-Instance"] = binding
        request = Request(self.url + path, method=method, headers=headers,
                          data=None if body is None else json.dumps(body).encode())
        try:
            response = self.opener.open(request, timeout=68)
        except HTTPError as error:
            response = error
        with response:
            assert response.status == status, (request.get_method(), path, response.status, status, response.read())
            return json.load(response)

    def bind(self, alias):
        raw = subprocess.run([self.helpers / "agent2ssh", "daemon", "registry", "list"],
                             env=self.env, check=True, capture_output=True, timeout=15).stdout
        revision = json.loads(raw)["snapshot"]["revision"]
        result = self.request("/remote-workflow/bind", {"alias": alias, "registry": revision})
        return result, f"/remote-workflow/{alias}/{revision}/{result['health']['instance_id']}"

    def register(self, entries):
        registry = self.profile / "remotes.toml"
        registry.write_text("\n".join(
            f'[[remotes]]\nalias = "{alias}"\nurl = "{peer.url}"\ntoken = "{peer.token}"\n{scope}'
            for alias, peer, scope in entries
        ))
        registry.chmod(0o600)

    def container_status(self, status):
        self.container_list.write_text(json.dumps({"ID": self.container_id, "Names": "same",
                                                  "Status": status, "Image": "fixture:1"}) + "\n")

    def write_backup(self, name):
        self.backup.write_text(json.dumps({"hosts": [{"id": "fixture", "label": name,
            "hostname": f"{self.name}.example.invalid", "username": "fixture",
            "password": f"fixture-{self.name}-credential"}]}))


def environments(broker, first, second, one, two):
    suffix = "/local-environments/editor"
    original = first.environments.read_bytes()
    other = second.environments.read_bytes()
    a = broker.request(one + suffix)
    b = broker.request(two + suffix)
    assert a["definitions"][0]["description"] == first.name
    assert b["definitions"][0]["description"] == second.name
    assert a["definitions"][0]["env_names"] == ["SYNTHETIC"]
    assert "fixture-first-value" not in json.dumps(a) and "first-prelude" not in json.dumps(a)
    edit = {"request": {"action": "save", "expected_revision": a["revision"], "original_id": "same",
                        "definition": {"id": "same", "description": "saved first", "env": {}}},
            "retain_env": ["SYNTHETIC"], "retain_prelude": True}
    proposed = broker.request(one + suffix + "/preview", edit)
    assert proposed["definitions"][0]["description"] == "saved first"
    assert first.environments.read_bytes() == original
    assert broker.request(two + suffix, edit, method="PUT", status=409)["code"] == "conflict"
    saved = broker.request(one + suffix, edit, method="PUT")
    assert broker.request(one + suffix) == saved
    contents = first.environments.read_text()
    assert "fixture-first-value" in contents and "first-prelude" in contents
    assert "fixture-first-value" not in json.dumps(saved) and "first-prelude" not in json.dumps(saved)
    assert second.environments.read_bytes() == other
    assert broker.request(one + suffix, edit, method="PUT", status=409)["code"] == "conflict"
    broker.request(one + suffix, {"request": {"action": "delete", "expected_revision": saved["revision"],
                                            "id": "same"}}, method="PUT")
    assert broker.request(one + suffix)["definitions"] == []
    print("PASS isolated environment snapshot, redaction, preview, save, stale revision, and delete", flush=True)


def capture(broker, first, second, one, two):
    def listed(prefix, peer):
        result = broker.request(prefix + "/containers?includeStopped=true&runtime=docker")["containers"]
        target = next(item for item in result if item["container_id"] == peer.container_id)
        assert target["container_name"] == "same"
        fields = ("platform", "context", "container_id", "namespace", "instance_id", "exec_binary", "exec_args")
        return {key: target.get(key) for key in fields} | {"target_id": target["id"]}

    a = listed(one, first)
    b = listed(two, second)
    assert a["container_id"] != b["container_id"]
    runtime_list = broker.request(one + "/containers/runtimes")["runtimes"]
    assert any(row["runtime"] == "docker" and row["available"] for row in runtime_list)
    body = {"host": f"local:docker:{first.container_id}", "command": "printf probe", "container_target": a}
    result = broker.request(one + "/local-exec", body)
    assert result["stdout"] == "capture-first" and result["exit_code"] == 0
    other = dict(body, host=f"local:docker:{second.container_id}", container_target=b)
    assert broker.request(two + "/local-exec", other)["stdout"] == "capture-second"
    broker.request(two + "/local-exec", body, status=409)
    broker.request(one + "/local-exec", dict(body, container_target=None), status=400)
    broker.request(one + "/local-exec", dict(body, force=True), status=403)
    first.request("/gate/pause", {"reason": "fixture"})
    paused = broker.request(one + "/local-exec", body, status=423)
    assert paused["error"] == "execution gate paused"
    first.request("/gate/resume", {})
    first.container_status("Exited (0)")
    error = broker.request(one + "/local-exec", body, status=409)
    assert error["code"] in ("container_target_not_running", "container_target_missing"), error
    print("PASS same-name container isolation, selection identity, shared gate and stale target", flush=True)


def imported(broker, first, second, one, two):
    path = "/hosts/import-netcatty"
    request = {"path": str(first.backup), "dryRun": True, "skipCredentials": True, "incremental": True}
    preview = broker.request(one + path, request)
    assert preview["dryRun"] and preview["hostsImported"] == ["same-import"], preview
    assert broker.request(one + "/hosts") == []
    broker.request(one + path, dict(request, dryRun=False), status=400)
    first.write_backup("changed-import")
    stale = broker.request(one + path, dict(request, dryRun=False, expectedPlan=preview["planToken"]), status=409)
    assert stale["code"] == "import_plan_changed"
    assert broker.request(one + "/hosts") == []
    for target, prefix, alias in [(first, one, "changed-import"), (second, two, "same-import")]:
        preview = broker.request(prefix + path, dict(request, path=str(target.backup)))
        assert preview["hostsImported"] == [alias]
        report = broker.request(prefix + path,
            dict(request, path=str(target.backup), dryRun=False, expectedPlan=preview["planToken"]))
        assert report["hostsImported"] == [alias] and not report["dryRun"]
        hosts = broker.request(prefix + "/hosts")
        assert [row["name"] for row in hosts] == [alias], hosts
        assert f"fixture-{target.name}-credential" not in json.dumps(report | {"hosts": hosts})
    print("PASS daemon-device Netcatty preview, confirmation, changed source, and credential omission", flush=True)


def dropped_receipt(stack, broker, peer, entries):
    writes = []

    class DiscardWriteReceipt(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def forward(self):
            data = self.rfile.read(int(self.headers.get("Content-Length", 0))) or None
            headers = {key: self.headers[key] for key in ("Authorization", "Content-Type", "X-Agent2SSH-Workflow-Instance")
                       if key in self.headers}
            request = Request(peer.url + self.path, data=data, method=self.command, headers=headers)
            try:
                response = peer.opener.open(request, timeout=10)
            except HTTPError as error:
                response = error
            with response:
                raw = response.read()
                if self.command == "PUT" and self.path == "/local-environments/editor":
                    assert response.status == 200
                    writes.append(response.status)
                    self.connection.shutdown(socket.SHUT_RDWR)
                    return
                self.send_response(response.status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

        do_GET = forward
        do_PUT = forward

    server = ThreadingHTTPServer(("127.0.0.1", 0), DiscardWriteReceipt)
    stack.callback(server.server_close)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    stack.callback(server.shutdown)
    proxy = SimpleNamespace(url=f"http://127.0.0.1:{server.server_port}", token=peer.token)
    broker.register(entries + [("dropped-receipt", proxy, "")])
    _, selected = broker.bind("dropped-receipt")
    route = selected + "/local-environments/editor"
    snapshot = broker.request(route)
    operation = {"request": {"action": "save", "expected_revision": snapshot["revision"],
                             "definition": {"id": "receipt-probe", "description": "saved once", "env": {}}}}
    result = broker.request(route, operation, method="PUT", status=502)
    assert result["code"] == "remote_service_receipt_unknown"
    fresh = broker.request(route)
    assert writes == [200]
    assert [row["id"] for row in fresh["definitions"]].count("receipt-probe") == 1
    print("PASS lost environment write receipt, no replay, and readback", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=DEFAULT_APP)
    parser.add_argument("--helpers", type=Path, help="Directory with candidate agent2ssh and agent2ssh-daemon")
    parser.add_argument("--legacy-app", type=Path, required=True)
    parser.add_argument("--swift-live", action="store_true", help="Exercise native Workspace against the same real daemon fixture")
    options = parser.parse_args()
    helpers = (options.helpers or options.app / "Contents/Helpers").resolve()
    legacy_helpers = (options.legacy_app / "Contents/Helpers").resolve()
    assert all((directory / helper).is_file() for directory in (helpers, legacy_helpers)
               for helper in ("agent2ssh", "agent2ssh-daemon"))
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="m8-services-") as directory, ExitStack() as stack:
        root = Path(directory)
        broker = Service(stack, root, "broker", helpers)
        first = Service(stack, root, "first", helpers)
        second = Service(stack, root, "second", helpers)
        legacy = Service(stack, root, "legacy", legacy_helpers)
        scope = '[remotes.scope]\nallowed_hosts = ["local:same"]\n'
        entries = [("alpha", first, ""), ("beta", second, ""), ("legacy", legacy, ""),
                   ("limited", first, scope)]
        broker.register(entries)
        for service in (first, second, legacy, broker):
            service.start()
        if options.swift_live:
            subprocess.run(["swift", "test", "--package-path", str(Path(__file__).resolve().parents[1]),
                            "--jobs", "3", "--disable-automatic-resolution", "--filter", "RemoteServiceManagementTests"],
                           env=broker.env | {"AGENT2SSH_M8_01_FIXTURE": "1"}, timeout=480, check=True)
        a, one = broker.bind("alpha")
        b, two = broker.bind("beta")
        assert a["trusted_service_management"] and a["service_management"] and b["service_management"]
        assert a["approval_recovery_origin"] != b["approval_recovery_origin"]
        environments(broker, first, second, one, two)
        capture(broker, first, second, one, two)
        imported(broker, first, second, one, two)
        old, old_path = broker.bind("legacy")
        assert old["management"] and not old["service_management"]
        assert broker.request(old_path + "/containers", status=412)["code"] == "remote_service_management_unsupported"
        limited, limited_path = broker.bind("limited")
        assert not limited["service_management"]
        assert broker.request(limited_path + "/containers", status=403)["code"] == "remote_workflow_scoped"
        fake = one.rsplit("/", 1)[0] + "/" + str(uuid.uuid4())
        assert broker.request(fake + "/containers", status=409)["code"] == "remote_instance_changed"
        broker.register(entries + [("new-alias", first, "")])
        assert broker.request(one + "/containers", status=409)["code"] == "remote_registry_changed"
        same_peer, _ = broker.bind("alpha")
        assert same_peer["approval_recovery_origin"] == a["approval_recovery_origin"]
        print("PASS old service, scoped registration, instance rejection, and registry freezing", flush=True)
        dropped_receipt(stack, broker, first, entries)


if __name__ == "__main__":
    main()
