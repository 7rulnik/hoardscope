import Darwin
import Foundation
import Synchronization

public struct ScanOptions: Sendable {
    /// Worker threads issuing `getattrlistbulk` calls in parallel.
    public var threads: Int
    /// Descend into other volumes mounted below the root (like `du` without `-x`).
    public var crossMountPoints: Bool
    /// Also ask APFS how many bytes each file would actually free (`ATTR_CMNEXT_PRIVATESIZE`).
    public var reclaimableSizes: Bool

    /// Measured sweet spot: past ~4–5 threads the kernel's global vnode-recycling lock dominates
    /// (opening a directory needs a vnode; the cache is small) and wall time gets *worse*.
    public static let defaultThreads = min(4, ProcessInfo.processInfo.activeProcessorCount)

    public init(threads: Int = ScanOptions.defaultThreads,
                crossMountPoints: Bool = false,
                reclaimableSizes: Bool = false) {
        self.threads = threads
        self.crossMountPoints = crossMountPoints
        self.reclaimableSizes = reclaimableSizes
    }
}

/// Live counters, safe to poll from any thread while a scan runs.
public final class ScanProgress: Sendable {
    let entriesCounter = Atomic<Int>(0)
    let directoriesCounter = Atomic<Int>(0)
    let bytesCounter = Atomic<UInt64>(0)
    let cancelledFlag = Atomic<Bool>(false)

    public init() {}

    public var entries: Int { entriesCounter.load(ordering: .relaxed) }
    public var directories: Int { directoriesCounter.load(ordering: .relaxed) }
    public var bytes: UInt64 { bytesCounter.load(ordering: .relaxed) }
    public var isCancelled: Bool { cancelledFlag.load(ordering: .relaxed) }
    public func cancel() { cancelledFlag.store(true, ordering: .relaxed) }
}

public enum ScanError: Error, CustomStringConvertible {
    case notADirectory(String)
    case cannotOpen(String, errno: Int32)
    case cancelled

    public var description: String {
        switch self {
        case .notADirectory(let p): "\(p) is not a directory"
        case .cannotOpen(let p, let e): "cannot open \(p): \(String(cString: strerror(e)))"
        case .cancelled: "scan cancelled"
        }
    }
}

public enum Scanner {
    /// Scans the directory tree at `path` once and returns it as an in-memory `FileTree`.
    /// Blocks the calling thread; run it off the main thread.
    public static func scan(_ path: String, options: ScanOptions = .init(),
                            progress: ScanProgress = .init()) throws -> FileTree {
        let clock = ContinuousClock()
        let start = clock.now
        let eventID = TreeWatcher.currentEventID  // changes from here on may be missing from the scan

        guard let resolvedC = realpath(path, nil) else { throw ScanError.cannotOpen(path, errno: errno) }
        let rootPath = String(cString: resolvedC)
        free(resolvedC)
        var st = stat()
        guard lstat(rootPath, &st) == 0 else { throw ScanError.cannotOpen(rootPath, errno: errno) }
        guard st.st_mode & S_IFMT == S_IFDIR else { throw ScanError.notADirectory(rootPath) }

        // Each directory with pending subdirectories holds one descriptor; make room for them.
        var limit = rlimit()
        if getrlimit(RLIMIT_NOFILE, &limit) == 0 {
            let wanted = min(limit.rlim_max, 10240)
            if limit.rlim_cur < wanted {
                limit.rlim_cur = wanted
                setrlimit(RLIMIT_NOFILE, &limit)
            }
        }

        let state = ScanState(rootPath: rootPath, reclaimable: options.reclaimableSizes)
        let group = DispatchGroup()
        for _ in 0 ..< max(1, options.threads) {
            group.enter()
            let thread = Thread {
                worker(state: state, options: options, progress: progress)
                group.leave()
            }
            thread.stackSize = 512 * 1024
            thread.start()
        }
        group.wait()

        if progress.isCancelled { throw ScanError.cancelled }
        if state.rootError != 0 { throw ScanError.cannotOpen(rootPath, errno: state.rootError) }

        let scanned = clock.now
        let tree = finalize(state: state, reclaimable: options.reclaimableSizes) { stats in
            stats.duration = clock.now - start
            stats.finalizeDuration = clock.now - scanned
        }
        tree.eventID = eventID
        return tree
    }

    // MARK: - Parallel walk

    private static func worker(state: ScanState, options: ScanOptions, progress: ScanProgress) {
        // Listing must never make File Provider (iCloud Drive etc.) download anything:
        // with this policy, touching a dataless object fails instead of materializing it.
        _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD,
                           IOPOL_MATERIALIZE_DATALESS_FILES_OFF)

        let reader = DirectoryReader(reclaimable: options.reclaimableSizes)
        var batch = Batch()
        let cond = state.condition

        cond.lock()
        while true {
            if progress.isCancelled, !state.stack.isEmpty {
                for job in state.stack { job.parent?.release() }
                state.stack.removeAll()
            }
            guard let job = state.stack.popLast() else {
                if state.active == 0 {
                    cond.broadcast()
                    cond.unlock()
                    return
                }
                cond.wait()
                continue
            }
            state.active += 1
            cond.unlock()

            // Disk work happens without the lock. Directories are opened relative to their
            // parent's descriptor: a single-component lookup, instead of re-resolving the full
            // path (which makes every thread contend on the same ancestor vnodes in the kernel).
            batch.reset()
            let openFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            let fd = job.name.withCString { name in
                if let parent = job.parent { openat(parent.fd, name, openFlags) } else { open(name, openFlags) }
            }
            var error = fd < 0 ? errno : 0
            job.parent?.release()
            if fd >= 0 { error = reader.read(fd: fd, into: &batch) }

            var bytes: UInt64 = 0
            for i in batch.nodes.indices {
                let node = batch.nodes[i]
                bytes &+= node.allocSize
                guard node.kind == .directory,
                      node.flags.isDisjoint(with: [.firmlink, .dataless, .unreadable]),
                      options.crossMountPoints || !node.flags.contains(.mountPoint)
                else { continue }
                let name = batch.names.withUnsafeBufferPointer {
                    String(decoding: UnsafeBufferPointer(rebasing:
                        $0[Int(node.nameOffset) ..< Int(node.nameOffset) + Int(node.nameLength)]), as: UTF8.self)
                }
                batch.subdirectories.append((i, name))
            }
            var handle: DirHandle?
            if fd >= 0 {
                if batch.subdirectories.isEmpty { close(fd) }
                else { handle = DirHandle(fd: fd, references: batch.subdirectories.count) }
            }
            progress.entriesCounter.add(batch.nodes.count, ordering: .relaxed)
            progress.directoriesCounter.add(1, ordering: .relaxed)
            progress.bytesCounter.add(bytes, ordering: .relaxed)

            cond.lock()
            state.active -= 1
            state.merge(batch, parent: job.node, handle: handle, error: error)
            if !batch.subdirectories.isEmpty || (state.stack.isEmpty && state.active == 0) {
                cond.broadcast()
            }
        }
    }

    // MARK: - Finalize: aggregate sizes bottom-up, sort children

    private static func finalize(state: ScanState, reclaimable: Bool,
                                 timing: (inout ScanStats) -> Void) -> FileTree {
        var nodes = ContiguousArray<RawNode>()
        var names = ContiguousArray<UInt8>()
        swap(&nodes, &state.nodes)
        swap(&names, &state.names)
        nodes = nodes.shrunkToFit()
        names = names.shrunkToFit()

        var stats = ScanStats()
        stats.reclaimableSizes = reclaimable
        stats.directories = 1  // root

        // Children always come after their parent, so one reverse pass sees every subtree complete.
        nodes.withUnsafeMutableBufferPointer { n in
            for i in stride(from: n.count - 1, through: 1, by: -1) {
                let node = n[i]
                let p = Int(node.parent)
                n[p].allocSize &+= node.allocSize
                n[p].logicalSize &+= node.logicalSize
                n[p].privateSize &+= node.privateSize
                n[p].itemCount &+= node.itemCount
                if node.largestFile >= 0 {
                    let current = n[p].largestFile
                    if current < 0 || n[Int(node.largestFile)].allocSize > n[Int(current)].allocSize {
                        n[p].largestFile = node.largestFile
                    }
                }

                if node.kind == .directory { stats.directories += 1 } else { stats.items += 1 }
                let f = node.flags
                if !f.isEmpty {
                    if f.contains(.unreadable) { stats.unreadable.append(NodeID(Int32(i))) }
                    if f.contains(.mountPoint) { stats.mountPointsSkipped += 1 }
                    if f.contains(.firmlink) { stats.firmlinksSkipped += 1 }
                    if f.contains(.dataless) { stats.dataless += 1 }
                    if f.contains(.hardLinkDuplicate) { stats.hardLinkDuplicates += 1 }
                }
            }
        }
        if nodes[0].flags.contains(.unreadable) { stats.unreadable.append(NodeID(0)) }
        if reclaimable {
            // Deleting the root frees a hard-linked file only if all its links are inside, and frees
            // a group of pure clones (each with private size 0) only if every copy is inside.
            var adjustment: Int64 = 0
            for g in state.linkGroups.values where g.seen < g.total { adjustment -= Int64(g.privateSize) }
            for g in state.cloneGroups.values where g.seen >= g.total { adjustment += Int64(g.allocSize) }
            stats.reclaimableAdjustment = adjustment
        }

        let order = sortChildren(nodes)
        timing(&stats)
        return FileTree(rootPath: state.rootPath, nodes: nodes, names: names, order: order, stats: stats,
                        hardLinkIDs: state.seenHardLinks)
    }

    /// Builds the per-directory "largest first" ordering, sorting directories in parallel.
    private static func sortChildren(_ nodes: ContiguousArray<RawNode>) -> ContiguousArray<Int32> {
        let count = nodes.count
        var order = ContiguousArray<Int32>(unsafeUninitializedCapacity: count) { buf, initialized in
            for i in 0 ..< count { buf[i] = Int32(i) }
            initialized = count
        }
        let dirs = (0 ..< count).filter { nodes[$0].childCount > 1 }.map(Int32.init)
        if dirs.isEmpty { return order }

        nodes.withUnsafeBufferPointer { n in
            order.withUnsafeMutableBufferPointer { o in
                // Each directory owns a disjoint slice of `order`, so parallel sorting is race-free.
                nonisolated(unsafe) let n = n
                nonisolated(unsafe) let o = o
                let chunk = max(64, dirs.count / (ProcessInfo.processInfo.activeProcessorCount * 8))
                let chunks = (dirs.count + chunk - 1) / chunk
                DispatchQueue.concurrentPerform(iterations: chunks) { c in
                    for d in dirs[c * chunk ..< min(dirs.count, (c + 1) * chunk)] {
                        let dir = n[Int(d)]
                        var slice = UnsafeMutableBufferPointer(
                            rebasing: o[Int(dir.childStart) ..< Int(dir.childStart + dir.childCount)])
                        slice.sort { a, b in
                            let sa = n[Int(a)].allocSize, sb = n[Int(b)].allocSize
                            return sa != sb ? sa > sb : a < b
                        }
                    }
                }
            }
        }
        return order
    }
}

/// Shared state of one scan. Every field is guarded by `condition`.
final class ScanState: @unchecked Sendable {
    let rootPath: String
    let condition = NSCondition()
    var nodes = ContiguousArray<RawNode>()
    var names = ContiguousArray<UInt8>()
    var seenHardLinks = Set<UInt64>()
    let reclaimable: Bool
    /// Reclaimable mode: links of each multiply-linked inode seen inside the scan.
    var linkGroups: [UInt64: (seen: UInt32, total: UInt32, privateSize: UInt64)] = [:]
    /// Reclaimable mode: members of each pure-clone group seen inside the scan.
    var cloneGroups: [UInt64: (seen: UInt32, total: UInt32, allocSize: UInt64)] = [:]
    var stack: [Job] = []
    var active = 0
    var rootError: Int32 = 0

    init(rootPath: String, reclaimable: Bool) {
        self.rootPath = rootPath
        self.reclaimable = reclaimable
        nodes.reserveCapacity(1 << 16)
        names.reserveCapacity(1 << 20)
        var root = RawNode()
        root.kind = .directory
        let bytes = Array(rootPath.utf8)
        root.nameLength = UInt16(min(bytes.count, Int(UInt16.max)))
        names.append(contentsOf: bytes.prefix(Int(root.nameLength)))
        nodes.append(root)
        stack.append(Job(node: 0, parent: nil, name: rootPath))
    }

    /// Appends one directory's entries as a contiguous block. Caller holds the lock.
    func merge(_ batch: Batch, parent: Int32, handle: DirHandle?, error: Int32) {
        let base = nodes.count
        let nameBase = UInt32(names.count)
        names.append(contentsOf: batch.names)
        for (j, var node) in batch.nodes.enumerated() {
            node.parent = parent
            node.nameOffset += nameBase
            if node.kind == .file { node.largestFile = Int32(base + j) }
            nodes.append(node)
        }
        if reclaimable {
            for link in batch.hardLinks {
                let size = batch.nodes[link.index].privateSize
                linkGroups[link.fileID, default: (0, link.linkCount, size)].seen += 1
            }
            for clone in batch.clones {
                let size = batch.nodes[clone.index].allocSize
                cloneGroups[clone.cloneID, default: (0, clone.groupSize, size)].seen += 1
            }
        }
        for (j, fileID, _) in batch.hardLinks where !seenHardLinks.insert(fileID).inserted {
            nodes[base + j].allocSize = 0
            nodes[base + j].logicalSize = 0
            nodes[base + j].privateSize = 0
            nodes[base + j].flags.insert(.hardLinkDuplicate)
        }
        nodes[Int(parent)].childStart = Int32(base)
        nodes[Int(parent)].childCount = Int32(batch.nodes.count)
        if error != 0 {
            nodes[Int(parent)].flags.insert(.unreadable)
            if parent == 0 { rootError = error }
        }
        for (j, name) in batch.subdirectories {
            stack.append(Job(node: Int32(base + j), parent: handle, name: name))
        }
    }
}

/// A directory waiting to be read: opened as `name` relative to `parent` (or as a path for the root).
struct Job {
    let node: Int32
    let parent: DirHandle?
    let name: String
}

/// An open directory descriptor shared by the jobs of its subdirectories;
/// closed when the last of them has opened its own descriptor.
final class DirHandle: Sendable {
    let fd: Int32
    private let references: Atomic<Int>

    init(fd: Int32, references: Int) {
        self.fd = fd
        self.references = Atomic(references)
    }

    func release() {
        if references.subtract(1, ordering: .acquiringAndReleasing).newValue == 0 { close(fd) }
    }
}

extension ContiguousArray {
    /// Copy without the spare capacity left over from growing during the scan.
    func shrunkToFit() -> ContiguousArray {
        guard capacity > count else { return self }
        return ContiguousArray(unsafeUninitializedCapacity: count) { buf, initialized in
            _ = buf.initialize(from: self)
            initialized = count
        }
    }
}
