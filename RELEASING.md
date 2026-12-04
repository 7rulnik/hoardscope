# Releasing

Releases are built on the maintainer's Mac, because they must be signed with the project's
certificate. Without an Apple Developer ID, that certificate is what keeps the app's identity stable:
macOS ties Full Disk Access to it, so users keep the permission across updates. A build signed with
any other certificate (or ad hoc, as CI would) looks like a different app to macOS.

## The certificate

The certificate is called **Hoardscope**. It's self-signed and lives in the maintainer's login keychain.
`scripts/bundle.sh` uses it automatically, and prints `signed: Hoardscope` when it does.

> [!IMPORTANT]
> Back it up: if it's lost, the next release gets a new identity and every user has to grant Full Disk
> Access again. Export it once in Keychain Access (login → My Certificates → Hoardscope → Export,
> as a `.p12` with a password) and keep the file and password somewhere safe.

## Steps

1. Set the version: `CFBundleShortVersionString` in `Support/Info.plist`, and `version` in
   `packaging/homebrew/hoardscope.rb`. Add the release to `CHANGELOG.md`.
2. Check that everything passes: `swift test`, then
   `scripts/bundle.sh && .build/Hoardscope.app/Contents/MacOS/Hoardscope --self-test`.
3. Build the DMG: `scripts/make-dmg.sh`. It must say `signed: Hoardscope`, and it prints the SHA-256.
4. Commit, tag and push: `git tag v<version> && git push origin main v<version>`.
5. Create the GitHub release with the DMG attached:
   `gh release create v<version> dist/Hoardscope-<version>.dmg --title "Hoardscope <version>" --notes-file <notes>`.
6. Update the cask: put the new `version` and `sha256` in `packaging/homebrew/hoardscope.rb`, commit
   it here, and copy it to `Casks/hoardscope.rb` in
   [7rulnik/homebrew-hoardscope](https://github.com/7rulnik/homebrew-hoardscope).
