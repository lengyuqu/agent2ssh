#!/usr/bin/env python3
"""Build and verify the native arm64 distribution. Publishing is separate."""

import argparse
import base64
import binascii
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import uuid
from urllib.parse import urlsplit


PROJECT = Path(__file__).resolve().parent.parent
REPO = PROJECT.parent.parent
APP_NAME = "Agent2SSH Native.app"
BUNDLE_ID = "org.agent2ssh.native-poc"
MANIFEST = "native-update.json"
HELPERS = ("NativeInstaller", "agent2ssh", "agent2ssh-daemon", "agent2ssh-mcp")
FILE_TOOLS = (
    Path("/usr/bin/codesign"), Path("/usr/bin/ditto"), Path("/usr/bin/xcrun"),
    Path("/usr/bin/security"), Path("/usr/bin/syspolicy_check"),
)
SAFE_LABEL = re.compile(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\Z")
TEAM = re.compile(r"[A-Z0-9]{10}\Z")
FINGERPRINT = re.compile(r"[0-9A-Fa-f]{40}\Z")
APPLE_IDENTITY = re.compile(r'^\s*\d+\) ([A-Fa-f0-9]{40}) "Developer ID Application: .+ \(([A-Z0-9]{10})\)"\s*$')


class ReleaseError(Exception):
    pass


def artifact_name(build):
    return f"Agent2SSH-Native-arm64-{build}.zip"


def build_number(value):
    if not re.fullmatch(r"0|[1-9][0-9]{0,18}", value) or int(value) > 2**63 - 1:
        raise argparse.ArgumentTypeError("expected a canonical non-negative build number")
    return int(value)


def official_feed(value):
    try:
        parts = urlsplit(value)
        host = parts.hostname or ""
        port = parts.port
    except ValueError:
        return False
    reserved = ("example.com", "example.org", "example.net", "example", "invalid", "localhost", "local", "test")
    labels = host.split(".")
    return (
        parts.scheme == "https" and parts.username is None and parts.password is None
        and not any(c.isspace() or ord(c) < 32 for c in value)
        and "\\" not in value and "?" not in value and "#" not in value
        and (port is None or 1 <= port <= 65535)
        and parts.path.rsplit("/", 1)[-1] == MANIFEST
        and len(labels) > 1 and all(SAFE_LABEL.fullmatch(label) for label in labels)
        and re.search(r"[a-z]", labels[-1]) is not None
        and not any(host == tail or host.endswith("." + tail) for tail in reserved)
        and "placeholder" not in host and "your-domain" not in host
    )


def public_key(path):
    with path.open("rb") as handle:
        contents = handle.read(257)
    if len(contents) > 256:
        return None
    encoded = contents.strip()
    try:
        data = base64.b64decode(encoded, validate=True)
    except binascii.Error:
        return None
    return encoded.decode("ascii") if len(data) == 32 and any(data) else None


def credential_file(path):
    if path is None:
        return False
    try:
        found = path.lstat()
    except OSError:
        return False
    return (
        stat.S_ISREG(found.st_mode) and found.st_size == 32
        and found.st_uid == os.geteuid() and found.st_mode & 0o077 == 0
        and os.access(path, os.R_OK)
    )


def identity_available(fingerprint, team, keychain, probe=None):
    if probe is None:
        probe = subprocess.run
    args = ["/usr/bin/security", "find-identity", "-v", "-p", "codesigning"]
    if keychain is not None:
        args.append(str(keychain))
    result = probe(args, capture_output=True, text=True)
    if result.returncode:
        return False
    return any(
        match and (match[1].upper(), match[2]) == (fingerprint.upper(), team)
        for match in (APPLE_IDENTITY.fullmatch(line) for line in result.stdout.splitlines())
    )


def xcode_tool_available(name):
    try:
        result = subprocess.run(["/usr/bin/xcrun", "--find", name], capture_output=True, text=True, timeout=10)
        path = Path(result.stdout.strip())
        return result.returncode == 0 and path.is_file() and os.access(path, os.X_OK)
    except (OSError, subprocess.TimeoutExpired):
        return False


def executable_file(path):
    return path is not None and path.is_file() and os.access(path, os.X_OK)


def notes_ok(path):
    if path is None:
        return False
    try:
        with path.open("rb") as handle:
            notes = handle.read(32769)
        return 0 < len(notes) <= 32768 and bool(notes.decode("utf-8").strip())
    except (OSError, UnicodeError):
        return False


def configuration(args, *, credential_checks, publishing):
    errors = []
    public = None
    if args.feed_url is None or not official_feed(args.feed_url):
        errors.append("Provide a dedicated public HTTPS native-update.json URL.")
    try:
        if args.public_key_file is not None:
            public = public_key(args.public_key_file)
    except (OSError, UnicodeError):
        pass
    if public is None:
        errors.append("Provide a file containing the publisher's 32-byte base64 Ed25519 public key.")
    if args.team_id is None or not TEAM.fullmatch(args.team_id):
        errors.append("Provide the 10-character Apple Developer Team ID.")
    if not args.build or (publishing and (args.previous_build is None or args.build <= args.previous_build)):
        errors.append("Provide a positive build higher than the explicit previous published build (0 for the first).")
    mac_tools_available = (platform.system() == "Darwin" and platform.machine() == "arm64"
                           and all(p.is_file() for p in FILE_TOOLS))
    if not mac_tools_available:
        errors.append("An arm64 Mac with Xcode command-line tools is required.")
    if publishing:
        keychain_available = args.keychain is None or args.keychain.is_file()
        if not keychain_available:
            errors.append("The selected Keychain file is unavailable.")
        if args.identity is None or not FINGERPRINT.fullmatch(args.identity):
            errors.append("Provide the Developer ID Application certificate fingerprint.")
        elif (credential_checks and mac_tools_available and keychain_available
              and args.team_id and TEAM.fullmatch(args.team_id)):
            if not identity_available(args.identity, args.team_id, args.keychain):
                errors.append("The specified Developer ID Application identity is unavailable for this Team.")
        if (not args.notary_profile or args.notary_profile.startswith("-")
                or not args.notary_profile.strip() or any(ord(c) < 32 for c in args.notary_profile)):
            errors.append("Provide an existing notarytool Keychain profile name.")
        private_key_available = credential_file(args.update_private_key)
        if not private_key_available:
            errors.append("Provide the original user-owned private signing key file with owner-only permissions.")
        if args.update_tool is not None:
            if not executable_file(args.update_tool):
                errors.append("Provide the executable NativeUpdateFeed from this source revision.")
            elif credential_checks and public is not None and private_key_available:
                try:
                    checked("Update signing key match", args.update_tool, "match-key",
                            args.update_private_key, public, capture=True)
                except ReleaseError:
                    errors.append("The private signing key could not be matched to the public update key.")
        if not notes_ok(args.notes):
            errors.append("Provide a non-empty UTF-8 release-notes file of at most 32768 bytes.")
        if args.output is None or not args.output.parent.is_dir() or os.path.lexists(args.output):
            errors.append("Choose a new output directory beneath an existing directory.")
        if any(shutil.which(name) is None for name in ("git", "cargo", "swift")):
            errors.append("Make git, Cargo and Swift available on PATH.")
        if credential_checks and mac_tools_available:
            for name in ("notarytool", "stapler"):
                if not xcode_tool_available(name):
                    errors.append(f"Install or select Xcode with {name} available through xcrun.")
    else:
        if args.output is None or not args.output.is_dir():
            errors.append("Provide the local directory containing the completed release files.")
        if not executable_file(args.update_tool):
            errors.append("Provide the executable NativeUpdateFeed from this source revision.")
    return public, errors


def checked(step, *command, capture=False, env=None):
    try:
        result = subprocess.run(command, check=True, cwd=REPO, text=True, capture_output=capture, env=env)
    except (OSError, subprocess.CalledProcessError) as exc:
        # Do not echo argument vectors, credential file paths or private tool output.
        raise ReleaseError(f"{step} failed.") from exc
    return result.stdout.strip() if capture else None


def plist(app):
    with (app / "Contents/Info.plist").open("rb") as stream:
        return plistlib.load(stream)


def require_bundle(app, args, public, *, version=None):
    fields = plist(app)
    expected = {
        "CFBundleIdentifier": BUNDLE_ID,
        "CFBundleVersion": str(args.build),
        "NativeUpdateFeed": args.feed_url,
        "NativeUpdatePublicKey": public,
        "NativeUpdateChannel": "stable",
    }
    if version is not None:
        expected["CFBundleShortVersionString"] = version
    if any(fields.get(field) != value for field, value in expected.items()):
        raise ReleaseError("The app identity, feed, version or build does not match the requested release.")
    return fields


def require_signed(app, tool, args):
    checked("Developer ID, Team and helper validation", tool, "validate-signed", app, args.team_id)
    checked("Strict bundle verification", "/usr/bin/codesign", "--verify", "--deep", "--strict", app)


def require_ticket(app):
    checked("Stapled ticket verification", "/usr/bin/xcrun", "stapler", "validate", app)
    checked("Gatekeeper distribution assessment", "/usr/bin/syspolicy_check", "distribution", app)


def archive_app(app, archive):
    checked("ZIP creation", "/usr/bin/ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", app, archive)


def verify_release_files(directory, scratch, tool, args, public, *, version=None):
    archive = directory / artifact_name(args.build)
    manifest = directory / MANIFEST
    unpacked = scratch / "roundtrip"
    unpacked.mkdir(mode=0o700)
    checked("Final ZIP extraction", "/usr/bin/ditto", "-x", "-k", archive, unpacked)
    if {entry.name for entry in unpacked.iterdir()} != {APP_NAME}:
        raise ReleaseError("The ZIP must contain exactly one native app.")
    app = unpacked / APP_NAME
    fields = require_bundle(app, args, public, version=version)
    require_signed(app, tool, args)
    checked("Final ZIP, notarization and signed manifest verification", tool, "verify", archive, manifest)
    return fields


def digest(path):
    sha = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            sha.update(block)
    return sha.hexdigest()


def clean_build_environment(app):
    env = dict(os.environ)
    for variable in ("AGENT2SSH_NATIVE_SIGN_IDENTITY", "AGENT2SSH_NATIVE_BUILD_NUMBER",
                     "AGENT2SSH_NATIVE_UPDATE_FEED",
                     "AGENT2SSH_NATIVE_UPDATE_PUBLIC_KEY"):
        env.pop(variable, None)
    env["AGENT2SSH_NATIVE_APP_PATH"] = str(app)
    return env


def submit_for_notarization(archive, credentials):
    raw = checked("Apple notarization submission", "/usr/bin/xcrun", "notarytool", "submit",
                  archive, *credentials, "--no-wait", "--output-format", "json", capture=True)
    response = json.loads(raw)
    try:
        identifier = str(uuid.UUID(response["id"]))
    except (KeyError, TypeError, ValueError, AttributeError) as exc:
        raise ReleaseError("The notary service did not report a usable submission identifier.") from exc
    print(f"Apple notary submission {identifier}", flush=True)
    raw = checked("Wait for Apple notarization", "/usr/bin/xcrun", "notarytool", "wait",
                  identifier, *credentials, "--timeout", "1h", "--output-format", "json", capture=True)
    decision = json.loads(raw)
    if (not isinstance(decision, dict) or str(decision.get("id", "")).lower() != identifier
            or decision.get("status") != "Accepted"):
        raise ReleaseError("Apple did not accept the submitted archive. Check this submission in notarytool.")
    return identifier


def release(args, public):
    if checked("Clean source verification", "git", "status", "--porcelain", capture=True):
        raise ReleaseError("Build an official package from a clean worktree.")
    revision = checked("Source revision", "git", "rev-parse", "HEAD", capture=True)

    with tempfile.TemporaryDirectory(prefix=".agent2ssh-release-", dir=args.output.parent) as work:
        scratch = Path(work)
        app = scratch / APP_NAME
        checked("Native release compilation", PROJECT / "scripts/build-app.sh", "release",
                env=clean_build_environment(app))
        output = checked("Swift release tools", "swift", "build", "--package-path", PROJECT,
                         "-c", "release", "--show-bin-path", capture=True)
        tool = Path(output) / "NativeUpdateFeed"
        checked("Update signing key match", tool, "match-key", args.update_private_key, public)

        fields = plist(app)
        version = fields["CFBundleShortVersionString"]
        helper_version = fields["Agent2SSHHelperVersion"]
        for executable in ("agent2ssh", "agent2ssh-daemon"):
            actual = checked(f"{executable} version", app / f"Contents/Helpers/{executable}", "--version", capture=True)
            if actual != f"{executable} {helper_version}":
                raise ReleaseError("The protocol helpers must match the bundled Rust version.")
        fields.update(CFBundleVersion=str(args.build), NativeUpdateFeed=args.feed_url, NativeUpdatePublicKey=public)
        with (app / "Contents/Info.plist").open("wb") as stream:
            plistlib.dump(fields, stream)
        require_bundle(app, args, public, version=version)

        sign = ["/usr/bin/codesign", "--force", "--options", "runtime", "--timestamp", "--sign", args.identity]
        if args.keychain is not None:
            sign += ["--keychain", args.keychain]
        for helper in HELPERS:
            checked(f"Sign {helper}", *sign, app / f"Contents/Helpers/{helper}")
        checked("Sign the native application", *sign, app)
        require_signed(app, tool, args)

        submission = scratch / "for-apple-notary.zip"
        archive_app(app, submission)
        credentials = ["--keychain-profile", args.notary_profile]
        if args.keychain is not None:
            credentials += ["--keychain", args.keychain]
        identifier = submit_for_notarization(submission, credentials)
        checked("Staple accepted ticket", "/usr/bin/xcrun", "stapler", "staple", app)
        require_ticket(app)

        artifacts = scratch / "artifacts"
        artifacts.mkdir(mode=0o700)
        archive = artifacts / artifact_name(args.build)
        manifest = artifacts / MANIFEST
        archive_app(app, archive)
        checked("Sign the final distribution ZIP", tool, "sign", archive, args.update_private_key, args.notes, manifest)
        verify_release_files(artifacts, scratch, tool, args, public, version=version)
        checked("Read Apple notarization log", "/usr/bin/xcrun", "notarytool", "log", identifier,
                *credentials, artifacts / "notary-log.json")
        build_info = {"source": revision, "bundle": BUNDLE_ID, "version": version, "build": args.build,
                      "team": args.team_id, "notary_submission": identifier, "notary_status": "Accepted"}
        (artifacts / "build-info.json").write_text(json.dumps(build_info, indent=2) + "\n", encoding="utf-8")
        (artifacts / "SHA256SUMS").write_text(
            "".join(f"{digest(path)}  {path.name}\n" for path in (archive, manifest)), encoding="utf-8")
        args.output.mkdir(mode=0o700)
        for item in sorted(artifacts.iterdir(), key=lambda path: path.name == MANIFEST):
            item.rename(args.output / item.name)
    print("Verified local release artifacts. Review the notarization log before distributing.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("dry-run", "preflight", "release", "verify"))
    parser.add_argument("--feed-url")
    parser.add_argument("--public-key-file", type=Path)
    parser.add_argument("--build", type=build_number)
    parser.add_argument("--previous-build", type=build_number)
    parser.add_argument("--team-id")
    parser.add_argument("--identity", help="40-hex Developer ID Application certificate fingerprint")
    parser.add_argument("--keychain", type=Path, help="optional explicit Keychain file")
    parser.add_argument("--notary-profile", help="existing notarytool Keychain profile")
    parser.add_argument("--update-private-key", type=Path)
    parser.add_argument("--update-tool", type=Path, help="NativeUpdateFeed for verify or an early local key-pair check")
    parser.add_argument("--notes", type=Path)
    parser.add_argument("--output", type=Path, help="new release directory, or existing directory for verify")
    parser.add_argument("--confirm-notary-submission", action="store_true")
    args = parser.parse_args()
    for field in ("public_key_file", "keychain", "update_private_key", "update_tool", "notes", "output"):
        path = getattr(args, field)
        if path is not None:
            setattr(args, field, path.absolute())

    try:
        if args.mode == "release" and not args.confirm_notary_submission:
            raise ReleaseError("Release requires explicit --confirm-notary-submission.")
        public, errors = configuration(args, credential_checks=args.mode in ("preflight", "release"),
                                       publishing=args.mode != "verify")
        if args.mode == "dry-run":
            print("Plan: build arm64; sign helpers and app with Developer ID; submit to Apple; staple; "
                  "repack and validate the final ZIP; sign and verify its update manifest.")
            for error in errors:
                print(f"Required: {error}")
            print("Dry run finished without signing, notarizing or writing artifacts.")
            return 0
        if errors:
            for error in errors:
                print(f"Preflight: {error}", file=sys.stderr)
            return 2
        if args.mode == "preflight":
            print("Local preflight passed. The Keychain profile is authenticated only at submission.")
        elif args.mode == "release":
            release(args, public)
        else:
            with tempfile.TemporaryDirectory(prefix="a2s-verify-", dir="/private/tmp") as work:
                verify_release_files(args.output, Path(work), args.update_tool, args, public)
            print("Verified official archive, stapled ticket and signed update manifest.")
        return 0
    except (ReleaseError, OSError, ValueError, KeyError, plistlib.InvalidFileException) as exc:
        message = str(exc) if isinstance(exc, ReleaseError) else "Invalid file or tool response."
        print(f"official-release: {message}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
