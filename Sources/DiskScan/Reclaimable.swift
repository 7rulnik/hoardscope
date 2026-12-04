import Darwin

extension Scanner {
    /// About how many bytes deleting `path` would free — what actually comes back, as opposed to
    /// the size on disk. See `FileTree.reclaimableEstimate` for what is and isn't counted.
    ///
    /// A directory is rescanned with clone-aware sizes, which takes roughly three times as long as
    /// a normal scan of it; a single file is one `getattrlist` call.
    public static func reclaimableBytes(atPath path: String, progress: ScanProgress = .init()) throws -> UInt64 {
        var st = stat()
        guard lstat(path, &st) == 0 else { throw ScanError.cannotOpen(path, errno: errno) }
        if st.st_mode & S_IFMT == S_IFDIR {
            let tree = try scan(path, options: ScanOptions(reclaimableSizes: true), progress: progress)
            return tree.reclaimableEstimate ?? 0
        }
        // Another hard link keeps the data alive.
        if st.st_mode & S_IFMT == S_IFREG, st.st_nlink > 1 { return 0 }
        return try privateSize(of: path)
    }

    /// `ATTR_CMNEXT_PRIVATESIZE`: bytes of this file not shared with clones or snapshots.
    static func privateSize(of path: String) throws -> UInt64 {
        var al = attrlist()
        al.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        al.commonattr = ATTR_CMN_RETURNED_ATTRS
        al.forkattr = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE)
        var buffer = [UInt8](repeating: 0, count: 64)
        let result = buffer.withUnsafeMutableBytes {
            getattrlist(path, &al, $0.baseAddress!, $0.count, UInt32(FSOPT_ATTR_CMN_EXTENDED | FSOPT_NOFOLLOW))
        }
        guard result == 0 else { throw ScanError.cannotOpen(path, errno: errno) }
        return buffer.withUnsafeBytes { b in
            let returned = b.loadUnaligned(fromByteOffset: 4, as: attribute_set_t.self)
            guard returned.forkattr & attrgroup_t(ATTR_CMNEXT_PRIVATESIZE) != 0 else { return 0 }
            let size = b.loadUnaligned(fromByteOffset: 4 + MemoryLayout<attribute_set_t>.size, as: Int64.self)
            return UInt64(max(0, size))
        }
    }
}
