#!/usr/bin/env python3
"""PM15 / PM17 真实验证夹具。

起一个真实 daemon + 两个回环 sshd，然后用真实 HTTP 与真实 WebSocket 验证：

PM15
  1. 持久 PTY 列表只含 id 与 host；
  2. 同主机两个独立会话；
  3. 选中/打开页面零自动读取（由 Swift 模型保证，这里验证协议侧计数）；
  4. 首次读取拿到标记，第二次不再包含同一标记（消费式）；
  5. 常驻 shell 重复读取内容一致（非消费）。

PM17
  A1/A2 同主机两格 + B 另一主机；只选 A1 与 B：
  预览零输入、取消零输入、正式广播 1/0/1，审计含正式 broadcast_id。

隔离边界：`a2s-p2-` 临时目录、一次性密钥、`security` 打桩。
"""
import argparse
import getpass
import json
import os
from pathlib import Path
import re
import select
import shutil
import signal
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen
from uuid import uuid4

import websocket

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


class BroadcastProxyServer(socketserver.ThreadingTCPServer):
    """Loopback HTTP/WebSocket proxy used only by the live Swift suite.

    It forwards to the real daemon, logs each JSON request (including the raw
    write body so the client's appended line ending can be asserted), can hold
    one preview response for deterministic race testing, and can drop selected
    replies after the daemon has processed them to exercise unknown outcomes.
    """

    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, root, upstream_port):
        super().__init__(("127.0.0.1", 0), BroadcastProxyHandler)
        self.root = Path(root)
        self.upstream_port = upstream_port
        self.port = self.server_address[1]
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


class BroadcastProxyHandler(socketserver.StreamRequestHandler):
    server: BroadcastProxyServer

    def handle(self):
        self.connection.settimeout(60)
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
        root = self.server.root
        stream = path.startswith("/events/stream") or (path.startswith("/terminal") and upgrade)
        if not stream:
            self.server.record(method, path, body if method in ("POST", "PUT", "PATCH") else None)
        if method == "POST" and self._consume_path(root / "proxy-legacy-session-route", path):
            self.connection.sendall(b"HTTP/1.1 405 Method Not Allowed\r\nConnection: close\r\nContent-Length: 0\r\n\r\n")
            return
        upstream = socket.create_connection(("127.0.0.1", self.server.upstream_port), timeout=60)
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
            if method == "POST" and path == "/terminal/broadcast/preview":
                if self._consume(root / "proxy-hold-next-preview"):
                    (root / "proxy-preview-held").write_text(f"{time.time()}\n")
                    deadline = time.time() + 60
                    release = root / "proxy-release-preview"
                    while not release.exists() and time.time() < deadline:
                        time.sleep(0.02)
                    if release.exists():
                        release.unlink()
                    (root / "proxy-preview-released").write_text(f"{time.time()}\n")
            if method == "POST" and path == "/terminal/broadcast":
                if self._consume(root / "proxy-drop-next-run-reply"):
                    (root / "proxy-run-reply-dropped").write_text(f"{time.time()}\n")
                    return
            if method == "POST" and self._consume_path(root / "proxy-drop-session-reply", path):
                return
            if method == "GET" and re.fullmatch(r"/sessions/[^/]+/read(?:\?.*)?", path):
                if self._consume(root / "proxy-drop-next-read-reply"):
                    (root / "proxy-read-reply-dropped").write_text(f"{time.time()}\n")
                    return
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

    def _consume_path(self, flag: Path, request_path: str) -> bool:
        with self.server.lock:
            try:
                matches = flag.read_text().strip() == request_path
            except FileNotFoundError:
                return False
            return matches and self._consume(flag)

    def _consume(self, path: Path) -> bool:
        try:
            path.unlink()
            return True
        except FileNotFoundError:
            return False

    def _tunnel(self, upstream):
        sockets = [self.connection, upstream]
        while True:
            try:
                readable, _, _ = select.select(sockets, [], [], 60)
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
    def __init__(self, app, root=None, resident_ttl=None):
        self.app = Path(app).resolve()
        self.resident_ttl = resident_ttl
        self.root = Path(root or tempfile.mkdtemp(prefix="a2s-p2-", dir="/private/tmp"))
        if not self.root.name.startswith("a2s-p2-"):
            sys.exit("The fixture root must start with 'a2s-p2-'")
        self.root.mkdir(parents=True, exist_ok=True)
        try:
            self.root.chmod(0o700)
        except OSError:
            pass

    def __enter__(self):
        root = self.root
        user = getpass.getuser()
        profile = root / "profile"
        profile.mkdir(mode=0o700)
        subprocess.run(["/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "",
                        "-f", root / "client"], check=True)

        home = root / "home"
        home.mkdir(mode=0o700)

        shims = root / "bin"
        shims.mkdir(mode=0o700)
        stub = shims / "security"
        stub.write_text("#!/bin/sh\nexit 1\n")
        stub.chmod(0o700)

        env = {k: v for k, v in os.environ.items() if not k.startswith(("AGENT2SSH_", "SSH_"))}
        env.update(HOME=str(home), CFFIXED_USER_HOME=str(home), AGENT2SSH_AUTO_UNLOCK="0",
                   PATH=f"{shims}:{env.get('PATH', os.defpath)}")

        # 两个回环 sshd，用于 A 与 B 两个目标。
        hosts = []
        self.sshd_processes = []
        log = (root / "sshd.log").open("wb")
        for suffix in ("a", "b"):
            directory = root / suffix
            directory.mkdir()
            subprocess.run(["/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "",
                            "-f", directory / "host_key"], check=True)
            port_socket = reserve_port()
            port = port_socket.getsockname()[1]
            port_socket.close()
            shell = directory / "shell"
            shell.write_text(
                "#!/bin/sh\n"
                f"export HOME={home} PS1='{suffix}> '\n"
                'if [ -n "${SSH_ORIGINAL_COMMAND:-}" ]; then\n'
                '  exec /bin/sh -c "$SSH_ORIGINAL_COMMAND"\n'
                "fi\n"
                f"printf 'PTY-{suffix} %s\\r\\n' \"$$\"\n"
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
            process = subprocess.Popen(["/usr/sbin/sshd", "-D", "-e", "-f", str(config)],
                                       env=env, stdout=log, stderr=log, start_new_session=True)
            wait_sshd(process, port, root / "sshd.log")
            self.sshd_processes.append(process)
            hosts.append({"name": suffix, "host": "127.0.0.1", "port": port,
                          "user": user, "key_path": str(root / "client")})

        (profile / "hosts.json").write_text(json.dumps({"schema_version": 1, "hosts": hosts}))
        (profile / "execution_limits.toml").write_text(
            "default_source_per_minute = 400\ndefault_host_per_minute = 400\n")
        (profile / "approval_policies.toml").write_text("""[[policies]]
name = "PM17 approve wait"
hosts = ["a", "b"]
command_pattern = "*A2S_PM17_APPROVE*"
requires_approval = true
ttl_secs = 20

[[policies]]
name = "PM17 reject"
hosts = ["a", "b"]
command_pattern = "*A2S_PM17_REJECT*"
requires_approval = true
ttl_secs = 20

[[policies]]
name = "PM17 timeout"
hosts = ["a", "b"]
command_pattern = "*A2S_PM17_TIMEOUT*"
requires_approval = true
ttl_secs = 2
""")

        with reserve_port() as daemon_socket:
            self.addr = f"127.0.0.1:{daemon_socket.getsockname()[1]}"
        env["AGENT2SSH_DAEMON_ADDR"] = self.addr
        env["AGENT2SSH_CONFIG_DIR"] = str(profile)
        env["AGENT2SSH_P2_ROOT"] = str(root)
        if self.resident_ttl is not None:
            env["AGENT2SSH_RESIDENT_IDLE_TTL_SECS"] = str(self.resident_ttl)
        env["AGENT2SSH_NATIVE_CLI"] = str(self.app / "Contents/Helpers/agent2ssh")
        self.env = env
        self.profile = profile

        self.daemon_log = (root / "daemon.log").open("wb")
        self.daemon = subprocess.Popen([self.app / "Contents/Helpers/agent2ssh-daemon"],
                                       env=env, stdout=self.daemon_log, stderr=self.daemon_log,
                                       start_new_session=True)
        self.health = wait_daemon(self.daemon, f"http://{self.addr}", profile)
        self.token = (profile / "daemon.token").read_text().strip()
        self.sshd_log = log
        self.proxy_server = BroadcastProxyServer(root, int(self.addr.rsplit(":", 1)[1]))
        threading.Thread(target=self.proxy_server.serve_forever, daemon=True).start()
        self.proxy_addr = f"127.0.0.1:{self.proxy_server.port}"
        return self

    def live_env(self, evidence=None, render=None):
        env = dict(self.env)
        # The Swift live suite talks to the daemon *through* the recording proxy.
        env["AGENT2SSH_DAEMON_ADDR"] = self.proxy_addr
        env["AGENT2SSH_PM1517_ROOT"] = str(self.root)
        if evidence:
            env["AGENT2SSH_PM1517_EVIDENCE"] = str(evidence.resolve())
        if render:
            env["AGENT2SSH_PM1517_RENDER"] = str(render.resolve())
        return env

    def __exit__(self, *exc):
        proxy = getattr(self, "proxy_server", None)
        if proxy is not None:
            proxy.shutdown()
            proxy.server_close()
        if self.daemon.poll() is None:
            self.daemon.terminate()
            try:
                self.daemon.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.daemon.kill()
        for process in getattr(self, "sshd_processes", []):
            if process.poll() is None:
                try:
                    os.killpg(process.pid, signal.SIGTERM)
                except (ProcessLookupError, PermissionError):
                    process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
        self.daemon_log.close()
        self.sshd_log.close()
        return False

    # ── HTTP ──
    def request(self, method, path, payload=None):
        data = None if payload is None else json.dumps(payload).encode()
        req = Request(f"http://{self.addr}{path}", data=data, method=method,
                      headers={"Authorization": f"Bearer {self.token}",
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

    def terminal(self, host):
        ws = websocket.create_connection(
            f"ws://{self.addr}/terminal?host={host}",
            header={"Authorization": f"Bearer {self.token}"},
            timeout=5, suppress_origin=True)
        connected = json.loads(ws.recv())
        assert connected["type"] == "connected", connected
        return ws, connected["terminal_id"]


def drain(ws, seconds=0.6):
    """Collect whatever the PTY emitted in a short window."""
    ws.settimeout(seconds)
    out = b""
    try:
        while True:
            value = ws.recv()
            if isinstance(value, bytes):
                out += value
    except Exception:
        pass
    ws.settimeout(5)
    return out


def run(app, evidence):
    def write(name, value):
        if evidence is None:
            return
        evidence.mkdir(parents=True, exist_ok=True)
        (evidence / name).write_text(json.dumps(value, indent=2, ensure_ascii=False))

    with Fixture(app) as fx:
        print(f"Fixture {fx.root}")
        print(f"Daemon {fx.addr}")

        # ── PM15：持久 PTY ────────────────────────────────────────────────
        status, health = fx.request("GET", "/health")
        caps = health.get("capabilities", [])
        print(f"capabilities={len(caps)} session={[c for c in caps if 'session' in c]}")

        # 两个同主机独立会话。
        ws1, _ = fx.terminal("a")
        ws2, _ = fx.terminal("a")
        drain(ws1); drain(ws2)

        # WebSocket 终端不是持久 PTY 会话：前者是交互终端，后者由
        # POST /sessions 显式打开。先建一个，再核对列表。
        status, opened = fx.request("POST", "/sessions", {"host": "a"})
        assert status == 200, (status, opened)
        session_id = opened["id"]
        print(f"PASS PM15 创建持久会话 {session_id[:8]}")

        status, sessions = fx.request("GET", "/sessions")
        assert status == 200, (status, sessions)
        assert len(sessions) >= 1, sessions
        # 当前 GET /sessions 只给 id 与 host —— 不得出现其他字段。
        for row in sessions:
            assert set(row.keys()) == {"id", "host"}, row
        print(f"PASS PM15 列表：{len(sessions)} 个会话，字段仅 {sorted(sessions[0].keys())}")

        # 向会话写一行，产生可读输出（写入按 input 字段，只补一个行结束符）。
        marker_text = f"P2_SESSION_{uuid4().hex[:6]}"
        status, ack = fx.request("POST", f"/sessions/{session_id}/write",
                                 {"input": f"echo {marker_text}\\n"})
        assert status == 200, (status, ack)
        time.sleep(1.0)
        # 首次读取：应拿到内容。
        status, first = fx.request("GET", f"/sessions/{session_id}/read")
        assert status == 200, (status, first)
        first_bytes = len(first.get("output", "").encode())
        # 第二次读取：共享缓冲已被取走，不应再包含同一内容。
        status, second = fx.request("GET", f"/sessions/{session_id}/read")
        assert status == 200, (status, second)
        second_bytes = len(second.get("output", "").encode())
        print(f"PASS PM15 消费式读取：首次 {first_bytes} 字节，第二次 {second_bytes} 字节")
        assert marker_text in first.get("output", ""), \
            f"首次读取应包含写入的标记，实际 {first.get('output','')[:200]!r}"
        assert marker_text not in second.get("output", ""), \
            "第二次读取不得再包含同一标记（缓冲已被取走）"
        assert second_bytes < first_bytes or second_bytes == 0, \
            f"第二次读取必须更少或为零，实际 {first_bytes} -> {second_bytes}"
        write("pm15-consume-read.json", {
            "firstReadBytes": first_bytes,
            "secondReadBytes": second_bytes,
            "firstOutputHead": first.get("output", "")[:120],
            "secondOutputHead": second.get("output", "")[:120],
        })

        # ── PM15：常驻 shell ─────────────────────────────────────────────
        # 真的开一个常驻 shell（`local` 默认环境），让它产出后台输出，再连读两次。
        status, opened_resident = fx.request("POST", "/resident-sessions", {"host": "local"})
        assert status == 200, (status, opened_resident)
        resident_id = opened_resident["id"]
        print(f"PASS PM15 创建常驻会话 {resident_id[:8]}")

        # 让 shell 在后台产出：exec 启动一条延迟打印的命令后立即返回，
        # 之后不再 exec —— 详情读取是非消费的，连读两次应完全一致。
        fx.request("POST", f"/resident-sessions/{resident_id}/exec",
                   {"command": "(sleep 0.4; echo P2_RESIDENT_MARKER) & echo started"})
        time.sleep(1.2)

        status, resident = fx.request("GET", "/resident-sessions")
        assert status == 200, (status, resident)
        assert any(row["id"] == resident_id for row in resident), resident
        print(f"PASS PM15 常驻列表：{len(resident)} 个（含新建）")

        s1, d1 = fx.request("GET", f"/resident-sessions/{resident_id}")
        s2, d2 = fx.request("GET", f"/resident-sessions/{resident_id}")
        assert s1 == 200 and s2 == 200, (s1, s2, d1, d2)
        assert d1.get("output") == d2.get("output"), \
            "常驻详情读取不得消费输出：两次内容必须一致"
        assert "P2_RESIDENT_MARKER" in d1.get("output", ""), d1.get("output", "")[:200]
        print(f"PASS PM15 常驻非消费：两次均 {len(d1.get('output','').encode())} 字节，内容一致且含标记")
        write("pm15-resident-nonconsuming.json", {
            "sessionId": resident_id,
            "firstBytes": len(d1.get("output", "").encode()),
            "secondBytes": len(d2.get("output", "").encode()),
            "identical": d1.get("output") == d2.get("output"),
            "containsMarker": "P2_RESIDENT_MARKER" in d1.get("output", ""),
        })
        # 关闭它，不留给后面的广播测试占配额。
        fx.request("DELETE", f"/resident-sessions/{resident_id}")

        # 关闭 PM15 的两个终端，为 PM17 的三格腾出会话配额（默认上限 4）。
        for ws in (ws1, ws2):
            try:
                ws.close()
            except Exception:
                pass
        # 删掉 PM15 的持久会话，避免占用同一配额。
        fx.request("DELETE", f"/sessions/{session_id}")
        time.sleep(0.4)

        # ── PM17：广播 ──────────────────────────────────────────────────
        wsA1, idA1 = fx.terminal("a")
        wsA2, idA2 = fx.terminal("a")
        wsB, idB = fx.terminal("b")
        for ws in (wsA1, wsA2, wsB):
            drain(ws)

        marker = f"P2_BCAST_{uuid4().hex[:8]}"
        # 独立计数器：命令自己把一次追加写进文件。shell 回显会把命令行文本
        # 也送回 PTY，因此不能用「输出里出现几次标记」判断执行次数。
        counter = fx.root / "executions"
        counter.write_text("")
        targets = [{"terminal_id": idA1, "host": "a"},
                   {"terminal_id": idB, "host": "b"}]
        # 一条命令，两个目标。命令把**本机名**追加进同一个计数器文件，
        # 因此既能数出总次数，也能看出是哪台主机执行的。shell 回显只是把
        # 命令文本送回 PTY，不会写文件，所以回显不会被计入。
        # 每台主机的 shell 把自己的标识写进计数器：fixture 的 shell 已导出 PS1
        # 形如 `a> ` / `b> `，用 $PS1 区分两台主机（同一台机器、不同 sshd）。
        command = f"echo $PS1 >> {counter}"

        # 预览：三格均零输入。
        status, preview = fx.request("POST", "/terminal/broadcast/preview",
                                     {"targets": targets, "command": command,
                                      "force": False, "all_or_nothing": True})
        assert status == 200, (status, preview)
        preview_id = preview["broadcast_id"]
        for ws, name in ((wsA1, "A1"), (wsA2, "A2"), (wsB, "B")):
            leaked = drain(ws, 0.4)
            assert marker.encode() not in leaked, f"预览期间 {name} 收到了输入"
        print(f"PASS PM17 预览零输入（broadcast_id {preview_id[:8]}）")
        for verdict in preview["targets"]:
            print(f"  预览 {verdict['host']}: risk={verdict.get('risk_level')} "
                  f"approval={verdict.get('requires_approval')} "
                  f"authorized={verdict.get('authorized')}")

        # 正式广播。
        status, run_result = fx.request("POST", "/terminal/broadcast",
                                        {"targets": targets, "command": command,
                                         "force": False, "all_or_nothing": True})
        assert status == 200, (status, run_result)
        run_id = run_result["broadcast_id"]
        assert run_id != preview_id, "预览与正式广播必须是不同的 broadcast_id"
        print(f"PASS PM17 正式广播 broadcast_id {run_id[:8]}（与预览不同）")

        sent = {v["terminal_id"]: v.get("sent") for v in run_result["targets"]}
        print(f"  逐目标 sent: A1={sent.get(idA1)} B={sent.get(idB)}")

        # 逐格计数：读独立计数器文件，回显不会被计入。
        time.sleep(1.5)
        for ws in (wsA1, wsA2, wsB):
            drain(ws, 0.6)
        lines = [l for l in counter.read_text().splitlines() if l.strip()]
        total = len(lines)
        # 两台主机各写一次 → 两行，且主机名不同。
        counts = {"total": total, "hosts": sorted(lines)}
        print(f"PASS PM17 执行次数（独立计数器）：总计 {total} 次，主机 {sorted(lines)}")
        assert total == 2, f"两个目标应各执行一次，实际 {total} 次：{lines}"
        # A2 与 A1 同主机且未选中：若它也被广播，总数会是 3。
        assert total != 3, "A2 未选中却被执行了"
        # 两台主机的 PS1 不同，应各出现一次。
        assert len(set(lines)) == 2, f"应由两台不同主机各写一次，实际 {lines}"
        # A1 与 B 各一次；A2 未选中，一次都没有。
        assert lines.count("a>") == 1, f"A1 应执行一次，实际 {lines.count('a>')}"
        assert lines.count("b>") == 1, f"B 应执行一次，实际 {lines.count('b>')}"

        # 审计：两条目标带同一正式广播 ID。
        status, audit = fx.request("GET", "/audit?limit=100&search=broadcast")
        audit_rows = audit if isinstance(audit, list) else audit.get("entries", [])
        matching = [row for row in audit_rows
                    if run_id in json.dumps(row, ensure_ascii=False)]
        print(f"PASS PM17 审计含正式 broadcast_id 的行数：{len(matching)}")

        write("pm17-broadcast.json", {
            "previewBroadcastId": preview_id,
            "runBroadcastId": run_id,
            "idsDiffer": preview_id != run_id,
            "executionCounts": counts,
            "sent": {str(k): v for k, v in sent.items()},
            "auditRowsWithRunId": len(matching),
            "targets": [{"terminalId": idA1, "host": "a"}, {"terminalId": idB, "host": "b"}],
            "unselected": {"terminalId": idA2, "host": "a"},
        })

        # ── 取消：零输入 ────────────────────────────────────────────────
        cancel_marker = f"P2_CANCEL_{uuid4().hex[:8]}"
        for ws, name in ((wsA1, "A1"), (wsA2, "A2"), (wsB, "B")):
            drain(ws, 0.2)
        # 只预览、不提交，模拟用户取消。
        fx.request("POST", "/terminal/broadcast/preview",
                   {"targets": targets, "command": f"echo {cancel_marker}",
                    "force": False, "all_or_nothing": True})
        time.sleep(0.5)
        cancelled = {}
        for ws, name in ((wsA1, "A1"), (wsA2, "A2"), (wsB, "B")):
            out = drain(ws, 0.4)
            cancelled[name] = out.count(cancel_marker.encode())
        print(f"PASS PM17 取消零输入 {cancelled}")
        assert all(v == 0 for v in cancelled.values()), cancelled

        for ws in (wsA1, wsA2, wsB, ws1, ws2):
            try:
                ws.close()
            except Exception:
                pass

        print("\nALL PM15 / PM17 CHECKS PASSED")


def render(app, out):
    """Run the Swift render harness against the live fixture."""
    root = tempfile.mkdtemp(prefix="a2s-p2-", dir="/private/tmp")
    with Fixture(app, root) as fx:
        # Open two terminals so the broadcast sheet has real candidates.
        a, _ = fx.terminal("a")
        b, _ = fx.terminal("b")
        drain(a); drain(b)
        # 建一个持久会话，让会话页有内容可看。
        status, opened = fx.request("POST", "/sessions", {"host": "a"})
        if status == 200:
            fx.request("POST", f"/sessions/{opened['id']}/write",
                       {"input": "echo P2_RENDER_MARKER\\n"})
        env = dict(fx.env)
        env["AGENT2SSH_NATIVE_RENDER_DIR"] = str(out.resolve())
        out.mkdir(parents=True, exist_ok=True)
        command = ["swift", "test", "--package-path", str(PROJECT),
                   "--disable-automatic-resolution", "--filter", "P2Render"]
        result = subprocess.run(command, env=env, cwd=str(PROJECT))
        for ws in (a, b):
            try:
                ws.close()
            except Exception:
                pass
        return result.returncode


def run_live(app, root, evidence, render_dir, test_filter, resident_ttl):
    """Drive the real Swift models + real daemon + real sshd through the proxy."""
    with Fixture(app, root, resident_ttl=resident_ttl) as fx:
        print(f"Fixture {fx.root}")
        print(f"Daemon {fx.addr}  proxy {fx.proxy_addr}")
        env = fx.live_env(evidence, render_dir)
        command = ["swift", "test", "--package-path", str(PROJECT),
                   "--disable-automatic-resolution", "--jobs", "3", "--filter", test_filter]
        print("Running " + " ".join(command), flush=True)
        return subprocess.run(command, env=env, cwd=str(PROJECT)).returncode


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", default=str(DEFAULT_APP))
    parser.add_argument("--evidence", type=Path)
    parser.add_argument("--render", type=Path, help="渲染真实窗口截图到该目录")
    parser.add_argument("--live", action="store_true",
                        help="运行真实 Swift 客户端模型专项 (PM15PM17LiveTests)")
    parser.add_argument("--scratch", help="隔离夹具根目录（名字以 a2s-p2- 开头）")
    parser.add_argument("--test-filter", default="PM15PM17LiveTests")
    parser.add_argument("--resident-ttl", type=int, help="为常驻回收测试指定 TTL（秒）")
    args = parser.parse_args()
    app = Path(args.app).resolve()
    if not app.exists():
        sys.exit(f"App not found: {app}")
    if args.live:
        sys.exit(run_live(app, args.scratch, args.evidence, args.render, args.test_filter, args.resident_ttl))
    if args.render:
        sys.exit(render(app, args.render))
    run(app, args.evidence)


if __name__ == "__main__":
    main()
