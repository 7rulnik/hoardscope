#!/bin/bash
# Builds Cleaner.app into .build/ (or OUTPUT=path/Name.app). Set CODESIGN_IDENTITY to sign with a
# real certificate; the default ad-hoc signature changes on every build, so macOS forgets Full Disk
# Access granted to the previous build.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${CONFIG:-release}"
swift build -c "$CONFIG" --product Cleaner

APP="${OUTPUT:-.build/Cleaner.app}"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp ".build/$CONFIG/Cleaner" "$APP/Contents/MacOS/Cleaner"
cp Support/Info.plist "$APP/Contents/Info.plist"
codesign --force --sign "${CODESIGN_IDENTITY:--}" "$APP" >/dev/null
echo "$APP"
