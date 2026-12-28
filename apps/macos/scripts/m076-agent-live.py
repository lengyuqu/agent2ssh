#!/usr/bin/env python3
"""Run two same-host MCP calls through an isolated approval daemon and a real SSH target."""
import argparse
import json
from pathlib import Path
import runpy
import secrets
import shlex
import subprocess
import time

HERE = Path(__file__).resolve().parent
FIXTURE = runpy.run_path(str(HERE / "execution-fixture.py"))
SOURCE = "m076_agent"
MARKER = "A2S_PM03_M076_"


def launch(helpers, root, env, label, host="beta"):
    # Only provision a temporary binding for the synthetic profile.
    assert root.parent == Path("/private/tmp") and root.name.startswith("a2s-pm03-")
    profile = root / "profile"
    assert profile == Path(env["AGENT2SSH_CONFIG_DIR"])
    bindings = profile / "mcp_bindings.json"
    if not bindings.exists():
        with bindings.open("x") as output:
            json.dump({"keys": {SOURCE: secrets.token_hex(32)}}, output)
    key = json.loads(bindings.read_text())["keys"][SOURCE]
    child_env = env | {"AGENT2SSH_SOURCE": SOURCE, "AGENT2SSH_BINDING_KEY": key}
    marker_file = shlex.quote(str(root / host / "remote" / "m076-markers"))
    command = f"echo {MARKER}{label} >> {marker_file}"
    payload = {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
               "params": {"name": "ssh_exec", "arguments": {"host": host, "command": command,
                          "reason": "M076 " + label}}}
    child = subprocess.Popen([helpers / "agent2ssh-mcp"], cwd=root, env=child_env,
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    child.stdin.write(json.dumps(payload) + "\n")
    child.stdin.flush()
    return command, child


def collect(child, accepted):
    try:
        output, _ = child.communicate(timeout=30)
        response = json.loads(output)
        assert child.returncode == 0 and response["id"] == 1
        result = response["result"]
        text = result["content"][0]["text"]
        if accepted:
            assert not result.get("isError") and "exit_code: 0" in text, text
        else:
            assert result.get("isError") and "reject" in text.lower(), text
    finally:
        if child.poll() is None:
            child.terminate()
            child.wait(timeout=5)


def inspect(fx, path):
    status, data = FIXTURE["request"](fx, "GET", path, timeout=8)
    assert status == 200, (path, status)
    return data


def run(app):
    helpers = app.resolve() / "Contents/Helpers"
    with FIXTURE["Fixture"](app, sftp=True) as fx:
        calls = {}
        try:
            for label in ("ALLOW", "DENY"):
                calls[label] = launch(helpers, fx.root, fx.env, label)
            deadline = time.monotonic() + 15
            while True:
                rows = inspect(fx, "/approvals")
                pending = {row["command"]: row for row in rows if row["status"] == "pending"}
                if all(cmd in pending for cmd, _ in calls.values()):
                    break
                assert time.monotonic() < deadline, "Both MCP approval cards must be pending together"
                time.sleep(0.05)
            ids = {}
            for label, (cmd, _) in calls.items():
                row = pending[cmd]
                assert row["host"] == "beta" and row["context"]["source"] == SOURCE
                ids[label] = row["id"]
            assert len(set(ids.values())) == 2
            marker = fx.root / "beta/remote/m076-markers"
            assert not marker.exists()
            for label, decision in (("DENY", "reject"), ("ALLOW", "approve")):
                status, _ = FIXTURE["request"](fx, "POST", f"/approvals/{ids[label]}/{decision}", {})
                assert status == 200, (label, status)
                collect(calls[label][1], label == "ALLOW")
                if label == "DENY":
                    assert not marker.exists()
                    assert any(row["id"] == ids["ALLOW"] and row["status"] == "pending"
                               for row in inspect(fx, "/approvals"))
            assert marker.read_text().splitlines() == [MARKER + "ALLOW"]
            decisions = {row["id"]: row["status"] for row in inspect(fx, "/approvals")}
            assert decisions[ids["ALLOW"]] == "approved" and decisions[ids["DENY"]] == "rejected"
            rows = inspect(fx, "/audit?limit=100&search=" + MARKER)
            # Audit may redact the temporary destination. Only this fixture
            # owns these unique command markers. They are not real join keys.
            assert len(rows) == 2 and len({row["id"] for row in rows}) == 2
            for label in calls:
                prefix = f"echo {MARKER}{label} >> "
                matches = [row for row in rows if row["command"].startswith(prefix) and row["host"] == "beta"
                           and row["source"] == SOURCE and row["action"] == "exec"]
                assert len(matches) == 1, label
                if label == "DENY":
                    assert matches[0]["decision"] == "rejected" and matches[0].get("exit_code") is None
                else:
                    assert matches[0]["decision"] == "approved" and matches[0]["exit_code"] == 0
            print("PASS two simultaneous MCP approvals on beta, independent decisions, one SSH write, two audit outcomes")
        finally:
            for _, child in calls.values():
                if child.poll() is None:
                    child.terminate()
                    child.wait(timeout=5)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    run(parser.parse_args().app)
