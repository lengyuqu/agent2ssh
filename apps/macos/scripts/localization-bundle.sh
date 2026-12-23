#!/bin/bash
# SwiftPM's build backends can emit either a flat resource bundle or a macOS
# Contents/Resources bundle. Keep its original layout and require both tables
# under the same resource root (including the nested Resources fallback used
# by the application's localization loader).
localization_resource_root() {
    local bundle="$1" root
    for root in "$bundle/Contents/Resources" "$bundle" \
                "$bundle/Contents/Resources/Resources" "$bundle/Resources"; do
        if [[ -f "$root/en.lproj/Localizable.strings" &&
              -f "$root/zh-Hans.lproj/Localizable.strings" ]]; then
            printf '%s\n' "$root"
            return 0
        fi
    done
    printf 'Localization tables are missing from %s\n' "$bundle" >&2
    return 1
}
