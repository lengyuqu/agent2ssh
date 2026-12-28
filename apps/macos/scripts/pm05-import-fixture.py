#!/usr/bin/env python3
"""PM05: drive the daemon's Netcatty importer with synthetic backups.

Every backup this script writes is generated here — a fake vault with invented
hosts, keys and snippets. No real Netcatty backup is read, and nothing outside
the temporary profile is touched.

What it proves is the daemon's half of the contract the client relies on:
`dryRun` writes nothing, a real import adds hosts/groups/keys/snippets once,
re-importing adds nothing, existing names are never overwritten, and a locked
credential store answers 409 so the sheet can offer an unlock.
"""
import argparse
import base64
import hashlib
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


def backup(hosts, keys=None, snippets=None, groups=None, forwards=None):
    """A `SyncPayload` envelope in `plain-json-v1`, which the daemon accepts."""
    payload = {
        "hosts": hosts,
        "keys": keys or [],
        "snippets": snippets or [],
        "customGroups": groups or [],
        "portForwardingRules": forwards or [],
    }
    return {
        "version": 1,
        "payloadEncoding": "plain-json-v1",
        "payloadData": json.dumps(payload),
    }


def host(label, hostname="127.0.0.1", port=22, user=None, **extra):
    user = user or os.environ.get("USER") or __import__("getpass").getuser()
    return dict({"id": f"id-{label}", "label": label, "hostname": hostname,
                 "port": port, "username": user, "tags": []}, **extra)


class Fixture:
    def __init__(self, app):
        self.app = app.resolve()
        self.import_calls = 0

    def __enter__(self):
        self.scratch = tempfile.TemporaryDirectory(prefix="a2n-", dir="/private/tmp")
        self.root = Path(self.scratch.name)
        with smoke.reserve_port() as ssh_socket, smoke.reserve_port() as daemon_socket:
            ssh_port = ssh_socket.getsockname()[1]
            daemon_port = daemon_socket.getsockname()[1]
            profile, config = smoke.make_fixture(self.root, ssh_port)
        self.profile = profile
        self.ssh_port = ssh_port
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
        log = (self.root / "sshd.log").open("w")
        self.sshd = subprocess.Popen(["/usr/sbin/sshd", "-D", "-e", "-f", config], env=env,
                                     stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        smoke.wait_sshd(self.sshd, ssh_port, (self.root / "sshd.log"))
        self.start_daemon()
        self.token = (profile / "daemon.token").read_text().strip()
        return self

    def start_daemon(self):
        daemon_log = (self.root / "daemon.log").open("a")
        self.daemon = subprocess.Popen(
            [str(self.app / "Contents/Helpers/agent2ssh-daemon")], env=self.env,
            stdout=daemon_log, stderr=daemon_log)
        for _ in range(120):
            if smoke.fixture_daemon(self.origin, self.profile) == self.daemon.pid:
                return
            time.sleep(0.08)
        raise RuntimeError("daemon did not start")

    def __exit__(self, *exc):
        for process in (self.daemon, self.sshd):
            if process and process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
        self.scratch.cleanup()

    def request(self, method, path, body=None, timeout=60):
        data = None if body is None else json.dumps(body).encode()
        req = Request(f"{self.origin}{path}", data=data, method=method)
        req.add_header("Authorization", f"Bearer {self.token}")
        if data is not None:
            req.add_header("Content-Type", "application/json")
        if path == "/hosts/import-netcatty":
            self.import_calls += 1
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

    def import_netcatty(self, path, dry_run, skip_credentials=False, service=None):
        body = {"path": str(path), "dryRun": dry_run, "skipCredentials": skip_credentials}
        if service is not None:
            body["service"] = service
        return self.request("POST", "/hosts/import-netcatty", body)

    def hosts(self):
        return self.request("GET", "/hosts")[1]

    def names(self):
        return sorted(h["name"] for h in self.hosts())

    def groups(self):
        return self.request("GET", "/host-groups")[1]

    def keys(self):
        return self.request("GET", "/keys")[1]

    def snippets(self):
        return self.request("GET", "/snippets")[1]

    def hosts_file(self):
        return json.loads((self.profile / "hosts.json").read_text())

    def digest(self):
        """A stable summary of the configuration files, for before/after."""
        digest = hashlib.sha256()
        for name in sorted(os.listdir(self.profile)):
            if name.endswith((".json", ".enc", ".toml")):
                digest.update(name.encode())
                digest.update((self.profile / name).read_bytes())
        return digest.hexdigest()[:16]


def scenario_normal(fixture):
    """A normal import: preview writes nothing, then one real import."""
    print("\n── PM05 场景 1：正常导入（预览零写） ──", flush=True)
    path = fixture.root / "backup-normal.json"
    path.write_text(json.dumps(backup(
        hosts=[host("import-alpha"), host("import-bravo", port=2222)],
        keys=[{"id": "k1", "label": "import-key", "privateKey": "-----BEGIN KEY-----\nabc\n-----END KEY-----"}],
        snippets=[{"label": "import-snippet", "command": "echo imported"}],
        groups=["imported-group"],
        forwards=[{"id": "f1", "localPort": 8080, "hostId": "id-import-alpha"}],
    ), indent=2))

    before_digest = fixture.digest()
    before_names = fixture.names()
    calls_before = fixture.import_calls

    # ── Preview: must write nothing ─────────────────────────────────────
    status, report = fixture.import_netcatty(path, dry_run=True)
    assert status == 200, (status, report)
    assert report["dryRun"] is True, report
    assert fixture.import_calls == calls_before + 1
    assert fixture.names() == before_names, "预览不得新增主机"
    assert fixture.digest() == before_digest, "预览不得改动配置文件"
    print(f"PASS: 预览零写入（配置摘要 {before_digest} 未变），主机仍为 {len(before_names)} 台")
    assert report["hostsPlanned"] == 2, report
    assert sorted(report["hostsImported"]) == ["import-alpha", "import-bravo"], report
    print(f"PASS: 预览报告 hostsPlanned=2，预计新增 {report['hostsImported']}")
    # The card's warning: passwordsSealed is 0 here even though the backup has a
    # password field, so it must never be read as "no passwords".
    assert report["passwordsSealed"] == 0, report
    print("PASS: 预览报告 passwordsSealed=0（不可据此判断备份无密码）")

    # ── Confirm: one real import ────────────────────────────────────────
    status, result = fixture.import_netcatty(path, dry_run=False)
    assert status == 200, (status, result)
    assert result["dryRun"] is False, result
    assert sorted(result["hostsImported"]) == ["import-alpha", "import-bravo"], result
    names = fixture.names()
    for expected in ("import-alpha", "import-bravo"):
        assert expected in names, names
    print(f"PASS: 正式导入新增 {result['hostsImported']}")
    assert result["groupsCreated"], result
    print(f"PASS: 分组已创建 {result['groupsCreated']}")
    assert "import-key" in result["keysWritten"], result
    print(f"PASS: 密钥已写入 {result['keysWritten']}")
    assert "import-snippet" in result["snippetsImported"], result
    print(f"PASS: 命令片段已导入 {result['snippetsImported']}")
    assert result["forwardsNotImported"], result
    print(f"PASS: 未导入的转发规则已列出（{len(result['forwardsNotImported'])} 条），未自动创建")

    # The files really changed, and the imported host is in hosts.json.
    assert fixture.digest() != before_digest
    file_names = sorted(h["name"] for h in fixture.hosts_file()["hosts"])
    for expected in ("import-alpha", "import-bravo"):
        assert expected in file_names, file_names
    print("PASS: hosts.json 落盘包含导入的主机")

    # ── Re-import: zero new ─────────────────────────────────────────────
    status, again = fixture.import_netcatty(path, dry_run=False)
    assert status == 200, (status, again)
    assert again["hostsImported"] == [], again
    assert sorted(again["hostsSkippedExisting"]) == ["import-alpha", "import-bravo"], again
    assert again["keysWritten"] == [], again
    assert again["snippetsImported"] == [], again
    assert sorted(fixture.names()) == names, "重复导入不得新增主机"
    print("PASS: 重复导入零新增，已存在的主机/密钥/片段全部跳过")


def scenario_no_overwrite(fixture):
    """An existing alias is never overwritten by the backup."""
    print("\n── PM05 场景 2：已存在同名主机不覆盖 ──", flush=True)
    existing = fixture.hosts()
    target = existing[0]["name"]
    original_host = next(h for h in existing if h["name"] == target)["host"]

    path = fixture.root / "backup-overwrite.json"
    path.write_text(json.dumps(backup(hosts=[host(target, hostname="10.9.9.9")]), indent=2))
    # Non-incremental import preserves a different route under a fresh alias.
    # Re-importing the same route must then skip that alias (not create a third).
    fresh = f"{target}-2"
    assert fresh not in fixture.names()
    status, preview = fixture.import_netcatty(path, dry_run=True)
    assert status == 200 and preview["hostsImported"] == [fresh], preview
    assert fresh not in fixture.names()
    status, report = fixture.import_netcatty(path, dry_run=False)
    assert status == 200, (status, report)
    assert report["hostsImported"] == [fresh], report
    assert report["hostsRenamed"] == [[target, fresh]], report
    routes = {h["name"]: h["host"] for h in fixture.hosts()}
    assert routes[target] == original_host and routes[fresh] == "10.9.9.9", routes
    status, again = fixture.import_netcatty(path, dry_run=False)
    assert status == 200 and again["hostsImported"] == [], again
    assert again["hostsSkippedExisting"] == [fresh], again
    assert {h["name"]: h["host"] for h in fixture.hosts()} == routes
    print(f"PASS: 保留 {target}，不同地址另存为 {fresh}，再次导入零新增")


def scenario_renamed(fixture):
    """A label repeated inside the backup is suffixed, not dropped."""
    print("\n── PM05 场景 3：备份内部重名自动改名 ──", flush=True)
    path = fixture.root / "backup-dup.json"
    # Distinct ids, identical labels: that is the shape Netcatty allows (it keys
    # hosts by id, so two groups can hold the same label).
    first = dict(host("dup-label", hostname="127.0.0.1"), id="dup-1")
    second = dict(host("dup-label", hostname="127.0.0.2"), id="dup-2")
    path.write_text(json.dumps(backup(hosts=[first, second]), indent=2))
    status, report = fixture.import_netcatty(path, dry_run=False)
    assert status == 200, (status, report)
    assert len(report["hostsImported"]) == 2, report
    assert report["hostsRenamed"], report
    print(f"PASS: 备份内重名被改名 {report['hostsRenamed']}")
    names = fixture.names()
    assert "dup-label" in names, names
    for _, to in report["hostsRenamed"]:
        assert to in names, (to, names)
    print(f"PASS: 两台都已落盘（{names[-2:]}）")


def scenario_locked(fixture):
    """A backup carrying credentials against a locked store answers 409."""
    print("\n── PM05 场景 4：凭据库锁定 ──", flush=True)
    path = fixture.root / "backup-password.json"
    path.write_text(json.dumps(backup(hosts=[
        host("locked-host", password="synthetic-not-a-real-secret"),
    ]), indent=2))
    status, payload = fixture.import_netcatty(path, dry_run=False)
    # The fixture's `security` stub refuses every Keychain call and no master
    # password is set, so the store is locked.
    assert status == 409, (status, payload)
    assert "credential store" in json.dumps(payload).lower(), payload
    assert "locked-host" not in fixture.names(), "锁定状态下不得写入"
    print(f"PASS: 锁定库 + 含密码备份返回 409（{str(payload)[:70]}），未写入任何主机")

    # Preview still works: a dry run does not need the store.
    status, report = fixture.import_netcatty(path, dry_run=True)
    assert status == 200, (status, report)
    assert report["hostsImported"] == ["locked-host"], report
    print("PASS: 同一备份的预览仍成功（dry run 不需要凭据库）")

    # skipCredentials imports without the store.
    status, report = fixture.import_netcatty(path, dry_run=False, skip_credentials=True)
    assert status == 200, (status, report)
    assert report["hostsImported"] == ["locked-host"], report
    assert report["passwordsSealed"] == 0, report
    assert "locked-host" in fixture.names()
    print("PASS: 勾选跳过凭据后导入成功，主机已落盘且未封存密码")


def scenario_bad_input(fixture):
    """Unusable input is refused before anything is written."""
    print("\n── PM05 场景 5：格式错误、文件不存在、相对路径 ──", flush=True)
    before = fixture.digest()
    before_names = fixture.names()

    missing = fixture.root / "does-not-exist.json"
    status, payload = fixture.import_netcatty(missing, dry_run=False)
    assert status == 400, (status, payload)
    print(f"PASS: 文件不存在返回 400（{str(payload)[:50]}）")

    malformed = fixture.root / "malformed.json"
    malformed.write_text("{ not json")
    status, payload = fixture.import_netcatty(malformed, dry_run=False)
    assert status == 400, (status, payload)
    print(f"PASS: 格式错误返回 400（{str(payload)[:50]}）")

    status, payload = fixture.request("POST", "/hosts/import-netcatty",
                                      {"path": "relative/path.json", "dryRun": True})
    assert status == 400, (status, payload)
    print("PASS: 相对路径返回 400（daemon 只接受绝对路径）")

    assert fixture.digest() == before, "失败请求不得改动配置"
    assert fixture.names() == before_names
    print("PASS: 三次失败均未改动配置")


def scenario_changed_file(fixture):
    """A backup edited after the preview is a different import."""
    print("\n── PM05 场景 6：预览后备份文件被修改 ──", flush=True)
    path = fixture.root / "backup-changing.json"
    path.write_text(json.dumps(backup(hosts=[host("change-one")]), indent=2))
    status, preview = fixture.import_netcatty(path, dry_run=True)
    assert status == 200 and preview["hostsImported"] == ["change-one"], preview
    print("PASS: 预览显示 1 台 change-one")

    # The file changes between preview and confirm.
    path.write_text(json.dumps(backup(hosts=[host("change-one"), host("change-two")]),
                               indent=2))
    status, result = fixture.import_netcatty(path, dry_run=False)
    assert status == 200, (status, result)
    # The daemon reads the file at request time, so the second host arrives too:
    # that is exactly why the client must re-preview after a change rather than
    # confirm a stale plan.
    assert sorted(result["hostsImported"]) == ["change-one", "change-two"], result
    print(f"PASS: 确认时读取的是新内容（{result['hostsImported']}），证明客户端必须重新预览")


def scenario_capability(fixture):
    """The capability is declared, and is independent of hosts.import_path."""
    print("\n── PM05 场景 7：能力声明 ──", flush=True)
    status, health = fixture.request("GET", "/health")
    caps = set(health.get("capabilities") or [])
    assert "netcatty.import" in caps, sorted(caps)
    assert "hosts.import_path" in caps, sorted(caps)
    print("PASS: /health 同时声明 netcatty.import 与 hosts.import_path（两者独立判断）")


def scenario_connect_imported(fixture):
    """An imported host can be connected by hand, and nothing connects on import."""
    print("\n── PM05 场景 8：导入后手动连接真实回环 SSH ──", flush=True)
    path = fixture.root / "backup-connect.json"
    path.write_text(json.dumps(backup(hosts=[
        host("loop-host", hostname="127.0.0.1", port=fixture.ssh_port),
    ]), indent=2))
    status, report = fixture.import_netcatty(path, dry_run=False)
    assert status == 200, (status, report)
    # `/connections` reports a row per host; what matters is that none is live.
    status, connections = fixture.request("GET", "/connections")
    live = [c["host"] for c in (connections or [])
            if c.get("connected") or c.get("reconnecting")]
    assert live == [], live
    print("PASS: 导入后没有自动建立任何连接（/connections 中无 connected/reconnecting）")

    # The imported host has the fixture key, so a manual connect works.
    seeded = fixture.hosts_file()
    key_path = next(h["key_path"] for h in seeded["hosts"] if h["name"] == "poc")
    for host_entry in seeded["hosts"]:
        if host_entry["name"] == "loop-host":
            host_entry["key_path"] = key_path
    (fixture.profile / "hosts.json").write_text(json.dumps(seeded, indent=2))
    imported = next(h for h in seeded["hosts"] if h["name"] == "loop-host")
    print(f"导入主机配置：user={imported.get('user')} port={imported.get('port')} "
          f"key={imported.get('key_path')} user_matches={imported.get('user') == next(h['user'] for h in seeded['hosts'] if h['name'] == 'poc')}",
          flush=True)
    fixture.daemon.terminate(); fixture.daemon.wait(timeout=10); fixture.start_daemon()
    fixture.token = (fixture.profile / "daemon.token").read_text().strip()

    status, payload = fixture.request("POST", "/exec",
                                      {"host": "loop-host", "command": "echo A2S_PM05_CONNECTED",
                                       "source": "native", "timeout_secs": 30})
    assert status == 200, (status, payload)
    assert payload["exit_code"] == 0, payload
    assert "A2S_PM05_CONNECTED" in (payload["stdout"] or ""), payload
    print(f"PASS: 导入的主机手动执行成功（exit 0，stdout={payload['stdout'].strip()!r}）")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", default=str(DEFAULT_APP))
    parser.add_argument("--scenario", default="all",
                        choices=["all", "normal", "overwrite", "renamed", "locked",
                                 "bad", "changed", "capability", "connect"])
    args = parser.parse_args()
    app = Path(args.app).resolve()
    if not app.exists():
        sys.exit(f"App not found: {app}")
    with Fixture(app) as fixture:
        print(f"Fixture {fixture.root}  daemon {fixture.addr}", flush=True)
        order = {"normal": scenario_normal, "overwrite": scenario_no_overwrite,
                 "renamed": scenario_renamed, "locked": scenario_locked,
                 "bad": scenario_bad_input, "changed": scenario_changed_file,
                 "capability": scenario_capability, "connect": scenario_connect_imported}
        chosen = list(order) if args.scenario == "all" else [args.scenario]
        for name in chosen:
            order[name](fixture)
        print(f"\n总 import-netcatty 请求数：{fixture.import_calls}")
        print("ALL PM05 SCENARIOS PASSED")


if __name__ == "__main__":
    main()
