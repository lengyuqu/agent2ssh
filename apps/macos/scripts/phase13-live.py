#!/usr/bin/env python3
"""Real native host references and remote palette using disposable SSH services."""
from contextlib import ExitStack, contextmanager
from concurrent.futures import ThreadPoolExecutor
from uuid import uuid4
import time
import json
from pathlib import Path
import runpy
import shutil

FIXTURE = runpy.run_path(str(Path(__file__).resolve().with_name("phase12-live.py")))


APPROVAL = runpy.run_path(str(Path(__file__).with_name("m11-01-live.py")))


def setup(case, endpoints):
    local, beta, peer, remote_beta = endpoints
    if case == "tabs":
        for item in endpoints:
            script = item.root / "fixture-shell"
            script.write_text(script.read_text().replace("touch shell-opened", "echo launch >> shell-opened"))
    if case == "approval":
        APPROVAL["setup"](peer)
    for owner, other in [(local, beta), (peer, remote_beta)]:
        config = owner.profile / "hosts.json"
        hosts = json.loads(config.read_text())
        if "proxy" in case:
            proxy = hosts["proxies"][0]
            hosts["proxies"].append(proxy | {"id": "different", "port": 9912})
            hosts["hosts"][0]["proxy_id"] = "different"
            hosts["hosts"][1]["proxy_id"] = proxy["id"]
            for n in range(1, 7):
                hosts["hosts"].append(hosts["hosts"][1] | {"name": f"z{n}"})
        if "key" in case:
            keys = owner.profile / "keys"
            keys.mkdir(mode=0o700, exist_ok=True)
            for suffix in ["", ".pub"]:
                shutil.copy2(other.root / ("client" + suffix), keys / ("fixture-key" + suffix))
            hosts["hosts"][1]["key_path"] = str(keys / "fixture-key")
        config.write_text(json.dumps(hosts))


@contextmanager
def check(case, endpoints):
    local, _, peer, _ = endpoints
    root = local.root.parent
    service = peer if case.startswith("remote-") else local
    if "tunnel" in case:
        for host, port in [("poc", 8123), ("poc-b", 8123), ("poc-b", 8124)]:
            service.request("/forwards", {"host": host, "direction": "local", "bind_port": 0,
                                          "target_host": "127.0.0.1", "target_port": port})
        rows = service.request("/forwards")
        assert len(rows) == 3
        (root / "rules.json").write_text(json.dumps(rows))
    if case == "scope":
        with (local.profile / "remotes.toml").open("a") as file:
            file.write(f'\n[[remotes]]\nalias = "scoped"\nurl = "{peer.url}"\ntoken = "{peer._token}"\n'
                       '[remotes.scope]\nallowed_hosts = ["poc"]\n')
    if case == "task":
        task = peer.request("/tasks", {"host": "poc", "command": "echo PHASE13-PEER",
                                      "request_id": str(uuid4())})
        (root / "task-id").write_text(task["task_id"])
    if case in ("state", "transition", "offline"):
        local.request("/connections/poc/connect", {})
        peer.request("/connections/poc-b/connect", {})
        assert {row["host"] for row in peer.request("/connections") if row["connected"]} == {"poc-b"}
        assert {row["host"] for row in local.request("/connections") if row["connected"]} == {"poc"}
    if case == "snippet":
        peer.request("/snippets", {"name": "fetch-demo", "command": "echo SHOULD_NOT_RUN >> events"})
    before = [service.request("/forwards") for service in (local, peer)]
    configs = [(endpoint.profile / "hosts.json").read_bytes() for endpoint in (local, peer)]
    if case == "offline":
        relay_factory = runpy.run_path(str(Path(__file__).with_name("m8-05-live.py")))["start_relay"]
        with ExitStack() as stack:
            relay = relay_factory(stack, int(peer.addr.rsplit(":", 1)[1]),
                                  silence_file=root / "pause-http")
            registry = local.profile / "remotes.toml"
            relay_url = f"http://127.0.0.1:{relay.server_address[1]}"
            registry.write_text(registry.read_text().replace(peer.url, relay_url))
            yield
            assert relay.counters()["discarded_bytes"] > 0
            print("PASS actual loopback packets discarded and original service restored")
    elif case == "transition":
        def change():
            deadline = time.monotonic() + 26
            while not (root / "read-status").exists():
                if time.monotonic() > deadline:
                    raise RuntimeError("GUI did not read the initial connection state")
                time.sleep(0.1)
            peer.request("/connections/poc-b/disconnect", {})
            peer.request("/connections/poc/connect", {})
        with ThreadPoolExecutor(max_workers=1) as pool:
            update = pool.submit(change)
            yield
            update.result()
    elif case == "approval":
        with ThreadPoolExecutor(max_workers=1) as pool:
            row, future, read = APPROVAL["queue"](pool, peer, "M11_UNTOUCHED")
            (root / "approval-id").write_text(row["id"])
            try:
                yield
                assert read()["status"] == "pending" and not future.done()
            finally:
                if read()["status"] == "pending":
                    APPROVAL["post"](peer, "/approvals/" + row["id"] + "/reject", {})
    else:
        yield
    if case == "tabs":
        assert [(item.files / "shell-opened").read_text() for item in (peer, endpoints[3])] == ["launch\n"] * 2
        print("PASS each of the two remote shells launched once")
    if case == "task":
        assert len(peer.request("/tasks")["tasks"]) == 1
        assert not local.request("/tasks")["tasks"]
    if case.endswith("-batch"):
        states = {row["id"]: row["state"] for row in service.request("/forwards/stats")}
        assert len(states) == 3
        for row in rows:
            assert states[row["id"]] == ("active" if row["host"] == "poc" else "stopped"), states
        print("PASS batch stopped exactly the two visible listeners")
    assert before == [service.request("/forwards") for service in (local, peer)]
    assert configs == [(endpoint.profile / "hosts.json").read_bytes() for endpoint in (local, peer)]
    print("PASS unchanged host configuration and tunnel rules", case, flush=True)


if __name__ == "__main__":
    FIXTURE["main"](suite="phase13", setup=setup, check=check)
