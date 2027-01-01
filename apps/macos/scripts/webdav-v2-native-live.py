#!/usr/bin/env python3
"""Run the native Swift WebDAV V2 tests against two isolated real daemons."""

import argparse
import os
from pathlib import Path
import subprocess
import sys
import unittest
from uuid import uuid4


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    if sys.version_info < (3, 11):
        parser.error("Python 3.11 or newer is required by the WebDAV fixture")
    parser.add_argument("--helpers", type=Path, required=True, help="Directory with the CLI and daemon builds")
    parser.add_argument("--fixture-repo", type=Path, help="Repository with the shared G4 WebDAV server fixture")
    args = parser.parse_args()
    helpers = args.helpers.resolve()
    macos = Path(__file__).resolve().parents[1]
    repo = args.fixture_repo or macos.parents[1]
    sys.path.insert(0, str(repo.resolve() / "scripts" / "host-context"))

    import live
    from webdav_v2_daemon import Exchange, HOST, Server

    live.TIMEOUT = 45

    class DropFirstReadback(Server):
        def do_GET(self):
            if self.server.fail_read:
                self.server.fail_read = False
                return self.respond(503)
            super().do_GET()

    class NativeExchange(Exchange):
        daemon = "agent2ssh-daemon"

        def native(self, phase):
            environ = os.environ.copy()
            environ.update({
                "WDV16_A_DIR": str(self.a.directory), "WDV16_A_ADDR": f"127.0.0.1:{self.a.port}",
                "WDV16_B_DIR": str(self.b.directory), "WDV16_B_ADDR": f"127.0.0.1:{self.b.port}",
                "WDV16_URL": self.url + "/",
                "WDV16_CLI": str(helpers / "agent2ssh"), "WDV16_LIVE_PHASE": phase,
            })
            subprocess.run(["swift", "test", "--package-path", str(macos), "--skip-build",
                            "--filter", "WebDavDatasetLiveTests"], check=True, env=environ, timeout=180)

        def automatic_changes(self):
            self.native("automatic-changes")
            self.assertEqual(self.writes(), 2, "initial join and a single debounced publication")
            self.apply(self.b, self.plan(self.b, "join"))
            self.assertEqual(self.b.call("/snippets")[0]["command"], "echo last")

        def first_setup(self):
            # Exchange preconfigures both devices. Simulate a fresh client with
            # a new collection so no previously saved credential is available.
            (self.a.directory / "webdav_v2.json").unlink()
            self.native("first-setup")
            self.assertEqual(self.action(self.a, "status")["state"], "in_sync")

        def peer_rotation(self):
            for device in self.a, self.b:
                self.apply(device, self.plan(device, "join"))
            memo = self.add(self.a, "pending before peer rotation")
            self.dav.RequestHandlerClass = DropFirstReadback
            self.dav.lose_readback = True
            self.native("peer-rotation")
            self.assertEqual(self.writes(), 3, "join, original publication and rotation only")
            self.assertEqual(self.read(self.a, memo)["body"], "pending before peer rotation")

        def exercise_native(self):
            self.a.put_host({"name": HOST, "host": "192.0.2.14", "user": "synthetic",
                             "password": uuid4().hex}, original=HOST)
            self.patch(self.a, sudo="available")
            self.add(self.a, "Synthetic native fixture")
            self.b.put_host({"name": "wdv16-unique", "host": "192.0.2.24", "user": "tester"})
            self.native("exchange")
            self.assertEqual(self.writes(), 2, "only the initial publish and independent addition write HEAD")
            secrets = [self.hosts(service)[HOST]["password"] for service in (self.a, self.b)]
            self.assertNotEqual(*secrets)
            self.assertTrue(all(item.startswith("$agent2ssh-secret$:") for item in secrets))
            self.b.stop()
            self.b.start()
            self.native("locked")
            self.assertEqual(self.writes(), 2, "the restarted locked peer made no HEAD writes")

    NativeExchange.helpers = helpers
    result = unittest.TextTestRunner(verbosity=2).run(unittest.TestSuite([NativeExchange("automatic_changes"), NativeExchange("first_setup"), NativeExchange("exercise_native"), NativeExchange("peer_rotation")]))
    return 0 if result.wasSuccessful() else 1


if __name__ == "__main__":
    raise SystemExit(main())
