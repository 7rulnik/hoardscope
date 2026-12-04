#!/bin/bash
# Writes appcast.xml, the Sparkle update feed, for a release DMG:
#   scripts/make-appcast.sh dist/Hoardscope-1.0.0.dmg
#
# The app reads the feed from the repo's main branch (SUFeedURL in Info.plist), so committing and
# pushing appcast.xml is what offers the update to everyone; do it once the GitHub release is
# published. The DMG is signed with the Sparkle key in your keychain (made by generate_keys
# --account Hoardscope); the release notes are the version's section of CHANGELOG.md.
#
# DOWNLOAD_URL overrides where the DMG is downloaded from (for testing updates locally).
set -euo pipefail
cd "$(dirname "$0")/.."

DMG="${1:?usage: scripts/make-appcast.sh path/to/Hoardscope-<version>.dmg}"
BIN=".build/artifacts/sparkle/Sparkle/bin"
[ -x "$BIN/sign_update" ] || swift build -c release --product Hoardscope >/dev/null

# Version numbers from the app inside the DMG: Sparkle compares CFBundleVersion.
MOUNT="$(mktemp -d)"
# Newer macOS replaces hdiutil attach/detach with diskutil image attach / eject.
if diskutil image attach --help >/dev/null 2>&1; then
  diskutil image attach --readOnly --nobrowse --mountPoint "$MOUNT" "$DMG" >/dev/null
  trap 'diskutil eject "$MOUNT" >/dev/null 2>&1 || true; rm -rf "$MOUNT"' EXIT
else
  hdiutil attach -nobrowse -readonly -mountpoint "$MOUNT" "$DMG" >/dev/null
  trap 'hdiutil detach "$MOUNT" >/dev/null 2>&1 || true; rm -rf "$MOUNT"' EXIT
fi
PLIST="$MOUNT/Hoardscope.app/Contents/Info.plist"
VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$PLIST")"
BUILD="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$PLIST")"
MIN_SYSTEM="$(/usr/libexec/PlistBuddy -c "Print :LSMinimumSystemVersion" "$PLIST")"

# sparkle:edSignature="…" length="…"
SIGNATURE="$("$BIN/sign_update" --account Hoardscope "$DMG")"
URL="${DOWNLOAD_URL:-https://github.com/7rulnik/hoardscope/releases/download/v$VERSION/$(basename "$DMG")}"

VERSION="$VERSION" BUILD="$BUILD" MIN_SYSTEM="$MIN_SYSTEM" SIGNATURE="$SIGNATURE" URL="$URL" python3 - <<'EOF'
import html, os, re
from email.utils import formatdate

version = os.environ["VERSION"]
# The version's CHANGELOG section ("## 1.0.0 …" up to the next "## "), bullets as an HTML list.
notes, inside = [], False
for line in open("CHANGELOG.md", encoding="utf-8"):
    if line.startswith("## "):
        inside = line[3:].split()[0] == version
        continue
    if inside:
        notes.append(line.rstrip("\n"))
items, current = [], None
for line in notes:
    if line.startswith("- "):
        current = [line[2:].strip()]
        items.append(current)
    elif line.startswith("  ") and current is not None:
        current.append(line.strip())
def render(text):
    text = html.escape(text)
    return re.sub(r"`([^`]+)`", r"<code>\1</code>", text)
description = "<ul>" + "".join(f"<li>{render(' '.join(i))}</li>" for i in items) + "</ul>"

feed = f"""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Hoardscope</title>
    <link>https://github.com/7rulnik/hoardscope</link>
    <description>Hoardscope updates</description>
    <item>
      <title>Hoardscope {version}</title>
      <pubDate>{formatdate(usegmt=True)}</pubDate>
      <sparkle:version>{os.environ["BUILD"]}</sparkle:version>
      <sparkle:shortVersionString>{version}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>{os.environ["MIN_SYSTEM"]}</sparkle:minimumSystemVersion>
      <sparkle:fullReleaseNotesLink>https://github.com/7rulnik/hoardscope/releases/tag/v{version}</sparkle:fullReleaseNotesLink>
      <description><![CDATA[{description}]]></description>
      <enclosure url="{html.escape(os.environ["URL"])}" type="application/octet-stream" {os.environ["SIGNATURE"]}/>
    </item>
  </channel>
</rss>
"""
open("appcast.xml", "w", encoding="utf-8").write(feed)
EOF
echo "appcast.xml: $VERSION (build $BUILD)"
