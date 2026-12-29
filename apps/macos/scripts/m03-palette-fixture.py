#!/usr/bin/env python3
"""M03 real daemon / real window palette fixture.

--live runs the Swift catalog suite against the isolated daemon (with a
transparent TCP relay counting every HTTP method/path and zero write requests).
--ui additionally drives the packaged native app via macOS Accessibility; it
requires the shared ui.lock and refuses to run while the screen is locked.
--binary-files runs the native Base64 workflow on fixture-only SSH files.
"""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import threading
import time

HERE = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("execution_fixture", HERE / "execution-fixture.py")
ef = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(ef)

PROJECT = HERE.parent.parent.parent
DEFAULT_LOCK_ROOT = Path("/Users/yuqu/Vbercodeing/agent2ssh-mac78-handoff")
DEFAULT_APP = PROJECT / "apps/macos/.build/Agent2SSH Native.app"

TOOLS = [
    "ssh_task_start", "ssh_task_start_multi", "ssh_task_poll", "ssh_task_status",
    "ssh_task_stop", "ssh_task_list", "ssh_task_result",
    "ssh_sftp_read", "ssh_sftp_write", "ssh_sftp_file", "ssh_sftp_chmod", "ssh_sftp_batch", "ssh_transfer",
    "ssh_forward_control", "ssh_session_usage", "ssh_snippet_run",
    "ssh_playbook_save", "ssh_playbook_delete", "ssh_playbook_status", "ssh_load_tools",
    "containers_start_service", "ssh_daemons_view",
]


class CountingRelay(threading.Thread):
    """Transparent TCP relay that logs HTTP request lines without buffering SSE."""
    def __init__(self, target_host, target_port, *, drop_binary_reply=False, drop_batch_reply=False):
        super().__init__(daemon=True)
        self.sock = socket.socket()
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(32)
        self.port = self.sock.getsockname()[1]
        self.target = (target_host, target_port)
        self.stop = False
        self.requests = []
        self.lock = threading.Lock()
        self.drop_binary_reply = drop_binary_reply
        self.dropped_binary_replies = 0
        self.drop_batch_reply = drop_batch_reply
        self.dropped_batch_replies = 0

    def run(self):
        while not self.stop:
            try:
                client, _ = self.sock.accept()
            except OSError:
                return
            threading.Thread(target=self.serve, args=(client,), daemon=True).start()

    def serve(self, client):
        try:
            server = socket.create_connection(self.target, timeout=5)
        except OSError:
            client.close()
            return

        drop_reply = threading.Event()

        def client_to_server():
            buf = b""
            upgraded = False
            try:
                while True:
                    chunk = client.recv(65536)
                    if not chunk:
                        break
                    if not upgraded:
                        buf += chunk
                    while not upgraded and b"\r\n\r\n" in buf:
                        header, body = buf.split(b"\r\n\r\n", 1)
                        lines = header.decode("latin1").split("\r\n")
                        fields = {k.lower(): v.strip() for line in lines[1:]
                                  for k, sep, v in [line.partition(":")] if sep}
                        length = int(fields.get("content-length", "0"))
                        if len(body) < length:
                            break
                        method, path, _ = lines[0].split(" ", 2)
                        row = {"method": method, "path": path, "ts": time.time()}
                        # This read-only listing uses POST on a PTY-bound route.
                        # Classify only decoded list operations as reads.
                        if method == "POST" and path.startswith("/sftp/terminal/"):
                            try:
                                if json.loads(body[:length]).get("operation") == "list":
                                    row["listing"] = True
                            except (ValueError, AttributeError):
                                pass
                        with self.lock:
                            self.requests.append(row)
                            if (self.drop_binary_reply and self.dropped_binary_replies == 0
                                    and method == "POST" and path == "/sftp/write"
                                    and json.loads(body[:length])["path"].endswith("/lost-reply.bin")):
                                self.dropped_binary_replies += 1
                                drop_reply.set()
                            if (self.drop_batch_reply and self.dropped_batch_replies == 0
                                    and method == "POST" and path == "/sftp/batch"):
                                self.dropped_batch_replies += 1
                                drop_reply.set()
                        upgraded = "upgrade" in fields
                        buf = body[length:] if not upgraded else b""
                    server.sendall(chunk)
            except OSError:
                pass
            finally:
                try:
                    server.shutdown(socket.SHUT_WR)
                except OSError:
                    pass

        def server_to_client():
            try:
                while True:
                    chunk = server.recv(65536)
                    if not chunk:
                        break
                    if drop_reply.is_set():
                        # Wait for the real server response before hiding it.
                        break
                    client.sendall(chunk)
            except OSError:
                pass
            finally:
                try:
                    client.shutdown(socket.SHUT_WR)
                except OSError:
                    pass

        t1 = threading.Thread(target=client_to_server, daemon=True)
        t2 = threading.Thread(target=server_to_client, daemon=True)
        t1.start()
        t2.start()
        t1.join()
        t2.join()
        client.close()
        server.close()


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def state_snapshot(fx):
    snapshot = {}
    for path, key in [("/tasks", "tasks"), ("/transfers", "transfers"), ("/audit", "audit"),
                      ("/hosts", "hosts"), ("/forwards", "forwards"), ("/playbooks", "playbooks"),
                      ("/sessions", "sessions"), ("/snippets", "snippets")]:
        status, payload = ef.request(fx, "GET", path)
        if 200 <= status < 300:
            snapshot[key] = len(payload.get(key, [])) if isinstance(payload, dict) else len(payload)
        else:
            snapshot[key] = f"HTTP {status}"
    status, metrics = ef.request(fx, "GET", "/metrics")
    if 200 <= status < 300:
        snapshot["exec_total"] = metrics.get("exec_total")
        snapshot["requests_total"] = metrics.get("requests_total")
    return snapshot


def screen_locked():
    out = subprocess.check_output(["ioreg", "-n", "Root", "-d", "1", "-a"],
                                  text=True, stderr=subprocess.DEVNULL)
    return "<key>IOConsoleLocked</key>\n\t<true/>" in out or \
        "<key>CGSSessionScreenIsLocked</key>\n\t\t\t<true/>" in out


def acquire_lock(lock, wait_seconds=0.0):
    deadline = time.time() + wait_seconds
    while True:
        try:
            lock.mkdir()
        except FileExistsError:
            if time.time() >= deadline:
                return False
            time.sleep(2.0)
            continue
        (lock / "owner.json").write_text(json.dumps({
            "role": "M03", "pid": os.getpid(), "at": time.strftime("%Y-%m-%dT%H:%M:%S%z")
        }, indent=2))
        return True


def release_lock(lock):
    if not lock.exists():
        return False
    try:
        owner = json.loads((lock / "owner.json").read_text())
        if owner.get("pid") != os.getpid():
            return False
    except (OSError, ValueError):
        return False
    (lock / "owner.json").unlink(missing_ok=True)
    lock.rmdir()
    return True


def request_delta(relay, before_count, before_state, after_state):
    new_requests = list(relay.requests)[before_count:]
    writes = [r for r in new_requests if r["method"] in ("POST", "PUT", "DELETE", "PATCH") and not r.get("listing")]
    executions = [r for r in new_requests if r["method"] == "POST" and
                  any(part in r["path"] for part in ("/exec", "/tasks", "/transfers", "/sftp/batch"))]
    core_before = {k: v for k, v in before_state.items() if k != "requests_total"}
    core_after = {k: v for k, v in after_state.items() if k != "requests_total"}
    return new_requests, writes, executions, core_before == core_after


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", default=str(DEFAULT_APP))
    parser.add_argument("--evidence", required=True)
    parser.add_argument("--live", action="store_true", help="run real-daemon Swift catalog suite")
    parser.add_argument("--ui", action="store_true", help="drive the real window (requires ui.lock)")
    parser.add_argument("--binary-files", action="store_true", help="run the Base64 workflow against isolated SSH")
    parser.add_argument("--lock-root", type=Path, default=DEFAULT_LOCK_ROOT,
                        help="Directory containing the shared ui.lock")
    parser.add_argument("--wait-lock", type=float, default=0.0,
                        help="Queue for the shared ui.lock directory up to N seconds")
    args = parser.parse_args()
    app = Path(args.app).resolve()
    evidence = Path(args.evidence).resolve()
    if not app.exists():
        sys.exit(f"App not found: {app}")
    evidence.mkdir(parents=True, exist_ok=True)
    if args.ui:
        lock = args.lock_root.resolve() / "ui.lock"
        lock.parent.mkdir(parents=True, exist_ok=True)
        locked = screen_locked()
        (evidence / "ui-blocked.json").write_text(json.dumps({
            "screen_locked": locked,
            "reason": "macOS lock screen prevents foreground activation and AX window tree"
        }, indent=2))
        if locked:
            print("UI BLOCKED: macOS screen is locked; real foreground interaction skipped", flush=True)
            if not args.live and not args.binary_files:
                return
        elif not acquire_lock(lock, args.wait_lock):
            sys.exit(f"UI lock busy: {lock} (M03 will not contend for foreground focus)")
        try:
            run_fixture(app, evidence, live=args.live, ui=not locked, binary_files=args.binary_files)
        finally:
            release_lock(lock)
    else:
        run_fixture(app, evidence, live=args.live, ui=False, binary_files=args.binary_files)


def run_fixture(app, evidence, live, ui, binary_files=False):
    with ef.Fixture(app, evidence=evidence / "fixture", sftp=ui or binary_files) as fx:
        status, health = ef.request(fx, "GET", "/health")
        assert status == 200, (status, health)
        assert Path(health["config_dir"]).resolve() == fx.profile.resolve(), health
        assert int((fx.profile / "daemon.pid").read_text().strip()) == int(health["pid"]), health
        daemon_exe = subprocess.check_output(["ps", "-p", str(health["pid"]), "-o", "comm="], text=True).strip()
        assert daemon_exe.endswith("agent2ssh-daemon"), daemon_exe
        assert int(health["pid"]) != 79970, "Must not touch the daily daemon"

        relay = CountingRelay("127.0.0.1", int(fx.addr.split(":")[1]), drop_binary_reply=binary_files)
        relay.start()
        hashes = {"app_binary": sha256(app / "Contents/MacOS/Agent2SSHNative"),
                  "cli": sha256(app / "Contents/Helpers/agent2ssh"),
                  "daemon": sha256(app / "Contents/Helpers/agent2ssh-daemon"),
                  "mcp": sha256(app / "Contents/Helpers/agent2ssh-mcp")}
        health_info = {"pid": health["pid"], "config_dir": health["config_dir"],
                       "executable": daemon_exe, "version": health.get("version")}
        summary = {"app": str(app), "health": health_info, "addr": fx.addr,
                   "relay_port": relay.port, "hashes": hashes, "ui": ui}
        try:
            if live:
                manifest_path = evidence / "m03-manifest.json"
                manifest_path.write_text(json.dumps({
                    "addr": f"127.0.0.1:{relay.port}",
                    "config_dir": str(fx.profile),
                    "cli": str(app / "Contents/Helpers/agent2ssh"),
                    "relay_port": relay.port
                }, indent=2))
                before_state = state_snapshot(fx)
                before_count = len(relay.requests)
                env = dict(fx.env)
                env["AGENT2SSH_M03_MANIFEST"] = str(manifest_path)
                env["AGENT2SSH_DAEMON_ADDR"] = f"127.0.0.1:{relay.port}"
                cmd = ["swift", "test", "--package-path", str(PROJECT / "apps/macos"),
                       "--disable-automatic-resolution", "--jobs", "3", "--filter", "M03PaletteCatalogLiveTests"]
                process = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=240)
                (evidence / "swift-live.log").write_text(process.stdout + process.stderr)
                after_state = state_snapshot(fx)
                new_requests, writes, executions, equal = request_delta(
                    relay, before_count, before_state, after_state)
                summary["live"] = {
                    "exit": process.returncode,
                    "requests": len(new_requests),
                    "write_requests": writes,
                    "execution_requests": executions,
                    "state_equal": equal,
                    "state_before": before_state,
                    "state_after": after_state
                }
                print("LIVE exit:", process.returncode, "requests:", len(new_requests),
                      "writes:", len(writes), "executions:", len(executions),
                      "state_equal:", equal, flush=True)
                if process.returncode != 0:
                    sys.exit(process.returncode)
                assert not writes and not executions and equal

            if binary_files:
                before_count = len(relay.requests)
                env = dict(fx.env, AGENT2SSH_M506_BINARY_ROOT=str(fx.root),
                           AGENT2SSH_DAEMON_ADDR=f"127.0.0.1:{relay.port}")
                cmd = ["swift", "test", "--package-path", str(PROJECT / "apps/macos"),
                       "--disable-automatic-resolution", "--jobs", "3", "--filter", "M506BinaryFileLiveTests"]
                process = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=240)
                (evidence / "swift-binary-files.log").write_text(process.stdout + process.stderr)
                writes = [row for row in list(relay.requests)[before_count:]
                          if row["method"] == "POST" and row["path"] == "/sftp/write"]
                summary["binary_files"] = {"exit": process.returncode, "write_requests": len(writes),
                                           "dropped_replies": relay.dropped_binary_replies}
                print("BINARY FILES exit:", process.returncode, "writes:", len(writes), flush=True)
                if process.returncode != 0:
                    sys.exit(process.returncode)
                assert len(writes) == 7 and relay.dropped_binary_replies == 1, writes

            if ui:
                fixture_app = fx.root / "M03 Fixture.app"
                shutil.copytree(app, fixture_app, symlinks=True)
                subprocess.run(["/usr/libexec/PlistBuddy", "-c",
                                "Set :CFBundleIdentifier org.agent2ssh.native-m03-fixture",
                                fixture_app / "Contents/Info.plist"], check=True)
                subprocess.run(["codesign", "--force", "--sign", "-", fixture_app],
                               check=True, stdout=subprocess.DEVNULL)
                app_env = dict(fx.env)
                app_env["AGENT2SSH_DAEMON_ADDR"] = f"127.0.0.1:{relay.port}"
                tools_json = evidence / "tools.json"
                tools_json.write_text(json.dumps(TOOLS))
                before_state = state_snapshot(fx)
                before_count = len(relay.requests)
                process = subprocess.Popen(
                    [str(fixture_app / "Contents/MacOS/Agent2SSHNative"),
                     "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"],
                    env=app_env, stdout=(evidence / "app.out.log").open("wb"),
                    stderr=(evidence / "app.err.log").open("wb"))
                try:
                    time.sleep(2.0)
                    driver = ["swift", str(HERE / "m03-palette-ui.swift"),
                              str(process.pid), str(evidence), str(tools_json)]
                    print("Running:", " ".join(driver), flush=True)
                    result = subprocess.run(driver, check=False, timeout=240)
                    after_state = state_snapshot(fx)
                    new_requests, writes, executions, equal = request_delta(
                        relay, before_count, before_state, after_state)
                    status, audit = ef.request(fx, "GET", "/audit")
                    # Opening the file panel records each directory listing in
                    # audit. No other change or command is permitted here.
                    listings = sum(1 for r in new_requests if r.get("listing"))
                    actions = [a.get("action") for a in audit] if status == 200 else []
                    if (listings > 0 and before_state.get("audit") == 0
                            and actions == ["sftp_list"] * listings):
                        expected = dict(before_state, audit=listings)
                        _, _, _, equal = request_delta(relay, before_count, expected, after_state)
                    summary["ui"] = {
                        "observed_actions": actions,
                        "before": before_state, "after": after_state,
                        "listings": listings,
                        "fixture_app": str(fixture_app),
                        "driver_exit": result.returncode,
                        "requests": len(new_requests),
                        "write_requests": writes,
                        "execution_requests": executions,
                        "state_equal": equal
                    }
                    print("UI driver exit:", result.returncode, "requests:", len(new_requests),
                          "writes:", len(writes), "executions:", len(executions),
                          "state_equal:", equal, flush=True)
                    if result.returncode != 0:
                        sys.exit(result.returncode)
                    assert listings > 0 and not writes and not executions and equal
                finally:
                    process.terminate()
                    try:
                        process.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.wait()
        finally:
            (evidence / "summary.json").write_text(
                json.dumps(summary, indent=2, ensure_ascii=False))
            relay.stop = True
            relay.sock.close()


if __name__ == "__main__":
    main()
