# Releasing

Releases are built on the maintainer's Mac, because they're signed with two keys that live in its
login keychain:

- **The "Hoardscope" code-signing certificate** (self-signed). Without an Apple Developer ID, it's
  what keeps the app's identity stable: macOS ties Full Disk Access to it, and Sparkle only installs an
  update signed by the same certificate as the running app. A build signed with anything else (or
  ad hoc, as CI would sign it) looks like a different app.
- **The Sparkle update key** (EdDSA, keychain account "Hoardscope"). It signs each release DMG.
  Installed apps check that signature against the public key in their Info.plist (`SUPublicEDKey`).

`scripts/bundle.sh` uses the certificate automatically and prints `signed: Hoardscope` when it does.

> [!IMPORTANT]
> Back up both keys. If either is lost, installed copies can no longer update themselves (and with a
> new certificate, everyone has to grant Full Disk Access again).
> - Certificate: Keychain Access → login → My Certificates → Hoardscope → Export, as a `.p12` with
>   a password.
> - Sparkle key: `.build/artifacts/sparkle/Sparkle/bin/generate_keys --account Hoardscope -x sparkle-key.txt`.
>
> Keep the files (and the `.p12` password) somewhere safe, not in the repo.

## Steps

1. Set the version: `CFBundleShortVersionString` in `Support/Info.plist`, and `version` in
   `packaging/homebrew/hoardscope.rb`. Add the release to `CHANGELOG.md` (its section becomes the
   release notes shown in the update window).
2. Check that everything passes: `swift test`, then
   `scripts/bundle.sh && .build/Hoardscope.app/Contents/MacOS/Hoardscope --self-test`.
3. Build the DMG: `scripts/make-dmg.sh`. It must say `signed: Hoardscope`, and it prints the SHA-256.
4. Commit, tag and push: `git tag v<version> && git push origin main v<version>`.
5. Create and publish the GitHub release with the DMG attached:
   `gh release create v<version> dist/Hoardscope-<version>.dmg --title "Hoardscope <version>" --notes-file <notes>`.
6. Offer the update to installed copies: `scripts/make-appcast.sh dist/Hoardscope-<version>.dmg`,
   then commit and push `appcast.xml`. Apps read it from `main`, so do this only after the release
   (and its DMG) is public.
7. Update the cask: put the new `version` and `sha256` in `packaging/homebrew/hoardscope.rb`, commit
   it here, and copy it to `Casks/hoardscope.rb` in
   [7rulnik/homebrew-hoardscope](https://github.com/7rulnik/homebrew-hoardscope).
