#!/usr/bin/env python3
"""Exercise M7-04 using the real bundled CLI and an isolated loopback daemon."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import secrets
import socket
import subprocess
import tempfile
import time
from urllib.error import HTTPError, URLError
from urllib.request import ProxyHandler, Request, build_opener


class Service:
    def __init__(self, helpers, root):
        self.helpers = helpers
        self.root = root
        self.profile = root / "profile"
        self.runtime_bin = root / "bin"
        for directory in [self.profile, self.runtime_bin, root / "home", root / "work", root / "edited"]:
            directory.mkdir(mode=0o700)
        self.token = secrets.token_hex(32)
        token_file = self.profile / "daemon.token"
        token_file.touch(mode=0o600)
        token_file.write_text(self.token)
        self.toml = self.profile / "environments.toml"
        with socket.socket() as port:
            port.bind(("127.0.0.1", 0))
            self.address = f"127.0.0.1:{port.getsockname()[1]}"
        self.opener = build_opener(ProxyHandler({}))
        self.env = {
            "PATH": f"{self.runtime_bin}:/usr/bin:/bin",
            "HOME": str(root / "home"),
            "TMPDIR": str(root),
            "LANG": "en_US.UTF-8",
            "SHELL": "/bin/sh",
            "AGENT2SSH_CONFIG_DIR": str(self.profile),
            "AGENT2SSH_DAEMON_ADDR": self.address,
            "AGENT2SSH_QUIET": "1",
            "M704_FIXTURE": str(root),
        }
        self.process = None
        self.log = None
        self.runtime("docker", r"""
case "$1" in
    ps) cat "$M704_FIXTURE/docker-list" ;;
    exec)
        [ "$2" = 'f1023469cdef' ] && [ "$3" = '/bin/sh' ] && [ "$4" = '-c' ] || exit 71
        printf 'docker:%s\n' "$2" >> "$M704_FIXTURE/invocations"
        shift 2
        exec "$@"
        ;;
    *) exit 72 ;;
esac
""")
        self.runtime("container", r"""
case "$1" in
    system) [ "$2" = 'status' ] ;;
    list) cat "$M704_FIXTURE/apple-list" ;;
    exec)
        [ "$2" = 'm704-apple' ] && [ "$3" = '/bin/sh' ] && [ "$4" = '-c' ] || exit 73
        printf 'apple:%s\n' "$2" >> "$M704_FIXTURE/invocations"
        shift 2
        exec "$@"
        ;;
    *) exit 74 ;;
esac
""")
        self.docker("Up 2 minutes")
        self.apple("2026-12-01T00:00:00Z")
        (self.profile / "approval_policies.toml").write_text(
            '[[policies]]\nname = "fixture review"\n'
            'hosts = ["local:docker:f1023469cdef", "local:apple:m704-apple"]\n'
            'command_pattern = "*m704-needs-approval*"\nrequires_approval = true\n'
        )

    def runtime(self, name, body):
        path = self.runtime_bin / name
        path.write_text("#!/bin/sh\n" + body)
        path.chmod(0o700)

    def docker(self, status):
        (self.root / "docker-list").write_text(json.dumps({
            "ID": "f1023469cdef", "Names": "m704-docker", "Image": "test:m704", "Status": status,
        }) if status else "")

    def apple(self, created):
        (self.root / "apple-list").write_text(json.dumps([{
            "id": "m704-apple", "configuration": {
                "image": {"reference": "test:m704"}, "creationDate": created,
            }, "status": {"state": "running"},
        }]))

    def invocations(self):
        events = self.root / "invocations"
        return events.read_text().splitlines() if events.exists() else []

    def start(self):
        self.log = (self.root / "daemon.log").open("ab")
        self.process = subprocess.Popen(
            [self.helpers / "agent2ssh-daemon"], env=self.env, cwd=self.root, stdout=self.log, stderr=self.log,
        )
        deadline = time.monotonic() + 20
        while self.process.poll() is None and time.monotonic() < deadline:
            try:
                health = self.request("/health")
                assert health["pid"] == self.process.pid
                assert Path(health["config_dir"]).resolve() == self.profile
                assert "containers.capture-target" in health["capabilities"]
                return health
            except (URLError, TimeoutError):
                time.sleep(0.05)
        raise AssertionError((self.root / "daemon.log").read_text())

    def stop(self):
        if self.process is not None and self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=5)
        if self.log is not None:
            self.log.close()

    def request(self, path, body=None, *, expect=200, token=True, method=None):
        headers = {"Content-Type": "application/json"}
        if token:
            headers["Authorization"] = f"Bearer {self.token}"
        req = Request(f"http://{self.address}{path}",
                      data=None if body is None else json.dumps(body).encode(),
                      method=method, headers=headers)
        try:
            reply = self.opener.open(req, timeout=25)
        except HTTPError as error:
            reply = error
        with reply:
            raw = reply.read()
            assert reply.status == expect, (req.get_method(), req.selector, reply.status, raw)
            return json.loads(raw) if raw else None

    def editor(self, body, *, code=None, directory=None):
        result = subprocess.run(
            [self.helpers / "agent2ssh", "local-environments", "edit",
             "--expected-config-dir", directory or self.profile, "--json"],
            input=json.dumps(body), env=self.env, cwd=self.root, capture_output=True, text=True,
            check=True, timeout=15,
        )
        reply = json.loads(result.stdout)
        if code is not None:
            assert reply["ok"] is False and reply["code"] == code, reply
            return reply
        assert reply["ok"] is True, reply
        return reply["snapshot"]

    def capture(self, runtime):
        rows = self.request(f"/containers?runtime={runtime}")["containers"]
        assert len(rows) == 1, rows
        row, = rows
        fields = ["platform", "context", "container_id", "exec_binary", "exec_args", "namespace", "instance_id"]
        return {key: row.get(key) for key in fields} | {"target_id": row["id"]}

    def pending(self, host, command, execution):
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline:
            if execution.done():
                raise AssertionError(("Execution answered before approval", execution.result()))
            for card in self.request("/approvals"):
                if card["status"] == "pending" and card["host"] == host and card["command"] == command:
                    return card["id"]
            time.sleep(0.05)
        raise AssertionError("The daemon did not queue the container approval")


def environments(service):
    original = service.editor({"action": "snapshot"})
    assert original["definitions"] == []
    service.editor({"action": "snapshot"}, code="profile_changed", directory=service.root)
    definition = {
        "id": "m704-probe", "base": "zsh", "description": "original",
        "cwd": str(service.root / "work"), "prelude": "export M704_PRELUDE=first",
        "env": {"M704_ENV": "initial"},
    }
    save = {"action": "save", "expected_revision": original["revision"], "definition": definition}
    service.editor(save | {"definition": definition | {"id": "local"}}, code="invalid")
    service.editor(save | {"definition": definition | {"prelude": "echo one\necho two"}}, code="invalid")
    assert not service.toml.exists()
    saved = service.editor(save)
    assert saved["definitions"][0]["cwd"] == definition["cwd"]
    assert service.toml.stat().st_mode & 0o777 == 0o600
    assert any(row["id"] == "local:m704-probe" for row in service.request("/local-environments")["environments"])
    command = (
        "printf '%s|%s|%s|%s' \"$PWD\" \"$M704_ENV\" \"$M704_PRELUDE\" "
        "\"${ZSH_VERSION:+zsh}${BASH_VERSION:+bash}\""
    )
    invocation = {"command": command, "host": "local:m704-probe", "source": "native"}
    ran = service.request("/local-exec", invocation)
    assert ran["exit_code"] == 0 and ran["stdout"] == f"{service.root / 'work'}|initial|first|zsh", ran

    service.editor(save, code="conflict")
    service.editor(save | {"expected_revision": saved["revision"]}, code="invalid")
    changed = definition | {
        "base": "bash", "cwd": str(service.root / "edited"), "prelude": "export M704_PRELUDE=second",
        "env": {"M704_ENV": "changed"}, "description": "updated",
    }
    patch = {"action": "save", "original_id": definition["id"], "definition": changed,
             "expected_revision": saved["revision"]}
    with service.toml.open("a") as stream:
        stream.write("\n# outside edit\n")
    before = service.toml.read_bytes()
    service.editor(patch, code="conflict")
    assert before == service.toml.read_bytes()
    refreshed = service.editor({"action": "snapshot"})
    updated = service.editor(patch | {"expected_revision": refreshed["revision"]})
    assert updated["definitions"][0]["env"] == changed["env"]
    expected = f"{service.root / 'edited'}|changed|second|bash"
    assert service.request("/local-exec", invocation)["stdout"] == expected
    service.stop()
    service.start()
    assert service.request("/local-exec", invocation)["stdout"] == expected
    assert service.editor({"action": "snapshot"})["revision"] == updated["revision"]

    # Future fields survive an edit. The runtime continues to report a
    # diagnostic for fields this version does not understand.
    with service.toml.open("a") as stream:
        stream.write('\n[environment.future]\nunrecognized = "keep me"\n\n[future_section]\nflag = true\n')
    before = service.editor({"action": "snapshot"})
    assert before["diagnostic"]
    received = service.editor(patch | {"expected_revision": before["revision"],
                                       "definition": changed | {"description": "preserved"}})
    text = service.toml.read_text()
    assert 'unrecognized = "keep me"' in text and "flag = true" in text and "# outside edit" in text
    deleted = service.editor({"action": "delete", "id": definition["id"],
                              "expected_revision": received["revision"]})
    assert deleted["definitions"] == [] and "[future_section]" in service.toml.read_text()
    # Remove the out-of-band future section before testing the runtime's
    # ordinary deleted-environment result.
    service.toml.write_text("# external metadata fixture removed\n")
    assert all(row["id"] != "local:m704-probe" for row in service.request("/local-environments")["environments"])
    service.request("/local-exec", invocation, expect=400)
    print("PASS environment validation, actual cwd/Shell/env/prelude, conflict, restart, metadata preservation, deletion")


def containers(service):
    target = service.capture("docker")
    host = "local:docker:f1023469cdef"
    command = "printf '%s' m704-needs-approval; printf '%s' m704-stderr >&2; exit 7"
    body = {"host": host, "command": command, "source": "native", "container_target": target}
    service.request("/local-exec", body, expect=401, token=False)
    assert service.request("/local-exec", body | {"host": "local"}, expect=400)["code"] == "container_invalid_target"
    with ThreadPoolExecutor(max_workers=1) as worker:
        result = worker.submit(service.request, "/local-exec", body)
        card = service.pending(host, command, result)
        assert service.invocations() == []
        service.request(f"/approvals/{card}/approve", {}, method="POST")
        ran = result.result()
    assert ran["exit_code"] == 7 and ran["stdout"] == "m704-needs-approval" and ran["stderr"] == "m704-stderr", ran
    assert service.invocations() == ["docker:f1023469cdef"]
    assert any(row["host"] == host and row["command"] == command for row in service.request("/audit"))

    service.docker("Exited (0) 2 minutes ago")
    stale = body | {"command": "printf should-not-run"}
    assert service.request("/local-exec", stale, expect=409)["code"] == "container_target_not_running"
    service.docker(None)
    assert service.request("/local-exec", stale, expect=409)["code"] == "container_target_missing"
    with ThreadPoolExecutor(max_workers=1) as worker:
        service.docker("Up 2 minutes")
        refused = worker.submit(service.request, "/local-exec", body | {"command": command + " # reject"}, expect=403)
        card = service.pending(host, command + " # reject", refused)
        service.request(f"/approvals/{card}/reject", {}, method="POST")
        refused.result()
    assert service.invocations() == ["docker:f1023469cdef"]

    k8s = target | {
        "platform": "k8s", "context": "fixture", "target_id": "kubectl_exec:fixture:test:pod",
        "container_id": "pod", "namespace": "test",
    }
    assert service.request("/local-exec", stale | {"container_target": k8s},
                           expect=400)["code"] == "container_invalid_target"
    print("PASS Docker-style capture, approval and rejection, exit code/stdout/stderr, audit, stale and interactive-only targets")

    runtimes = service.request("/containers/runtimes")["runtimes"]
    if not any(row["runtime"] == "apple" and row["supported"] for row in runtimes):
        print("SKIP Apple container platform eligibility")
        return
    apple = service.capture("apple")
    apple_host = "local:apple:m704-apple"
    apple_body = body | {"host": apple_host, "container_target": apple}
    ran = service.request("/local-exec", apple_body | {"command": "printf apple"})
    assert ran["stdout"] == "apple" and ran["exit_code"] == 0, ran
    with ThreadPoolExecutor(max_workers=1) as worker:
        result = worker.submit(service.request, "/local-exec", apple_body, expect=409)
        card = service.pending(apple_host, command, result)
        service.apple("2026-12-02T00:00:00Z")
        service.request(f"/approvals/{card}/approve", {}, method="POST")
        assert result.result()["code"] == "container_target_recreated"
    assert service.invocations() == ["docker:f1023469cdef", "apple:m704-apple"]
    print("PASS Apple-style capture and same-name replacement while approval was pending")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    path = parser.add_mutually_exclusive_group(required=True)
    path.add_argument("--app", type=Path)
    path.add_argument("--helpers", type=Path, help="directory with real debug CLI and daemon executables")
    args = parser.parse_args()
    helpers = (args.helpers if args.helpers else args.app / "Contents/Helpers").resolve()
    for binary in ("agent2ssh", "agent2ssh-daemon"):
        if not os.access(helpers / binary, os.X_OK):
            parser.error(f"missing executable: {helpers / binary}")
    with tempfile.TemporaryDirectory(prefix="a2s-m704-") as path:
        service = Service(helpers, Path(path).resolve())
        try:
            service.start()
            environments(service)
            containers(service)
        finally:
            service.stop()


if __name__ == "__main__":
    main()
