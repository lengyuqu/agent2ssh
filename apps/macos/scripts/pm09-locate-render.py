#!/usr/bin/env python3
"""PM09-R1 定位截图夹具。

一个真实 daemon + 两条真实审批，渲染审批侧栏与活动页在「收到定位请求」后的
实际界面（筛选被临时揭开、卡片高亮、事件行展开）。

与 pm08-pm10-fixture.py 共用 Fixture 类，隔离边界一致：`a2s-p2b-` 临时目录、
一次性密钥、`security` 打桩、回环 sshd。
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import argparse
import subprocess
import tempfile
import threading
import time

import importlib.util

_here = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("pm0810fixture",
                                              _here / "pm08-pm10-fixture.py")
fixture = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(fixture)

PROJECT = _here.parent


def render(app, out):
    root = tempfile.mkdtemp(prefix="a2s-p2b-", dir="/private/tmp")
    with fixture.Fixture(app, root) as fx:
        for marker in ("A2S_PM08_L1", "A2S_PM08_L2"):
            threading.Thread(
                target=lambda m=marker: fx.request(
                    "POST", "/exec", {"host": "a", "command": f"echo {m}"}),
                daemon=True).start()
        time.sleep(2.0)
        # The activity feed only holds events the *client* received, and the client
        # connects after this script hands over. Keep producing traffic for a few
        # seconds so the render harness has real rows on screen.
        def keep_traffic():
            for i in range(40):
                try:
                    fx.request("POST", "/exec", {"host": "a" if i % 2 == 0 else "b",
                                                 "command": f"echo locate-{i}"})
                except Exception:  # noqa: BLE001
                    return
                time.sleep(0.35)

        threading.Thread(target=keep_traffic, daemon=True).start()
        env = dict(fx.env)
        env["AGENT2SSH_NATIVE_RENDER_DIR"] = str(out.resolve())
        env["AGENT2SSH_P2B_ROOT"] = str(root)
        out.mkdir(parents=True, exist_ok=True)
        command = ["swift", "test", "--package-path", str(PROJECT),
                   "--disable-automatic-resolution", "--filter", "PM09LocateRender"]
        return subprocess.run(command, env=env, cwd=str(PROJECT)).returncode


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", default=str(PROJECT / ".build" / "Agent2SSH Native.app"))
    parser.add_argument("--out", required=True, type=Path)
    args = parser.parse_args()
    app = Path(args.app).resolve()
    if not app.exists():
        sys.exit(f"App not found: {app}")
    sys.exit(render(app, args.out))


if __name__ == "__main__":
    main()
