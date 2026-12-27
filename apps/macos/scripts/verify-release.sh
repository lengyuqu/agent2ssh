#!/bin/bash
set -euo pipefail

if [[ $# != 2 ]]; then
    echo "Usage: $0 <output-directory> <source-revision>" >&2
    exit 2
fi
mkdir -p "$1"
output="$(cd "$1" && pwd -P)"
revision="$2"
project="$(cd "$(dirname "$0")/.." && pwd -P)"
source "$project/scripts/localization-bundle.sh"
repo="$(cd "$project/../.." && pwd -P)"
cd "$repo"
revision="$(git rev-parse --verify --end-of-options "$revision^{commit}")"
if [[ "$revision" != "$(git rev-parse HEAD)" ]]; then
    echo "The requested source revision does not match this worktree's HEAD." >&2
    exit 2
fi
build_number="${AGENT2SSH_NATIVE_BUILD_NUMBER:-}"

scratch="$(mktemp -d /private/tmp/a2r.XXXXXX)"
trap 'rm -rf "$scratch"' EXIT
mkdir -m 700 "$scratch"/{home,profile,bin,tmp}
printf '#!/bin/sh\nexit 1\n' > "$scratch/bin/security"
chmod 700 "$scratch/bin/security"
export CARGO_HOME="${CARGO_HOME:-$HOME/.cargo}" RUSTUP_HOME="${RUSTUP_HOME:-$HOME/.rustup}"
while IFS= read -r name; do
    [[ "$name" != AGENT2SSH_* ]] || unset "$name"
done < <(compgen -e)
unset SSH_AUTH_SOCK SSH_AGENT_PID SSH_ASKPASS SSH_ASKPASS_REQUIRE
export HOME="$scratch/home" TMPDIR="$scratch/tmp"
export PATH="$scratch/bin:$PATH" AGENT2SSH_CONFIG_DIR="$scratch/profile" AGENT2SSH_AUTO_UNLOCK=0

swift_version="$(swift --version 2>&1)"
swift_floor="$(sed -nE 's|^// swift-tools-version: ([0-9]+\.[0-9]+).*|\1|p' "$project/Package.swift")"
swift_actual="$(sed -nE 's/.*Swift version ([0-9]+\.[0-9]+).*/\1/p' <<< "$swift_version")"
if [[ ! "$swift_actual" || ! "$swift_floor" ]] || ! awk -v actual="$swift_actual" -v floor="$swift_floor" 'BEGIN {
    split(actual, a, "."); split(floor, f, ".")
    exit !(a[1] > f[1] || (a[1] == f[1] && a[2] >= f[2]))
}'; then
    echo "Swift $swift_floor or later is required, found $swift_actual" >&2
    exit 1
fi
[[ "$(uname -m)" == arm64 ]]
url="$(sed -nE 's/^[[:space:]]+url: "([^"]+)",?$/\1/p' "$project/Package.swift")"
checksum="$(sed -nE 's/^[[:space:]]+checksum: "([0-9a-f]{64})"$/\1/p' "$project/Package.swift")"
[[ "$url" == https://release.files.ghostty.org/libghostty-vt/* && -n "$checksum" ]]

{
    printf 'Source revision: %s\nTarget: arm64-apple-darwin\n' "$revision"
    sw_vers
    xcodebuild -version
    printf '%s\n' "$swift_version"
    rustc -Vv
    cargo -V
    printf 'Ghostty XCFramework: %s\nGhostty SHA-256: %s\n' "$url" "$checksum"
    shasum -a 256 apps/macos/Package.swift src-tauri/Cargo.lock
} | tee "$output/build-info.txt"

# Exercise both SwiftPM bundle layouts before building the native package.
"$project/scripts/test-localization-bundle.sh"
# SwiftPM checks the manifest's SHA-256 when downloading the binary target.
# Keep the short wall-clock checks in the UI model suites off a saturated main actor.
swift test --no-parallel --package-path "$project" --cache-path "$scratch/swift-cache" --disable-automatic-resolution
app="$scratch/Agent2SSH Native.app"
AGENT2SSH_NATIVE_APP_PATH="$app" AGENT2SSH_NATIVE_BUILD_NUMBER="$build_number" \
    "$project/scripts/build-app.sh" release

plist="$app/Contents/Info.plist"
built_revision="$(/usr/libexec/PlistBuddy -c 'Print :Agent2SSHSourceRevision' "$plist")"
[[ "$built_revision" == "$revision" ]]
verify_app_icon() {
    local bundle="$1" icon
    icon="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "$bundle/Contents/Info.plist")"
    [[ "$icon" == "icon.icns" ]]
    cmp "$repo/src-tauri/icons/icon.icns" "$bundle/Contents/Resources/$icon"
}
verify_app_icon "$app"
cli_version="$("$app/Contents/Helpers/agent2ssh" --version)"
daemon_version="$("$app/Contents/Helpers/agent2ssh-daemon" --version)"
# The MCP helper has no --version of its own; it answers the JSON-RPC handshake.
# Its presence and signature are what MCP registration depends on, so it is
# checked alongside the other two rather than assumed.
mcp_present=0
test -x "$app/Contents/Helpers/agent2ssh-mcp" && mcp_present=1
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")"
[[ "$version" == "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$project/Info.plist")" ]]
helper_version="$(/usr/libexec/PlistBuddy -c 'Print :Agent2SSHHelperVersion' "$plist")"
[[ "$cli_version" == "agent2ssh $helper_version" && "$daemon_version" == "agent2ssh-daemon $helper_version" ]]
{
    printf 'App version: %s\nApp build: %s\n' "$version" "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist")"
    printf 'App source revision: %s\nSource dirty: %s\n' "$built_revision" \
        "$(/usr/libexec/PlistBuddy -c 'Print :Agent2SSHSourceDirty' "$plist")"
    /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist"
    printf '%s\n' "$cli_version" "$daemon_version"
    [[ "$mcp_present" == "1" ]]
    printf 'agent2ssh-mcp helper present: %s\n' "$mcp_present"
    for entry in Contents/MacOS/Agent2SSHNative Contents/Helpers/agent2ssh Contents/Helpers/agent2ssh-daemon Contents/Helpers/agent2ssh-mcp Contents/Helpers/NativeInstaller; do
        arch="$(lipo -archs "$app/$entry")"
        [[ "$arch" == arm64 ]]
        printf '%s %s\n' "$arch" "$entry"
    done
    # Ad hoc signing changes the file hash. The linker's UUID survives signing.
    for binary in agent2ssh agent2ssh-daemon agent2ssh-mcp; do
        built_uuid="$(xcrun dwarfdump --uuid "$project/.build/rust/release/$binary" | awk '{print $2}')"
        signed_uuid="$(xcrun dwarfdump --uuid "$app/Contents/Helpers/$binary" | awk '{print $2}')"
        [[ -n "$built_uuid" && "$built_uuid" == "$signed_uuid" ]]
        printf '%s linker UUID: %s\n' "$binary" "$signed_uuid"
    done
    codesign --verify --deep --strict --verbose=2 "$app"
    codesign --display --verbose=4 "$app"
} 2>&1 | tee "$output/signature.txt"

# Appearance localization resources must be inside the packaged app, not only
# in the SwiftPM build directory.
bundle="$app/Contents/Resources/Agent2SSHNative_Agent2SSHNative.bundle"
resource_root="$(localization_resource_root "$bundle")"
en_table="$resource_root/en.lproj/Localizable.strings"
zh_table="$resource_root/zh-Hans.lproj/Localizable.strings"
en_count="$(grep -c '";$' "$en_table")"
zh_count="$(grep -c '";$' "$zh_table")"
[[ "$en_count" -ge 3000 && "$en_count" == "$zh_count" ]]
grep -q '"外观" = "Appearance";' "$en_table"
grep -q '"外观" = "外观";' "$zh_table"
{
    printf 'Localization tables: en=%s zh-Hans=%s\n' "$en_count" "$zh_count"
    printf 'English sample: %s\n' "$(grep '"外观" = ' "$en_table")"
} | tee "$output/localization.txt"

/usr/bin/python3 -B "$project/scripts/smoke.py" --app "$app"
/usr/bin/python3 -B "$project/scripts/smoke.py" --app "$app" --faults

archive=Agent2SSH-Native-arm64.zip
ditto -c -k --sequesterRsrc --keepParent "$app" "$scratch/$archive"
ditto -x -k "$scratch/$archive" "$scratch/unpacked"
unpacked="$scratch/unpacked/Agent2SSH Native.app"
verify_app_icon "$unpacked"
codesign --verify --deep --strict --verbose=2 "$unpacked" 2>&1 | tee -a "$output/signature.txt"
diff -qr "$app" "$unpacked"
/usr/bin/python3 -B "$project/scripts/smoke.py" --app "$unpacked" --first-launch
unpacked_bundle="$unpacked/Contents/Resources/Agent2SSHNative_Agent2SSHNative.bundle"
unpacked_root="$(localization_resource_root "$unpacked_bundle")"
unpacked_en="$unpacked_root/en.lproj/Localizable.strings"
unpacked_zh="$unpacked_root/zh-Hans.lproj/Localizable.strings"
grep -q '"外观" = "Appearance";' "$unpacked_en"
grep -q '"外观" = "外观";' "$unpacked_zh"
printf 'Localization resources survived archive round-trip: en=%s zh-Hans=%s\n' \
    "$(grep -c '";$' "$unpacked_en")" \
    "$(grep -c '";$' "$unpacked_zh")" \
    | tee -a "$output/localization.txt"
(
    cd "$unpacked"
    shasum -a 256 Contents/MacOS/Agent2SSHNative Contents/Helpers/agent2ssh Contents/Helpers/agent2ssh-daemon Contents/Helpers/agent2ssh-mcp Contents/Helpers/NativeInstaller
) | tee "$output/app-sha256.txt"
mv "$scratch/$archive" "$output/$archive"
(cd "$output" && shasum -a 256 "$archive") | tee "$output/archive-sha256.txt"
cat <<'EOF' | tee "$output/coverage.txt"
Covered: Swift tests, loopback SSH and fault smoke, first launch without a profile, helper provenance (CLI, daemon and MCP), app icon, architecture, ad hoc signatures and archive round-trip.
Pending manual verification in this job: Finder install, native windows, input sources and system Keychain.
EOF
