#!/usr/bin/env python3
"""Real native windows against private daemons, SSH endpoints and loopback WebDAV."""
from contextlib import closing, contextmanager
from urllib.request import Request
from uuid import uuid4
import json
import time
from pathlib import Path
import runpy

M14 = runpy.run_path(str(Path(__file__).with_name("phase14-live.py")))
NAVIGATION = M14["NAVIGATION"]
SHELLS = {
    "tab-order": ["local", "beta"],
    "peer-tab-order": ["peer", "remote-beta"],
    "mcp-usage": ["peer"],
    "peer-batch": ["remote-beta"],
    "peer-download": ["remote-beta"],
    "peer-upload": ["remote-beta"],
}


def setup(case, endpoints):
    local, beta, peer, second = endpoints
    if case.startswith("peer-dav"):
        peer.env["AGENT2SSH_AUTO_UNLOCK"] = "0"
    for item in endpoints:
        script = item.root / "fixture-shell"
        script.write_text(script.read_text().replace("touch shell-opened", "echo launch >> shell-opened"))
    source = peer.profile / "hosts.json"
    config = json.loads(source.read_text())
    config["hosts"][1].update(env="lab", role="worker", owner="fixture")
    if case == "peer-topology-proxy":
        config["hosts"][1]["proxy_id"] = "fixture-proxy"
    source.write_text(json.dumps(config))


@contextmanager
def peer_dataset(root, peer, changed):
    """The peer owns its target. The registered client may only preview it."""
    server = runpy.run_path(str(Path(__file__).with_name("pm18-pm23-fixture.py")))["DavServer"]
    with closing(server()) as dav:
        peer.request("/secrets/unlock", {"intent": "initialize", "password": uuid4().hex})
        instance = peer.request("/health")["instance_id"]

        def configure(collection):
            head = f"dataset-v2/{collection}/head.a2ssh-v2"
            body = dict(enabled=True, url=dav.base_url, username=dav.user, password=dav.password,
                        sync_password=uuid4().hex, remote_path=head)
            request = Request(peer.url + "/webdav/v2/config", method="PUT", data=json.dumps(body).encode(),
                              headers={"Content-Type": "application/json", "Authorization": f"Bearer {peer._token}",
                                       "X-Agent2SSH-Workflow-Instance": instance})
            with peer.opener.open(request, timeout=20) as response:
                assert json.load(response)["expected_target"]["remote_path"] == head

        configure("preview")
        checks = [("target-change", lambda: configure("changed"))] if changed else []
        with M14["observe"](root, checks):
            yield
        with dav.state.lock:
            assert any(method == "GET" and "preview/" in path for method, path in dav.state.requests)
            assert not dav.state.objects, "cancelled or stale preview published data"


@contextmanager
def check(case, endpoints):
    local, _, peer, second = endpoints
    root = local.root.parent
    if case in ("peer-upload", "peer-download", "peer-batch"):
        client = local.root / "home/exchange"
        server = second.files / "exchange"
        client.mkdir()
        server.mkdir()
        source, destination = (client, server) if case == "peer-upload" else (server, client)
        expected = {"first.bin": local.payload * 173, "second.bin": second.payload * 249}
        for name, data in expected.items():
            (source / name).write_bytes(data)

        def unchanged():
            assert not list(destination.iterdir()), "Preview wrote to disk"

        def copied():
            for _ in range(130):
                if all((destination / name).is_file() and (destination / name).read_bytes() == data
                       for name, data in expected.items()):
                    assert set(path.name for path in destination.iterdir()) == expected.keys()
                    print("PASS two distinct multi-chunk files matched byte for byte", case, flush=True)
                    return
                time.sleep(0.1)
            raise AssertionError("Copy did not reach the selected endpoint")
    if case == "mcp-monitor":
        (root / "selected-pid").write_text(str(peer.process.pid))
    if case == "peer-topology-tunnel":
        peer.request("/forwards", {"host": "poc", "direction": "local", "bind_port": 0,
                                    "target_host": "127.0.0.1", "target_port": 8222})
    if case == "peer-scope":
        with (local.profile / "remotes.toml").open("a") as handle:
            handle.write(f'\n[[remotes]]\nalias = "restricted"\nurl = "{peer.url}"\ntoken = "{peer._token}"\n'
                         '[remotes.scope]\nallowed_hosts = ["poc"]\n')
    before = [(item.profile / "hosts.json").read_bytes() for item in (local, peer)]
    if case == "mcp-usage":
        with M14["existing_session"](root, peer, True):
            yield
        # The persistent session was intentionally opened by the fixture.
        assert not local.request("/sessions")
    elif case in ("peer-upload", "peer-download"):
        with M14["observe"](root, [("preview", unchanged), ("copied", copied)]):
            yield
    elif case == "peer-batch":
        yield
        unchanged()
    elif case == "peer-events":
        def send_events():
            local.request("/gate/pause", {"reason": "broker-only"})
            peer.request("/gate/pause", {"reason": "selected-only"})
        with M14["observe"](root, [("listening", send_events)]):
            yield
    elif case.startswith("peer-dav"):
        with peer_dataset(root, peer, case == "peer-dav-changed"):
            yield
    else:
        yield
    if case.startswith("mcp-"):
        assert not M14["retained"](local) and not M14["retained"](peer)
        for endpoint in (local, peer):
            assert not endpoint.request("/forwards") and not endpoint.request("/playbooks/runs")["runs"]
        print("PASS shortcuts launched no connections, forwards or playbooks", case, flush=True)
    assert before == [(item.profile / "hosts.json").read_bytes() for item in (local, peer)]
    for item in endpoints:
        if item.label in SHELLS.get(case, []):
            assert (item.files / "shell-opened").read_text() == "launch\n", item.label
    for item in (local, peer):
        assert not item.request("/sessions") and not item.request("/resident-sessions")
    print("PASS verified configuration, shell counts and session isolation", case, flush=True)


if __name__ == "__main__":
    NAVIGATION["main"](suite="phase15", setup=setup, check=check, expected_shells=SHELLS)
