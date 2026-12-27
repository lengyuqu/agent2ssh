#!/usr/bin/env python3
"""Drive the installed candidate's isolated copy, never the user's profile."""
from contextlib import closing, contextmanager
import json
from pathlib import Path
import runpy
import secrets
import time

HERE = Path(__file__).resolve().parent
M14 = runpy.run_path(str(HERE / "phase14-live.py"))
NAV = M14["NAVIGATION"]
observe = M14["observe"]
request = M14["OPERATIONS"]["request"]


def setup_prompt(peer):
    """Use the existing synthetic SSH challenge fixture with isolated loopback profiles."""
    from types import SimpleNamespace
    import socket
    import threading
    import paramiko
    challenge = runpy.run_path(str(HERE / "credential-smoke.py"))["Challenges"]
    inputs = SimpleNamespace(passwords={"manual": "fixture16"}, answers={"manual": ["fixture16", "fixture16"]})
    key = paramiko.RSAKey.generate(2048)
    server = peer.stack.enter_context(socket.socket())
    server.bind(("127.0.0.1", 0))
    server.listen()
    server.settimeout(.25)
    closing_server = threading.Event()

    def serve():
        while not closing_server.is_set():
            try:
                sock, _ = server.accept()
            except TimeoutError:
                continue
            except OSError:
                return
            with paramiko.Transport(sock) as transport:
                transport.add_server_key(key)
                transport.start_server(server=challenge(inputs))
                channel = transport.accept(35)
                if channel:
                    while transport.is_active() and not channel.closed and not closing_server.wait(.05):
                        pass
    threading.Thread(target=serve, daemon=True).start()
    peer.stack.callback(closing_server.set)
    path = peer.profile / "hosts.json"
    data = json.loads(path.read_text())
    data["hosts"].append(dict(name="manual", host="127.0.0.1", port=server.getsockname()[1], user="manual"))
    path.write_text(json.dumps(data))


@contextmanager
def prompts(root, local, peer):
    from concurrent.futures import ThreadPoolExecutor

    with ThreadPoolExecutor(max_workers=1) as executor:
        requests = []

        def launch():
            assert peer.request("/prompts/pending")["count"] == 0
            requests.append(executor.submit(peer.request, "/exec", dict(
                host="manual", command="printf fixture-ok", timeout_secs=25)))

        def completed():
            result = requests[0].result(timeout=10)
            assert result["exit_code"] == 0 and result["stdout"] == "fixture-ok"
            assert peer.request("/prompts/pending")["count"] == local.request("/prompts/pending")["count"] == 0
            print("PASS three synthetic SSH responses on the selected daemon, no remaining prompts", flush=True)

        with observe(root, [("prompt-start", launch), ("prompt-finished", completed)]):
            yield


def setup(case, endpoints):
    local, _, peer, secondary = endpoints
    if case.startswith("auto-"):
        local.env["AGENT2SSH_AUTO_UNLOCK"] = "0"
    if case == "peer-prompt":
        setup_prompt(peer)
    if case == "peer-terminal":
        script = secondary.root / "fixture-shell"
        script.write_text(script.read_text().replace("touch shell-opened", "echo launch >> shell-opened"))
    for item in (local, peer):
        ssh = item.root / "home/.ssh"
        ssh.mkdir(mode=0o700, exist_ok=True)
        (ssh / "config").write_text(f"Host {item.label}-only\n  HostName 192.0.2.1\n")
        if case == "trust":
            (ssh / "known_hosts").write_bytes((item.root / "known_hosts").read_bytes())
    if case == "trust":
        (local.root.parent / "port").write_text(str(local.ssh_port))


@contextmanager
def automatic(root, local, case):
    server = runpy.run_path(str(HERE / "pm18-pm23-fixture.py"))["DavServer"]
    with closing(server(user="fixture", password=secrets.token_hex(12))) as dav:
        request(local, "/secrets/unlock", {"intent": "initialize", "password": secrets.token_hex(20)})
        password = secrets.token_hex(20)
        saved = {"enabled": True, "url": dav.base_url, "username": dav.user, "password": dav.password,
                 "sync_password": password, "remote_path": "backup.a2s"}
        request(local, "/webdav/config", saved, method="PUT")
        dav.state.drop_put_receipt = case == "auto-lost"

        def puts():
            with dav.state.lock:
                return [path for method, path in dav.state.requests if method == "PUT"]

        def no_upload():
            assert not puts()

        def enabled():
            no_upload()
            if case == "auto-changed":
                request(local, "/webdav/config", {"remote_path": "new.a2s"}, method="PUT")

        def verify():
            assert any(row["name"] == "new-profile" for row in local.request("/hosts"))
            if case == "auto-changed":
                time.sleep(4)
                no_upload()
            else:
                for _ in range(110):
                    if puts():
                        break
                    time.sleep(.1)
                time.sleep(.6)
                assert puts() == ["/backup.a2s"], len(puts())
                encrypted = dav.object("/backup.a2s")
                assert encrypted and b"new-profile" not in encrypted and password.encode() not in encrypted

        with observe(root, [("declined", no_upload), ("enabled", enabled), ("saved", verify)]):
            yield
        time.sleep(.5)
        assert len(puts()) == (0 if case == "auto-changed" else 1)
        print("PASS confirmed WebDAV writes", case, len(puts()), flush=True)


@contextmanager
def check(case, endpoints):
    local, _, peer, second = endpoints
    root = local.root.parent
    homes = [x.root / "home/.ssh" for x in (local, peer)]
    configs = [(p / "config").read_bytes() for p in homes]
    host_files = [x.profile / "hosts.json" for x in (local, peer)]
    before = [f.read_bytes() for f in host_files]
    include = homes[1] / "config.d/agent2ssh.conf"
    if case == "peer-import":
        (root / "m16-team.json").write_text(json.dumps({"hosts": [
            {"name": "import-marker", "host": "192.0.2.20", "port": 22, "user": "test"}]}))
    if case == "peer-limited":
        with (local.profile / "remotes.toml").open("a") as handle:
            handle.write(f'\n[[remotes]]\nalias = "restricted"\nurl = "{peer.url}"\ntoken = "{peer._token}"\n'
                         '[remotes.scope]\nallowed_hosts = ["poc"]\n')
    if case == "trust":
        original = (homes[0] / "known_hosts").read_bytes()
    if case.startswith("auto-"):
        with automatic(root, local, case):
            yield
    elif case == "peer-import":
        def before_confirmation():
            assert [f.read_bytes() for f in host_files] == before
        with observe(root, [("preview", before_confirmation)]):
            yield
        assert [item["host"] for item in peer.request("/hosts") if item["name"] == "import-marker"] == ["192.0.2.20"]
        print("PASS preview was read-only and import updated only the selected service")
    elif case == "peer-prompt":
        with prompts(root, local, peer):
            yield
    elif case == "peer-ssh":
        def cancelled():
            assert not include.exists()
        with observe(root, [("cancelled", cancelled)]):
            yield
        assert include.is_file() and "poc-b" in include.read_text()
        print("PASS only peer include created and original SSH configs preserved")
    elif case == "peer-template":
        definition = peer.profile / "policy.toml"
        original = definition.read_bytes() if definition.exists() else None
        def unchanged():
            assert (definition.read_bytes() if definition.exists() else None) == original
        with observe(root, [("cancelled", unchanged)]):
            yield
        assert definition.is_file() and definition.read_bytes() != original
        assert not (local.profile / "policy.toml").exists()
        print("PASS only peer template applied after confirmation")
    else:
        yield
    assert not (homes[0] / "config.d/agent2ssh.conf").exists()
    assert configs == [(p / "config").read_bytes() for p in homes]
    if case == "trust":
        assert (homes[0] / "known_hosts").read_bytes() == original
    if case == "peer-terminal":
        assert (second.files / "shell-opened").read_text() == "launch\n"
        print("PASS one registered shell for two terminal shortcuts")
    if not case.startswith("auto-"):
        assert host_files[0].read_bytes() == before[0]
    if case != "peer-import":
        assert host_files[1].read_bytes() == before[1]
    assert not local.request("/sessions") and not peer.request("/sessions")
    print("PASS verified profile and service isolation", case, flush=True)


if __name__ == "__main__":
    NAV["main"](suite="phase16", setup=setup, check=check,
                expected_shells={"peer-terminal": ["remote-beta"]})
