#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
PROJECT_ROOT="$PWD"
source "$PROJECT_ROOT/scripts/backend-environment.sh"
APP="$PWD/build/Keybase Minimal.app"
if [ "$#" -gt 0 ]; then
    if [ "$#" -ne 2 ] || [ "$1" != "--output" ] || [[ "$2" != /*.app ]]; then
        printf 'Usage: %s [--output /absolute/path/Name.app]\n' "$0" >&2
        exit 2
    fi
    APP="$2"
fi
export CLANG_MODULE_CACHE_PATH="${TMPDIR:-/tmp}/keybase-minimal-clang-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="${TMPDIR:-/tmp}/keybase-minimal-swift-cache"
if [ -d /Applications/Xcode.app/Contents/Developer ]; then
    export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
fi
BUILD_INFO="$(mktemp "${TMPDIR:-/tmp}/keybase-minimal-build-info.XXXXXX")"
trap 'rm -f "$BUILD_INFO"' EXIT
python3 scripts/app-build-info.py > "$BUILD_INFO"
bash scripts/build-backend.sh
xcrun swift build --build-system native --disable-sandbox -c release
BIN_DIR="$(xcrun swift build --build-system native --disable-sandbox -c release --show-bin-path)"
python3 scripts/assemble-app.py --binary-dir "$BIN_DIR" --output "$APP" --build-info "$BUILD_INFO"
