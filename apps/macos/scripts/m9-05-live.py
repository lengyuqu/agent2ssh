#!/usr/bin/env python3
"""Exercise bundled execution and version contracts over isolated loopback services."""

import argparse
from contextlib import ExitStack, contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import secrets
import subprocess
import tempfile
import threading
import time
from urllib.request import ProxyHandler, Request, build_opener

from smoke import fixture_daemon, fixture_environment, make_fixture, release, reserve_port, wait_sshd


@contextmanager
def services(helpers):
    with tempfile.TemporaryDirectory(prefix="a2sm905-", dir="/private/tmp") as scratch, ExitStack() as stack:
        root = Path(scratch)
        with reserve_port() as ssh_socket, reserve_port() as daemon_socket:
            ssh_port = ssh_socket.getsockname()[1]
            address = f"127.0.0.1:{daemon_socket.getsockname()[1]}"
            profile, config = make_fixture(root, ssh_port)
        env = fixture_environment(root, profile, address)
        env["NO_PROXY"] = "127.0.0.1,localhost"
        env["no_proxy"] = env["NO_PROXY"]
        env["TMPDIR"] = str(root)
        ssh_log = root / "sshd.log"
        daemon_log = root / "daemon.log"
        token = secrets.token_hex(32)
        token_path = profile / "daemon.token"
        token_path.touch(mode=0o600)
        token_path.write_text(token)
        try:
            with ssh_log.open("w") as output:
                ssh = subprocess.Popen(
                    ["/usr/sbin/sshd", "-D", "-e", "-f", config],
                    env=env, stdout=output, stderr=output, start_new_session=True,
                )
            stack.callback(release, ssh, True)
            wait_sshd(ssh, ssh_port, ssh_log)
            run_cli(helpers, env, "known-hosts", "import", "--path", root / "known_hosts", parse=False)
            with daemon_log.open("w") as output:
                daemon = subprocess.Popen(
                    [helpers / "agent2ssh-daemon"], env=env, stdout=output, stderr=output,
                )
            stack.callback(release, daemon)
            origin = "http://" + address
            for _ in range(120):
                if daemon.poll() is not None:
                    raise RuntimeError("Fixture daemon exited before becoming ready")
                if fixture_daemon(origin, profile) == daemon.pid:
                    break
                time.sleep(0.05)
            else:
                raise RuntimeError("Fixture daemon health identity was not verified")

            opener = build_opener(ProxyHandler({}))

            def request(path, body=None):
                assert daemon.poll() is None and fixture_daemon(origin, profile) == daemon.pid
                command = None if body is None else json.dumps(body).encode()
                headers = {"Content-Type": "application/json", "Authorization": f"Bearer {token}"}
                with opener.open(Request(origin + path, data=command, headers=headers), timeout=25) as reply:
                    return json.load(reply)

            yield root, profile, env, origin, request
        except Exception:
            for log in [ssh_log, daemon_log]:
                if log.exists():
                    print(f"--- {log.name} ---\n{log.read_text()[-4000:]}", flush=True)
            raise


def run_cli(helpers, env, *args, parse=True):
    result = subprocess.run(
        [helpers / "agent2ssh", *args], env=env, capture_output=True, text=True, timeout=30,
    )
    if result.returncode:
        raise RuntimeError(f"Bundled CLI exited {result.returncode}: {result.stderr.strip()}")
    return json.loads(result.stdout) if parse else result.stdout


def check_exec(helpers, root, env, request):
    payload = b"\xef\xbb\xbf" + "第一行\r\nsecond\n\n".encode()
    stdin = root / "stdin UTF-8.txt"
    stdin.write_bytes(payload)
    echo = run_cli(helpers, env, "exec", "--json", "--stdin-file", stdin, "poc", "cat")
    assert echo["exit_code"] == 0 and echo["stdout"].encode() == payload, echo
    stdin.write_bytes(b"")
    empty = run_cli(helpers, env, "exec", "--json", "--stdin-file", stdin, "poc", "cat")
    assert empty["exit_code"] == 0 and empty["stdout"] == "", empty

    result = request("/exec", {
        "host": "poc", "command": "cat", "stdin": payload.decode(),
        "max_output_bytes": 13, "source": "native",
    })
    assert result["exit_code"] == 0 and result["truncated"], result
    # The odd cap gives six bytes to the head and seven to the tail.
    assert result["stdout"].encode() == payload[:6] + payload[-7:], result
    assert result["dropped_bytes"] == len(payload) - 13, result
    length = 1024 * 1024
    mib = request("/exec", {
        "host": "poc", "command": "/usr/bin/yes m9 | /usr/bin/head -c 1048704",
        "max_output_bytes": length, "source": "native",
    })
    assert mib["exit_code"] == 0 and mib["truncated"] and mib["dropped_bytes"] == 128
    assert len(mib["stdout"].encode()) == length
    print(f"PASS loopback SSH: {len(payload)} stdin bytes, empty file, exact cap 13, 1 MiB cap", flush=True)


@contextmanager
def health_fixtures(versions):
    class Health(BaseHTTPRequestHandler):
        def do_GET(self):
            parts = self.path.strip("/").split("/")
            if len(parts) != 2 or parts[1] != "health" or parts[0] not in versions:
                self.send_error(404)
                return
            version = versions[parts[0]]
            body = json.dumps({"ok": True} if version is None else {"ok": True, "version": version}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    with ThreadingHTTPServer(("127.0.0.1", 0), Health) as server:
        worker = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.1}, daemon=True)
        worker.start()
        try:
            yield f"http://127.0.0.1:{server.server_port}"
        finally:
            server.shutdown()
            worker.join(timeout=2)


def mcp_version(helpers, env, alias):
    message = {
        "jsonrpc": "2.0", "id": 1, "method": "tools/call",
        "params": {"name": "ssh_daemon_version_check", "arguments": {"alias": alias}},
    }
    result = subprocess.run(
        [helpers / "agent2ssh-mcp"], env=env, input=json.dumps(message) + "\n",
        capture_output=True, text=True, timeout=20, check=True,
    )
    response = json.loads(result.stdout.strip())
    assert "error" not in response and not response["result"].get("isError"), response
    content = response["result"]["content"]
    assert len(content) == 1 and content[0]["type"] == "text", response
    return json.loads(content[0]["text"])


def check_compatibility(helpers, profile, env, origin, request, legacy):
    local_version = request("/health")["version"]
    source = "m9-version-fixture"
    binding = secrets.token_hex(32)
    bindings = profile / "mcp_bindings.json"
    bindings.touch(mode=0o600)
    bindings.write_text(json.dumps({"keys": {source: binding}}))
    env = env | {
        "AGENT2SSH_M9_VERSION_FIXTURE_TOKEN": (profile / "daemon.token").read_text(),
        "AGENT2SSH_MCP_TOOLS": "all",
        "AGENT2SSH_SOURCE": source,
        "AGENT2SSH_BINDING_KEY": binding,
    }
    major, minor, *_ = (int(part) for part in local_version.split("-", 1)[0].split("."))
    cases = {
        "current": (local_version, "matching_protocol", True),
        "patch": (f"v{major}.{minor}.999", "matching_protocol", True),
        "minor": (f"{major}.{minor + 1}.0", "minor_difference", True),
        "major": (f"{major + 1}.{minor}.0", "major_mismatch", False),
        "invalid": ("synthetic-invalid-version", "invalid_remote_version", False),
        "missing": (None, "unknown_remote_version", True),
    }
    with health_fixtures({alias: case[0] for alias, case in cases.items() if alias != "current"}) as fixtures:
        registry = profile / "remotes.toml"
        registry.touch(mode=0o600)
        registry.write_text("".join(
            f'[[remotes]]\nalias = "{alias}"\nurl = "{origin if alias == "current" else fixtures + "/" + alias}"\n'
            'token_env = "AGENT2SSH_M9_VERSION_FIXTURE_TOKEN"\n'
            for alias in cases
        ))
        catalog = {row["alias"]: row for row in run_cli(helpers, env, "daemon", "list", "--json")}
        for alias, (remote_version, status, expected) in cases.items():
            daemon = request("/version-check/" + alias)
            assert daemon["local_version"] == local_version and daemon["remote_version"] == remote_version, daemon
            assert daemon["compatible"] == expected and daemon.get("message"), daemon
            if not legacy:
                assert daemon["status"] == status, daemon
                cli = run_cli(helpers, env, "daemon", "version-check", f"--alias={alias}", "--json")
                assert cli == daemon, (cli, daemon)
            assert catalog[alias]["version_compatibility"] == daemon, (catalog[alias], daemon)
            assert mcp_version(helpers, env, alias) == daemon, alias
            print(f"PASS version {alias}: {daemon.get('status', 'legacy')} · compatible={expected}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", required=True, type=Path)
    parser.add_argument("--legacy", action="store_true", help="Exercise a pre-M9 baseline's existing version surfaces")
    args = parser.parse_args()
    helpers = args.app.resolve() / "Contents/Helpers"
    for binary in ["agent2ssh", "agent2ssh-daemon", "agent2ssh-mcp"]:
        if not (helpers / binary).is_file():
            parser.error(f"Missing bundled helper {binary} in {helpers}")
    with services(helpers) as (root, profile, env, origin, request):
        check_exec(helpers, root, env, request)
        check_compatibility(helpers, profile, env, origin, request, args.legacy)


if __name__ == "__main__":
    main()
