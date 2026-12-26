#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
app="build/空间透镜.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Info.plist "$app/Contents/"
cp AppIcon.icns "$app/Contents/Resources/"
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macos14.0" -O \
    Sources/*.swift -o "$app/Contents/MacOS/MacSpaceLens"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
printf '已生成 %s\n' "$app"
