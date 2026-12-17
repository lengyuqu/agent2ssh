#!/usr/bin/env python3
"""Verify managed keys and temporary passphrases with a real isolated OpenSSH daemon."""
import argparse
from contextlib import ExitStack
import getpass
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import secrets
import subprocess
import tempfile
import time
from urllib.error import HTTPError
from urllib.parse import quote
from urllib.request import Request, urlopen

spec = importlib.util.spec_from_file_location("smoke_fixture", Path(__file__).with_name("smoke.py"))
smoke = importlib.util.module_from_spec(spec)
spec.loader.exec_module(smoke)


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def verify(app):
    with tempfile.TemporaryDirectory(prefix="a2k-", dir="/private/tmp") as scratch, ExitStack() as cleanup:
        root = Path(scratch)
        with smoke.reserve_port() as ssh_socket, smoke.reserve_port() as daemon_socket:
            ssh_port = ssh_socket.getsockname()[1]
            daemon_port = daemon_socket.getsockname()[1]
            profile, config = smoke.make_fixture(root, ssh_port)
        home = root / "home"
        home.mkdir(mode=0o700)
        bindir = root / "bin"
        bindir.mkdir(mode=0o700)
        security = bindir / "security"
        security.write_text("#!/bin/sh\nexit 44\n")
        security.chmod(0o700)
        addr = f"127.0.0.1:{daemon_port}"
        env = {key: value for key, value in os.environ.items() if not key.startswith("AGENT2SSH_")
               and key not in ("SSH_AUTH_SOCK", "SSH_AGENT_PID")}
        env.update(HOME=str(home), AGENT2SSH_CONFIG_DIR=str(profile), AGENT2SSH_DAEMON_ADDR=addr,
                   AGENT2SSH_AUTO_UNLOCK="0", PATH=f"{bindir}:{env['PATH']}")
        sshd_log = root / "sshd.log"
        with sshd_log.open("a") as output:
            sshd = subprocess.Popen(["/usr/sbin/sshd", "-D", "-e", "-f", config], env=env,
                                    stdout=output, stderr=subprocess.STDOUT, start_new_session=True)
        cleanup.callback(smoke.release, sshd, True)
        smoke.wait_sshd(sshd, ssh_port, sshd_log)

        daemon_log = root / "daemon.log"

        def start_daemon():
            with daemon_log.open("a") as output:
                process = subprocess.Popen([app / "Contents/Helpers/agent2ssh-daemon"], env=env,
                                           stdout=output, stderr=subprocess.STDOUT)
            cleanup.callback(smoke.release, process)
            for _ in range(100):
                if smoke.fixture_daemon(f"http://{addr}", profile) == process.pid:
                    return process
                if process.poll() is not None:
                    raise RuntimeError("Fixture daemon exited")
                time.sleep(.05)
            raise RuntimeError("Fixture daemon did not become ready")

        daemon = start_daemon()
        phrases = {alias: secrets.token_urlsafe(24) for alias in ["cache/A +", "cache-b", "wrong"]}

        def request(path, method="GET", body=None, status=200, reason=None):
            token = (profile / "daemon.token").read_text().strip()
            headers = {"Authorization": "Bearer " + token, "Content-Type": "application/json"}
            payload = json.dumps(body).encode() if body is not None else None
            req = Request(f"http://{addr}{path}", method=method, data=payload, headers=headers)
            try:
                with urlopen(req, timeout=25) as reply:
                    code, content = reply.status, reply.read()
            except HTTPError as error:
                code, content = error.code, error.read()
            assert all(phrase.encode() not in content for phrase in phrases.values())
            assert code == status, (method, path, code, status)
            result = json.loads(content)
            if reason:
                assert reason.lower() in result.get("error", "").lower(), (method, path, reason)
            return result

        def host(alias, key_path):
            profile = {"name": alias, "host": "127.0.0.1", "port": ssh_port,
                       "user": getpass.getuser(), "key_path": str(key_path)}
            saved = request("/hosts", "PUT", {"intent": "create", "host": profile})
            assert saved["key_path"] == str(key_path) and saved.get("passphrase") is None

        def connect(alias, marker, should_succeed=True):
            assert not any(row["connected"] for row in request("/connections"))
            args = {"host": alias, "command": "echo " + marker, "timeout_secs": 8}
            result = request("/exec", "POST", args, status=200 if should_succeed else 400)
            if should_succeed:
                assert result["exit_code"] == 0 and result["stdout"].strip() == marker
                print("Remote marker:", marker, flush=True)
            else:
                error = result["error"].lower()
                assert any(word in error for word in ("private key", "passphrase", "decrypt", "encrypted", "incorrect password", "sshkey: cryptographic error")), error

        def authorize(public):
            with (root / "client.pub").open("a") as entries:
                entries.write(public.strip() + "\n")

        def cache(alias, passphrase=None):
            path = "/passphrase-cache/" + quote(alias, safe="")
            if passphrase is None:
                assert request(path, "DELETE") == {"ok": True}
            else:
                assert request(path, "PUT", {"passphrase": passphrase}) == {"ok": True}

        assert request("/keys") == []
        default = request("/keys/default-algorithm")["algorithm"]
        for name, algorithm, marker in [("生成 默认", None, "M4_DEFAULT_ED25519"), ("generated-rsa", "rsa", "M4_RSA")]:
            body = {"name": name, "comment": "temporary smoke key"}
            if algorithm:
                body["algorithm"] = algorithm
            key = request("/keys/generate", "POST", body)
            assert key["key_type"] == (algorithm or default)
            assert Path(key["private_path"]).stat().st_mode & 0o777 == 0o600
            authorize(key["public_key"])
            host(marker, key["private_path"])
            connect(marker, marker)
            original = digest(Path(key["private_path"])), digest(Path(key["public_path"]))
            request("/keys/generate", "POST", body, status=409, reason="already exists")
            assert original == (digest(Path(key["private_path"])), digest(Path(key["public_path"])))

        for alias, name in [("cache/A +", "外部 加密"), ("cache-b", "second-protected")]:
            origin = root / name
            subprocess.run(["/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", phrases[alias], "-f", origin],
                           check=True, env=env)
            companion = origin.with_suffix(".pub")
            authorize(companion.read_text())
            companion.unlink()
            before = digest(origin)
            if alias == "cache/A +":
                copied = request("/keys/import", "POST", {"source_path": str(origin), "name": "复制 密钥"})
                assert copied["public_key"] == "" and not Path(copied["public_path"]).exists()
                path = Path(copied["private_path"])
                assert digest(path) == before and path.stat().st_mode & 0o777 == 0o600
                request("/keys/import", "POST", {"source_path": str(origin), "name": "复制 密钥"},
                        status=409, reason="already exists")
                assert digest(path) == before
            else:
                path = origin
            assert digest(origin) == before
            host(alias, path)

        host_file = profile / "hosts.json"
        before_cache = digest(host_file)
        assert not (profile / "secrets.enc").exists()
        assert all(item.get("passphrase") is None for item in json.loads(host_file.read_bytes())["hosts"])
        connect("cache/A +", "M4_UNEXPECTED_UNCACHED", False)
        cache("cache/A +", phrases["wrong"])
        connect("cache/A +", "M4_UNEXPECTED_WRONG", False)
        cache("cache/A +", phrases["cache/A +"])
        cache("cache-b", phrases["cache-b"])
        connect("cache/A +", "M4_IMPORTED_PROTECTED")
        connect("cache-b", "M4_REFERENCED_PROTECTED")
        cache("cache/A +")
        connect("cache/A +", "M4_UNEXPECTED_SINGLE_EVICT", False)
        connect("cache-b", "M4_OTHER_ALIAS_UNAFFECTED")
        cache("cache/A +", phrases["cache/A +"])
        assert request("/passphrase-cache", "DELETE") == {"ok": True}
        for alias in ["cache/A +", "cache-b"]:
            connect(alias, "M4_UNEXPECTED_CLEAR", False)
            cache(alias, phrases[alias])
        smoke.release(daemon)
        start_daemon()
        for alias in ["cache/A +", "cache-b"]:
            connect(alias, "M4_UNEXPECTED_RESTART", False)
            cache(alias, phrases[alias])
        connect("cache/A +", "M4_IMPORTED_AFTER_RESTART")
        connect("cache-b", "M4_REFERENCE_AFTER_RESTART")
        assert digest(host_file) == before_cache and not (profile / "secrets.enc").exists()
        for log in [daemon_log, profile / "app.log", sshd_log]:
            assert all(phrase.encode() not in log.read_bytes() for phrase in phrases.values())
        print("PASS default and RSA actual authentication, no overwrite, protected copy without a .pub, source hash unchanged", flush=True)
        print("PASS cache wrong → correction, isolated aliases, clear and restart with fresh SSH; host file unchanged and no vault", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=smoke.DEFAULT_APP)
    verify(parser.parse_args().app.resolve())
