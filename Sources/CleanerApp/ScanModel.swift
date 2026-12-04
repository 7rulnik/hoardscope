import AppKit
import DiskScan
import Observation

/// Something the user can scan: a volume, the home folder, or a chosen folder.
struct ScanTarget: Identifiable, Hashable {
    let name: String
    let path: String
    let systemImage: String
    /// Bytes in use on the volume, when known — drives the progress estimate.
    var usedBytes: UInt64?
    var totalBytes: UInt64?
    var id: String { path }

    static let dataVolume = "/System/Volumes/Data"

    static func folder(_ url: URL) -> ScanTarget {
        let path = url.standardizedFileURL.path
        return ScanTarget(name: path == "/" ? "/" : url.lastPathComponent, path: path, systemImage: "folder")
    }

    static func available() -> [ScanTarget] {
        let keys: Set<URLResourceKey> = [.volumeNameKey, .volumeIsRootFileSystemKey, .volumeIsInternalKey,
                                         .volumeTotalCapacityKey, .volumeAvailableCapacityKey]
        var volumes: [ScanTarget] = []
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys),
                                                         options: [.skipHiddenVolumes]) ?? []
        for url in urls {
            guard let v = try? url.resourceValues(forKeys: keys) else { continue }
            let total = v.volumeTotalCapacity.map { UInt64($0) }
            let used = total.flatMap { t in v.volumeAvailableCapacity.map { t - min(t, UInt64($0)) } }
            if v.volumeIsRootFileSystem == true {
                // The startup disk's writable content lives on the Data volume. Scanning it directly
                // skips the sealed system volume and avoids double counting through firmlinks.
                let path = FileManager.default.fileExists(atPath: dataVolume) ? dataVolume : "/"
                volumes.insert(ScanTarget(name: v.volumeName ?? "Macintosh HD", path: path,
                                          systemImage: "internaldrive", usedBytes: used, totalBytes: total), at: 0)
            } else {
                volumes.append(ScanTarget(name: v.volumeName ?? url.lastPathComponent, path: url.path,
                                          systemImage: v.volumeIsInternal == true ? "internaldrive" : "externaldrive",
                                          usedBytes: used, totalBytes: total))
            }
        }
        let home = ScanTarget(name: "Home", path: NSHomeDirectory(), systemImage: "house")
        volumes.insert(home, at: min(1, volumes.count))
        return volumes
    }
}

enum Privacy {
    /// Full Disk Access can't be queried directly, so list a folder that Unix permissions allow
    /// everyone to read and only TCC blocks (EPERM, never a prompt). The per-user TCC folder is
    /// no good: without access it pretends not to exist (ENOENT).
    static var hasFullDiskAccess: Bool {
        for probe in ["/Library/Application Support/com.apple.TCC", NSHomeDirectory() + "/Library/Safari"] {
            guard let dir = opendir(probe) else {
                if errno == EPERM || errno == EACCES { return false }
                continue
            }
            errno = 0
            let readable = readdir(dir) != nil || errno == 0
            let error = errno
            closedir(dir)
            if readable { return true }
            if error == EPERM || error == EACCES { return false }
        }
        return true
    }

    static func openFullDiskAccessSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
    }
}

@MainActor @Observable
final class ScanModel {
    enum Phase: Equatable { case idle, scanning, ready, failed(String) }

    static let hotFileCount = 50
    static let largestListCount = 100

    private(set) var phase: Phase = .idle
    private(set) var target: ScanTarget?
    private(set) var tree: FileTree?
    /// Bumped whenever `tree` changes in place, so views re-read it.
    private(set) var revision = 0

    private(set) var scannedEntries = 0
    private(set) var scannedBytes: UInt64 = 0
    private(set) var scanStarted: ContinuousClock.Instant?
    private var progress: ScanProgress?
    private var scanTask: Task<Void, Never>?

    /// The path selected through the columns: `[root, child, grandchild, …]`.
    private(set) var selection: [NodeID] = []
    /// Folder whose largest files the inspector lists; follows column navigation.
    private(set) var largestScope: NodeID?
    private(set) var largestFiles: [NodeID] = []
    /// When on, the biggest files of the whole scan are tinted, and folders leading to them flagged.
    var highlightLargest = true
    private(set) var hotFiles: Set<NodeID> = []
    private(set) var hotFolders: Set<NodeID> = []

    private(set) var hasFullDiskAccess = Privacy.hasFullDiskAccess
    var errorMessage: String?
    /// Where the most recent Move to Trash put things (for a future Undo, and the self-test cleanup).
    private(set) var lastTrashed: [URL] = []

    var selectedNode: NodeID? { selection.count > 1 ? selection.last : nil }

    // MARK: Scanning

    func scan(_ target: ScanTarget) {
        cancelScan()
        self.target = target
        tree = nil
        selection = []
        largestScope = nil
        largestFiles = []
        hotFiles = []
        hotFolders = []
        scannedEntries = 0
        scannedBytes = 0
        hasFullDiskAccess = Privacy.hasFullDiskAccess
        phase = .scanning

        let progress = ScanProgress()
        self.progress = progress
        scanStarted = .now
        let path = target.path
        scanTask = Task {
            let poll = Task {
                while !Task.isCancelled {
                    scannedEntries = progress.entries
                    scannedBytes = progress.bytes
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            defer { poll.cancel() }
            let result = await Task.detached(priority: .userInitiated) {
                Result { try Scanner.scan(path, progress: progress) }
            }.value
            guard self.progress === progress else { return }  // superseded or cancelled
            switch result {
            case .success(let tree):
                install(tree)
            case .failure(let error):
                if let e = error as? ScanError, case .cancelled = e { phase = .idle } else { phase = .failed("\(error)") }
            }
        }
    }

    func rescan() {
        if let target { scan(target) }
    }

    func cancelScan() {
        progress?.cancel()
        progress = nil
        scanTask?.cancel()
        scanTask = nil
        if phase == .scanning { phase = .idle }
    }

    func chooseFolderAndScan() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Scan"
        if panel.runModal() == .OK, let url = panel.url { scan(.folder(url)) }
    }

    private func install(_ tree: FileTree) {
        self.tree = tree
        selection = [tree.root]
        largestScope = tree.root
        revision += 1
        refreshDerived()
        phase = .ready
    }

    private func refreshDerived() {
        guard let tree else { return }
        let top = tree.largestFiles(limit: Self.hotFileCount)
        hotFiles = Set(top)
        var folders = Set<NodeID>()
        for file in top {
            var cur = tree.parent(file)
            while let c = cur, folders.insert(c).inserted { cur = tree.parent(c) }
        }
        hotFolders = folders
        largestFiles = tree.largestFiles(limit: Self.largestListCount, under: largestScope ?? tree.root)
    }

    // MARK: Selection

    /// Column navigation: also moves the largest-files scope to the deepest selected folder.
    func select(_ path: [NodeID]) {
        guard let tree, path != selection else { return }
        selection = path
        let scope = path.last(where: tree.isDirectory) ?? tree.root
        if scope != largestScope {
            largestScope = scope
            largestFiles = tree.largestFiles(limit: Self.largestListCount, under: scope)
        }
    }

    /// Jumps the columns to `id` (e.g. from the largest-files list) without changing the list's scope.
    func reveal(_ id: NodeID) {
        guard let tree else { return }
        selection = tree.ancestry(id)
    }

    // MARK: Actions

    func moveToTrash(_ ids: [NodeID]) {
        guard let tree else { return }
        var failures: [String] = []
        lastTrashed = []
        for id in ids where id != tree.root && !tree.isRemoved(id) {
            let url = URL(fileURLWithPath: tree.path(id))
            do {
                var trashed: NSURL?
                try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
                if let trashed { lastTrashed.append(trashed as URL) }
                tree.remove(id)
            } catch {
                failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        if let cut = selection.firstIndex(where: tree.isRemoved) { selection = Array(selection[..<cut]) }
        if let scope = largestScope, tree.isRemoved(scope) { largestScope = selection.last(where: tree.isDirectory) }
        revision += 1
        refreshDerived()
        if !failures.isEmpty { errorMessage = failures.joined(separator: "\n") }
    }

    func moveSelectionToTrash() {
        if let id = selectedNode { moveToTrash([id]) }
    }

    func revealInFinder(_ id: NodeID) {
        guard let tree else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: tree.path(id))])
    }

    func open(_ id: NodeID) {
        guard let tree else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: tree.path(id)))
    }

    func copyPath(_ id: NodeID) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(displayPath(id), forType: .string)
    }

    // MARK: Display

    private static let firmlinkRoots: [String] = {
        let list = (try? String(contentsOfFile: "/usr/share/firmlinks", encoding: .utf8)) ?? ""
        return list.split(separator: "\n").compactMap { $0.split(separator: "\t").first.map(String.init) }
    }()

    /// Path as the user knows it: `/Users/…` rather than `/System/Volumes/Data/Users/…`
    /// (identical files, reached through a firmlink).
    func displayPath(_ id: NodeID) -> String {
        guard let tree else { return "" }
        let path = tree.path(id)
        let prefix = ScanTarget.dataVolume
        guard path.hasPrefix(prefix + "/") else { return path }
        let rest = String(path.dropFirst(prefix.count))
        return Self.firmlinkRoots.contains { rest == $0 || rest.hasPrefix($0 + "/") } ? rest : path
    }

    func displayName(_ id: NodeID) -> String {
        guard let tree else { return "" }
        return id == tree.root ? (target?.name ?? tree.rootPath) : tree.name(id)
    }

    var estimatedFraction: Double? {
        guard let used = target?.usedBytes, used > 0 else { return nil }
        return min(0.99, Double(scannedBytes) / Double(used))
    }
}
