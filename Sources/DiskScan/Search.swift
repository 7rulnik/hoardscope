import Foundation

/// Name search over a tree snapshot: case-insensitive substring, all cores, no disk access.
public struct SearchResult: Sendable {
    public let query: String
    /// Matches that are not inside another matching folder, largest first (at most the limit).
    public let matches: [NodeID]
    /// All matches that are not inside another matching folder.
    public let totalMatches: Int
    /// Matches hidden because they sit inside another match (e.g. node_modules within node_modules).
    public let nestedMatches: Int
    /// Combined size of the non-nested matches — nothing is counted twice.
    public let totalBytes: UInt64
    public let duration: Duration
    /// Regenerable-only searches: the matches per kind of folder, largest total first.
    public let groups: [KnownFolderGroup]
}

public struct KnownFolderGroup: Sendable, Hashable {
    public let folder: KnownFolder
    public let count: Int
    public let bytes: UInt64
}

extension TreeSnapshot {
    /// Searches names for `query`. Runs on any thread: a snapshot is immutable.
    ///
    /// With `regenerableOnly`, only well-known regenerable folders match (node_modules, Rust target,
    /// caches, … — see `FileTree.knownFolder`), optionally just one `group`; the query then narrows
    /// them by name and may be empty. Returns nil for an empty plain search or when `isCancelled`
    /// turns true midway.
    public func search(_ query: String, regenerableOnly: Bool = false, group: KnownFolder? = nil,
                       limit: Int = 500, isCancelled: @escaping @Sendable () -> Bool = { false }) -> SearchResult? {
        let started = ContinuousClock.now
        let needle = query.precomposedStringWithCanonicalMapping.lowercased()
        guard !needle.isEmpty || regenerableOnly else { return nil }
        let needleBytes = Array(needle.utf8)
        // Classification reads names, children and siblings: a read-only tree over the same tables.
        let view = FileTree(rootPath: rootPath, nodes: nodes, names: names, order: order, stats: stats)
        let count = nodes.count
        var matched = [Bool](repeating: false, count: count)

        let chunkSize = 32 * 1024
        let chunks = (count + chunkSize - 1) / chunkSize
        nodes.withUnsafeBufferPointer { nodes in
            names.withUnsafeBufferPointer { names in
                matched.withUnsafeMutableBufferPointer { matched in
                    nonisolated(unsafe) let nodes = nodes, names = names, matched = matched
                    DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
                        if isCancelled() { return }
                        // Index 0 is the root, whose "name" is its full path: never a match.
                        for i in max(1, chunk * chunkSize) ..< min(count, (chunk + 1) * chunkSize) {
                            let node = nodes[i]
                            if node.flags.contains(.removed) { continue }
                            let start = Int(node.nameOffset)
                            let name = UnsafeBufferPointer(rebasing: names[start ..< start + Int(node.nameLength)])
                            if !needleBytes.isEmpty, !Self.name(name, contains: needleBytes, needle) { continue }
                            if regenerableOnly {
                                guard node.kind == .directory, let known = view.knownFolder(NodeID(Int32(i))),
                                      group == nil || known == group else { continue }
                            }
                            matched[i] = true
                        }
                    }
                }
            }
        }
        if isCancelled() { return nil }

        var top = TopK(limit: limit)
        var total = 0, nested = 0
        var bytes: UInt64 = 0
        for i in 1 ..< max(1, count) where matched[i] {
            var p = Int(nodes[i].parent)
            var isNested = false
            while p > 0 {
                if matched[p] { isNested = true; break }
                p = Int(nodes[p].parent)
            }
            if isNested {
                nested += 1
                continue
            }
            total += 1
            bytes &+= nodes[i].allocSize
            top.offer(Int32(i), size: nodes[i].allocSize)
        }
        var groups: [KnownFolder: (count: Int, bytes: UInt64)] = [:]
        if regenerableOnly {
            for i in 1 ..< max(1, count) where matched[i] {
                var p = Int(nodes[i].parent)
                var isNested = false
                while p > 0 {
                    if matched[p] { isNested = true; break }
                    p = Int(nodes[p].parent)
                }
                guard !isNested, let known = view.knownFolder(NodeID(Int32(i))) else { continue }
                groups[known, default: (0, 0)].count += 1
                groups[known, default: (0, 0)].bytes &+= nodes[i].allocSize
            }
        }
        let groupList = groups.map { KnownFolderGroup(folder: $0.key, count: $0.value.count, bytes: $0.value.bytes) }
            .sorted { $0.bytes > $1.bytes }
        return SearchResult(query: query, matches: top.sortedDescending().map(NodeID.init), totalMatches: total,
                            nestedMatches: nested, totalBytes: bytes, duration: ContinuousClock.now - started,
                            groups: groupList)
    }

    /// `needleBytes` is the lowercased, precomposed query as UTF-8.
    static func name(_ name: UnsafeBufferPointer<UInt8>, contains needleBytes: [UInt8], _ needle: String) -> Bool {
        if !name.contains(where: { $0 >= 0x80 }) {
            // ASCII name (the vast majority): byte search with ASCII case folding. A query with
            // non-ASCII characters can't occur in it.
            let n = needleBytes.count
            guard n <= name.count, needleBytes.allSatisfy({ $0 < 0x80 }) else { return false }
            @inline(__always) func lower(_ b: UInt8) -> UInt8 { b &- 65 < 26 ? b &+ 32 : b }
            let first = needleBytes[0]
            for start in 0 ... name.count - n where lower(name[start]) == first {
                var k = 1
                while k < n, lower(name[start + k]) == needleBytes[k] { k += 1 }
                if k == n { return true }
            }
            return false
        }
        // Non-ASCII name: full Unicode comparison (decomposed accents, Cyrillic, …). Rarer, so the
        // slower path is fine.
        return String(decoding: name, as: UTF8.self).precomposedStringWithCanonicalMapping.lowercased()
            .contains(needle)
    }
}
