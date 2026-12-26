#!/usr/bin/env python3
"""Verify admin-only remote edits with synthetic credentials and disposable loopback services."""
import argparse
import json
import runpy
import secrets
import subprocess
import tempfile
from contextlib import ExitStack
from pathlib import Path

ops = runpy.run_path(str(Path(__file__).with_name("m6-remote-operations.py")))
Endpoint, bind, request = ops["FIXTURE"]["Endpoint"], ops["bind"], ops["request"]


def run(helpers):
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="m8-private-") as temp, ExitStack() as stack:
        peer = Endpoint(stack, helpers, Path(temp), "peer")
        local = Endpoint(stack, helpers, Path(temp), "local")
        local.register(peer)
        seed = secrets.token_hex(16)
        peer.env["AGENT2SSH_SECRETS_BACKEND"] = "encrypted"
        subprocess.run([helpers / "agent2ssh", "secrets", "set-password"], env=peer.env,
                       input=(seed+"\n").encode(), stdout=peer.log, stderr=peer.log, check=True, timeout=20)
        peer.env["AGENT2SSH_MASTER_PASSWORD"] = seed
        peer.start()
        local.start()
        binding, prefix = bind(local)
        assert binding["private_management"]
        local_data = (local.profile / "hosts.json").read_bytes()
        marker = secrets.token_hex(24)
        def checked(path, body=None, **kwargs):
            result = request(local, prefix + path, body, **kwargs)
            assert marker not in json.dumps(result)
            return result

        host = {"name":"managed-probe","host":"127.0.0.1","port":peer.ssh_port}
        created = checked("/protected/hosts", {"intent":"create","host":host | {"password":marker}}, method="PUT")
        proxy = {"id":"m8-proxy","name":"Fixture","protocol":"http","host":"127.0.0.1","port":3128}
        checked("/protected/proxies", proxy | {"password":marker})
        checked("/proxies")
        checked("/hosts")
        raw = (peer.profile / "hosts.json").read_text()
        assert marker not in raw and raw.count("$agent2ssh-secret$") >= 2
        assert (peer.profile / "secrets.enc").exists()
        checked("/protected/hosts", {"intent":"update","original_name":created["name"],"expected":created,
                                     "host":created | {"password":"","passphrase":marker}}, method="PUT")
        checked("/protected/proxies",proxy | {"password":""})
        assert marker not in (peer.profile / "hosts.json").read_text()
        print("PASS peer-only host and proxy replacements and clears, no secrets in responses or profiles")

        name = "m8-test"
        public = checked("/keys/generate",{"name":name,"algorithm":"ed25519"})
        assert public["public_key"].startswith("ssh-ed25519 ") and "PRIVATE KEY" not in str(public)
        assert Path(public["private_path"]).is_relative_to(peer.profile)
        imported = checked("/keys/import", {"source_path":str(peer.root / "client"),"name":"m8-copy"})
        assert imported["name"]=="m8-copy"
        assert {key["name"] for key in checked("/keys")} >= {name,"m8-copy"}
        assert not request(local,"/keys")
        for key in (name,"m8-copy"):
            assert checked("/keys/by-name/"+key, method="DELETE")["removed"]
        assert not checked("/keys") and (peer.root/"client").exists()
        assert local_data == (local.profile / "hosts.json").read_bytes()
        assert not local.markers() and not peer.markers()
        print("PASS managed key generation, remote-path import, listing and cleanup isolated to peer")


if __name__ == "__main__":
    parser=argparse.ArgumentParser()
    source=parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--helpers",type=Path)
    source.add_argument("--app",type=Path)
    args=parser.parse_args()
    run((args.helpers or args.app / "Contents/Helpers").resolve())
