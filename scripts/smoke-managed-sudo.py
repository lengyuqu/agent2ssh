#!/usr/bin/env python3
"""Live smoke tests for password-authenticated sudo and su on Linux.

Use one password-required sudo account and one without sudo rights.
With --su, use only the latter and a separate root su credential.
Credentials are read interactively. Only the disposable daemon
uses the full approval posture. No changes to the user's profiles or daemon.
"""
import argparse
import getpass
import json
import os
from pathlib import Path
import secrets
import socket
import subprocess
import tempfile
import time
import urllib.request


def check(helpers, address, port, known_hosts, accounts, root, su_password=None):
    keys = json.loads(known_hosts.read_text())
    trusted = {k: v for k, v in keys.items() if k.startswith(f"{address}:{port}|")}
    if not trusted:
        raise RuntimeError("Expected an existing trusted host key")
    (root / "known_hosts.json").write_text(json.dumps(trusted))
    (root / "approval_policies.toml").write_text('mode = "full"\n')
    token = secrets.token_hex(32)
    (root / "daemon.token").write_text(token)
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        addr = f"127.0.0.1:{listener.getsockname()[1]}"
    env = {k: v for k, v in os.environ.items() if not k.startswith("AGENT2SSH_")}
    env.update(AGENT2SSH_CONFIG_DIR=str(root), AGENT2SSH_AUTO_UNLOCK="0",
               AGENT2SSH_MASTER_PASSWORD=secrets.token_urlsafe(32),
               AGENT2SSH_SECRETS_BACKEND="encrypted", AGENT2SSH_DAEMON_ADDR=addr)
    source = "sudo_smoke"
    binding = secrets.token_hex(32)
    (root / "mcp_bindings.json").write_text(json.dumps({"keys": {source: binding}}))
    client = urllib.request.build_opener(urllib.request.ProxyHandler({}))

    passwords = [password for _, password in accounts.values()]
    if su_password is not None:
        assert su_password and su_password not in passwords
        passwords.append(su_password)

    def inspect(data):
        if any(password.encode() in data for password in passwords):
            raise AssertionError("Plain credential in output or profile")
        return data

    def api(path, method="GET", body=None, instance=None):
        headers = {"Authorization": "Bearer " + token, "Content-Type": "application/json"}
        if instance:
            headers["X-Agent2SSH-Workflow-Instance"] = instance
        request = urllib.request.Request(f"http://{addr}{path}", headers=headers, method=method,
                                         data=json.dumps(body).encode() if body is not None else None)
        with client.open(request, timeout=5) as response:
            return json.loads(inspect(response.read()))

    def cli(*args, data=b""):
        result = subprocess.run([helpers / "agent2ssh", *args, "--json"], input=data,
                                capture_output=True, env=env, timeout=20)
        inspect(result.stderr)
        return result.returncode, json.loads(inspect(result.stdout))

    for alias, (user, password) in accounts.items():
        assert cli("host", "add", alias, "--host", address, "--port", str(port),
                   "--user", user, "--password-stdin", data=password.encode())[0] == 0
    with (root / "daemon.log").open("wb") as log:
        proc = subprocess.Popen([helpers / "agent2ssh-daemon"], env=env, stdin=subprocess.DEVNULL,
                                stdout=log, stderr=subprocess.STDOUT)
        try:
            deadline = time.monotonic() + 10
            while True:
                try:
                    health = api("/health")
                    break
                except OSError:
                    assert proc.poll() is None and time.monotonic() < deadline
                    time.sleep(.05)
            assert health["pid"] == proc.pid and "sudo" in health["privilege_methods"]
            for alias, (user, _) in accounts.items():
                assert cli("exec", alias, "id -un")[1]["stdout"].strip() == user

            def collect(task, request_id):
                until = time.monotonic() + 25
                while not api("/tasks/" + task)["finished"]:
                    assert time.monotonic() < until
                    time.sleep(.1)
                assert cli("task", "lookup", request_id)[1]["task_id"] == task
                return api("/tasks/" + task + "/result")

            def execute(alias, command, request_id, method="sudo"):
                args = ("exec", alias, command, "--privileged", "--request-id", request_id, "--background")
                if method == "su":
                    args += ("--method", "su")
                task = cli(*args)[1]["task_id"]
                assert cli(*args)[1]["task_id"] == task
                return collect(task, request_id)

            def mcp(tool, alias, method="sudo"):
                request_id = f"{method}-{tool}-{alias}"
                args = dict(host=alias, command="id -u", privileged=True, method=method, request_id=request_id)
                call = {"id": 1, "jsonrpc": "2.0", "method": "tools/call",
                        "params": {"name": tool, "arguments": args}}
                result = subprocess.run([helpers / "agent2ssh-mcp"], env=dict(
                    env, AGENT2SSH_SOURCE=source, AGENT2SSH_BINDING_KEY=binding
                ), input=(json.dumps(call) + "\n").encode(), capture_output=True, timeout=15)
                inspect(result.stderr)
                reply = json.loads(inspect(result.stdout))["result"]["structuredContent"]
                return collect(reply["task_id"], request_id)

            if su_password is not None:
                assert "su" in health["privilege_methods"]
                verify_su(api, health["instance_id"], su_password, execute, mcp, cli, accounts["denied"][0], root)
            else:
                allowed = execute("allowed", "id -u", "sudo-allowed")
                assert allowed["command_started"] == "yes" and allowed["result"]["exit_code"] == 0
                assert allowed["result"]["stdout"].strip() == "0"
                # Verify sudoers saw the approved business argv, not a launcher.
                direct = execute("allowed", "printenv SUDO_COMMAND", "sudo-argv")
                argv = direct["result"]["stdout"].strip().split()
                assert len(argv) == 2 and Path(argv[0]).name == "printenv" and argv[1] == "SUDO_COMMAND"
                denied = execute("denied", "id -u", "sudo-denied")
                assert denied["command_started"] == "no" and denied["error"]["code"] == "authentication_failed"
                assert not denied.get("result") and not denied["outcome_unknown"]
                # Even a prompt-like command result is only ordinary business output.
                echo = execute("allowed", "printf 'Password: '", "sudo-output")
                assert echo["result"]["stdout"] == "Password: " and not echo["result"]["stderr"]
                empty = execute("allowed", "cat", "sudo-eof")
                assert empty["result"]["exit_code"] == 0 and not empty["result"]["stdout"]
                failure = execute("allowed", "false", "sudo-nonzero")
                assert failure["command_started"] == "yes" and failure["result"]["exit_code"] == 1
                for tool in ("ssh_exec", "ssh_task_start"):
                    ok = mcp(tool, "allowed")
                    assert ok["command_started"] == "yes" and ok["result"]["exit_code"] == 0
                    assert ok["result"]["stdout"].strip() == "0"
                    refused = mcp(tool, "denied")
                    assert refused["command_started"] == "no" and not refused.get("result")
                    assert refused["error"]["code"] == "authentication_failed"
                assert len(api("/tasks")["tasks"]) == 10
                audit = (root / "audit.jsonl").read_text()
                for row in api("/tasks")["tasks"]:
                    assert audit.count("credential use login_password task " + row["task_id"]) == 1
        finally:
            if proc.poll() is None:
                proc.terminate()
            proc.wait(timeout=10)
    for path in root.rglob("*"):
        if path.is_file():
            inspect(path.read_bytes())
    print("PASS CLI and MCP", "su" if su_password is not None else "sudo",
          "identity, duplicate receipts, prompt-like output, stdin EOF, nonzero exit and credential checks")


def verify_su(api, instance, password, execute, mcp, cli, login, root):
    route = "/desktop/host-privileges"

    def state():
        return api(route + "/state", "POST", {"host": "denied"}, instance)

    def configure(action):
        host = next(h for h in api("/hosts") if h["name"] == "denied")
        write = dict(intent="update", original_name="denied", expected=host, host=host)
        body = dict(write=write, expected_revision=state()["revision"], action=action)
        if action == "replace":
            body["replacement"] = password
        api(route, "PUT", body, instance)

    def refused(result):
        assert result["command_started"] == "no" and not result.get("result")
        assert result["error"]["code"] == "authentication_failed" and not result["outcome_unknown"]

    def succeeded(result):
        assert result["command_started"] == "yes" and result["result"]["exit_code"] == 0
        assert result["result"]["stdout"].strip() == "0" and not result["result"]["stderr"]

    assert state()["su_password"] == "not_configured"
    refused(execute("denied", "id -u", "su-missing", "su"))
    configure("replace")
    assert state()["su_password"] == "configured"
    # A configured su secret must never make a default sudo request succeed.
    refused(execute("denied", "id -u", "sudo-denied"))
    succeeded(execute("denied", "id -u", "su-uid", "su"))
    for tool in ("ssh_exec", "ssh_task_start"):
        succeeded(mcp(tool, "denied", "su"))
    echo = execute("denied", "printf 'Password: '", "su-output", "su")
    assert echo["result"]["stdout"] == "Password: " and not echo["result"]["stderr"]
    empty = execute("denied", "cat", "su-eof", "su")
    assert empty["result"]["exit_code"] == 0 and not empty["result"]["stdout"]
    failure = execute("denied", "false", "su-nonzero", "su")
    assert failure["command_started"] == "yes" and failure["result"]["exit_code"] == 1
    stderr = execute("denied", "ls /nonexistent-" + secrets.token_hex(12), "su-stderr", "su")
    assert stderr["result"]["stderr"] and not stderr["result"]["stdout"]
    assert stderr["result"]["exit_code"] != 0
    assert cli("exec", "denied", "id -un")[1]["stdout"].strip() == login
    configure("clear")
    assert state()["su_password"] == "not_configured"
    refused(execute("denied", "id -u", "su-cleared", "su"))
    tasks = api("/tasks")["tasks"]
    assert len(tasks) == 10
    audit = [json.loads(line) for line in (root / "audit.jsonl").read_text().splitlines()]
    for row in tasks:
        assert row["approval"] == "mode_skipped"
        task = row["task_id"]
        purpose = "login_password" if row["request_id"] == "sudo-denied" else "su_password"
        expected = "missing" if row["request_id"] in ("su-missing", "su-cleared") else "sent"
        events = [(event["command"], event["reason"]) for event in audit
                  if event["command"].startswith("credential use ") and event["command"].endswith(task)]
        assert events == [(f"credential use {purpose} task {task}", expected)]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("helpers", type=Path)
    parser.add_argument("host")
    parser.add_argument("--port", type=int, default=22)
    parser.add_argument("--known-hosts", type=Path, default=Path.home() / ".agent2ssh/known_hosts.json")
    parser.add_argument("--su", action="store_true", help="Check explicit su on the non-sudo account")
    args = parser.parse_args()
    if not __debug__:
        raise SystemExit("Run with assertions enabled")
    accounts = {role: (input(role + " username: "), getpass.getpass(role + " password: "))
                for role in (("denied",) if args.su else ("allowed", "denied"))}
    su_password = getpass.getpass("su target password: ") if args.su else None
    with tempfile.TemporaryDirectory(prefix="a2s-sudo-") as folder:
        check(args.helpers.resolve(), args.host, args.port, args.known_hosts, accounts, Path(folder), su_password)


if __name__ == "__main__":
    main()
