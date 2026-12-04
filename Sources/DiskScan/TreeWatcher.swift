import CoreServices
import Foundation

/// Watches a directory tree with FSEvents and reports which directories changed.
///
/// Started with the event ID a tree was last brought up to date at, it first replays everything
/// that happened since — even while the app wasn't running — then keeps reporting live changes.
/// FSEvents reports directories, not files: each change names a directory whose entries changed.
public final class TreeWatcher: @unchecked Sendable {
    public struct Change: Sendable, Hashable {
        public let path: String
        /// FSEvents coalesced or dropped events: everything below `path` may have changed.
        public let recursive: Bool

        public init(path: String, recursive: Bool) {
            self.path = path
            self.recursive = recursive
        }
    }

    public enum Event: Sendable {
        /// Directories changed; events up to `upTo` are included.
        case changed([Change], upTo: UInt64)
        /// The replay of past events (since the requested ID) is complete.
        case historyDone
        /// The watched root was moved or deleted, or event IDs wrapped: only a full scan helps.
        case rescanNeeded
    }

    /// The system-wide FSEvents ID right now. Taken *before* a scan, it marks what the scan includes.
    public static var currentEventID: UInt64 { FSEventsGetCurrentEventId() }

    public let path: String
    private let handler: @Sendable (Event) -> Void
    private let queue = DispatchQueue(label: "TreeWatcher")
    private var stream: FSEventStreamRef?

    /// Starts watching `path`. With `since`, past events after that ID are delivered first.
    public init?(path: String, since eventID: UInt64? = nil, latency: TimeInterval = 1.0,
                 handler: @escaping @Sendable (Event) -> Void) {
        self.path = path
        self.handler = handler
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, ids in
            guard let info else { return }
            Unmanaged<TreeWatcher>.fromOpaque(info).takeUnretainedValue()
                .deliver(count: count, paths: paths, flags: flags, ids: ids)
        }
        let createFlags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes
            | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer)
        let since = eventID ?? FSEventStreamEventId(kFSEventStreamEventIdSinceNow)
        guard let stream = FSEventStreamCreate(nil, callback, &context, [path] as CFArray, since, latency, createFlags)
        else { return nil }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
            return nil
        }
    }

    deinit { stop() }

    public func stop() {
        guard let stream else { return }
        self.stream = nil
        queue.sync {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
        }
        FSEventStreamRelease(stream)
    }

    private func deliver(count: Int, paths: UnsafeMutableRawPointer,
                         flags: UnsafePointer<FSEventStreamEventFlags>, ids: UnsafePointer<FSEventStreamEventId>) {
        let list = (unsafeBitCast(paths, to: NSArray.self) as? [String]) ?? []
        let has = { (f: FSEventStreamEventFlags, bits: Int) in f & FSEventStreamEventFlags(bits) != 0 }
        var changes: [Change] = []
        var upTo: UInt64 = 0
        var historyDone = false
        var rescan = false
        for i in 0 ..< min(count, list.count) {
            let f = flags[i]
            if has(f, kFSEventStreamEventFlagHistoryDone) {
                historyDone = true
                continue
            }
            upTo = max(upTo, ids[i])
            if has(f, kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagEventIdsWrapped) {
                rescan = true
                continue
            }
            let recursive = has(f, kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
                | kFSEventStreamEventFlagKernelDropped)
            var p = list[i]
            while p.count > 1, p.hasSuffix("/") { p.removeLast() }
            changes.append(Change(path: p, recursive: recursive))
        }
        if rescan { handler(.rescanNeeded) }
        if !changes.isEmpty { handler(.changed(changes, upTo: upTo)) }
        if historyDone { handler(.historyDone) }
    }
}

extension FileTree {
    static let dataVolume = "/System/Volumes/Data"

    /// Components of `path` below the root, or nil if it is outside the tree. Paths on the Data
    /// volume may be reported either way round (`/Users/…` vs `/System/Volumes/Data/Users/…`).
    func relativeComponents(_ path: String) -> [Substring]? {
        let candidates = path.hasPrefix(Self.dataVolume) ? [path] : [path, Self.dataVolume + path]
        for p in candidates {
            if p == rootPath { return [] }
            let base = rootPath == "/" ? "/" : rootPath + "/"
            if p.hasPrefix(base) { return p.dropFirst(base.count).split(separator: "/") }
        }
        return nil
    }

    /// The deepest node along `path` that is in the tree, and how many components were left over.
    func deepestNode(atPath path: String) -> (node: NodeID, remaining: Int)? {
        guard let components = relativeComponents(path) else { return nil }
        var current = root
        for (i, component) in components.enumerated() {
            let match = liveChildren(of: current.index).first { nameBytes(Int($0)).elementsEqual(component.utf8) }
            guard let match else { return (current, components.count - i) }
            current = NodeID(match)
        }
        return (current, 0)
    }

    /// The node at absolute `path`, if it is in the tree.
    public func node(atPath path: String) -> NodeID? {
        guard let (node, remaining) = deepestNode(atPath: path), remaining == 0 else { return nil }
        return node
    }

    /// Turns file-system events into the smallest set of directory refreshes that covers them.
    /// A changed directory that isn't in the tree yet is found by refreshing its nearest known
    /// ancestor (new subdirectories are scanned in full there).
    public func directoriesToRefresh(for changes: [TreeWatcher.Change]) -> [(directory: NodeID, deep: Bool)] {
        var wanted: [NodeID: Bool] = [:]
        for change in changes {
            guard let (node, remaining) = deepestNode(atPath: change.path) else { continue }
            let dir = isDirectory(node) ? node : (parent(node) ?? root)
            let deep = change.recursive && remaining == 0 && dir == node
            wanted[dir] = (wanted[dir] ?? false) || deep
        }
        let deepDirs = Set(wanted.filter(\.value).keys)
        return wanted
            .filter { dir, _ in !ancestry(dir).dropLast().contains(where: deepDirs.contains) }
            .map { (directory: $0.key, deep: $0.value) }
    }
}
