import AppKit
import CryptoKit
import DiskScan
import Observation
import Quartz

/// Something the user can scan: a volume, the home folder, or a chosen folder.
struct ScanTarget: Identifiable, Hashable {
    let name: String
    let path: String
    let systemImage: String
    /// Bytes in use on the volume, when known — drives the progress estimate.
    var usedBytes: UInt64?
    var totalBytes: UInt64?
    /// On a network share. Changes made on the server (or by other computers) produce no
    /// file-system events on this Mac, so such scans can't be kept up to date by watching.
    var isNetwork = false
    /// Always on the start screen (drives, Home), so it never takes a recent-folders slot.
    var isPinned = false
    var id: String { path }

    static let networkImage = "externaldrive.connected.to.line.below"

    static func isOnNetworkVolume(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == false
    }

    static let dataVolume = "/System/Volumes/Data"

    static func folder(_ url: URL) -> ScanTarget {
        let path = url.standardizedFileURL.path
        let network = isOnNetworkVolume(url)
        return ScanTarget(name: path == "/" ? "/" : url.lastPathComponent, path: path,
                          systemImage: network ? networkImage : "folder", isNetwork: network)
    }

    static func available() -> [ScanTarget] {
        let keys: Set<URLResourceKey> = [.volumeNameKey, .volumeIsRootFileSystemKey, .volumeIsInternalKey,
                                         .volumeIsLocalKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey]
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
                volumes.insert(ScanTarget(name: v.volumeName ?? "Macintosh HD", path: path, systemImage: "internaldrive",
                                          usedBytes: used, totalBytes: total, isPinned: true), at: 0)
            } else {
                let network = v.volumeIsLocal == false
                let image = network ? networkImage : v.volumeIsInternal == true ? "internaldrive" : "externaldrive"
                volumes.append(ScanTarget(name: v.volumeName ?? url.lastPathComponent, path: url.path, systemImage: image,
                                          usedBytes: used, totalBytes: total, isNetwork: network, isPinned: true))
            }
        }
        let home = ScanTarget(name: "Home", path: NSHomeDirectory(), systemImage: "house", isPinned: true)
        volumes.insert(home, at: min(1, volumes.count))
        return volumes
    }
}

/// How columns order their rows.
enum SortOrder: String, CaseIterable {
    case size, name
}

/// Where scans are saved between launches: one LZ4 file per scanned root, in Caches.
enum ScanStore {
    /// The self-test points the store at a scratch folder so it never touches real saved scans.
    nonisolated(unsafe) static var directoryOverride: URL?
    static var directory: URL { directoryOverride ?? defaultDirectory }
    private static let defaultDirectory: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let directory = caches.appendingPathComponent(Bundle.main.bundleIdentifier ?? "Hoardscope", isDirectory: true)
            .appendingPathComponent("Scans", isDirectory: true)
        migrateLegacyScans(caches: caches, to: directory)
        return directory
    }()
    static let fileExtension = "scan"

    /// Earlier bundle ids of the app (newest first) and their saved-scan file extensions: before
    /// release it was io.github.v7rulnik.Hoardscope, and before that Cleaner (local.cleaner.Cleaner,
    /// *.cleanerscan). Their saved scans and recent list move over once, so they keep opening instantly.
    private static let legacyStores = [("io.github.v7rulnik.Hoardscope", "scan"), ("local.cleaner.Cleaner", "cleanerscan")]

    private static func migrateLegacyScans(caches: URL, to directory: URL) {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: directory.path) else { return }
        for (bundleID, legacyExtension) in legacyStores {
            let legacy = caches.appendingPathComponent("\(bundleID)/Scans", isDirectory: true)
            guard legacy.standardizedFileURL != directory.standardizedFileURL, fm.fileExists(atPath: legacy.path) else { continue }
            try? fm.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard (try? fm.moveItem(at: legacy, to: directory)) != nil else { return }
            for name in (try? fm.contentsOfDirectory(atPath: directory.path)) ?? [] where name.hasSuffix("." + legacyExtension) {
                let from = directory.appendingPathComponent(name)
                let to = from.deletingPathExtension().appendingPathExtension(fileExtension)
                if from != to { try? fm.moveItem(at: from, to: to) }
            }
            return
        }
    }

    /// Same spelling the scanner uses for its root (symlinks resolved).
    static func canonical(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func url(forRoot rootPath: String) -> URL {
        let digest = SHA256.hash(data: Data(rootPath.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("\(digest).\(fileExtension)")
    }

    static func savedDate(forTarget path: String) -> Date? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url(forRoot: canonical(path)).path)
        return attributes?[.modificationDate] as? Date
    }

    private static func stripDataVolume(_ path: String) -> String {
        path.hasPrefix("/System/Volumes/Data/") ? String(path.dropFirst("/System/Volumes/Data".count)) : path
    }

    /// Our own saves land here; events for it must not trigger refreshes (and new saves).
    static func contains(_ path: String) -> Bool {
        let base = stripDataVolume(directory.path)
        let p = stripDataVolume(path)
        return p == base || p.hasPrefix(base + "/")
    }
}

/// Folders opened before, newest first — so their saved scans can be reopened from the start screen.
/// A small index next to the saved scans: the scans themselves are too big to read just for a list.
enum RecentScans {
    struct Entry: Codable, Hashable {
        var path: String
        var name: String
        var lastOpened: Date
    }

    static let limit = 10
    private static var url: URL { ScanStore.directory.appendingPathComponent("recent.json") }

    static func load() -> [Entry] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
    }

    static func record(_ target: ScanTarget) {
        guard !target.isPinned else { return }
        var entries = load().filter { $0.path != target.path }
        entries.insert(Entry(path: target.path, name: target.name, lastOpened: Date()), at: 0)
        let kept = Array(entries.prefix(limit))
        save(kept)
        // A folder that drops off the list takes its saved scan along, so saved scans stay bounded.
        // Never one still in use: a kept entry, or a drive shown on the start screen.
        let evicted = entries.dropFirst(limit)
        guard !evicted.isEmpty else { return }
        let inUse = Set((kept.map(\.path) + ScanTarget.available().map(\.path)).map(ScanStore.canonical))
        for entry in evicted where !inUse.contains(ScanStore.canonical(entry.path)) {
            try? FileManager.default.removeItem(at: ScanStore.url(forRoot: ScanStore.canonical(entry.path)))
        }
    }

    /// Drops the folder from the list and deletes its saved scan.
    static func forget(_ path: String) {
        save(load().filter { $0.path != path })
        try? FileManager.default.removeItem(at: ScanStore.url(forRoot: ScanStore.canonical(path)))
    }

    /// Recent folders worth offering: still there, still saved, and not already one of `shown`.
    static func targets(excluding shown: [ScanTarget]) -> [ScanTarget] {
        let shownPaths = Set(shown.map { ScanStore.canonical($0.path) })
        return load()
            .filter { !shownPaths.contains(ScanStore.canonical($0.path)) }
            .filter { FileManager.default.fileExists(atPath: $0.path) && ScanStore.savedDate(forTarget: $0.path) != nil }
            .map { ScanTarget.folder(URL(fileURLWithPath: $0.path)) }
    }

    private static func save(_ entries: [Entry]) {
        try? FileManager.default.createDirectory(at: ScanStore.directory, withIntermediateDirectories: true)
        try? JSONEncoder().encode(entries).write(to: url, options: .atomic)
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
    enum Phase: Equatable { case idle, scanning, loading, ready, failed(String) }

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

    /// The path selected through the columns: `[root, child, grandchild, …]`. While several items
    /// are selected (`multiSelection`), it ends at the folder that lists them.
    private(set) var selection: [NodeID] = [] {
        didSet { if selection != oldValue { reloadQuickLook() } }
    }
    /// Two or more items selected at once (⌘- or ⇧-click in a column or in the search results);
    /// empty otherwise. In the columns they are children of `selection.last`.
    private(set) var multiSelection: [NodeID] = [] {
        didSet { if multiSelection != oldValue { reloadQuickLook() } }
    }
    /// Folder whose largest files the inspector lists; follows column navigation.
    private(set) var largestScope: NodeID?
    private(set) var largestFiles: [NodeID] = []
    /// When on, the biggest files of the whole scan are tinted, and folders leading to them flagged.
    var highlightLargest = true
    /// Name search over the whole scan; results replace the columns while it has text.
    var searchText = "" {
        didSet {
            guard searchText != oldValue else { return }
            if searchText.isEmpty { fitSelectionToColumns() }
            scheduleSearch()
        }
    }
    private(set) var searchResult: SearchResult?
    private(set) var isSearching = false
    /// Prunes the columns to folders their tools recreate (node_modules, build output, caches) and
    /// the folders leading to them, sized by the regenerable bytes they hold.
    var showRegenerable = false {
        didSet {
            guard showRegenerable != oldValue else { return }
            regenerableGroup = nil
            regenerableOverview = []
            scheduleRegenerableIndex()
            if !searchText.isEmpty { scheduleSearch() }
        }
    }
    /// Narrows the regenerable view to one kind of folder.
    var regenerableGroup: KnownFolder? {
        didSet {
            guard regenerableGroup != oldValue else { return }
            scheduleRegenerableIndex()
            if !searchText.isEmpty { scheduleSearch() }
        }
    }
    /// What the pruned columns show; nil when the filter is off or still being computed.
    private(set) var regenerable: RegenerableIndex?
    /// Bumped when `regenerable` changes, so the columns reload.
    private(set) var regenerableRevision = 0
    /// Totals per kind for the whole regenerable space, kept while one kind is picked.
    private(set) var regenerableOverview: [KnownFolderGroup] = []
    private var regenerableTask: Task<Void, Never>?
    private var lastRegenerableIndex = ContinuousClock.now - .seconds(60)
    private var deferredRegenerable: Task<Void, Never>?
    /// The flat results list replaces the columns while searching.
    var isFiltering: Bool { !searchText.isEmpty }
    private var searchTask: Task<Void, Never>?
    nonisolated static let searchLimit = 500

    /// Column order; remembered across launches.
    var sortOrder = SortOrder(rawValue: UserDefaults.standard.string(forKey: "sortOrder") ?? "") ?? .size {
        didSet { UserDefaults.standard.set(sortOrder.rawValue, forKey: "sortOrder") }
    }
    private(set) var hotFiles: Set<NodeID> = []
    private(set) var hotFolders: Set<NodeID> = []
    /// For a scan of a whole drive: the used space the scan found no files for, and where it goes.
    private(set) var hiddenSpace: HiddenSpace?
    private var hiddenSpaceTask: Task<Void, Never>?
    private var deferredHiddenSpace: Task<Void, Never>?
    private var lastHiddenSpace = ContinuousClock.now - .seconds(60)

    private(set) var hasFullDiskAccess = Privacy.hasFullDiskAccess
    var errorMessage: String?
    /// Where the most recent Move to Trash put things (used by the self-test cleanup).
    private(set) var lastTrashed: [URL] = []

    /// Every action is its own undo group (`registerUndo`), not whatever happened in one run-loop
    /// event: two Move to Trash in a row (scripted, or faster than an event) must undo one at a time.
    let undoManager: UndoManager = {
        let manager = UndoManager()
        manager.groupsByEvent = false
        return manager
    }()
    /// Bumped when the undo stack changes, so menu items re-read `canUndo` / titles.
    private var undoRevision = 0

    /// Directories waiting to be re-read from disk (value: deep), processed by `drainRefreshes`.
    private var pendingRefresh: [NodeID: Bool] = [:]
    /// Some pending refresh was asked for by the user (Undo, Redo): show its result right away.
    private var pendingIsUrgent = false
    /// Background changes (file-system events) update the UI at most this often.
    static let backgroundUpdateInterval: Duration = .seconds(2)
    private var lastTreeUpdate = ContinuousClock.now - .seconds(60)
    private var deferredTreeUpdate: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private(set) var isRefreshing = false
    /// Select these items once a refresh brings them (back) into the tree — e.g. after Undo.
    private var pendingReveal: (parent: NodeID, names: [String])?

    enum Reclaimable: Equatable {
        case calculating
        /// Estimated bytes freed, and the item's size when it was calculated (to notice changes).
        case done(UInt64, sizeThen: UInt64)
        case failed(String)
    }
    /// "What would deleting this free?" results, per item, kept until the item changes.
    private(set) var reclaimable: [NodeID: Reclaimable] = [:]

    /// The tree came from a saved scan rather than a scan just now.
    private(set) var loadedFromCache = false
    /// When the tree's contents were last read from disk in full (network shares, which can't be watched).
    private(set) var contentsAsOf: Date?
    private var revalidationStarted: Date?
    /// A network share's background rescan is running (long, worth showing — unlike the
    /// millisecond refreshes live updates do all the time).
    var isRevalidating: Bool { revalidationStarted != nil }

    /// Items the Trash refused (e.g. on a network share): waiting for "Delete Immediately" or Cancel.
    struct PendingDelete: Identifiable {
        let id = UUID()
        let nodes: [NodeID]
        let names: [String]
    }
    private(set) var pendingDelete: PendingDelete?
    /// How Move to Trash talks to the file system; the self-test swaps it to simulate a volume
    /// without a Trash.
    var trashItem: (URL) throws -> URL? = { url in
        var trashed: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
        return trashed as URL?
    }
    /// Replaying file-system events that happened since the saved scan.
    private(set) var isCatchingUp = false
    private var watcher: TreeWatcher?
    /// Highest FSEvents ID received; becomes the tree's `eventID` once its refreshes are applied.
    private var pendingEventID: UInt64 = 0
    private var isDirty = false
    private var saveTask: Task<Void, Never>?
    private var loadToken: UUID?

    /// The one selected item; nil when nothing or several things are selected.
    var selectedNode: NodeID? { multiSelection.isEmpty && selection.count > 1 ? selection.last : nil }
    /// What Move to Trash, Reveal in Finder, Copy Path and Quick Look act on.
    var selectedNodes: [NodeID] { multiSelection.isEmpty ? (selectedNode.map { [$0] } ?? []) : multiSelection }

    // MARK: Scanning

    /// Opens `target`: instantly from its saved scan if there is one (then catches up with what
    /// changed since), otherwise with a full scan.
    func open(_ target: ScanTarget) {
        let url = ScanStore.url(forRoot: ScanStore.canonical(target.path))
        guard FileManager.default.fileExists(atPath: url.path) else { return scan(target) }
        RecentScans.record(target)
        reset(for: target)
        phase = .loading
        let token = UUID()
        loadToken = token
        Task {
            let result = await Task.detached(priority: .userInitiated) { Result { try FileTree.read(from: url) } }.value
            guard loadToken == token else { return }
            switch result {
            case .success(let tree):
                install(tree, fromCache: true)
            case .failure:
                try? FileManager.default.removeItem(at: url)  // unreadable or from another version
                scan(target)
            }
        }
    }

    /// A full scan from scratch.
    func scan(_ target: ScanTarget) {
        RecentScans.record(target)
        reset(for: target)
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
                install(tree, fromCache: false)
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
        loadToken = nil
        if phase == .scanning || phase == .loading { phase = .idle }
    }

    /// Back to the start screen; the scan is saved first so reopening it is instant.
    func closeScan() async {
        saveTask?.cancel()
        saveTask = nil
        await save()
        reset(for: nil)
        phase = .idle
    }

    private func reset(for target: ScanTarget?) {
        if isDirty, let tree {  // keep the outgoing tree's latest state
            let snapshot = tree.snapshot(), url = ScanStore.url(forRoot: tree.rootPath)
            Task.detached(priority: .utility) { try? snapshot.write(to: url) }
        }
        isDirty = false
        saveTask?.cancel()
        saveTask = nil
        deferredTreeUpdate?.cancel()
        deferredTreeUpdate = nil
        cancelScan()
        stopWatching()
        self.target = target
        tree = nil
        searchText = ""
        showRegenerable = false
        regenerableTask?.cancel()
        deferredRegenerable?.cancel()
        deferredRegenerable = nil
        loadedFromCache = false
        contentsAsOf = nil
        revalidationStarted = nil
        pendingDelete = nil
        pendingRefresh = [:]
        pendingReveal = nil
        reclaimable = [:]
        undoManager.removeAllActions()
        undoChanged()
        selection = []
        multiSelection = []
        largestScope = nil
        largestFiles = []
        hotFiles = []
        hotFolders = []
        hiddenSpaceTask?.cancel()
        hiddenSpaceTask = nil
        deferredHiddenSpace?.cancel()
        deferredHiddenSpace = nil
        hiddenSpace = nil
        scannedEntries = 0
        scannedBytes = 0
        hasFullDiskAccess = Privacy.hasFullDiskAccess
    }

    func chooseFolderAndScan() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Open"
        if panel.runModal() == .OK, let url = panel.url { open(.folder(url)) }
    }

    private func install(_ tree: FileTree, fromCache: Bool) {
        self.tree = tree
        loadedFromCache = fromCache
        selection = [tree.root]
        largestScope = tree.root
        revision += 1
        refreshDerived()
        phase = .ready
        measureHiddenSpace(force: true)
        contentsAsOf = tree.stats.scannedAt
        if target?.isNetwork == true {
            // Nothing to listen to: show the saved scan right away and re-read it in the background.
            if fromCache {
                revalidationStarted = Date()
                scheduleRefresh([tree.root], deep: true, urgent: false)
            }
        } else {
            startWatching(tree)
        }
        if !fromCache {
            isDirty = true
            saveSoon(after: .zero)
        }
    }

    // MARK: Keeping up with the disk

    /// Watches the scanned folder from the tree's event ID on: first replays what changed since
    /// (while the app was closed, or during the scan), then follows live changes.
    private func startWatching(_ tree: FileTree) {
        stopWatching()
        isCatchingUp = true
        pendingEventID = tree.eventID
        watcher = TreeWatcher(path: tree.rootPath, since: tree.eventID) { [weak self] event in
            Task { @MainActor in self?.handle(event, from: tree) }
        }
        if watcher == nil { isCatchingUp = false }
    }

    private func stopWatching() {
        watcher?.stop()
        watcher = nil
        isCatchingUp = false
    }

    private func handle(_ event: TreeWatcher.Event, from source: FileTree) {
        guard let tree, tree === source else { return }
        switch event {
        case .changed(let changes, let upTo):
            pendingEventID = max(pendingEventID, upTo)
            let work = tree.directoriesToRefresh(for: changes.filter { !ScanStore.contains($0.path) })
            for item in work { scheduleRefresh([item.directory], deep: item.deep, urgent: false) }
            if pendingRefresh.isEmpty, refreshTask == nil { tree.eventID = pendingEventID }
        case .historyDone:
            isCatchingUp = false
        case .rescanNeeded:
            rescan()
        }
    }

    // MARK: Saving

    /// Saves within `delay`. Further changes meanwhile ride along with that save instead of
    /// pushing it back (on a busy disk changes never stop, so a debounce would never fire).
    private func saveSoon(after delay: Duration = .seconds(60)) {
        if delay == .zero { saveTask?.cancel() } else if saveTask != nil { return }
        saveTask = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            saveTask = nil
            await save()
        }
    }

    /// Writes the current tree in the background (it is snapshotted first, so the UI keeps going).
    func save() async {
        guard let tree, isDirty else { return }
        isDirty = false
        let snapshot = tree.snapshot(), url = ScanStore.url(forRoot: tree.rootPath)
        do {
            try await Task.detached(priority: .utility) { try snapshot.write(to: url) }.value
        } catch {
            isDirty = true
        }
    }

    /// For app termination, where there is no time for a background task.
    func saveNow() {
        guard let tree, isDirty else { return }
        try? tree.write(to: ScanStore.url(forRoot: tree.rootPath))
        isDirty = false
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
        guard let tree, path != selection || !multiSelection.isEmpty else { return }
        selection = path
        multiSelection = []
        let scope = path.last(where: tree.isDirectory) ?? tree.root
        if scope != largestScope {
            largestScope = scope
            largestFiles = tree.largestFiles(limit: Self.largestListCount, under: scope)
        }
    }

    /// Several items of one column: `items` are children of the last folder of `folderPath`.
    func select(_ items: [NodeID], in folderPath: [NodeID]) {
        guard items.count > 1 else { return select(folderPath + items) }
        select(folderPath)
        multiSelection = items
    }

    /// Several search results, from anywhere in the tree.
    func select(searchResults items: [NodeID]) {
        guard let tree, let first = items.first else { return }
        guard items.count > 1 else { return reveal(first) }
        selection = tree.ancestry(tree.parent(first) ?? tree.root)
        multiSelection = items
    }

    /// Jumps the columns to `id` (e.g. from the largest-files list) without changing the list's scope.
    func reveal(_ id: NodeID) {
        guard let tree else { return }
        selection = tree.ancestry(id)
        multiSelection = []
    }

    /// Keeps a multi-selection consistent as items come and go: two or more stay a multi-selection;
    /// a single one left becomes the plain selection (when it is in the column the path ends at).
    private func setMultiSelection(_ items: [NodeID]) {
        guard let tree else { return }
        if items.count > 1 { multiSelection = items; return }
        multiSelection = []
        if let only = items.first, tree.parent(only) == selection.last { selection.append(only) }
    }

    /// Leaving search keeps a multi-selection only if the columns can show it (all in one folder).
    private func fitSelectionToColumns() {
        guard let tree, let first = multiSelection.first else { return }
        let parent = tree.parent(first)
        if multiSelection.contains(where: { tree.parent($0) != parent }) { reveal(first) }
    }

    private func reloadQuickLook() {
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible {
            QLPreviewPanel.shared().reloadData()
        }
    }

    // MARK: Actions

    private struct TrashRecord {
        let parent: NodeID
        let name: String
        let original: URL
        let trashed: URL
    }

    func moveToTrash(_ ids: [NodeID]) {
        guard let tree else { return }
        var failures: [String] = []
        var records: [TrashRecord] = []
        lastTrashed = []
        var noTrash: [NodeID] = []
        // An item inside another one being trashed goes along with it.
        let all = Set(ids)
        let topLevel = ids.filter { id in !tree.ancestry(id).dropLast().contains(where: all.contains) }
        for id in topLevel where id != tree.root && !tree.isRemoved(id) {
            let url = URL(fileURLWithPath: tree.path(id))
            do {
                let trashed = try trashItem(url)
                if let trashed, let parent = tree.parent(id) {
                    lastTrashed.append(trashed)
                    records.append(TrashRecord(parent: parent, name: tree.name(id), original: url, trashed: trashed))
                }
                tree.remove(id)
            } catch where Self.trashUnavailable(error, at: url) {
                noTrash.append(id)
            } catch {
                failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        if !noTrash.isEmpty { pendingDelete = PendingDelete(nodes: noTrash, names: noTrash.map(tree.name)) }
        treeChanged()
        if !records.isEmpty {
            registerUndo(Self.trashActionName(records.count)) { $0.putBack(records) }
            undoChanged()
        }
        if !failures.isEmpty { errorMessage = failures.joined(separator: "\n") }
    }

    /// The volume has no Trash to move to (typical for network shares), as opposed to e.g. a
    /// permission problem that deleting wouldn't solve either.
    static func trashUnavailable(_ error: Error, at url: URL) -> Bool {
        let e = error as NSError
        if e.domain == NSCocoaErrorDomain, e.code == NSFeatureUnsupportedError { return true }
        if let posix = e.userInfo[NSUnderlyingErrorKey] as? NSError, posix.domain == NSPOSIXErrorDomain,
           posix.code == Int(ENOTSUP) || posix.code == Int(EXDEV) { return true }
        return ScanTarget.isOnNetworkVolume(url)
    }

    /// The confirmed fallback when the Trash isn't available. Can't be undone.
    func deleteImmediately(_ request: PendingDelete) {
        pendingDelete = nil
        guard let tree else { return }
        var failures: [String] = []
        for id in request.nodes where !tree.isRemoved(id) {
            let url = URL(fileURLWithPath: tree.path(id))
            do {
                try FileManager.default.removeItem(at: url)
                tree.remove(id)
            } catch {
                failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        treeChanged()
        if !failures.isEmpty { errorMessage = failures.joined(separator: "\n") }
    }

    func cancelPendingDelete() { pendingDelete = nil }

    private func registerUndo(_ name: String, _ action: @escaping @MainActor (ScanModel) -> Void) {
        undoManager.beginUndoGrouping()
        undoManager.registerUndo(withTarget: self) { model in MainActor.assumeIsolated { action(model) } }
        undoManager.setActionName(name)
        undoManager.endUndoGrouping()
    }

    private static func trashActionName(_ count: Int) -> String {
        count == 1 ? "Move to Trash" : "Move \(count) Items to Trash"
    }

    /// Undo of Move to Trash: move the items back, then let a refresh of their folders pick them up.
    private func putBack(_ records: [TrashRecord]) {
        var restored: [TrashRecord] = []
        var failures: [String] = []
        for record in records.reversed() {
            do {
                try FileManager.default.moveItem(at: record.trashed, to: record.original)
                restored.append(record)
            } catch {
                failures.append("\(record.name): \(error.localizedDescription)")
            }
        }
        if !restored.isEmpty {
            registerUndo(Self.trashActionName(restored.count)) { $0.trashAgain(restored) }
            // Put back from one folder (the usual case): select everything that came back.
            if Set(restored.map(\.parent)).count == 1 { pendingReveal = (restored[0].parent, restored.map(\.name)) }
            scheduleRefresh(restored.map(\.parent))
        }
        undoChanged()
        if !failures.isEmpty { errorMessage = "Couldn’t put back:\n" + failures.joined(separator: "\n") }
    }

    /// Redo of Move to Trash. Works from the paths, so it doesn't matter whether the refresh that
    /// re-added the items has finished yet.
    private func trashAgain(_ records: [TrashRecord]) {
        var again: [TrashRecord] = []
        lastTrashed = []
        for record in records {
            var trashed: NSURL?
            if (try? FileManager.default.trashItem(at: record.original, resultingItemURL: &trashed)) != nil,
               let trashed {
                lastTrashed.append(trashed as URL)
                again.append(TrashRecord(parent: record.parent, name: record.name, original: record.original,
                                         trashed: trashed as URL))
            }
        }
        if !again.isEmpty {
            registerUndo(Self.trashActionName(again.count)) { $0.putBack(again) }
        }
        scheduleRefresh(records.map(\.parent))
        undoChanged()
    }

    var canUndo: Bool { _ = undoRevision; return undoManager.canUndo }
    var canRedo: Bool { _ = undoRevision; return undoManager.canRedo }
    var undoTitle: String { _ = undoRevision; return undoManager.undoMenuItemTitle }
    var redoTitle: String { _ = undoRevision; return undoManager.redoMenuItemTitle }
    func undo() { if undoManager.canUndo { undoManager.undo(); undoChanged() } }
    func redo() { if undoManager.canRedo { undoManager.redo(); undoChanged() } }
    private func undoChanged() { undoRevision += 1 }

    // MARK: Refreshing from disk

    /// Re-reads these directories off the main thread and applies the result, keeping everything
    /// that didn't change. Requests made while one batch runs are merged into the next.
    func scheduleRefresh(_ dirs: [NodeID], deep: Bool = false, urgent: Bool = true) {
        for d in dirs { pendingRefresh[d] = (pendingRefresh[d] ?? false) || deep }
        if urgent { pendingIsUrgent = true }
        guard refreshTask == nil else { return }
        refreshTask = Task {
            await drainRefreshes()
            refreshTask = nil
        }
    }

    private func drainRefreshes() async {
        defer { isRefreshing = false }
        while let tree, !pendingRefresh.isEmpty {
            isRefreshing = true
            let batch = pendingRefresh
            let urgent = pendingIsUrgent
            pendingRefresh = [:]
            pendingIsUrgent = false
            // Parents first: a parent's refresh may already drop a child that is also queued.
            let requests = batch
                .filter { !tree.isRemoved($0.key) }
                .map { tree.refreshRequest(for: $0.key, deep: $0.value) }
                .sorted { $0.path.count < $1.path.count }
            let plans = await Task.detached(priority: .utility) { requests.map { $0.prepare() } }.value
            guard self.tree === tree else { return }  // a new scan replaced the tree meanwhile
            for plan in plans {
                if case .needsFollowUp(let more) = tree.apply(plan) {
                    for m in more { pendingRefresh[m] = true }
                }
            }
            if urgent { treeChanged() } else { treeChangedInBackground() }
        }
        // Everything received so far is applied now.
        if let tree { tree.eventID = max(tree.eventID, pendingEventID) }
        if let started = revalidationStarted {
            revalidationStarted = nil
            contentsAsOf = started
            treeChanged()
        }
    }

    /// A change nobody is waiting for (file-system events): the tree itself is already updated, but
    /// the UI and derived lists are refreshed at most every `backgroundUpdateInterval`. On a whole
    /// disk something changes every second, and redrawing for each of those adds up.
    private func treeChangedInBackground() {
        guard deferredTreeUpdate == nil else { return }
        let due = lastTreeUpdate + Self.backgroundUpdateInterval
        if ContinuousClock.now >= due { return treeChanged(background: true) }
        deferredTreeUpdate = Task {
            try? await Task.sleep(until: due, clock: .continuous)
            guard !Task.isCancelled else { return }
            treeChanged(background: true)
        }
    }

    /// After any in-place change: drop selection entries that no longer exist, update derived lists.
    private func treeChanged(background: Bool = false) {
        lastTreeUpdate = .now
        deferredTreeUpdate?.cancel()
        deferredTreeUpdate = nil
        guard let tree else { return }
        if let cut = selection.firstIndex(where: tree.isRemoved) {
            // Refreshed folders get new nodes; follow the same names down so the columns stay put.
            var path = Array(selection[..<cut])
            for name in selection[cut...].map(tree.name) {
                guard let parent = path.last,
                      let match = tree.children(parent).first(where: { tree.name($0) == name }) else { break }
                path.append(match)
            }
            selection = path
        }
        if let scope = largestScope, tree.isRemoved(scope) {
            largestScope = selection.last(where: tree.isDirectory) ?? tree.root
        }
        if !multiSelection.isEmpty {
            // Trashed items drop out; items in re-read folders are followed by name, like the path.
            let folder = selection.last
            let kept = multiSelection.compactMap { id -> NodeID? in
                guard tree.isRemoved(id) else { return id }
                let name = tree.name(id)
                return folder.flatMap { f in tree.children(f).first { tree.name($0) == name } }
            }
            setMultiSelection(kept)
        }
        if let (parent, names) = pendingReveal, !tree.isRemoved(parent) {
            let wanted = Set(names)
            let restored = tree.children(parent).filter { wanted.contains(tree.name($0)) }
            if !restored.isEmpty {
                pendingReveal = nil
                selection = tree.ancestry(parent)
                multiSelection = []
                setMultiSelection(restored)
            }
        }
        reclaimable = reclaimable.filter { id, state in
            guard !tree.isRemoved(id) else { return false }
            if case .done(_, let sizeThen) = state { return tree.size(id) == sizeThen }
            return true
        }
        revision += 1
        refreshDerived()
        measureHiddenSpace()
        isDirty = true
        saveSoon()
        if !searchText.isEmpty { scheduleSearch() }  // keep results current (deleted items drop out)
        if showRegenerable { refreshRegenerableIndex(background: background) }
    }

    // MARK: Regenerable view

    /// Recomputes what the pruned columns show (~0.5 s on a whole disk, off the main thread).
    private func scheduleRegenerableIndex() {
        regenerableTask?.cancel()
        guard let tree, showRegenerable else {
            if regenerable != nil {
                regenerable = nil
                regenerableRevision += 1
            }
            return
        }
        lastRegenerableIndex = .now
        let group = regenerableGroup
        regenerableTask = Task {
            let snapshot = tree.snapshot()
            let index = await Task.detached(priority: .userInitiated) { snapshot.regenerableIndex(group: group) }.value
            guard !Task.isCancelled, self.tree === tree, showRegenerable, regenerableGroup == group else { return }
            regenerable = index
            if group == nil { regenerableOverview = index.groups }
            pruneSelectionToRegenerable()
            regenerableRevision += 1
        }
    }

    /// Live updates on a busy disk come every couple of seconds; recompute at most every 10 s for
    /// those. The user's own changes (trash, undo) recompute right away.
    private func refreshRegenerableIndex(background: Bool) {
        let due = lastRegenerableIndex + .seconds(10)
        if !background || ContinuousClock.now >= due {
            deferredRegenerable?.cancel()
            deferredRegenerable = nil
            return scheduleRegenerableIndex()
        }
        guard deferredRegenerable == nil else { return }
        deferredRegenerable = Task {
            try? await Task.sleep(until: due, clock: .continuous)
            guard !Task.isCancelled else { return }
            deferredRegenerable = nil
            scheduleRegenerableIndex()
        }
    }

    /// Whether `id` appears in the pruned columns: the root, a folder leading to regenerable space,
    /// or anything inside a regenerable folder.
    func isVisibleInRegenerableView(_ id: NodeID) -> Bool {
        guard let tree, let index = regenerable else { return true }
        if id == tree.root || index.leadsToRegenerable(id) { return true }
        var cur = tree.parent(id)
        while let c = cur {
            if index.roots.contains(c) { return true }
            cur = tree.parent(c)
        }
        return false
    }

    private func pruneSelectionToRegenerable() {
        if let cut = selection.firstIndex(where: { !isVisibleInRegenerableView($0) }) {
            selection = Array(selection[..<cut])
        }
    }

    // MARK: Search

    /// Searches a snapshot of the tree off the main thread (~20 ms for 6M entries), after a short
    /// pause so fast typing doesn't queue up searches.
    private func scheduleSearch() {
        searchTask?.cancel()
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard let tree, !query.isEmpty || showRegenerable else {
            searchResult = nil
            isSearching = false
            return
        }
        isSearching = true
        let regenerable = showRegenerable, group = regenerableGroup
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }
            let snapshot = tree.snapshot()
            let result = await Task.detached(priority: .userInitiated) {
                snapshot.search(query, regenerableOnly: regenerable, group: group, limit: Self.searchLimit)
            }.value
            guard !Task.isCancelled, self.tree === tree else { return }
            searchResult = result
            if regenerable, group == nil { regenerableOverview = result?.groups ?? [] }
            isSearching = false
        }
    }

    /// Leaves search and shows `id` in the columns.
    func showInColumns(_ id: NodeID) {
        searchText = ""
        if showRegenerable, !isVisibleInRegenerableView(id) { showRegenerable = false }
        reveal(id)
    }

    // MARK: Space the scan can't see

    /// Re-measures `hiddenSpace` off the main thread. Only drive scans have one; while files keep
    /// changing it is re-measured at most every 30 s (it runs `diskutil`).
    private func measureHiddenSpace(force: Bool = false) {
        guard let tree, phase == .ready else { return }
        let due = lastHiddenSpace + .seconds(30)
        if !force, ContinuousClock.now < due || hiddenSpaceTask != nil {
            // Measure once more after the changes, so the last state is the one shown.
            if deferredHiddenSpace == nil {
                deferredHiddenSpace = Task {
                    try? await Task.sleep(until: max(due, .now + .seconds(1)), clock: .continuous)
                    guard !Task.isCancelled else { return }
                    deferredHiddenSpace = nil
                    measureHiddenSpace()
                }
            }
            return
        }
        lastHiddenSpace = .now
        let root = tree.rootPath, scanned = tree.size(tree.root)
        hiddenSpaceTask = Task {
            let measured = await Task.detached(priority: .utility) {
                HiddenSpace.measure(root: root, scannedBytes: scanned)
            }.value
            guard !Task.isCancelled else { return }  // reset: a newer task may be running already
            hiddenSpaceTask = nil
            guard self.tree === tree else { return }
            hiddenSpace = measured
        }
    }

    // MARK: Space freed by deleting

    /// Works out, off the main thread, how much deleting `id` would really free (clone and
    /// snapshot aware). Folders are rescanned for this, so it can take a while for big ones.
    func calculateReclaimable(_ id: NodeID) {
        guard let tree, reclaimable[id] != .calculating else { return }
        reclaimable[id] = .calculating
        let path = tree.path(id), sizeThen = tree.size(id)
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try Scanner.reclaimableBytes(atPath: path) }
            }.value
            guard self.tree === tree, !tree.isRemoved(id) else { return }
            switch result {
            case .success(let bytes): reclaimable[id] = .done(bytes, sizeThen: sizeThen)
            case .failure(let error): reclaimable[id] = .failed("\(error)")
            }
        }
    }

    // MARK: Quick Look

    /// What Quick Look shows: the selected items.
    var quickLookURLs: [URL] {
        guard let tree else { return [] }
        return selectedNodes.map { URL(fileURLWithPath: tree.path($0)) }
    }

    func toggleQuickLook() {
        let panel = QLPreviewPanel.shared()!
        if QLPreviewPanel.sharedPreviewPanelExists(), panel.isVisible { panel.orderOut(nil) }
        else { panel.makeKeyAndOrderFront(nil) }
    }

    func moveSelectionToTrash() {
        moveToTrash(selectedNodes)
    }

    func revealInFinder(_ id: NodeID) { revealInFinder([id]) }

    func revealInFinder(_ ids: [NodeID]) {
        guard let tree, !ids.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(ids.map { URL(fileURLWithPath: tree.path($0)) })
    }

    func open(_ id: NodeID) {
        guard let tree else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: tree.path(id)))
    }

    func copyPath(_ id: NodeID) { copyPaths([id]) }

    /// One path per line.
    func copyPaths(_ ids: [NodeID]) {
        guard !ids.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ids.map(displayPath).joined(separator: "\n"), forType: .string)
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
