# Changelog

## 1.0.0 — first release

- Scan a drive or folder once (bulk directory reads on several threads), then browse it in Finder-style
  columns sorted by size or name, with size bars, the hottest path marked and a Largest Files list.
- Saved scans reopen instantly and catch up with changes from the file-system event log. An open scan
  keeps itself up to date.
- Regenerable folders (`node_modules`, Rust `target`, Swift `.build`, Xcode DerivedData, package and
  tool caches, and more) are marked. A filter shows only them, with totals per kind.
- Git repositories, worktrees, bare repositories and `.git` folders are marked.
- Search across millions of names as you type.
- Move to Trash with Undo, for one item or many (⌘/⇧-click, ⌘A in search results). Quick Look,
  Reveal in Finder, Copy Path. On volumes without a Trash, delete immediately after confirming.
- "What would deleting free?": the real space freed, APFS clones and hard links taken into account.
- Drive scans end with the used space the scan can't see: the other volumes sharing the disk,
  snapshots, unreadable folders and purgeable space.
- Network shares: saved scans open instantly and are rescanned in the background.
- Updates itself through Sparkle (Check for Updates… in the app menu); asks before checking
  automatically. No telemetry.
- Light and dark mode.
- `dscan`, the same engine on the command line.
