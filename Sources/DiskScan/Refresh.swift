import Darwin

/// Bringing one directory of a `FileTree` back in line with the disk, without rescanning everything.
///
/// It is split in two so the slow part never blocks the UI:
/// 1. `tree.refreshRequest(for:)` — on the tree's thread: captures the path and which child
///    directories already have subtrees (cheap).
/// 2. `request.prepare()` — on any thread: re-reads the directory and fully scans only the
///    subdirectories that are new. Touches the disk, never the tree.
/// 3. `tree.apply(plan)` — back on the tree's thread: swaps in the new child list, keeping the IDs and
///    subtrees of children that are still there, and fixes totals, ordering and largest-file links
///    of every ancestor.
///
/// A refresh is shallow: changes *inside* a kept subdirectory need a refresh of that subdirectory
/// (file-system events report exactly those directories), or `deep: true`.
public struct RefreshRequest: Sendable {
    public let directory: NodeID
    public let path: String
    /// Child directories whose existing subtrees stay as they are.
    let keep: Set<String>
    let options: ScanOptions

    public func prepare() -> RefreshPlan {
        _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD,
                           IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        var batch = Batch()
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return RefreshPlan(request: self, error: errno, batch: batch, scanned: [:], failed: []) }
        let error = DirectoryReader(reclaimable: options.reclaimableSizes).read(fd: fd, into: &batch)
        close(fd)

        var scanned: [String: FileTree] = [:]
        var failed: Set<String> = []
        let prefix = path == "/" ? "/" : path + "/"
        for node in batch.nodes where node.isDescendable(crossMountPoints: options.crossMountPoints) {
            let name = batch.name(of: node)
            if keep.contains(name) { continue }
            do { scanned[name] = try Scanner.scan(prefix + name, options: options) } catch { failed.insert(name) }
        }
        return RefreshPlan(request: self, error: error, batch: batch, scanned: scanned, failed: failed)
    }
}

/// The disk side of a refresh, ready to be applied.
public struct RefreshPlan: Sendable {
    let request: RefreshRequest
    let error: Int32
    let batch: Batch
    /// Fully scanned new subdirectories, by name.
    let scanned: [String: FileTree]
    /// New subdirectories that could not be scanned (permissions, vanished meanwhile).
    let failed: Set<String>
}

public enum RefreshOutcome: Sendable, Equatable {
    case updated
    /// The directory is gone from disk and was removed from the tree.
    case removed
    /// The tree changed in the meantime (e.g. the directory was removed); nothing was applied.
    case skipped
    /// Applied, but these child directories were not scanned yet (they showed up between `prepare`
    /// and `apply`, or stopped being placeholders); refresh them with `deep: true`.
    case needsFollowUp([NodeID])
}

extension RawNode {
    func isDescendable(crossMountPoints: Bool) -> Bool {
        kind == .directory && flags.isDisjoint(with: [.firmlink, .dataless, .unreadable])
            && (crossMountPoints || !flags.contains(.mountPoint))
    }
}

extension Batch {
    func nameBytes(of node: RawNode) -> ArraySlice<UInt8> {
        names[Int(node.nameOffset) ..< Int(node.nameOffset) + Int(node.nameLength)]
    }

    func name(of node: RawNode) -> String { String(decoding: nameBytes(of: node), as: UTF8.self) }
}

extension FileTree {
    public func refreshRequest(for dir: NodeID, deep: Bool = false, options: ScanOptions = .init()) -> RefreshRequest {
        var keep: Set<String> = []
        if !deep {
            for c in liveChildren(of: dir.index) where nodes[Int(c)].kind == .directory { keep.insert(name(NodeID(c))) }
        }
        return RefreshRequest(directory: dir, path: path(dir), keep: keep, options: options)
    }

    /// Synchronous refresh (prepare + apply, including follow-ups). Blocks on disk I/O.
    @discardableResult
    public func refresh(_ dir: NodeID, deep: Bool = false, options: ScanOptions = .init()) -> RefreshOutcome {
        let outcome = apply(refreshRequest(for: dir, deep: deep, options: options).prepare())
        if case .needsFollowUp(let dirs) = outcome {
            for d in dirs { refresh(d, deep: true, options: options) }
        }
        return outcome
    }

    public func apply(_ plan: RefreshPlan) -> RefreshOutcome {
        let dirID = plan.request.directory
        let d = dirID.index
        guard d < nodes.count, nodes[d].kind == .directory, !nodes[d].flags.contains(.removed) else { return .skipped }
        if plan.error == ENOENT || plan.error == ENOTDIR {
            guard dirID != root else { return .skipped }
            remove(dirID)
            return .removed
        }
        let before = nodes[d]
        if plan.error != 0, plan.batch.nodes.isEmpty {
            nodes[d].flags.insert(.unreadable)  // can't see inside any more; keep what we knew
            return .updated
        }

        var existing: [String: Int32] = [:]
        for c in liveChildren(of: d) { existing[name(NodeID(c))] = c }
        let batch = plan.batch
        let linkIDs = Dictionary(batch.hardLinks.map { ($0.index, $0.fileID) }, uniquingKeysWith: { a, _ in a })
        var children: [Int32] = []
        children.reserveCapacity(batch.nodes.count)
        var followUp: [NodeID] = []
        let leafFlags: NodeFlags = [.dataless, .mountPoint, .firmlink, .unreadable]

        for (i, entry) in batch.nodes.enumerated() {
            let entryName = batch.name(of: entry)
            var reusable: Int32?
            if let old = existing.removeValue(forKey: entryName) {
                if nodes[Int(old)].kind == entry.kind { reusable = old } else { markRemoved(old) }
            }

            if entry.kind == .directory {
                if let sub = plan.scanned[entryName] {
                    if let r = reusable { markRemoved(r) }
                    children.append(graft(sub, name: Array(entryName.utf8), parent: Int32(d)))
                } else if let r = reusable, !plan.failed.contains(entryName) {
                    let wasLeaf = !nodes[Int(r)].flags.isDisjoint(with: leafFlags)
                    let descendFlags: NodeFlags = [.dataless, .mountPoint, .firmlink]
                    nodes[Int(r)].flags.subtract(descendFlags)
                    nodes[Int(r)].flags.formUnion(entry.flags.intersection(descendFlags))
                    children.append(r)
                    if wasLeaf, entry.isDescendable(crossMountPoints: plan.request.options.crossMountPoints) {
                        nodes[Int(r)].flags.remove(.unreadable)
                        followUp.append(NodeID(r))
                    }
                } else {
                    if let r = reusable { markRemoved(r) }
                    var node = entry
                    if plan.failed.contains(entryName) { node.flags.insert(.unreadable) }
                    let id = appendNode(node, name: batch.nameBytes(of: entry), parent: Int32(d))
                    children.append(id)
                    if node.isDescendable(crossMountPoints: plan.request.options.crossMountPoints) {
                        followUp.append(NodeID(id))
                    }
                }
            } else {
                var node = entry
                var duplicate = false
                if let inode = linkIDs[i] {
                    if let r = reusable { duplicate = nodes[Int(r)].flags.contains(.hardLinkDuplicate) }
                    else { duplicate = !hardLinkIDs.insert(inode).inserted }
                }
                if duplicate {
                    node.allocSize = 0
                    node.logicalSize = 0
                    node.privateSize = 0
                    node.flags.insert(.hardLinkDuplicate)
                }
                if let r = reusable {
                    nodes[Int(r)].allocSize = node.allocSize
                    nodes[Int(r)].logicalSize = node.logicalSize
                    nodes[Int(r)].privateSize = node.privateSize
                    nodes[Int(r)].flags = node.flags
                    children.append(r)
                } else {
                    children.append(appendNode(node, name: batch.nameBytes(of: entry), parent: Int32(d)))
                }
            }
        }
        for gone in existing.values { markRemoved(gone) }

        children.sort(by: sortsBefore)
        nodes[d].childStart = Int32(order.count)
        nodes[d].childCount = Int32(children.count)
        order.append(contentsOf: children)
        recomputeTotals(of: d)
        if plan.error == 0 { nodes[d].flags.remove(.unreadable) } else { nodes[d].flags.insert(.unreadable) }
        propagateChange(from: d, before: before)
        return followUp.isEmpty ? .updated : .needsFollowUp(followUp)
    }

    // MARK: - Building blocks

    private func appendNode(_ node: RawNode, name: some Collection<UInt8>, parent: Int32) -> Int32 {
        var n = node
        let index = Int32(nodes.count)
        n.parent = parent
        n.nameOffset = UInt32(names.count)
        n.nameLength = UInt16(name.count)
        n.childStart = Int32(order.count)
        n.childCount = 0
        n.largestFile = n.kind == .file ? index : -1
        names.append(contentsOf: name)
        nodes.append(n)
        return index
    }

    /// Appends a separately scanned tree as a new child of `parent`; its root takes `name`.
    func graft(_ sub: FileTree, name: [UInt8], parent: Int32) -> Int32 {
        let nodeBase = Int32(nodes.count), orderBase = Int32(order.count), nameBase = UInt32(names.count)
        names.append(contentsOf: sub.names)
        order.append(contentsOf: sub.order.lazy.map { $0 + nodeBase })
        nodes.reserveCapacity(nodes.count + sub.nodes.count)
        for var n in sub.nodes {
            n.parent = n.parent < 0 ? parent : n.parent + nodeBase
            n.childStart += orderBase
            if n.largestFile >= 0 { n.largestFile += nodeBase }
            n.nameOffset += nameBase
            nodes.append(n)
        }
        let root = Int(nodeBase)
        nodes[root].nameOffset = UInt32(names.count)
        nodes[root].nameLength = UInt16(name.count)
        names.append(contentsOf: name)
        hardLinkIDs.formUnion(sub.hardLinkIDs)
        return nodeBase
    }

    private func recomputeTotals(of d: Int) {
        var alloc: UInt64 = 0, logical: UInt64 = 0, priv: UInt64 = 0, items: UInt32 = 0
        for c in liveChildren(of: d) {
            let n = nodes[Int(c)]
            alloc &+= n.allocSize
            logical &+= n.logicalSize
            priv &+= n.privateSize
            items &+= n.itemCount
        }
        nodes[d].allocSize = alloc
        nodes[d].logicalSize = logical
        nodes[d].privateSize = priv
        nodes[d].itemCount = items
        nodes[d].largestFile = largestAmongChildren(of: d)
    }

    /// Node `d` changed from `before`: carry the difference up to the root, keeping each ancestor's
    /// totals, sort position and largest-file link right.
    private func propagateChange(from d: Int, before: RawNode) {
        let after = nodes[d]
        var child = Int32(d)
        var cur = after.parent
        while cur >= 0 {
            let c = Int(cur)
            nodes[c].allocSize = nodes[c].allocSize &- before.allocSize &+ after.allocSize
            nodes[c].logicalSize = nodes[c].logicalSize &- before.logicalSize &+ after.logicalSize
            nodes[c].privateSize = nodes[c].privateSize &- before.privateSize &+ after.privateSize
            nodes[c].itemCount = nodes[c].itemCount &- before.itemCount &+ after.itemCount
            reposition(child, in: c)
            nodes[c].largestFile = largestAmongChildren(of: c)
            child = cur
            cur = nodes[c].parent
        }
    }
}
