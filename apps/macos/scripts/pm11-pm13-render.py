#!/usr/bin/env python3
"""PM11 / PM12 / PM13 界面渲染夹具。

一个真实 daemon + 完整隔离的 Agent 集成环境，渲染审批模式（ask / full 警示）、
审阅设置页、专注模式顶部条，以及 Agent 集成页（标准 / 窄窗 / 浅色）。

渲染是**同一视图树的离屏绘制**，不是抓屏；回执里按这个口径记录。

用法：

    python3 -B apps/macos/scripts/pm11-pm13-render.py --app "<app>" --out /tmp/pm11-render
"""
import argparse
import importlib.util
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("pm1113fixture", HERE / "pm11-pm13-fixture.py")
fixture = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(fixture)

PROJECT = HERE.parent


def render(app, out):
    root = tempfile.mkdtemp(prefix="a2s-p3-", dir="/private/tmp")
    with fixture.Fixture(app, root) as fx:
        env = dict(fx.env)
        env["AGENT2SSH_NATIVE_RENDER_DIR"] = str(out.resolve())
        env["AGENT2SSH_NATIVE_SMOKE_ROOT"] = str(root)
        # The app resolves its CLI helper from this; without it the workspace
        # reports "CLI helper is missing" and never connects.
        env["AGENT2SSH_NATIVE_CLI"] = str(app / "Contents/Helpers/agent2ssh")
        out.mkdir(parents=True, exist_ok=True)
        command = ["swift", "test", "--package-path", str(PROJECT),
                   "--disable-automatic-resolution", "--filter", "PM11PM13Render"]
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
