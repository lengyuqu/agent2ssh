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


def drive_app(app, root, env, evidence, file_batches=False, terminal_commands=False):
    fixture_app = root / "Agent2SSH Shared Fixture.app"
    shutil.copytree(app, fixture_app, symlinks=True)
    subprocess.run(["/usr/libexec/PlistBuddy", "-c", "Set :CFBundleIdentifier org.agent2ssh.native-shared-fixture",
                    fixture_app / "Contents/Info.plist"], check=True)
    subprocess.run(["codesign", "--force", "--sign", "-", fixture_app], check=True, stdout=subprocess.DEVNULL)
    ui_source = root / "ui-source" / "ui-parallel"
    ui_target = root / "ui-target"
    ui_exchange = root / "peer-b" / "ui-exchange"
    if file_batches:
        ui_source.mkdir(parents=True)
        (ui_source.parent / "preview.json").write_text('{"test": 42}\n')
        ui_target.mkdir()
        ui_exchange.mkdir()
        (ui_source / "a.bin").write_bytes(b"a" * (2 * 1024 * 1024))
        (ui_source / "b.bin").write_bytes(b"b" * (2 * 1024 * 1024))
    process = subprocess.Popen([fixture_app / "Contents/MacOS/Agent2SSHNative",
                                "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"], env=env)
    try:
        args = ["swift", str(PROJECT / "scripts" / "shared-core-ui.swift"), str(process.pid), str(evidence)]
        if file_batches:
            args += [str(root), str(root / "peer-b")]
        elif terminal_commands:
            args += [str(root)]
        subprocess.run(args, check=True, timeout=120)
        if terminal_commands:
            assert (root / "ui-journal").read_bytes() == b"xxxyz", "history insertion or input after folding did not execute the expected commands exactly once"
            print("PASS packaged terminal command search, output lookup and exactly-once history replay", flush=True)
            return
        if file_batches:
            for name in ["a.bin", "b.bin"]:
                original = (ui_source / name).read_bytes()
                assert (ui_target / "ui-parallel" / name).read_bytes() == original
                assert (ui_exchange / "ui-parallel" / name).read_bytes() == original
            token = (Path(env["AGENT2SSH_CONFIG_DIR"]) / "daemon.token").read_text().strip()
            query = Request(f"http://{env['AGENT2SSH_DAEMON_ADDR']}/transfers",
                            headers={"Authorization": f"Bearer {token}"})
            with urlopen(query, timeout=5) as reply:
                rows = json.load(reply)["transfers"]
            for name in ["a.bin", "b.bin"]:
                upload = [row for row in rows if row["operation"]["operation"] == "upload" and
                          row["operation"]["path"] == str(ui_target / "ui-parallel" / name)]
                exchange = [row for row in rows if row["operation"]["operation"] == "exchange" and
                            row["operation"]["destination_path"] == str(ui_exchange / "ui-parallel" / name)]
                assert len(upload) == len(exchange) == 1
                assert upload[0]["host"] == "poc"
                assert upload[0]["status"] == exchange[0]["status"] == "succeeded"
                assert exchange[0]["host"] == "poc" and exchange[0]["operation"]["destination_host"] == "poc-b"
            print("PASS actual file panel parallel upload and cross-host copy, all four receipts verified", flush=True)
            return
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
    parser.add_argument("--file-batches", action="store_true", help="use two separate sshd servers and run parallel/cross-host tests")
    parser.add_argument("--terminal-commands", action="store_true", help="run terminal command block and history tests")
    parser.add_argument("--ui-only", action="store_true", help="for UI iterations, skip Swift live suite")
    parser.add_argument("--ui", action="store_true", help="also drive the packaged app via macOS Accessibility")
    args = parser.parse_args()
    if args.file_batches and args.terminal_commands:
        parser.error("choose one live suite")
    if args.ui_only and not ((args.file_batches or args.terminal_commands) and args.ui):
        parser.error("--ui-only requires --file-batches or --terminal-commands together with --ui")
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
        if args.terminal_commands:
            # The first shell is an ordinary fixture; subsequent shells can
            # use a Bash integration that reports actual command exit status.
            rcfile = root / "semantic.bashrc"
            rcfile.write_text(r"""__a2s_pending=0
__a2s_prompt() {
    local status=$?
    printf '\033]133;D;%s\a\033]133;A\a' "$status"
    __a2s_pending=1
}
__a2s_preexec() {
    if [ "$__a2s_pending" = 1 ] && [ "$BASH_COMMAND" != "__a2s_prompt" ]; then
        __a2s_pending=0
        printf '\033]133;C\a'
    fi
}
PROMPT_COMMAND=__a2s_prompt
PS1='\[\e]133;P;k=i\a\]semantic> \[\e]133;B\a\]'
PS2='\[\e]133;P;k=s\a\]continuation> \[\e]133;B\a\]'
trap '__a2s_preexec' DEBUG
""")
            shell = root / "fixture-shell"
            shell.write_text(shell.read_text().replace("exec /bin/sh -i",
                f'if [ -f "{root / "semantic-mode"}" ]; then\n'
                f'    exec /bin/bash --noprofile --rcfile "{rcfile}" -i\nfi\nexec /bin/sh -i'))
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
        peer_relay = None
        peer_config = None
        peer_port = None
        peer_root = root / "peer-b"
        if args.file_batches:
            peer_root.mkdir()
            with smoke.reserve_port() as peer_socket:
                peer_port = peer_socket.getsockname()[1]
                peer_profile, peer_config = smoke.make_fixture(peer_root, peer_port)
            (peer_root / "home").mkdir()
            peer_config.write_text(peer_config.read_text() + "Subsystem sftp /usr/libexec/sftp-server\n")
            peer_relay = DisconnectingRelay(peer_port).start()
            peer_relay.slow.set()
        stop_watcher = threading.Event()

        def watch_disconnect():
            marker = root / "disconnect"
            while not stop_watcher.wait(.02):
                if marker.exists():
                    if marker.read_text(errors="replace") == "destination" and peer_relay:
                        peer_relay.cut()
                    else:
                        relay.cut()
                    marker.unlink(missing_ok=True)

        watcher = threading.Thread(target=watch_disconnect, daemon=True)
        watcher.start()
        relay.slow.set()
        hosts = json.loads((profile / "hosts.json").read_text())
        for host in hosts["hosts"]:
            host["port"] = relay.port
            if args.file_batches and host["name"] == "poc-b":
                host["port"] = peer_relay.port
                host["key_path"] = str(peer_root / "client")
        (profile / "hosts.json").write_text(json.dumps(hosts))
        public = (root / "server.pub").read_text().split()[:2]
        known = f"[127.0.0.1]:{relay.port} {' '.join(public)}\n"
        if args.file_batches:
            peer_public = (peer_root / "server.pub").read_text().split()[:2]
            known += f"[127.0.0.1]:{peer_relay.port} {' '.join(peer_public)}\n"
        (root / "known_hosts").write_text(known)
        with (profile / "approval_policies.toml").open("a") as policies:
            policies.write("""
[[policies]]
name = "Approve shared batch delete"
hosts = ["poc"]
command_pattern = "sftp rm *batch-approval.txt"
requires_approval = true
ttl_secs = 30
[[policies]]
name = "Approve cross host destination"
hosts = ["poc-b"]
command_pattern = "sftp upload *copy-approval.bin"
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
        if args.file_batches:
            env.update(AGENT2SSH_FILE_BATCH_ROOT=str(root), AGENT2SSH_FILE_PEER_ROOT=str(peer_root))
        if args.terminal_commands:
            env.update(AGENT2SSH_TERMINAL_COMMAND_ROOT=str(root))
        sshd = peer_sshd = daemon = None
        try:
            with (root / "sshd.log").open("w") as log:
                sshd = subprocess.Popen(["/usr/sbin/sshd", "-D", "-e", "-f", config],
                                        env=env, stdout=log, stderr=log, start_new_session=True)
            smoke.wait_sshd(sshd, ssh_port, root / "sshd.log")
            if peer_config:
                with (peer_root / "sshd.log").open("w") as log:
                    peer_sshd = subprocess.Popen(["/usr/sbin/sshd", "-D", "-e", "-f", peer_config],
                        env=env, stdout=log, stderr=log, start_new_session=True)
                smoke.wait_sshd(peer_sshd, peer_port, peer_root / "sshd.log")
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
            if not args.ui_only:
                subprocess.run(["swift", "test", "--package-path", PROJECT,
                                "--disable-automatic-resolution", "--no-parallel", "--filter",
                                "ManagedFileBatchesLiveTests" if args.file_batches else
                                "TerminalCommandLiveTests" if args.terminal_commands else "SharedOperationsLiveTests"],
                               env=env, check=True)
                if args.file_batches:
                    print(f"PASS actual two SSH listener endpoints; source connections={relay.count}, destination connections={peer_relay.count}", flush=True)
                    assert relay.count > 0 and peer_relay.count > 0
                if not args.terminal_commands:
                    mcp_task(app, env)
            if args.ui:
                drive_app(app, root, env, evidence, args.file_batches, args.terminal_commands)
        finally:
            stop_watcher.set()
            watcher.join(timeout=2)
            if daemon:
                smoke.release(daemon)
            if sshd:
                smoke.release(sshd, group=True)
            if peer_sshd:
                smoke.release(peer_sshd, group=True)
            relay.close()
            if peer_relay:
                peer_relay.close()


if __name__ == "__main__":
    main()
