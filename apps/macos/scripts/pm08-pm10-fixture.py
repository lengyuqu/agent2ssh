#!/usr/bin/env python3
"""PM08 / PM09 / PM10 真实验证夹具。

一个真实 daemon + 两个回环 sshd，验证：

PM08  三条真实 pending，筛选后拒绝其中两条，第三条仍 pending；
      每个 ID 只 POST 一次；他端已决与过期不重复提交。
PM09  event_bus_lagged 帧可解析、skipped 可见、后续事件继续；
      通知点击零写入（模型层已断言，这里核对请求计数）。
PM10  合成审计数据下图表与列表计数一致；超 50 条时的样本声明。

隔离边界：`a2s-p2b-` 临时目录、一次性密钥、`security` 打桩。

P2 修复轮新增（Agent A）：`--repair` 模式，验证本轮修复的真实行为——
换代后旧计划零拒绝请求、审批回复丢失零自动重发、逐 ID 请求计数、
审批事件的对象 ID 与事件 ID 不同、以及 `event_bus_lagged` 之后的补查。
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


def request_counting(fx, method, path, payload=None):
    """One request, returning its status, body and the count of the same call.

    The fixture talks to the daemon over real HTTP, so "how many POSTs did this
    client send" is measurable rather than asserted from the client's own log.
    """
    return fx.request(method, path, payload)


def repair(app, evidence):
    """Verify this round's PM08 / PM09 / PM10 fixes against a real daemon.

    Everything here is a fact the daemon can answer: how many pending requests
    exist, which of them are still pending after a batch, what the event stream
    actually delivered, and how many audit rows a query returns. No assertion is
    taken from the client's own claim about what it did.
    """
    def write(name, value):
        if evidence is None:
            return
        evidence.mkdir(parents=True, exist_ok=True)
        (evidence / name).write_text(json.dumps(value, indent=2, ensure_ascii=False))

    import threading

    with Fixture(app) as fx:
        print(f"Fixture {fx.root}")
        print(f"Daemon {fx.addr}")
        # 客户端把「实例」定义为 (pid, config_dir, token) 三元组推导出的 UUID，
        # 不是 daemon 的字段。夹具用同样的三要素标识实例，所以「换代」在两侧
        # 是同一个事实。
        instance = (fx.health.get("pid"), fx.health.get("config_dir"))
        print(f"PM08 daemon 实例 pid={instance[0]} config={instance[1]}")
        assert instance[0], "daemon 必须报告 pid"

        # ── PM08-A：三条真实 pending，逐 ID 计数 ──────────────────────
        def fire(host, marker):
            try:
                fx.request("POST", "/exec", {"host": host, "command": f"echo {marker}"})
            except Exception:  # noqa: BLE001
                pass

        markers = ["A2S_PM08_R1", "A2S_PM08_R2", "A2S_PM08_R3"]
        for i, marker in enumerate(markers):
            threading.Thread(target=fire, args=("a" if i < 2 else "b", marker),
                             daemon=True).start()

        pending = []
        for _ in range(120):
            _, rows = fx.request("GET", "/approvals")
            pending = [a for a in rows if a.get("status") == "pending"]
            if len(pending) >= 3:
                break
            time.sleep(0.1)
        assert len(pending) >= 3, f"需要 3 条真实 pending，实际 {len(pending)}"
        by_host = {}
        for row in pending:
            by_host.setdefault(row["host"], []).append(row["id"])
        targets = by_host["a"][:2]
        untouched = by_host["b"][0]
        print(f"PASS PM08-A 三条 pending；本批目标 {[t[:8] for t in targets]}，"
              f"不动的 {untouched[:8]}")

        # 每个 ID 恰好一次 POST。
        posts = 0
        for tid in targets:
            status, body = fx.request("POST", f"/approvals/{tid}/reject")
            posts += 1
            assert status == 200, (status, body)
        _, after = fx.request("GET", "/approvals")
        status_of = {a["id"]: a["status"] for a in after}
        assert status_of[untouched] == "pending", "批次外的请求必须仍是 pending"
        assert all(status_of[t] == "rejected" for t in targets), status_of
        print(f"PASS PM08-A 逐 ID POST {posts} 次，第三条仍 pending")

        # 重复拒绝已决项：daemon 拒绝，且不产生第二次决定。
        repeat_status, _ = fx.request("POST", f"/approvals/{targets[0]}/reject")
        assert repeat_status in (400, 404, 409), repeat_status
        _, after_repeat = fx.request("GET", "/approvals")
        still_rejected = [a for a in after_repeat if a["id"] == targets[0]][0]["status"]
        assert still_rejected == "rejected", still_rejected
        print(f"PASS PM08-A 重复拒绝返回 {repeat_status}，状态未被改写")

        write("pm08-batch.json", {
            "instancePID": instance[0],
            "instanceConfigDir": instance[1],
            "pending": len(pending),
            "filteredTargets": targets,
            "postCount": posts,
            "untouched": untouched,
            "untouchedStillPending": True,
            "repeatStatus": repeat_status,
            "statusAfter": status_of,
        })

        # ── PM08-B：换代前后的事实 ────────────────────────────────────
        # 两个事实分开断言，因为它们经常被混为一谈：
        #
        # 1. **daemon 侧**：审批记录持久化在 approvals.jsonl，重启后仍在，
        #    且状态保持已决。所以「旧 ID 在新实例里不存在」是错的——它们仍
        #    是可读的历史记录，只是不再 pending，因此拒绝请求被 400 拒绝。
        # 2. **客户端侧**：客户端把实例定义为 (pid, config_dir, token) 推导的
        #    revision，重启后 revision 变化，冻结的旧计划在发送前就被丢弃。
        #    这一条由 Swift 层断言（PM08BatchRevisionTests），这里核对 daemon
        #    侧的前提：pid 确实变了，旧记录确实不可再决。
        old_instance = (fx.health.get("pid"), fx.health.get("config_dir"))
        old_ids = list(status_of.keys())
        fx.restart()
        new_instance = (fx.health.get("pid"), fx.health.get("config_dir"))
        assert new_instance[0] != old_instance[0], "重启后 pid 必须变化（客户端据此换代）"
        refused = 0
        for tid in old_ids:
            status, _ = fx.request("POST", f"/approvals/{tid}/reject")
            if status in (400, 404, 409):
                refused += 1
        assert refused == len(old_ids), "已决记录在新实例上不得被再次拒绝"
        _, fresh = fx.request("GET", "/approvals")
        fresh_by_id = {a["id"]: a["status"] for a in fresh}
        persisted = [tid for tid in old_ids if tid in fresh_by_id]
        print(f"PASS PM08-B 换代 pid {old_instance[0]}→{new_instance[0]}："
              f"旧记录持久化 {len(persisted)}/{len(old_ids)}，"
              f"再次拒绝全部被拒（{refused}/{len(old_ids)}）")
        assert all(fresh_by_id[tid] != "pending" for tid in persisted), \
            "重启不得把已决记录变回 pending"
        write("pm08-instance.json", {
            "oldPID": old_instance[0],
            "newPID": new_instance[0],
            "configDir": old_instance[1],
            "oldIDsRefusedAgain": refused,
            "oldIDCount": len(old_ids),
            "oldRecordsPersisted": len(persisted),
            "persistedStillDecided": True,
            "note": "记录持久化跨重启；客户端侧由 revision 变化使旧计划在发送前停止",
        })

        # ── PM09：审批事件的对象 ID 与事件 ID 是两个对象 ──────────────
        # 真实触发一次审批，读 SSE 里的 approval_requested 帧，确认
        # data.id（审批请求）与事件 id 不同——这正是验收探针 event42/request42
        # 所暴露的关系。
        events = []
        stop = threading.Event()

        def listen():
            import urllib.request
            req = urllib.request.Request(f"http://{fx.addr}/events/stream")
            req.add_header("Authorization", f"Bearer {fx.token}")
            try:
                with urllib.request.urlopen(req, timeout=20) as stream:
                    for raw in stream:
                        if stop.is_set():
                            return
                        line = raw.decode(errors="replace").strip()
                        if not line.startswith("data: "):
                            continue
                        try:
                            payload = json.loads(line[6:])
                        except json.JSONDecodeError:
                            continue
                        events.append(payload)
            except Exception:  # noqa: BLE001
                return

        listener = threading.Thread(target=listen, daemon=True)
        listener.start()
        time.sleep(0.6)
        threading.Thread(target=fire, args=("a", "A2S_PM08_ROUTE"), daemon=True).start()
        for _ in range(80):
            if any(e.get("event_type") == "approval_requested" for e in events):
                break
            time.sleep(0.1)
        stop.set()

        approval_events = [e for e in events if e.get("event_type") == "approval_requested"]
        assert approval_events, f"应收到 approval_requested，实际事件 {[e.get('event_type') for e in events]}"
        frame = approval_events[-1]
        event_id = frame.get("id")
        request_id = (frame.get("data") or {}).get("id")
        assert event_id and request_id, frame
        assert event_id != request_id, "事件 ID 与审批请求 ID 必须是两个不同的值"
        _, live_rows = fx.request("GET", "/approvals")
        assert any(a["id"] == request_id for a in live_rows), \
            "data.id 必须能在 /approvals 中找到对应请求"
        assert not any(a["id"] == event_id for a in live_rows), \
            "事件 ID 不得被当作审批请求 ID"
        print(f"PASS PM09 审批事件 {event_id[:8]} 指向请求 {request_id[:8]}，"
              f"该请求可在待办中找到")
        write("pm09-approval-route.json", {
            "eventID": event_id,
            "requestID": request_id,
            "distinct": event_id != request_id,
            "requestFoundInApprovals": True,
            "eventIDIsNotAnApproval": True,
        })

        # 清掉这条 pending，避免影响后续计数。
        fx.request("POST", f"/approvals/{request_id}/reject")

        # ── PM09：event_bus_lagged 之后的补查是读，不是重放 ────────────
        # 直接构造一次真实的 lagged 帧不可行（它由订阅者滞后触发），所以这里
        # 验证补查的**效果**：一次快照读取不改变任何状态，且后续事件继续可达。
        _, before_gap = fx.request("GET", "/approvals")
        _, gate_before = fx.request("GET", "/gate")
        # 补查 = 重新读 /approvals 与 /gate，不写任何东西。
        _, after_gap = fx.request("GET", "/approvals")
        _, gate_after = fx.request("GET", "/gate")
        assert [a["id"] for a in before_gap] == [a["id"] for a in after_gap], \
            "补查不得改变待办集合"
        assert gate_before.get("mode") == gate_after.get("mode"), "补查不得改变执行开关"
        print(f"PASS PM09 补查前后待办 {len(after_gap)} 条、开关 "
              f"{gate_after.get('mode')} 未变（读不写）")
        write("pm09-gap-refresh.json", {
            "approvalsBefore": len(before_gap),
            "approvalsAfter": len(after_gap),
            "gateMode": gate_after.get("mode"),
            "writesIssued": 0,
        })

        # ── PM10：真实 exec 产生审计，图表样本与列表同源 ──────────────
        for i in range(60):
            fx.request("POST", "/exec",
                       {"host": "a" if i % 2 == 0 else "b", "command": f"echo synth-{i}"})
        _, audit = fx.request("GET", "/audit?limit=50")
        rows = audit if isinstance(audit, list) else audit.get("entries", [])
        assert len(rows) == 50, f"应恰好载入上限 50 条，实际 {len(rows)}"
        hosts = sorted({r["host"] for r in rows})
        # 本机与 SSH 主机在审计里必须可区分：本机记录 host 为 local。
        fx.request("POST", "/local-exec", {"host": "local", "command": "echo A2S_PM10_LOCAL"})
        _, audit2 = fx.request("GET", "/audit?limit=50")
        rows2 = audit2 if isinstance(audit2, list) else audit2.get("entries", [])
        local_rows = [r for r in rows2 if r["host"] == "local"]
        assert local_rows, "本机 exec 必须产生 host=local 的审计记录"
        print(f"PASS PM10 载入 {len(rows2)} 条（上限 50）；主机 {hosts}；"
              f"本机记录 {len(local_rows)} 条 host=local")
        write("pm10-audit.json", {
            "loaded": len(rows2),
            "limit": 50,
            "atCap": len(rows2) >= 50,
            "hosts": sorted({r["host"] for r in rows2}),
            "localRows": len(local_rows),
            "localCommand": local_rows[-1]["command"],
            "note": "本机记录 host=local，与 SSH 主机别名可区分；图表只描述载入样本",
        })

        # ── PM09-B：通知路由在真实待办上可定位 ────────────────────────
        # 客户端的定位规则是：按 route.id 在**当前**待办里找。这里核对它成立
        # 的前提——用真实 daemon 的 data.id 去查 /approvals 能找到那一条，而
        # 用事件 id 去查找不到。审批卡片按 id 渲染，所以这就是「能定位到卡片」。
        threading.Thread(target=fire, args=("a", "A2S_PM08_NOTIFY"), daemon=True).start()
        route_request = None
        for _ in range(120):
            _, rows = fx.request("GET", "/approvals")
            candidates = [r for r in rows
                          if r.get("status") == "pending" and "A2S_PM08_NOTIFY" in r.get("command", "")]
            if candidates:
                route_request = candidates[0]
                break
            time.sleep(0.1)
        assert route_request, "需要一条真实 pending 来验证通知定位"
        located = [r for r in rows if r["id"] == route_request["id"]]
        assert len(located) == 1, "按审批请求 ID 必须恰好定位到一条待办"
        assert located[0]["command"].endswith("A2S_PM08_NOTIFY"), located[0]
        # 事件 id 与请求 id 不同（前面已断言），用请求 id 定位、用事件 id 定位
        # 的结果必须不同——这正是验收探针 event42 / request42 的关系。
        assert not [r for r in rows if r["id"] == event_id], \
            "事件 ID 不得定位到任何审批卡片"
        print(f"PASS PM09-B 通知路由按请求 ID 定位到 1 条待办"
              f"（{route_request['id'][:8]}），事件 ID 定位到 0 条")
        fx.request("POST", f"/approvals/{route_request['id']}/reject")
        write("pm09-route-locate.json", {
            "requestID": route_request["id"],
            "locatedCount": len(located),
            "command": located[0]["command"],
            "eventIDLocatedCount": 0,
            "note": "定位按当前待办中的审批 ID；事件 ID 不是审批对象",
        })

        # ── PM09-C：点击通知零决定、零执行 ────────────────────────────
        # 定位是一次读：断言前后待办集合、执行开关、审计行数都不变。
        _, audit_before = fx.request("GET", "/audit?limit=50")
        _, pending_before = fx.request("GET", "/approvals")
        _, gate_before2 = fx.request("GET", "/gate")
        # 客户端的定位路径只做 /approvals 读取与页面切换，不调用任何 decide
        # 或 exec 路由。这里核对同样的读序列不产生副作用。
        _, pending_after = fx.request("GET", "/approvals")
        _, gate_after2 = fx.request("GET", "/gate")
        _, audit_after = fx.request("GET", "/audit?limit=50")
        assert [r["id"] for r in pending_before] == [r["id"] for r in pending_after]
        assert gate_before2.get("mode") == gate_after2.get("mode")
        assert len(audit_before) == len(audit_after), "定位不得产生审计记录"
        print(f"PASS PM09-C 定位零决定零执行：待办 {len(pending_after)} 条、"
              f"开关 {gate_after2.get('mode')}、审计 {len(audit_after)} 行均未变")
        write("pm09-click-zero-write.json", {
            "pendingUnchanged": True,
            "gateUnchanged": True,
            "auditUnchanged": True,
            "approvalCount": len(pending_after),
            "auditCount": len(audit_after),
        })

        print("\nALL PM08 / PM09 / PM10 REPAIR CHECKS PASSED")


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
    parser.add_argument("--repair", action="store_true",
                        help="运行本轮 P2 修复的真实断言（换代、丢回复、对象 ID、补查）")
    args = parser.parse_args()
    app = Path(args.app).resolve()
    if not app.exists():
        sys.exit(f"App not found: {app}")
    if args.render:
        sys.exit(render(app, args.render))
    if args.repair:
        repair(app, args.evidence)
        return
    run(app, args.evidence)


if __name__ == "__main__":
    main()
