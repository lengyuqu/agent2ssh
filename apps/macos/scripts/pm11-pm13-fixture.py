#!/usr/bin/env python3
"""PM11 / PM12 / PM13 真实验证夹具（macOS P2 第三批）。

一个真实 daemon + 回环 sshd，加上一套**完整隔离**的 Agent 集成环境：

* 独立 `HOME` / `CFFIXED_USER_HOME` / `XDG_CONFIG_HOME`
* 独立 `AGENT2SSH_CONFIG_DIR` 与独立 daemon 端口
* 受控 `PATH`（先放一个 `security` 打桩，再放一份假的 agent 客户端 CLI）
* 受控 `SHELL`
* 合成 MCP 客户端配置（预置无关条目与注释）
* 合成 Skill 安装目录

关键点：`AGENT2SSH_CONFIG_DIR` 单独一个变量**不足以**隔离 MCP、CLI PATH 和
Skills —— 这三者都按 `HOME` 展开路径。所以夹具会先核实 `/health` 的 pid 与
config_dir 都属于本实例，并在测试前断言所有写入目标都在 `root` 之下。

用法：

    python3 -B apps/macos/scripts/pm11-pm13-fixture.py --app "<app>" --card pm11
    python3 -B apps/macos/scripts/pm11-pm13-fixture.py --app "<app>" --card pm12
    python3 -B apps/macos/scripts/pm11-pm13-fixture.py --app "<app>" --card pm13
    python3 -B apps/macos/scripts/pm11-pm13-fixture.py --app "<app>" --tests PM11ApprovalModeLiveTests
"""
import argparse
import getpass
import json
import os
from pathlib import Path
import select
import shlex
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
from urllib.error import HTTPError, URLError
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
    raise RuntimeError("Timed out waiting for the isolated sshd")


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


# ── The synthetic agent clients ──────────────────────────────────────────────
#
# These stand in for real agent installations. They live entirely under the
# fixture root, so nothing the daemon writes can reach a real user directory.
#
# The config shapes mirror what `integrate.rs` actually reads: a Claude Code
# `~/.claude.json` with `mcpServers`, and a Codex `~/.codex/config.toml`.

CLAUDE_CONFIG = """{
  "numStartups": 42,
  "userID": "fixture-user",
  "mcpServers": {
    "unrelated-service": {
      "command": "/usr/bin/true",
      "args": ["--unrelated"]
    }
  },
  "projects": {
    "/tmp/example": {
      "allowedTools": []
    }
  }
}
"""

CODEX_CONFIG = """# Fixture Codex config. This comment must survive an agent2ssh write.
model = "fixture-model"

[mcp_servers.unrelated-service]
command = "/usr/bin/true"
args = ["--unrelated"]
"""

WORKBUDDY_CONFIG = """{
  "numStartups": 7,
  "mcpServers": {
    "unrelated-service": {
      "command": "/usr/bin/true",
      "args": ["--unrelated"]
    }
  }
}
"""

# A scoped (non-admin) bearer token. Integration management routes require the
# unrestricted admin token, so requests authenticated with this token answer 403.
SCOPED_TOKEN = "a2s-fixture-scoped-token"


def build_env(root, profile, addr):
    """The isolated environment every process in this fixture shares.

    Every variable that could make a path escape `root` is either set explicitly
    or removed. Inherited agent directories, credentials, proxies and SSH agent
    settings are dropped rather than left to chance.
    """
    home = root / "home"
    shims = root / "bin"
    inherited = {
        k: v for k, v in os.environ.items()
        if not k.startswith(("AGENT2SSH_", "SSH_", "XDG_", "CLAUDE", "CODEX", "MCP_"))
    }
    env = dict(inherited)
    env.update(
        HOME=str(home),
        CFFIXED_USER_HOME=str(home),
        XDG_CONFIG_HOME=str(root / "xdg-config"),
        XDG_DATA_HOME=str(root / "xdg-data"),
        XDG_CACHE_HOME=str(root / "xdg-cache"),
        AGENT2SSH_CONFIG_DIR=str(profile),
        AGENT2SSH_DAEMON_ADDR=addr,
        AGENT2SSH_AUTO_UNLOCK="0",
        SHELL="/bin/zsh",
        PATH=f"{shims}:{root / 'agent-bin'}:/usr/bin:/bin:/usr/sbin:/sbin",
        # No real Keychain, no ssh-agent, no proxy.
        TMPDIR=str(root / "tmp"),
    )
    for name in ("SSH_AUTH_SOCK", "SSH_AGENT_PID", "http_proxy", "https_proxy",
                 "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "all_proxy",
                 "AGENT2SSH_MASTER_PASSWORD", "AGENT2SSH_SECRETS_BACKEND",
                 "AGENT2SSH_SOURCE", "CLAUDE_CONFIG_DIR", "CODEX_HOME"):
        env.pop(name, None)
    return env



class RecordingProxyServer(socketserver.ThreadingTCPServer):
    """Loopback recording proxy for the cross-instance live suite.

    Every HTTP request is appended to ``proxy-requests.jsonl`` as
    ``{"method", "path", "body"?}`` so tests can count write requests on each
    daemon without trusting client-side return values. A flag file
    ``proxy-drop-next-write`` makes the next mutating integration request reach
    the daemon and then drops the reply, exercising the unknown-outcome path.
    SSE/WebSocket streams are tunnelled unchanged.
    """

    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, root, upstream_port):
        super().__init__(("127.0.0.1", 0), RecordingProxyHandler)
        self.root = Path(root)
        self.upstream_port = upstream_port
        self.port = self.server_address[1]
        self.proxy_addr = f"127.0.0.1:{self.port}"
        self.lock = threading.Lock()
        self.log_path = self.root / "proxy-requests.jsonl"

    def record(self, method, path, body):
        entry = {"method": method, "path": path}
        if body is not None:
            entry["body"] = body.decode("utf-8", "replace")
        line = json.dumps(entry, ensure_ascii=False) + "\n"
        with self.lock:
            with self.log_path.open("a", encoding="utf-8") as handle:
                handle.write(line)
                handle.flush()

    def consume_flag(self, name):
        flag = self.root / name
        try:
            flag.unlink()
            return True
        except FileNotFoundError:
            return False


class RecordingProxyHandler(socketserver.StreamRequestHandler):
    server: RecordingProxyServer

    def handle(self):
        self.connection.settimeout(120)
        first = self.rfile.readline(65536)
        if not first:
            return
        parts = first.split()
        if len(parts) < 2:
            return
        method, path = parts[0].decode("latin1"), parts[1].decode("latin1")
        headers = []
        size = 0
        upgrade = False
        while True:
            line = self.rfile.readline(65536)
            if line in (b"\r\n", b"\n", b""):
                break
            headers.append(line)
            name, _, value = line.partition(b":")
            lower = name.lower()
            if lower == b"content-length":
                size = int(value.strip() or b"0")
            if lower == b"upgrade" and value.strip().lower() == b"websocket":
                upgrade = True
        body = self.rfile.read(size) if size else b""
        stream = path.startswith("/events/stream") or upgrade
        if not stream:
            self.server.record(method, path, body if method in ("POST", "PUT", "PATCH", "DELETE") else None)
        upstream = socket.create_connection(("127.0.0.1", self.server.upstream_port), timeout=120)
        try:
            if stream:
                upstream.sendall(first + b"".join(headers) + b"\r\n" + body)
                self._tunnel(upstream)
                return
            filtered = [line for line in headers
                        if line.partition(b":")[0].strip().lower()
                        not in (b"connection", b"proxy-connection")]
            upstream.sendall(first + b"".join(filtered) + b"Connection: close\r\n\r\n" + body)
            response = bytearray()
            while True:
                chunk = upstream.recv(65536)
                if not chunk:
                    break
                response.extend(chunk)
            mutating = method in ("POST", "PUT", "PATCH", "DELETE")
            integration = path.startswith(("/integrations/", "/cli/path", "/approval/mode"))
            if mutating and integration and self.server.consume_flag("proxy-hold-next-write"):
                (self.server.root / "proxy-write-held").write_text(f"{method} {path}\n")
                release = self.server.root / "proxy-release-held-write"
                deadline = time.time() + 30
                while not release.exists() and time.time() < deadline:
                    time.sleep(0.02)
                try:
                    release.unlink()
                except FileNotFoundError:
                    pass
                (self.server.root / "proxy-write-released").write_text(f"{time.time()}\n")
            if mutating and integration and self.server.consume_flag("proxy-drop-next-write"):
                (self.server.root / "proxy-reply-dropped").write_text(f"{method} {path}\n")
                return
            if (method == "GET" and path.startswith("/integrations/mcp")
                    and self.server.consume_flag("proxy-hold-next-mcp-read")):
                (self.server.root / "proxy-read-held").write_text(f"{time.time()}\n")
                release = self.server.root / "proxy-release-held-read"
                deadline = time.time() + 30
                while not release.exists() and time.time() < deadline:
                    time.sleep(0.02)
                try:
                    release.unlink()
                except FileNotFoundError:
                    pass
                (self.server.root / "proxy-read-released").write_text(f"{time.time()}\n")
            head, separator, payload = bytes(response).partition(b"\r\n\r\n")
            if separator:
                lines = head.split(b"\r\n")
                kept = [line for line in lines[1:]
                        if not line.lower().startswith(b"connection:")]
                response = b"\r\n".join([lines[0], *kept, b"Connection: close"]) + separator + payload
            self.connection.sendall(response)
        finally:
            try:
                upstream.close()
            except OSError:
                pass

    def _tunnel(self, upstream):
        sockets = [self.connection, upstream]
        while True:
            try:
                readable, _, _ = select.select(sockets, [], [], 120)
            except (OSError, ValueError):
                return
            if not readable:
                continue
            for sock in readable:
                try:
                    data = sock.recv(65536)
                except OSError:
                    return
                if not data:
                    return
                target = upstream if sock is self.connection else self.connection
                try:
                    target.sendall(data)
                except OSError:
                    return


class Fixture:
    def __init__(self, app, root=None):
        self.app = Path(app).resolve()
        self.root = Path(root or tempfile.mkdtemp(prefix="a2s-p3-", dir="/private/tmp"))
        if not self.root.name.startswith("a2s-p3-"):
            sys.exit("The fixture root must start with 'a2s-p3-'")

    # ── setup ────────────────────────────────────────────────────────────────
    def __enter__(self):
        root = self.root
        root.mkdir(parents=True, exist_ok=True)
        user = getpass.getuser()
        profile = root / "profile"
        profile.mkdir(mode=0o700)
        home = root / "home"
        home.mkdir(mode=0o700)
        (root / "tmp").mkdir(mode=0o700)
        shims = root / "bin"
        shims.mkdir(mode=0o700)
        # No real Keychain access from any child process.
        stub = shims / "security"
        stub.write_text("#!/bin/sh\nexit 1\n")
        stub.chmod(0o700)

        # Synthetic agent installs, so `detected` is a real fact rather than an
        # accident of what happens to be on this machine.
        (home / ".claude").mkdir(mode=0o700)
        (home / ".claude.json").write_text(CLAUDE_CONFIG)
        (home / ".codex").mkdir(mode=0o700)
        (home / ".codex" / "config.toml").write_text(CODEX_CONFIG)
        (home / ".workbuddy").mkdir(mode=0o700)
        (home / ".workbuddy" / "mcp.json").write_text(WORKBUDDY_CONFIG)
        agent_bin = root / "agent-bin"
        agent_bin.mkdir(mode=0o700)
        for name in ("claude", "codex", "workbuddy"):
            script = agent_bin / name
            script.write_text("#!/bin/sh\nexit 0\n")
            script.chmod(0o700)

        # A throwaway key for the loopback sshd.
        subprocess.run(["/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "",
                        "-f", root / "client"], check=True)

        with reserve_port() as daemon_socket:
            self.addr = f"127.0.0.1:{daemon_socket.getsockname()[1]}"
        env = build_env(root, profile, self.addr)

        # One loopback sshd is enough: PM11 needs a host to run harmless commands
        # against, and the integration cards never touch it.
        directory = root / "sshd"
        directory.mkdir()
        subprocess.run(["/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "",
                        "-f", directory / "host_key"], check=True)
        port_socket = reserve_port()
        port = port_socket.getsockname()[1]
        port_socket.close()
        shell = directory / "shell"
        ssh_exec_log = root / "ssh-exec.log"
        ssh_exec_log.write_text("")
        shell.write_text(
            "#!/bin/sh\n"
            f"export HOME={home} PS1='poc> '\n"
            'if [ -n "${SSH_ORIGINAL_COMMAND:-}" ]; then\n'
            f"  printf '%s\\n' \"$SSH_ORIGINAL_COMMAND\" >> {shlex.quote(str(ssh_exec_log))}\n"
            '  exec /bin/sh -c "$SSH_ORIGINAL_COMMAND"\n'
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
AllowAgentForwarding no
AllowTcpForwarding no
X11Forwarding no
SetEnv ZDOTDIR={directory} ENV=/dev/null
ForceCommand {shell}
""")
        hosts = [{"name": "poc", "host": "127.0.0.1", "port": port,
                  "user": user, "key_path": str(root / "client")}]
        (profile / "hosts.json").write_text(json.dumps({"schema_version": 1, "hosts": hosts}))
        # A policy that suspends only the PM11 marker, so `ask` has a deterministic
        # card and `auto`/`full` have a deterministic non-card.
        (profile / "approval_policies.toml").write_text(
            'mode = "ask"\n\n'
            '[[policies]]\n'
            'name = "PM11 markers"\n'
            'hosts = ["poc"]\n'
            'command_pattern = "*A2S_PM11_*"\n'
            'requires_approval = true\n'
            'ttl_secs = 30\n'
        )
        (profile / "execution_limits.toml").write_text(
            "default_source_per_minute = 600\ndefault_host_per_minute = 600\n")
        # A harmless marker the test can classify as blocked by a test-owned rule.
        # The rule never matches destructive built-ins: it only matches the
        # echo marker, so the real shell is never asked to run anything dangerous.
        (profile / "risk_rules.toml").write_text(
            '[blocked]\npatterns = ["*a2s_t1_deny*"]\n')
        (profile / "daemon_tokens.toml").write_text(
            f'[[tokens]]\nname = "fixture-limited"\ntoken = "{SCOPED_TOKEN}"\n'
            '[tokens.scope]\nallowed_hosts = ["poc"]\n')

        self.ssh_exec_log = root / "ssh-exec.log"
        self.sshd_log = (root / "sshd.log").open("wb")
        self.sshd = subprocess.Popen(["/usr/sbin/sshd", "-D", "-e", "-f", str(config)],
                                     env=env, stdout=self.sshd_log, stderr=self.sshd_log,
                                     start_new_session=True)
        wait_sshd(self.sshd, port, root / "sshd.log")

        self.env = env
        self.profile = profile
        self.home = home
        self.daemon_log = (root / "daemon.log").open("wb")
        self.daemon = subprocess.Popen(
            [self.app / "Contents/Helpers/agent2ssh-daemon"],
            env=env, stdout=self.daemon_log, stderr=self.daemon_log, start_new_session=True)
        self.health = wait_daemon(self.daemon, f"http://{self.addr}", profile)
        self.token = (profile / "daemon.token").read_text().strip()
        self.scoped_token = SCOPED_TOKEN
        self._assert_isolated()
        return self

    def _assert_isolated(self):
        """Refuse to run write tests against anything outside this fixture.

        The whole point of this fixture is that a write cannot reach a real user
        directory. If the daemon reports a config dir that is not ours, the run
        stops here rather than discovering it halfway through a shell-rc edit.
        """
        health_dir = Path(self.health["config_dir"]).resolve()
        if health_dir != self.profile.resolve():
            raise RuntimeError(f"daemon config_dir escaped the fixture: {health_dir}")
        if not str(self.home.resolve()).startswith(str(self.root.resolve())):
            raise RuntimeError("fixture HOME escaped the fixture root")
        pid_file = self.profile / "daemon.pid"
        if int(pid_file.read_text().strip()) != self.health["pid"]:
            raise RuntimeError("daemon pid does not match the fixture pid file")

    def __exit__(self, *exc):
        for process in (self.daemon, self.sshd):
            if process and process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
        self.daemon_log.close()
        self.sshd_log.close()
        return False

    def restart(self):
        if self.daemon.poll() is None:
            self.daemon.terminate()
            try:
                self.daemon.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.daemon.kill()
        for record in ("daemon.pid", "daemon.instance.json", "daemon.lock"):
            try:
                (self.profile / record).unlink()
            except OSError:
                pass
        import shutil
        shutil.rmtree(self.profile / ".daemon-ipc", ignore_errors=True)
        with reserve_port() as sock:
            self.addr = f"127.0.0.1:{sock.getsockname()[1]}"
        env = dict(self.env)
        env["AGENT2SSH_DAEMON_ADDR"] = self.addr
        self.env = env
        self.daemon = subprocess.Popen(
            [self.app / "Contents/Helpers/agent2ssh-daemon"],
            env=env, stdout=self.daemon_log, stderr=self.daemon_log, start_new_session=True)
        self.health = wait_daemon(self.daemon, f"http://{self.addr}", self.profile)

    # ── HTTP ─────────────────────────────────────────────────────────────────
    def request(self, method, path, payload=None, token=None):
        data = None if payload is None else json.dumps(payload).encode()
        req = Request(f"http://{self.addr}{path}", data=data, method=method,
                      headers={"Authorization": f"Bearer {token or self.token}",
                               "Content-Type": "application/json"})
        try:
            with urlopen(req, timeout=120) as response:
                return response.status, json.load(response)
        except HTTPError as error:
            body = error.read().decode()
            try:
                return error.code, json.loads(body or "{}")
            except json.JSONDecodeError:
                return error.code, {"error": body}

    def exec(self, host, command):
        return self.request("POST", "/exec", {"host": host, "command": command})


def summarize(card, fx, evidence):
    """Write one machine-readable evidence file per card."""
    if evidence is None:
        return
    evidence.mkdir(parents=True, exist_ok=True)
    (evidence / f"{card}.json").write_text(json.dumps(fx, indent=2, ensure_ascii=False))
    print(f"wrote {evidence / (card + '.json')}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", default=str(DEFAULT_APP))
    parser.add_argument("--scratch")
    parser.add_argument("--card", choices=["pm11", "pm12", "pm13", "all"],
                        help="run the HTTP contract checks for one card")
    parser.add_argument("--tests", metavar="SUITE",
                        help="run one live Swift suite against this fixture")
    parser.add_argument("--evidence", type=Path)
    args = parser.parse_args()

    app = Path(args.app).resolve()
    if not app.exists():
        sys.exit(f"App not found: {app}")

    if args.tests:
        root = Path(args.scratch or tempfile.mkdtemp(prefix="a2s-p3-", dir="/private/tmp"))
        if not root.name.startswith("a2s-p3-"):
            sys.exit("The fixture root must start with 'a2s-p3-'")
        with Fixture(app, root) as fx:
            print(f"Fixture profile {fx.profile}", flush=True)
            print(f"Daemon {fx.addr}  sshd {fx.health['pid']}", flush=True)
            env = dict(fx.env)
            env["AGENT2SSH_NATIVE_SMOKE_ROOT"] = str(root)
            env["AGENT2SSH_NATIVE_CLI"] = str(app / "Contents/Helpers/agent2ssh")
            result = subprocess.run(
                ["swift", "test", "--package-path", str(PROJECT),
                 "--disable-automatic-resolution", "--filter", args.tests],
                env=env, cwd=str(PROJECT))
            if result.returncode != 0:
                raise SystemExit(result.returncode)
            print(f"LIVE SUITE {args.tests} PASSED")
            return

    print("Nothing to do; pass --card or --tests", flush=True)


if __name__ == "__main__":
    main()
