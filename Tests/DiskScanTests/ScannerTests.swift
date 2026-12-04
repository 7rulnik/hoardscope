import Darwin
import Foundation
import Testing
@testable import DiskScan

/// Temporary directory tree, removed on deinit.
final class Fixture {
    let root: String

    init() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("dscan-tests-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        root = String(cString: realpath(base, nil))  // /var → /private/var
    }

    deinit {
        _ = chmod(root + "/locked", 0o755)
        try? FileManager.default.removeItem(atPath: root)
    }

    func dir(_ path: String) throws {
        try FileManager.default.createDirectory(atPath: root + "/" + path, withIntermediateDirectories: true)
    }

    func file(_ path: String, bytes: Int) throws {
        // Random bytes so APFS can't compress them away.
        var data = Data(count: bytes)
        data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, bytes) }
        try data.write(to: URL(fileURLWithPath: root + "/" + path))
    }

    func allocated(_ path: String) -> UInt64 {
        var st = stat()
        lstat(root + "/" + path, &st)
        return UInt64(st.st_blocks) * 512
    }
}

extension FileTree {
    func child(_ parent: NodeID, named name: String) -> NodeID? {
        children(parent).first { self.name($0) == name }
    }

    func node(at relativePath: String) -> NodeID? {
        relativePath.split(separator: "/").reduce(Optional(root)) { cur, part in
            cur.flatMap { child($0, named: String(part)) }
        }
    }
}

@Suite struct ScannerTests {
    @Test func sizesCountsAndOrdering() throws {
        let fx = try Fixture()
        try fx.dir("a")
        try fx.dir("b/c")
        try fx.dir("empty")
        try fx.file("a/small.txt", bytes: 10)
        try fx.file("a/medium.bin", bytes: 100_000)
        try fx.file("b/c/big.bin", bytes: 1_000_000)
        try fx.file("Ünïcødé 文件.txt", bytes: 5_000)
        try FileManager.default.createSymbolicLink(atPath: fx.root + "/link", withDestinationPath: "a")

        let tree = try Scanner.scan(fx.root)
        let root = tree.root

        #expect(tree.rootPath == fx.root)
        #expect(tree.stats.directories == 5)  // root, a, b, c, empty
        #expect(tree.stats.items == 5)        // 4 files + 1 symlink
        #expect(tree.itemCount(root) == 5)

        let expected = ["a/small.txt", "a/medium.bin", "b/c/big.bin", "Ünïcødé 文件.txt", "link"]
            .map(fx.allocated).reduce(0, +)
        #expect(tree.size(root) == expected)
        #expect(tree.logicalSize(root) >= 1_105_010)

        // Directory sizes are subtree totals.
        let b = try #require(tree.node(at: "b"))
        #expect(tree.size(b) == fx.allocated("b/c/big.bin"))
        #expect(tree.itemCount(b) == 1)

        // Children come pre-sorted, largest first.
        let sizes = tree.children(root).map(tree.size)
        #expect(sizes == sizes.sorted(by: >))
        #expect(tree.name(tree.children(root)[0]) == "b")

        // Unicode names survive the round trip, and paths are rebuilt correctly.
        let unicode = try #require(tree.node(at: "Ünïcødé 文件.txt"))
        #expect(tree.path(unicode) == fx.root + "/Ünïcødé 文件.txt")
        let big = try #require(tree.node(at: "b/c/big.bin"))
        #expect(tree.path(big) == fx.root + "/b/c/big.bin")
        #expect(tree.parent(big).map(tree.name) == "c")

        // Symlinks are not followed.
        let link = try #require(tree.node(at: "link"))
        #expect(tree.kind(link) == .symlink)
        #expect(tree.children(link).isEmpty)

        let empty = try #require(tree.node(at: "empty"))
        #expect(tree.size(empty) == 0)
        #expect(tree.children(empty).isEmpty)
        #expect(tree.largestFile(under: empty) == nil)
    }

    @Test func largestFiles() throws {
        let fx = try Fixture()
        try fx.dir("x/y")
        try fx.file("x/y/huge.bin", bytes: 2_000_000)
        try fx.file("x/mid.bin", bytes: 300_000)
        try fx.file("top.bin", bytes: 700_000)
        try fx.file("tiny.txt", bytes: 1)

        let tree = try Scanner.scan(fx.root)
        let huge = try #require(tree.node(at: "x/y/huge.bin"))
        let x = try #require(tree.node(at: "x"))

        #expect(tree.largestFile(under: tree.root) == huge)
        #expect(tree.largestFile(under: x) == huge)
        #expect(tree.largestFile(under: huge) == huge)

        #expect(tree.largestFiles(limit: 3).map(tree.name) == ["huge.bin", "top.bin", "mid.bin"])
        #expect(tree.largestFiles(limit: 10, under: x).map(tree.name) == ["huge.bin", "mid.bin"])
        #expect(tree.largestFiles(limit: 0).isEmpty)
    }

    @Test func hardLinksCountOnce() throws {
        let fx = try Fixture()
        try fx.dir("one")
        try fx.dir("two")
        try fx.file("one/data.bin", bytes: 500_000)
        #expect(link(fx.root + "/one/data.bin", fx.root + "/two/data-link.bin") == 0)

        let tree = try Scanner.scan(fx.root)
        #expect(tree.size(tree.root) == fx.allocated("one/data.bin"))
        #expect(tree.stats.hardLinkDuplicates == 1)
        let a = try #require(tree.node(at: "one/data.bin"))
        let b = try #require(tree.node(at: "two/data-link.bin"))
        #expect(tree.flags(a).contains(.hardLinkDuplicate) != tree.flags(b).contains(.hardLinkDuplicate))
    }

    @Test func unreadableDirectoryIsReportedAndSkipped() throws {
        let fx = try Fixture()
        try fx.dir("locked/inner")
        try fx.file("locked/inner/secret.bin", bytes: 50_000)
        try fx.file("visible.bin", bytes: 20_000)
        #expect(chmod(fx.root + "/locked", 0o000) == 0)

        let tree = try Scanner.scan(fx.root)
        let locked = try #require(tree.node(at: "locked"))
        #expect(tree.flags(locked).contains(.unreadable))
        #expect(tree.stats.unreadable == [locked])
        #expect(tree.size(tree.root) == fx.allocated("visible.bin"))
    }

    @Test func removeUpdatesAncestorsWithoutRescan() throws {
        let fx = try Fixture()
        try fx.dir("p/q")
        try fx.dir("r")
        try fx.file("p/q/huge.bin", bytes: 3_000_000)
        try fx.file("p/small.bin", bytes: 100_000)
        try fx.file("r/medium.bin", bytes: 1_500_000)

        let tree = try Scanner.scan(fx.root)
        let p = try #require(tree.node(at: "p"))
        let q = try #require(tree.node(at: "p/q"))
        let r = try #require(tree.node(at: "r"))
        let huge = try #require(tree.node(at: "p/q/huge.bin"))
        #expect(tree.children(tree.root).map(tree.name) == ["p", "r"])

        tree.remove(q)

        let small = fx.allocated("p/small.bin"), medium = fx.allocated("r/medium.bin")
        #expect(tree.size(p) == small)
        #expect(tree.size(tree.root) == small + medium)
        #expect(tree.itemCount(tree.root) == 2)
        #expect(tree.isRemoved(q) && tree.isRemoved(huge))
        #expect(tree.children(p).map(tree.name) == ["small.bin"])
        // p shrank below r, so the root's order flipped.
        #expect(tree.children(tree.root).map(tree.name) == ["r", "p"])
        // Largest-file links and lists no longer point into the removed subtree.
        #expect(tree.largestFile(under: tree.root).map(tree.name) == "medium.bin")
        #expect(tree.largestFile(under: p).map(tree.name) == "small.bin")
        #expect(tree.largestFiles(limit: 5).map(tree.name) == ["medium.bin", "small.bin"])
        #expect(tree.largestFiles(limit: 5, under: p).map(tree.name) == ["small.bin"])

        tree.remove(q)  // removing twice is a no-op
        tree.remove(tree.root)
        #expect(tree.size(tree.root) == small + medium)
        #expect(tree.ancestry(try #require(tree.node(at: "r/medium.bin"))) == [tree.root, r,
            try #require(tree.node(at: "r/medium.bin"))])
    }

    @Test func singleThreadMatchesParallel() throws {
        let one = try Scanner.scan("/usr/share", options: .init(threads: 1))
        let many = try Scanner.scan("/usr/share", options: .init(threads: 8))
        #expect(one.nodeCount == many.nodeCount)
        #expect(one.size(one.root) == many.size(many.root))
        #expect(one.children(one.root).map(one.name) == many.children(many.root).map(many.name))
    }

    @Test func rejectsFilesAndMissingPaths() {
        #expect(throws: ScanError.self) { try Scanner.scan("/etc/hosts") }
        #expect(throws: ScanError.self) { try Scanner.scan("/definitely/not/here") }
    }

    /// Cross-check the getattrlistbulk parser against a plain readdir + lstat walk over real
    /// system files (compressed files, hard links, symlinks, firmlinks).
    @Test func matchesIndependentLstatWalk() throws {
        let rootPath = "/usr/share"
        let tree = try Scanner.scan(rootPath)

        // lstat reports a firmlink's *target*, so take the system's list of firmlinks instead.
        let firmlinks = Set(try String(contentsOfFile: "/usr/share/firmlinks", encoding: .utf8)
            .split(separator: "\n").compactMap { $0.split(separator: "\t").first.map(String.init) })
        var items = 0, dirs = 0
        var total: UInt64 = 0
        var seenInodes = Set<UInt64>()
        func walk(_ path: String) {
            guard let d = opendir(path) else { return }
            defer { closedir(d) }
            while let entry = readdir(d) {
                let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                    String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
                }
                if name == "." || name == ".." { continue }
                let full = path + "/" + name
                var st = stat()
                guard lstat(full, &st) == 0 else { continue }
                if st.st_mode & S_IFMT == S_IFDIR {
                    dirs += 1
                    if !firmlinks.contains(full) { walk(full) }
                } else {
                    items += 1
                    if st.st_nlink > 1, st.st_mode & S_IFMT == S_IFREG,
                       !seenInodes.insert(st.st_ino).inserted { continue }
                    total += UInt64(st.st_blocks) * 512
                }
            }
        }
        walk(rootPath)

        #expect(tree.stats.items == items)
        #expect(tree.stats.directories == dirs + 1)
        #expect(tree.size(tree.root) == total)
    }
}
