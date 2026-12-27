#!/usr/bin/env python3
"""Check registered controls, keys, command routing and WebDAV in isolated macOS windows."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager, closing
import json
from pathlib import Path
import runpy
import secrets
import shutil
import threading
import time

HERE = Path(__file__).resolve().parent
NAVIGATION = runpy.run_path(str(HERE / "phase12-live.py"))
OPERATIONS = runpy.run_path(str(HERE / "m6-remote-operations.py"))


def prepare(case, endpoints):
    local, _, peer, secondary = endpoints
    if case == "keys":
        # Resolve both paths on the peer. The GUI has a different HOME.
        folder = peer.profile / "keys"
        folder.mkdir(mode=0o700, exist_ok=True)
        for suffix in ("", ".pub"):
            shutil.copy2(secondary.root / ("client" + suffix), folder / ("shared-key" + suffix))
        alias = peer.root / "home" / "alias"
        alias.symlink_to(folder / "shared-key")
        other = peer.root / "home" / "shared-key"
        shutil.copy2(peer.root / "client", other)
        config = peer.profile / "hosts.json"
        data = json.loads(config.read_text())
        names = {"poc": str(other), "poc-b": "~/alias", "poc-manual": str(alias)}
        for host in data["hosts"]:
            host["key_path"] = names[host["name"]]
        config.write_text(json.dumps(data))
    if case.startswith("webdav"):
        local.env["AGENT2SSH_AUTO_UNLOCK"] = "0"


@contextmanager
def observe(root, checks):
    """Let the driver wait for backend assertions without exposing daemon tokens to it."""
    done = threading.Event()

    def monitor():
        for name, operation in checks:
            deadline = time.monotonic() + 55
            while not (root / name).is_file():
                if done.wait(0.05):
                    raise AssertionError("Missing GUI checkpoint " + name)
                if time.monotonic() > deadline:
                    raise TimeoutError(name)
            operation()
            print("PASS backend checkpoint", name, flush=True)
            (root / (name + ".verified")).touch()

    with ThreadPoolExecutor(max_workers=1) as pool:
        future = pool.submit(monitor)
        try:
            yield
        finally:
            done.set()
            future.result(timeout=35)


def retained(endpoint):
    return {row["host"] for row in endpoint.request("/connections") if row.get("connected")}


@contextmanager
def control(root, local, peer, secondary):
    local.request("/connections/poc-b/connect", {})
    assert retained(local) == {"poc-b"} and not retained(peer)

    def verify(expected, count):
        assert retained(local) == {"poc-b"}
        assert retained(peer) == ({"poc-b"} if expected else set())
        attempts = (secondary.root / "ssh.log").read_text().count("Accepted publickey")
        assert attempts == count, (attempts, count)
    checks = [
        ("connected", lambda: verify(True, 1)),
        ("cancelled", lambda: verify(True, 1)),
        ("reconnected", lambda: verify(True, 2)),
        ("disconnected", lambda: verify(False, 2)),
    ]
    with observe(root, checks):
        yield
    verify(False, 2)


@contextmanager
def webdav(case, root, local):
    server = runpy.run_path(str(HERE / "pm18-pm23-fixture.py"))["DavServer"]
    with closing(server(user="fixture", password=secrets.token_hex(12))) as dav:
        request = OPERATIONS["request"]
        request(local, "/secrets/unlock", {"intent": "initialize", "password": secrets.token_hex(20)})
        sync_password = secrets.token_hex(20)
        target = {"enabled": True, "url": dav.base_url, "username": dav.user,
                  "password": dav.password, "sync_password": sync_password, "remote_path": "m14.a2s"}
        request(local, "/webdav/config", target, method="PUT")

        def check_puts(count):
            with dav.state.lock:
                assert [path for method, path in dav.state.requests if method == "PUT"] == ["/m14.a2s"] * count

        def change_target():
            check_puts(0)
            request(local, "/webdav/config", {"remote_path": "moved.a2s"}, method="PUT")

        if case == "webdav-changed":
            with observe(root, [("target-change", change_target)]):
                yield
            check_puts(0)
        else:
            try:
                with observe(root, [("cancelled", lambda: check_puts(0))]):
                    yield
            finally:
                with dav.state.lock:
                    print("Observed encrypted backup PUTs", sum(method == "PUT" for method, _ in dav.state.requests))
            check_puts(1)
            blob = dav.object("/m14.a2s")
            assert blob and sync_password.encode() not in blob and b"127.0.0.1" not in blob
        print("PASS WebDAV expected write count and target", case, flush=True)


@contextmanager
def existing_session(root, peer, persistent):
    request = OPERATIONS["request"]
    base = "/sessions" if persistent else "/resident-sessions"
    created = peer.request(base, {"host": "poc" if persistent else "local"})
    sid = created["id"]
    target = base + "/" + sid
    try:
        (root / "session-id").write_text(sid)
        if persistent:
            peer.request(target + "/write", {"input": "printf 'READ-%s\\n' M14\n"})
            OPERATIONS["poll"](lambda: (peer.files / "shell-opened").exists(), bool, "fixture shell ready")
        yield
        assert any(row["id"] == sid for row in peer.request(base))
        if persistent:
            output = peer.request(target + "/read?timeout_ms=1500")
            assert "READ-M14" in output["output"]
            print("PASS locating the persistent session left its output available to the caller")
        else:
            assert not peer.request(target)["dead"]
            print("PASS locating a resident shell left it running")
    finally:
        request(peer, target, method="DELETE")


@contextmanager
def check(case, endpoints):
    local, _, peer, secondary = endpoints
    root = local.root.parent
    if case == "scope":
        with (local.profile / "remotes.toml").open("a") as handle:
            handle.write(f'\n[[remotes]]\nalias = "restricted"\nurl = "{peer.url}"\ntoken = "{peer._token}"\n'
                         '[remotes.scope]\nallowed_hosts = ["poc"]\n')
    if case.startswith("playbook"):
        peer.request("/playbooks", {"name": "Review M14", "description": "M14 isolated", "steps": ["echo UNEXPECTED >> events"]})
    configs = [(e.profile / "hosts.json").read_bytes() for e in (local, peer)]
    if case == "control":
        with control(root, local, peer, secondary):
            yield
    elif case in ("session-read", "resident-close"):
        with existing_session(root, peer, case == "session-read"):
            yield
    elif case.startswith("webdav"):
        with webdav(case, root, local):
            yield
    else:
        yield
    assert not local.request("/sessions") and not peer.request("/sessions")
    assert not local.request("/resident-sessions") and not peer.request("/resident-sessions")
    if case == "ping-form":
        assert all("Accepted publickey" not in (item.root / "ssh.log").read_text() for item in endpoints)
    if case == "keys":
        assert (peer.profile / "keys" / "shared-key").is_file()
    if not case.startswith("webdav"):
        assert configs == [(e.profile / "hosts.json").read_bytes() for e in (local, peer)]
    if case.startswith("playbook"):
        assert not peer.request("/playbooks/runs")["runs"]
    print("PASS no persistent or resident sessions", case, flush=True)


if __name__ == "__main__":
    NAVIGATION["main"](suite="phase14", setup=prepare, check=check)
