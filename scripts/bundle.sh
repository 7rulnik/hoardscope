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
# Sparkle (in-app updates) ships as a framework next to the executable; the app finds it through
# an rpath into Contents/Frameworks (swift build only adds @loader_path, for running unbundled).
mkdir -p "$APP/Contents/Frameworks"
ditto ".build/$CONFIG/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
install_name_tool -add_rpath @executable_path/../Frameworks "$APP/Contents/MacOS/Hoardscope" 2>/dev/null
# Every build gets its own build number (CFBundleVersion), so builds are distinguishable.
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(date +%Y%m%d.%H%M%S)" "$APP/Contents/Info.plist"
IDENTITY="${CODESIGN_IDENTITY:-}"
IDENTITY_NAME="${CODESIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
  # "Hoardscope": the release certificate (see RELEASING.md). Otherwise the one from
  # make-signing-cert.sh ("Cleaner …" if it was made before the rename).
  for name in "Hoardscope" "Hoardscope Local Code Signing" "Cleaner Local Code Signing"; do
    # Exact name match (find-certificate -c matches substrings). Not finding one is fine (|| true):
    # pipefail would otherwise end the script here. Self-signed identities count as "not trusted".
    IDENTITY="$( (security find-identity -p codesigning 2>/dev/null || true) \
      | grep -F "\"$name\"" | awk 'NR == 1 {print $2}')"
    if [ -n "$IDENTITY" ]; then IDENTITY_NAME="$name"; break; fi
  done
fi
# CODESIGN_FLAGS: extra codesign flags, e.g. "--options runtime --timestamp" for notarization (make-dmg.sh).
sign() {
  # shellcheck disable=SC2086
  if ! output="$(codesign --force ${CODESIGN_FLAGS:-} --sign "${IDENTITY:--}" "$@" 2>&1)"; then
    echo "$output" >&2
    exit 1
  fi
}
# Inside out: Sparkle's helpers, the framework, then the app. One identity for all of it, so the
# app's code signature covers Sparkle the same way it covers the app.
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
for helper in "$SPARKLE/XPCServices/Installer.xpc" "$SPARKLE/XPCServices/Downloader.xpc" \
              "$SPARKLE/Autoupdate" "$SPARKLE/Updater.app"; do
  if [ -e "$helper" ]; then sign --preserve-metadata=entitlements "$helper"; fi
done
sign "$APP/Contents/Frameworks/Sparkle.framework"
sign "$APP"
echo "$APP (signed: ${IDENTITY_NAME:-ad-hoc})"
