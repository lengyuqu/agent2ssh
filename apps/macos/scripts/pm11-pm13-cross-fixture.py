#!/usr/bin/env python3
"""Two-daemon isolated fixture for the PM11–PM13 cross-instance live suite.

Starts two completely separate fixtures (own HOME, config dir, port, synthetic
agent configs, SSH server) and puts a recording HTTP proxy in front of each
daemon. The Swift suite receives both addresses and proxy logs, so it can prove
zero writes on the non-target instance and count exactly-once writes after a
fresh confirmation.
"""
import argparse
import importlib.util
import shutil
import subprocess
import sys
import tempfile
import threading
from contextlib import ExitStack
from pathlib import Path

HERE = Path(__file__).resolve().parent
PROJECT = HERE.parent
_spec = importlib.util.spec_from_file_location("pm1113fixture", HERE / "pm11-pm13-fixture.py")
fixture = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(fixture)
RecordingProxyServer = fixture.RecordingProxyServer


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", default=str(PROJECT / ".build" / "Agent2SSH Native.app"))
    parser.add_argument("--tests", default="PM11PM13CrossInstanceTests")
    args = parser.parse_args()
    app = Path(args.app).resolve()
    if not app.exists():
        sys.exit(f"App not found: {app}")

    root_a = Path(tempfile.mkdtemp(prefix="a2s-p3-cross-a-", dir="/private/tmp"))
    root_b = Path(tempfile.mkdtemp(prefix="a2s-p3-cross-b-", dir="/private/tmp"))
    proxies = []
    try:
        with ExitStack() as stack:
            fx_a = stack.enter_context(fixture.Fixture(app, root_a))
            fx_b = stack.enter_context(fixture.Fixture(app, root_b))
            for fx in (fx_a, fx_b):
                proxy = RecordingProxyServer(fx.root, int(fx.addr.rsplit(":", 1)[1]))
                threading.Thread(target=proxy.serve_forever, daemon=True).start()
                proxies.append(proxy)
            proxy_a, proxy_b = proxies
            print(f"Fixture A profile {fx_a.profile} addr {proxy_a.proxy_addr}", flush=True)
            print(f"Fixture B profile {fx_b.profile} addr {proxy_b.proxy_addr}", flush=True)
            env = dict(fx_a.env)
            env.update(
                AGENT2SSH_CONFIG_DIR=str(fx_a.profile),
                AGENT2SSH_DAEMON_ADDR=proxy_a.proxy_addr,
                AGENT2SSH_NATIVE_CLI=str(app / "Contents/Helpers/agent2ssh"),
                AGENT2SSH_CROSS_A_ROOT=str(fx_a.root),
                AGENT2SSH_CROSS_A_PROFILE=str(fx_a.profile),
                AGENT2SSH_CROSS_A_ADDR=proxy_a.proxy_addr,
                AGENT2SSH_CROSS_B_ROOT=str(fx_b.root),
                AGENT2SSH_CROSS_B_PROFILE=str(fx_b.profile),
                AGENT2SSH_CROSS_B_ADDR=proxy_b.proxy_addr,
                AGENT2SSH_CROSS_APP=str(app),
                AGENT2SSH_CROSS_SCOPED_TOKEN=fx_a.scoped_token,
            )
            result = subprocess.run(
                ["swift", "test", "--package-path", str(PROJECT),
                 "--disable-automatic-resolution", "--filter", args.tests],
                env=env, cwd=str(PROJECT))
            if result.returncode != 0:
                raise SystemExit(result.returncode)
            print(f"CROSS SUITE {args.tests} PASSED")
    finally:
        for proxy in proxies:
            try:
                proxy.shutdown()
                proxy.server_close()
            except OSError:
                pass
        for root in (root_a, root_b):
            shutil.rmtree(root, ignore_errors=True)


if __name__ == "__main__":
    main()
