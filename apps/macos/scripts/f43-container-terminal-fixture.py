#!/usr/bin/env python3
"""F43 real-machine verification: one-click container terminal on macOS.

Requirements:
  * Apple `container` CLI installed and its service running (the only runtime
    available in the isolated acceptance environment is exercised live).
  * No open Terminal.app windows at start (the probe refuses rather than
    touching a user's Terminal windows).
  * The shared `ui.lock` directory under `--lock-root` must be free; this
    script acquires it atomically with mkdir, writes its owner/PID/time and
    releases only its own lock on exit.

What it does:
  1. Creates two uniquely named disposable `alpine:3.20` Apple containers and
     records their IDs, creation timestamps and the runtime's prior container
     set (only these two are ever removed/modified).
  2. Copies the built app to a private bundle ID (same binaries, recorded
     hashes) and starts it with a throwaway HOME/config dir/loopback daemon.
  3. In the real window: selects rows, presses "Open in Terminal" from the
     selected row's details, verifies the honest "requested" notice, types a
     command into the real Terminal.app window, checks the unique marker in
     the target container via the runtime and its absence in the other one,
     exits the shell and verifies the app still refreshes/selects (no launch).
  4. Stops the second test container while the app list is stale and clicks
     its row action: must show a refusal and open no Terminal window.
  5. Removes and recreates the same-name second container (new creationDate)
     while the list is stale: must refuse as recreated and open no window.
  6. Cleans up its own app/daemon/containers/Terminal window and compares the
     runtime container set with the initial snapshot.
"""
from __future__ import annotations

import argparse
import datetime
import hashlib
import json
import os
import plistlib
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request
import uuid
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[2]
PROJECT = HERE.parent
DEFAULT_APP = PROJECT / ".build" / "Agent2SSH Native.app"
CONTAINER = shutil.which("container") or "/usr/local/bin/container"
IMAGE = "alpine:3.20"


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def reserve_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def screen_locked() -> bool:
    try:
        raw = subprocess.check_output(["ioreg", "-n", "Root", "-d", "1", "-a"], timeout=10)
        data = plistlib.loads(raw)
        if isinstance(data, list):
            data = data[0]
        return bool(data.get("IOConsoleLocked")) or any(
            user.get("CGSSessionScreenIsLocked") for user in data.get("IOConsoleUsers", [])
        )
    except Exception:
        return False


def container_json(*args: str, timeout: int = 60):
    result = subprocess.run([CONTAINER, *args], capture_output=True, text=True,
                            timeout=timeout)
    return result


def container_list_all() -> list[dict]:
    result = container_json("list", "--all", "--format", "json")
    if result.returncode != 0:
        raise RuntimeError(f"container list --all failed: {result.stderr.strip()}")
    return json.loads(result.stdout or "[]")


def terminal_windows() -> int:
    script = (
        'tell application "System Events"\n'
        ' if exists process "Terminal" then\n'
        '  return count of windows of process "Terminal"\n'
        ' else\n'
        '  return 0\n'
        ' end if\n'
        'end tell'
    )
    result = subprocess.run(["osascript", "-e", script], capture_output=True, text=True)
    if result.returncode != 0:
        return 0
    try:
        return int(result.stdout.strip())
    except ValueError:
        return 0


def osa(script: str) -> str:
    result = subprocess.run(["osascript", "-e", script], capture_output=True, text=True)
    if result.returncode != 0:
        raise RuntimeError(f"osascript failed: {result.stderr.strip()}")
    return result.stdout.strip()


class UiLock:
    def __init__(self, root: Path, wait_seconds: float = 0):
        self.lock = root / "ui.lock"
        self.owner = f"F43 PID={os.getpid()} {datetime.datetime.now().isoformat()}"
        self.acquired = False
        self.wait_seconds = wait_seconds

    def acquire(self) -> None:
        self.lock.parent.mkdir(parents=True, exist_ok=True)
        deadline = time.time() + max(0.0, self.wait_seconds)
        announced = False
        while True:
            try:
                self.lock.mkdir()
                break
            except FileExistsError:
                detail = ""
                for name in ("owner", "owner.txt"):
                    path = self.lock / name
                    if path.exists():
                        detail = path.read_text(errors="replace").strip()
                        break
                if time.time() >= deadline:
                    raise RuntimeError(f"ui.lock is held ({detail or 'unknown owner'}); refusing to start")
                if not announced:
                    print(f"waiting for ui.lock ({detail or 'unknown owner'})", flush=True)
                    announced = True
                time.sleep(0.3)
        self.acquired = True
        self.owner = f"F43 PID={os.getpid()} {datetime.datetime.now().isoformat()}"
        (self.lock / "owner").write_text(self.owner)
        (self.lock / "owner.txt").write_text(self.owner)

    def release(self) -> None:
        if not self.acquired:
            return
        try:
            if (self.lock / "owner").read_text() == self.owner and \
                    (self.lock / "owner.txt").read_text() == self.owner:
                (self.lock / "owner").unlink()
                (self.lock / "owner.txt").unlink()
                self.lock.rmdir()
        except FileNotFoundError:
            pass


def wait_daemon(process: subprocess.Popen, origin: str, profile: Path) -> dict:
    for _ in range(300):
        if process.poll() is not None:
            raise RuntimeError("fixture daemon exited before becoming ready")
        try:
            with urllib.request.urlopen(origin + "/health", timeout=0.5) as response:
                health = json.load(response)
            recorded = int((profile / "daemon.pid").read_text().strip())
            if recorded == health["pid"] and Path(health["config_dir"]).resolve() == profile.resolve():
                return health
        except Exception:
            pass
        time.sleep(0.05)
    raise RuntimeError("fixture daemon did not become ready")


def wait_until(label: str, timeout: float, predicate):
    deadline = time.time() + timeout
    last = None
    while time.time() < deadline:
        try:
            value = predicate()
            if value:
                return value
        except Exception as error:  # noqa: BLE001
            last = error
        time.sleep(0.2)
    raise RuntimeError(f"timed out waiting for {label} ({last})")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=DEFAULT_APP)
    parser.add_argument("--evidence", type=Path, default=Path(__file__).resolve().parent)
    parser.add_argument("--lock-root", type=Path,
                        default=REPO.parent / "agent2ssh-mac2-handoff")
    parser.add_argument("--wait-lock-seconds", type=float, default=0,
                        help="queue for the shared ui.lock directory up to N seconds")
    args = parser.parse_args()
    app = args.app.resolve()
    evidence = args.evidence.resolve()
    evidence.mkdir(parents=True, exist_ok=True)
    if not app.exists():
        print(f"App not found: {app}", file=sys.stderr)
        return 2

    lock = UiLock(args.lock_root.resolve(), args.wait_lock_seconds)
    summary: dict = {"app": str(app), "started": datetime.datetime.now().isoformat(),
                     "checks": [], "containers": {}, "terminal_was_running": False}
    root = None
    daemon = None
    app_process = None
    report = None
    created_containers: list[str] = []
    terminal_owned = False
    token = uuid.uuid4().hex[:10]
    marker = f"A2S_F43_MARKER_{token}"
    marker_path = f"/tmp/a2s-f43-{token}.txt"

    def check(name: str, ok: bool, detail=""):
        summary["checks"].append({"name": name, "ok": bool(ok), "detail": str(detail)})
        if not ok:
            raise RuntimeError(f"check failed: {name}: {detail}")
        print(f"PASS {name} {detail}".rstrip(), flush=True)

    try:
        lock.acquire()
        if screen_locked():
            raise RuntimeError("screen is locked; real foreground interaction cannot run")
        status = container_json("system", "status")
        check("apple.service.running", status.returncode == 0 and "running" in status.stdout,
              status.stdout.splitlines()[:6])
        check("terminal.no_open_windows", terminal_windows() == 0,
              "close Terminal windows before running this probe")
        terminal_owned = True
        baseline = container_list_all()
        baseline_ids = {row.get("id") for row in baseline}
        summary["baseline_containers"] = sorted(str(item) for item in baseline_ids)

        root = Path(tempfile.mkdtemp(prefix="a2s43-", dir="/private/tmp"))
        profile = root / "profile"
        profile.mkdir(mode=0o700)
        home = root / "home"
        home.mkdir(mode=0o700)
        shims = root / "bin"
        shims.mkdir(mode=0o700)
        security = shims / "security"
        security.write_text("#!/bin/sh\nexit 1\n")
        security.chmod(0o700)

        # Minimal valid profile from the repository's development template.
        raw_templates = json.loads((REPO / "src" / "lib" / "config-templates.json").read_text())
        templates = raw_templates if isinstance(raw_templates, dict) else {
            item["id"]: item for item in raw_templates}
        dev = templates["development"]
        (profile / "hosts.json").write_text(json.dumps(
            {"schema_version": 1, "hosts": [], "groups": []}))
        (profile / "policy.toml").write_text(dev["policyToml"])
        (profile / "execution_limits.toml").write_text(dev["limitsToml"])

        # Copy the packaged app to a private bundle identifier; record hashes.
        fixture_app = root / "F43 Fixture.app"
        shutil.copytree(app, fixture_app, symlinks=True)
        originals = {}
        for rel in ["Contents/MacOS/Agent2SSHNative", "Contents/Helpers/agent2ssh",
                    "Contents/Helpers/agent2ssh-daemon", "Contents/Helpers/agent2ssh-mcp"]:
            originals[rel] = sha256(app / rel)
            check_ok = (app / rel).read_bytes() == (fixture_app / rel).read_bytes()
            if not check_ok:
                raise RuntimeError(f"fixture copy changed {rel}")
        summary["binary_sha256"] = originals
        bundle_id = f"org.agent2ssh.native-f43-{uuid.uuid4().hex[:10]}"
        subprocess.run(["/usr/libexec/PlistBuddy", "-c", "Set :CFBundleIdentifier " + bundle_id,
                        str(fixture_app / "Contents/Info.plist")], check=True,
                       capture_output=True)
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(fixture_app)],
                       check=True, capture_output=True)
        subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(fixture_app)],
                       check=True, capture_output=True)
        summary["fixture_app_sha256"] = {
            rel: sha256(fixture_app / rel) for rel in originals
        }
        summary["bundle_id"] = bundle_id

        # Start isolated fixture daemon before creating containers (only the
        # disposable test containers are added to the runtime).
        port = reserve_port()
        addr = f"127.0.0.1:{port}"
        origin = f"http://{addr}"
        env = {key: value for key, value in os.environ.items()
               if not key.startswith(("AGENT2SSH_", "SSH_"))
               and key not in ("SSH_AUTH_SOCK", "SSH_AGENT_PID", "SSH_ASKPASS")}
        env.update({
            "HOME": str(home),
            "CFFIXED_USER_HOME": str(home),
            "AGENT2SSH_CONFIG_DIR": str(profile),
            "AGENT2SSH_DAEMON_ADDR": addr,
            "AGENT2SSH_AUTO_UNLOCK": "0",
            "AGENT2SSH_CONTAINER_AUTOSTART": "0",
            "PATH": f"{shims}:{os.environ.get('PATH', os.defpath)}",
        })
        daemon_log = root / "daemon.log"
        with daemon_log.open("w") as log:
            daemon = subprocess.Popen([str(fixture_app / "Contents/Helpers/agent2ssh-daemon")],
                                      env=env, stdout=log, stderr=subprocess.STDOUT,
                                      start_new_session=True)
        health = wait_daemon(daemon, origin, profile)
        check("daemon.health", health.get("ok") is True and health["pid"] == daemon.pid,
              f"pid={daemon.pid} config={health['config_dir']}")
        exe = subprocess.check_output(["/bin/ps", "-p", str(daemon.pid), "-o", "comm="],
                                      text=True).strip()
        check("daemon.executable", Path(exe).resolve() ==
              (fixture_app / "Contents/Helpers/agent2ssh-daemon").resolve(), exe)
        check("daemon.capability.containers", "containers.discover" in (health.get("capabilities") or []),
              sorted(health.get("capabilities") or []))

        # Create two disposable containers with unique names.
        names = {"a": f"a2s-f43-a-{token}", "b": f"a2s-f43-b-{token}"}
        summary["containers"]["names"] = names
        for key, name in names.items():
            if name in baseline_ids:
                raise RuntimeError(f"refusing to reuse pre-existing container {name}")
            create = container_json("create", "--name", name, IMAGE, "sleep", "3600", timeout=90)
            if create.returncode != 0:
                raise RuntimeError(f"container create {name} failed: {create.stderr.strip()}")
            created_containers.append(name)
            start = container_json("start", name)
            if start.returncode != 0:
                raise RuntimeError(f"container start {name} failed: {start.stderr.strip()}")
        rows = {row["id"]: row for row in container_list_all() if row.get("id") in names.values()}
        check("containers.created.running",
              all(row["status"].get("state") == "running" for row in rows.values()),
              {name: rows[name]["status"].get("state") for name in names.values()})
        creation = {name: rows[name]["configuration"].get("creationDate") for name in names.values()}
        summary["containers"]["creation_date"] = creation
        summary["containers"]["targets"] = {
            key: f"apple_exec:local:{name}" for key, name in names.items()
        }

        # Launch the isolated app from the same bundle copy.
        app_env = dict(env)
        app_env["AGENT2SSH_NATIVE_CLI"] = str(fixture_app / "Contents/Helpers/agent2ssh")
        app_log = root / "app.log"
        with app_log.open("w") as log:
            app_process = subprocess.Popen(
                [str(fixture_app / "Contents/MacOS/Agent2SSHNative"),
                 "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"],
                env=app_env, stdout=log, stderr=subprocess.STDOUT)
        time.sleep(2.0)
        check("app.running", app_process.poll() is None, f"pid={app_process.pid}")
        # Confirm the daemon health still points at our isolated instance.
        with urllib.request.urlopen(origin + "/health", timeout=2) as response:
            live_health = json.load(response)
        check("app.daemon.shared_instance", live_health.get("pid") == daemon.pid,
              f"daemon={daemon.pid}")

        driver = HERE / "f43-container-terminal-ui.swift"

        def terminal_text() -> str:
            result = subprocess.run(["swift", str(driver), "terminal-text"],
                                    env=env, capture_output=True, text=True, timeout=30)
            return result.stdout if result.returncode == 0 else ""

        def terminal_prompt_ready() -> bool:
            text = terminal_text()
            return "/ #" in text or "~ #" in text

        def terminal_type(text: str, enter: bool = True) -> None:
            result = subprocess.run(["swift", str(driver), "terminal-type", text,
                                     "1" if enter else "0"],
                                    env=env, capture_output=True, text=True, timeout=30)
            if result.returncode != 0:
                raise RuntimeError(f"terminal type failed: {result.stderr.strip()}")

        def terminal_close() -> None:
            subprocess.run(["swift", str(driver), "terminal-close"],
                           env=env, capture_output=True, text=True, timeout=45)

        def run_driver(mode: str) -> dict:
            result = subprocess.run(
                ["swift", str(driver), mode, str(app_process.pid), str(evidence),
                 summary["containers"]["targets"]["a"], summary["containers"]["targets"]["b"]],
                env=env, capture_output=True, text=True, timeout=120)
            print(result.stdout.strip(), flush=True)
            if result.stderr.strip():
                print(result.stderr.strip(), file=sys.stderr, flush=True)
            if result.returncode != 0:
                raise RuntimeError(f"UI driver {mode} failed: {result.stderr.strip()}")
            report_path = evidence / f"f43-ui-{mode}.json"
            return json.loads(report_path.read_text())

        # 1. Real open from the selected-row detail panel.
        before_windows = terminal_windows()
        report = run_driver("open-detail-a")
        check("ui.select.detail", report.get("detailAppeared") is True)
        check("ui.open.requested_notice",
              "已请求在 Terminal.app 中打开" in report.get("notice", "") and
              "不代表已进入容器" in report.get("notice", ""), report.get("notice"))
        check("ui.open.no_error", report.get("error", "") == "", report.get("error", ""))
        wait_until("Terminal window", 15, lambda: terminal_windows() == before_windows + 1)
        summary["terminal_was_running"] = False
        check("terminal.window.opened", terminal_windows() == 1)
        time.sleep(0.8)

        # 2. Wait for the real interactive shell prompt, then type a command.
        wait_until("Terminal shell prompt", 20, terminal_prompt_ready)
        time.sleep(0.5)
        command = f"echo {marker} > {marker_path} && cat {marker_path}"
        terminal_type(command, enter=True)
        contents = wait_until("marker in Terminal", 20,
                              lambda: marker in terminal_text() and terminal_text())
        (evidence / "terminal-contents.txt").write_text(contents)
        shot = subprocess.run(["swift", str(driver), "terminal-shot",
                               str(evidence / "f43-terminal-a.png")],
                              env=env, capture_output=True, text=True, timeout=60)
        print(shot.stdout.strip(), flush=True)
        if shot.returncode != 0:
            raise RuntimeError(f"terminal screenshot failed: {shot.stderr.strip()}")
        check("terminal.marker.typed_and_shown", marker in contents)

        # 3. Independent runtime verification: only target A holds the marker.
        inside_a = subprocess.run([CONTAINER, "exec", names["a"], "/bin/sh", "-c",
                                   f"cat {marker_path}"], capture_output=True, text=True, timeout=60)
        check("runtime.target_a.has_marker",
              inside_a.returncode == 0 and inside_a.stdout.strip() == marker,
              (inside_a.returncode, inside_a.stdout.strip(), inside_a.stderr.strip()))
        inside_b = subprocess.run([CONTAINER, "exec", names["b"], "/bin/sh", "-c",
                                   f"test ! -e {marker_path}"], capture_output=True, text=True,
                                  timeout=60)
        check("runtime.target_b.zero_marker", inside_b.returncode == 0,
              (inside_b.returncode, inside_b.stdout.strip(), inside_b.stderr.strip()))
        check("host.zero_marker", not Path(marker_path).exists(), marker_path)

        # 4. Exit the container shell; close only our Terminal window.
        terminal_type("exit", enter=True)
        time.sleep(1.5)
        if terminal_windows() > 0:
            terminal_close()
        wait_until("Terminal window closed", 12, lambda: terminal_windows() == 0)
        check("terminal.closed", terminal_windows() == 0)
        subprocess.run(["osascript", "-e", 'tell application "Terminal" to quit'],
                       capture_output=True, timeout=15)
        check("app.after_exit.alive", app_process.poll() is None)

        # 5. Refresh/selection must not launch and app stays usable.
        report = run_driver("after-refresh")
        check("ui.after_exit.refresh_select_no_launch",
              report.get("terminalWindows") == 0 and report.get("detailAppeared") is True,
              report)
        check("app.after_refresh.alive", app_process.poll() is None)

        # 6. Stale target: stop only our container B while the list is stale.
        stop = container_json("stop", names["b"])
        check("container_b.stopped", stop.returncode == 0, stop.stderr.strip())
        report = run_driver("stale-row-b")
        check("ui.stale.refused",
              "未在运行" in report.get("error", "") and
              "未请求打开终端" in report.get("error", ""), report.get("error"))
        check("ui.stale.zero_terminal", report.get("terminalWindows") == 0)
        check("terminal.zero_after_stale", terminal_windows() == 0)

        # 7. Same-name recreated container: remove + recreate B with the same
        # name (new creationDate), app list still shows the old instance.
        remove = container_json("rm", "-f", names["b"])
        check("container_b.removed", remove.returncode == 0, remove.stderr.strip())
        time.sleep(1.1)
        create = container_json("create", "--name", names["b"], IMAGE, "sleep", "3600", timeout=90)
        if create.returncode != 0:
            raise RuntimeError(f"recreate {names['b']} failed: {create.stderr.strip()}")
        start = container_json("start", names["b"])
        if start.returncode != 0:
            raise RuntimeError(f"restart recreated {names['b']} failed: {start.stderr.strip()}")
        new_rows = {row["id"]: row for row in container_list_all() if row.get("id") == names["b"]}
        new_creation = new_rows[names["b"]]["configuration"].get("creationDate")
        summary["containers"]["recreated_b_creation_date"] = new_creation
        check("container_b.recreated_new_instance",
              new_creation != creation[names["b"]],
              f"old={creation[names['b']]} new={new_creation}")
        report = run_driver("recreated-b")
        check("ui.recreated.refused",
              "同名目标已被重建" in report.get("error", "") and
              "未请求打开终端" in report.get("error", ""), report.get("error"))
        check("ui.recreated.zero_terminal", report.get("terminalWindows") == 0)
        check("terminal.zero_after_recreated", terminal_windows() == 0)
        check("app.after_refusals.alive", app_process.poll() is None)

        # 8. Runtime-unavailable model at CLI level (Docker daemon is down on
        # this host); must be a structured refusal, never launch_requested.
        cli = fixture_app / "Contents/Helpers/agent2ssh"
        cli_result = subprocess.run(
            [str(cli), "containers", "open", "--platform", "docker", "--context", "local",
             "--target-id", "docker_exec:local:a2s-f43-nonexistent", "--container-id",
             "a2s-f43-nonexistent", "--exec-binary", "/usr/local/bin/docker",
             "--exec-arg=exec", "--exec-arg=-it", "--exec-arg=a2s-f43-nonexistent",
             "--exec-arg=/bin/sh", "--json"],
            env=env, capture_output=True, text=True, timeout=60)
        (evidence / "cli-docker-unavailable.json").write_text(
            cli_result.stdout + ("\nSTDERR:\n" + cli_result.stderr if cli_result.stderr else ""))
        cli_payload = json.loads(cli_result.stdout)
        check("cli.runtime_or_target_refusal",
              cli_payload.get("protocol") == 1 and cli_payload.get("ok") is False and
              cli_payload.get("code") in ("runtime_unavailable", "target_missing",
                                          "target_not_running", "target_changed") and
              cli_result.returncode == 1,
              cli_payload)

        summary["ok"] = True
        print("PASS f43-container-terminal-fixture complete", flush=True)
        return 0
    except Exception as error:  # noqa: BLE001
        summary["ok"] = False
        summary["error"] = str(error)
        print(f"FAIL {error}", file=sys.stderr, flush=True)
        return 1
    finally:
        # Copy logs before removing the scratch root.
        if root and root.exists():
            for log_name in ("app.log", "daemon.log"):
                source = root / log_name
                if source.exists():
                    try:
                        shutil.copy2(source, evidence / ("f43-" + log_name))
                    except Exception:
                        pass
        if app_process is not None and app_process.poll() is None:
            app_process.terminate()
            try:
                app_process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                app_process.kill()
        if terminal_owned:
            try:
                if terminal_windows() > 0:
                    subprocess.run(["swift", str(HERE / "f43-container-terminal-ui.swift"),
                                    "terminal-close"], capture_output=True, timeout=45)
            except Exception:
                pass
            try:
                count = subprocess.run(
                    ["osascript", "-e",
                     'tell application "System Events" to if exists process "Terminal" '
                     'then return count of windows of process "Terminal" else return 0'],
                    capture_output=True, text=True).stdout.strip()
                if count == "0":
                    subprocess.run(["osascript", "-e", 'tell application "Terminal" to quit'],
                                   capture_output=True, timeout=15)
            except Exception:
                pass
        for name in created_containers:
            try:
                subprocess.run([CONTAINER, "rm", "-f", name], capture_output=True, timeout=60)
            except Exception:
                pass
        if daemon is not None and daemon.poll() is None:
            daemon.terminate()
            try:
                daemon.wait(timeout=8)
            except subprocess.TimeoutExpired:
                daemon.kill()
        if created_containers:
            try:
                after_ids = {row.get("id") for row in container_list_all()}
                summary["final_containers"] = sorted(str(item) for item in after_ids)
                summary["containers_clean"] = \
                    sorted(str(item) for item in after_ids) == sorted(summary.get("baseline_containers", []))
            except Exception as error:
                summary["containers_clean_error"] = str(error)
        if root and root.exists():
            shutil.rmtree(root, ignore_errors=True)
        lock.release()
        summary["finished"] = datetime.datetime.now().isoformat()
        try:
            (evidence / "f43-summary.json").write_text(json.dumps(summary, indent=2, ensure_ascii=False))
        except Exception:
            pass


if __name__ == "__main__":
    sys.exit(main())
