#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
configuration="${CONFIGURATION:-release}"
architecture="${ARCHITECTURE:-$(uname -m)}"
case "$architecture" in
    arm64|x86_64)
        triples=("$architecture-apple-macosx14.0")
        ;;
    universal)
        triples=("arm64-apple-macosx14.0" "x86_64-apple-macosx14.0")
        ;;
    *)
        printf 'Unsupported ARCHITECTURE: %s (use arm64, x86_64, or universal)\n' "$architecture" >&2
        exit 1
        ;;
esac

products=(HookViz HookAgent HookDaemon hookctl)
binary_dirs=()
for triple in "${triples[@]}"; do
    scratch="$PWD/.build-$triple"
    swift build -c "$configuration" --triple "$triple" --scratch-path "$scratch"
    binary_dirs+=("$(swift build -c "$configuration" --triple "$triple" --scratch-path "$scratch" --show-bin-path)")
done
app="$PWD/dist/Hook Viz.app"
agent="$app/Contents/Library/LoginItems/Hook Viz Agent.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Library/LaunchAgents" "$agent/Contents/MacOS" "$agent/Contents/Resources"
for product in "${products[@]}"; do
    destination="$app/Contents/MacOS/$product"
    if [[ "$product" == "HookAgent" ]]; then destination="$agent/Contents/MacOS/$product"; fi
    if [[ ${#binary_dirs[@]} -eq 1 ]]; then
        cp "${binary_dirs[0]}/$product" "$destination"
    else
        lipo -create "${binary_dirs[0]}/$product" "${binary_dirs[1]}/$product" -output "$destination"
    fi
done
cp Resources/Info.plist "$app/Contents/Info.plist"
cp Resources/HookAgent-Info.plist "$agent/Contents/Info.plist"
cp Resources/ThirdPartyNotices.txt "$app/Contents/Resources/"
cp Resources/dev.hookviz.repair.plist "$app/Contents/Resources/"
cp Resources/dev.hookviz.agent.plist "$app/Contents/Library/LaunchAgents/"
swift scripts/make-icon.swift "$app/Contents/Resources"
cp "$app/Contents/Resources/HookViz.icns" "$agent/Contents/Resources/"
identity="${SIGNING_IDENTITY:--}"
codesign --force --sign "$identity" --identifier dev.hookviz.repair --options runtime "$app/Contents/MacOS/HookDaemon"
codesign --force --sign "$identity" --identifier dev.hookviz.hookctl --options runtime "$app/Contents/MacOS/hookctl"
codesign --force --sign "$identity" --options runtime "$agent"
codesign --force --sign "$identity" --options runtime "$app"
codesign --verify --deep --strict "$app"
printf '\nBuilt (%s): %s\n' "$architecture" "$app"
