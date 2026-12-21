#!/usr/bin/env python3
"""PM14 / PM16 真实验证夹具（macOS P2 第四批）。

一个真实 daemon + 回环 sshd，加上一套**完整隔离**的执行环境：

* 独立 `HOME` / `CFFIXED_USER_HOME` / `XDG_*`
* 独立 `AGENT2SSH_CONFIG_DIR` 与独立 daemon 端口
* 受控 `SHELL` 与 `PATH`（先放一个 `security` 打桩）
* 合成的 `playbooks.toml` 与 `environments.toml`
* 一次性 SSH 密钥、临时工作目录、独立执行计数器

每个卡片都只碰自己 root 下的文件，并在启动时核对 `/health` 的 pid 与
config_dir 属于本实例；不符即终止。

用法：

    python3 -B apps/macos/scripts/pm14-pm16-fixture.py --card pm14
    python3 -B apps/macos/scripts/pm14-pm16-fixture.py --card pm16
    python3 -B apps/macos/scripts/pm14-pm16-fixture.py --card all --evidence /tmp/ev
    python3 -B apps/macos/scripts/pm14-pm16-fixture.py --tests PM14LiveTests
    python3 -B apps/macos/scripts/pm14-pm16-fixture.py --render /tmp/renders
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
import time
from urllib.error import HTTPError, URLError
from urllib.parse import quote
from urllib.request import Request, urlopen

PROJECT = Path(__file__).resolve().parents[1]
DEFAULT_APP = PROJECT / ".build" / "Agent2SSH Native.app"
PREFIX = "a2s-p4-"

# The step counter each playbook step bumps. One file per step, so "did step 2
# run" is a fact about the filesystem, not about a response body.
STEP_COUNTERS = {
    "one": "step1.count",
    "two": "step2.count",
    "three": "step3.count",
}

# A two-step parameterised playbook. `steps` is deliberately empty beside a
# populated `advanced_steps`: the acceptance case that must not read as "no
# steps". Chinese text, a quoted default and a multi-line-free command keep the
# YAML round trip honest without complicating the shell side.
PLAYBOOK_PARAMETERISED = """[[playbooks]]
name = "发布探针"
description = "两步参数化探针"
steps = []
tags = ["探针", "发布"]
risk_override = "low"

[[playbooks.advanced_steps]]
command = "echo a2s-step-one {{name}} >> %%ONE%%"
description = "第一步"

[[playbooks.advanced_steps.params]]
name = "name"
description = "探针名称"
default = "test"
required = true

[[playbooks.advanced_steps]]
command = "echo a2s-step-two >> %%TWO%%"
description = "第二步"

[[playbooks.advanced_steps.params]]
name = "mode"
description = "可选模式"
required = false
"""

# Three steps where the second exits 7: the third must never run.
PLAYBOOK_FAILING = """[[playbooks]]
name = "第二步失败"
description = "第二步退出 7"
steps = [
    "echo a2s-step-one >> %%ONE%%",
    "exit 7",
    "echo a2s-step-three >> %%THREE%%",
]
tags = ["探针"]
"""

# A playbook whose one required parameter has **no default**: the only shape
# that makes a missing parameter a 400. A required parameter *with* a default is
# satisfied by the default, and the daemon resolves it — that is correct
# behaviour, and conflating the two would make this check assert the wrong thing.
PLAYBOOK_REQUIRED = """[[playbooks]]
name = "必填探针"
description = "必填参数且无默认值"
steps = []

[[playbooks.advanced_steps]]
command = "echo a2s-step-one {{target}} >> %%ONE%%"

[[playbooks.advanced_steps.params]]
name = "target"
description = "必填"
required = true
"""

# A plain playbook, for the form editor and for "steps without advanced_steps".
PLAYBOOK_PLAIN = """[[playbooks]]
name = "简单探针"
description = "普通命令列表"
steps = [
    "echo a2s-step-one >> %%ONE%%",
    "echo a2s-step-two >> %%TWO%%",
]
"""

PLAYBOOKS_TOML = """# Synthetic playbooks. Everything here runs `echo` appending to a counter file
# inside the fixture, so a step's execution is countable and harmless.
""" + PLAYBOOK_PLAIN + "\n" + PLAYBOOK_PARAMETERISED + "\n" + PLAYBOOK_FAILING + "\n" + PLAYBOOK_REQUIRED

# environments.toml: one valid custom environment, one invalid definition, and a
# working directory plus a variable so "the environment actually applied" is
# observable rather than assumed.
ENVIRONMENTS_TOML = """[[environment]]
id = "probe"
base = "sh"
description = "合成探针环境"
cwd = "%%CWD%%"
prelude = "export A2S_PROBE_MARK=probe-ok"

[environment.env]
A2S_PROBE_VAR = "probe-value"
"""

ENVIRONMENTS_INVALID = """[[environment]]
id = "broken"
base = "nope"
description = "非法环境"
"""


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


def build_env(root, profile, addr):
    """The isolated environment every process in this fixture shares."""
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
        SHELL="/bin/sh",
        PATH=f"{shims}:/usr/bin:/bin:/usr/sbin:/sbin",
        TMPDIR=str(root / "tmp"),
    )
    for name in ("SSH_AUTH_SOCK", "SSH_AGENT_PID", "http_proxy", "https_proxy",
                 "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "all_proxy",
                 "AGENT2SSH_MASTER_PASSWORD", "AGENT2SSH_SECRETS_BACKEND",
                 "AGENT2SSH_SOURCE", "CLAUDE_CONFIG_DIR", "CODEX_HOME"):
        env.pop(name, None)
    return env


class Fixture:
    def __init__(self, app, root=None):
        self.app = Path(app).resolve()
        self.root = Path(root or tempfile.mkdtemp(prefix=PREFIX, dir="/private/tmp"))
        if not self.root.name.startswith(PREFIX):
            sys.exit(f"The fixture root must start with '{PREFIX}'")

    def __enter__(self):
        root = self.root
        root.mkdir(parents=True, exist_ok=True)
        user = getpass.getuser()
        profile = root / "profile"
        profile.mkdir(mode=0o700)
        home = root / "home"
        home.mkdir(mode=0o700)
        (root / "tmp").mkdir(mode=0o700)
        workdir = root / "workdir"
        workdir.mkdir(mode=0o700)
        shims = root / "bin"
        shims.mkdir(mode=0o700)
        # No real Keychain access from any child process.
        stub = shims / "security"
        stub.write_text("#!/bin/sh\nexit 1\n")
        stub.chmod(0o700)

        # One counter file per step, so "step N ran" is a filesystem fact.
        self.counters = {name: root / filename for name, filename in STEP_COUNTERS.items()}
        for path in self.counters.values():
            path.write_text("")

        # A throwaway key for the loopback sshd.
        subprocess.run(["/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "",
                        "-f", root / "client"], check=True)

        with reserve_port() as daemon_socket:
            self.addr = f"127.0.0.1:{daemon_socket.getsockname()[1]}"
        env = build_env(root, profile, self.addr)

        # ── the loopback sshd ────────────────────────────────────────────────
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

        # ── the synthetic playbooks and environments ─────────────────────────
        counters = {name: str(path) for name, path in self.counters.items()}
        (profile / "playbooks.toml").write_text(PLAYBOOKS_TOML.replace("%%ONE%%", counters["one"])
        .replace("%%TWO%%", counters["two"])
        .replace("%%THREE%%", counters["three"]))
        (profile / "environments.toml").write_text(
            ENVIRONMENTS_TOML.replace("%%CWD%%", str(workdir)))

        # A policy that suspends only the PM14 marker, so an approval card is
        # deterministic and no real command is ever the subject of a test.
        (profile / "approval_policies.toml").write_text(
            'mode = "ask"\n\n'
            '[[policies]]\n'
            'name = "PM14 approval marker"\n'
            'hosts = ["poc"]\n'
            'command_pattern = "*A2S_PM14_APPROVE*"\n'
            'requires_approval = true\n'
            'ttl_secs = 180\n'
        )
        (profile / "execution_limits.toml").write_text(
            "default_source_per_minute = 600\ndefault_host_per_minute = 600\n")
        # A harmless marker classified as blocked by a test-owned rule. The rule
        # matches only the echo marker, so the real shell is never asked to run
        # anything dangerous.
        (profile / "risk_rules.toml").write_text(
            '[blocked]\npatterns = ["*a2s_pm14_deny*"]\n')

        self.workdir = workdir
        self.ssh_exec_log = ssh_exec_log
        self.port = port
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
        self._assert_isolated()
        return self

    def _assert_isolated(self):
        """Refuse to run against anything outside this fixture."""
        health_dir = Path(self.health["config_dir"]).resolve()
        if health_dir != self.profile.resolve():
            raise RuntimeError(f"daemon config_dir escaped the fixture: {health_dir}")
        if not str(self.home.resolve()).startswith(str(self.root.resolve())):
            raise RuntimeError("fixture HOME escaped the fixture root")
        pid_file = self.profile / "daemon.pid"
        if int(pid_file.read_text().strip()) != self.health["pid"]:
            raise RuntimeError("daemon pid does not match the fixture pid file")
        if not self.app.name.endswith(".app"):
            raise RuntimeError("the app path must be a .app bundle")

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

    # ── counters ─────────────────────────────────────────────────────────────
    def counts(self):
        """How many times each step actually appended to its counter."""
        return {name: len(path.read_text().splitlines())
                for name, path in self.counters.items()}

    def reset_counters(self):
        for path in self.counters.values():
            path.write_text("")

    # ── HTTP ─────────────────────────────────────────────────────────────────
    def request(self, method, path, payload=None, token=None):
        data = None if payload is None else json.dumps(payload).encode()
        req = Request(f"http://{self.addr}{path}", data=data, method=method,
                      headers={"Authorization": f"Bearer {token or self.token}",
                               "Content-Type": "application/json"})
        try:
            with urlopen(req, timeout=180) as response:
                return response.status, json.load(response)
        except HTTPError as error:
            body = error.read().decode()
            try:
                return error.code, json.loads(body or "{}")
            except json.JSONDecodeError:
                return error.code, {"error": body}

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


# ── PM14 ─────────────────────────────────────────────────────────────────────

def card_pm14(fx):
    """Playbook CRUD, dry run, run, approval, failure and persistence.

    Every assertion about execution is backed by a counter file, and every
    assertion about a refusal is backed by the counters staying at zero.
    """
    out = {"card": "pm14", "checks": []}

    def check(name, ok, detail=None):
        out["checks"].append({"name": name, "ok": bool(ok), "detail": detail})
        print(("PASS " if ok else "FAIL ") + name + (f" — {detail}" if detail else ""), flush=True)
        return ok

    # ── list ────────────────────────────────────────────────────────────────
    status, playbooks = fx.request("GET", "/playbooks")
    names = [p["name"] for p in playbooks] if isinstance(playbooks, list) else []
    check("GET /playbooks 读到合成剧本", status == 200 and "发布探针" in names, f"{status} {names}")

    param = next((p for p in playbooks if p["name"] == "发布探针"), None)
    check("参数化剧本 steps=[] 但 advanced_steps 非空",
          param is not None and param["steps"] == [] and len(param.get("advanced_steps") or []) == 2,
          f"steps={param['steps'] if param else None}")

    # ── dry run: zero execution ─────────────────────────────────────────────
    fx.reset_counters()
    status, dry = fx.request("POST", "/playbooks/%s/dry-run" % quote("发布探针"),
                             {"params": {"name": "from-dry-run"}})
    steps = dry.get("steps", []) if isinstance(dry, dict) else []
    check("dry-run 返回两步", status == 200 and len(steps) == 2, f"{status} {dry}")
    check("dry-run 展开参数", steps and "from-dry-run" in steps[0]["command_resolved"],
          steps[0]["command_resolved"] if steps else None)
    check("dry-run 下标从 0 开始", steps and [s["step"] for s in steps] == [0, 1])
    check("dry-run 零执行", all(v == 0 for v in fx.counts().values()), fx.counts())

    # ── a required parameter with a default is satisfied by the default ─────
    status, with_default = fx.request("POST", "/playbooks/%s/dry-run" % quote("发布探针"),
                                      {"params": {"mode": "x"}})
    check("必填参数有默认值时用默认值解析",
          status == 200 and "test" in with_default["steps"][0]["command_resolved"],
          with_default.get("steps", [{}])[0].get("command_resolved") if status == 200 else with_default)

    # ── a required parameter with no default is a 400 ───────────────────────
    status, error = fx.request("POST", "/playbooks/%s/dry-run" % quote("必填探针"),
                               {"params": {}})
    check("必填且无默认值时缺少参数返回 400", status == 400, f"{status} {error}")
    check("缺少必填参数仍零执行", all(v == 0 for v in fx.counts().values()), fx.counts())

    # ── run: each step exactly once ─────────────────────────────────────────
    fx.reset_counters()
    status, run = fx.request("POST", "/playbooks/run",
                             {"playbook": "发布探针", "host": "poc",
                              "params": {"name": "from-run"}, "force": False,
                              "reason": "PM14 fixture", "source": "native"})
    counts = fx.counts()
    check("运行返回 200 且 success", status == 200 and run.get("success") is True,
          f"{status} success={run.get('success')}")
    check("第一步执行一次", counts["one"] == 1, counts)
    check("第二步执行一次", counts["two"] == 1, counts)
    check("第三步零执行", counts["three"] == 0, counts)
    check("结果只含已执行的两步", len(run.get("steps_completed") or []) == 2,
          [s["step"] for s in run.get("steps_completed") or []])
    check("步骤下标从 0 起", [s["step"] for s in run.get("steps_completed") or []] == [0, 1])
    resolved = [s["command"] for s in run.get("steps_completed") or []]
    check("参数已展开进实际命令", any("from-run" in c for c in resolved), resolved)

    # ── a failing second step stops the third ───────────────────────────────
    fx.reset_counters()
    status, run = fx.request("POST", "/playbooks/run",
                             {"playbook": "第二步失败", "host": "poc", "force": False})
    counts = fx.counts()
    check("第二步非零退出：HTTP 200 但 success=false",
          status == 200 and run.get("success") is False,
          f"{status} success={run.get('success')}")
    check("第二步失败后第三步零执行", counts["three"] == 0, counts)
    check("只返回前两步", [s["step"] for s in run.get("steps_completed") or []] == [0, 1],
          [s["step"] for s in run.get("steps_completed") or []])
    check("第二步退出码为 7",
          (run.get("steps_completed") or [{}, {}])[1].get("result", {}).get("exit_code") == 7,
          (run.get("steps_completed") or [{}, {}])[1].get("result"))

    # ── approval: rejected means the whole batch ran nothing ────────────────
    fx.reset_counters()
    approve_book = {
        "name": "审批探针",
        "description": "第二步需要审批",
        "steps": [],
        "tags": ["探针"],
        "advanced_steps": [
            {"command": f"echo a2s-step-one >> {fx.counters['one']}", "description": "第一步"},
            {"command": "echo A2S_PM14_APPROVE", "description": "第二步需要审批"},
        ],
    }
    status, saved = fx.request("POST", "/playbooks", approve_book)
    check("POST /playbooks 新建成功", status == 200 and saved.get("name") == "审批探针",
          f"{status} {saved.get('name') if isinstance(saved, dict) else saved}")

    import threading
    pending = {}

    def run_in_thread():
        pending["result"] = fx.request("POST", "/playbooks/run",
                                       {"playbook": "审批探针", "host": "poc", "force": False})

    thread = threading.Thread(target=run_in_thread)
    thread.start()
    approval = None
    for _ in range(200):
        status, rows = fx.request("GET", "/approvals")
        candidates = [r for r in (rows if isinstance(rows, list) else [])
                      if r.get("status") == "pending" and r.get("host") == "poc"]
        if candidates:
            approval = candidates[0]
            break
        time.sleep(0.05)
    check("运行触发了审批卡", approval is not None,
          approval.get("id") if approval else "none")
    # The daemon checks every step's authorization *before* the first command
    # runs, so at this point neither step has executed.
    check("等待审批期间零执行", all(v == 0 for v in fx.counts().values()), fx.counts())

    if approval:
        status, body = fx.request("POST", f"/approvals/{approval['id']}/reject",
                                  {"reason": "PM14 fixture rejection"})
        check("拒绝审批返回成功", status == 200, f"{status} {body}")
    thread.join(timeout=60)
    counts = fx.counts()
    check("拒绝后整批零执行", all(v == 0 for v in counts.values()), counts)
    run_status, run_body = pending.get("result", (None, {}))
    check("拒绝后运行被拒（403 或 success=false）",
          run_status == 403 or run_body.get("success") is False,
          f"{run_status} {run_body}")

    # ── delete: true, then false ────────────────────────────────────────────
    status, deleted = fx.request("DELETE", "/playbooks/%s" % quote("审批探针"))
    check("删除存在的剧本返回 deleted=true",
          status == 200 and deleted.get("deleted") is True, f"{status} {deleted}")
    status, again = fx.request("DELETE", "/playbooks/%s" % quote("审批探针"))
    check("重复删除返回 HTTP 200 且 deleted=false",
          status == 200 and again.get("deleted") is False, f"{status} {again}")

    # ── persistence across a restart ────────────────────────────────────────
    before = [p["name"] for p in fx.request("GET", "/playbooks")[1]]
    fx.restart()
    after = [p["name"] for p in fx.request("GET", "/playbooks")[1]]
    check("重启后剧本仍可读", before == after and "发布探针" in after, f"{before} -> {after}")

    # ── the scoped-token refusal ────────────────────────────────────────────
    status, body = fx.request("POST", "/playbooks",
                              {"name": "x", "description": "d", "steps": ["echo hi"]},
                              token="not-an-admin-token")
    check("非管理员令牌被拒", status in (401, 403), f"{status} {body}")

    return out


# ── PM16 ─────────────────────────────────────────────────────────────────────

def card_pm16(fx):
    """Local environments: list, ids, validity, execution, hot reload, audit."""
    out = {"card": "pm16", "checks": []}

    def check(name, ok, detail=None):
        out["checks"].append({"name": name, "ok": bool(ok), "detail": detail})
        print(("PASS " if ok else "FAIL ") + name + (f" — {detail}" if detail else ""), flush=True)
        return ok

    status, body = fx.request("GET", "/local-environments")
    rows = body.get("environments", []) if isinstance(body, dict) else []
    ids = [r["id"] for r in rows]
    check("GET /local-environments 返回列表", status == 200 and bool(rows), f"{status} {ids}")
    check("id 已是完整目标（不重复 local:）",
          all(not i.startswith("local:local") for i in ids), ids)
    check("含默认 local", "local" in ids, ids)
    check("含自定义 local:probe", "local:probe" in ids, ids)
    check("含内置 shell", any(i.startswith("local:") and r["source"] == "builtin"
                              for i, r in zip(ids, rows)), ids)

    custom = next((r for r in rows if r["id"] == "local:probe"), None)
    check("自定义环境标记为 user 且有效",
          custom is not None and custom["source"] == "user" and custom["valid"] is True,
          custom)
    check("env_count 只给数量，不给键值",
          custom is not None and custom["env_count"] == 1
          and "A2S_PROBE_VAR" not in json.dumps(body),
          custom["env_count"] if custom else None)

    # ── run the default, a builtin and the custom environment ───────────────
    status, default_run = fx.request("POST", "/local-exec",
                                     {"host": "local", "command": "echo a2s-default"})
    check("默认 local 可执行且退出 0",
          status == 200 and default_run.get("exit_code") == 0
          and "a2s-default" in default_run.get("stdout", ""),
          f"{status} exit={default_run.get('exit_code')}")

    builtin_id = next((i for i in ids if i.startswith("local:") and i != "local:probe"
                       and next(r for r in rows if r["id"] == i)["valid"]), None)
    if builtin_id:
        status, builtin_run = fx.request("POST", "/local-exec",
                                         {"host": builtin_id, "command": "echo a2s-builtin"})
        check(f"内置环境 {builtin_id} 可执行",
              status == 200 and builtin_run.get("exit_code") == 0,
              f"{status} exit={builtin_run.get('exit_code')} err={builtin_run.get('stderr', '')[:120]}")

    status, custom_run = fx.request("POST", "/local-exec",
                                    {"host": "local:probe",
                                     "command": "echo \"$A2S_PROBE_VAR|$A2S_PROBE_MARK|$(pwd)\""})
    stdout = custom_run.get("stdout", "")
    check("自定义环境可执行", status == 200 and custom_run.get("exit_code") == 0,
          f"{status} exit={custom_run.get('exit_code')}")
    check("自定义环境变量生效", "probe-value" in stdout, stdout.strip())
    check("自定义环境前置脚本生效", "probe-ok" in stdout, stdout.strip())
    check("自定义环境工作目录生效", str(fx.workdir) in stdout, stdout.strip())
    check("执行回显的 host 是原始 id", custom_run.get("host") == "local:probe",
          custom_run.get("host"))

    # ── an invalid definition is refused by name ────────────────────────────
    status, refused = fx.request("POST", "/local-exec",
                                 {"host": "local:broken", "command": "echo nope"})
    check("非法环境被执行路由拒绝", status == 400, f"{status} {refused}")

    # ── hot reload: add, then delete, without a restart ─────────────────────
    (fx.profile / "environments.toml").write_text(
        ENVIRONMENTS_TOML.replace("%%CWD%%", str(fx.workdir))
        + '\n[[environment]]\nid = "probe2"\nbase = "sh"\ndescription = "第二个"\n')
    status, body = fx.request("GET", "/local-environments")
    ids = [r["id"] for r in body.get("environments", [])]
    check("新增环境热加载可见", "local:probe2" in ids, ids)
    status, second = fx.request("POST", "/local-exec",
                                {"host": "local:probe2", "command": "echo a2s-second"})
    check("新增环境可直接执行", status == 200 and second.get("exit_code") == 0,
          f"{status} exit={second.get('exit_code')}")

    (fx.profile / "environments.toml").write_text(ENVIRONMENTS_TOML.replace("%%CWD%%", str(fx.workdir)))
    status, body = fx.request("GET", "/local-environments")
    ids = [r["id"] for r in body.get("environments", [])]
    check("删除环境热加载后消失", "local:probe2" not in ids, ids)
    status, gone = fx.request("POST", "/local-exec",
                              {"host": "local:probe2", "command": "echo nope"})
    check("已删除环境被执行路由拒绝", status == 400, f"{status} {gone}")

    # ── an invalid definition shows up as a disabled row ────────────────────
    (fx.profile / "environments.toml").write_text(
        ENVIRONMENTS_TOML.replace("%%CWD%%", str(fx.workdir)) + "\n" + ENVIRONMENTS_INVALID)
    status, body = fx.request("GET", "/local-environments")
    rows = body.get("environments", [])
    broken = next((r for r in rows if r["id"] == "local:broken"), None)
    check("非法定义作为无效行出现", broken is not None and broken["valid"] is False,
          broken)
    check("无效行带 problem 原因", broken is not None and bool(broken.get("problem")),
          broken.get("problem") if broken else None)

    # ── a whole-file parse failure is a diagnostic row, not a target ────────
    (fx.profile / "environments.toml").write_text("this is not valid toml [[[\n")
    status, body = fx.request("GET", "/local-environments")
    rows = body.get("environments", [])
    diagnostic = next((r for r in rows if r["id"] == "environments.toml"), None)
    check("解析失败出现 environments.toml 诊断行", diagnostic is not None, [r["id"] for r in rows])
    check("诊断行无效", diagnostic is not None and diagnostic["valid"] is False, diagnostic)
    check("解析失败时内置环境仍可用",
          any(r["id"] == "local" and r["valid"] for r in rows),
          [r["id"] for r in rows])
    # Restore, so the rest of the run is not affected by a broken file.
    (fx.profile / "environments.toml").write_text(ENVIRONMENTS_TOML.replace("%%CWD%%", str(fx.workdir)))

    # ── a named environment never touches SSH ──────────────────────────────
    fx.ssh_exec_log.write_text("")
    fx.request("POST", "/local-exec", {"host": "local:probe", "command": "echo a2s-no-ssh"})
    check("本机执行不产生 SSH 连接", fx.ssh_exec_log.read_text().strip() == "",
          fx.ssh_exec_log.read_text())

    # ── audit carries the environment's own id ─────────────────────────────
    status, audit = fx.request("GET", "/audit?limit=50")
    rows = audit if isinstance(audit, list) else audit.get("entries", [])
    hosts = [r.get("host") for r in rows if isinstance(r, dict)]
    check("审计记录里出现 local:probe", "local:probe" in hosts, hosts[:10])
    check("审计里不出现重复前缀 local:local:", not any(str(h).startswith("local:local:") for h in hosts),
          hosts[:10])

    return out


# ── entry point ──────────────────────────────────────────────────────────────

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", default=str(DEFAULT_APP))
    parser.add_argument("--scratch")
    parser.add_argument("--card", choices=["pm14", "pm16", "all"])
    parser.add_argument("--tests", metavar="SUITE",
                        help="run one live Swift suite against this fixture")
    parser.add_argument("--render", type=Path,
                        help="run the offscreen render suite, writing PNGs here")
    parser.add_argument("--evidence", type=Path)
    args = parser.parse_args()

    app = Path(args.app).resolve()
    if not app.exists():
        sys.exit(f"App not found: {app}")

    if args.tests or args.render:
        root = Path(args.scratch or tempfile.mkdtemp(prefix=PREFIX, dir="/private/tmp"))
        if not root.name.startswith(PREFIX):
            sys.exit(f"The fixture root must start with '{PREFIX}'")
        with Fixture(app, root) as fx:
            print(f"Fixture profile {fx.profile}", flush=True)
            print(f"Daemon {fx.addr}  sshd port {fx.port}", flush=True)
            env = dict(fx.env)
            env["AGENT2SSH_NATIVE_SMOKE_ROOT"] = str(root)
            env["AGENT2SSH_NATIVE_CLI"] = str(app / "Contents/Helpers/agent2ssh")
            if args.render:
                env["AGENT2SSH_NATIVE_RENDER_DIR"] = str(args.render)
                suite = "PM14PM16Render"
            else:
                suite = args.tests
            result = subprocess.run(
                ["swift", "test", "--package-path", str(PROJECT),
                 "--disable-automatic-resolution", "--filter", suite],
                env=env, cwd=str(PROJECT))
            if result.returncode != 0:
                raise SystemExit(result.returncode)
            print(f"LIVE SUITE {suite} PASSED")
            return

    if not args.card:
        sys.exit("Nothing to do; pass --card, --tests or --render")

    root = Path(args.scratch or tempfile.mkdtemp(prefix=PREFIX, dir="/private/tmp"))
    if not root.name.startswith(PREFIX):
        sys.exit(f"The fixture root must start with '{PREFIX}'")
    with Fixture(app, root) as fx:
        print(f"Fixture profile {fx.profile}", flush=True)
        print(f"Daemon {fx.addr}  sshd port {fx.port}", flush=True)
        results = []
        if args.card in ("pm14", "all"):
            results.append(card_pm14(fx))
        if args.card in ("pm16", "all"):
            results.append(card_pm16(fx))
        failed = [c for card in results for c in card["checks"] if not c["ok"]]
        if args.evidence:
            args.evidence.mkdir(parents=True, exist_ok=True)
            for card in results:
                (args.evidence / f"{card['card']}.json").write_text(
                    json.dumps(card, indent=2, ensure_ascii=False))
            (args.evidence / "summary.json").write_text(json.dumps({
                "root": str(root),
                "daemon_addr": fx.addr,
                "sshd_port": fx.port,
                "counts": fx.counts(),
                "failed": len(failed),
                "total": sum(len(c["checks"]) for c in results),
            }, indent=2, ensure_ascii=False))
        print(f"\n{sum(len(c['checks']) for c in results) - len(failed)}/"
              f"{sum(len(c['checks']) for c in results)} checks passed", flush=True)
        if failed:
            raise SystemExit(1)


if __name__ == "__main__":
    main()
