import AppKit
import DiskScan
import SwiftUI
import UniformTypeIdentifiers

enum Format {
    private nonisolated(unsafe) static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowsNonnumericFormatting = false  // "0 bytes", not "Zero KB"
        return f
    }()

    static func bytes(_ value: UInt64) -> String {
        byteFormatter.string(fromByteCount: Int64(clamping: value))
    }

    static func duration(_ d: Duration) -> String {
        let s = Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
        return String(format: "%.1f s", s)
    }
}

/// Finder icons per file type, cached — asking NSWorkspace for every row would be slow.
@MainActor enum Icons {
    private static var cache: [String: NSImage] = [:]

    /// Well-known regenerable folders: the symbol says what it is, the color whose it is.
    static func symbolName(for known: KnownFolder) -> String {
        switch known.kind {
        case .dependencies: "shippingbox.fill"
        case .buildOutput: "hammer.fill"
        case .cache: "archivebox.fill"
        case .trash: "trash.fill"
        }
    }

    static func symbol(for known: KnownFolder) -> NSImage? { symbol(named: symbolName(for: known)) }

    static func symbol(named name: String) -> NSImage? {
        if let cached = cache["symbol." + name] { return cached }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        cache["symbol." + name] = image
        return image
    }

    /// The symbol a folder shows in place of the plain folder icon, in the columns, search results and
    /// status bar. Regenerable folders come first (that is what matters for freeing space), then Git.
    struct FolderMark {
        let symbol: String
        let color: NSColor
        let title: String
        let detail: String
    }

    static func mark(_ tree: FileTree, _ id: NodeID) -> FolderMark? {
        guard tree.isDirectory(id) else { return nil }
        if let known = tree.knownFolder(id) {
            return FolderMark(symbol: symbolName(for: known), color: color(for: known), title: known.title,
                              detail: known.regenerate)
        }
        return tree.gitRole(id).map(mark(for:))
    }

    /// Git's own orange-red.
    static let gitColor = NSColor(srgbRed: 0.94, green: 0.31, blue: 0.20, alpha: 1)

    static func mark(for role: GitRole) -> FolderMark {
        switch role {
        case .repository:
            FolderMark(symbol: "arrow.triangle.branch", color: gitColor, title: "Git repository",
                       detail: "Its history and any unpushed work live in its .git folder.")
        case .linkedCheckout:
            FolderMark(symbol: "arrow.triangle.branch", color: gitColor, title: "Git worktree or submodule",
                       detail: "Its history lives in another repository; the .git file here points there.")
        case .bareRepository:
            FolderMark(symbol: "arrow.triangle.branch", color: gitColor, title: "Bare Git repository",
                       detail: "History only, without working files, as kept by servers and mirrors.")
        case .gitDirectory:
            FolderMark(symbol: "clock.arrow.circlepath", color: gitColor, title: "Git history",
                       detail: "Commits, objects and stashes. Can’t be recreated: unpushed work exists only here.")
        }
    }

    static func color(for known: KnownFolder) -> NSColor {
        switch known.ecosystem {
        case .node: NSColor(srgbRed: 0.33, green: 0.63, blue: 0.29, alpha: 1)
        case .rust: NSColor(srgbRed: 0.81, green: 0.29, blue: 0.17, alpha: 1)
        case .swift: .systemOrange
        case .xcode, .cocoapods: .systemBlue
        case .python: NSColor(srgbRed: 0.22, green: 0.47, blue: 0.70, alpha: 1)
        case .jvm: .systemTeal
        case .go: .systemCyan
        case .elixir, .haskell, .dotnet, .terraform: .systemPurple
        case .zig: .systemYellow
        case .cmake: .systemGreen
        case .dart: NSColor(srgbRed: 0.0, green: 0.55, blue: 0.80, alpha: 1)
        case .php: .systemIndigo
        case .ruby: .systemRed
        case .gameEngine: .systemPink
        case .macOS, .generic: .secondaryLabelColor
        }
    }

    static func icon(for name: String, kind: NodeKind) -> NSImage {
        let ext = (name as NSString).pathExtension.lowercased()
        let key: String
        let type: UTType
        switch kind {
        case .directory:
            // Packages (.app, .xcodeproj, .photoslibrary, …) get their own icon; plain folders share one.
            if !ext.isEmpty, let t = UTType(filenameExtension: ext), t.conforms(to: .package) {
                key = "pkg." + ext
                type = t
            } else {
                key = "folder"
                type = .folder
            }
        case .symlink:
            key = "symlink"
            type = .symbolicLink
        case .file:
            key = "file." + ext
            type = ext.isEmpty ? .data : UTType(filenameExtension: ext) ?? .data
        case .other:
            key = "other"
            type = .item
        }
        if let cached = cache[key] { return cached }
        let image = NSWorkspace.shared.icon(for: type)
        image.size = NSSize(width: 16, height: 16)
        cache[key] = image
        return image
    }
}

/// Renders the app's own window to a PNG — used by `--snapshot` for automated UI checks,
/// without needing Screen Recording permission.
@MainActor func snapshotMainWindow(to path: String) -> Bool {
    guard let window = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }),
          let view = window.contentView?.superview ?? window.contentView,
          let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
    view.cacheDisplay(in: view.bounds, to: rep)
    // The root column's footer is SwiftUI hosted inside the AppKit columns, which cacheDisplay
    // skips; draw it on top, rendered on its own.
    if let context = NSGraphicsContext(bitmapImageRep: rep) {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        func walk(_ v: NSView) {
            if v is NSHostingView<HiddenSpaceRow>, !v.isHiddenOrHasHiddenAncestor, v.bounds.height > 0,
               let sub = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                v.cacheDisplay(in: v.bounds, to: sub)
                sub.draw(in: v.convert(v.bounds, to: view), from: .zero, operation: .sourceOver, fraction: 1,
                         respectFlipped: true, hints: nil)
            }
            v.subviews.forEach(walk)
        }
        walk(view)
        NSGraphicsContext.restoreGraphicsState()
    }
    guard let data = rep.representation(using: .png, properties: [:]) else { return false }
    return FileManager.default.createFile(atPath: path, contents: data)
}
