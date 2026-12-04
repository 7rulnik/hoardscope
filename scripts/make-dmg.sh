#!/bin/bash
# Builds Hoardscope.app and packs it into dist/Hoardscope-<version>.dmg (drag-to-Applications layout).
#
# For a DMG other people can open without Gatekeeper warnings, sign with a Developer ID and notarize:
#   CODESIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" NOTARY_PROFILE=hoardscope scripts/make-dmg.sh
# NOTARY_PROFILE names credentials stored once with
#   xcrun notarytool store-credentials hoardscope --apple-id … --team-id … --password <app-specific password>
# Without them the DMG still works on your own Mac; on other Macs, macOS blocks the app until it is
# allowed in System Settings → Privacy & Security ("Open Anyway").
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Support/Info.plist)"
STAGING="$(mktemp -d)"
trap 'rm -rf "$STAGING"' EXIT

if [[ "${CODESIGN_IDENTITY:-}" == "Developer ID"* ]]; then
  # Notarization requires the hardened runtime and a secure timestamp.
  export CODESIGN_FLAGS="--options runtime --timestamp"
fi
OUTPUT="$STAGING/Hoardscope.app" scripts/bundle.sh
ln -s /Applications "$STAGING/Applications"

mkdir -p dist
DMG="dist/Hoardscope-$VERSION.dmg"
rm -f "$DMG"
# Newer macOS replaces `hdiutil create` with `diskutil image`; older ones only have hdiutil.
# ULFO (LZFSE) opens on every macOS the app runs on.
if diskutil image create from --help >/dev/null 2>&1; then
  create=(diskutil image create from --format ULFO --volumeName "Hoardscope $VERSION" "$STAGING" "$DMG")
else
  create=(hdiutil create -volname "Hoardscope $VERSION" -srcfolder "$STAGING" -format ULFO -ov "$DMG")
fi
if ! output="$("${create[@]}" 2>&1)"; then  # quiet unless it fails (diskutil prints progress)
  echo "$output" >&2
  exit 1
fi

if [[ "${CODESIGN_IDENTITY:-}" == "Developer ID"* ]]; then
  codesign --force --sign "$CODESIGN_IDENTITY" --timestamp "$DMG"
fi
if [ -n "${NOTARY_PROFILE:-}" ]; then
  xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$DMG"
fi

echo "$DMG"
shasum -a 256 "$DMG" | awk '{print "sha256: " $1}'
