#!/usr/bin/env python3
"""M12 real-window fixture: isolated daemon + synthetic host table + packaged app.

Creates a throwaway config dir with duplicate attribute values across groups,
empty/blank attributes, Chinese names, multi-tag hosts and a long owner value,
starts only the app's bundled daemon on a loopback high port, copies the app
with a unique bundle identifier for isolated preferences, and drives the real
sidebar with mouse and keyboard through `m12-host-filter-ui.swift`.

The fixture holds the shared `handoff/ui.lock` directory until its own app and
driver exit. Nothing outside the temporary profile/evidence directory is used.
"""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
from urllib.request import Request, urlopen

HERE = Path(__file__).resolve().parent
HANDOFF_ROOT = Path("/Users/yuqu/Vbercodeing/agent2ssh-mac78-handoff")
DEFAULT_APP = Path("/Users/yuqu/Vbercodeing/agent2ssh-mac78-handoff/M12/Agent2SSH Native.app")


def reserve_port():
    import socket
    sock = socket.socket()
    sock.bind(("127.0.0.1", 0))
    return sock


def wait_daemon(process, origin, profile):
    for _ in range(200):
        if process.poll() is not None:
            raise RuntimeError("fixture daemon exited before becoming ready")
        try:
            with urlopen(origin + "/health", timeout=0.5) as response:
                health = json.load(response)
            recorded = int((profile / "daemon.pid").read_text().strip())
            if recorded == health["pid"] and Path(health["config_dir"]).resolve() == profile.resolve():
                return health
        except Exception:
            pass
        time.sleep(0.05)
    raise RuntimeError("fixture daemon did not become ready")


SYNTHETIC_HOSTS = [
    {"name": "prod-db-01", "group": "prod", "env": "生产", "role": "数据库", "owner": "张三",
     "tags": ["主库", "核心"]},
    {"name": "prod-db-02", "group": "prod", "env": "生产", "role": "数据库", "owner": "张三",
     "tags": ["只读"]},
    {"name": "prod-web-01", "group": "prod", "env": "生产", "role": "Web", "owner": "李四",
     "tags": ["核心", "对外"]},
    {"name": "prod-case", "group": "prod", "env": "Prod", "role": " 数据库 ", "owner": "王五",
     "tags": ["核心", "只读"]},
    {"name": "staging-db", "group": "staging", "env": "预发", "role": "数据库", "owner": "张三",
     "tags": []},
    {"name": "staging-long", "group": "staging", "env": "预发", "role": "数据库",
     "owner": "非常长的负责人姓名用于验证窄窗和长值截断不会溢出侧边栏-张三-20261225",
     "tags": ["灰度发布环境标签一", "灰度发布环境标签二"]},
    {"name": "dev-box", "group": "dev", "role": "开发",
     "tags": ["测试", "核心"]},
    {"name": "dev-blank", "group": "dev", "env": "  ", "role": "", "owner": "   ",
     "tags": [" "]},
    {"name": "edge-ops", "group": "edge", "env": "生产", "role": "运维", "owner": "王五",
     "tags": ["只读"]},
]

SYNTHETIC_GROUPS = [
    {"id": "prod", "name": "生产组", "color": "#337755", "sort_order": 0},
    {"id": "staging", "name": "预发组", "color": "#335577", "sort_order": 1},
    {"id": "dev", "name": "开发组", "color": "#775533", "sort_order": 2},
    {"id": "edge", "name": "边缘组", "color": "#555555", "sort_order": 3},
]


def write_hosts(profile):
    host = {"host": "127.0.0.1", "port": 22, "user": "tester"}
    hosts = []
    for item in SYNTHETIC_HOSTS:
        entry = dict(host, **item)
        hosts.append(entry)
    payload = {"schema_version": 1, "hosts": hosts, "groups": SYNTHETIC_GROUPS}
    (profile / "hosts.json").write_text(json.dumps(payload, ensure_ascii=False, indent=2))


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=DEFAULT_APP)
    parser.add_argument("--evidence", type=Path, default=HANDOFF_ROOT / "M12" / "evidence")
    parser.add_argument("--inspect", action="store_true")
    parser.add_argument("--driver-arg", default=None)
    args = parser.parse_args()

    app = args.app.resolve()
    evidence = args.evidence.resolve()
    evidence.mkdir(parents=True, exist_ok=True)
    if not app.exists():
        sys.exit(f"App not found: {app}")

    lock = HANDOFF_ROOT / "ui.lock"
    owner = f"M12 pid={os.getpid()}\n"
    try:
        lock.mkdir()
    except FileExistsError:
        sys.exit(f"ui.lock is held: {lock}")
    (lock / "owner").write_text(owner)

    root = Path(tempfile.mkdtemp(prefix="a2m12-", dir="/private/tmp"))
    daemon = None
    app_pid = None
    fixture_app = root / "M12 Fixture.app"
    try:
        profile = root / "profile"
        profile.mkdir(mode=0o700)
        home = root / "home"
        home.mkdir(mode=0o700)
        shims = root / "bin"
        shims.mkdir(mode=0o700)
        security = shims / "security"
        security.write_text("#!/bin/sh\nexit 1\n")
        security.chmod(0o700)
        write_hosts(profile)
        before_sha = sha256(profile / "hosts.json")

        with reserve_port() as sock:
            daemon_port = sock.getsockname()[1]
        addr = f"127.0.0.1:{daemon_port}"
        origin = f"http://{addr}"
        env = {k: v for k, v in os.environ.items()
               if not k.startswith(("AGENT2SSH_", "SSH_"))
               and k not in ("SSH_AUTH_SOCK", "SSH_AGENT_PID", "SSH_ASKPASS")}
        env.update({
            "HOME": str(home),
            "CFFIXED_USER_HOME": str(home),
            "AGENT2SSH_CONFIG_DIR": str(profile),
            "AGENT2SSH_DAEMON_ADDR": addr,
            "AGENT2SSH_AUTO_UNLOCK": "0",
            "PATH": f"{shims}:{os.environ.get('PATH', os.defpath)}",
        })

        daemon_bin = app / "Contents/Helpers/agent2ssh-daemon"
        daemon_log = (root / "daemon.log").open("w")
        daemon = subprocess.Popen([str(daemon_bin)], env=env, stdout=daemon_log,
                                  stderr=subprocess.STDOUT, start_new_session=True)
        health = wait_daemon(daemon, origin, profile)
        assert health.get("ok") is True, health
        assert Path(health["config_dir"]).resolve() == profile.resolve(), health
        assert health["pid"] == daemon.pid, health
        exe = subprocess.check_output(["/bin/ps", "-p", str(daemon.pid), "-o", "comm="], text=True).strip()
        assert Path(exe).resolve() == daemon_bin.resolve(), (exe, daemon_bin)
        print(f"PASS health config_dir={health['config_dir']} pid={daemon.pid} exe={exe}", flush=True)

        shutil.copytree(app, fixture_app, symlinks=True)
        bundle_id = f"org.agent2ssh.native-m12-{os.getpid()}"
        subprocess.run(["/usr/libexec/PlistBuddy", "-c",
                        f"Set :CFBundleIdentifier {bundle_id}",
                        fixture_app / "Contents/Info.plist"], check=True)
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", fixture_app], check=True)
        subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", fixture_app], check=True)

        app_env = dict(env)
        app_env["AGENT2SSH_NATIVE_CLI"] = str(fixture_app / "Contents/Helpers/agent2ssh")

        def run_phase(phase_args, log_name):
            app_log = (root / log_name).open("w")
            process = subprocess.Popen(
                [str(fixture_app / "Contents/MacOS/Agent2SSHNative"),
                 "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"], env=app_env,
                stdout=app_log, stderr=subprocess.STDOUT)
            driver = ["swift", str(HERE / "m12-host-filter-ui.swift"), str(process.pid),
                      str(evidence), str(profile), origin, bundle_id] + phase_args
            try:
                result = subprocess.run(driver, env=env)
            finally:
                if process.poll() is None:
                    process.terminate()
                    try:
                        process.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        process.kill()
                app_log.close()
                source = root / log_name
                if source.exists():
                    shutil.copy2(source, evidence / ("fixture-" + log_name))
            return process.pid, result.returncode

        if args.inspect:
            driver_args = ["--inspect"]
            if args.driver_arg:
                driver_args.append(args.driver_arg)
            app_pid, code = run_phase(driver_args, "app-inspect.log")
            exits = [code]
        else:
            app_pid, code1 = run_phase([], "app-phase1.log")
            exits = [code1]
            if code1 == 0:
                pid2, code2 = run_phase(["--phase2"], "app-phase2.log")
                exits.append(code2)
        after_sha = sha256(profile / "hosts.json")
        summary = {
            "app": str(app),
            "fixture_app": str(fixture_app),
            "profile": str(profile),
            "daemon_pid": daemon.pid,
            "daemon_origin": origin,
            "app_pids": app_pid if isinstance(app_pid, list) else [app_pid],
            "hosts_sha256_before": before_sha,
            "hosts_sha256_after": after_sha,
            "driver_exits": exits,
        }
        (evidence / "fixture-summary.json").write_text(json.dumps(summary, indent=2))
        if any(exits):
            sys.exit(1)
        # Remove the unique fixture preference domain after both launches so
        # the synthetic display-field choice never leaks into daily defaults.
        subprocess.run(["/usr/bin/defaults", "delete", bundle_id],
                       env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    finally:
        for process in (daemon,):
            if process and process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
        source = root / "daemon.log"
        if source.exists():
            shutil.copy2(source, evidence / "fixture-daemon.log")
        try:
            owner_now = (lock / "owner").read_text()
            if owner_now == owner:
                (lock / "owner").unlink(missing_ok=True)
                lock.rmdir()
        except FileNotFoundError:
            pass
        shutil.rmtree(root, ignore_errors=True)


if __name__ == "__main__":
    main()
