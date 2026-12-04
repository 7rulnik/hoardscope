# Homebrew cask for Hoardscope. A template for a tap: a GitHub repo named homebrew-tap with this file
# at Casks/hoardscope.rb, installed with `brew install --cask v7rulnik/tap/hoardscope`.
#
# For each release: set `version` and `sha256` (scripts/make-dmg.sh prints the checksum), and attach
# the DMG to the GitHub release under the name in `url`.
# Homebrew's own cask repository only takes apps signed with a Developer ID and notarized. A tap has
# no such rule, but an unsigned app then needs "Open Anyway" in Privacy & Security on first launch.
cask "hoardscope" do
  version "0.1"
  sha256 "REPLACE_WITH_SHA256_FROM_MAKE_DMG"

  url "https://github.com/v7rulnik/hoardscope/releases/download/v#{version}/Hoardscope-#{version}.dmg"
  name "Hoardscope"
  desc "Disk space analyzer: scan once, then browse folders by size instantly"
  homepage "https://github.com/v7rulnik/hoardscope"

  depends_on macos: ">= :sequoia"

  app "Hoardscope.app"

  zap trash: [
    "~/Library/Caches/io.github.v7rulnik.Hoardscope",
    "~/Library/Preferences/io.github.v7rulnik.Hoardscope.plist",
    "~/Library/Saved Application State/io.github.v7rulnik.Hoardscope.savedState",
  ]
end
