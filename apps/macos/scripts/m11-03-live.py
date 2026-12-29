#!/usr/bin/env python3
"""Exercise local native upgrade on disposable apps, profiles and loopback listeners."""

import argparse
from contextlib import contextmanager, redirect_stdout, suppress
from http.server import BaseHTTPRequestHandler, HTTPServer
import importlib.util
import io
import json
import os
from pathlib import Path
import plistlib
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from unittest.mock import patch


TOOL = Path(__file__).with_name("native-local-upgrade.py").resolve()
RELEASE_VERIFY = TOOL.with_name("m14-06-verify.py")
SPEC = importlib.util.spec_from_file_location("native_upgrade", TOOL)
UPGRADE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(UPGRADE)
TOKEN = "m11-03-synthetic-token"


def fixture_server(fd, profile):
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            payload = json.loads((profile / "fixture-responses.json").read_text())
            if self.path != "/health" and self.headers.get("Authorization") != f"Bearer {TOKEN}":
                self.send_error(401)
            elif self.path not in payload:
                self.send_error(404)
            else:
                data = json.dumps(payload[self.path]).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

        def log_message(self, format, *args):
            pass

    with HTTPServer(("127.0.0.1", 0), Handler, bind_and_activate=False) as server:
        server.socket.close()
        server.socket = socket.socket(fileno=fd)
        server.serve_forever()


def available_listener():
    listener = socket.socket()
    listener.bind(("127.0.0.1", 0))
    return listener


def wait_for(predicate):
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.1)
    raise AssertionError("fixture did not become ready")


@contextmanager
def fixture_process(command, env, **kwargs):
    with tempfile.TemporaryFile() as log:
        process = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=log, stderr=log, env=env, **kwargs)
        try:
            yield process
        except BaseException:
            log.seek(0)
            print(log.read().decode(errors="replace"), file=sys.stderr)
            raise
        finally:
            if process.poll() is None:
                process.terminate()  # fixture child created above, with isolated HOME/profile
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=5)
            process.stdin.close()


def invoke(action, common, candidate_args, env, *, reason=None):
    args = [action, *common]
    if action in ("preflight", "backup", "swap"):
        args.extend(candidate_args)
    return invoke_report(TOOL, args, env, reason=reason)


def invoke_report(tool, args, env, *, reason=None):
    completed = subprocess.run([sys.executable, "-B", tool, *args], env=env,
                               capture_output=True, text=True, timeout=120)
    assert not completed.stderr, completed.stderr
    assert TOKEN not in completed.stdout, "token disclosed in report"
    report = json.loads(completed.stdout)
    assert completed.returncode == (1 if reason else 0), report
    assert report["ok"] == (reason is None), report
    if reason:
        assert any(reason in issue for issue in report["blockers"]), report
    return report


def fixture_interpreter():
    framework_executable = Path(sys.base_prefix) / "Resources/Python.app/Contents/MacOS/Python"
    return framework_executable if framework_executable.is_file() else Path(sys.executable).resolve()


def verify_gui_guard(root, installed, common, candidate_args, env):
    fixture_app = root / "RunningMainExecutable.app"
    UPGRADE.copy_tree(installed, fixture_app)
    executable = fixture_app / UPGRADE.EXECUTABLE
    executable.unlink()
    shutil.copy2(fixture_interpreter(), executable)
    fixture_args = ["--installed", str(fixture_app), *common[2:]]
    mapping = UPGRADE.bundle(fixture_app)
    # Hold the bundle's main executable inode with Python without starting an AppKit GUI.
    with fixture_process([executable, "-I", "-B", "-c", "import time; time.sleep(60)"], env) as process:
        wait_for(lambda: any(row["pid"] == process.pid
                             for row in UPGRADE.matching_processes(fixture_app, [mapping])))
        reason = f"Agent2SSHNative PID {process.pid} still maps the installed bundle"
        invoke("preflight", fixture_args, candidate_args, env, reason=reason)
        invoke("backup", fixture_args, candidate_args, env, reason=reason)
        assert process.poll() is None
    print("PASS running main executable blocks preflight and backup without a quit or signal", flush=True)


def verify_activity(root, installed, common, candidate_args, profile, env):
    fixture_app = root / "Activity.app"
    UPGRADE.copy_tree(installed, fixture_app)
    fixture_binary = fixture_app / UPGRADE.DAEMON
    fixture_binary.unlink()
    shutil.copy2(fixture_interpreter(), fixture_binary)
    fixture_args = list(common)
    fixture_args[fixture_args.index("--installed") + 1] = str(fixture_app)
    pid_file, token_file = profile / "daemon.pid", profile / "daemon.token"
    response_file = profile / "fixture-responses.json"
    with available_listener() as listener:
        listener.listen()
        port = listener.getsockname()[1]
        fixture_args[fixture_args.index("--daemon-addr") + 1] = f"127.0.0.1:{port}"
        process_args = [fixture_binary, "-B", __file__, "--fixture-server", str(listener.fileno()), profile]
        with fixture_process(process_args, env, pass_fds=(listener.fileno(),)) as process:
            listener.close()
            pid_file.write_text(str(process.pid))
            token_file.write_text(TOKEN)
            active = {"/health": {"ok": True, "pid": process.pid, "config_dir": str(profile), "version": "0.6.0"},
                      "/sessions": [{"id": "pty"}], "/resident-sessions": [{"dead": True}, {"dead": False}],
                      "/connections": [{"connected": False, "auto_reuse": {"state": "active"}},
                                       {"connected": False, "auto_reuse": {"state": "idle"}}],
                      "/tasks": {"tasks": [{"finished": True}, {"finished": False}]},
                      "/approvals": [{"status": "pending"}, {"status": "timed_out"}],
                      "/transfers": {"transfers": [{"status": "running"}, {"status": "paused"}]},
                      "/forwards": [{"id": "forward"}], "/playbooks/runs": {"runs": [{"finished": False}]}}
            response_file.write_text(json.dumps(active))
            endpoint = ("127.0.0.1", port)

            def ready():
                try:
                    return UPGRADE.http_get(endpoint, "/health")["pid"] == process.pid
                except UPGRADE.Refused:
                    return False
            wait_for(ready)
            assert process.poll() is None
            report = invoke("preflight", fixture_args, candidate_args, env, reason="legacy daemon identity is unverified")
            assert report["daemon"]["recorded_pid"] == process.pid and report["daemon"]["process"]["started_at"]
            assert report["daemon"]["state"] == "unverified", report
            counts = report["daemon"]["activity"]
            assert len(counts) == 8 and all(count == 1 for count in counts.values()), report
            for name in counts:
                assert f"active {name}: 1" in report["blockers"], report
            invoke("backup", fixture_args, candidate_args, env, reason="active pty_sessions")
            assert not Path(common[common.index("--backup-dir") + 1]).exists()

            active["/health"]["config_dir"] = str(root / "other-profile")
            response_file.write_text(json.dumps(active))
            report = invoke("preflight", fixture_args, candidate_args, env, reason="PID or config_dir differs")
            assert not report["daemon"]["activity"], report
            active["/health"].update(config_dir=str(profile), instance_id="m11-03-modern-instance")
            active["/tasks"] = {"wrong-schema": []}
            active["/forwards/stats"] = [{"state": "stopping_error"}, {"state": "error"}]
            response_file.write_text(json.dumps(active))
            report = invoke("preflight", fixture_args, candidate_args, env, reason="unknown ssh_tasks")
            assert report["daemon"]["state"] == "matched", report
            assert report["daemon"]["activity"]["forwards"] == 1, report
            assert report["daemon"]["activity"]["ssh_tasks"] is None, report

            active["/health"]["capabilities"] = ["sessions.usage"]
            active["/sessions/usage"] = {"sessions": [
                {"id": "pty", "kind": "agent"},
                {"id": "local", "kind": "terminal", "pending": True},
                {"id": "ssh", "kind": "terminal"},
                {"id": "file", "kind": "agent", "source": "native-file-browser"},
            ]}
            response_file.write_text(json.dumps(active))
            report = invoke("preflight", fixture_args, candidate_args, env, reason="active pty_sessions: 3")
            assert report["daemon"]["activity"]["ssh_connections"] == 2, report
            active["/sessions/usage"] = {"sessions": [{}]}
            response_file.write_text(json.dumps(active))
            invoke("preflight", fixture_args, candidate_args, env, reason="unknown pty_sessions")
            print("PASS terminal and file WebSockets counted without duplicating agent sessions", flush=True)

            pid_file.unlink()
            invoke("preflight", fixture_args, candidate_args, env, reason="occupied without a matching profile PID")
    response_file.unlink()
    token_file.unlink()
    print("PASS legacy PID, process and activity evidence; live, missing PID, config and malformed activity refusal", flush=True)


def verify_transactions(root, installed, common, candidate_args, snapshot, profile, env, release_args):
    def verify_release(*, expected="candidate", state="offline", reason=None, extra=()):
        return invoke_report(RELEASE_VERIFY, [*common, *release_args, "--expected", expected,
                                             "--daemon-state", state, *extra], env, reason=reason)

    marker = profile / "test-config.json"
    marker.write_text('{"fixture":"original"}\n')
    (profile / "linked-marker").symlink_to(marker.name)
    current = UPGRADE.bundle(installed)
    candidate = UPGRADE.bundle(Path(candidate_args[1]))
    result = invoke("preflight", common, candidate_args, env)
    assert result["daemon"]["state"] == "offline"
    invoke("preflight", common, [*candidate_args[:-1], "999"], env, reason="candidate version/build")
    invoke("backup", common, candidate_args, env)
    assert snapshot.stat().st_mode & 0o777 == 0o700
    assert (snapshot / UPGRADE.RECEIPT).stat().st_mode & 0o777 == 0o600
    saved_profile = snapshot / UPGRADE.SNAPSHOT_CONFIG
    assert (saved_profile / marker.name).read_bytes() == marker.read_bytes()
    assert (saved_profile / "linked-marker").is_symlink()
    assert UPGRADE.bundle(snapshot / UPGRADE.SNAPSHOT_APP)["sha256"] == current["sha256"]
    invoke("backup", common, candidate_args, env, reason="already exists")
    original = marker.read_bytes()
    marker.write_text('{"fixture":"changed after backup"}\n')
    invoke("swap", common, candidate_args, env, reason="profile or its backup changed")
    assert UPGRADE.bundle(installed)["sha256"] == current["sha256"]
    marker.write_bytes(original)
    print("PASS private app/profile backup, version and snapshot conflict refusal", flush=True)

    matched = False
    inspect = UPGRADE.bundle
    def fail_after_exchange(path, **kwargs):
        nonlocal matched
        value = inspect(path, **kwargs)
        if path == installed and value["sha256"] == candidate["sha256"] and not matched:
            matched = True
            raise UPGRADE.Refused("injected post-exchange helper verification failure")
        return value

    output = io.StringIO()
    with patch.object(UPGRADE, "bundle", fail_after_exchange), redirect_stdout(output):
        code = UPGRADE.main(["swap", *common, *candidate_args])
    failed = json.loads(output.getvalue())
    assert code == 1 and matched and failed["auto_rollback"] is True, failed
    assert original == marker.read_bytes()
    assert UPGRADE.bundle(installed)["executables"] == current["executables"]
    assert not list(installed.parent.glob(".agent2ssh-local-upgrade-*"))
    print("PASS real atomic exchange reverted after injected post-exchange verification failure", flush=True)

    mcp = installed / "Contents/Helpers/agent2ssh-mcp"
    old_inode = mcp.stat().st_ino
    connector_profile = root / "ConnectorProfile"
    connector_profile.mkdir(mode=0o700)
    source, binding_key = "m11-fixture", "m11-fixture-binding"
    (connector_profile / "mcp_bindings.json").write_text(json.dumps({"keys": {source: binding_key}}))
    connector_env = env | {"AGENT2SSH_CONFIG_DIR": str(connector_profile), "AGENT2SSH_SOURCE": source,
                           "AGENT2SSH_BINDING_KEY": binding_key}
    with fixture_process([mcp], connector_env) as client:
        wait_for(lambda: any(row["pid"] == client.pid and row["inode"] == old_inode
                             for row in UPGRADE.matching_processes(installed, [current])))
        invoke("swap", common, candidate_args, env)
        result = invoke("verify", common, candidate_args, env)
        assert result["installed_revision"] == "candidate", result
        assert result["installed_app"]["executables"]["Contents/Helpers/agent2ssh-mcp"]["inode"] != old_inode
        old_processes = [row for row in result["daemon"]["mapped_processes"] if row["pid"] == client.pid]
        assert old_processes and not old_processes[0]["matches_installed"], result
        assert any("still maps" in warning for warning in result["warnings"]), result
        if release_args:
            release = verify_release()
            assert release["installed_source_verified"] and release["backup"]["previous_app_sha256"] == current["sha256"]
            assert release["daemon"]["mapped_processes"] == result["daemon"]["mapped_processes"], release
            verify_release(extra=("--require-gui",), reason="expected one GUI process")
            verify_release(state="matched", reason="daemon state is offline")
        assert client.poll() is None
    assert UPGRADE.bundle(installed)["sha256"] == candidate["sha256"]
    print("PASS candidate swap and old MCP inode detected without stopping the fixture client", flush=True)

    if release_args:
        previous_app = snapshot / UPGRADE.SNAPSHOT_APP / "Contents/Resources"
        unexpected = previous_app / "m14-06-unexpected"
        unexpected.write_text("candidate data outside the recorded snapshot\n")
        verify_release(reason="previous app backup differs")
        unexpected.unlink()
        (saved_profile / marker.name).write_text("damaged snapshot\n")
        verify_release(reason="profile backup differs")
        (saved_profile / marker.name).write_bytes(original)
        verify_release(extra=("--source-revision", "0" * 40), reason="package build-info differs")
        wrong_manifest = root / "wrong-build-info.json"
        manifest = json.loads(Path(release_args[1]).read_bytes())
        manifest["binary_sha256"][UPGRADE.DAEMON] = "0" * 64
        wrong_manifest.write_text(json.dumps(manifest))
        verify_release(extra=("--build-info", str(wrong_manifest)), reason="package build-info differs")
        print("PASS package source, all executable hashes and both actual backup copies checked", flush=True)

    endpoint = UPGRADE.address(env["AGENT2SSH_DAEMON_ADDR"])
    with fixture_process([installed / UPGRADE.DAEMON], env) as daemon:
        def healthy():
            with suppress(UPGRADE.Refused):
                return UPGRADE.http_get(endpoint, "/health")["pid"] == daemon.pid
            return False

        wait_for(healthy)
        result = invoke("verify", common, candidate_args, env)
        assert result["daemon"]["state"] == "matched" and result["daemon"]["recorded_pid"] == daemon.pid, result
        assert len(result["daemon"]["activity"]) == 8 and not any(result["daemon"]["activity"].values()), result
        if release_args:
            release = verify_release(state="matched")
            assert release["daemon"]["health"]["pid"] == daemon.pid and not release["daemon"]["activity_errors"]
        invoke("rollback", common, candidate_args, env, reason="still maps the installed bundle")
    print("PASS actual staged daemon PID, port, profile and current activity API; running daemon prevents rollback", flush=True)

    marker.write_text('{"fixture":"updated after installation"}\n')
    before = marker.read_bytes()
    result = invoke("rollback", common, candidate_args, env)
    assert result["installed_revision"] == "previous", result
    assert marker.read_bytes() == before and (saved_profile / marker.name).read_bytes() == original
    invoke("rollback", common, candidate_args, env)
    assert invoke("verify", common, candidate_args, env)["installed_revision"] == "previous"
    if release_args:
        verify_release(expected="previous")
        verify_release(reason="installed revision is previous, expected candidate")
    assert UPGRADE.bundle(installed)["sha256"] == current["sha256"]
    print("PASS explicit rollback restores old app and keeps both current profile and its private snapshot", flush=True)


def main():
    if sys.argv[1:2] == ["--fixture-server"]:
        fixture_server(int(sys.argv[2]), Path(sys.argv[3]))
        return
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--baseline", type=Path, help="compare against a previously built native package")
    parser.add_argument("--preserve-baseline", action="store_true", help="exercise rollback to the exact signed baseline")
    parser.add_argument("--build-info", type=Path, help="also exercise M14 acceptance with package-local.py build-info.json")
    parser.add_argument("--source-revision", help="the accepted Git revision, required with --build-info")
    args = parser.parse_args()
    if not __debug__ or sys.platform != "darwin":
        parser.error("requires macOS and enabled assertions")
    if bool(args.build_info) != bool(args.source_revision):
        parser.error("--build-info and --source-revision must be supplied together")
    if args.preserve_baseline and not args.baseline:
        parser.error("--preserve-baseline requires an explicit --baseline")
    release_args = (["--build-info", str(args.build_info.resolve(strict=True)), "--source-revision", args.source_revision]
                    if args.build_info else [])
    candidate = args.app.resolve(strict=True)
    baseline = (args.baseline or args.app).resolve(strict=True)
    with (candidate / "Contents/Info.plist").open("rb") as handle:
        info = plistlib.load(handle)
    with tempfile.TemporaryDirectory(prefix="m11-03-") as folder:
        root = Path(folder).resolve()
        apps, home, profile, backups = (root / name for name in ("Apps", "Home", "Profile", "Backups"))
        for item in apps, home, profile, backups:
            item.mkdir(mode=0o700)
        installed = apps / "Agent2SSH Native.app"
        UPGRADE.copy_tree(baseline, installed)
        if not args.preserve_baseline:
            (installed / UPGRADE.INSTALLER).unlink(missing_ok=True)
            installed_info = installed / "Contents/Info.plist"
            installed_metadata = plistlib.loads(installed_info.read_bytes())
            installed_metadata.pop("NativeUpdateChannel", None)
            installed_info.write_bytes(plistlib.dumps(installed_metadata))
        snapshot = backups / "snapshot"
        with available_listener() as available:
            address = f"127.0.0.1:{available.getsockname()[1]}"
        candidate_args = ["--app", str(candidate), "--version", info["CFBundleShortVersionString"],
                          "--build", str(info["CFBundleVersion"])]
        common = ["--installed", str(installed), "--config-dir", str(profile), "--backup-dir", str(snapshot),
                  "--daemon-addr", address]
        env = {key: value for key, value in os.environ.items() if not key.startswith("AGENT2SSH_")}
        env.update(HOME=str(home), AGENT2SSH_CONFIG_DIR=str(profile), AGENT2SSH_DAEMON_ADDR=address,
                   AGENT2SSH_QUIET="1")
        verify_gui_guard(root, installed, common, candidate_args, env)
        verify_activity(root, installed, common, candidate_args, profile, env)
        verify_transactions(root, installed, common, candidate_args, snapshot, profile, env, release_args)
        if args.preserve_baseline:
            assert UPGRADE.tree_digest(installed)["sha256"] == UPGRADE.tree_digest(baseline)["sha256"]
            UPGRADE.command("/usr/bin/codesign", "--verify", "--deep", "--strict", installed)
            print("PASS rollback exactly restored the signed baseline package", flush=True)


if __name__ == "__main__":
    main()
