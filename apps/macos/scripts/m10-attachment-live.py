#!/usr/bin/env python3
"""Drive the independent SFTP attachment through a bound pair of isolated daemons."""
import argparse
import base64
from contextlib import closing
import hashlib
import json
from pathlib import Path
import runpy
import time
import uuid
import websocket

here = Path(__file__).parent
pair = runpy.run_path(str(here / "m7-02-live.py"))
Streams = runpy.run_path(str(here / "m6-remote-files.py"))["Streams"]


def exercise(helpers):
    with pair["isolated_pair"](helpers) as (local, peer):
        marker = peer.files / "shell-opened"
        wrapper = peer.root / "fixture-shell"
        wrapper.write_text(wrapper.read_text().replace("echo PTY-peer", "touch shell-opened; echo PTY-peer"))
        bound, prefix = pair["bind"](local)
        assert {"sftp.browser.attach", "sftp.terminal.client_directory"}.issubset(bound["file_extensions"])
        routes = {item["host"]: {k: item[k] for k in ("profiles", "proxies")} for item in bound["routes"]}

        def connect(alias):
            return websocket.create_connection(
                "ws://" + local.addr + prefix + "/sftp-attachment?host=poc",
                suppress_origin=True, timeout=12,
                header={"Authorization": "Bearer " + local._token,
                        "X-Agent2SSH-Terminal-Route": base64.b64encode(json.dumps(routes[alias]).encode()).decode()})
        try:
            connect("other-ssh").close()
        except websocket.WebSocketBadStatusException as exc:
            assert exc.status_code == 409
        else:
            raise AssertionError("unexpected attachment on a changed host route")

        with closing(connect("poc")) as socket:
            ready = json.loads(socket.recv())
            assert ready["type"] == "files" and ready["host"] == "poc" and ready["host_key"], ready
            route = prefix + "/sftp/terminal/" + ready["id"]
            remote = peer.files / "sample.sql"
            listing = {"operation": "list", "path": str(peer.files)}
            local.request(route + "?host=other-ssh", listing, status=410)
            assert any(row["name"] == remote.name for row in local.request(route+"?host=poc", listing)["entries"])
            seal = local.request(route+"?host=poc", {"operation":"directory_fingerprint", "path": str(remote)})["sha256"]
            assert seal == hashlib.sha256(remote.read_bytes()).hexdigest()
            data = b"M10-stream-content"
            streams = Streams(local, route, routes["poc"])
            def begin(identifier, sha, status=200):
                return streams.post(identifier, "begin", status, direction="upload", path=str(remote),
                                    size=len(data), replace=True, expected_route=routes["poc"],
                                    directory_plan={"overwrite_hash":sha})
            remote.write_bytes(b"newer destination")
            begin(str(uuid.uuid4()), seal, 400)
            assert remote.read_bytes() == b"newer destination"
            assert not list(peer.files.glob(".agent2ssh-client-*.part"))
            upload = str(uuid.uuid4())
            begin(upload, hashlib.sha256(remote.read_bytes()).hexdigest())
            streams.chunk(upload, data, 0)
            streams.post(upload, "finish", sha256=hashlib.sha256(data).hexdigest())
            assert remote.read_bytes() == data
            download = str(uuid.uuid4())
            streams.post(download, "begin", direction="download", path=str(remote), replace=False,
                         expected_route=routes["poc"], directory_plan={})
            page = streams.post(download, "download_chunk", offset=0)
            assert base64.b64decode(page["content_base64"]) == data
            streams.post(download, "finish", sha256=hashlib.sha256(data).hexdigest())
        time.sleep(.35)
        local.request(route+"?host=poc", listing, status=410)
        assert not marker.exists() and not peer.markers()
        print("PASS two daemons, dedicated file attachment, route mismatch, stale overwrite, upload and download, no PTY, close")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--helpers", type=Path)
    args = parser.parse_args()
    exercise((args.helpers or args.app / "Contents/Helpers").resolve())
