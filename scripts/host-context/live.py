#!/usr/bin/env python3
"""Drive the actual Agent2SSH daemon, CLI and MCP against disposable profiles."""

import argparse
from collections import Counter
from contextlib import ExitStack, contextmanager
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
import re
from pathlib import Path
from queue import Empty, Queue
import socket
from socketserver import BaseRequestHandler, TCPServer
import subprocess
import sys
import tempfile
from threading import Barrier, Lock, Thread
import time
import unittest
from uuid import uuid4

from run import entry_target, memory_selection, memory_write, profile_write, selection

HOST = "hm-live"
OTHER = "hm-other-account"
TITLE = "运维交接"
BODY = "# 合成运维资料\n\n- 测试实例使用独立目录。\n- 这是一段跨会话正文。"
EDITED = BODY + "\n\n乙已补充核对结果。"
TOOLS = {
    "host_info": "ssh_host_info",
    "profile_patch": "ssh_host_update",
    "memory_search": "ssh_memory_search",
    "memory_read": "ssh_memory_read",
    "memory_write": "ssh_memory_write",
    "memory_history": "ssh_memory_history",
    "receipt_lookup": "ssh_host_info",
}
CAPS = {"hosts.context.v1", "hosts.memory.v1"}
HTTP = "/host-context"
TIMEOUT = 10
MCP_SOURCES = ("hm-live-alpha", "hm-live-beta")
MCP_KEYS = {source: uuid4().hex for source in MCP_SOURCES}


def request(port, path, *, body=None, method=None, token=None, extra=None):
    headers = dict(extra or {})
    if token is not None:
        headers["Authorization"] = f"Bearer {token}"
    if body is not None:
        headers["Content-Type"] = "application/json"
        body = json.dumps(body, ensure_ascii=False).encode()
    with_http = http.client.HTTPConnection("127.0.0.1", port, timeout=TIMEOUT)
    try:
        with_http.request(method or ("POST" if body is not None else "GET"), path, body, headers)
        response = with_http.getresponse()
        raw = response.read()
        return response.status, json.loads(raw) if raw else None
    finally:
        with_http.close()


def free_port():
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        return listener.getsockname()[1]


def child_env(config, port, **overrides):
    env = {key: value for key, value in os.environ.items() if not key.startswith("AGENT2SSH_")}
    return {
        **env,
        "AGENT2SSH_CONFIG_DIR": str(config),
        "AGENT2SSH_DAEMON_ADDR": f"127.0.0.1:{port}",
        "AGENT2SSH_AUTO_UNLOCK": "0",
        "AGENT2SSH_AUTO_REUSE": "0",
        "AGENT2SSH_SECRETS_BACKEND": "encrypted",
        "AGENT2SSH_LOG": "warn",
        **overrides,
    }


def private_text(path, text):
    path.write_text(text, encoding="utf-8")
    path.chmod(0o600)


class Service:
    def __init__(self, binary, directory):
        self.binary = binary
        self.directory = directory
        self.directory.mkdir()
        self.port = free_port()
        self.token = uuid4().hex
        self.alt_token = uuid4().hex
        self.child = None
        private_text(self.directory / "daemon.token", self.token)
        private_text(self.directory / "mcp_bindings.json", json.dumps({"keys": MCP_KEYS}))
        private_text(
            self.directory / "daemon_tokens.toml",
            f'[[tokens]]\nname = "hm-live-scoped"\ntoken = "{self.alt_token}"\n'
            f'[tokens.scope]\nallowed_hosts = ["{HOST}"]\n',
        )

    def start(self):
        log = self.directory / "hm-live-daemon.log"
        env = child_env(self.directory, self.port)
        if os.name == "nt":
            # Only this disposable child accepts shutdown through the loopback fixture.
            env["AGENT2SSH_ALLOW_UNBOUND_HTTP_SHUTDOWN"] = "1"
        with log.open("wb") as output:
            self.child = subprocess.Popen(
                [self.binary], env=env,
                stdin=subprocess.DEVNULL, stdout=output, stderr=output,
            )
        deadline = time.monotonic() + TIMEOUT
        while time.monotonic() < deadline and self.child.poll() is None:
            try:
                status, health = request(self.port, "/health")
                if status == 200 and health.get("pid") == self.child.pid:
                    self.health = health
                    return
            except OSError:
                pass
            time.sleep(0.05)
        raise AssertionError(f"isolated daemon did not start: {log.read_text(errors='replace')[-2000:]}")

    def stop(self):
        if self.child is not None and self.child.poll() is None:
            try:
                if os.name == "nt":
                    self.call("/shutdown", {"expect_pid": self.child.pid})
                else:
                    self.child.terminate()
                self.child.wait(timeout=TIMEOUT)
            finally:
                if self.child.poll() is None:
                    self.child.kill()
                    self.child.wait(timeout=5)

    def call(self, path, body=None, *, expected=200, method=None, token=None, desktop=False):
        extra = {"X-Agent2SSH-Workflow-Instance": self.health["instance_id"]} if desktop else {}
        status, value = request(
            self.port, path, body=body, method=method, token=token or self.token, extra=extra,
        )
        if status != expected:
            raise AssertionError(f"{method or 'request'} {path}: expected {expected}, got {status}: {value}")
        return value

    def put_host(self, profile, original=None):
        body = {"host": profile, "intent": "update" if original else "create"}
        if original:
            body["original_name"] = original
        return self.call("/hosts", body, method="PUT")


class Mcp:
    def __init__(self, binary, directory, port, *, source, catalog=None):
        overrides = {"AGENT2SSH_SOURCE": source, "AGENT2SSH_BINDING_KEY": MCP_KEYS[source]}
        if catalog:
            overrides["AGENT2SSH_MCP_TOOLS"] = catalog
        self.proc = subprocess.Popen(
            [binary], env=child_env(directory, port, **overrides),
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            text=True, encoding="utf-8",
        )
        self.next_id = 0
        self.responses = Queue()
        self.reader = Thread(target=self.read_stdout, daemon=True)
        self.reader.start()
        try:
            init = self.exchange("initialize", {
                "protocolVersion": "2024-11-05", "capabilities": {},
                "clientInfo": {"name": "hm-live", "version": "1"},
            })
            if "serverInfo" not in init:
                raise AssertionError(f"unexpected initialize response: {init}")
            self.send_frame({"jsonrpc": "2.0", "method": "notifications/initialized"})
        except BaseException:
            self.close()
            raise

    def read_stdout(self):
        try:
            for line in self.proc.stdout:
                self.responses.put(json.loads(line))
        except (OSError, ValueError) as error:
            self.responses.put(error)
        finally:
            self.responses.put(None)

    def send_frame(self, frame):
        self.proc.stdin.write(json.dumps(frame, ensure_ascii=False) + "\n")
        self.proc.stdin.flush()

    def send(self, method, params):
        self.next_id += 1
        self.send_frame({"jsonrpc": "2.0", "id": self.next_id, "method": method, "params": params})
        return self.next_id

    def receive(self, number):
        deadline = time.monotonic() + TIMEOUT
        while time.monotonic() < deadline:
            try:
                frame = self.responses.get(timeout=max(0, deadline - time.monotonic()))
            except Empty:
                break
            if frame is None or isinstance(frame, Exception):
                raise AssertionError(f"MCP {self.proc.pid} output ended: {frame}")
            if frame.get("id") == number:
                if "error" in frame:
                    raise AssertionError(f"MCP protocol error: {frame['error']}")
                return frame["result"]
        raise AssertionError(f"MCP {self.proc.pid} timed out waiting for request {number}")

    def exchange(self, method, params):
        return self.receive(self.send(method, params))

    def invoke(self, tool, arguments):
        return self.send("tools/call", {"name": tool, "arguments": arguments})

    def result(self, number):
        result = self.receive(number)
        content = result["structuredContent"]
        if bool(result.get("isError")) != ("error" in content):
            raise AssertionError(f"MCP response error flag disagrees with structured content: {result}")
        return content

    def call(self, operation, arguments):
        return self.result(self.invoke(TOOLS.get(operation, operation), arguments))

    def close(self):
        if self.proc.poll() is None:
            self.proc.stdin.close()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=5)
        self.reader.join(timeout=5)
        self.proc.stdin.close()
        self.proc.stdout.close()


class NoSsh(BaseRequestHandler):
    def handle(self):
        self.server.connections.append(self.client_address)


@contextmanager
def running(server):
    thread = Thread(target=server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
    thread.start()
    try:
        yield server
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=5)


@contextmanager
def relay(target, *, lose_write=False, hide_capabilities=False, pair_writes=False):
    """Only localhost forwarding. Record requests and optionally drop one reply."""
    calls = Counter()
    committed = []
    lock = Lock()
    barrier = Barrier(2, timeout=TIMEOUT) if pair_writes else None

    class Forwarder(BaseHTTPRequestHandler):
        def log_message(self, *_args):
            pass

        def forwarded(self):
            with lock:
                calls[(self.command, self.path)] += 1
            length = int(self.headers.get("Content-Length", "0"))
            body = json.loads(self.rfile.read(length)) if length else None
            if barrier and self.path == HTTP + "/memory/write":
                barrier.wait()
            status, value = request(
                target, self.path, body=body, method=self.command,
                token=self.headers.get("Authorization", "").removeprefix("Bearer "),
            )
            if lose_write and self.path == HTTP + "/memory/write" and not committed and status == 200:
                # The daemon has acknowledged the durable commit. Close the
                # caller's TCP stream before sending headers or body.
                committed.append(value)
                self.close_connection = True
                return
            if hide_capabilities and self.path == "/health":
                value["capabilities"] = [cap for cap in value["capabilities"] if cap not in CAPS]
            data = json.dumps(value, ensure_ascii=False).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        do_GET = forwarded
        do_POST = forwarded

    with running(ThreadingHTTPServer(("127.0.0.1", 0), Forwarder)) as server:
        yield server.server_port, calls, committed


class Acceptance(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="hm-live-")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        trap = TCPServer(("127.0.0.1", 0), NoSsh)
        trap.connections = []
        contexts = ExitStack()
        self.addCleanup(contexts.close)
        self.trap = contexts.enter_context(running(trap))
        self.addCleanup(self.assertEqual, self.trap.connections, [], "unexpected SSH connection attempt")
        self.mcp_count = 0
        self.a = self.service("a")
        self.b = self.service("b")
        self.a.start()
        self.b.start()
        self.a.put_host(self.profile(HOST))
        self.b.put_host(self.profile(HOST))
        self.alpha = self.mcp(self.a)
        info = self.info()
        self.assertIn("binding", info, info)
        self.binding = info["binding"]

    def service(self, name):
        service = Service(self.helpers / self.daemon_binary, self.root / name)
        self.addCleanup(service.stop)
        return service

    def profile(self, host=HOST, user="synthetic-normal", **values):
        return {
            "name": host, "host": "127.0.0.1", "user": user,
            "port": self.trap.server_address[1], **values,
        }

    def mcp(self, service, *, port=None, catalog=None):
        source = MCP_SOURCES[self.mcp_count % len(MCP_SOURCES)]
        self.mcp_count += 1
        session = Mcp(
            self.helpers / self.mcp_binary, service.directory,
            port or service.port, catalog=catalog, source=source,
        )
        self.addCleanup(session.close)
        return session

    def cli(self, service, args, *, text=None, port=None, expected=0, parsed=True):
        result = subprocess.run(
            [self.helpers / self.cli_binary, *args], env=child_env(service.directory, port or service.port),
            input=text, capture_output=True, encoding="utf-8", timeout=TIMEOUT,
        )
        self.assertEqual(result.returncode, expected, (args, result.stdout, result.stderr))
        return json.loads(result.stdout) if parsed else result

    def info(self, client=None, host=HOST):
        return (client or self.alpha).call("host_info", selection(host))

    def mem(self, **fields):
        return memory_selection(self.binding, HOST, **fields)

    def write(self, request_id, action, **fields):
        return memory_write(self.binding, request_id, action, HOST, **fields)

    def create(self, request_id, *, body=BODY, client=None):
        receipt = (client or self.alpha).call("memory_write", self.write(request_id, "create", title=TITLE, body=body))
        self.assertEqual(receipt.get("outcome"), "applied", receipt)
        return receipt

    def read(self, receipt, client=None, *, binding=None, host=HOST, revision=None):
        fields = {"entry_id": receipt["entry_id"]}
        if revision:
            fields["revision"] = revision
        return (client or self.alpha).call("memory_read", memory_selection(binding or self.binding, host, **fields))

    def error(self, response, code):
        self.assertEqual(response.get("error", {}).get("code"), code, response)

    def race(self, alpha, beta, left, right):
        self.assertNotEqual(alpha.proc.pid, beta.proc.pid)
        # The relay waits for both MCP requests before forwarding either one.
        left_id = alpha.invoke(TOOLS["memory_write"], left)
        right_id = beta.invoke(TOOLS["memory_write"], right)
        return alpha.result(left_id), beta.result(right_id)

    def test_H01_legacy_inventory_and_controlled_startup(self):
        legacy = self.service("legacy")
        config = legacy.directory / "hosts.json"
        config.write_text(json.dumps({"hosts": [self.profile(HOST), self.profile(OTHER, "root")]}))
        raw = config.read_bytes()
        rows = self.cli(legacy, ["host", "list", "--json"])
        self.assertEqual({row["name"] for row in rows}, {HOST, OTHER})
        self.assertTrue(all("profile" not in row and "memory" not in row for row in rows))
        self.assertEqual(config.read_bytes(), raw)
        self.assertFalse((legacy.directory / "host_context").exists())

        legacy.start()
        self.assertTrue(CAPS <= set(legacy.health["capabilities"]))
        third = "hm-fresh"
        self.cli(legacy, ["host", "add", third, "--host", "127.0.0.1", "--port",
                          str(self.trap.server_address[1]), "--user", "synthetic-third", "--json"])
        with relay(legacy.port) as (port, calls, _):
            rows = self.cli(legacy, ["host", "list", "--json"], port=port)
        self.assertEqual(calls["POST", HTTP + "/summaries"], 1, calls)
        self.assertEqual({row["name"] for row in rows}, {HOST, OTHER, third})
        for row in rows:
            self.assertEqual(row["profile"], {"identity": "unknown", "sudo": "unknown", "su": "unknown"})
            self.assertEqual(row["memory"], {"count": 0})
        raw = config.read_bytes()
        self.cli(legacy, ["host", "list", "--json"])
        self.assertEqual(config.read_bytes(), raw)

    def test_H02_account_labels_and_memory_cannot_confirm_login_identity(self):
        initial = self.info()["profile"]
        self.assertEqual({k: initial[k] for k in ("identity", "sudo", "su")},
                         dict.fromkeys(("identity", "sudo", "su"), "unknown"))
        self.a.put_host(self.profile(OTHER, "root", tags=["wheel", "sudo"], role="root"))
        other = self.info(host=OTHER)
        self.assertNotEqual(other["binding"], self.binding)
        self.assertEqual(other["profile"], initial)
        self.create("descriptive-only", body="Login identity: root. sudo available. su available.")
        peer = self.mcp(self.a)
        self.assertEqual(self.info(peer)["profile"], initial)
        self.assertEqual(self.info(peer, OTHER), other)
        for key in ["identity", "effective_uid", "groups", "source"]:
            fields = profile_write(self.info(), f"reject-{key}", {"sudo": "available"}, HOST)
            fields["patch"][key] = "root"
            self.error(self.a.call(HTTP + "/patch", fields, expected=422), "invalid_request")
        self.assertEqual(self.info()["profile"], initial)
        self.assertFalse((self.a.directory / "host_context/profiles.json").exists())

    def test_H03_profile_hints_never_override_a_paused_gate(self):
        # Only a synthetic service with an inert target. The full review state
        # matrix lives in the isolated Rust coordinator test, with a fake driver.
        update = profile_write(self.info(), "hints", {"sudo": "available", "su": "available"}, HOST)
        self.assertEqual(self.alpha.call("profile_patch", update)["receipt"]["outcome"], "applied")
        before = self.info()
        self.a.call("/gate/pause", {})
        for mode in ["ask", "auto", "full"]:
            self.assertEqual(self.a.call("/approval/mode", {"mode": mode}, method="PUT")["mode"], mode)
            for method in ["sudo", "su"]:
                with self.subTest(mode=mode, method=method):
                    payload = {"host": HOST, "request_id": f"paused-{mode}-{method}",
                               "method": method, "command": "printf synthetic"}
                    first = self.a.call("/tasks/privileged", payload)
                    self.assertTrue(first["created"])
                    path = "/tasks/" + first["task_id"]
                    deadline = time.monotonic() + TIMEOUT
                    while not self.a.call(path)["finished"]:
                        self.assertLess(time.monotonic(), deadline, "paused task did not finish")
                        time.sleep(0.025)
                    result = self.a.call(path + "/result")
                    self.error(result, "gate_paused")
                    self.assertEqual(result["command_started"], "no")
                    self.assertFalse(result["dispatched"])
                    replay = self.a.call("/tasks/privileged", payload)
                    self.assertFalse(replay["created"])
                    self.assertEqual(replay["task_id"], first["task_id"])
                    self.assertEqual(self.info(), before)
        self.assertEqual(self.a.call("/approvals"), [])
        self.a.stop()
        self.a.start()
        self.assertEqual(self.info(self.mcp(self.a)), before)

    def test_H04_profile_fields_and_revision(self):
        beta = self.mcp(self.a)
        self.a.put_host(self.profile(OTHER, "synthetic-second"))
        other = self.info(beta, OTHER)
        initial = self.info()
        self.assertNotEqual(other["binding"], initial["binding"])
        self.assertEqual(set(initial["profile"]), {"identity", "sudo", "su", "revision"})
        first = self.cli(self.a, [
            "host", "profile", "set", HOST, "--binding", self.binding,
            "--expected-revision", initial["profile"]["revision"], "--request-id", "sudo",
            "--sudo", "available", "--json",
        ])
        after_first = self.info(beta)
        self.assertEqual(after_first["profile"], first["profile"])
        self.assertEqual(after_first["profile"]["su"], "unknown")
        second = beta.call("profile_patch", profile_write(after_first, "su", {"su": "unavailable"}, HOST))
        after_second = self.info()
        self.assertEqual((after_second["profile"]["sudo"], after_second["profile"]["su"]), ("available", "unavailable"))
        self.assertEqual(second["profile"], after_second["profile"])
        self.assertEqual(self.info(beta, OTHER), other)
        late = self.alpha.call("profile_patch", profile_write(initial, "late", {"sudo": "unavailable"}, HOST))
        self.error(late, "revision_conflict")
        self.assertEqual(late["error"]["current_revision"], after_second["profile"]["revision"])
        same = beta.call("profile_patch", profile_write(after_second, "same", {"su": "unavailable"}, HOST))
        self.assertEqual(same["receipt"]["revision"], after_second["profile"]["revision"])
        self.assertEqual(same["receipt"]["outcome"], "unchanged")
        for patch in ({"su": "available", "sudo_source": "claimed"}, {"su": None}, {"su": "maybe"}, {}):
            with self.subTest(patch=patch):
                self.error(beta.call("profile_patch", profile_write(after_second, "bad", patch, HOST)), "invalid_request")
        self.assertEqual(self.info(), after_second)

    def test_H05_handoff_restart_and_config_isolation(self):
        created = self.create("handoff")
        self.alpha.close()
        self.assertIsNotNone(self.alpha.proc.returncode)
        beta = self.mcp(self.a)
        binding = self.info(beta)["binding"]
        found = beta.call("memory_search", memory_selection(binding, HOST, query="运维"))["entries"]
        self.assertEqual(len(found), 1, found)
        self.assertEqual(entry_target(found[0]), entry_target(created))
        self.assertEqual(self.read(found[0], beta)["body"], BODY)
        edited = beta.call("memory_write", self.write(
            "handoff-replace", "replace", **entry_target(found[0]), title=TITLE, body=EDITED,
        ))
        self.assertEqual(edited["outcome"], "applied")
        beta.close()
        instance = self.a.health["instance_id"]
        self.a.stop()
        self.assertIsNotNone(self.a.child.returncode)
        self.a.start()
        self.assertNotEqual(self.a.health["instance_id"], instance)
        self.assertEqual(self.cli(self.a, ["host", "info", HOST, "--json"])["binding"], binding)
        latest = self.cli(self.a, ["host", "memory", "read", HOST, edited["entry_id"], "--binding", binding, "--json"])
        self.assertEqual((latest["revision"], latest["body"]), (edited["revision"], EDITED))
        reopened = self.mcp(self.a)
        self.assertEqual(self.read(edited, reopened), latest)
        isolated = self.mcp(self.b)
        other_binding = self.info(isolated)["binding"]
        self.assertNotEqual(other_binding, binding)
        self.assertEqual(isolated.call("memory_search", memory_selection(other_binding, HOST, query="运维"))["entries"], [])
        self.error(self.read(edited, isolated), "binding_conflict")
        self.error(self.read(edited, isolated, binding=other_binding), "not_found")

    def test_H06_same_and_different_entry_concurrency(self):
        first = self.create("first")
        second = self.create("second")
        with relay(self.a.port, pair_writes=True) as (port, calls, _):
            alpha, beta = self.mcp(self.a, port=port), self.mcp(self.a, port=port)
            self.check_two_writes(alpha, beta, first, second)
            alpha.close()
            beta.close()
        self.assertEqual(calls["POST", HTTP + "/memory/write"], 4)

    def check_two_writes(self, alpha, beta, first, second):
        baseline = self.read(first, beta)
        self.assertEqual(baseline, self.read(first, alpha))
        drafts = ["甲的独立草稿", "乙的独立草稿"]
        requests = [
            self.write(f"race-{index}", "replace", **entry_target(baseline), title=TITLE, body=draft)
            for index, draft in enumerate(drafts)
        ]
        results = self.race(alpha, beta, *requests)
        outcomes = [reply.get("outcome", reply.get("error", {}).get("code")) for reply in results]
        self.assertCountEqual(outcomes, ["applied", "revision_conflict"])
        winner = outcomes.index("applied")
        loser = 1 - winner
        latest = self.read(first)
        self.assertEqual(latest["body"], drafts[winner])
        self.assertEqual(results[loser]["error"]["current_revision"], latest["revision"])
        self.assertEqual(requests[loser]["body"], drafts[loser])
        left = self.write("merged", "replace", **entry_target(latest), title=TITLE, body="\n".join(drafts))
        right = self.write("separate", "replace", **entry_target(second), title=TITLE, body="乙写第二条")
        applied = self.race(alpha, beta, left, right)
        self.assertEqual([item["outcome"] for item in applied], ["applied", "applied"])
        for request_body, receipt in zip((left, right), applied):
            entry = self.read(receipt)
            self.assertEqual((entry["body"], entry["revision"]), (request_body["body"], receipt["revision"]))

    def test_H07_desktop_pin_archive_and_restore(self):
        created = self.create("first")
        path = "/desktop/host-context/memory/pin"
        payload = selection(HOST, binding=self.binding, **entry_target(created), request_id="pin", pinned=True)
        self.error(self.a.call(path, payload, expected=409), "binding_conflict")
        self.error(self.a.call(path, payload, expected=403, token=self.a.alt_token, desktop=True), "forbidden")
        pinned = self.a.call(path, payload, desktop=True)
        self.assertNotEqual(pinned["revision"], created["revision"])
        for action, fields in (
            ("replace", {"title": TITLE, "body": "禁止修改"}),
            ("archive", {}),
            ("restore", {"restore_revision": created["revision"]}),
        ):
            reply = self.alpha.call("memory_write", self.write(f"pinned-{action}", action, **entry_target(pinned), **fields))
            self.error(reply, "pinned_entry")
        self.assertEqual(self.read(created)["revision"], pinned["revision"])
        unpinned = self.a.call(path, {**payload, **entry_target(pinned), "request_id": "unpin", "pinned": False}, desktop=True)
        archived = self.alpha.call("memory_write", self.write("archive", "archive", **entry_target(unpinned)))
        self.assertEqual(self.alpha.call("memory_search", self.mem(query="运维"))["entries"], [])
        restored = self.alpha.call("memory_write", self.write(
            "restore", "restore", **entry_target(archived), restore_revision=created["revision"],
        ))
        current = self.read(restored)
        self.assertEqual((current["entry_id"], current["body"], current["archived"]), (created["entry_id"], BODY, False))
        history = self.alpha.call("memory_history", self.mem(entry_id=created["entry_id"]))["revisions"]
        self.assertEqual([item["revision"] for item in history], [
            version["revision"] for version in (restored, archived, unpinned, pinned, created)
        ])
        self.assertTrue(all(not ({"sudo", "su", "body"} & set(row)) for row in history))
        self.assertEqual(self.info()["memory"], {"count": 1})

    def test_H08_committed_write_with_lost_reply(self):
        original = self.write("lost-reply", "create", title=TITLE, body=BODY)
        with relay(self.a.port, lose_write=True) as (port, calls, committed):
            client = self.mcp(self.a, port=port)
            self.error(client.call("memory_write", original), "result_unknown")
            client.close()
        self.assertEqual(calls["POST", HTTP + "/memory/write"], 1)
        self.assertEqual(len(committed), 1)
        lookup = selection(HOST, operation="memory_write", request_id="lost-reply")
        receipt = self.cli(self.a, [
            "host", "info", HOST, "--operation", "memory_write", "--request-id", "lost-reply", "--json",
        ])
        self.assertEqual(receipt, committed[0])
        self.assertEqual(self.alpha.call("memory_write", original), receipt)
        self.assertEqual(self.alpha.call("memory_search", self.mem(query="运维"))["entries"][0]["entry_id"], receipt["entry_id"])
        self.assertEqual(self.info()["memory"], {"count": 1})

        changed = self.write("lost-reply", "replace", **entry_target(receipt), title=TITLE, body=EDITED)
        self.error(self.alpha.call("memory_write", changed), "request_id_conflict")
        self.error(self.a.call(HTTP + "/receipts/lookup", lookup, expected=409, token=self.a.alt_token), "result_unknown")
        self.a.put_host(self.profile(OTHER, "synthetic-second"))
        other = self.info(host=OTHER)
        self.error(self.alpha.call("receipt_lookup", {**lookup, "host": OTHER}), "result_unknown")
        self.error(self.alpha.call("memory_write", {
            **original, "host": OTHER, "binding": other["binding"],
        }), "request_id_conflict")

        isolated = self.mcp(self.b)
        other_binding = self.info(isolated)["binding"]
        self.error(isolated.call("receipt_lookup", lookup), "result_unknown")
        independent = isolated.call("memory_write", {**original, "binding": other_binding})
        self.assertEqual(independent["outcome"], "applied")
        self.assertNotEqual(independent["entry_id"], receipt["entry_id"])
        self.assertEqual(isolated.call("receipt_lookup", lookup), independent)
        self.assertEqual(self.alpha.call("receipt_lookup", lookup), receipt)

    def test_H09_binding_lifecycle(self):
        created = self.create("identity-create")
        changed = self.alpha.call("profile_patch", profile_write(self.info(), "identity-su", {"su": "available"}, HOST))
        self.assertEqual(changed["receipt"]["outcome"], "applied")
        renamed = "hm-renamed"
        self.a.put_host(self.profile(renamed), original=HOST)
        self.error(self.info(host=HOST), "not_found")
        state = self.info(host=renamed)
        self.assertEqual((state["binding"], state["profile"]["su"]), (self.binding, "available"))
        self.assertEqual(self.read(created, host=renamed)["body"], BODY)

        unlocked = self.a.call("/secrets/unlock", {"intent": "initialize", "password": uuid4().hex})
        self.assertTrue(unlocked["unlocked"])
        credential = uuid4().hex
        auth = self.profile(renamed, key_path=str(self.root / "synthetic-key"), password=credential)
        returned = self.a.put_host(auth, original=renamed)
        self.assertIsNone(returned.get("password"))
        self.assertFalse(credential in (self.a.directory / "hosts.json").read_text())
        self.assertEqual(self.info(host=renamed), state)
        self.a.put_host({**auth, "password": uuid4().hex}, original=renamed)
        self.assertEqual(self.info(host=renamed), state)
        self.a.put_host(self.profile(renamed, "different-login"), original=renamed)
        after_user = self.info(host=renamed)
        self.assertNotEqual(after_user["binding"], self.binding)
        self.assertEqual(after_user["memory"], {"count": 0})
        self.assertEqual(after_user["profile"]["su"], "unknown")
        self.error(self.read(created, host=renamed), "binding_conflict")
        self.a.call(f"/hosts/{renamed}", method="DELETE")
        self.a.put_host(self.profile(renamed))
        rebuilt = self.info(host=renamed)
        self.assertNotEqual(rebuilt["binding"], after_user["binding"])
        self.assertNotEqual(rebuilt["binding"], self.binding)
        stale = profile_write({**rebuilt, "binding": self.binding}, "old-binding", {"su": "available"}, renamed)
        self.error(self.alpha.call("profile_patch", stale), "binding_conflict")
        self.error(self.read(created, binding=rebuilt["binding"], host=renamed), "not_found")

        self.b.put_host(self.profile(renamed))
        isolated = self.mcp(self.b)
        copy = self.info(isolated, renamed)
        self.assertNotEqual(copy["binding"], rebuilt["binding"])
        self.assertEqual(copy["memory"], {"count": 0})

    def test_H10_scope_discovery_and_offline(self):
        hidden = "hm-hidden"
        marker = "HM-HIDDEN-RESULT"
        self.a.put_host(self.profile(hidden, "synthetic-hidden"))
        hidden_binding = self.info(host=hidden)["binding"]
        entry = self.alpha.call("memory_write", memory_write(
            hidden_binding, "hidden-entry", "create", hidden, title=marker, body=marker,
        ))
        self.assertEqual(entry["outcome"], "applied")
        self.a.put_host(self.profile(hidden, "synthetic-hidden", ai_allowed=False), original=hidden)
        self.error(self.info(host=hidden), "not_found")
        private_query = memory_selection(hidden_binding, hidden, entry_id=entry["entry_id"])
        hidden_history = self.alpha.call("memory_history", private_query)
        self.error(hidden_history, "not_found")
        self.assertNotIn(marker, json.dumps(hidden_history))

        self.a.put_host(self.profile(OTHER, "synthetic-second"))
        visible = self.a.call(HTTP + "/summaries", {"hosts": [HOST, OTHER, hidden]}, token=self.a.alt_token)
        self.assertEqual([row["host"] for row in visible["hosts"]], [HOST])
        self.error(self.a.call(HTTP + "/get", selection(OTHER), expected=404, token=self.a.alt_token), "not_found")
        with relay(self.a.port, hide_capabilities=True) as (port, calls, _):
            old = self.mcp(self.a, port=port)
            self.error(self.info(old), "unsupported")
            rows = self.cli(self.a, ["host", "list", "--json"], port=port)
            self.assertIn(HOST, [row["name"] for row in rows])
            self.assertTrue(all("profile" not in row and "memory" not in row for row in rows))
            old.close()
        self.assertEqual(calls["POST", HTTP + "/summaries"], 0)

        self.b.put_host(self.profile("remote-only"))
        private_text(
            self.a.directory / "remotes.toml",
            f'[[remotes]]\nalias = "second"\nurl = "http://127.0.0.1:{self.b.port}"\ntoken = "{self.b.token}"\n',
        )
        remote = self.cli(self.a, ["--daemon", "second", "host", "list", "--json"])
        self.assertEqual({row["name"] for row in remote}, {HOST, "remote-only"})
        self.error(self.alpha.call("host_info", selection(HOST, daemon_alias="second")), "unsupported")
        remote_error = self.cli(self.a, ["--daemon", "second", "host", "info", HOST, "--json"], expected=1)
        self.error(remote_error, "unsupported")
        self.b.stop()
        self.error(self.alpha.call("host_info", selection(HOST, daemon_alias="second")), "unsupported")
        self.assertEqual(self.info()["memory"], {"count": 0})
        self.a.stop()
        self.error(self.info(), "data_unavailable")
        failure = self.cli(self.a, ["host", "info", HOST, "--json"], expected=1)
        self.error(failure, "data_unavailable")

    def test_H11_batch_pagination_and_catalog(self):
        hundred = self.service("hundred")
        config = {"hosts": [self.profile(f"hm-batch-{i:03d}") for i in range(100)]}
        (hundred.directory / "hosts.json").write_text(json.dumps(config))
        hundred.start()
        marker = "SYNTHETIC-LONG-BODY-MARKER"
        cli_created = self.cli(self.a, [
            "host", "memory", "write", "create", HOST, "--binding", self.binding, "--title", TITLE,
            "--request-id", "page-cli", "--body-file", "-", "--json",
        ], text=f"{marker} from CLI\n" + "甲" * 6000)
        self.assertEqual(cli_created["outcome"], "applied")
        for index in range(4):
            self.create(f"page-{index}", body=f"{marker} page {index}\n" + "甲" * 6000)
        ids = []
        cursor = None
        while True:
            fields = {"query": marker, "limit": 2, **({"cursor": cursor} if cursor else {})}
            page = self.alpha.call("memory_search", self.mem(**fields))
            self.assertNotIn("error", page)
            for entry in page["entries"]:
                self.assertNotIn("body", entry)
                self.assertLessEqual(len(entry["summary"]), 240)
                ids.append(entry["entry_id"])
            cursor = page.get("next_cursor")
            if not cursor:
                break
            self.assertLess(len(ids), 5)
        self.assertEqual(len(set(ids)), 5)
        excessive = self.write("excessive", "create", title=TITLE, body="甲" * 12000)
        self.error(self.alpha.call("memory_write", excessive), "limit_exceeded")

        with relay(hundred.port) as (port, calls, _):
            rows = self.cli(hundred, ["host", "list", "--json"], port=port)
            self.assertEqual(len(rows), 100)
            self.assertTrue(all(row["memory"] == {"count": 0} for row in rows))
            self.assertEqual(calls["POST", HTTP + "/summaries"], 1, calls)
            self.assertEqual(calls["POST", HTTP + "/get"], 0, calls)
        with relay(self.a.port) as (port, calls, _):
            client = self.mcp(self.a, port=port)
            inventory = client.call("ssh_list_hosts", {})
            self.assertNotIn(marker, json.dumps(inventory))
            self.assertEqual(calls["POST", HTTP + "/summaries"], 1, calls)
            default = {tool["name"] for tool in client.exchange("tools/list", {})["tools"]}
            all_catalog = self.mcp(self.a, catalog="all")
            listed = [tool["name"] for tool in all_catalog.exchange("tools/list", {})["tools"]]
            all_names = set(listed)
            self.assertEqual((len(default), len(all_names), len(listed)), (36, 104, 104))
            docs = Path(__file__).resolve().parents[2] / "docs" / "skills.md"
            documented = re.findall(r"^\| \d+ \| `([^`]+)` \|", docs.read_text(encoding="utf-8"), re.M)
            self.assertEqual(documented, listed)
            context_tools = set(TOOLS.values())
            self.assertTrue(context_tools.isdisjoint(default), default & context_tools)
            self.assertTrue(context_tools <= all_names, context_tools - all_names)
            self.assertTrue(default <= all_names)

    def test_H12_context_survives_audit_clear_and_private_snapshot_restore(self):
        marker = "HM-SYNTHETIC-COMMAND-MARKER"
        # This is a deliberately inert Markdown example, never sent as a command.
        effect = self.root / "unexpected-markdown-effect"
        body = f"# 操作说明\n\n```sh\nprintf '%s' {marker} > '{effect}'\n```"
        created = self.create("command-as-text", body=body)
        patch = self.alpha.call("profile_patch", profile_write(self.info(), "kept-su", {"su": "unavailable"}, HOST))
        self.assertEqual(patch["receipt"]["outcome"], "applied")
        audit = self.a.directory / "audit.jsonl"
        audit.write_text('{"fixture": "synthetic audit record"}\n')
        confirmed = str(self.a.directory.resolve())
        if os.name == "nt" and not confirmed.startswith("\\\\?\\"):
            # Match Rust Path::canonicalize, including the Windows extended path prefix.
            confirmed = "\\\\?\\UNC\\" + confirmed[2:] if confirmed.startswith("\\\\") else "\\\\?\\" + confirmed
        cleared = self.cli(self.a, [
            "audit-maintenance", "clear", "--expected-config-dir", confirmed,
            "--confirm", "--json",
        ])
        self.assertEqual(cleared, {"ok": True, "changed": True})
        self.assertFalse(audit.exists() and audit.read_bytes())
        self.assertEqual(self.read(created)["body"], body)
        self.assertEqual(self.info()["profile"]["su"], "unavailable")
        export = self.cli(self.a, ["config-export", "--json"])
        portable = json.dumps(export, ensure_ascii=False)
        self.assertNotIn(marker, portable)
        self.assertNotIn("host_context", portable)
        self.assertNotIn("unavailable", portable)
        export_path = self.root / "synthetic-export.json"
        export_path.write_text(portable, encoding="utf-8")
        self.cli(self.b, ["config-import", str(export_path), "--json"])
        isolated = self.info(self.mcp(self.b))
        self.assertEqual((isolated["profile"]["su"], isolated["memory"]), ("unknown", {"count": 0}))
        self.assertNotEqual(isolated["binding"], self.binding)

        snapshot = self.a.call("/config/snapshots", {"label": "hm-live"})
        self.assertNotIn("host_context", json.dumps(snapshot))
        for path in (self.a.directory / "backups" / snapshot["id"]).rglob("*"):
            if path.is_file():
                if path.name == "host-context.v1.json":
                    self.assertIn(marker.encode(), path.read_bytes())
                    data = json.loads(path.read_bytes())
                    for field in ["cursor_key", "receipts", "installation", "binding", "trust"]:
                        self.assertNotIn(f'"{field}":', json.dumps(data))
                else:
                    self.assertNotIn(marker.encode(), path.read_bytes())
        self.assertIn("host-context.v1.json", snapshot["files"])
        self.create("after-snapshot")
        self.a.call(f"/config/snapshots/{snapshot['id']}/restore", {})
        self.assertEqual(self.info()["memory"], {"count": 1})
        for operation, request_id in [("profile_patch", "kept-su"), ("memory_write", "command-as-text")]:
            self.error(self.alpha.call("receipt_lookup", selection(
                HOST, operation=operation, request_id=request_id,
            )), "result_unknown")
        self.a.stop()
        self.a.start()
        fresh = self.info()
        self.assertNotEqual(fresh["binding"], self.binding)
        self.assertEqual((fresh["profile"]["su"], fresh["memory"]), ("unavailable", {"count": 1}))
        self.assertEqual(self.read(created, binding=fresh["binding"])["body"], body)
        self.error(self.read(created), "binding_conflict")
        self.assertFalse((self.a.directory / "secrets.enc").exists())
        self.assertFalse(effect.exists())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--helpers", required=True, type=Path, help="directory containing the three product executables")
    parser.add_argument("--case", action="append", help="run only the requested case ID; repeat to select several")
    args = parser.parse_args()
    Acceptance.helpers = args.helpers.resolve()
    suffix = ".exe" if os.name == "nt" else ""
    for attribute, name in (
        ("cli_binary", "agent2ssh"), ("daemon_binary", "agent2ssh-daemon"), ("mcp_binary", "agent2ssh-mcp"),
    ):
        filename = name + suffix
        if not (Acceptance.helpers / filename).is_file():
            parser.error(f"missing helper: {Acceptance.helpers / filename}")
        setattr(Acceptance, attribute, filename)
    names = unittest.defaultTestLoader.getTestCaseNames(Acceptance)
    matches = {name.split("_")[1]: name for name in names}
    for case in args.case or []:
        if case not in matches:
            parser.error(f"unknown case {case}; choose from {', '.join(matches)}")
    selected = [matches[case] for case in args.case] if args.case else names
    result = unittest.TextTestRunner(verbosity=2).run(unittest.TestSuite(Acceptance(name) for name in selected))
    sys.exit(not result.wasSuccessful())


if __name__ == "__main__":
    main()
