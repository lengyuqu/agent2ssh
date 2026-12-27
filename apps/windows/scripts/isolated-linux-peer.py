"""Run an isolated Linux peer under WSL for the native Windows sync tests."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import urllib.request

def reply(**values):
    print(json.dumps(values), flush=True)

def run(exe, port):
    assert Path(exe).is_file() and 1024 < int(port) < 65536
    addr = '127.0.0.1:' + port
    token = sys.stdin.readline().strip()
    assert len(token) == 64 and token.isalnum()
    with tempfile.TemporaryDirectory(prefix="a2s-isolated-") as root:
        home = Path(root)
        config = home / "test-config"
        config.mkdir()
        (config / "daemon.token").write_text(token)
        hosts = config / "hosts.json"
        hosts.write_text(json.dumps({"schema_version": 1, "hosts": [
            {"name":"b17-linux-only","host":"192.0.2.41","port":2222,"user":"fixture"}]}))
        ssh = home / ".ssh"
        ssh.mkdir()
        sentinel = ("Host local-untouched\n    HostName 192.0.2.22\n"
                    "Host b17-linux-only\n    HostName 192.0.2.42\n")
        (ssh / "config").write_text(sentinel)
        known_hosts = ssh / "known_hosts"
        known_fixture = ("[trust-only.invalid]:2233 ssh-ed25519 AAAAfixtureOnly\n"
                         "trust-only.invalid ssh-ed25519 AAAAdefaultPort\n")
        known_hosts.write_text(known_fixture)
        output = ssh / "config.d" / "agent2ssh.conf"
        env = dict(os.environ, HOME=root, AGENT2SSH_CONFIG_DIR=str(config), AGENT2SSH_DAEMON_ADDR=addr)
        with open(home / "output.log", "wb") as log, subprocess.Popen(
                [exe], env=env, cwd=home, stdin=subprocess.DEVNULL,
                stdout=log, stderr=log) as child:
            try:
                for _ in range(200):
                    if child.poll() is not None:
                        raise RuntimeError("daemon stopped before readiness")
                    try:
                        with urllib.request.urlopen("http://"+addr+"/health", timeout=1) as response:
                            info = json.load(response)
                            if info.get("config_dir") == str(config):
                                break
                    except OSError:
                        time.sleep(.075)
                else:
                    raise RuntimeError("daemon did not become ready")
                reply(ready=True, instance=info["instance_id"], home=str(home))
                for line in sys.stdin:
                    op = line.strip()
                    if op == "stop":
                        return
                    if op == "change":
                        (ssh / "config").write_text(sentinel + "Host b17-ssh-change\n    HostName 192.0.2.23\n")
                    elif op != "state":
                        raise ValueError("unknown test operation")
                    assert output.resolve().is_relative_to(home)
                    text = output.read_text() if output.is_file() else ""
                    reply(exists=output.is_file(), path=str(output), content=text,
                          trust_unchanged=known_hosts.read_text() == known_fixture,
                          backup=(ssh/"known_hosts.bak").exists(),
                          ssh_config=(ssh/"config").read_text(), original=(ssh/"config").read_text()==sentinel,
                          host_count=len(json.loads(hosts.read_text())["hosts"]))
            finally:
                if child.poll() is None:
                    child.terminate()
                    try:
                        child.wait(timeout=6)
                    except subprocess.TimeoutExpired:
                        child.kill()
                        child.wait(timeout=5)

if __name__ == "__main__":
    os.umask(0o077)
    run(*sys.argv[1:])
