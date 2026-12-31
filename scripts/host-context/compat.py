#!/usr/bin/env python3
"""HM-14. Check the shipped helpers in both directions against the pre-HM baseline."""

import argparse
from contextlib import closing
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
from uuid import uuid4

from live import CAPS, HOST, MCP_SOURCES, TIMEOUT, TOOLS, Mcp, Service, child_env


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def helpers(directory):
    suffix = ".exe" if os.name == "nt" else ""
    files = {name: directory.resolve() / (name + suffix)
             for name in ("agent2ssh", "agent2ssh-daemon", "agent2ssh-mcp")}
    for path in files.values():
        if not path.is_file():
            raise FileNotFoundError(path)
    return files


def hashes(files):
    result = {}
    for name, path in files.items():
        digest = hashlib.sha256()
        with path.open("rb") as f:
            for chunk in iter(lambda: f.read(1024 * 1024), b""):
                digest.update(chunk)
        result[name] = digest.hexdigest()
    return result


def check_rows(rows):
    require(len(rows) == 1 and rows[0]["name"] == HOST, "host listing changed")
    for field in ("profile", "memory", "profile_error", "memory_error", "_host_context"):
        require(field not in rows[0], f"unexpected legacy list field {field}")


def exercise(directory, server, client, *, candidate_service):
    service = Service(server["agent2ssh-daemon"], directory)
    try:
        service.start()
        expected = CAPS if candidate_service else set()
        require(set(service.health["capabilities"]) & CAPS == expected, "wrong service capabilities")
        service.put_host({"name": HOST, "user": "fixture", "host": "192.0.2.9"})
        if candidate_service:
            info = service.call("/host-context/get", {"host": HOST})
            service.call("/host-context/memory/write", {
                "host": HOST, "binding": info["binding"], "scope": "connection",
                "action": "create", "title": "fixture", "body": uuid4().hex, "request_id": "note",
            })

        def cli(*args):
            return subprocess.run([client["agent2ssh"], *args, "--json"], capture_output=True,
                                  text=True, encoding="utf-8", timeout=TIMEOUT,
                                  env=child_env(directory, service.port))

        listing = cli("host", "list")
        listing.check_returncode()
        check_rows(json.loads(listing.stdout))
        if not candidate_service:
            info = cli("host", "info", HOST)
            require(info.returncode != 0 and "unsupported" in info.stdout + info.stderr,
                    "new CLI did not signal unsupported on legacy daemon")

        catalogs = {}
        for profile in (None, "all"):
            with closing(Mcp(client["agent2ssh-mcp"], directory, service.port,
                             source=MCP_SOURCES[0], catalog=profile)) as mcp:
                check_rows(mcp.call("ssh_list_hosts", {})["result"])
                if not candidate_service:
                    failure = mcp.call("host_info", {"host": HOST})
                    require(failure["error"]["code"] == "unsupported", "legacy daemon fallback")
                listed = [row["name"] for row in mcp.exchange("tools/list", {})["tools"]]
                require(len(set(listed)) == len(listed), "duplicate tool name")
                catalogs[profile or "core"] = set(listed)
        if candidate_service:
            current = service.call("/host-context/get", {"host": HOST})
            require(current["binding"] == info["binding"] and current["memory"]["count"] == 1,
                    "legacy client changed association or lost memory")
        else:
            require(not (directory / "host_context").exists(), "client migrated legacy storage")
        return catalogs
    finally:
        service.stop()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--helpers", type=Path, required=True)
    parser.add_argument("--baseline-helpers", type=Path, required=True)
    args = parser.parse_args()
    new, old = helpers(args.helpers), helpers(args.baseline_helpers)
    fingerprints = {"candidate": hashes(new), "baseline": hashes(old)}
    with tempfile.TemporaryDirectory(prefix="a2s-hm14-") as root:
        before = exercise(Path(root) / "new-service", new, old, candidate_service=True)
        after = exercise(Path(root) / "old-service", old, new, candidate_service=False)
    require(len(before["core"]) == 36 and before["core"] == after["core"], "core tool set drift")
    require(len(before["all"]) == 98 and len(after["all"]) == 104 and
            before["all"] | set(TOOLS.values()) == after["all"], "full catalog drift")
    require(fingerprints == {"candidate": hashes(new), "baseline": hashes(old)},
            "helper changed during test")
    print(json.dumps({"sha256": fingerprints, "core": len(after["core"]),
                      "added": sorted(after["all"] - before["all"]),
                      "full": len(after["all"]), "legacy_interop": "both_directions"}, indent=2))


if __name__ == "__main__":
    main()
