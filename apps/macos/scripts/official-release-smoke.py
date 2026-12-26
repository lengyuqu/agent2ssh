#!/usr/bin/env python3
"""Offline ZIP, manifest, signing-class and rollback smoke using a copied ad hoc app."""

import argparse
from contextlib import ExitStack
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import shutil
import stat
import subprocess
import sys
import tempfile

import smoke


SCRIPT = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("native_update_fixture", SCRIPT / "native-update-fixture.py")
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)


def run(*args, failure=False):
    result = subprocess.run(args, capture_output=True, text=True, timeout=60)
    if (result.returncode != 0) != failure:
        raise RuntimeError(result.stderr or result.stdout)
    return result.stdout


def metadata(app):
    return plistlib.loads((app / "Contents/Info.plist").read_bytes())


def rollback_with_running_helpers(installed, backup, tool, root, hashes):
    root.mkdir(mode=0o700)
    profile = root / "profile"
    with smoke.reserve_port() as port:
        address = f"127.0.0.1:{port.getsockname()[1]}"
    env = smoke.fixture_environment(root, profile, address)
    base_url = f"http://{address}"
    helpers = installed / fixture.HELPERS

    with ExitStack() as stack:
        log = stack.enter_context((root / "sidecars.log").open("w"))
        daemon = subprocess.Popen([helpers / "agent2ssh-daemon"], env=env, stdout=log, stderr=log)
        stack.callback(smoke.release, daemon)
        fixture.wait(lambda: smoke.fixture_daemon(base_url, profile) == daemon.pid)
        assert fixture.path_of(daemon.pid) == str(helpers / "agent2ssh-daemon")
        mcp = subprocess.Popen([helpers / "agent2ssh-mcp"], env=env, stdin=subprocess.PIPE,
                               stdout=subprocess.PIPE, stderr=log, text=True)
        stack.callback(smoke.release, mcp)
        fixture.mcp_version(mcp)
        assert fixture.path_of(mcp.pid) == str(helpers / "agent2ssh-mcp")

        flags = backup.stat().st_flags
        os.chflags(backup, flags | stat.UF_IMMUTABLE)
        try:
            run(tool, "restore", installed, backup, failure=True)
        finally:
            os.chflags(backup, flags)
        assert fixture.verify(installed) == hashes[2]
        assert fixture.verify(backup) == hashes[1]
        assert metadata(installed)["CFBundleVersion"] == "2"
        assert metadata(backup)["CFBundleVersion"] == "1"

        run(tool, "restore", installed, backup)
        assert fixture.verify(installed) == hashes[1]
        assert fixture.verify(backup) == hashes[2]
        assert metadata(installed)["CFBundleVersion"] == "1"
        assert metadata(backup)["CFBundleVersion"] == "2"
        assert smoke.fixture_daemon(base_url, profile) == daemon.pid
        assert mcp.poll() is None and fixture.mcp_request(mcp, 2, "ping") == {}
        cli = subprocess.run([helpers / "agent2ssh", "daemon", "status", "--json"], env=env,
                             check=True, capture_output=True, text=True, timeout=10)
        assert json.loads(cli.stdout)
        print(f"PASS failed exchange preserved both bundles, rollback exchanged both, daemon {daemon.pid} and MCP {mcp.pid} survived.")


def check_preflight(tool, root, key, good_public, wrong_public):
    flags = [
        "--feed-url", "https://developer.apple.com/fixture/native-update.json",
        "--public-key-file", root / "publisher.pub", "--team-id", "TESTTEAM01",
        "--build", "2", "--previous-build", "1",
        "--update-private-key", key, "--update-tool", tool, "--notes", root / "notes",
        "--output", root / "production-release",
    ]
    script = SCRIPT / "official-release.py"
    public = root / "publisher.pub"
    for value in (good_public, wrong_public):
        public.write_text(value + "\n")
        result = subprocess.run([sys.executable, "-B", script, "preflight", *flags],
                                capture_output=True, text=True, timeout=30)
        assert result.returncode == 2, result.stderr
        assert "Developer ID Application certificate fingerprint" in result.stderr
        assert "existing notarytool Keychain profile name" in result.stderr
        assert ("private signing key could not be matched" in result.stderr) == (value == wrong_public)
    result = subprocess.run([sys.executable, "-B", script, "release",
                             "--confirm-notary-submission", *flags],
                            capture_output=True, text=True, timeout=30)
    assert result.returncode == 2 and "Developer ID Application certificate fingerprint" in result.stderr
    assert not (root / "production-release").exists()
    print("PASS preflight detected missing production inputs and mismatched update keys; confirmed release rejected before creating output.")


def run_offline(app, tool, root):
    for name in ("home", "profile", "temp"):
        (root / name).mkdir(mode=0o700)
    os.environ.update(HOME=str(root / "home"), CFFIXED_USER_HOME=str(root / "home"),
                      AGENT2SSH_CONFIG_DIR=str(root / "profile"), TMPDIR=str(root / "temp"))
    source = root / "source"
    source.mkdir()
    key = root / "secret"
    # The fixture will never start its server or launch an app. Its URL is signed
    # inside the test copy and uses a loopback port only.
    hashes = fixture.prepare(app, tool, source, 38427, key)
    old = source / "N1" / fixture.NAME
    new = source / "N2" / fixture.NAME
    for build in (1, 2):
        archive = source / f"Agent2SSH-Native-arm64-{build}.zip"
        manifest = source / f"build-{build}.json"
        run(tool, "verify", archive, manifest)
    archive = source / "Agent2SSH-Native-arm64-2.zip"
    run(tool, "verify", archive, source / "build-1.json", failure=True)
    bad_manifest = root / "invalid-signature.json"
    signed = json.loads((source / "build-2.json").read_text())
    signature = signed["signature"]
    signed["signature"] = ("B" if signature.startswith("A") else "A") + signature[1:]
    bad_manifest.write_text(json.dumps(signed))
    run(tool, "verify", archive, bad_manifest, failure=True)
    corrupt = root / archive.name
    shutil.copyfile(archive, corrupt)
    with corrupt.open("ab") as stream:
        stream.write(b"mismatched-complete-archive")
    run(tool, "verify", corrupt, source / "build-2.json", failure=True)

    # Tests only: a valid URL shape without network I/O, unique ephemeral user
    # signing key, and a copied app that still has only an ad hoc signature.
    candidate = root / fixture.NAME
    shutil.copytree(new, candidate, symlinks=True)
    provisional = metadata(candidate)
    provisional.update(CFBundleIdentifier="org.agent2ssh.native-poc",
                       NativeUpdateFeed="https://developer.apple.com/fixture/native-update.json")
    (candidate / "Contents/Info.plist").write_bytes(plistlib.dumps(provisional))
    run("/usr/bin/codesign", "--force", "--sign", "-", candidate)
    run("/usr/bin/codesign", "--verify", "--deep", "--strict", candidate)
    run(tool, "validate-signed", candidate, "TESTTEAM01", failure=True)
    run(tool, "validate", candidate, failure=True)
    provisional_archive = root / "ad-hoc" / archive.name
    provisional_archive.parent.mkdir()
    run("/usr/bin/ditto", "-c", "-k", "--keepParent", candidate, provisional_archive)
    denied = provisional_archive.parent / "native-update.json"
    run(tool, "sign", provisional_archive, key, key.parent / "notes", denied, failure=True)
    if denied.exists():
        raise RuntimeError("The ad hoc package produced an official manifest.")

    installed = root / "installed" / fixture.NAME
    backup = root / "backup" / fixture.NAME
    shutil.copytree(new, installed, symlinks=True)
    shutil.copytree(old, backup, symlinks=True)
    rollback_with_running_helpers(installed, backup, tool, root / "sidecars", hashes)

    other = root / "unrelated-key"
    wrong_key = run(tool, "key", other).strip()
    run(tool, "match-key", key, provisional["NativeUpdatePublicKey"])
    run(tool, "match-key", key, wrong_key, failure=True)
    check_preflight(tool, root, key, provisional["NativeUpdatePublicKey"], wrong_key)
    print("PASS loopback fixture ZIPs, mismatched manifest, invalid signature, altered ZIP and ad hoc production refusal without launching an app.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", required=True, type=Path)
    parser.add_argument("--tool", required=True, type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="a2s-m406-offline-", dir="/private/tmp") as temp:
        run_offline(args.app.resolve(), args.tool.resolve(), Path(temp))


if __name__ == "__main__":
    main()
