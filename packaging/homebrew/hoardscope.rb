# Homebrew cask for Hoardscope. Published in the tap github.com/7rulnik/homebrew-hoardscope (as
# Casks/hoardscope.rb there) and installed with `brew install --cask 7rulnik/hoardscope/hoardscope`.
#
# For each release: set `version` and `sha256` (scripts/make-dmg.sh prints the checksum), attach
# the DMG to the GitHub release under the name in `url`, and copy this file to the tap.
cask "hoardscope" do
  version "1.0.0"
  sha256 "f97a66162e206604a4dbb0f283146d181011d839feba4d1d8f76f821327ee944"

  url "https://github.com/7rulnik/hoardscope/releases/download/v#{version}/Hoardscope-#{version}.dmg"
  name "Hoardscope"
  desc "Disk space analyzer: scan once, then browse folders by size instantly"
  homepage "https://github.com/7rulnik/hoardscope"

  livecheck do
    url :url
    strategy :github_latest
  end

  # The app updates itself (Sparkle); brew upgrade leaves it alone unless run with --greedy.
  auto_updates true
  depends_on macos: :sequoia

  app "Hoardscope.app"

  zap trash: [
    "~/Library/Caches/io.github.7rulnik.Hoardscope",
    "~/Library/HTTPStorages/io.github.7rulnik.Hoardscope",
    "~/Library/Preferences/io.github.7rulnik.Hoardscope.plist",
    "~/Library/Saved Application State/io.github.7rulnik.Hoardscope.savedState",
  ]

  caveats <<~EOS
    Hoardscope is signed with the project's own certificate, not notarized by Apple, so macOS
    blocks the first launch. Open it once, then click "Open Anyway" in
    System Settings → Privacy & Security.

    To see everything on disk, also add Hoardscope under
    System Settings → Privacy & Security → Full Disk Access.
  EOS
end
