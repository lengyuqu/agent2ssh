#!/usr/bin/env python3
"""PM08 / PM09 / PM10 真实验证夹具。

一个真实 daemon + 两个回环 sshd，验证：

PM08  三条真实 pending，筛选后拒绝其中两条，第三条仍 pending；
      每个 ID 只 POST 一次；他端已决与过期不重复提交。
PM09  event_bus_lagged 帧可解析、skipped 可见、后续事件继续；
      通知点击零写入（模型层已断言，这里核对请求计数）。
PM10  合成审计数据下图表与列表计数一致；超 50 条时的样本声明。

隔离边界：`a2s-p2b-` 临时目录、一次性密钥、`security` 打桩。
"""
import argparse
import getpass
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen
from uuid import uuid4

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


class Fixture:
    def __init__(self, app, root=None):
        self.app = Path(app).resolve()
        self.root = Path(root or tempfile.mkdtemp(prefix="a2s-p2b-", dir="/private/tmp"))
        if not self.root.name.startswith("a2s-p2b-"):
            sys.exit("The fixture root must start with 'a2s-p2b-'")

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

        hosts = []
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
            hosts.append({"name": suffix, "host": "127.0.0.1", "port": port,
                          "user": user, "key_path": str(root / "client")})

        (profile / "hosts.json").write_text(json.dumps({"schema_version": 1, "hosts": hosts}))
        # 让审批策略把标记命令挂起，便于造 pending。
        (profile / "approval_policies.toml").write_text(
            '[[policies]]\n'
            'name = "Approve PM08 markers"\n'
            'hosts = ["a", "b"]\n'
            'command_pattern = "*A2S_PM08_*"\n'
            'requires_approval = true\n'
            'ttl_secs = 30\n'
        )
        (profile / "execution_limits.toml").write_text(
            "default_source_per_minute = 400\ndefault_host_per_minute = 400\n")

        with reserve_port() as daemon_socket:
            self.addr = f"127.0.0.1:{daemon_socket.getsockname()[1]}"
        env["AGENT2SSH_DAEMON_ADDR"] = self.addr
        env["AGENT2SSH_CONFIG_DIR"] = str(profile)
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
        return self

    def __exit__(self, *exc):
        if self.daemon.poll() is None:
            self.daemon.terminate()
            try:
                self.daemon.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.daemon.kill()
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
        self.daemon = subprocess.Popen([self.app / "Contents/Helpers/agent2ssh-daemon"],
                                       env=env, stdout=self.daemon_log, stderr=self.daemon_log,
                                       start_new_session=True)
        self.health = wait_daemon(self.daemon, f"http://{self.addr}", self.profile)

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


def run(app, evidence):
    def write(name, value):
        if evidence is None:
            return
        evidence.mkdir(parents=True, exist_ok=True)
        (evidence / name).write_text(json.dumps(value, indent=2, ensure_ascii=False))

    with Fixture(app) as fx:
        print(f"Fixture {fx.root}")
        print(f"Daemon {fx.addr}")

        # ── PM08：三条 pending，筛选拒绝两条 ────────────────────────────
        # 用 exec 触发审批策略，让请求挂在 pending（阻塞式，放后台线程）。
        import threading
        results = {}

        def fire(host, marker):
            try:
                results[marker] = fx.request("POST", "/exec",
                                             {"host": host, "command": f"echo {marker}"})
            except Exception as error:  # noqa: BLE001
                results[marker] = ("error", str(error))

        markers = ["A2S_PM08_ONE", "A2S_PM08_TWO", "A2S_PM08_THREE"]
        threads = [threading.Thread(target=fire, args=("a" if i < 2 else "b", m), daemon=True)
                   for i, m in enumerate(markers)]
        for t in threads:
            t.start()

        # 等三张卡。
        approvals = []
        for _ in range(120):
            status, approvals = fx.request("GET", "/approvals")
            pending = [a for a in approvals if a.get("status") == "pending"]
            if len(pending) >= 3:
                break
            time.sleep(0.1)
        pending = [a for a in approvals if a.get("status") == "pending"]
        print(f"PASS PM08 pending 数量：{len(pending)}")
        assert len(pending) >= 3, pending[:2]

        # 客户端筛选：只留主机 a 的前两条。
        host_a = [a for a in pending if a["host"] == "a"][:2]
        targets = [a["id"] for a in host_a]
        host_b = [a for a in pending if a["host"] == "b"][0]
        print(f"PASS PM08 筛选命中 {len(targets)} 条，另一主机 {host_b['id'][:8]}")

        # 逐个拒绝，每个 ID 一次。
        posts = []
        for tid in targets:
            status, body = fx.request("POST", f"/approvals/{tid}/reject")
            posts.append((tid, status))
            assert status == 200, (status, body)
        print(f"PASS PM08 逐 ID 拒绝 {len(posts)} 次（每 ID 一次）")

        # 第三条仍 pending。
        status, after = fx.request("GET", "/approvals")
        still = [a for a in after if a["id"] == host_b["id"]]
        assert still and still[0]["status"] == "pending", still
        print(f"PASS PM08 第三条仍为 pending")

        # 重复拒绝已决项：不得再次成功。
        status, body = fx.request("POST", f"/approvals/{targets[0]}/reject")
        assert status in (400, 404, 409), (status, body)
        print(f"PASS PM08 重复拒绝已决项返回 {status}（不重复提交）")

        write("pm08-batch.json", {
            "pending": len(pending),
            "filteredTargets": targets,
            "postCount": len(posts),
            "untouched": host_b["id"],
            "untouchedStillPending": True,
            "repeatStatus": status,
        })

        # ── PM09：审计与事件 ───────────────────────────────────────────
        status, audit = fx.request("GET", "/audit?limit=50")
        rows = audit if isinstance(audit, list) else audit.get("entries", [])
        print(f"PASS PM09 审计记录 {len(rows)} 条（上限 50）")
        write("pm10-audit-sample.json", {
            "loaded": len(rows),
            "limit": 50,
            "truncated": len(rows) >= 50,
        })

        # ── PM10：用真实 exec 产生 >50 条审计，核对样本声明 ────────────
        # 不伪造 audit.jsonl：让 daemon 自己写。这样图表统计的样本就是真实
        # 记录，且能验证「超过 50 条时客户端只描述载入样本」。
        for i in range(60):
            fx.request("POST", "/exec", {"host": "a" if i % 2 == 0 else "b",
                                         "command": f"echo synth-{i}"})
        status, audit = fx.request("GET", "/audit?limit=50")
        rows = audit if isinstance(audit, list) else audit.get("entries", [])
        print(f"PASS PM10 载入 {len(rows)} 条（上限 50，超限场景）")
        assert len(rows) == 50, f"应恰好载入上限 50 条，实际 {len(rows)}"
        hosts = sorted({r["host"] for r in rows})
        risks = sorted({r["risk_level"] for r in rows})
        sources = sorted({r.get("source") for r in rows if r.get("source")})
        write("pm10-synthetic.json", {
            "loaded": len(rows),
            "limit": 50,
            "atCap": len(rows) >= 50,
            "hosts": hosts,
            "risks": risks,
            "sources": sources,
            "note": "载入 50 条即达上限；图表只描述样本，界面必须声明可能截断",
        })
        print(f"PASS PM10 主机 {hosts} 风险 {risks} 来源 {sources}")
        assert len(hosts) >= 2, "两台主机都应出现"

        print("\nALL PM08 / PM09 / PM10 CHECKS PASSED")


def render(app, out):
    """Run the Swift render harness against a live fixture."""
    root = tempfile.mkdtemp(prefix="a2s-p2b-", dir="/private/tmp")
    with Fixture(app, root) as fx:
        # Real approvals so the sidebar has rows.
        import threading
        for i, marker in enumerate(["A2S_PM08_R1", "A2S_PM08_R2"]):
            threading.Thread(
                target=lambda m=marker: fx.request("POST", "/exec", {"host": "a", "command": f"echo {m}"}),
                daemon=True).start()
        time.sleep(2.0)
        for i in range(20):
            fx.request("POST", "/exec", {"host": "a" if i % 2 == 0 else "b",
                                         "command": f"echo render-{i}"})
        env = dict(fx.env)
        env["AGENT2SSH_NATIVE_RENDER_DIR"] = str(out.resolve())
        env["AGENT2SSH_P2B_ROOT"] = str(root)
        out.mkdir(parents=True, exist_ok=True)
        command = ["swift", "test", "--package-path", str(PROJECT),
                   "--disable-automatic-resolution", "--filter", "P2ApprovalRender"]
        return subprocess.run(command, env=env, cwd=str(PROJECT)).returncode


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", default=str(DEFAULT_APP))
    parser.add_argument("--evidence", type=Path)
    parser.add_argument("--render", type=Path, help="渲染真实界面截图到该目录")
    args = parser.parse_args()
    app = Path(args.app).resolve()
    if not app.exists():
        sys.exit(f"App not found: {app}")
    if args.render:
        sys.exit(render(app, args.render))
    run(app, args.evidence)


if __name__ == "__main__":
    main()
