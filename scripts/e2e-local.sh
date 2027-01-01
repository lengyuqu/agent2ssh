#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

echo "==> Rust format check"
cargo fmt --manifest-path src-tauri/Cargo.toml --check

echo "==> Rust Clippy"
cargo clippy --manifest-path src-tauri/Cargo.toml --no-default-features --all-targets -- -D warnings

echo "==> Rust library tests"
cargo test --manifest-path src-tauri/Cargo.toml --no-default-features --lib

echo "==> CLI and MCP compile"
cargo check --manifest-path src-tauri/Cargo.toml --no-default-features --bin agent2ssh --bin agent2ssh-mcp

echo "==> Daemon compile"
cargo check --manifest-path src-tauri/Cargo.toml --no-default-features --features daemon --bin agent2ssh-daemon

echo "==> CLI/MCP smoke tests"
cargo test --manifest-path src-tauri/Cargo.toml --no-default-features --test cli_smoke

echo "==> SSH E2E harness safety tests"
if [[ "$(uname -s)" != MINGW* && "$(uname -s)" != MSYS* && "$(uname -s)" != CYGWIN* ]]; then
  cargo test --manifest-path src-tauri/Cargo.toml --no-default-features --test e2e_harness_safety
fi

echo "==> Daemon integration tests"
cargo test --manifest-path src-tauri/Cargo.toml --no-default-features --features daemon --test daemon_integration

echo "==> Daemon lifecycle end-to-end tests"
cargo test --manifest-path src-tauri/Cargo.toml --no-default-features --features daemon --test daemon_stop_e2e -- --test-threads=1

echo "==> Git diff whitespace check"
git diff --check

echo "==> Done"
