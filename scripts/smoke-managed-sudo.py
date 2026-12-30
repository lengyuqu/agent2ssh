#!/usr/bin/env python3
"""Live smoke test for two dedicated password-authenticated Linux accounts.

Use a known host with one password-required sudo account and one without
sudo rights. Credentials are read interactively. Only the disposable daemon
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


def check(helpers, address, port, known_hosts, accounts, root):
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

    def inspect(data):
        if any(password.encode() in data for user, password in accounts.values()):
            raise AssertionError("Plain credential in output or profile")
        return data

    def read(path):
        request = urllib.request.Request(f"http://{addr}{path}", headers={"Authorization": "Bearer " + token})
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
                    health = read("/health")
                    break
                except OSError:
                    assert proc.poll() is None and time.monotonic() < deadline
                    time.sleep(.05)
            assert health["pid"] == proc.pid and "sudo" in health["privilege_methods"]
            for alias, (user, _) in accounts.items():
                assert cli("exec", alias, "id -un")[1]["stdout"].strip() == user

            def collect(task, request_id):
                until = time.monotonic() + 25
                while not read("/tasks/" + task)["finished"]:
                    assert time.monotonic() < until
                    time.sleep(.1)
                assert cli("task", "lookup", request_id)[1]["task_id"] == task
                return read("/tasks/" + task + "/result")

            def execute(alias, command, request_id):
                args = ("exec", alias, command, "--privileged", "--request-id", request_id, "--background")
                task = cli(*args)[1]["task_id"]
                assert cli(*args)[1]["task_id"] == task
                return collect(task, request_id)

            def mcp(tool, alias):
                request_id = f"{tool}-{alias}"
                args = dict(host=alias, command="id -u", privileged=True, method="sudo", request_id=request_id)
                call = {"id": 1, "jsonrpc": "2.0", "method": "tools/call",
                        "params": {"name": tool, "arguments": args}}
                result = subprocess.run([helpers / "agent2ssh-mcp"], env=dict(
                    env, AGENT2SSH_SOURCE=source, AGENT2SSH_BINDING_KEY=binding
                ), input=(json.dumps(call) + "\n").encode(), capture_output=True, timeout=15)
                inspect(result.stderr)
                reply = json.loads(inspect(result.stdout))["result"]["structuredContent"]
                return collect(reply["task_id"], request_id)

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
            assert len(read("/tasks")["tasks"]) == 10
            audit = (root / "audit.jsonl").read_text()
            for row in read("/tasks")["tasks"]:
                assert audit.count("credential use login_password task " + row["task_id"]) == 1
        finally:
            if proc.poll() is None:
                proc.terminate()
            proc.wait(timeout=10)
    for path in root.rglob("*"):
        if path.is_file():
            inspect(path.read_bytes())
    print("PASS CLI and MCP sudo allow/deny, native argv, duplicate receipts, prompt-like output, stdin EOF, nonzero exit and credential checks")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("helpers", type=Path)
    parser.add_argument("host")
    parser.add_argument("--port", type=int, default=22)
    parser.add_argument("--known-hosts", type=Path, default=Path.home() / ".agent2ssh/known_hosts.json")
    args = parser.parse_args()
    if not __debug__:
        raise SystemExit("Run with assertions enabled")
    accounts = {role: (input(role + " username: "), getpass.getpass(role + " password: "))
                for role in ("allowed", "denied")}
    with tempfile.TemporaryDirectory(prefix="a2s-sudo-") as folder:
        check(args.helpers.resolve(), args.host, args.port, args.known_hosts, accounts, Path(folder))


if __name__ == "__main__":
    main()
