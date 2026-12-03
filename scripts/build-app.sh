#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
bundle="$root/dist/AI Board.app"
mkdir -p "$root/tmp" "$root/dist"

stage="$(mktemp -d "$root/tmp/ai-board.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
staged_bundle="$stage/AI Board.app"
mkdir -p "$staged_bundle/Contents/MacOS"
cp "$root/Resources/Info.plist" "$staged_bundle/Contents/Info.plist"

xcrun --sdk macosx swiftc \
    -target "$(uname -m)-apple-macos13.0" \
    -swift-version 6 -parse-as-library -O -whole-module-optimization \
    -module-cache-path "$root/tmp/module-cache" \
    "$root"/Sources/*.swift -o "$staged_bundle/Contents/MacOS/AIBoard"

codesign --force --sign - "$staged_bundle"
codesign --verify --strict "$staged_bundle"

if [[ -e "$bundle" ]]; then
    mv "$bundle" "$stage/previous.app"
fi
if ! mv "$staged_bundle" "$bundle"; then
    if [[ -d "$stage/previous.app" ]]; then
        mv "$stage/previous.app" "$bundle"
    fi
    exit 1
fi
printf '%s\n' "$bundle"
