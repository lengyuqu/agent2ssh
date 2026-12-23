#!/usr/bin/env python3
"""Exercise the actual Swift client against a disposable OpenSSH and daemon."""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
import socket
import threading
import select
import shutil
from urllib.request import Request, urlopen

PROJECT = Path(__file__).resolve().parents[1]


def load_fixture(name):
    spec = importlib.util.spec_from_file_location(name, PROJECT / "scripts" / (name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def mcp_task(app, env):
    # Bind the disposable MCP process to this fixture profile only.
    source = "shared-fixture-agent"
    key = "shared-fixture-binding-key"
    profile = Path(env["AGENT2SSH_CONFIG_DIR"])
    (profile / "mcp_bindings.json").write_text(json.dumps({"keys": {source: key}}))
    process = subprocess.Popen([app / "Contents/Helpers/agent2ssh-mcp"],
        env=env | {"AGENT2SSH_SOURCE": source, "AGENT2SSH_BINDING_KEY": key},
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    try:
        command = "printf A2S_SHARED_MCP_OK"
        request = {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                   "params": {"name": "ssh_task_start", "arguments": {"host": "poc", "command": command}}}
        process.stdin.write(json.dumps(request) + "\n")
        process.stdin.flush()
        if not select.select([process.stdout], [], [], 15)[0]:
            raise RuntimeError("MCP task start timed out")
        response = json.loads(process.stdout.readline())
        assert "error" not in response and not response["result"].get("isError"), "MCP failed to start task"
        token = (profile / "daemon.token").read_text().strip()
        query = Request(f"http://{env['AGENT2SSH_DAEMON_ADDR']}/tasks",
                        headers={"Authorization": f"Bearer {token}"})
        for _ in range(50):
            with urlopen(query, timeout=5) as reply:
                rows = json.load(reply)["tasks"]
            matches = [row for row in rows if row["command"] == command and row["source"] == source]
            if matches and matches[0]["finished"]:
                assert len(matches) == 1 and matches[0]["status"] == "succeeded"
                print("PASS packaged MCP task visible in native daemon registry", flush=True)
                return
            time.sleep(.2)
        raise RuntimeError("MCP task not visible to native client")
    finally:
        process.terminate()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()


def drive_app(app, root, env, evidence):
    fixture_app = root / "Agent2SSH Shared Fixture.app"
    shutil.copytree(app, fixture_app, symlinks=True)
    subprocess.run(["/usr/libexec/PlistBuddy", "-c", "Set :CFBundleIdentifier org.agent2ssh.native-shared-fixture",
                    fixture_app / "Contents/Info.plist"], check=True)
    subprocess.run(["codesign", "--force", "--sign", "-", fixture_app], check=True, stdout=subprocess.DEVNULL)
    process = subprocess.Popen([fixture_app / "Contents/MacOS/Agent2SSHNative",
                                "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"], env=env)
    try:
        subprocess.run(["swift", str(PROJECT / "scripts" / "shared-core-ui.swift"),
                        str(process.pid), str(evidence)], check=True, timeout=90)
        token = (Path(env["AGENT2SSH_CONFIG_DIR"]) / "daemon.token").read_text().strip()
        request = Request(f"http://{env['AGENT2SSH_DAEMON_ADDR']}/tasks",
                          headers={"Authorization": f"Bearer {token}"})
        for _ in range(30):
            with urlopen(request, timeout=5) as response:
                tasks = json.load(response)["tasks"]
            matched = [row for row in tasks if row["command"] == "printf A2S_SHARED_UI_OK"]
            if matched and matched[0]["finished"]:
                assert len(matched) == 1 and matched[0]["status"] == "succeeded", "UI task outcome"
                print("PASS actual app UI task dispatched once and succeeded", flush=True)
                break
            time.sleep(.2)
        else:
            raise RuntimeError("UI task result was unavailable")
    finally:
        process.terminate()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--evidence", type=Path, required=True)
    parser.add_argument("--ui", action="store_true", help="also drive the packaged app via macOS Accessibility")
    args = parser.parse_args()
    evidence = args.evidence.resolve()
    evidence.mkdir(parents=True, exist_ok=True)
    app = args.app.resolve()
    cli = app / "Contents/Helpers/agent2ssh"
    daemon_binary = app / "Contents/Helpers/agent2ssh-daemon"
    smoke = load_fixture("smoke")
    pm67 = load_fixture("pm06-pm07-fixture")

    with tempfile.TemporaryDirectory(prefix="a2s-sh-", dir="/private/tmp") as directory:
        root = Path(directory)
        with smoke.reserve_port() as sock_ssh, smoke.reserve_port() as sock_daemon:
            ssh_port = sock_ssh.getsockname()[1]
            address = f"127.0.0.1:{sock_daemon.getsockname()[1]}"
            profile, config = smoke.make_fixture(root, ssh_port, extended=True)
        config.write_text(config.read_text().replace("AllowTcpForwarding no", "AllowTcpForwarding yes")
                          + "Subsystem sftp /usr/libexec/sftp-server\n")
        home = root / "home"
        home.mkdir()
        bin_dir = root / "bin"
        bin_dir.mkdir()
        stub = bin_dir / "security"
        stub.write_text("#!/bin/sh\nexit 1\n")
        stub.chmod(0o700)
        class DisconnectingRelay(pm67.Relay):
            def __init__(self, target):
                super().__init__(target)
                self.active = set()
                self.lock = threading.Lock()

            def handle(self, client):
                with self.lock:
                    self.active.add(client)
                try:
                    super().handle(client)
                finally:
                    with self.lock:
                        self.active.discard(client)

            def cut(self):
                with self.lock:
                    for client in list(self.active):
                        try:
                            client.shutdown(socket.SHUT_RDWR)
                        except OSError:
                            pass

        relay = DisconnectingRelay(ssh_port).start()
        stop_watcher = threading.Event()

        def watch_disconnect():
            marker = root / "disconnect"
            while not stop_watcher.wait(.02):
                if marker.exists():
                    relay.cut()
                    marker.unlink(missing_ok=True)

        watcher = threading.Thread(target=watch_disconnect, daemon=True)
        watcher.start()
        relay.slow.set()
        hosts = json.loads((profile / "hosts.json").read_text())
        for host in hosts["hosts"]:
            host["port"] = relay.port
        (profile / "hosts.json").write_text(json.dumps(hosts))
        public = (root / "server.pub").read_text().split()[:2]
        (root / "known_hosts").write_text(f"[127.0.0.1]:{relay.port} {' '.join(public)}\n")
        with (profile / "approval_policies.toml").open("a") as policies:
            policies.write("""
[[policies]]
name = "Approve shared batch delete"
hosts = ["poc"]
command_pattern = "sftp rm *batch-approval.txt"
requires_approval = true
ttl_secs = 30
""")
        (profile / "execution_limits.toml").write_text(
            "enabled = true\ndefault_source_per_minute = 1000\ndefault_host_per_minute = 1000\n"
            "default_tag_per_minute = 1000\ndefault_source_max_sessions = 2\n"
            "default_host_max_sessions = 2\ndefault_tag_max_sessions = 2\n")
        env = {k: v for k, v in os.environ.items() if not k.startswith(("AGENT2SSH_", "SSH_"))}
        env.update(HOME=str(home), CFFIXED_USER_HOME=str(home), AGENT2SSH_AUTO_UNLOCK="0",
                   PATH=f"{bin_dir}:{env.get('PATH', os.defpath)}",
                   AGENT2SSH_CONFIG_DIR=str(profile), AGENT2SSH_DAEMON_ADDR=address,
                   AGENT2SSH_NATIVE_CLI=str(cli), AGENT2SSH_SHARED_LIVE_ROOT=str(root),
                   AGENT2SSH_SHARED_LIVE_EVIDENCE=str(evidence),
                   AGENT2SSH_SHARED_LIVE_SSH_PORT=str(ssh_port))
        sshd = daemon = None
        try:
            with (root / "sshd.log").open("w") as log:
                sshd = subprocess.Popen(["/usr/sbin/sshd", "-D", "-e", "-f", config],
                                        env=env, stdout=log, stderr=log, start_new_session=True)
            smoke.wait_sshd(sshd, ssh_port, root / "sshd.log")
            subprocess.run([cli, "known-hosts", "import", "--path", root / "known_hosts"],
                           env=env, check=True, stdout=subprocess.DEVNULL)
            with (root / "daemon.log").open("w") as log:
                daemon = subprocess.Popen([daemon_binary], env=env, stdout=log, stderr=log)
            for _ in range(120):
                if smoke.fixture_daemon(f"http://{address}", profile) == daemon.pid:
                    break
                if daemon.poll() is not None:
                    raise RuntimeError("fixture daemon exited")
                time.sleep(.1)
            else:
                raise RuntimeError("daemon not ready")
            env.update(AGENT2SSH_SHARED_LIVE_HOST_PORT=str(relay.port))
            subprocess.run(["swift", "test", "--package-path", PROJECT,
                            "--disable-automatic-resolution", "--filter", "SharedOperationsLiveTests"],
                           env=env, check=True)
            mcp_task(app, env)
            if args.ui:
                drive_app(app, root, env, evidence)
        finally:
            stop_watcher.set()
            watcher.join(timeout=2)
            if daemon:
                smoke.release(daemon)
            if sshd:
                smoke.release(sshd, group=True)
            relay.close()


if __name__ == "__main__":
    main()
