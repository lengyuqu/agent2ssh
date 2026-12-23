#!/bin/bash
set -euo pipefail
source "$(cd "$(dirname "$0")" && pwd)/localization-bundle.sh"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

for layout in flat structured nested-flat nested-structured; do
    bundle="$scratch/$layout.bundle"
    case "$layout" in
        flat) root="$bundle" ;;
        structured) root="$bundle/Contents/Resources" ;;
        nested-flat) root="$bundle/Resources" ;;
        nested-structured) root="$bundle/Contents/Resources/Resources" ;;
    esac
    mkdir -p "$root/en.lproj" "$root/zh-Hans.lproj"
    printf '"外观" = "Appearance";\n' > "$root/en.lproj/Localizable.strings"
    printf '"外观" = "外观";\n' > "$root/zh-Hans.lproj/Localizable.strings"
    [[ "$(localization_resource_root "$bundle")" == "$root" ]]
    # Do not accept a bundle with one language missing or split across roots.
    rm "$root/zh-Hans.lproj/Localizable.strings"
    if localization_resource_root "$bundle" >/dev/null 2>&1; then
        echo "Accepted incomplete localization tables: $layout" >&2
        exit 1
    fi
done
split="$scratch/split.bundle"
mkdir -p "$split/en.lproj" "$split/Contents/Resources/zh-Hans.lproj"
printf '"外观" = "Appearance";\n' > "$split/en.lproj/Localizable.strings"
printf '"外观" = "外观";\n' > "$split/Contents/Resources/zh-Hans.lproj/Localizable.strings"
if localization_resource_root "$split" >/dev/null 2>&1; then
    echo "Accepted split localization tables" >&2
    exit 1
fi
printf 'Localization bundle layout tests passed (4 layouts, missing and split-language refusal).\n'
