"""Cross-check the packaged MCP wire catalog against all three source tables."""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

def listing(exe, profile):
    with tempfile.TemporaryDirectory(prefix="b3-stdio-") as cfg:
        env = dict(os.environ, AGENT2SSH_CONFIG_DIR=cfg, HOME=cfg, USERPROFILE=cfg)
        env.pop("AGENT2SSH_MCP_TOOLS", None)
        if profile:
            env["AGENT2SSH_MCP_TOOLS"] = profile
        requests = [json.dumps(dict(jsonrpc="2.0", id=i, method=method, params={}))
                    for i, method in enumerate(["initialize", "tools/list"], 1)]
        out = subprocess.run([str(exe)], cwd=cfg, input="\n".join(requests)+"\n",
                             capture_output=True, encoding="utf-8", timeout=30, env=env, check=True)
        response = {item.get("id"): item for item in map(json.loads, out.stdout.splitlines())}
        if "result" not in response[1]:
            raise RuntimeError("MCP initialize failed")
        return [tool["name"] for tool in response[2]["result"]["tools"]]

def compare(label, actual, expected):
    if len(actual) != len(set(actual)) or set(actual) != expected:
        raise RuntimeError(f"{label}: missing={expected-set(actual)} extra={set(actual)-expected} duplicates={len(actual)-len(set(actual))}")
    print(f"PASS {label}: {len(actual)} distinct tool names; exact set match")

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("package", type=Path)
    parser.add_argument("--root", type=Path, default=None)
    args = parser.parse_args()
    if args.root is None:
        args.root = Path(__file__).resolve().parents[3]
    def source(name):
        return (args.root / name).read_text(encoding="utf-8-sig")
    pairs = re.findall(r'^\s*\("(\w+)",\s*(\w+),', source("src-tauri/src/bin/agent2ssh_mcp/catalog.rs"), re.M)
    names = {name for name, group in pairs}
    core = {name for name, group in pairs if group == "Core"}
    if len(pairs) != len(names) or not core or len(core) >= len(names):
        raise RuntimeError("Unexpected Rust catalog shape")
    exe = args.package.resolve() / "tools/agent2ssh-mcp.exe"
    compare("packaged MCP default", listing(exe, None), core)
    compare("packaged MCP all", listing(exe,"all"), names)
    mac = source("apps/macos/Sources/Agent2SSHNative/PaletteModel.swift")
    compare("macOS palette", re.findall(r'^\s*host\("(\w+)"', mac, re.M), names)
    win = source("apps/windows/App/CommandPaletteModel.cs").split("string[] ToolNames =",1)[1].split("];",1)[0]
    compare("Windows palette", re.findall(r'"(\w+)"',win), names)

if __name__ == "__main__":
    main()
