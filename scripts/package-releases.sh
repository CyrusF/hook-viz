#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

for architecture in arm64 x86_64 universal; do
    ARCHITECTURE="$architecture" bash scripts/build-app.sh
    case "$architecture" in
        x86_64) archive="Hook-Viz-macOS-intel.zip" ;;
        *) archive="Hook-Viz-macOS-$architecture.zip" ;;
    esac
    rm -f "dist/$archive"
    ditto -c -k --sequesterRsrc --keepParent "dist/Hook Viz.app" "dist/$archive"
done

printf '\nRelease archives:\n'
ls -lh dist/Hook-Viz-macOS-*.zip
