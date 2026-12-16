#!/bin/bash
set -euo pipefail

project="$(cd "$(dirname "$0")/.." && pwd)"
repo="$(cd "$project/../.." && pwd)"
profile="${1:-debug}"
cargo_profile=()
case "$profile" in
    debug) ;;
    release) cargo_profile=(--release) ;;
    *) echo "Usage: $0 [debug|release]" >&2; exit 2 ;;
esac

# Keep these binaries together so the CLI can find the daemon on startup.
export CARGO_TARGET_DIR="$project/.build/rust"
cargo build --locked --manifest-path "$repo/src-tauri/Cargo.toml" \
    --no-default-features --features daemon --bin agent2ssh --bin agent2ssh-daemon ${cargo_profile[@]+"${cargo_profile[@]}"}
swift build --package-path "$project" -c "$profile" --disable-automatic-resolution
swift_bin="$(swift build --package-path "$project" -c "$profile" --show-bin-path)"
app="${AGENT2SSH_NATIVE_APP_PATH:-$project/.build/Agent2SSH Native.app}"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources"
install -m 755 "$swift_bin/Agent2SSHNative" "$app/Contents/MacOS/Agent2SSHNative"
for binary in agent2ssh agent2ssh-daemon; do
    install -m 755 "$CARGO_TARGET_DIR/$profile/$binary" "$app/Contents/Helpers/$binary"
    codesign --force --sign - "$app/Contents/Helpers/$binary"
done
install -m 644 "$project/Info.plist" "$app/Contents/Info.plist"
install -m 644 "$project/LICENSE-Ghostty.txt" "$app/Contents/Resources/LICENSE-Ghostty.txt"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
printf '%s\n' "$app"
