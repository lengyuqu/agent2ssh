#!/usr/bin/env python3
"""Run the fixed-layout test against temporary loopback SSH and daemon processes."""
from argparse import ArgumentParser
from contextlib import ExitStack
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

parser = ArgumentParser(description=__doc__)
parser.add_argument("--app", type=Path, required=True, help="Native app bundle to test")
parser.add_argument("--evidence", type=Path)
args = parser.parse_args()
project = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(project / "scripts"))
import smoke

cli = args.app.resolve() / "Contents/Helpers" / "agent2ssh"
daemon_path = args.app.resolve() / "Contents/Helpers" / "agent2ssh-daemon"
assert os.access(cli, os.X_OK) and os.access(daemon_path, os.X_OK)

with ExitStack() as cleanup:
    root = Path(cleanup.enter_context(tempfile.TemporaryDirectory(prefix="a2s-m5-03-", dir="/private/tmp")))
    with smoke.reserve_port() as ssh_socket, smoke.reserve_port() as daemon_socket:
        ssh_port = ssh_socket.getsockname()[1]
        address = f"127.0.0.1:{daemon_socket.getsockname()[1]}"
        profile, config = smoke.make_fixture(root, ssh_port, extended=True)
    env = smoke.fixture_environment(root, profile, address)
    env.update(AGENT2SSH_NATIVE_CLI=str(cli), AGENT2SSH_M5_LAYOUT_ROOT=str(root))
    if args.evidence:
        env["AGENT2SSH_M5_LAYOUT_EVIDENCE"] = str(args.evidence.resolve())
    log = root / "sshd.log"
    with log.open("w") as stream:
        sshd = subprocess.Popen(["/usr/sbin/sshd", "-D", "-e", "-f", config],
                                env=env, stdout=stream, stderr=stream, start_new_session=True)
    cleanup.callback(smoke.release, sshd, group=True)
    smoke.wait_sshd(sshd, ssh_port, log)
    subprocess.run([cli, "known-hosts", "import", "--path", root / "known_hosts"],
                   env=env, check=True, stdout=subprocess.DEVNULL)
    daemon_log = root / "daemon.log"
    with daemon_log.open("w") as stream:
        daemon = subprocess.Popen([daemon_path], env=env, stdout=stream, stderr=stream)
    cleanup.callback(smoke.release, daemon)
    for _ in range(100):
        if smoke.fixture_daemon(f"http://{address}", profile) == daemon.pid:
            break
        if daemon.poll() is not None:
            raise RuntimeError(daemon_log.read_text())
        time.sleep(0.1)
    else:
        raise RuntimeError("Timed out waiting for fixture daemon at " + address)
    check = subprocess.run(
        ["swift", "test", "--package-path", project, "--disable-automatic-resolution",
         "--jobs", "3", "--filter", "M5TerminalLayoutLiveTests"],
        env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=600,
    )
    print(check.stdout)
    check.check_returncode()
    if "retainsRealShellsAcrossPresetsMovesAndFontChanges() passed" not in check.stdout:
        raise RuntimeError("The live terminal layout test did not run")
