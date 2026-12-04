import Foundation

/// Saving a tree to disk and reading it back, so a scan survives app restarts.
///
/// Only the live part is written — nodes removed since the scan and stale child lists are dropped —
/// so the saved file is always compact even after many in-place updates. The payload is the node
/// table as raw memory plus names and ordering, LZ4-compressed: reading back is a decompress and a
/// few memcpys, no parsing per node.
public enum PersistenceError: Error, CustomStringConvertible {
    case badFormat(String)

    public var description: String {
        switch self { case .badFormat(let why): "not a saved scan this version can read (\(why))" }
    }
}

/// An immutable copy of a tree's tables, taken in O(1) (copy-on-write), that can be compacted and
/// written on a background thread while the tree itself keeps changing on the main thread.
public struct TreeSnapshot: Sendable {
    let rootPath: String
    let eventID: UInt64
    let stats: ScanStats
    let nodes: ContiguousArray<RawNode>
    let names: ContiguousArray<UInt8>
    let order: ContiguousArray<Int32>
    let hardLinkIDs: Set<UInt64>

    public func write(to url: URL) throws {
        let (nodes, names, order, stats) = compacted()
        let header = Header(rootPath: rootPath, eventID: eventID, stats: stats, nodeCount: nodes.count,
                            nameBytes: names.count, orderCount: order.count, hardLinkCount: hardLinkIDs.count,
                            nodeStride: MemoryLayout<RawNode>.stride)
        let json = try JSONEncoder().encode(header)
        var data = Data()
        data.append(contentsOf: FileTree.magic)
        withUnsafeBytes(of: FileTree.formatVersion.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(json.count).littleEndian) { data.append(contentsOf: $0) }
        data.append(json)
        nodes.withUnsafeBytes { data.append(contentsOf: $0) }
        names.withUnsafeBytes { data.append(contentsOf: $0) }
        order.withUnsafeBytes { data.append(contentsOf: $0) }
        Array(hardLinkIDs).withUnsafeBytes { data.append(contentsOf: $0) }

        let compressed = try (data as NSData).compressed(using: .lz4) as Data
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try compressed.write(to: url, options: .atomic)
    }

    /// Live nodes only, renumbered breadth-first (so parents still precede children), with each
    /// directory's children contiguous and in their current order.
    func compacted() -> (ContiguousArray<RawNode>, ContiguousArray<UInt8>, ContiguousArray<Int32>, ScanStats) {
        var newIndex = [Int32](repeating: -1, count: nodes.count)
        var queue: [Int32] = [0]
        newIndex[0] = 0
        var outNodes = ContiguousArray<RawNode>()
        var outNames = ContiguousArray<UInt8>()
        var outOrder = ContiguousArray<Int32>()
        outNodes.reserveCapacity(nodes.count)
        outNames.reserveCapacity(names.count)
        outOrder.reserveCapacity(nodes.count)
        var stats = self.stats
        stats.directories = 0
        stats.items = 0
        stats.unreadable = []
        stats.mountPointsSkipped = 0
        stats.firmlinksSkipped = 0
        stats.dataless = 0
        stats.hardLinkDuplicates = 0

        var head = 0
        while head < queue.count {
            let old = Int(queue[head])
            let newID = Int32(head)
            head += 1
            var n = nodes[old]
            n.parent = old == 0 ? -1 : newIndex[Int(n.parent)]
            let nameStart = Int(n.nameOffset)
            n.nameOffset = UInt32(outNames.count)
            outNames.append(contentsOf: names[nameStart ..< nameStart + Int(n.nameLength)])
            let childStart = Int(n.childStart)
            n.childStart = Int32(outOrder.count)
            for c in order[childStart ..< childStart + Int(n.childCount)] {
                newIndex[Int(c)] = Int32(queue.count)
                outOrder.append(Int32(queue.count))
                queue.append(c)
            }
            outNodes.append(n)

            if n.kind == .directory { stats.directories += 1 } else { stats.items += 1 }
            if n.flags.contains(.unreadable) { stats.unreadable.append(NodeID(newID)) }
            if n.flags.contains(.mountPoint) { stats.mountPointsSkipped += 1 }
            if n.flags.contains(.firmlink) { stats.firmlinksSkipped += 1 }
            if n.flags.contains(.dataless) { stats.dataless += 1 }
            if n.flags.contains(.hardLinkDuplicate) { stats.hardLinkDuplicates += 1 }
        }
        for i in outNodes.indices {
            let l = outNodes[i].largestFile
            outNodes[i].largestFile = l >= 0 ? newIndex[Int(l)] : -1
        }
        return (outNodes, outNames, outOrder, stats)
    }
}

struct Header: Codable {
    var rootPath: String
    var eventID: UInt64
    var stats: ScanStats
    var nodeCount: Int
    var nameBytes: Int
    var orderCount: Int
    var hardLinkCount: Int
    var nodeStride: Int
}

extension FileTree {
    static let magic = Array("CLNRTREE".utf8)
    static let formatVersion: UInt32 = 1

    /// O(1) copy for writing elsewhere (the tables are copy-on-write).
    public func snapshot() -> TreeSnapshot {
        TreeSnapshot(rootPath: rootPath, eventID: eventID, stats: stats, nodes: nodes, names: names,
                     order: order, hardLinkIDs: hardLinkIDs)
    }

    public func write(to url: URL) throws { try snapshot().write(to: url) }

    public static func read(from url: URL) throws -> FileTree {
        let compressed = try Data(contentsOf: url, options: .mappedIfSafe)
        let data = try (compressed as NSData).decompressed(using: .lz4) as Data
        return try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) throws -> FileTree in
            var offset = 0
            func take(_ count: Int) throws -> UnsafeRawBufferPointer {
                guard count >= 0, offset + count <= raw.count else { throw PersistenceError.badFormat("truncated") }
                defer { offset += count }
                return UnsafeRawBufferPointer(rebasing: raw[offset ..< offset + count])
            }
            guard Array(try take(magic.count)) == magic else { throw PersistenceError.badFormat("magic") }
            let version = UInt32(littleEndian: try take(4).loadUnaligned(as: UInt32.self))
            guard version == formatVersion else { throw PersistenceError.badFormat("version \(version)") }
            let jsonLength = Int(UInt32(littleEndian: try take(4).loadUnaligned(as: UInt32.self)))
            let header = try JSONDecoder().decode(Header.self, from: Data(try take(jsonLength)))
            guard header.nodeStride == MemoryLayout<RawNode>.stride else { throw PersistenceError.badFormat("layout") }

            func table<T>(_ count: Int, _: T.Type) throws -> ContiguousArray<T> {
                let bytes = try take(count * MemoryLayout<T>.stride)
                return ContiguousArray(unsafeUninitializedCapacity: count) { buf, initialized in
                    if count > 0 { UnsafeMutableRawBufferPointer(buf).copyMemory(from: bytes) }
                    initialized = count
                }
            }
            let nodes = try table(header.nodeCount, RawNode.self)
            let names = try table(header.nameBytes, UInt8.self)
            let order = try table(header.orderCount, Int32.self)
            let links = try table(header.hardLinkCount, UInt64.self)
            guard !nodes.isEmpty else { throw PersistenceError.badFormat("empty") }

            let tree = FileTree(rootPath: header.rootPath, nodes: nodes, names: names, order: order,
                                stats: header.stats, hardLinkIDs: Set(links))
            tree.eventID = header.eventID
            return tree
        }
    }
}
