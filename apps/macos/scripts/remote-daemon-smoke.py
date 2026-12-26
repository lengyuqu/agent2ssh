#!/usr/bin/env python3
"""Drive the remote-service panel through the shipped CLI and isolated daemons."""
import argparse
import json
from pathlib import Path
import secrets
import shutil
import subprocess
import tempfile
import time

from smoke import fixture_daemon, fixture_environment, make_fixture, release, reserve_port, wait_sshd

PACKAGE = Path(__file__).resolve().parents[1]
REPO = PACKAGE.parents[1]


def start_daemon(executable, env, log):
    with log.open("w") as output:
        process = subprocess.Popen([executable], env=env, stdout=output, stderr=subprocess.STDOUT)
    addr = env["AGENT2SSH_DAEMON_ADDR"]
    profile = Path(env["AGENT2SSH_CONFIG_DIR"])
    for _ in range(120):
        if fixture_daemon(f"http://{addr}", profile) == process.pid:
            return process
        if process.poll() is not None:
            break
        time.sleep(0.05)
    release(process)
    raise RuntimeError(f"Fixture daemon did not become ready: {log.read_text()[-2000:]}")


def ui(app, root, env):
    fixture = root / "Remote Services Fixture.app"
    shutil.copytree(app, fixture, symlinks=True)
    subprocess.run(
        ["/usr/libexec/PlistBuddy", "-c", "Set :CFBundleIdentifier org.agent2ssh.native-f49-fixture",
         fixture / "Contents/Info.plist"], check=True,
    )
    subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", fixture], check=True)
    print("Fixture ready. Open Settings → Diagnostics → Remote Services.", flush=True)
    return subprocess.run([fixture / "Contents/MacOS/Agent2SSHNative"], env=env).returncode


def stop_replacement(cli, env):
    """Reconcile a local daemon restarted by the fixture UI."""
    args = [cli, "daemon", "lifecycle"]
    query = subprocess.run([*args, "status"], env=env, capture_output=True, check=True)
    status = json.loads(query.stdout)
    assert Path(status["config_dir"]).resolve() == Path(env["AGENT2SSH_CONFIG_DIR"]).resolve()
    if status["binding"] is None:
        if status["state"] != "not_running":
            raise RuntimeError("Could not verify the fixture's replacement daemon")
        return
    result = subprocess.run(
        [*args, "stop"], input=json.dumps(status["binding"]).encode(),
        env=env, capture_output=True, check=True,
    )
    if json.loads(result.stdout)["outcome"] != "stopped":
        raise RuntimeError("Could not verify exit of the fixture's replacement daemon")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cli", type=Path, default=REPO / "src-tauri/target/debug/agent2ssh")
    parser.add_argument("--daemon", type=Path, default=REPO / "src-tauri/target/debug/agent2ssh-daemon")
    parser.add_argument("--app", type=Path, help="Launch an isolated copy for manual UI verification")
    parser.add_argument("--lifecycle", action="store_true",
                        help="Print fixture identities and reconcile UI restarts; requires --app")
    opts = parser.parse_args()
    if opts.lifecycle and not opts.app:
        parser.error("--lifecycle requires --app")
    cli = (opts.app / "Contents/Helpers/agent2ssh" if opts.app else opts.cli).resolve()
    daemon = (opts.app / "Contents/Helpers/agent2ssh-daemon" if opts.app else opts.daemon).resolve()
    if not all(path.is_file() for path in (cli, daemon)):
        parser.error("Provide matching built agent2ssh and agent2ssh-daemon helpers.")

    with tempfile.TemporaryDirectory(prefix="a2sb-", dir="/private/tmp") as scratch:
        root = Path(scratch)
        with reserve_port() as ssh, reserve_port() as local, reserve_port() as remote:
            ssh_port = ssh.getsockname()[1]
            local_addr = f"127.0.0.1:{local.getsockname()[1]}"
            remote_addr = f"127.0.0.1:{remote.getsockname()[1]}"
        remote_profile, config = make_fixture(root, ssh_port, extended=True)
        local_profile = root / "local"
        local_profile.mkdir(mode=0o700)
        local_hosts = json.loads((remote_profile / "hosts.json").read_text())
        local_hosts["hosts"] = [local_hosts["hosts"][0], local_hosts["hosts"][0] | {"name": "local-only"}]
        (local_profile / "hosts.json").write_text(json.dumps(local_hosts))
        local_env = fixture_environment(root, local_profile, local_addr)
        remote_env = local_env | {
            "AGENT2SSH_CONFIG_DIR": str(remote_profile), "AGENT2SSH_DAEMON_ADDR": remote_addr,
        }

        scoped = secrets.token_hex(16)
        admin = secrets.token_hex(16)
        token_path = remote_profile / "daemon.token"
        token_path.touch(mode=0o600)
        token_path.write_text(admin)
        scopes = remote_profile / "daemon_tokens.toml"
        scopes.touch(mode=0o600)
        scopes.write_text(f'''[[tokens]]
name = "fixture-scope"
token = "{scoped}"
[tokens.scope]
allowed_hosts = ["poc"]
denied_commands = ["echo A2S_SCOPE_SERVER*"]
''')
        remotes = local_profile / "remotes.toml"
        remotes.touch(mode=0o600)
        remotes.write_text(f'''[[remotes]]
alias = "fixture-remote"
url = "http://{remote_addr}"
token = "{scoped}"
[remotes.scope]
allowed_hosts = ["poc"]
denied_commands = ["echo A2S_SCOPE_CLIENT*"]
''')

        ssh_log = root / "sshd.log"
        with ssh_log.open("w") as output:
            sshd = subprocess.Popen(
                ["/usr/sbin/sshd", "-D", "-e", "-f", config], env=remote_env,
                stdout=output, stderr=subprocess.STDOUT, start_new_session=True,
            )
        processes = []
        try:
            wait_sshd(sshd, ssh_port, ssh_log)
            for env in (local_env, remote_env):
                subprocess.run(
                    [cli, "known-hosts", "import", "--path", root / "known_hosts"],
                    env=env, check=True, stdout=subprocess.DEVNULL,
                )
            processes.append(start_daemon(daemon, remote_env, root / "remote-daemon.log"))
            processes.append(start_daemon(daemon, local_env, root / "local-daemon.log"))
            if opts.app:
                if not opts.lifecycle:
                    return ui(opts.app, root, local_env)
                print(f"Local fixture {local_profile} · {local_addr} · PID {processes[-1].pid}", flush=True)
                print(f"Remote fixture http://{remote_addr} · PID {processes[0].pid}", flush=True)
                print("Add entries with environment variable A2S_FIXTURE_REMOTE_TOKEN.", flush=True)
                try:
                    return ui(opts.app, root, local_env | {"A2S_FIXTURE_REMOTE_TOKEN": scoped})
                finally:
                    # The first app-originated restart can replace our Popen
                    # child. A current binding from the isolated profile is
                    # required before the fixture attempts to stop the new one.
                    if processes[-1].poll() is not None:
                        stop_replacement(cli, local_env)
            env = local_env | {
                "AGENT2SSH_NATIVE_CLI": str(cli),
                "AGENT2SSH_F49_REMOTE_ADDR": remote_addr,
                "AGENT2SSH_F49_ADMIN": admin,
                "AGENT2SSH_F49_ROOT": str(root),
            }
            return subprocess.run(
                ["swift", "test", "--package-path", PACKAGE, "--disable-automatic-resolution",
                 "--jobs", "3", "--filter", "RemoteDaemon|Localization"], env=env,
            ).returncode
        finally:
            for process in reversed(processes):
                release(process)
            release(sshd, group=True)


if __name__ == "__main__":
    raise SystemExit(main())
