import Foundation

/// Index of a node inside a `FileTree`. Stable for the lifetime of the tree.
public struct NodeID: Hashable, Comparable, Sendable, Codable {
    public let rawValue: Int32
    init(_ rawValue: Int32) { self.rawValue = rawValue }
    var index: Int { Int(rawValue) }
    public static func < (a: NodeID, b: NodeID) -> Bool { a.rawValue < b.rawValue }
}

public enum NodeKind: UInt8, Sendable {
    case file, directory, symlink, other
}

public struct NodeFlags: OptionSet, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    /// iCloud / File Provider placeholder: content is not stored locally. Never descended or read.
    public static let dataless = NodeFlags(rawValue: 1 << 0)
    /// Another hard link to the same file was already counted; this one contributes 0 bytes.
    public static let hardLinkDuplicate = NodeFlags(rawValue: 1 << 1)
    /// A different volume is mounted here; not descended.
    public static let mountPoint = NodeFlags(rawValue: 1 << 2)
    /// APFS firmlink (e.g. `/Users` on the system volume); not descended to avoid double counting.
    public static let firmlink = NodeFlags(rawValue: 1 << 3)
    /// Could not be read (usually EPERM/EACCES — Full Disk Access is missing).
    public static let unreadable = NodeFlags(rawValue: 1 << 4)
    /// Removed from the tree (moved to the Trash) after the scan.
    public static let removed = NodeFlags(rawValue: 1 << 5)
}

/// One entry in the flat node table. A directory's children are `order[childStart ..< childStart + childCount]`.
/// Right after the scan that is also the contiguous block of node indices holding them (children always
/// have a larger index than their parent, which makes bottom-up passes a reverse loop); after `remove(_:)`
/// only the `order` view stays authoritative.
struct RawNode {
    /// Bytes allocated on disk. For directories: sum over the subtree.
    var allocSize: UInt64 = 0
    /// Apparent (logical) size. For directories: sum over the subtree.
    var logicalSize: UInt64 = 0
    /// Bytes that would be freed by deleting it (not shared with clones or snapshots).
    /// Equals `allocSize` unless the scan requested reclaimable sizes.
    var privateSize: UInt64 = 0
    var parent: Int32 = -1
    var childStart: Int32 = 0
    var childCount: Int32 = 0
    /// Number of non-directory entries in the subtree (1 for a file).
    var itemCount: UInt32 = 0
    /// Largest regular file in the subtree (the node itself for a file), or -1.
    var largestFile: Int32 = -1
    var nameOffset: UInt32 = 0
    var nameLength: UInt16 = 0
    var kind: NodeKind = .other
    var flags: NodeFlags = []
}

public struct ScanStats: Sendable, Codable {
    public var scannedAt = Date()
    public var duration: Duration = .zero
    public var finalizeDuration: Duration = .zero
    public var directories = 0
    public var items = 0
    public var unreadable: [NodeID] = []
    public var mountPointsSkipped = 0
    public var firmlinksSkipped = 0
    public var dataless = 0
    public var hardLinkDuplicates = 0
    public var reclaimableSizes = false
    /// Reclaimable scans: correction to the root's summed private sizes for hard links and clone
    /// groups that are (in)complete within the scan. See `FileTree.reclaimableEstimate`.
    public var reclaimableAdjustment: Int64 = 0
}

/// The result of a scan: an in-memory tree that can be navigated without touching the disk.
///
/// Reads are safe from any thread. Mutations (`remove`, `apply`) change it in place and must not run
/// concurrently with anything else — in the app all access after the scan happens on the main actor.
///
/// Node IDs never change: mutations only append nodes and flag old ones `.removed`, so IDs held by
/// the UI stay valid (removed ones can be checked with `isRemoved`).
public final class FileTree: @unchecked Sendable {
    public let rootPath: String
    public internal(set) var stats: ScanStats
    /// FSEvents ID the tree reflects: everything that happened before it is included. Set at scan
    /// start; advance it as file-system events are applied, and resume watching from it.
    public var eventID: UInt64 = 0

    var nodes: ContiguousArray<RawNode>
    var names: ContiguousArray<UInt8>
    /// Index permutation; each directory's live children are `order[childStart ..< childStart + childCount]`,
    /// sorted by allocated size, descending. Mutations may leave unused stretches behind.
    var order: ContiguousArray<Int32>
    /// Inodes of multiply-linked files already counted, so refreshes keep counting each file once.
    /// Files that had a single link at scan time are not in here: a first extra link created later
    /// is counted twice until the next full scan.
    var hardLinkIDs: Set<UInt64>

    init(rootPath: String, nodes: ContiguousArray<RawNode>, names: ContiguousArray<UInt8>,
         order: ContiguousArray<Int32>, stats: ScanStats, hardLinkIDs: Set<UInt64> = []) {
        self.rootPath = rootPath
        self.nodes = nodes
        self.names = names
        self.order = order
        self.stats = stats
        self.hardLinkIDs = hardLinkIDs
    }

    public var root: NodeID { NodeID(0) }
    public var nodeCount: Int { nodes.count }

    /// Approximate memory held by the tree's tables.
    public var memoryFootprint: Int {
        nodes.capacity * MemoryLayout<RawNode>.stride + names.capacity + order.capacity * 4
    }

    public func name(_ id: NodeID) -> String {
        let n = nodes[id.index]
        return names.withUnsafeBufferPointer { buf in
            String(decoding: UnsafeBufferPointer(rebasing: buf[Int(n.nameOffset) ..< Int(n.nameOffset) + Int(n.nameLength)]),
                   as: UTF8.self)
        }
    }

    public func path(_ id: NodeID) -> String {
        if id == root { return rootPath }
        var parts: [String] = []
        var cur: NodeID? = id
        while let c = cur, c != root {
            parts.append(name(c))
            cur = parent(c)
        }
        let base = rootPath == "/" ? "" : rootPath
        return base + "/" + parts.reversed().joined(separator: "/")
    }

    public func kind(_ id: NodeID) -> NodeKind { nodes[id.index].kind }
    public func flags(_ id: NodeID) -> NodeFlags { nodes[id.index].flags }
    public func isDirectory(_ id: NodeID) -> Bool { nodes[id.index].kind == .directory }

    /// Bytes on disk (subtree total for directories).
    public func size(_ id: NodeID) -> UInt64 { nodes[id.index].allocSize }
    public func logicalSize(_ id: NodeID) -> UInt64 { nodes[id.index].logicalSize }
    /// Bytes freed by deleting it, excluding blocks shared with clones/snapshots.
    /// `nil` unless the scan ran with `reclaimableSizes`.
    public func reclaimableSize(_ id: NodeID) -> UInt64? {
        stats.reclaimableSizes ? nodes[id.index].privateSize : nil
    }
    /// Reclaimable scans only: about how many bytes deleting the whole scanned root would free.
    /// Counts blocks no file outside shares; copies of the same data (pure APFS clones) and hard
    /// links count once when every copy is inside, and not at all otherwise. Blocks also held by
    /// local snapshots are only freed once those snapshots go away.
    public var reclaimableEstimate: UInt64? {
        guard stats.reclaimableSizes else { return nil }
        return UInt64(max(0, Int64(nodes[0].privateSize) + stats.reclaimableAdjustment))
    }

    /// Number of non-directory entries in the subtree.
    public func itemCount(_ id: NodeID) -> Int { Int(nodes[id.index].itemCount) }

    public func parent(_ id: NodeID) -> NodeID? {
        let p = nodes[id.index].parent
        return p < 0 ? nil : NodeID(p)
    }

    /// Children sorted by size, largest first. O(1) — no disk access, no sorting.
    public func children(_ id: NodeID) -> Children {
        let n = nodes[id.index]
        return Children(tree: self, start: Int(n.childStart), count: Int(n.childCount))
    }

    /// Largest regular file anywhere under `id` (or `id` itself if it is a file). O(1).
    public func largestFile(under id: NodeID) -> NodeID? {
        let l = nodes[id.index].largestFile
        return l < 0 ? nil : NodeID(l)
    }

    /// Top `limit` regular files by size under `id`, largest first.
    public func largestFiles(limit: Int, under id: NodeID? = nil) -> [NodeID] {
        guard limit > 0 else { return [] }
        var top = TopK(limit: limit)
        nodes.withUnsafeBufferPointer { n in
            if id == nil || id == root {
                for i in 0 ..< n.count where n[i].kind == .file && !n[i].flags.contains(.removed) {
                    top.offer(Int32(i), size: n[i].allocSize)
                }
            } else {
                order.withUnsafeBufferPointer { o in
                    var stack = [id!.rawValue]
                    while let cur = stack.popLast() {
                        let node = n[Int(cur)]
                        if node.kind == .file { top.offer(cur, size: node.allocSize) }
                        if node.childCount > 0 {
                            stack.append(contentsOf: o[Int(node.childStart) ..< Int(node.childStart + node.childCount)])
                        }
                    }
                }
            }
        }
        return top.sortedDescending().map(NodeID.init)
    }

    /// `id` and its ancestors, root first.
    public func ancestry(_ id: NodeID) -> [NodeID] {
        var chain = [id]
        while let p = parent(chain[chain.count - 1]) { chain.append(p) }
        return chain.reversed()
    }

    public func isRemoved(_ id: NodeID) -> Bool { nodes[id.index].flags.contains(.removed) }

    /// Whether `id` is a live node of this tree. Views that may still hold an ID from a tree that
    /// was just replaced (a list mid-update) check this before reading anything.
    public func contains(_ id: NodeID) -> Bool {
        id.rawValue >= 0 && id.index < nodes.count && !nodes[id.index].flags.contains(.removed)
    }

    /// Drops a node (e.g. after it was moved to the Trash) without touching the disk: subtracts its
    /// sizes from every ancestor, detaches it from its parent, and keeps sibling order and
    /// largest-file links correct. Cost is O(subtree + depth × siblings).
    public func remove(_ id: NodeID) {
        guard id != root, !isRemoved(id), let parentID = parent(id) else { return }
        let gone = nodes[id.index]

        markRemoved(id.rawValue)

        // Detach: close the gap in the parent's ordered slice and shrink it.
        let p = parentID.index
        let start = Int(nodes[p].childStart), end = start + Int(nodes[p].childCount)
        if let pos = order[start ..< end].firstIndex(of: id.rawValue) {
            for k in pos ..< end - 1 { order[k] = order[k + 1] }
            order[end - 1] = id.rawValue
            nodes[p].childCount -= 1
        }

        // Walk up: subtract sizes, repair largest-file links, restore each ancestor's sort position.
        var cur = Int32(p)
        while cur >= 0 {
            let c = Int(cur)
            nodes[c].allocSize -= min(nodes[c].allocSize, gone.allocSize)
            nodes[c].logicalSize -= min(nodes[c].logicalSize, gone.logicalSize)
            nodes[c].privateSize -= min(nodes[c].privateSize, gone.privateSize)
            nodes[c].itemCount -= min(nodes[c].itemCount, gone.itemCount)
            let largest = nodes[c].largestFile
            if largest >= 0, nodes[Int(largest)].flags.contains(.removed) {
                nodes[c].largestFile = largestAmongChildren(of: c)
            }
            let up = nodes[c].parent
            if up >= 0 { reposition(cur, in: Int(up)) }
            cur = up
        }
    }

    /// Flags a node and its live subtree removed, so linear passes (largestFiles over the root) skip it.
    func markRemoved(_ id: Int32) {
        var stack = [id]
        while let cur = stack.popLast() {
            nodes[Int(cur)].flags.insert(.removed)
            let n = nodes[Int(cur)]
            stack.append(contentsOf: order[Int(n.childStart) ..< Int(n.childStart + n.childCount)])
        }
    }

    func liveChildren(of dir: Int) -> ArraySlice<Int32> {
        let start = Int(nodes[dir].childStart)
        return order[start ..< start + Int(nodes[dir].childCount)]
    }

    func nameBytes(_ index: Int) -> ArraySlice<UInt8> {
        let n = nodes[index]
        return names[Int(n.nameOffset) ..< Int(n.nameOffset) + Int(n.nameLength)]
    }

    func largestAmongChildren(of dir: Int) -> Int32 {
        var best: Int32 = -1
        let start = Int(nodes[dir].childStart)
        for k in start ..< start + Int(nodes[dir].childCount) {
            let candidate = nodes[Int(order[k])].largestFile
            if candidate >= 0, best < 0 || nodes[Int(candidate)].allocSize > nodes[Int(best)].allocSize {
                best = candidate
            }
        }
        return best
    }

    /// Sort order of children: larger first, ties by index.
    func sortsBefore(_ a: Int32, _ b: Int32) -> Bool {
        let sa = nodes[Int(a)].allocSize, sb = nodes[Int(b)].allocSize
        return sa != sb ? sa > sb : a < b
    }

    /// `child`'s size changed: move it within its parent's slice until the order holds again.
    func reposition(_ child: Int32, in parent: Int) {
        let start = Int(nodes[parent].childStart), end = start + Int(nodes[parent].childCount)
        guard var pos = order[start ..< end].firstIndex(of: child) else { return }
        while pos > start, sortsBefore(child, order[pos - 1]) {
            order.swapAt(pos, pos - 1)
            pos -= 1
        }
        while pos + 1 < end, sortsBefore(order[pos + 1], child) {
            order.swapAt(pos, pos + 1)
            pos += 1
        }
    }

    public struct Children: RandomAccessCollection, Sendable {
        let tree: FileTree
        let start: Int
        public let count: Int
        public var startIndex: Int { 0 }
        public var endIndex: Int { count }
        public subscript(i: Int) -> NodeID { NodeID(tree.order[start + i]) }
    }
}

/// Keeps the `limit` largest items seen; cheap rejection once full.
struct TopK {
    let limit: Int
    private(set) var items: [(index: Int32, size: UInt64)] = []  // ascending by size
    init(limit: Int) { self.limit = limit; items.reserveCapacity(limit + 1) }

    mutating func offer(_ index: Int32, size: UInt64) {
        guard limit > 0 else { return }
        if items.count == limit, size <= items[0].size { return }
        let pos = items.partitioningIndex { $0.size >= size }
        items.insert((index, size), at: pos)
        if items.count > limit { items.removeFirst() }
    }

    func sortedDescending() -> [Int32] { items.reversed().map(\.index) }
}

extension Array {
    /// First index where `predicate` becomes true, assuming the array is partitioned by it.
    func partitioningIndex(where predicate: (Element) -> Bool) -> Int {
        var lo = 0, hi = count
        while lo < hi {
            let mid = (lo + hi) / 2
            if predicate(self[mid]) { hi = mid } else { lo = mid + 1 }
        }
        return lo
    }
}
