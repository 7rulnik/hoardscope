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

mkdir -p dist
DMG="dist/Hoardscope-$VERSION.dmg"
rm -f "$DMG"

# The drag-to-install window (big icons, Applications next to the app) is laid out by dmgbuild,
# which writes Finder's layout file directly, without scripting Finder. It's installed once into
# .build/dmgbuild; offline, or if that fails, the DMG gets the same contents in Finder's default view.
DMGBUILD=".build/dmgbuild/bin/dmgbuild"
if [ ! -x "$DMGBUILD" ]; then
  (python3 -m venv .build/dmgbuild && .build/dmgbuild/bin/pip install --quiet "dmgbuild==1.6.7") >/dev/null 2>&1 \
    || echo "dmgbuild unavailable: plain DMG layout" >&2
fi
if [ -x "$DMGBUILD" ]; then
  create=("$DMGBUILD" -s packaging/dmg-settings.py -D app="$STAGING/Hoardscope.app" -D icon=Support/AppIcon.icns
          "Hoardscope $VERSION" "$DMG")
else
  ln -s /Applications "$STAGING/Applications"
  # Newer macOS replaces `hdiutil create` with `diskutil image`; older ones only have hdiutil.
  if diskutil image create from --help >/dev/null 2>&1; then
    create=(diskutil image create from --format ULFO --volumeName "Hoardscope $VERSION" "$STAGING" "$DMG")
  else
    create=(hdiutil create -volname "Hoardscope $VERSION" -srcfolder "$STAGING" -format ULFO -ov "$DMG")
  fi
fi
if ! output="$("${create[@]}" 2>&1)"; then  # quiet unless it fails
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
