#!/usr/bin/env python3
"""Smoke-test the packaged helpers against a disposable loopback profile.

This exercises local credential management and the unsupported-method path.
It never opens an SSH connection, contacts existing daemons, or handles user
credentials. Run with python3 -B from a checkout containing smoke.py.
"""
import argparse
from contextlib import contextmanager
import json
import os
from pathlib import Path
import plistlib
import secrets
import subprocess
import tempfile
import time
from urllib.error import HTTPError
from urllib.request import build_opener, HTTPRedirectHandler, ProxyHandler, Request

import smoke


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


HOST_API = "/desktop/host-privileges"
EXPECTED_INSTANCE = "X-Agent2SSH-Workflow-Instance"
MISSING_METHOD = "unsupported_operation"


class Profile:
    def __init__(self, root, helpers):
        self.root = root
        self.helpers = helpers
        self.config = root / "profile"
        self.config.mkdir(mode=0o700)
        self.home = root / "home"
        self.home.mkdir(mode=0o700)
        # Emulate a machine without a native credential store. The packaged
        # daemon must use its isolated private file fallback through restart.
        tools = root / "tools"
        tools.mkdir()
        stub = tools / "security"
        stub.write_text("#!/bin/sh\nexit 1\n")
        stub.chmod(0o700)
        self.token = secrets.token_hex(24)
        token = self.config / "daemon.token"
        token.write_text(self.token)
        token.chmod(0o600)
        self.env = {
            "PATH": f"{tools}:/usr/bin:/bin",
            "HOME": str(self.home),
            "CFFIXED_USER_HOME": str(self.home),
            "TMPDIR": str(root),
            "AGENT2SSH_CONFIG_DIR": str(self.config),
            "AGENT2SSH_AUTO_UNLOCK": "1",
            "AGENT2SSH_SECRETS_BACKEND": "encrypted",
            "NO_PROXY": "*",
        }
        self.markers = ["synthetic-" + secrets.token_hex(16) for _ in range(3)]
        self.http = build_opener(ProxyHandler({}), NoRedirect())

    def check_bytes(self, data):
        if any(value.encode() in data for value in self.markers):
            raise AssertionError("Synthetic credential exposed")

    @contextmanager
    def daemon(self):
        with smoke.reserve_port() as listener:
            addr = "127.0.0.1:" + str(listener.getsockname()[1])
        self.url = "http://" + addr
        self.env["AGENT2SSH_DAEMON_ADDR"] = addr
        with (self.root / "daemon.log").open("ab") as log:
            process = subprocess.Popen(
                [self.helpers / "agent2ssh-daemon"], env=self.env,
                stdin=subprocess.DEVNULL, stdout=log, stderr=log,
            )
            try:
                for _ in range(150):
                    if process.poll() is not None:
                        raise RuntimeError("Candidate daemon exited during startup")
                    if smoke.fixture_daemon(self.url, self.config) == process.pid:
                        break
                    time.sleep(.1)
                else:
                    raise TimeoutError("No matching candidate daemon")
                health = self.api("GET", "/health", auth=False)
                self.instance = health["instance_id"]
                caps = health["capabilities"]
                assert "hosts.privilege.v1" in caps
                assert "exec.privilege.v1" in caps
                assert health.get("privilege_methods") == ["sudo"]
                assert not {"terminal.credential_use.v1", "prompts.privilege.v1"}.intersection(caps)
                yield
            finally:
                smoke.release(process)

    def api(self, method, path, body=None, *, auth=True, expected=200, instance=None):
        headers = {"Content-Type": "application/json"}
        if auth:
            headers["Authorization"] = "Bearer " + self.token
            headers[EXPECTED_INSTANCE] = instance or self.instance
        data = json.dumps(body).encode() if body is not None else None
        request = Request(self.url + path, data=data, method=method, headers=headers)
        try:
            response = self.http.open(request, timeout=10)
        except HTTPError as exc:
            response = exc
        with response:
            raw = response.read()
            self.check_bytes(raw)
            if response.status != expected:
                raise AssertionError(f"{method} {path} expected {expected}, got {response.status}")
            return json.loads(raw)

    def state(self, host):
        state = self.api("POST", HOST_API + "/state", {"host": host})
        assert set(state) == {"host", "revision", "su_password"}
        assert state["host"] == host and state["revision"]
        return state

    def clients(self):
        label = "candidate-smoke"
        binding = secrets.token_hex(24)
        (self.config / "mcp_bindings.json").write_text(json.dumps({"keys": {label: binding}}))
        env = dict(self.env, AGENT2SSH_SOURCE=label, AGENT2SSH_BINDING_KEY=binding)
        for method in ("sudo", "su"):
            # Sudo offers separate output only. Refuse incompatible requests
            # without trying to connect to the synthetic host.
            mode = "combined" if method == "sudo" else "separate"
            direct = self.api("POST", "/tasks/privileged", {
                "request_id": "http-" + method, "host": "fixture",
                "command": "true", "method": method, "required_output_mode": mode,
            }, expected=501)
            assert direct["code"] == MISSING_METHOD
            cmd = [self.helpers / "agent2ssh", "exec", "fixture", "true",
                   "--privileged", "--method", method, "--required-output-mode", mode, "--request-id", "cli-" + method, "--json"]
            cli = subprocess.run(cmd, env=env, capture_output=True, timeout=15)
            self.check_bytes(cli.stdout + cli.stderr)
            assert cli.returncode == 1 and json.loads(cli.stdout)["error"]["code"] == MISSING_METHOD
            for tool in ("ssh_exec", "ssh_task_start"):
                args = dict(host="fixture", command="true", method=method, privileged=True, required_output_mode=mode,
                            request_id=tool + "-" + method)
                call = {"id": 1, "jsonrpc": "2.0", "method": "tools/call",
                        "params": {"name": tool, "arguments": args}}
                mcp = subprocess.run([self.helpers / "agent2ssh-mcp"], env=env, capture_output=True,
                                     input=(json.dumps(call) + "\n").encode(), timeout=15)
                self.check_bytes(mcp.stdout + mcp.stderr)
                result = json.loads(mcp.stdout.splitlines()[0])["result"]
                assert result["isError"]
                assert result["structuredContent"]["error"]["code"] == MISSING_METHOD
        missing = self.api("GET", "/tasks?request_id=http-sudo", expected=404)
        assert missing["code"] == "remote_outcome_unknown"
        assert self.api("GET", "/tasks")["tasks"] == []


def verify_helpers(helpers):
    with tempfile.TemporaryDirectory(prefix="a2s-host-priv-") as name:
        profile = Profile(Path(name), helpers)
        with profile.daemon():
            first_instance = profile.instance
            login, su, updated = profile.markers
            draft = dict(name="fixture", host="fixture.invalid", user="testuser",
                         password=login, key_path="fixture-key", group="default")
            create = dict(write=dict(intent="create", host=draft),
                          action="replace", replacement=su)
            host = profile.api("PUT", HOST_API, create)
            assert host["name"] == "fixture" and host["key_path"] == "fixture-key"
            assert not host.get("password") and "su_password" not in host
            assert profile.api("GET", "/hosts") == [host]
            before = profile.state(host["name"])
            assert before["su_password"] == "configured"
            print("PASS create and read redacted host state")
            edit = dict(intent="update", original_name="fixture", expected=host, host=host)
            update = dict(write=edit, expected_revision=before["revision"],
                          action="replace", replacement=updated)
            profile.api("PUT", HOST_API, update)
            after = profile.state("fixture")
            assert after["revision"] != before["revision"]
            profile.api("PUT", HOST_API, update, expected=409)
            assert profile.state("fixture") == after
            print("PASS credential-only edit and stale revision rejection")
            profile.clients()
            print("PASS HTTP, CLI and MCP rejected eight unsupported requests; lookup unknown; no tasks")
        with profile.daemon():
            assert first_instance != profile.instance
            assert profile.state("fixture") == after
            keep = dict(action="keep", expected_revision=after["revision"],
                        write=dict(edit, host=dict(host, name="renamed")))
            profile.api("PUT", HOST_API, keep, instance=first_instance, expected=409)
            assert profile.state("fixture") == after
            renamed = profile.api("PUT", HOST_API, keep)
            state = profile.state("renamed")
            assert state["su_password"] == "configured"
            profile.api("PUT", HOST_API, dict(
                write=dict(intent="update", original_name="renamed", expected=renamed, host=renamed),
                action="clear", expected_revision=state["revision"]))
            assert profile.state("renamed")["su_password"] == "not_configured"
            print("PASS restart, stale instance, rename, clear")
            su_only = dict(name="su-only", host="other.invalid", user="testuser", group="default")
            new_host = dict(intent="create", host=su_only)
            profile.api("PUT", HOST_API, dict(write=new_host, action="replace", replacement=su))
            saved = profile.state("su-only")
            assert saved["su_password"] == "configured"

        profile.env["AGENT2SSH_AUTO_UNLOCK"] = "0"
        with profile.daemon():
            refused = profile.api("DELETE", "/hosts/su-only", expected=409)
            assert refused["code"] == "host_credentials_locked"
            assert "su-only" in {row["name"] for row in profile.api("GET", "/hosts")}
        profile.env["AGENT2SSH_AUTO_UNLOCK"] = "1"
        with profile.daemon():
            assert profile.state("su-only") == saved
            profile.api("DELETE", "/hosts/su-only")
            profile.api("PUT", HOST_API, dict(write=new_host, action="keep"))
            fresh = profile.state("su-only")
            assert fresh["su_password"] == "not_configured"
            assert fresh["revision"] != saved["revision"]
            print("PASS locked delete refused, unlocked deletion and alias reuse without inheritance")

        for path in profile.root.rglob("*"):
            if path.is_file() and not path.is_symlink():
                profile.check_bytes(path.read_bytes())
        print("PASS no synthetic markers in responses, logs, or disposable profile")


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Run this test with assertions enabled")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--revision", required=True)
    args = parser.parse_args()
    app = args.app.resolve()
    with (app / "Contents/Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    assert info["Agent2SSHSourceRevision"] == args.revision and info["Agent2SSHSourceDirty"] is False
    verify_helpers(app / "Contents/Helpers")
