#!/usr/bin/env python3
"""PM03 isolated fixture: two loopback sshd targets, one unreachable target,
and a real daemon from the built native app.

`--check` exercises the daemon contracts and execution counting over HTTP.
`--live` additionally runs the Swift PM03LiveTests against the same fixture
and writes real window screenshots when `--evidence` is given.
"""
import argparse
import getpass
import json
import os
from pathlib import Path
import shlex
import socket
import subprocess
import sys
import tempfile
import threading
import time
from urllib.error import HTTPError, URLError
from urllib.parse import quote
from urllib.request import Request, urlopen

PROJECT = Path(__file__).resolve().parents[1]
DEFAULT_APP = PROJECT / ".build" / "Agent2SSH Native.app"


def reserve_port():
    sock = socket.socket()
    sock.bind(("127.0.0.1", 0))
    return sock


def wait_sshd(process, port, log_path):
    for _ in range(160):
        if process.poll() is not None:
            raise RuntimeError(f"sshd failed: {log_path.read_text()}")
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.1):
                return
        except OSError:
            time.sleep(0.05)
    raise RuntimeError("Timed out waiting for isolated sshd")


def wait_daemon(process, base_url, profile):
    for _ in range(240):
        if process.poll() is not None:
            raise RuntimeError("daemon exited before becoming ready")
        try:
            with urlopen(f"{base_url}/health", timeout=0.5) as response:
                health = json.load(response)
            recorded = int((profile / "daemon.pid").read_text().strip())
            if recorded == health["pid"] and Path(health["config_dir"]).resolve() == profile.resolve():
                return health
        except (URLError, OSError, ValueError, KeyError):
            pass
        time.sleep(0.05)
    raise RuntimeError("Fixture daemon did not become ready")


def make_fixture(root, profile, env, *, sftp=False):
    user = getpass.getuser()
    profile.mkdir(mode=0o700)
    for name in ("client",):
        subprocess.run(["/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "",
                        "-f", root / name], check=True)
    home = root / "home"
    home.mkdir(mode=0o700)

    log_path = root / "sshd.log"
    log = log_path.open("wb")
    hosts = []
    known_lines = []
    for suffix in ("alpha", "beta"):
        directory = root / suffix
        directory.mkdir()
        port_socket = reserve_port()
        port = port_socket.getsockname()[1]
        port_socket.close()
        subprocess.run(["/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "",
                        "-f", directory / "host_key"], check=True)
        shell = directory / "shell"
        shell.write_text(
            "#!/bin/sh\n"
            f"export A2S_HOST={suffix}\n"
            "if [ -n \"${SSH_ORIGINAL_COMMAND:-}\" ]; then\n"
            "  exec /bin/sh -c \"$SSH_ORIGINAL_COMMAND\"\n"
            "fi\n"
            "exec /bin/sh -i\n"
        )
        shell.chmod(0o700)
        config = directory / "sshd_config"
        config.write_text(f"""Port {port}
ListenAddress 127.0.0.1
HostKey {directory / 'host_key'}
PidFile {directory / 'sshd.pid'}
AuthorizedKeysFile {root / 'client.pub'}
StrictModes no
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
PermitUserRC no
AllowUsers {user}
AllowTcpForwarding no
GatewayPorts no
X11Forwarding no
SetEnv ZDOTDIR={directory} ENV=/dev/null
ForceCommand {shell}
""")
        if sftp:
            remote = directory / "remote"
            remote.mkdir()
            (remote / "palette-readonly.txt").write_text("fixture")
            with config.open("a") as stream:
                stream.write(f"Subsystem sftp /usr/libexec/sftp-server -d {remote}\n")
        process = subprocess.Popen(
            ["/usr/sbin/sshd", "-D", "-e", "-f", str(config)],
            env=env, stdout=log, stderr=log, start_new_session=True,
        )
        wait_sshd(process, port, log_path)
        public = (directory / "host_key.pub").read_text().split()[:2]
        known_lines.append(f"[127.0.0.1]:{port} {' '.join(public)}\n")
        hosts.append({"name": suffix, "host": "127.0.0.1", "port": port, "user": user,
                      "key_path": str(root / "client")})
        if suffix == "alpha":
            sshds = [process]
        else:
            sshds.append(process)
    dead = reserve_port()
    dead_port = dead.getsockname()[1]
    dead.close()
    hosts.append({"name": "unreachable", "host": "127.0.0.1", "port": dead_port,
                  "user": user, "key_path": str(root / "client")})
    (profile / "hosts.json").write_text(json.dumps({"schema_version": 1, "hosts": hosts}, indent=2))
    (profile / "approval_policies.toml").write_text(
        '[[policies]]\nname = "Approve PM03 marker commands"\nhosts = ["alpha", "beta"]\n'
        'command_pattern = "echo A2S_PM03_*"\nrequires_approval = true\nttl_secs = 30\n'
    )
    (profile / "execution_limits.toml").write_text(
        "window_secs = 60\n"
        "default_source_per_minute = 1000\n"
        "default_host_per_minute = 1000\n"
        "default_tag_per_minute = 1000\n"
        "default_source_max_sessions = 100\n"
        "default_host_max_sessions = 100\n"
        "default_tag_max_sessions = 100\n"
    )
    (root / "known_hosts").write_text("".join(known_lines))
    return hosts, sshds, log


def make_env(root, profile, addr):
    stub_bin = root / "bin"
    stub_bin.mkdir(mode=0o700, exist_ok=True)
    security = stub_bin / "security"
    security.write_text("#!/bin/sh\nexit 1\n")
    security.chmod(0o700)
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("AGENT2SSH_", "SSH_"))}
    env.update({
        "HOME": str(root / "home"),
        "AGENT2SSH_CONFIG_DIR": str(profile),
        "AGENT2SSH_DAEMON_ADDR": addr,
        "AGENT2SSH_AUTO_UNLOCK": "0",
        "PATH": f"{stub_bin}:{os.environ.get('PATH', os.defpath)}",
        "AGENT2SSH_PM03_ROOT": str(root),
    })
    return env


class Fixture:
    def __init__(self, app, evidence=None, *, sftp=False):
        self.sftp = sftp
        self.app = app.resolve()
        self.evidence = evidence
        self.scratch = tempfile.TemporaryDirectory(prefix="a2s-pm03-", dir="/private/tmp")
        self.root = Path(self.scratch.name)
        self.profile = self.root / "profile"
        self.token = None
        self.addr = None
        self.daemon = None
        self.sshds = []

    def __enter__(self):
        with reserve_port() as daemon_socket:
            daemon_port = daemon_socket.getsockname()[1]
        self.addr = f"127.0.0.1:{daemon_port}"
        env = make_env(self.root, self.profile, self.addr)
        self.hosts, self.sshds, _ = make_fixture(self.root, self.profile, env, sftp=self.sftp)
        env["AGENT2SSH_NATIVE_CLI"] = str(self.app / "Contents/Helpers/agent2ssh")
        if self.evidence:
            self.evidence.mkdir(parents=True, exist_ok=True)
        subprocess.run(
            [str(self.app / "Contents/Helpers/agent2ssh"), "known-hosts", "import",
             "--path", str(self.root / "known_hosts")],
            env=env, check=True, stdout=subprocess.DEVNULL,
        )
        log = (self.root / "daemon.log").open("wb")
        self.daemon = subprocess.Popen(
            [str(self.app / "Contents/Helpers/agent2ssh-daemon")], env=env,
            stdout=log, stderr=log,
        )
        self.env = env
        wait_daemon(self.daemon, f"http://{self.addr}", self.profile)
        self.token = (self.profile / "daemon.token").read_text().strip()
        return self

    def __exit__(self, *exc):
        if self.daemon:
            self.daemon.terminate()
            try:
                self.daemon.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.daemon.kill()
        for process in self.sshds:
            if process.poll() is None:
                try:
                    os.killpg(process.pid, 15)
                except OSError:
                    pass
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
        self.scratch.cleanup()


def request(fixture, method, path, body=None, timeout=90):
    data = None if body is None else json.dumps(body).encode()
    req = Request(f"http://{fixture.addr}{path}", data=data, method=method)
    req.add_header("Authorization", f"Bearer {fixture.token}")
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urlopen(req, timeout=timeout) as response:
            raw = response.read()
            return response.status, (json.loads(raw) if raw else None)
    except HTTPError as error:
        raw = error.read()
        try:
            payload = json.loads(raw)
        except Exception:
            payload = raw.decode(errors="replace")
        return error.code, payload


def assert_ok(status, payload, label):
    assert 200 <= status < 300, f"{label}: HTTP {status} {payload}"
    return payload


def check(fixture):
    host = fixture.hosts[0]["name"]
    second = fixture.hosts[1]["name"]
    dead = fixture.hosts[2]["name"]
    status, health = request(fixture, "GET", "/health")
    assert_ok(status, health, "health")
    caps = set(health.get("capabilities") or [])
    assert "sftp.terminal.resume" in caps, caps
    print(f"PASS health {health['version']} capabilities include daemon P1")

    # SSH single: Chinese, multiline, stdin, stderr, nonzero
    payload = assert_ok(*request(fixture, "POST", "/exec", {
        "host": host, "command": "printf '中文输出\\n'; cat; printf 'line2\\n'",
        "stdin": "来自stdin\n", "source": "native",
    }), "exec chinese")
    assert payload["exit_code"] == 0 and "中文输出" in payload["stdout"] and "来自stdin" in payload["stdout"], payload
    nonzero = assert_ok(*request(fixture, "POST", "/exec", {
        "host": host, "command": "printf 'out\\n'; printf 'err\\n' >&2; exit 7", "source": "native",
    }), "exec nonzero")
    assert nonzero["exit_code"] == 7 and nonzero["stdout"] == "out\n" and nonzero["stderr"] == "err\n", nonzero
    local = assert_ok(*request(fixture, "POST", "/local-exec", {
        "host": "local", "command": "printf '本地输出\\n'; cat", "stdin": "本地输入\n", "source": "native",
    }), "local exec")
    assert local["host"] == "local" and local["exit_code"] == 0 and "本地输出" in local["stdout"], local
    cut = assert_ok(*request(fixture, "POST", "/exec", {
        "host": host, "command": "awk 'BEGIN { for (i = 0; i < 1200000; i++) printf \"a\" }'",
        "max_output_bytes": 1048576, "source": "native",
    }), "truncated exec")
    assert cut["truncated"] is True and cut["dropped_bytes"] > 0, cut
    timeout_status, timeout_payload = request(fixture, "POST", "/exec", {
        "host": host, "command": "sleep 3", "timeout_secs": 1, "source": "native",
    })
    assert timeout_status == 400 and "timed out" in str(timeout_payload).lower(), (timeout_status, timeout_payload)
    assert timeout_payload["timed_out"] is True
    assert isinstance(timeout_payload["process_stopped"], bool)
    assert timeout_payload["details"]["outcome_unknown"] == (not timeout_payload["process_stopped"])
    print("PASS single exec: Chinese/multiline/stdin/stderr/nonzero/truncate/timeout")

    # Batch partial failure and client-side compare proof against daemon /exec/compare
    counter = fixture.root / "counter.txt"
    command = (f"printf 'run\\n' >> {shlex.quote(str(counter))}; "
               "printf 'host=%s\\n' \"$A2S_HOST\"; "
               "if [ \"$A2S_HOST\" = beta ]; then printf 'beta-err\\n' >&2; exit 4; fi")
    preview = assert_ok(*request(fixture, "POST", "/exec/preview", {
        "hosts": [host, second, dead], "command": command, "timeout_secs": 20,
    }), "exec preview")
    assert preview["overall_risk"] in ("low", "medium") and len(preview["targets"]) == 3, preview
    batch = assert_ok(*request(fixture, "POST", "/exec-multi", {
        "hosts": [host, second, dead], "command": command, "strategy": {"concurrency": 2},
        "source": "native",
    }), "exec multi")
    assert batch["total_hosts"] == 3 and batch["successful"] == 1 and batch["failed"] == 2, batch
    assert batch["skipped"] == 0 and sum(r["result"] is not None for r in batch["results"]) == 2
    by_host = {row["host"]: row for row in batch["results"]}
    assert by_host[host]["result"]["stdout"] == "host=alpha\n"
    assert by_host[second]["result"]["exit_code"] == 4 and by_host[second]["result"]["stderr"] == "beta-err\n"
    assert by_host[dead]["result"] is None and by_host[dead]["error"]
    assert counter.read_text().count("run") == 2, counter.read_text()
    status, audit = request(fixture, "GET", "/audit?limit=200&search=counter.txt")
    assert status == 200 and sorted(row["host"] for row in audit) == sorted([host, second, dead]), audit
    assert {row["host"]: row.get("exit_code") for row in audit} == {host: 0, second: 4, dead: None}
    # A client that called /exec/compare would run the command again.
    comparison = assert_ok(*request(fixture, "POST", "/exec/compare", {
        "hosts": [host, second], "command": command, "force": False,
    }), "exec compare")
    assert comparison["hosts_count"] == 2
    assert counter.read_text().count("run") == 4, "daemon /exec/compare executes again; clients must compare locally"
    print("PASS batch partial failure; daemon /exec/compare re-executes (2 -> 4 lines), so client must not call it")

    # Ping
    pings = assert_ok(*request(fixture, "POST", "/ping", {
        "hosts": [host, dead], "timeout_secs": 4,
    }), "ping")
    ping_by_host = {row["host"]: row for row in pings}
    assert ping_by_host[host]["reachable"] is True and ping_by_host[host]["latency_ms"] is not None
    assert ping_by_host[dead]["reachable"] is False and ping_by_host[dead]["error"]
    print("PASS ping reachable/unreachable over SSH connect semantics")

    # Risk, preview and policy routes
    risk = assert_ok(*request(fixture, "POST", "/risk/check", {"command": "echo hi"}), "risk check")
    assert risk["risk_level"] == "low", risk
    blocked = assert_ok(*request(fixture, "POST", "/risk/check", {"command": "rm -rf /"}), "risk blocked")
    assert blocked["risk_level"] == "blocked", blocked
    policy = assert_ok(*request(fixture, "GET", f"/hosts/{quote(host)}/policy"), "host policy")
    assert policy["host"] == host and policy["medium"] in ("required", "auto", "conditional"), policy
    print("PASS risk check, exec preview and host policy")

    # Approval approve/reject while /exec blocks in a background request
    def approval_flow(command_text, approve):
        result = {}
        def call():
            result["value"] = request(fixture, "POST", "/exec", {
                "host": host, "command": command_text, "source": "native",
            })
        thread = threading.Thread(target=call, daemon=True)
        thread.start()
        deadline = time.time() + 15
        card = None
        while time.time() < deadline:
            status, approvals = request(fixture, "GET", "/approvals")
            if status == 200:
                card = next((a for a in approvals if a["command"] == command_text and a["status"] == "pending"), None)
                if card:
                    break
            time.sleep(0.05)
        assert card, f"approval card appeared for {command_text}"
        status, _ = request(fixture, "POST", f"/approvals/{card['id']}/{'approve' if approve else 'reject'}", {})
        assert status == 200
        thread.join(timeout=30)
        assert not thread.is_alive()
        return result["value"]

    allow_status, allow_payload = approval_flow("echo A2S_PM03_ALLOW", True)
    assert allow_status == 200 and allow_payload["stdout"].strip() == "A2S_PM03_ALLOW", allow_payload
    deny_status, deny_payload = approval_flow("echo A2S_PM03_DENY", False)
    assert deny_status == 403 and "reject" in str(deny_payload).lower(), (deny_status, deny_payload)
    print("PASS approval approve returns result; reject refuses execution")

    # Gate pause/resume
    assert_ok(*request(fixture, "POST", "/gate/pause", {"reason": "pm03 fixture"}), "gate pause")
    gate_status, gate_payload = request(fixture, "POST", "/exec", {
        "host": host, "command": "echo should-not-run", "source": "native",
    })
    assert gate_status == 423, (gate_status, gate_payload)
    assert_ok(*request(fixture, "POST", "/gate/resume", {"reason": "pm03 fixture"}), "gate resume")
    resumed = assert_ok(*request(fixture, "POST", "/exec", {
        "host": host, "command": "echo resumed", "source": "native",
    }), "exec after resume")
    assert resumed["stdout"].strip() == "resumed"
    print("PASS gate pause rejects 423; resume runs again")

    # Audit records the real executions
    status, audit = request(fixture, "GET", "/audit?limit=200&search=host%3D%25s")
    assert status == 200 and isinstance(audit, list) and len(audit) >= 2, (status, audit)
    print(f"PASS audit has {len(audit)} entries for the batch command")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=DEFAULT_APP)
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--live", action="store_true")
    parser.add_argument("--evidence", type=Path, default=None)
    args = parser.parse_args()
    if args.live:
        with Fixture(args.app, args.evidence) as fixture:
            env = dict(fixture.env)
            env["AGENT2SSH_PM03_ROOT"] = str(fixture.root)
            env["AGENT2SSH_CONFIG_DIR"] = str(fixture.profile)
            env["AGENT2SSH_DAEMON_ADDR"] = fixture.addr
            env["AGENT2SSH_NATIVE_CLI"] = str(args.app / "Contents/Helpers/agent2ssh")
            if args.evidence:
                env["AGENT2SSH_PM03_RENDER_DIR"] = str(args.evidence)
            result = subprocess.run(
                ["swift", "test", "--package-path", str(PROJECT),
                 "--disable-automatic-resolution", "--filter", "PM03LiveTests"],
                env=env,
            )
            if result.returncode != 0:
                raise SystemExit(result.returncode)
            if args.evidence:
                shots = sorted(p.name for p in args.evidence.glob("pm03-*.png"))
                print("PM03 screenshots:", ", ".join(shots))
    if args.check:
        with Fixture(args.app, args.evidence) as fixture:
            check(fixture)
    if not args.check and not args.live:
        parser.error("Choose --check and/or --live")


if __name__ == "__main__":
    main()
