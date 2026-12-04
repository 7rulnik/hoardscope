<p align="center">
  <img src="docs/icon.png" width="128" height="128" alt="Hoardscope icon">
</p>

<h1 align="center">Hoardscope</h1>

A disk space analyzer for macOS. It scans a drive or folder once, keeps every size in memory, and then
lets you browse the whole tree in Finder-style columns with no waiting. Folders are sorted by size and
the largest files are always in view, so you can find what is eating your disk in seconds.

Hoardscope only analyzes. It doesn't run cleanup rules or delete anything on its own: you decide what
goes, and anything you remove goes to the Trash, with Undo.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshot-dark.png">
  <img alt="Hoardscope showing a folder tree in columns sorted by size, with node_modules, .git and build folders marked, and the largest files listed on the right" src="docs/screenshot-light.png">
</picture>

## Features

- **Fast scans.** It reads directories in bulk (`getattrlistbulk`) on several threads. A startup disk
  with 6 million entries takes about 25 seconds, and 1.8 million files take about 3.5 seconds, roughly
  5× faster than `du`.
- **Instant browsing.** Columns sorted by size (or name), with relative size bars. The hottest path is
  marked, and a **Largest Files** sidebar lists the biggest files anywhere in the scan.
- **Saved scans.** Reopening a drive or folder shows the last scan instantly. Changes made since then
  are picked up from the file-system event log (FSEvents) and only the folders that changed are
  rescanned. While a scan is open, it keeps itself up to date the same way.
- **Regenerable space.** `node_modules`, Rust `target`, Swift `.build`, Gradle and Xcode build output,
  package-manager caches and more are flagged with icons. A **Regenerable** filter shows only those
  folders, with totals per kind. Generic names such as `build` or `target` count only next to their
  tool's project file, and nothing inside installed apps or frameworks counts.
- **Git repositories** are marked: working copies, worktrees and submodules, bare repositories, and
  each `.git` folder. That history is never counted as regenerable, since unpushed work exists only
  there.
- **Search.** Finds names across millions of entries as you type.
- **What would deleting free?** Shows the space actually freed: APFS clones and hard links shared with
  files outside the selection are not counted.
- **Move to Trash with Undo**, Quick Look (⌘Y), Reveal in Finder, Copy Path. They work on several
  items at once: ⌘- or ⇧-click in a column or in the search results (⌘A selects every result), and
  Undo puts them all back.
- **Space the scan can't see.** When a whole drive is scanned, the first column ends with the used
  space that has no files behind it. A click breaks it down: the other volumes sharing the disk
  (the macOS system volume, Preboot, Recovery, swap), local snapshots, unreadable folders, and how
  much of the used space macOS can purge on its own.
- **Network shares** (SMB and others) are supported. They aren't watched for changes, so a saved scan
  opens instantly and is rescanned in the background.
- **Updates itself** (Sparkle), and asks before it checks automatically. That update check is the
  only time Hoardscope goes online: no telemetry.
- Light and dark mode.

## Requirements

macOS 15 (Sequoia) or later. Building from source needs Xcode 26 or a Swift 6.2 toolchain.

## Install

Download the DMG from [Releases](https://github.com/7rulnik/hoardscope/releases), open it and drag
Hoardscope to Applications. Or use Homebrew:

```sh
brew install --cask 7rulnik/hoardscope/hoardscope
```

> [!NOTE]
> Hoardscope is signed with the project's own certificate but not notarized by Apple, so macOS
> blocks the first launch. Open it once, then go to **System Settings → Privacy & Security** and
> click **Open Anyway**. Every release is signed with the same certificate, so Full Disk Access stays
> granted when you update.

### Updates

Hoardscope updates itself: on its second launch it asks whether to check for updates automatically,
and **Hoardscope → Check for Updates…** checks right away. Updates are verified with the project's
signing key before they are installed.

### Full Disk Access

macOS hides parts of `~/Library` (Mail, Messages, Safari and other apps' data) from apps without Full
Disk Access, so a scan of your home folder or startup disk comes out smaller than reality. Hoardscope
tells you when that is the case. To see everything, add Hoardscope in **System Settings → Privacy &
Security → Full Disk Access**, then rescan.

## Build from source

```sh
scripts/make-signing-cert.sh   # once: a local code-signing certificate (see below)
scripts/bundle.sh              # builds .build/Hoardscope.app
open .build/Hoardscope.app
```

macOS ties Full Disk Access to an app's code signature. Without a certificate, `bundle.sh` signs ad
hoc, which gives each build a new identity, so the permission is lost on every rebuild.
`make-signing-cert.sh` creates a self-signed certificate in your login keychain that is used only for
your own builds. With it, each build keeps the same identity and the permission stays granted.

Other scripts:

| Script | What it does |
| --- | --- |
| `scripts/make-dmg.sh` | Builds `dist/Hoardscope-<version>.dmg` and prints its SHA-256. The drag-to-install layout comes from [dmgbuild](https://pypi.org/project/dmgbuild/), installed into `.build/dmgbuild` on first use (`packaging/dmg-settings.py`). With `CODESIGN_IDENTITY="Developer ID Application: …"` and `NOTARY_PROFILE=…` it also signs with the hardened runtime, notarizes and staples. |
| `scripts/make-appcast.sh` | Writes `appcast.xml`, the update feed, for a release DMG (signed with the Sparkle key). |
| `scripts/make-icon.swift` | Redraws `Support/AppIcon.icns` (and a PNG preview) from vector code. |

`packaging/homebrew/hoardscope.rb` is the Homebrew cask, published in
[7rulnik/homebrew-hoardscope](https://github.com/7rulnik/homebrew-hoardscope). How releases are
made is in [RELEASING.md](RELEASING.md).

### Tests

```sh
swift test                                            # scanner, persistence, refresh, watcher, search
.build/Hoardscope.app/Contents/MacOS/Hoardscope --self-test
```

The self-test drives the real UI against a temporary folder: navigation, sorting, search, the
Regenerable filter, Move to Trash and Undo, the recent-folders list. It takes over the window for
about 40 seconds, uses its own scratch storage, and never touches your saved scans.

## Command-line tool

`dscan` exposes the same engine in the terminal:

```sh
swift run -c release dscan ~/projects --depth 2 --top 10
swift run -c release dscan ~ --regenerable
swift run -c release dscan / --save /tmp/disk.scan    # then: --load /tmp/disk.scan --search node_modules
```

Run `dscan --help` for every option.

## How it works

- `Sources/DiskScan` is the engine: the scanner, a compact in-memory tree (flat arrays, about 48 bytes
  per entry), saved scans (LZ4-compressed), FSEvents-driven refresh, search, the regenerable-folder
  rules, and the reclaimable-space estimate.
- `Sources/Hoardscope` is the app: SwiftUI, with AppKit table views for the columns.
- Saved scans live in `~/Library/Caches/io.github.7rulnik.Hoardscope/Scans`. Up to ten recent folders
  are kept. A folder that drops off the list takes its saved scan with it.

The list of regenerable folders was cross-checked against [Mole](https://github.com/tw93/Mole)'s
cleanup rules. Only facts about which tools produce which folders were used; no code was copied.

## License

[MIT](LICENSE)
