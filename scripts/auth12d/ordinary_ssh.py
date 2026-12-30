#!/usr/bin/env python3
"""AUTH-12D ordinary SSH counterexamples, using disposable Linux accounts."""

import argparse
import json
import os
from pathlib import Path
import shlex
import subprocess
import tempfile
import time
import uuid


SETUP = r"""
set -eu
install -d -m 755 /tmp/auth12d /run/sshd
ssh-keygen -q -t ed25519 -N '' -f /tmp/auth12d/host_key
for account in lab_a lab_b; do
    adduser -D -s /bin/sh "$account"
    # An unusable password field without a lock marker permits pubkey login.
    sed -i "s/^$account:[^:]*:/$account:x:/" /etc/shadow
    install -d -m 700 -o "$account" -g "$account" "/home/$account/.ssh"
    install -m 600 -o "$account" -g "$account" /run/auth12d-client.pub "/home/$account/.ssh/authorized_keys"
done
cat > /tmp/auth12d/sshd.conf <<'CONFIG'
Port 2222
HostKey /tmp/auth12d/host_key
PidFile /tmp/auth12d/sshd.pid
AuthorizedKeysFile .ssh/authorized_keys
AllowUsers lab_a lab_b
PermitRootLogin no
AuthenticationMethods publickey
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
AllowAgentForwarding no
AllowTcpForwarding no
X11Forwarding no
Subsystem sftp internal-sftp
CONFIG
exec /usr/sbin/sshd -D -e -f /tmp/auth12d/sshd.conf
"""


def run(args, *, env=None, data=None, check=True):
    return subprocess.run(
        args,
        env=env,
        input=data,
        stdin=subprocess.DEVNULL if data is None else None,
        capture_output=True,
        check=check,
        timeout=25,
    )


def observe(check_id, **facts):
    print(json.dumps({"check": check_id, **facts}, sort_keys=True), flush=True)


def wait_for(operation, detail, timeout=12):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        value = operation()
        if value:
            return value
        time.sleep(0.15)
    raise RuntimeError(detail)


def cases(cli, work, container, port, host_key):
    env = {
        k: v
        for k, v in os.environ.items()
        if not k.startswith("AGENT2SSH_") and k != "SSH_AUTH_SOCK"
    }
    home = work / "home"
    home.mkdir()
    # The only identity offered to either client is the temporary fixture key.
    env.update(
        HOME=str(home),
        AGENT2SSH_CONFIG_DIR=str(work / "app"),
        AGENT2SSH_SECRETS_BACKEND="memory",
    )
    known_hosts = work / "known_hosts"
    known_hosts.write_text(f"[127.0.0.1]:{port} {host_key}\n")
    ssh = [
        "ssh", "-F", "/dev/null", "-p", str(port), "-i", str(work / "client"),
        "-o", "IdentitiesOnly=yes", "-o", "IdentityAgent=none",
        "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
        "-o", f"UserKnownHostsFile={known_hosts}", "-o", "ConnectTimeout=5",
    ]
    wait_for(
        lambda: run([*ssh, "lab_a@127.0.0.1", "true"], check=False).returncode == 0,
        "key-only ordinary SSH fixture failed its strict host-key readiness check",
    )

    def a2s(*args, data=None):
        completed = run([str(cli), *args], env=env, data=data, check=False)
        if completed.returncode != 0:
            # No command output or profile contents are written to evidence.
            raise RuntimeError(f"Agent2SSH {args[0]} failed with exit {completed.returncode}")
        return completed.stdout

    def independent_lines(user, name):
        result = run(
            ["docker", "exec", "--user", user, container, "cat", f"/home/{user}/{name}"],
            check=False,
        )
        return result.stdout.splitlines() if result.returncode == 0 else []

    imported = a2s("known-hosts", "import", "--path", str(known_hosts))
    assert b"imported 1 host(s), skipped 0" in imported
    for alias, user in (("ordinary-a", "lab_a"), ("ordinary-b", "lab_b")):
        a2s("host", "add", alias, "--host", "127.0.0.1", "--port", str(port), "--user", user,
            "--key", str(work / "client"))
        result = json.loads(a2s("exec", alias, "id -un; id -u", "--json"))
        identity, uid = result["stdout"].strip().splitlines()
        assert identity == user and int(uid) > 0 and result["exit_code"] == 0
    observe("SSH-01", accounts_verified=2, key_only=True, password_actions=0, privileged_accounts=0)

    # Ordinary non-PTY exec separates streams and preserves caller stdin even
    # when the application deliberately prints a password-like business prompt.
    payload = b"ordinary-test-payload\n\n"
    ordinary = (
        "printf 'Password: ' >&2; "
        "printf 'started\\n' >> ~/ordinary-starts; cat; exit 37"
    )
    result = json.loads(a2s("exec", "ordinary-a", ordinary, "--stdin-file", "-", "--json", data=payload))
    assert result["stdout"].encode() == payload
    assert result["stderr"] == "Password: " and result["exit_code"] == 37
    assert independent_lines("lab_a", "ordinary-starts") == [b"started"]
    assert independent_lines("lab_b", "ordinary-starts") == []
    observe("SSH-02", business_starts=1, other_account_starts=0, exit=37, streams="separate",
            caller_stdin_exact=True, password_actions=0)

    # A normal business process can produce the same wording and exit value
    # from distinct internal branches. The files are an independent observer.
    identical = []
    for scenario in ("plain-a", "plain-b"):
        command = (
            "printf '%s\\n' " + shlex.quote(scenario)
            + " >> ~/equal-observations; printf 'Password: ' >&2; exit 1"
        )
        result = run([*ssh, "lab_a@127.0.0.1", command], check=False)
        identical.append((result.returncode, result.stdout, result.stderr))
    assert identical == [(1, b"", b"Password: ")] * 2
    assert independent_lines("lab_a", "equal-observations") == [b"plain-a", b"plain-b"]
    observe("SSH-03", indistinguishable_protocol_results=2, independent_business_starts=2,
            duplicate_per_request=0, password_actions=0)

    # Only harmless output is sent. The PTY merges ordinary stderr into its
    # data stream. It does not prove a dedicated authentication boundary.
    command = "printf 'ordinary-output\\n'; printf 'Password: ' >&2; exit 37"
    merged = run([*ssh, "-tt", "-o", "LogLevel=QUIET", "lab_a@127.0.0.1", command], check=False)
    assert merged.returncode == 37 and b"ordinary-output" in merged.stdout
    assert b"Password: " in merged.stdout and b"Password: " not in merged.stderr
    observe("SSH-04", streams="merged", exit=37, password_actions=0)

    # Kill only this CLI. Its transport closes after the out-of-band marker
    # proves the ordinary command started. No client sends it a second time.
    command = "printf 'started\\n' >> ~/loss-count; sleep 3; printf 'finished\\n' >> ~/loss-count"
    with subprocess.Popen(
        [str(cli), "exec", "ordinary-a", command, "--json"],
        env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    ) as client:
        try:
            wait_for(lambda: independent_lines("lab_a", "loss-count") == [b"started"],
                     "did not observe exactly one start before disconnect")
            client.kill()
            client.wait(timeout=5)
        finally:
            if client.poll() is None:
                client.kill()
                client.wait(timeout=5)
    wait_for(
        lambda: independent_lines("lab_a", "loss-count") == [b"started", b"finished"],
        "remote did not report exactly one completion after the client was killed",
    )
    final = independent_lines("lab_a", "loss-count")
    assert final == [b"started", b"finished"]
    observe("SSH-05", client_exit=client.returncode, business_starts=final.count(b"started"),
            business_completions=final.count(b"finished"), replay_requests=0,
            remote_result_visible_to_client=False)

    source = work / "file"
    target = work / "roundtrip"
    source.write_bytes(b"ordinary SFTP regression\x00\n")
    a2s("sftp", "put", "ordinary-a", str(source), "/home/lab_a/ordinary-file")
    a2s("sftp", "get", "ordinary-a", "/home/lab_a/ordinary-file", str(target))
    assert source.read_bytes() == target.read_bytes()
    observe("SSH-06", sftp_roundtrips=1, bytes_equal=True, password_actions=0)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli", type=Path, help="Agent2SSH CLI built from the review snapshot")
    parser.add_argument("--image", default="a2s-sshd:local",
                        help="local Alpine image with OpenSSH already installed")
    args = parser.parse_args()
    cli = args.cli.resolve(strict=True)
    image = run(["docker", "image", "inspect", "--format", "{{.Id}}", args.image]).stdout.decode().strip()
    name = "auth12d-" + uuid.uuid4().hex[:14]
    with tempfile.TemporaryDirectory(prefix="auth12d-ssh-") as scratch:
        work = Path(scratch)
        # Use a fresh key pair, and never expose the private half to Docker.
        run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(work / "client")])
        container = None
        cid = work / "container-id"
        try:
            container = run([
                "docker", "run", "--pull", "never", "--rm", "-d", "--name", name,
                "--cidfile", str(cid),
                "--publish", "127.0.0.1::2222",
                "--mount", f"type=bind,src={work / 'client.pub'},dst=/run/auth12d-client.pub,readonly",
                "--entrypoint", "/bin/sh", image, "-c", SETUP,
            ]).stdout.decode().strip()
            published = run(["docker", "port", container, "2222/tcp"]).stdout.decode().strip()
            assert published.startswith("127.0.0.1:") and "\n" not in published
            port = int(published.rsplit(":", 1)[1])

            def server_key():
                return run(["docker", "exec", "--user", "65534", container, "cat",
                            "/tmp/auth12d/host_key.pub"], check=False).stdout

            key = wait_for(server_key, "fixture did not publish its host public key").decode()
            platform = run(["docker", "exec", "--user", "65534", container, "cat",
                            "/etc/alpine-release"]).stdout.decode().strip()
            sshd = run(["docker", "exec", "--user", "65534", container,
                        "/usr/sbin/sshd", "-V"], check=False)
            server_version = (sshd.stderr or sshd.stdout).decode().strip()
            observe("SSH-fixture", image_id=image, transport="real OpenSSH over loopback",
                    alpine=platform, server_version=server_version,
                    root_login=False, password_authentication=False)
            cases(cli, work, container, port, " ".join(key.split()[:2]))
        finally:
            if not container and cid.exists():
                container = cid.read_text().strip()
            if container:
                run(["docker", "rm", "-f", container], check=False)
                assert run(["docker", "inspect", container], check=False).returncode != 0
                observe("SSH-cleanup", disposable_container_removed=True)
    observe("SSH-cleanup", temporary_key_and_app_config_removed=not work.exists())


if __name__ == "__main__":
    main()
