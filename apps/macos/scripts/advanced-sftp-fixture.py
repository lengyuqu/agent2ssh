#!/usr/bin/env python3
"""Run the M4-05 contract with an isolated loopback sshd and synthetic files."""
import getpass
import json
import os
import pathlib
import socket
import subprocess
import sys
import tempfile
import time


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def main():
    repository = pathlib.Path(__file__).resolve().parents[3]
    build = subprocess.run([
        "cargo", "test", "--manifest-path", "src-tauri/Cargo.toml",
        "--no-default-features", "--features", "daemon", "--test", "native_p1_contract",
        "--no-run", "--message-format=json",
    ], cwd=repository, stdout=subprocess.PIPE, text=True)
    records = list(map(json.loads, build.stdout.splitlines()))
    if build.returncode:
        for record in records:
            rendered = record.get("message", {}).get("rendered")
            if rendered:
                print(rendered, file=sys.stderr, end="")
        raise SystemExit(build.returncode)
    executable = next(record["executable"] for record in records
                      if record.get("target", {}).get("name") == "native_p1_contract"
                      and record.get("executable"))
    with tempfile.TemporaryDirectory(prefix="a2adv-", dir="/private/tmp") as tmp:
        root = pathlib.Path(tmp)
        home = root / "home"
        home.mkdir()
        profile = root / "profile"
        profile.mkdir()
        served = root / "served"
        served.mkdir()
        user = getpass.getuser()
        port = free_port()
        env = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home),
                   AGENT2SSH_CONFIG_DIR=str(profile), AGENT2SSH_SECRETS_BACKEND="memory",
                   AGENT2SSH_LOCAL_SHELL="/bin/sh", AGENT2SSH_TEST_SSH_HOST="127.0.0.1",
                   AGENT2SSH_TEST_SSH_PORT=str(port), AGENT2SSH_TEST_SSH_USER=user,
                   AGENT2SSH_TEST_SSH_KEY=str(root / "client_key"),
                   AGENT2SSH_TEST_ADVANCED_ROOT=str(served), AGENT2SSH_TEST_REQUIRE_SSH="1")
        for role in ["host", "client"]:
            subprocess.run(["/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "",
                            "-f", str(root / f"{role}_key")], check=True, env=env)
        (root / "authorized_keys").write_bytes((root / "client_key.pub").read_bytes())
        (served / "subdir").mkdir()
        for name in ["with space 文本.txt", "second.txt", "subdir/nested.txt"]:
            item = served / name
            item.write_text("synthetic M4 fixture\n")
            item.chmod(0o644)
        (served / "link 中文").symlink_to("with space 文本.txt")
        config = root / "sshd_config"
        config.write_text(f"""Port {port}
ListenAddress 127.0.0.1
HostKey {root}/host_key
PidFile {root}/sshd.pid
AuthorizedKeysFile {root}/authorized_keys
StrictModes no
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
PermitUserRC no
AllowUsers {user}
SetEnv HOME={home} ZDOTDIR={home} BASH_ENV={home}/bash-env
Subsystem sftp internal-sftp -d {served}
""")
        with (root / "sshd.log").open("wb") as log:
            process = subprocess.Popen(["/usr/sbin/sshd", "-D", "-e", "-f", str(config)],
                                       env=env, stdin=subprocess.DEVNULL, stderr=log)
            try:
                deadline = time.monotonic() + 8
                while True:
                    if process.poll() is not None or time.monotonic() >= deadline:
                        raise RuntimeError("isolated sshd failed: " + (root / "sshd.log").read_text())
                    try:
                        with socket.create_connection(("127.0.0.1", port), timeout=0.2):
                            break
                    except OSError:
                        time.sleep(0.05)
                subprocess.run([
                    executable, "m4_05_advanced_sftp_on_real_terminal_and_local_shell_inventory",
                    "--exact", "--nocapture",
                ], cwd=repository, env=env, check=True)
            finally:
                process.terminate()
                try:
                    process.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=3)


if __name__ == "__main__":
    main()
