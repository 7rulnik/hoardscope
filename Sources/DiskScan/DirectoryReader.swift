import Darwin

/// Entries of one directory, collected without holding any shared lock.
struct Batch {
    var nodes: [RawNode] = []
    /// Name bytes; `RawNode.nameOffset` is relative to this buffer until merged.
    var names: [UInt8] = []
    /// Regular files with more than one hard link: (index in `nodes`, inode, number of links).
    var hardLinks: [(index: Int, fileID: UInt64, linkCount: UInt32)] = []
    /// Reclaimable mode only: files that are pure APFS clones of others (index, clone id, group size).
    var clones: [(index: Int, cloneID: UInt64, groupSize: UInt32)] = []
    /// Subdirectories to descend into: (index in `nodes`, name).
    var subdirectories: [(index: Int, name: String)] = []

    mutating func reset() {
        nodes.removeAll(keepingCapacity: true)
        names.removeAll(keepingCapacity: true)
        hardLinks.removeAll(keepingCapacity: true)
        clones.removeAll(keepingCapacity: true)
        subdirectories.removeAll(keepingCapacity: true)
    }
}

/// Reads whole directories with `getattrlistbulk(2)`: one syscall returns many entries together
/// with their type, flags, inode and sizes — no per-file `stat`.
final class DirectoryReader {
    private let attrList: UnsafeMutablePointer<attrlist>
    private let buffer: UnsafeMutableRawBufferPointer
    private var options: UInt64
    private let reclaimable: Bool

    init(reclaimable: Bool, bufferSize: Int = 256 * 1024) {
        self.reclaimable = reclaimable
        attrList = .allocate(capacity: 1)
        var al = attrlist()
        al.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        // Packing order (see getattrlist(2)): RETURNED_ATTRS, ERROR (if set), then the other common
        // attributes by bit value, then dir, file, and extended-common (forkattr) groups.
        al.commonattr = ATTR_CMN_RETURNED_ATTRS | attrgroup_t(ATTR_CMN_ERROR | ATTR_CMN_NAME
            | ATTR_CMN_OBJTYPE | ATTR_CMN_FLAGS | ATTR_CMN_FILEID)
        al.dirattr = attrgroup_t(ATTR_DIR_MOUNTSTATUS)
        al.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT | ATTR_FILE_TOTALSIZE | ATTR_FILE_ALLOCSIZE)
        al.forkattr = reclaimable
            ? attrgroup_t(ATTR_CMNEXT_PRIVATESIZE | ATTR_CMNEXT_CLONEID | ATTR_CMNEXT_CLONE_REFCNT) : 0
        attrList.initialize(to: al)
        // ATTR_CMN_EXTENDED makes forkattr mean "extended common attributes" (PRIVATESIZE).
        options = reclaimable ? UInt64(FSOPT_ATTR_CMN_EXTENDED) : 0
        buffer = .allocate(byteCount: bufferSize, alignment: 8)
    }

    deinit {
        attrList.deallocate()
        buffer.deallocate()
    }

    /// Appends all entries of the open directory `fd` to `batch`. Returns 0 or an errno.
    /// Entries read before an error are kept. Does not close `fd`.
    func read(fd: Int32, into batch: inout Batch) -> Int32 {
        let base = buffer.baseAddress!
        var consumed = false
        while true {
            let count = getattrlistbulk(fd, attrList, base, buffer.count, options)
            if count < 0, errno == EINVAL, !consumed, options != 0 {
                // A volume that rejects the extended (APFS clone) attributes outright: carry on
                // without them — sizes then fall back to the allocated size — and start over.
                attrList.pointee.forkattr = 0
                options = 0
                lseek(fd, 0, SEEK_SET)
                continue
            }
            if count < 0 { return errno }
            consumed = true
            if count == 0 { return 0 }
            var entry = base
            for _ in 0 ..< count {
                let length = entry.loadUnaligned(as: UInt32.self)
                parseEntry(entry, into: &batch)
                entry += Int(length)
            }
        }
    }

    @inline(__always)
    private func parseEntry(_ entry: UnsafeMutableRawPointer, into batch: inout Batch) {
        // Only attributes flagged in the returned set are packed: directories carry no file
        // attributes and files carry no directory attributes, so every field is conditional.
        var p = UnsafeRawPointer(entry) + 4                       // skip entry length
        let returned = p.loadUnaligned(as: attribute_set_t.self)  // ATTR_CMN_RETURNED_ATTRS
        p += MemoryLayout<attribute_set_t>.size
        let cmn = returned.commonattr, dir = returned.dirattr, file = returned.fileattr

        @inline(__always) func take<T>(_ present: Bool, _: T.Type, default value: T) -> T {
            guard present else { return value }
            defer { p += MemoryLayout<T>.size }
            return p.loadUnaligned(as: T.self)
        }
        let error = take(cmn & attrgroup_t(ATTR_CMN_ERROR) != 0, UInt32.self, default: 0)
        var nameRef = p, nameDataOffset = 0, nameDataLength = 0
        if cmn & attrgroup_t(ATTR_CMN_NAME) != 0 {
            nameRef = p
            nameDataOffset = Int(p.loadUnaligned(as: Int32.self))
            nameDataLength = Int(p.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
            p += MemoryLayout<attrreference_t>.size
        }
        let objType = take(cmn & attrgroup_t(ATTR_CMN_OBJTYPE) != 0, UInt32.self, default: VNON.rawValue)
        let stFlags = take(cmn & attrgroup_t(ATTR_CMN_FLAGS) != 0, UInt32.self, default: 0)
        let fileID = take(cmn & attrgroup_t(ATTR_CMN_FILEID) != 0, UInt64.self, default: 0)
        let mountStatus = take(dir & attrgroup_t(ATTR_DIR_MOUNTSTATUS) != 0, UInt32.self, default: 0)
        let linkCount = take(file & attrgroup_t(ATTR_FILE_LINKCOUNT) != 0, UInt32.self, default: 1)
        let totalSize = take(file & attrgroup_t(ATTR_FILE_TOTALSIZE) != 0, Int64.self, default: 0)
        let allocSize = take(file & attrgroup_t(ATTR_FILE_ALLOCSIZE) != 0, Int64.self, default: 0)
        let ext = returned.forkattr
        let privateSize = take(ext & attrgroup_t(ATTR_CMNEXT_PRIVATESIZE) != 0, Int64.self, default: allocSize)
        let cloneID = take(ext & attrgroup_t(ATTR_CMNEXT_CLONEID) != 0, UInt64.self, default: 0)
        let cloneGroupSize = take(ext & attrgroup_t(ATTR_CMNEXT_CLONE_REFCNT) != 0, UInt32.self, default: 1)

        var node = RawNode()
        switch objType {
        case VREG.rawValue: node.kind = .file
        case VDIR.rawValue: node.kind = .directory
        case VLNK.rawValue: node.kind = .symlink
        default: node.kind = .other
        }

        // Name: NUL-terminated UTF-8, stored after the fixed-size attributes.
        let nameLength = max(0, min(nameDataLength - 1, Int(UInt16.max)))
        node.nameOffset = UInt32(batch.names.count)
        node.nameLength = UInt16(nameLength)
        batch.names.append(contentsOf: UnsafeRawBufferPointer(start: nameRef + nameDataOffset, count: nameLength))

        if error != 0 { node.flags.insert(.unreadable) }
        if stFlags & UInt32(SF_DATALESS) != 0 { node.flags.insert(.dataless) }

        if node.kind == .directory {
            if stFlags & UInt32(SF_FIRMLINK) != 0 { node.flags.insert(.firmlink) }
            if mountStatus & UInt32(DIR_MNTSTATUS_MNTPOINT) != 0 { node.flags.insert(.mountPoint) }
        } else {
            node.allocSize = UInt64(max(0, allocSize))
            node.logicalSize = UInt64(max(0, totalSize))
            node.privateSize = UInt64(max(0, privateSize))
            node.itemCount = 1
        }

        let index = batch.nodes.count
        batch.nodes.append(node)
        if node.kind == .file, linkCount > 1 { batch.hardLinks.append((index, fileID, linkCount)) }
        if node.kind == .file, cloneGroupSize > 1 { batch.clones.append((index, cloneID, cloneGroupSize)) }
    }
}
