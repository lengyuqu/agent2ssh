#!/usr/bin/env python3
"""Run M7-05 through the Swift client and two bundled daemons on loopback."""

import argparse
from contextlib import contextmanager
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import runpy
import socket
import subprocess
import threading


HERE = Path(__file__).resolve().parent
FIXTURE = runpy.run_path(str(HERE / "m5-remote-workflow.py"))
OPERATIONS = runpy.run_path(str(HERE / "m6-remote-operations.py"))


def seed(endpoint):
    # Only the two test hosts participate. They have the same aliases on both services.
    group = endpoint.request("/host-groups", {"id": "qa", "name": "QA"})
    assert group["id"] == "qa"
    path = endpoint.profile / "hosts.json"
    document = json.loads(path.read_text())
    for host in document["hosts"]:
        if host["name"] in ("poc", "poc-b"):
            host["group"] = "qa"
    path.write_text(json.dumps(document))
    assert {host["name"] for host in endpoint.request("/hosts") if host["group"] == "qa"} == {"poc", "poc-b"}
    endpoint.request("/snippets", {
        "name": "M7 shared snippet",
        "command": "echo {{marker}} >> events; mkdir won",
        "params": [{"name": "marker", "default": endpoint.label + "-default", "required": True}],
    })


def file_properties(local, peer, prefix, binding):
    file_name = "service.txt"
    local_file = local.files / file_name
    peer_file = peer.files / file_name
    result = local.request("/sftp/metadata", {"host": "poc", "path": str(local_file)})
    assert result["name"] == file_name and result["size"] == local_file.stat().st_size
    socket = local.terminal(prefix)
    try:
        hello = json.loads(socket.recv())
        assert hello["type"] == "connected"
        route = next(row for row in binding["routes"] if row["host"] == "poc")
        path = f"{prefix}/sftp/terminal/{hello['terminal_id']}/advanced?host=poc"
        response = local.request(path, {
            "operation": "stat", "paths": [str(peer_file)],
            "expected_route": {key: route[key] for key in ("profiles", "proxies")},
        })
        entry, = response["entries"]
        assert entry["metadata"]["path"] == str(peer_file)
        assert entry["target"]["size"] == peer_file.stat().st_size
        assert not local.markers() and not peer.markers()
    finally:
        socket.close(timeout=1)
    print("PASS exact local and remote file metadata", flush=True)



@contextmanager
def drop_reply_for_one_snippet(local, peer):
    """Forward to the real peer, then discard one successful execution receipt."""
    forwarded = []

    class Forwarder(BaseHTTPRequestHandler):
        def log_message(self, _format, *_args):
            pass

        def relay(self):
            length = int(self.headers.get("Content-Length", "0"))
            body = self.rfile.read(length) if length else None
            headers = {key: value for key, value in self.headers.items()
                       if key.lower() not in {"host", "connection"}}
            upstream = http.client.HTTPConnection(peer.addr, timeout=20)
            try:
                upstream.request(self.command, self.path, body=body, headers=headers)
                response = upstream.getresponse()
                data = response.read()
                request = json.loads(body) if self.path == "/snippets/run" and body else None
                if request and request.get("name") == "M7 lost receipt" and not request.get("preview"):
                    assert response.status == 200, data
                    forwarded.append(response.status)
                    self.close_connection = True
                    self.connection.shutdown(socket.SHUT_RDWR)
                    return
                self.send_response(response.status)
                self.send_header("Content-Length", str(len(data)))
                if response.getheader("Content-Type"):
                    self.send_header("Content-Type", response.getheader("Content-Type"))
                self.end_headers()
                self.wfile.write(data)
            finally:
                upstream.close()

        do_GET = relay
        do_POST = relay

    with ThreadingHTTPServer(("127.0.0.1", 0), Forwarder) as server:
        with (local.profile / "remotes.toml").open("a") as out:
            out.write(f'\n[[remotes]]\nalias = "qa-lost"\n'
                      f'url = "http://127.0.0.1:{server.server_port}"\ntoken = "{peer._token}"\n')
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield forwarded
        finally:
            server.shutdown()
            thread.join()

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--scratch-path", type=Path,
                        help="SwiftPM build directory, if different from apps/macos/.build")
    args = parser.parse_args()
    helpers = args.app.resolve() / "Contents/Helpers"
    for helper in ("agent2ssh", "agent2ssh-daemon"):
        if not (helpers / helper).is_file():
            parser.error(f"Missing bundled helper: {helpers / helper}")
    with FIXTURE["isolated_pair"](helpers) as (local, peer):
        seed(local)
        seed(peer)
        peer.request("/snippets", {
            "name": "M7 lost receipt", "command": "echo lost-once >> lost-events",
        })
        with drop_reply_for_one_snippet(local, peer) as forwarded:
            binding, prefix = OPERATIONS["bind"](local)
            assert binding["files"] and binding["non_file"]
            file_properties(local, peer, prefix, binding)
            registry = prefix.split("/")[3]
            command = [
                "swift", "test", "--package-path", str(HERE.parent),
                "--disable-automatic-resolution", "--jobs", "3", "--filter", "M705SnippetLiveTests",
            ]
            if args.scratch_path:
                command.extend(["--scratch-path", str(args.scratch_path)])
            subprocess.run(command, check=True, timeout=480, env=local.env | {
                "AGENT2SSH_M705_ROOT": str(local.root.parent),
                "AGENT2SSH_M705_REGISTRY": registry,
            })
            assert forwarded == [200]
        assert (peer.files / "lost-events").read_text().splitlines() == ["lost-once"]
        assert not (local.files / "lost-events").exists()
        print("PASS genuinely lost remote reply produced one SSH side effect and no resend", flush=True)
        assert local.markers() == ["local-override"] * 3
        assert peer.markers() == ["peer-override"] * 3
        print("PASS isolated final execution counts local=3 peer=3", flush=True)


if __name__ == "__main__":
    main()
