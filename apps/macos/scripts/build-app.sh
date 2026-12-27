#!/bin/bash
set -euo pipefail

project="$(cd "$(dirname "$0")/.." && pwd)"
repo="$(cd "$project/../.." && pwd)"
source "$project/scripts/localization-bundle.sh"
profile="${1:-debug}"
cargo_profile=()
case "$profile" in
    debug) ;;
    release) cargo_profile=(--release) ;;
    *) echo "Usage: $0 [debug|release]" >&2; exit 2 ;;
esac

if [[ -n "${AGENT2SSH_NATIVE_UPDATE_FEED:-}${AGENT2SSH_NATIVE_UPDATE_PUBLIC_KEY:-}" ]]; then
    echo "For a configured production update feed use scripts/official-release.py." >&2
    exit 2
fi

revision="$(git -C "$repo" rev-parse HEAD)"
build_number="${AGENT2SSH_NATIVE_BUILD_NUMBER:-$(git -C "$repo" rev-list --count "$revision")}"
max_build_number=9223372036854775807
# Compare equal-length decimal strings to avoid overflowing Bash arithmetic.
# shellcheck disable=SC2071
if [[ ! "$build_number" =~ ^[1-9][0-9]{0,18}$ ||
      ( ${#build_number} == 19 && "$build_number" > "$max_build_number" ) ]]; then
    echo "AGENT2SSH_NATIVE_BUILD_NUMBER must be a positive 64-bit integer without leading zeros." >&2
    exit 2
fi
source_dirty=false
source_status="$(git -C "$repo" status --porcelain)"
if [[ -n "$source_status" ]]; then
    source_dirty=true
fi

# Keep these binaries together so the CLI can find the daemon on startup.
#
# `agent2ssh-mcp` belongs in this list for a different reason: the MCP client
# registration writes a command into the agent's config, and
# `integrate::resolve_mcp_binary_path` looks for `agent2ssh-mcp` **next to the
# daemon** before falling back to `PATH`. Without it in the bundle, a freshly
# configured MCP client points at a path that does not exist — or, worse, at
# whatever unrelated copy happens to be on the operator's PATH.
export CARGO_TARGET_DIR="$project/.build/rust"
# The native app has its own release series. Keep the shared helpers tied to
# the Rust package that built them, including when verifying an older bundle.
package_id="$(cargo pkgid --locked --manifest-path "$repo/src-tauri/Cargo.toml")"
helper_version="${package_id##*@}"
[[ "$helper_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.+-]+)?$ ]] || {
    echo "Cannot determine the Rust helper version from Cargo." >&2
    exit 1
}
cargo build --locked --manifest-path "$repo/src-tauri/Cargo.toml" \
    --no-default-features --features daemon \
    --bin agent2ssh --bin agent2ssh-daemon --bin agent2ssh-mcp ${cargo_profile[@]+"${cargo_profile[@]}"}
swift build --package-path "$project" -c "$profile" --disable-automatic-resolution
swift_bin="$(swift build --package-path "$project" -c "$profile" --show-bin-path)"
app="${AGENT2SSH_NATIVE_APP_PATH:-$project/.build/Agent2SSH Native.app}"
identity="${AGENT2SSH_NATIVE_SIGN_IDENTITY:--}"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources"
install -m 755 "$swift_bin/Agent2SSHNative" "$app/Contents/MacOS/Agent2SSHNative"
install -m 755 "$swift_bin/NativeInstaller" "$app/Contents/Helpers/NativeInstaller"
for binary in agent2ssh agent2ssh-daemon agent2ssh-mcp; do
    install -m 755 "$CARGO_TARGET_DIR/$profile/$binary" "$app/Contents/Helpers/$binary"
done
for binary in agent2ssh agent2ssh-daemon agent2ssh-mcp NativeInstaller; do
    codesign --force --sign "$identity" "$app/Contents/Helpers/$binary"
done
# Fail loudly rather than shipping a bundle whose MCP registration would silently
# resolve elsewhere.
for binary in agent2ssh agent2ssh-daemon agent2ssh-mcp; do
    test -x "$app/Contents/Helpers/$binary" || {
        echo "build-app: $app/Contents/Helpers/$binary is missing or not executable" >&2
        exit 1
    }
done
resource_bundle="$swift_bin/Agent2SSHNative_Agent2SSHNative.bundle"
test -d "$resource_bundle" || {
    echo "build-app: SwiftPM resource bundle is missing: $resource_bundle" >&2
    exit 1
}
localization_resource_root "$resource_bundle" >/dev/null
rm -rf "$app/Contents/Resources/Agent2SSHNative_Agent2SSHNative.bundle"
cp -R "$resource_bundle" "$app/Contents/Resources/Agent2SSHNative_Agent2SSHNative.bundle"
install -m 644 "$project/Info.plist" "$app/Contents/Info.plist"
plist="$app/Contents/Info.plist"
/usr/libexec/PlistBuddy \
    -c "Set :CFBundleVersion $build_number" \
    -c "Add :Agent2SSHHelperVersion string $helper_version" \
    -c "Add :Agent2SSHSourceRevision string $revision" \
    -c "Add :Agent2SSHSourceDirty bool $source_dirty" \
    "$plist"
install -m 644 "$repo/src-tauri/icons/icon.icns" "$app/Contents/Resources/icon.icns"
install -m 644 "$project/LICENSE-Ghostty.txt" "$app/Contents/Resources/LICENSE-Ghostty.txt"
codesign --force --sign "$identity" "$app"
codesign --verify --deep --strict "$app"
printf '%s\n' "$app"
