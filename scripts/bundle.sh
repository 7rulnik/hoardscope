#!/bin/bash
# Builds Hoardscope.app into .build/ (or OUTPUT=path/Name.app).
#
# Signing: CODESIGN_IDENTITY if set (e.g. a Developer ID, for distribution), else the local certificate made by scripts/make-signing-cert.sh
# (a stable identity, so Full Disk Access survives rebuilds), else ad-hoc (which changes with every
# build, so macOS forgets permissions granted to the previous build).
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${CONFIG:-release}"
swift build -c "$CONFIG" --product Hoardscope

APP="${OUTPUT:-.build/Hoardscope.app}"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp ".build/$CONFIG/Hoardscope" "$APP/Contents/MacOS/Hoardscope"
cp Support/Info.plist "$APP/Contents/Info.plist"
cp Support/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# Every build gets its own build number (CFBundleVersion), so builds are distinguishable.
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(date +%Y%m%d.%H%M%S)" "$APP/Contents/Info.plist"
IDENTITY="${CODESIGN_IDENTITY:-}"
IDENTITY_NAME="${CODESIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
  # The certificate from make-signing-cert.sh (made as "Cleaner …" before the rename).
  for name in "Hoardscope Local Code Signing" "Cleaner Local Code Signing"; do
    # Not finding a certificate is fine (|| true): pipefail would otherwise end the script here.
    IDENTITY="$( (security find-certificate -c "$name" -Z 2>/dev/null || true) | awk '/SHA-1/ {print $3}')"
    if [ -n "$IDENTITY" ]; then IDENTITY_NAME="$name"; break; fi
  done
fi
# CODESIGN_FLAGS: extra codesign flags, e.g. "--options runtime --timestamp" for notarization (make-dmg.sh).
# shellcheck disable=SC2086
if ! output="$(codesign --force ${CODESIGN_FLAGS:-} --sign "${IDENTITY:--}" "$APP" 2>&1)"; then
  echo "$output" >&2
  exit 1
fi
echo "$APP (signed: ${IDENTITY_NAME:-ad-hoc})"
