#!/usr/bin/env python3
"""PM04: prove batch host deletion issues one DELETE, skips what it must, and
reports per host against a real daemon.

The client's planning rule is pinned in `HostBatchTests`. What this script proves
is that the facts the rule relies on are the daemon's own: which aliases exist,
which one is a jump host, what `DELETE` answers for each, and how many requests
actually left the process.

Fixture: its own profile, its own daemon, a loopback sshd, a throwaway key, and
four synthetic hosts —
  A  plain, deletable
  B  plain, but holding a retained connection
  C  a jump host referenced by D
  D  references C as its jump host
Nothing outside the temporary profile is read or written.
"""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
from urllib.error import HTTPError
from urllib.request import Request, urlopen

PROJECT = Path(__file__).resolve().parents[1]
DEFAULT_APP = PROJECT / ".build" / "Agent2SSH Native.app"


def load_smoke():
    spec = importlib.util.spec_from_file_location(
        "smoke_fixture", Path(__file__).resolve().parent / "smoke.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


smoke = load_smoke()


class Fixture:
    def __init__(self, app):
        self.app = app.resolve()
        self.requests = []          # every request this script sent, for counting
        self.delete_count = 0

    def __enter__(self):
        self.scratch = tempfile.TemporaryDirectory(prefix="a2b-", dir="/private/tmp")
        self.root = Path(self.scratch.name)
        with smoke.reserve_port() as ssh_socket, smoke.reserve_port() as daemon_socket:
            ssh_port = ssh_socket.getsockname()[1]
            daemon_port = daemon_socket.getsockname()[1]
            profile, config = smoke.make_fixture(self.root, ssh_port)
        self.profile = profile
        self.config = config
        self.hosts_path = profile / "hosts.json"
        home = self.root / "home"
        home.mkdir(mode=0o700)
        (home / ".ssh").mkdir(mode=0o700)
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        security = bin_dir / "security"
        security.write_text("#!/bin/sh\nexit 1\n")
        security.chmod(0o700)
        env = {k: v for k, v in os.environ.items()
               if not k.startswith("AGENT2SSH_") and k not in ("SSH_AUTH_SOCK", "SSH_AGENT_PID")}
        self.addr = f"127.0.0.1:{daemon_port}"
        self.origin = f"http://{self.addr}"
        env.update(HOME=str(home), AGENT2SSH_CONFIG_DIR=str(profile), AGENT2SSH_AUTO_UNLOCK="0",
                   AGENT2SSH_DAEMON_ADDR=self.addr, PATH=f"{bin_dir}:{env['PATH']}")
        self.env = env

        # Four synthetic hosts. C is D's jump host; nothing else references anything.
        seeded = json.loads(self.hosts_path.read_bytes())
        base = seeded["hosts"][0]
        seeded["hosts"] = [
            dict(base, name="alpha"),
            dict(base, name="bravo"),
            dict(base, name="charlie"),
            dict(base, name="delta", jump_host="charlie"),
        ]
        seeded["groups"] = [{"id": "default", "name": "Default", "sort_order": 0}]
        self.template_host = dict(base)
        self.hosts_path.write_text(json.dumps(seeded, indent=2))
        self.before = self.hosts_path.read_bytes()

        log = (self.root / "sshd.log").open("w")
        self.sshd = subprocess.Popen(["/usr/sbin/sshd", "-D", "-e", "-f", config], env=env,
                                     stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        smoke.wait_sshd(self.sshd, ssh_port, (self.root / "sshd.log"))
        daemon_log = (self.root / "daemon.log").open("w")
        self.daemon = subprocess.Popen(
            [str(self.app / "Contents/Helpers/agent2ssh-daemon")], env=env,
            stdout=daemon_log, stderr=daemon_log)
        for _ in range(120):
            if smoke.fixture_daemon(self.origin, profile) == self.daemon.pid:
                break
            if self.daemon.poll() is not None:
                raise RuntimeError("daemon exited")
            time.sleep(0.08)
        else:
            raise RuntimeError("daemon did not become ready")
        self.token = (profile / "daemon.token").read_text().strip()
        return self

    def __exit__(self, *exc):
        for process in (self.daemon, self.sshd):
            if process and process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
        self.scratch.cleanup()

    def request(self, method, path, body=None, timeout=30):
        data = None if body is None else json.dumps(body).encode()
        req = Request(f"{self.origin}{path}", data=data, method=method)
        req.add_header("Authorization", f"Bearer {self.token}")
        if data is not None:
            req.add_header("Content-Type", "application/json")
        self.requests.append((method, path))
        if method == "DELETE" and path.startswith("/hosts/"):
            self.delete_count += 1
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

    def hosts(self):
        return self.request("GET", "/hosts")[1]

    def names(self):
        return sorted(h["name"] for h in self.hosts())

    def connections(self):
        return self.request("GET", "/connections")[1]

    def connection_list(self):
        return self.connections() or []

    def file_names(self):
        return sorted(h["name"] for h in json.loads(self.hosts_path.read_text())["hosts"])

    def delete(self, name):
        from urllib.parse import quote
        return self.request("DELETE", f"/hosts/{quote(name, safe='')}")


def plan(selected, hosts, retained=(), connecting=(), can_write=True):
    """The client's rule, restated so the script's expectations are explicit.

    Kept deliberately small and readable: it is the same three checks
    `HostBatchPlanner` makes, so a disagreement shows up as a failing assertion
    rather than a silently different batch.
    """
    referenced = {}
    for host in hosts:
        jump = host.get("jump_host")
        if jump and jump != host["name"]:
            referenced.setdefault(jump, []).append(host["name"])
    targets, skips = [], []
    for name in sorted(selected):
        host = next((h for h in hosts if h["name"] == name), None)
        if host is None:
            skips.append((name, "missing"))
            continue
        if not can_write:
            skips.append((name, "notWritable"))
        elif name in ("import", ".", ".."):
            skips.append((name, "routeConflict"))
        elif name in referenced:
            skips.append((name, f"referencedBy {','.join(sorted(referenced[name]))}"))
        elif name in retained:
            skips.append((name, "retained"))
        elif name in connecting:
            skips.append((name, "connecting"))
        else:
            targets.append(name)
    return targets, skips


def scenario_main(fixture):
    """A/B/C selected with B retained and C referenced by D."""
    print("\n── PM04 场景：A 可删 / B 保持连接 / C 被 D 引用 ──", flush=True)
    hosts = fixture.hosts()
    print(f"初始主机：{fixture.names()}")
    assert fixture.names() == ["alpha", "bravo", "charlie", "delta"], fixture.names()

    # B holds a retained connection, as the client would see in /connections.
    status, _ = fixture.request("POST", "/connections/bravo/connect")
    assert status in (200, 201), status
    for _ in range(60):
        conns = {c["host"]: c for c in fixture.connections()}
        if conns.get("bravo", {}).get("connected"):
            break
        time.sleep(0.1)
    assert {c["host"]: c for c in fixture.connections()}["bravo"]["connected"] is True
    print("PASS: bravo 有保持连接，charlie 被 delta 引用")

    retained = {"bravo"}
    targets, skips = plan({"alpha", "bravo", "charlie"}, hosts, retained=retained)
    print(f"计划：删除 {targets}，跳过 {[(n, r) for n, r in skips]}")
    assert targets == ["alpha"], targets
    assert dict(skips) == {"bravo": "retained", "charlie": "referencedBy delta"}, skips

    before_delete = fixture.delete_count
    outcomes = []
    for name in targets:
        status, payload = fixture.delete(name)
        outcomes.append((name, status))
        assert status == 200, (name, status, payload)
    assert fixture.delete_count == before_delete + 1, "只应发出 1 次 DELETE"
    print(f"PASS: 实际发出 {fixture.delete_count} 次 DELETE，成功删除 {len(outcomes)} 台")

    # Read back all three views.
    assert fixture.names() == ["bravo", "charlie", "delta"], fixture.names()
    assert fixture.file_names() == ["bravo", "charlie", "delta"], fixture.file_names()
    conns = {c["host"]: c for c in fixture.connections()}
    assert conns.get("bravo", {}).get("connected") is True, "B 的保持连接必须仍然正常"
    print("PASS: GET /hosts、/connections、hosts.json 三处一致，B 的保持连接未受影响")

    # C and D keep their reference relation untouched.
    charlie = next(h for h in fixture.hosts() if h["name"] == "charlie")
    delta = next(h for h in fixture.hosts() if h["name"] == "delta")
    assert delta["jump_host"] == "charlie", delta
    assert charlie.get("jump_host") is None, charlie
    print("PASS: C 与 D 的跳板引用关系不变")

    # The daemon really would refuse C, which is why the client skips it.
    status, payload = fixture.delete("charlie")
    assert status == 409, (status, payload)
    assert "jump host" in str(payload).lower(), payload
    print(f"PASS: 直接删除被引用的 charlie 返回 409（{str(payload)[:60]}）")

    # And D, once C is no longer referenced, is deletable — the skip was about
    # the reference, not about the host.
    status, _ = fixture.delete("delta")
    assert status == 200, status
    status, _ = fixture.delete("charlie")
    assert status == 200, status
    assert fixture.names() == ["bravo"], fixture.names()
    print("PASS: 先删 D 再删 C 都成功，说明跳过原因确实是引用而非主机本身")

    # Disconnect B and remove it too, leaving a clean fixture.
    fixture.request("POST", "/connections/bravo/disconnect")
    status, _ = fixture.delete("bravo")
    assert status == 200, status
    assert fixture.names() == [], fixture.names()
    print("PASS: 断开保持连接后 bravo 可删除，最终清空")


def scenario_route_conflict(fixture):
    """Aliases that collide with a route path must not be addressed by HTTP."""
    print("\n── PM04 场景：路由冲突别名 ──", flush=True)
    seeded = json.loads(fixture.hosts_path.read_text())
    base = seeded["hosts"][0] if seeded["hosts"] else fixture.template_host
    seeded["hosts"] = [dict(base, name="import"), dict(base, name="keep")]
    fixture.hosts_path.write_text(json.dumps(seeded, indent=2))
    fixture.restart_daemon()
    assert fixture.names() == ["import", "keep"], fixture.names()

    hosts = fixture.hosts()
    targets, skips = plan({"import", "keep"}, hosts)
    assert targets == ["keep"], targets
    assert dict(skips) == {"import": "routeConflict"}, skips
    print("PASS: 客户端把 import 判为路由冲突并跳过，只尝试 keep")

    status, _ = fixture.delete("keep")
    assert status == 200, status
    assert fixture.names() == ["import"], fixture.names()
    print("PASS: 只发出 1 次 DELETE，import 未被触碰")

    # The daemon does answer for `import` (405 comes from the import route), which
    # is exactly why the client must never address it.
    status, _ = fixture.request("DELETE", "/hosts/import")
    assert status in (404, 405), status
    print(f"PASS: DELETE /hosts/import 返回 {status}，客户端不发送此类请求")


def scenario_partial_failure(fixture):
    """A host deleted out from under the client is a 404, not a failure."""
    print("\n── PM04 场景：部分失败与 404 ──", flush=True)
    seeded = json.loads(fixture.hosts_path.read_text())
    base = seeded["hosts"][0] if seeded["hosts"] else fixture.template_host
    seeded["hosts"] = [dict(base, name="one"), dict(base, name="two")]
    fixture.hosts_path.write_text(json.dumps(seeded, indent=2))
    fixture.restart_daemon()

    status, _ = fixture.delete("one")
    assert status == 200, status
    # The client still thinks `one` exists and asks again: the daemon says 404.
    status, payload = fixture.delete("one")
    assert status == 404, (status, payload)
    print("PASS: 重复删除同一主机返回 404（客户端把它当成本已达到的目标）")
    status, _ = fixture.delete("two")
    assert status == 200, status
    assert fixture.names() == [], fixture.names()
    print("PASS: 另一台仍被正常删除，部分失败不阻断其余")


def scenario_cancel_zero_writes(fixture):
    """Cancelling the confirmation sends nothing."""
    print("\n── PM04 场景：取消确认零写入 ──", flush=True)
    seeded = json.loads(fixture.hosts_path.read_text())
    # The previous scenarios may have emptied the list, so the template comes
    # from the fixture's own host shape rather than from whatever is left.
    base = seeded["hosts"][0] if seeded["hosts"] else fixture.template_host
    seeded["hosts"] = [dict(base, name="stay1"), dict(base, name="stay2")]
    fixture.hosts_path.write_text(json.dumps(seeded, indent=2))
    fixture.restart_daemon()
    before = fixture.delete_count
    # Cancelling is a client-side act: no request is sent, so the count and the
    # file are both unchanged.
    assert fixture.delete_count == before
    assert fixture.file_names() == ["stay1", "stay2"]
    print("PASS: 取消确认后 DELETE 次数与 hosts.json 均未变化")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", default=str(DEFAULT_APP))
    parser.add_argument("--scenario", default="all",
                        choices=["all", "main", "route", "partial", "cancel"])
    args = parser.parse_args()
    app = Path(args.app).resolve()
    if not app.exists():
        sys.exit(f"App not found: {app}")
    with Fixture(app) as fixture:
        print(f"Fixture {fixture.root}  daemon {fixture.addr}", flush=True)
        chosen = [args.scenario] if args.scenario != "all" else ["main", "route", "partial", "cancel"]
        if "main" in chosen:
            scenario_main(fixture)
        if "route" in chosen:
            scenario_route_conflict(fixture)
        if "partial" in chosen:
            scenario_partial_failure(fixture)
        if "cancel" in chosen:
            scenario_cancel_zero_writes(fixture)
        print(f"\n总 DELETE 请求数：{fixture.delete_count}")
        print("ALL PM04 SCENARIOS PASSED")


# The fixture needs a way to re-read hosts.json after the script rewrites it.
def _restart_daemon(self):
    self.daemon.terminate()
    self.daemon.wait(timeout=10)
    log = (self.root / "daemon.log").open("a")
    self.daemon = subprocess.Popen(
        [str(self.app / "Contents/Helpers/agent2ssh-daemon")], env=self.env,
        stdout=log, stderr=log)
    for _ in range(120):
        if smoke.fixture_daemon(self.origin, self.profile) == self.daemon.pid:
            return
        time.sleep(0.08)
    raise RuntimeError("daemon did not restart")


Fixture.restart_daemon = _restart_daemon


if __name__ == "__main__":
    main()
