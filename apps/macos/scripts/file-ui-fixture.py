#!/usr/bin/env python3
"""Launch the native app against an isolated fixture that has real SFTP and OSC 7.

`smoke.py --ui` deliberately omits `Subsystem sftp` (its suites drive the daemon
directly), so the file panel there can only ever show "the SSH server rejected
the SFTP subsystem request". That is a fixture limitation, not a client defect,
and it makes the file-panel repairs (MF09, MF12) impossible to observe in a real
window.

This launcher builds the same isolated shape — own sshd on a high loopback port,
own daemon, own config dir, throwaway key, `security` stub, no Keychain, no
production host — and adds the two things the file panel needs: a real
`Subsystem sftp` with a served directory, and a shell that emits OSC 7 so the
pane header has a working directory to show.

Nothing here touches the user's own daemon, config directory or hosts.
"""
import argparse
import getpass
import json
import os
from pathlib import Path
import shlex
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from urllib.error import URLError
from urllib.request import urlopen

PROJECT = Path(__file__).resolve().parents[1]
DEFAULT_APP = PROJECT / ".build" / "Agent2SSH Native.app"


def reserve_port():
    sock = socket.socket()
    sock.bind(("127.0.0.1", 0))
    return sock


def wait_sshd(process, port, log_path):
    for _ in range(120):
        if process.poll() is not None:
            raise RuntimeError(f"sshd failed: {log_path.read_text()}")
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.1):
                return
        except OSError:
            time.sleep(0.05)
    raise RuntimeError("Timed out waiting for the isolated sshd")


def wait_daemon(process, base_url, profile):
    for _ in range(160):
        if process.poll() is not None:
            raise RuntimeError(f"daemon exited before becoming ready: {profile}")
        try:
            with urlopen(f"{base_url}/health", timeout=0.5) as response:
                health = json.load(response)
            recorded = int((profile / "daemon.pid").read_text().strip())
            if recorded == health["pid"] and Path(health["config_dir"]).resolve() == profile.resolve():
                return
        except (URLError, OSError, ValueError, KeyError):
            pass
        time.sleep(0.05)
    raise RuntimeError("Fixture daemon did not become ready")


def build_fixture(root, ssh_port):
    user = getpass.getuser()
    profile = root / "profile"
    profile.mkdir(mode=0o700)
    for name in ("server", "client"):
        subprocess.run(["/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "",
                        "-f", root / name], check=True)

    home = root / "home"
    home.mkdir(mode=0o700)
    # The SFTP root the panel will browse, with a mix of entry kinds so the
    # type, size and modification-time columns all have something to render.
    remote = root / "remote"
    (remote / "src").mkdir(parents=True)
    (remote / "logs").mkdir()
    (remote / "notes.md").write_text("# fixture\n")
    (remote / "server.ts").write_text("export const port = 8080\n")
    (remote / "empty-dir").mkdir()
    os.symlink(remote / "notes.md", remote / "notes-link")

    shell = root / "fixture-shell"
    shell.write_text(
        "#!/bin/sh\n"
        f"cd {shlex.quote(str(remote))} || exit 1\n"
        f"export HOME={shlex.quote(str(home))} LC_ALL=en_US.UTF-8 PS1='poc> '\n"
        "if [ -n \"${SSH_ORIGINAL_COMMAND:-}\" ]; then\n"
        "    exec /bin/sh -c \"$SSH_ORIGINAL_COMMAND\"\n"
        "fi\n"
        # OSC 7 with the real served directory: this is what MF11 renders.
        f"printf '\\033]7;file://fixture{remote}\\007'\n"
        "exec /bin/sh -i\n"
    )
    shell.chmod(0o700)

    config = root / "sshd_config"
    config.write_text(f"""Port {ssh_port}
ListenAddress 127.0.0.1
HostKey {root / 'server'}
PidFile {root / 'sshd.pid'}
AuthorizedKeysFile {root / 'client.pub'}
StrictModes no
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
PermitUserRC no
AllowUsers {user}
AllowAgentForwarding no
AllowTcpForwarding no
X11Forwarding no
SetEnv ZDOTDIR={root} ENV=/dev/null
Subsystem sftp /usr/libexec/sftp-server -d {remote}
ForceCommand {shell}
""")
    host = {
        "name": "poc", "host": "127.0.0.1", "port": ssh_port,
        "user": user, "key_path": str(root / "client"),
    }
    manual = dict(host, name="poc-manual", ai_allowed=False)
    (profile / "hosts.json").write_text(json.dumps(
        {"schema_version": 1, "hosts": [host, manual]}))
    public = (root / "server.pub").read_text().split()[:2]
    (root / "known_hosts").write_text(f"[127.0.0.1]:{ssh_port} {' '.join(public)}\n")
    return profile, config


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", default=str(DEFAULT_APP))
    parser.add_argument("--scratch", help="fixture root (must start with a2sn-)")
    parser.add_argument("--render", metavar="DIR",
                        help="instead of opening a window, render the real MainWindow "
                             "into DIR at the harness widths (1440/1190/950/880)")
    args = parser.parse_args()

    app = Path(args.app).resolve()
    if not app.exists():
        sys.exit(f"App not found: {app}")
    root = Path(args.scratch or tempfile.mkdtemp(prefix="a2sn-fileui-", dir="/private/tmp"))
    if not root.name.startswith("a2sn-"):
        sys.exit("The fixture root must start with 'a2sn-'")
    root.mkdir(parents=True, exist_ok=True)

    with reserve_port() as ssh_socket, reserve_port() as daemon_socket:
        ssh_port = ssh_socket.getsockname()[1]
        daemon_port = daemon_socket.getsockname()[1]
    profile, config = build_fixture(root, ssh_port)
    addr = f"127.0.0.1:{daemon_port}"

    shims = root / "bin"
    shims.mkdir(mode=0o700)
    stub = shims / "security"
    stub.write_text("#!/bin/sh\nexit 1\n")
    stub.chmod(0o700)
    env = {k: v for k, v in os.environ.items() if not k.startswith(("AGENT2SSH_", "SSH_"))} | {
        "HOME": str(root / "home"),
        "CFFIXED_USER_HOME": str(root / "home"),
        "AGENT2SSH_CONFIG_DIR": str(profile),
        "AGENT2SSH_DAEMON_ADDR": addr,
        "AGENT2SSH_AUTO_UNLOCK": "0",
        "PATH": f"{shims}:{os.environ.get('PATH', os.defpath)}",
        "AGENT2SSH_NATIVE_SMOKE_ROOT": str(root),
    }

    log_path = root / "sshd.log"
    with log_path.open("w") as log:
        sshd = subprocess.Popen(["/usr/sbin/sshd", "-D", "-e", "-f", config],
                                env=env, stdout=log, stderr=subprocess.STDOUT,
                                start_new_session=True)
    daemon = None
    try:
        wait_sshd(sshd, ssh_port, log_path)
        subprocess.run([app / "Contents" / "Helpers" / "agent2ssh", "known-hosts", "import",
                        "--path", str(root / "known_hosts")],
                       env=env, check=True, stdout=subprocess.DEVNULL)
        daemon_log = (root / "daemon.log").open("w")
        daemon = subprocess.Popen([app / "Contents" / "Helpers" / "agent2ssh-daemon"],
                                  env=env, stdout=daemon_log, stderr=daemon_log,
                                  start_new_session=True)
        wait_daemon(daemon, f"http://{addr}", profile)

        if args.render:
            # The real window, real daemon, real SSH and real SFTP, at several
            # widths — the evidence path for the file panel's column budget,
            # which cannot be observed at the default width without resizing.
            render_dir = Path(args.render).resolve()
            render_dir.mkdir(parents=True, exist_ok=True)
            env["AGENT2SSH_NATIVE_RENDER_DIR"] = str(render_dir)
            # The render harness discovers the daemon through the bundled CLI,
            # exactly as the app does; without it the workspace never attaches.
            env["AGENT2SSH_NATIVE_CLI"] = str(app / "Contents" / "Helpers" / "agent2ssh")
            result = subprocess.run(
                ["swift", "test", "--package-path", str(PROJECT), "--disable-automatic-resolution",
                 "--filter", "LiveWindowRender"],
                env=env, cwd=str(PROJECT))
            print(f"Rendered into {render_dir}", flush=True)
            sys.exit(result.returncode)

        fixture_app = root / "Agent2SSH Native Fixture.app"
        if fixture_app.exists():
            shutil.rmtree(fixture_app)
        shutil.copytree(app, fixture_app, symlinks=True)
        subprocess.run(["/usr/libexec/PlistBuddy", "-c",
                        "Set :CFBundleIdentifier org.agent2ssh.native-fixture",
                        fixture_app / "Contents/Info.plist"], check=True)
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", fixture_app], check=True)
        subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", fixture_app], check=True)
        print(f"Fixture profile {profile}", flush=True)
        print(f"Daemon {addr}  sshd 127.0.0.1:{ssh_port}", flush=True)
        print(f"SFTP root {root / 'remote'}", flush=True)
        result = subprocess.run([fixture_app / "Contents" / "MacOS" / "Agent2SSHNative"], env=env)
        sys.exit(result.returncode)
    finally:
        for process in (daemon, sshd):
            if process and process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()


if __name__ == "__main__":
    main()
