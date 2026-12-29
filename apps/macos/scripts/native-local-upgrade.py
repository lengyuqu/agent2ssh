#!/usr/bin/env python3
"""Prepare, install or roll back a local Agent2SSH Native bundle on macOS."""

import argparse
from contextlib import contextmanager
import ctypes
import errno
import fcntl
import hashlib
import http.client
import ipaddress
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import socket
import stat
import subprocess
import sys
import tempfile


BUNDLE_ID = "org.agent2ssh.native-poc"
EXECUTABLE = "Contents/MacOS/Agent2SSHNative"
HELPERS = "Contents/Helpers"
DAEMON = f"{HELPERS}/agent2ssh-daemon"
INSTALLER = f"{HELPERS}/NativeInstaller"
BINARIES = (EXECUTABLE, DAEMON, f"{HELPERS}/agent2ssh", f"{HELPERS}/agent2ssh-mcp", INSTALLER)
BLOCKING_BINARIES = {EXECUTABLE, DAEMON, INSTALLER}
PROFILE_RECORDS = ("daemon.instance.json", ".daemon-ipc/s")
PROFILE_LOCKS = (".native-window.lock", ".daemon-pid.lock")
SNAPSHOT_APP = "Previous.app"
SNAPSHOT_CONFIG = "profile"
RECEIPT = "receipt.json"
RENAME_SWAP = 0x2
RENAME_EXCL = 0x4


class Refused(Exception):
    """A failed check with a reason suitable for the operator."""


def require(condition, reason):
    if not condition:
        raise Refused(reason)


def command(*args, allowed=(0,), timeout=15):
    result = subprocess.run(args, capture_output=True, text=True, errors="replace", timeout=timeout)
    if result.returncode not in allowed:
        detail = result.stderr.strip().splitlines()
        reason = detail[0] if detail else f"exit {result.returncode}"
        raise Refused(f"{Path(args[0]).name}: {reason}")
    return result


def version_tuple(value, parts):
    require(isinstance(value, str) and re.fullmatch(r"(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){"
                                                    + str(parts - 1) + "}", value),
            "invalid macOS bundle version metadata")
    return tuple(map(int, value.split(".")))


def no_symlink(path):
    require(not path.is_symlink(), f"symbolic link at {path}")
    return path


def same_inode(first, second):
    return first.exists() and second.exists() and first.samefile(second)


def disjoint(paths):
    for pos, first in enumerate(paths):
        for second in paths[pos + 1:]:
            overlaps = (first == second or first in second.parents or second in first.parents
                        or any(same_inode(second, relative) for relative in (first, *first.parents))
                        or any(same_inode(first, relative) for relative in second.parents))
            require(not overlaps, f"paths overlap: {first} and {second}")


def private_directory(path):
    info = no_symlink(path).stat()
    require(stat.S_ISDIR(info.st_mode) and info.st_uid == os.getuid() and not info.st_mode & 0o077,
            f"use a private directory owned by the current user (0700): {path}")
    require(len(command("/bin/ls", "-blde", path).stdout.splitlines()) == 1,
            f"private directory has an ACL: {path}")


def file_digest(path):
    with path.open("rb") as handle:
        return hashlib.file_digest(handle, "sha256").hexdigest()


def tree_digest(root, *, estimate=False):
    """Fingerprint names, modes and files without following links outside the copy."""
    digest = hashlib.sha256()
    size = 0
    for parent, directories, files in os.walk(root, followlinks=False, onerror=raise_error):
        for name in sorted(directories + files):
            path = Path(parent, name)
            info = path.lstat()
            mode = info.st_mode
            if stat.S_ISLNK(mode):
                payload = os.readlink(path)
                require(not os.path.isabs(payload) and path.resolve().is_relative_to(root),
                        f"external symbolic link at {path.relative_to(root)}")
            elif stat.S_ISDIR(mode):
                payload = None
            elif stat.S_ISREG(mode):
                size += max(info.st_size, info.st_blocks * 512)
                payload = None if estimate else file_digest(path)
            elif estimate and stat.S_ISSOCK(mode):
                continue  # A running daemon's socket is not part of an offline backup.
            else:
                raise Refused(f"unsupported special file at {path.relative_to(root)}")
            entry = (str(path.relative_to(root)), mode, payload)
            digest.update(json.dumps(entry, ensure_ascii=True).encode() + b"\n")
        directories.sort()
    return {"sha256": digest.hexdigest(), "bytes": size}


def raise_error(error):
    raise error


def bundle(path, *, require_installer=False):
    require(path.suffix == ".app" and no_symlink(path).is_dir(), f"expected native .app: {path}")
    for directory in ("Contents", HELPERS, "Contents/MacOS", "Contents/Resources"):
        require(no_symlink(path / directory).is_dir(), f"missing bundle directory: {path / directory}")
    info_path = no_symlink(path / "Contents/Info.plist")
    with info_path.open("rb") as handle:
        info = plistlib.load(handle)
    channel = info.get("NativeUpdateChannel", None if require_installer else "stable")
    require(info.get("CFBundleIdentifier") == BUNDLE_ID and info.get("CFBundleExecutable") == "Agent2SSHNative"
            and info.get("CFBundlePackageType") == "APPL" and channel == "stable",
            f"unexpected native bundle identity or channel: {path}")
    version = info.get("CFBundleShortVersionString")
    build, = version_tuple(info.get("CFBundleVersion"), 1)
    version_tuple(version, 3)
    minimum = info.get("LSMinimumSystemVersion")
    macos = tuple(map(int, command("/usr/bin/sw_vers", "-productVersion").stdout.strip().split(".")))
    require((14, 0) <= version_tuple(minimum, 2) <= macos and build > 0,
            f"unsupported macOS minimum or bundle build: {path}")
    resources = path / "Contents/Resources"
    for name in ("icon.icns", "LICENSE-Ghostty.txt"):
        require((resources / name).is_file(), f"missing bundle resource: {name}")
    localized = resources / "Agent2SSHNative_Agent2SSHNative.bundle"
    require(any(all((localized / base / f"{lang}.lproj/Localizable.strings").is_file()
                    for lang in ("en", "zh-Hans"))
                for base in ("Contents/Resources", "", "Contents/Resources/Resources", "Resources")),
            f"missing localization resources: {path}")
    expected = {Path(name).name for name in BINARIES if name.startswith(HELPERS)}
    observed = {item.name for item in (path / HELPERS).iterdir()}
    missing = expected - observed
    allowed_missing = set() if require_installer else {Path(INSTALLER).name}
    require(missing <= allowed_missing and observed <= expected,
            f"helper list differs: missing {sorted(missing - allowed_missing)}, unexpected {sorted(observed - expected)}")
    executables = {}
    for name in BINARIES:
        if Path(name).name in missing:
            continue
        binary = no_symlink(path / name)
        require(binary.is_file() and os.access(binary, os.X_OK), f"missing executable helper: {binary}")
        with binary.open("rb") as handle:
            require(handle.read(8) == b"\xcf\xfa\xed\xfe\x0c\x00\x00\x01",
                    f"expected a thin arm64 executable: {binary}")
        info = binary.stat()
        executables[name] = {"device": info.st_dev, "inode": info.st_ino, "sha256": file_digest(binary)}
    return {"path": str(path), "version": version, "build": build, "minimum_macos": minimum,
            "executables": executables, **tree_digest(path)}


def new_candidate(candidate, current, args):
    require((candidate["version"], candidate["build"]) == (args.version, args.build),
            f"candidate version/build does not match {args.version} ({args.build})")
    require(version_tuple(candidate["version"], 3) >= version_tuple(current["version"], 3)
            and candidate["build"] >= current["build"], "candidate version or build would go backwards")
    require(candidate["sha256"] != current["sha256"], "candidate and installed bundle are identical")


def app_parent(app):
    require(app.is_dir() and os.access(app, os.R_OK | os.W_OK | os.X_OK)
            and os.access(app.parent, os.R_OK | os.W_OK | os.X_OK),
            f"installed app and parent must be accessible and writable: {app}")
    require(app.stat().st_dev == app.parent.stat().st_dev and not app.is_mount(),
            f"installed app cannot be exchanged on its parent volume: {app}")


def free_space(path, amount):
    # Separate file trees are both present until publication or exchange.
    free = shutil.disk_usage(path).free
    require(free >= amount + 8 * 1024 * 1024,
            f"insufficient free space at {path}: {free} bytes available for {amount} bytes plus workspace")


def lsof(*args):
    result = command("/usr/sbin/lsof", "-nP", *args, "-F0pfinDu", allowed=(0, 1))
    require(not result.stderr.strip(), f"could not inspect processes/listeners: {result.stderr.splitlines()[0]}"
            if result.stderr.strip() else "could not inspect processes/listeners")
    return result.stdout


def lsof_rows(data):
    process = {}
    for line in data.split("\x00\n"):
        fields = {field[0]: field[1:] for field in line.split("\x00") if field}
        if "p" in fields:
            process = {"pid": int(fields["p"]), "uid": int(fields.get("u", -1))}
        if "f" in fields:
            yield process | {"device": int(fields["D"], 16) if "D" in fields else None,
                             "inode": int(fields["i"]) if "i" in fields else None,
                             "path": fields.get("n", "")}


def listeners(port):
    return list(lsof_rows(lsof(f"-iTCP:{port}", "-sTCP:LISTEN")))


def matching_processes(app, mappings):
    identities = {}
    for mapping in mappings:
        for name, info in mapping["executables"].items():
            identities[(info["device"], info["inode"])] = (name, info["sha256"])
    owner = str(os.getuid())
    rows = lsof_rows(lsof("-a", "-u", owner, "-d", "txt"))
    by_pid = {}
    prefix = f"{app}/"
    for row in rows:
        identity = identities.get((row["device"], row["inode"]))
        relative = row["path"].removeprefix(prefix)
        if identity is None and relative not in BINARIES:
            continue
        name, stamp = identity or (relative, None)
        by_pid[(row["pid"], name)] = row | {"binary": name, "sha256": stamp}
    return list(by_pid.values())


def process_start(pid):
    result = command("/bin/ps", "-p", str(pid), "-o", "uid=,lstart=", allowed=(0, 1))
    row = result.stdout.strip().split(maxsplit=1)
    if len(row) == 2:
        return {"uid": int(row[0]), "started_at": row[1]}
    require(result.returncode == 1 and not result.stderr, f"could not inspect daemon PID {pid}")
    return None


def read_record(path):
    no_symlink(path)
    if not path.exists():
        return None
    require(path.is_file() and path.stat().st_size <= 32, f"invalid daemon PID record: {path}")
    value = path.read_text(encoding="ascii").strip()
    require(re.fullmatch(r"[1-9][0-9]{0,9}", value) and 1 < int(value) <= 2147483647,
            f"invalid daemon PID record: {path}")
    return int(value)


def address(raw):
    host, sep, port = raw.rpartition(":")
    host = host[1:-1] if host.startswith("[") and host.endswith("]") else host
    require(sep and port.isascii() and port.isdecimal() and 0 < int(port) < 65536,
            "--daemon-addr must be a numeric loopback address with a port (127.0.0.1:port or [::1]:port)")
    host = ipaddress.ip_address(host)
    require(host.is_loopback, "--daemon-addr must be a numeric loopback address")
    return str(host), int(port)


def http_get(endpoint, route, token=None):
    connection = http.client.HTTPConnection(*endpoint, timeout=2)
    try:
        headers = {"Authorization": f"Bearer {token}"} if token else {}
        connection.request("GET", route, headers=headers)
        response = connection.getresponse()
        if response.status != 200:
            raise Refused(f"{route} returned HTTP {response.status}")
        maximum = 8 * 1024 * 1024
        body = response.read(maximum + 1)
        require(len(body) <= maximum, f"{route} response exceeds the inspection limit")
        return json.loads(body)
    except (OSError, http.client.HTTPException, ValueError) as error:
        raise Refused(f"could not read {route}: {error.__class__.__name__}") from error
    finally:
        connection.close()


def list_items(value, key=None):
    if key is not None:
        value = value.get(key) if isinstance(value, dict) else None
    require(isinstance(value, list) and all(isinstance(item, dict) for item in value), "expected an object list")
    return value


def bool_field(item, name, default=None):
    value = item.get(name, default)
    require(type(value) is bool, f"missing or invalid {name}")
    return value


def has_state(item, key, active, inactive):
    value = item.get(key)
    require(value in active + inactive, f"missing or unfamiliar {key}")
    return value in active


def ssh_active(item):
    attempt, automatic = item.get("attempt"), item.get("auto_reuse")
    require(attempt is None or isinstance(attempt, dict), "invalid SSH attempt state")
    require(automatic is None or isinstance(automatic, dict), "invalid SSH reuse state")
    channels = item.get("active_channels", 0)
    require(type(channels) is int and channels >= 0, "invalid SSH channel count")
    return (bool_field(item, "connected") or bool_field(item, "reconnecting", False) or channels > 0
            or (attempt is not None and not bool_field(attempt, "finished"))
            or (automatic is not None and has_state(automatic, "state", ("active", "connecting"), ("idle",))))


def observe_activity(endpoint, token, legacy, *, session_usage=False):
    routes = (
        ("pty_sessions", "/sessions", None, lambda _: True),
        ("resident_sessions", "/resident-sessions", None, lambda x: not bool_field(x, "dead", False)),
        ("ssh_connections", "/connections", None, ssh_active),
        ("ssh_tasks", "/tasks", "tasks", lambda x: not bool_field(x, "finished")),
        ("pending_approvals", "/approvals", None, lambda x: has_state(
            x, "status", ("pending",), ("approved", "rejected", "timed_out", "revoked"))),
        ("file_transfers", "/transfers", "transfers", lambda x: has_state(
            x, "status", ("running",), ("paused", "failed", "succeeded", "unknown"))),
        ("forwards", "/forwards/stats", None, lambda x: has_state(
            x, "state", ("active", "starting", "stopping_error"), ("stopped", "error"))),
        ("playbook_runs", "/playbooks/runs", "runs", lambda x: not bool_field(x, "finished")),
    )
    counts, errors = {}, {}
    session_ids = set()
    for name, route, key, active in routes:
        try:
            rows = list_items(http_get(endpoint, route, token), key)
            if session_usage and name == "pty_sessions":
                for row in rows:
                    require(isinstance(row.get("id"), str) and row["id"], "missing session id")
                    session_ids.add(row["id"])
            counts[name] = sum(bool(active(item)) for item in rows)
        except Refused as error:
            if name == "forwards" and legacy and str(error) == "/forwards/stats returned HTTP 404":
                try:
                    counts[name] = len(list_items(http_get(endpoint, "/forwards", token)))
                    continue
                except Refused as fallback:
                    error = fallback
            counts[name] = None
            errors[name] = f"{route}: {error}"
    if session_usage:
        # /sessions lists buffered agent shells only. The limiter also tracks
        # WebSockets, pending opens and file-only links. Agent IDs overlap.
        try:
            for row in list_items(http_get(endpoint, "/sessions/usage", token), "sessions"):
                session_id = row.get("id")
                require(isinstance(session_id, str) and session_id, "missing session usage id")
                if session_id in session_ids:
                    continue
                session_ids.add(session_id)
                category = "ssh_connections" if row.get("source") == "native-file-browser" else "pty_sessions"
                if counts[category] is not None:
                    counts[category] += 1
        except Refused as error:
            counts["pty_sessions"] = None
            errors["pty_sessions"] = f"/sessions/usage: {error}"
    return counts, errors


def check_profile_lock(path):
    no_symlink(path)
    if not path.exists():
        return False
    require(path.is_file(), f"unexpected profile lock: {path}")
    with path.open("rb") as handle:
        try:
            fcntl.flock(handle, fcntl.LOCK_SH | fcntl.LOCK_NB)
        except BlockingIOError:
            return True
    return False


def probe_profile(profile, app, current, mappings, endpoint, *, offline):
    process = matching_processes(app, [current, *mappings])
    host, port = endpoint
    display_host = f"[{host}]" if ":" in host else host
    report = {"address": f"{display_host}:{port}", "recorded_pid": None, "listeners": [],
              "state": "offline", "mapped_processes": process, "activity": {}, "blockers": [], "warnings": []}
    blockers, warnings = report["blockers"], report["warnings"]
    live = []
    for row in process:
        expected = current["executables"].get(row["binary"])
        row["matches_installed"] = (expected is not None and
                                    (row["device"], row["inode"]) == (expected["device"], expected["inode"]))
        label = f"{Path(row['binary']).name} PID {row['pid']}"
        if row["binary"] in BLOCKING_BINARIES:
            live.append(row)
            if offline or not row["matches_installed"]:
                blockers.append(f"{label} still maps the {'installed' if row['matches_installed'] else 'previous or unknown'} bundle")
        elif not row["matches_installed"]:
            warnings.append(f"{label} still maps a previous or unknown inode; its client may need a reload")
        elif offline:
            warnings.append(f"{label} is running; its client may retain this inode after exchange")
    for name in PROFILE_LOCKS:
        if check_profile_lock(profile / name) and (offline or name == ".daemon-pid.lock"):
            blockers.append(f"profile lock is held: {name}")
    for name in PROFILE_RECORDS:
        record = no_symlink(profile / name)
        if offline and record.exists() and not (profile / "daemon.pid").exists():
            blockers.append(f"daemon identity artifact remains without a PID record: {name}")

    pid = read_record(profile / "daemon.pid")
    owned_listeners = listeners(endpoint[1])
    report.update(recorded_pid=pid, listeners=owned_listeners)
    if not pid and not owned_listeners:
        if any(row["binary"] == DAEMON for row in live):
            report["state"] = "unverified"
            blockers.append("daemon executable is running without the selected PID record or listener")
        with socket.socket(socket.AF_INET6 if ":" in endpoint[0] else socket.AF_INET, socket.SOCK_STREAM) as client:
            client.settimeout(1)
            status = client.connect_ex(endpoint)
            if status != errno.ECONNREFUSED:
                report["state"] = "unverified"
                detail = os.strerror(status) if status else "connection accepted without an observable listener"
                blockers.append(f"could not establish listener absence: {detail}")
        return report

    report["state"] = "unverified"
    if not pid:
        blockers.append("daemon port is occupied without a matching profile PID record")
        return report
    started = process_start(pid)
    report["process"] = started
    if started is None:
        blockers.append(f"stale daemon PID record: PID {pid} is absent")
        return report
    matching = [row for row in live if row["pid"] == pid and row["binary"] == DAEMON
                and row["matches_installed"] and row["path"] == str(app / DAEMON)]
    if started["uid"] != os.getuid() or not matching:
        blockers.append(f"PID {pid} does not map the installed daemon executable owned by the current user")
        return report
    if {row["pid"] for row in owned_listeners} != {pid}:
        blockers.append(f"daemon listener at port {endpoint[1]} is missing or is not owned exclusively by PID {pid}")
        return report
    try:
        health = http_get(endpoint, "/health")
        require(isinstance(health, dict) and health.get("ok") is True, "/health did not report a healthy daemon")
        report["health"] = {key: health[key] for key in ("pid", "config_dir", "version", "instance_id", "uptime_secs")
                            if isinstance(health.get(key), (str, int))}
        health_path = health.get("config_dir")
        require(health.get("pid") == pid and isinstance(health_path, str) and Path(health_path).is_absolute()
                and Path(health_path).resolve() == profile,
                "/health PID or config_dir differs from the local executable, listener or selected profile")
        legacy = not isinstance(health.get("instance_id"), str) or not health["instance_id"].strip()
        if legacy:
            blockers.append("legacy daemon identity is unverified: /health has no instance_id; review the read-only evidence")
        token_path = no_symlink(profile / "daemon.token")
        require(token_path.is_file() and token_path.stat().st_uid == os.getuid()
                and token_path.stat().st_size <= 4096, "the profile admin token is missing or unreadable")
        token = token_path.read_text(encoding="utf-8").strip()
        require(re.fullmatch(r"[\x21-\x7e]+", token), "the profile admin token has an invalid format")
        # The matching OS process and endpoint have been checked before using the profile token.
        capabilities = health.get("capabilities", [])
        require(isinstance(capabilities, list), "invalid daemon capabilities")
        counts, errors = observe_activity(endpoint, token, legacy, session_usage="sessions.usage" in capabilities)
        report["activity"], report["activity_errors"] = counts, errors
        activity_notes = blockers if offline else warnings
        for name, count in counts.items():
            if count is None:
                activity_notes.append(f"unknown {name}: {errors[name]}")
            elif count:
                activity_notes.append(f"active {name}: {count}")
        after = http_get(endpoint, "/health")
        require(isinstance(after, dict) and after.get("ok") is True
                and all(after.get(key) == health.get(key) for key in ("pid", "config_dir", "instance_id"))
                and pid == read_record(profile / "daemon.pid") and process_start(pid) == started
                and listeners(endpoint[1]) == owned_listeners,
                "daemon PID, process identity, config or listener changed during activity inspection")
        if not legacy:
            report["state"] = "matched"
    except (Refused, OSError, UnicodeError) as error:
        blockers.append(str(error))
    return report


def copy_tree(source, destination):
    command("/usr/bin/ditto", source, destination, timeout=600)


def atomic_rename(source, destination, flags):
    # Same Darwin exchange as NativeUpdateKit.Application.exchange.
    libc = ctypes.CDLL(None, use_errno=True)
    operation = libc.renameatx_np
    operation.argtypes = (ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint)
    operation.restype = ctypes.c_int
    at_fdcwd = -2  # Darwin AT_FDCWD
    if operation(at_fdcwd, os.fsencode(source), at_fdcwd, os.fsencode(destination), flags):
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err), str(destination))


@contextmanager
def installation_lock(parent):
    # Serialize cooperating writers without creating anything next to the app.
    descriptor = os.open(parent, os.O_RDONLY | os.O_DIRECTORY)
    try:
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise Refused(f"another upgrade operation is using {parent}") from error
        yield
    finally:
        os.close(descriptor)


def write_receipt(directory, receipt):
    descriptor, name = tempfile.mkstemp(prefix=".receipt-", dir=directory)
    temporary = Path(name)
    try:
        with os.fdopen(descriptor, "w") as handle:
            json.dump(receipt, handle, sort_keys=True, indent=2)
            handle.write("\n")
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary, directory / RECEIPT)
    finally:
        temporary.unlink(missing_ok=True)


def read_receipt(directory, app, config, endpoint):
    private_directory(directory)
    with no_symlink(directory / RECEIPT).open("rb") as handle:
        receipt = json.load(handle)
    require(receipt["schema"] == 1 and receipt["installed"]["path"] == str(app)
            and receipt["config_dir"] == str(config) and receipt["endpoint"] == list(endpoint),
            "snapshot was prepared for a different installed path, config or daemon address")
    return receipt


def expected_copy(source, destination, expected):
    copy_tree(source, destination)
    copied = bundle(destination)
    require(copied["sha256"] == expected["sha256"], f"copied app does not match the source: {source}")
    return copied


def backup(args, current, candidate, profile, endpoint, ensure_quiet):
    profile_before = tree_digest(profile)
    snapshot = args.backup_dir
    free_space(snapshot.parent, current["bytes"] + profile_before["bytes"])
    free_space(args.installed.parent, candidate["bytes"])
    with tempfile.TemporaryDirectory(prefix=".agent2ssh-backup-", dir=snapshot.parent) as stage:
        directory = Path(stage)
        expected_copy(args.installed, directory / SNAPSHOT_APP, current)
        copy_tree(profile, directory / SNAPSHOT_CONFIG)
        ensure_quiet(current)
        profile_after = tree_digest(profile)
        require(tree_digest(directory / SNAPSHOT_CONFIG)["sha256"] == profile_before["sha256"]
                == profile_after["sha256"], "profile changed or was copied incompletely during backup")
        require(tree_digest(args.installed)["sha256"] == current["sha256"], "installed app changed during backup")
        receipt = {"schema": 1, "installed": current, "candidate": candidate, "config_dir": str(profile),
                   "endpoint": endpoint, "profile": profile_before, "history": []}
        write_receipt(directory, receipt)
        atomic_rename(directory, snapshot, RENAME_EXCL)


def switch_app(args, report, receipt, current, source, target, ensure_quiet):
    app = args.installed
    free_space(app.parent, target["bytes"])
    stage = Path(tempfile.mkdtemp(prefix=".agent2ssh-local-upgrade-", dir=app.parent))
    replacement = stage / app.name
    preserve = False
    try:
        copied = expected_copy(source, replacement, target)
        before = bundle(app)
        require(before["sha256"] == current["sha256"] and before["executables"] == current["executables"],
                "installed app or executable identity changed before exchange")
        # Record the two actual inodes before exchange so later verify can identify old mappings.
        receipt["history"].extend((current, copied))
        write_receipt(args.backup_dir, receipt)
        if args.operation == "swap":
            require(tree_digest(args.config_dir)["sha256"] == receipt["profile"]["sha256"],
                    "profile changed while staging the candidate")
        ensure_quiet(current, copied)
        atomic_rename(app, replacement, RENAME_SWAP)
        preserve = True
        try:
            after = bundle(app)
            require(after["sha256"] == copied["sha256"] and after["executables"] == copied["executables"],
                    "installed app or helper identity failed verification after exchange")
            ensure_quiet(after, current)
        except (Refused, OSError, ValueError, subprocess.SubprocessError, KeyboardInterrupt) as error:
            try:
                ensure_quiet(copied, current)
                atomic_rename(app, replacement, RENAME_SWAP)
                preserve = False
                require(bundle(app)["sha256"] == current["sha256"], "restored app failed verification")
            except (Refused, OSError, ValueError, subprocess.SubprocessError) as restore_error:
                report["recovery_stage"] = str(stage) if preserve else None
                raise Refused(f"exchange verification failed ({error}); automatic recovery failed ({restore_error})") from restore_error
            report["auto_rollback"] = True
            raise Refused(f"exchange verification failed; previous app restored: {error}") from error
        preserve = False
        report["installed_app"] = after
    finally:
        if not preserve:
            shutil.rmtree(stage)


def run_upgrade(args, report):
    operation = args.operation
    app, profile, snapshot = args.installed, args.config_dir, args.backup_dir
    endpoint = address(args.daemon_addr)
    report.update(installed=str(app), config_dir=str(profile), backup_dir=str(snapshot))
    disjoint([app, profile, snapshot, *([args.app] if args.app else [])])
    require(profile.is_dir() and profile.stat().st_uid == os.getuid() and os.access(profile, os.R_OK | os.X_OK),
            f"profile must be an accessible directory owned by the current user: {profile}")
    if operation != "verify":
        app_parent(app)
    private_directory(snapshot.parent)
    current = bundle(app)
    report["installed_app"] = current
    receipt = None
    history = []
    if operation in ("swap", "rollback", "verify"):
        receipt = read_receipt(snapshot, app, profile, endpoint)
        history = [receipt["installed"], *receipt["history"]]
    elif snapshot.exists():
        report["blockers"].append(f"backup destination already exists: {snapshot}")

    def inspect(selected, *extras, offline=True):
        activity = probe_profile(profile, app, selected, [*history, *extras], endpoint, offline=offline)
        report["daemon"] = activity
        report["warnings"] = activity["warnings"]
        return activity

    def ensure_quiet(selected, *extras):
        blockers = inspect(selected, *extras)["blockers"]
        if blockers:
            report["blockers"].extend(blockers)
            raise Refused("offline upgrade checks failed")

    inspection = inspect(current, offline=operation != "verify")
    report["blockers"].extend(inspection["blockers"])
    candidate = None
    if args.app:
        candidate = bundle(args.app, require_installer=True)
        report["candidate_app"] = candidate
        new_candidate(candidate, current, args)
    if operation == "preflight":
        free_space(snapshot.parent, current["bytes"] + tree_digest(profile, estimate=True)["bytes"])
        free_space(app.parent, candidate["bytes"])
    elif not report["blockers"]:
        if operation == "backup":
            backup(args, current, candidate, profile, endpoint, ensure_quiet)
        else:
            previous, pending = receipt["installed"], receipt["candidate"]
            digest = current["sha256"]
            require(digest in (previous["sha256"], pending["sha256"]),
                    "installed app was changed outside this snapshot")
            report["installed_revision"] = "previous" if digest == previous["sha256"] else "candidate"
            if operation == "swap":
                require(current["executables"] == previous["executables"], "installed executable identity changed after backup")
                require(candidate["sha256"] == pending["sha256"], "candidate changed after backup")
                require(bundle(snapshot / SNAPSHOT_APP)["sha256"] == previous["sha256"], "previous app backup was changed")
                require(tree_digest(snapshot / SNAPSHOT_CONFIG)["sha256"]
                        == receipt["profile"]["sha256"] == tree_digest(profile)["sha256"],
                        "profile or its backup changed after backup")
                switch_app(args, report, receipt, current, args.app, candidate, ensure_quiet)
                report["installed_revision"] = "candidate"
            elif operation == "rollback" and digest == pending["sha256"]:
                switch_app(args, report, receipt, current, snapshot / SNAPSHOT_APP, previous, ensure_quiet)
                report["installed_revision"] = "previous"


def safe_path(raw):
    return no_symlink(Path(raw).expanduser()).resolve()


def parse_args(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="operation", required=True)
    for operation in ("preflight", "backup", "swap", "rollback", "verify"):
        sub = subparsers.add_parser(operation)
        sub.set_defaults(app=None)
        sub.add_argument("--installed", required=True, type=Path)
        sub.add_argument("--config-dir", required=True, type=Path)
        sub.add_argument("--backup-dir", required=True, type=Path)
        sub.add_argument("--daemon-addr", required=True)
        if operation in ("preflight", "backup", "swap"):
            sub.add_argument("--app", required=True, type=Path)
            sub.add_argument("--version", required=True)
            sub.add_argument("--build", required=True, type=int)
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)
    report = {"schema": 1, "operation": args.operation, "blockers": [], "warnings": []}
    try:
        require(sys.platform == "darwin" and sys.version_info >= (3, 11), "requires macOS and Python 3.11+")
        for name in ("installed", "config_dir", "backup_dir", "app"):
            if (path := getattr(args, name)) is not None:
                setattr(args, name, safe_path(path))
        if args.operation in ("backup", "swap", "rollback"):
            with installation_lock(args.installed.parent):
                run_upgrade(args, report)
        else:
            run_upgrade(args, report)
    except (Refused, OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError, plistlib.InvalidFileException) as error:
        report["blockers"].append(str(error))
    report["ok"] = not report["blockers"]
    print(json.dumps(report, indent=2, sort_keys=True))
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
