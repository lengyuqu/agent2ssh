#!/usr/bin/env python3
"""Verify host management and live SSH key rotation with a real isolated daemon."""
import argparse
from contextlib import ExitStack
import getpass
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
from urllib.error import HTTPError
from urllib.parse import quote
from urllib.request import Request, urlopen

spec = importlib.util.spec_from_file_location("smoke_fixture", Path(__file__).with_name("smoke.py"))
smoke = importlib.util.module_from_spec(spec)
spec.loader.exec_module(smoke)


def verify(app):
    with tempfile.TemporaryDirectory(prefix="a2hm-", dir="/private/tmp") as scratch, ExitStack() as cleanup:
        root = Path(scratch)
        with smoke.reserve_port() as ssh_socket, smoke.reserve_port() as daemon_socket:
            ssh_port = ssh_socket.getsockname()[1]
            daemon_port = daemon_socket.getsockname()[1]
            profile, config = smoke.make_fixture(root, ssh_port)
        home = root / "home"
        home.mkdir(mode=0o700)
        (home / ".ssh").mkdir(mode=0o700)
        bin_dir = root / "bin"
        bin_dir.mkdir()
        security = bin_dir / "security"
        security.write_text("#!/bin/sh\nexit 1\n")
        security.chmod(0o700)
        env = {key: value for key, value in os.environ.items() if not key.startswith("AGENT2SSH_")
               and key not in ("SSH_AUTH_SOCK", "SSH_AGENT_PID")}
        addr = f"127.0.0.1:{daemon_port}"
        origin = f"http://{addr}"
        env.update(HOME=str(home), AGENT2SSH_CONFIG_DIR=str(profile), AGENT2SSH_AUTO_UNLOCK="1",
                   AGENT2SSH_DAEMON_ADDR=addr, PATH=f"{bin_dir}:{env['PATH']}")
        hosts_path = profile / "hosts.json"
        seeded = json.loads(hosts_path.read_bytes())
        seeded["groups"] = [
            {"id": "last", "name": "Last", "sort_order": 20},
            {"id": "first", "name": "First", "sort_order": -10},
        ]
        seeded["proxies"] = [
            {"id": "fixture-proxy", "name": "Fixture Proxy", "host": "127.0.0.1",
             "port": ssh_port, "protocol": "socks5", "username": "metadata"}
        ]
        hosts_path.write_text(json.dumps(seeded))

        def start_sshd():
            logfile = root / "sshd.log"
            with logfile.open("a") as output:
                process = subprocess.Popen(["/usr/sbin/sshd", "-D", "-e", "-f", config], env=env,
                                           stdout=output, stderr=subprocess.STDOUT, start_new_session=True)
            cleanup.callback(smoke.release, process, True)
            smoke.wait_sshd(process, ssh_port, logfile)
            return process

        sshd = start_sshd()
        daemon_exe = app / "Contents/Helpers/agent2ssh-daemon"

        def start_daemon():
            with (root / "daemon.log").open("w+") as output:
                process = subprocess.Popen([daemon_exe], env=env, stdout=output, stderr=subprocess.STDOUT)
                cleanup.callback(smoke.release, process)
                for _ in range(100):
                    if smoke.fixture_daemon(origin, profile) == process.pid:
                        return process
                    if process.poll() is not None:
                        raise RuntimeError("Fixture daemon exited")
                    time.sleep(.08)
                raise RuntimeError("Fixture daemon did not become ready")

        daemon = start_daemon()

        def request(path, method="GET", body=None, status=200, match=None, raw=None):
            token = (profile / "daemon.token").read_text().strip()
            payload = json.dumps(body).encode() if body is not None else raw
            req = Request(origin + path, method=method, data=payload,
                          headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"})
            try:
                with urlopen(req, timeout=27) as reply:
                    actual, content = reply.status, reply.read()
            except HTTPError as error:
                actual, content = error.code, error.read()
            assert actual == status, (method, path, actual, content)
            result = json.loads(content)
            if match:
                assert match in result.get("error", ""), result
            return result

        def write(host, old=None, **kwargs):
            body = {"intent": "create", "host": host}
            if old:
                body.update(intent="update", original_name=old["name"], expected=old)
            return request("/hosts", "PUT", body, **kwargs)

        def run(alias, marker):
            reply = request("/exec", "POST", {"host": alias, "command": "echo " + marker})
            assert reply["exit_code"] == 0 and reply["stdout"].strip() == marker, reply
            print("Remote marker:", marker, flush=True)

        groups = request("/host-groups")
        assert [group["id"] for group in groups] == ["first", "default", "last"]
        proxy = request("/proxies")[0]
        assert set(proxy) == {"id", "name", "protocol", "host", "port", "username"}, proxy
        baseline = request("/hosts")[0]
        advanced = write(baseline | {"name": "advanced", "jump_host": "poc", "proxy_id": "fixture-proxy",
                                     "risk_override": "medium", "tags": ["one", "two"], "ai_allowed": False,
                                     "init_command": "cd /tmp", "env": "dev", "role": "db",
                                     "group": "first", "owner": "before"})
        after = write(advanced | {"owner": "after"}, advanced)
        assert after == advanced | {"owner": "after"}
        print("PASS sorted groups, redacted proxy fields and advanced profile round trip", flush=True)

        retained = write(baseline | {"name": "retained-before-rename"})
        assert request("/connections/retained-before-rename/connect", "POST", {})["ok"]
        write(retained | {"name": "retained-after-rename"}, retained)
        before = request("/connections")
        assert any(row["host"] == "retained-before-rename" and row["connected"] for row in before)
        assert request("/connections/retained-before-rename/disconnect", "POST", {})["ok"]
        assert not any(row["host"] == "retained-before-rename" for row in request("/connections"))
        print("PASS another client's old retained alias remains visible and can be disconnected", flush=True)

        state = request("/secrets/status")
        assert state == {"automatic": True, "initialized": False, "unlocked": False}, state
        assert not (profile / "secrets.enc").exists()
        protected_key = root / "protected-client"
        phrase = "m3-synthetic-passphrase"
        subprocess.run(["/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", phrase, "-f", protected_key],
                       check=True)
        with (root / "client.pub").open("ab") as keys:
            keys.write(protected_key.with_suffix(".pub").read_bytes())
        synthetic_password = "m3-synthetic-unused-password"
        protected = write(baseline | {"name": "protected", "key_path": str(protected_key),
                                      "passphrase": phrase})
        run("protected", "M3_FIRST_ENCRYPTED_KEY")
        # security is deliberately unavailable. Prove that a cold daemon
        # can authenticate using the owner-only fallback without an unlock.
        key_file, = profile.glob("secrets-*.key")
        assert key_file.stat().st_mode & 0o777 == 0o600
        smoke.release(daemon)
        daemon = start_daemon()
        assert request("/secrets/status")["unlocked"]
        run("protected", "M3_AUTOMATIC_REOPEN")
        renamed = write(protected | {"name": "protected-renamed"}, protected)
        run("protected-renamed", "M3_PRESERVED_PASSPHRASE")
        # Exercise independent password persistence even though this sshd only
        # accepts public-key auth and cannot validate an SSH password.
        renamed = write(renamed | {"password": synthetic_password}, renamed)
        refs = next(item for item in json.loads(hosts_path.read_bytes())["hosts"] if item["name"] == renamed["name"])
        assert all(refs[field].startswith("$agent2ssh-secret$") for field in ("password", "passphrase"))
        assert all(secret.encode() not in hosts_path.read_bytes() for secret in (phrase, synthetic_password))
        duplicate = root / "duplicate-config"
        duplicate.write_text(f"Host protected-renamed\n HostName wrong.example\n IdentityFile {root / 'unused'}\n")
        secrets_file = profile / "secrets.enc"
        hashes = tuple(hashlib.sha256(path.read_bytes()).hexdigest() for path in (hosts_path, secrets_file))
        for _ in range(2):
            assert request("/hosts/import", "POST", {"path": str(duplicate)}) == []
        assert hashes == tuple(hashlib.sha256(path.read_bytes()).hexdigest() for path in (hosts_path, secrets_file))
        print("PASS duplicate imports preserved both configuration and encrypted credentials", flush=True)
        renamed = write(renamed | {"password": ""}, renamed)
        run("protected-renamed", "M3_DUPLICATE_IMPORT_AND_PASSWORD_CLEAR_PRESERVE_KEY")
        write(renamed | {"passphrase": ""}, renamed)
        request("/exec", "POST", {"host": "protected-renamed", "command": "echo M3_UNEXPECTED",
                                 "timeout_secs": 2}, status=400)
        print("PASS independent credential operations and live cached passphrase eviction", flush=True)

        default = home / ".ssh/config"
        selected = root / "selected-config"
        (root / "included").write_text("Host included\n HostName jump.example\n")
        default.write_text(f"Host defaults\n HostName 127.0.0.1\n Port {ssh_port}\n User {getpass.getuser()}\n"
                           f" IdentityFile {root / 'client'}\n")
        selected.write_text("Include included\nHost selected\n HostName selected.example\n ProxyJump included\n"
                            "Host *\n HostName never-import.example\n")
        before = hashlib.sha256(hosts_path.read_bytes()).hexdigest()
        for invalid in (b"{", b"[null]", b'{"wrong":true}', b'{"path":88}'):
            request("/hosts/import", "POST", raw=invalid, status=400, match="JSON object")
            assert hashlib.sha256(hosts_path.read_bytes()).hexdigest() == before
        assert request("/hosts/import", "POST")[0]["name"] == "defaults"
        assert request("/hosts/import", "POST")[0:] == []
        imported = request("/hosts/import", "POST", {"path": str(selected)})
        assert len(imported) == 2
        assert next(host for host in imported if host["name"] == "selected")["jump_host"] == "included"
        assert request("/hosts/import", "POST", {"path": str(selected)}) == []
        run("defaults", "M3_IMPORTED_CONFIG_LIVE")
        print("PASS empty request, explicit file, Include/ProxyJump, wildcard skip and unchanged bad-request hash",
              before, flush=True)

        known = profile / "known_hosts.json"

        def rotate(name, algorithm):
            nonlocal sshd
            smoke.release(sshd, True)
            path = root / name
            subprocess.run(["/usr/bin/ssh-keygen", "-q", "-t", algorithm, "-N", "", "-f", path], check=True)
            config.write_text("\n".join(f"HostKey {path}" if line.startswith("HostKey ") else line
                                        for line in config.read_text().splitlines()) + "\n")
            sshd = start_sshd()
            return subprocess.check_output(["/usr/bin/ssh-keygen", "-lf", path.with_suffix(".pub")],
                                           text=True).split()[1]

        route = "/hosts/" + quote("defaults", safe="")
        original = request(route + "/fingerprint", "POST")
        assert original["trusted"]
        old_hash = hashlib.sha256(known.read_bytes()).hexdigest()
        rotated_first = rotate("rotated-one", "ed25519")
        first = request(route + "/fingerprint", "POST")
        assert first["fingerprintSha256"] == rotated_first and not first["trusted"]
        assert first["expectedFingerprintSha256"] == original["fingerprintSha256"]
        assert hashlib.sha256(known.read_bytes()).hexdigest() == old_hash

        def confirmation(probe):
            return {"expected_fingerprint_sha256": probe["expectedFingerprintSha256"],
                    "host_key_algorithm": probe["hostKeyAlgorithm"], "address": probe["address"],
                    "fingerprint_sha256": probe["fingerprintSha256"]}

        rotated_second = rotate("rotated-two", "ed25519")
        request(route + "/trust", "POST", confirmation(first), status=409, match="changed while confirming")
        assert hashlib.sha256(known.read_bytes()).hexdigest() == old_hash
        second = request(route + "/fingerprint", "POST")
        assert second["fingerprintSha256"] == rotated_second
        confirmed = confirmation(second)
        request(route + "/trust", "POST", confirmed | {"expected_fingerprint_sha256": None},
                status=409, match="saved SSH host fingerprint")
        assert request(route + "/trust", "POST", confirmed)["trusted"]
        run("defaults", "M3_TRUSTED_ROTATED_HOST")
        rotated_other = rotate("rotated-other", "ecdsa")
        other = request(route + "/fingerprint", "POST")
        assert other["fingerprintSha256"] == rotated_other and other["expectedFingerprintSha256"] is None
        assert request(route + "/trust", "POST", confirmation(other))["trusted"]
        records = known.read_text()
        assert rotated_second in records and rotated_other in records
        print("PASS fingerprint rotation:", original["fingerprintSha256"], rotated_first, rotated_second,
              rotated_other, flush=True)
        smoke.release(daemon)
        daemon = start_daemon()
        assert any(host["name"] == "protected-renamed" for host in request("/hosts"))
        assert request("/secrets/status")["unlocked"]
        print("PASS daemon restart and automatic credential recovery", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=smoke.DEFAULT_APP)
    verify(parser.parse_args().app.resolve())
