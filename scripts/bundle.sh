#!/bin/bash
# Builds Cleaner.app into .build/ (or OUTPUT=path/Name.app).
#
# Signing: CODESIGN_IDENTITY if set, else the local certificate made by scripts/make-signing-cert.sh
# (a stable identity, so Full Disk Access survives rebuilds), else ad-hoc (which changes with every
# build, so macOS forgets permissions granted to the previous build).
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${CONFIG:-release}"
swift build -c "$CONFIG" --product Cleaner

APP="${OUTPUT:-.build/Cleaner.app}"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp ".build/$CONFIG/Cleaner" "$APP/Contents/MacOS/Cleaner"
cp Support/Info.plist "$APP/Contents/Info.plist"
# Every build gets its own build number (CFBundleVersion), so builds are distinguishable.
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(date +%Y%m%d.%H%M%S)" "$APP/Contents/Info.plist"
IDENTITY="${CODESIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
  IDENTITY="$(security find-certificate -c "Cleaner Local Code Signing" -Z 2>/dev/null | awk '/SHA-1/ {print $3}')"
fi
if ! output="$(codesign --force --sign "${IDENTITY:--}" "$APP" 2>&1)"; then
  echo "$output" >&2
  exit 1
fi
echo "$APP (signed: $([ -n "$IDENTITY" ] && echo "${CODESIGN_IDENTITY:-Cleaner Local Code Signing}" || echo ad-hoc))"
