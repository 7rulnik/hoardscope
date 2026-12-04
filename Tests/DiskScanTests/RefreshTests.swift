import Foundation
import Testing
@testable import DiskScan

/// Every live node as "relative path → kind, size, item count, size of largest file".
/// Also checks that each directory's children are sorted largest first.
func contents(_ tree: FileTree) -> [String: String] {
    var out: [String: String] = [:]
    func describe(_ id: NodeID) -> String {
        "\(tree.kind(id)) \(tree.size(id)) \(tree.itemCount(id)) \(tree.largestFile(under: id).map(tree.size) ?? 0)"
    }
    func walk(_ id: NodeID, _ rel: String) {
        let kids = tree.children(id)
        let sizes = kids.map(tree.size)
        #expect(sizes == sizes.sorted(by: >), "children of \(rel.isEmpty ? "/" : rel) not sorted")
        for c in kids {
            let p = rel + "/" + tree.name(c)
            #expect(!tree.isRemoved(c), "removed node \(p) still listed")
            out[p] = describe(c)
            walk(c, p)
        }
    }
    out["."] = describe(tree.root)
    walk(tree.root, "")
    return out
}

@Suite struct RefreshTests {
    @Test func shallowRefreshesMatchAFreshScan() throws {
        let fx = try Fixture()
        try fx.dir("keep/sub")
        try fx.file("keep/sub/a.bin", bytes: 50_000)
        try fx.file("keep/b.bin", bytes: 20_000)
        try fx.dir("gone/inner")
        try fx.file("gone/inner/x.bin", bytes: 300_000)
        try fx.file("grows.bin", bytes: 10_000)
        try fx.file("vanishes.bin", bytes: 40_000)
        try fx.file("becomes-dir", bytes: 5_000)

        let tree = try Scanner.scan(fx.root)
        let keep = try #require(tree.node(at: "keep"))
        let keepSub = try #require(tree.node(at: "keep/sub"))
        let grows = try #require(tree.node(at: "grows.bin"))
        let gone = try #require(tree.node(at: "gone"))

        try FileManager.default.removeItem(atPath: fx.root + "/gone")
        try fx.file("grows.bin", bytes: 900_000)
        try FileManager.default.removeItem(atPath: fx.root + "/vanishes.bin")
        try FileManager.default.removeItem(atPath: fx.root + "/becomes-dir")
        try fx.dir("becomes-dir/deep/er")
        try fx.file("becomes-dir/deep/er/z.bin", bytes: 700_000)
        try fx.dir("new/one/two")
        try fx.file("new/one/two/n.bin", bytes: 1_200_000)
        try fx.file("new/top.bin", bytes: 3_000)
        try fx.file("keep/sub/c.bin", bytes: 80_000)  // inside a kept subtree

        #expect(tree.refresh(tree.root) == .updated)
        #expect(contents(tree) != contents(try Scanner.scan(fx.root)), "keep/sub was not refreshed yet")
        #expect(tree.refresh(keepSub) == .updated)

        #expect(contents(tree) == contents(try Scanner.scan(fx.root)))
        // Children that are still there keep their IDs; vanished ones are flagged.
        #expect(tree.node(at: "keep") == keep)
        #expect(tree.node(at: "keep/sub") == keepSub)
        #expect(tree.node(at: "grows.bin") == grows)
        #expect(tree.isRemoved(gone))
        #expect(tree.largestFile(under: tree.root).map(tree.name) == "n.bin")
        #expect(tree.largestFiles(limit: 3).map(tree.name) == ["n.bin", "grows.bin", "z.bin"])
    }

    @Test func deepRefreshSeesEverything() throws {
        let fx = try Fixture()
        try fx.dir("a/b/c")
        try fx.file("a/b/c/old.bin", bytes: 10_000)
        let tree = try Scanner.scan(fx.root)

        try fx.file("a/b/c/new.bin", bytes: 400_000)
        try FileManager.default.removeItem(atPath: fx.root + "/a/b/c/old.bin")
        try fx.dir("a/x")
        try fx.file("a/x/y.bin", bytes: 30_000)

        tree.refresh(tree.root, deep: true)
        #expect(contents(tree) == contents(try Scanner.scan(fx.root)))
    }

    @Test func vanishedDirectoryIsRemoved() throws {
        let fx = try Fixture()
        try fx.dir("p/q")
        try fx.file("p/q/f.bin", bytes: 60_000)
        try fx.file("p/g.bin", bytes: 7_000)
        let tree = try Scanner.scan(fx.root)
        let q = try #require(tree.node(at: "p/q"))

        try FileManager.default.removeItem(atPath: fx.root + "/p/q")
        #expect(tree.refresh(q) == .removed)
        #expect(tree.isRemoved(q))
        #expect(contents(tree) == contents(try Scanner.scan(fx.root)))
        #expect(tree.refresh(q) == .skipped)  // already gone
    }

    @Test func applyIsSkippedWhenTheTreeMovedOn() throws {
        let fx = try Fixture()
        try fx.dir("d")
        try fx.file("d/f.bin", bytes: 1_000)
        let tree = try Scanner.scan(fx.root)
        let d = try #require(tree.node(at: "d"))

        let request = tree.refreshRequest(for: d)  // captured on the "main thread"…
        tree.remove(d)                             // …then the user trashed it
        #expect(tree.apply(request.prepare()) == .skipped)
    }

    /// Supported: one more link to a file that already had several at scan time. (A *first* extra
    /// link to a file that had one link at scan time is counted twice until a full rescan — tracking
    /// every inode would cost far more memory than it is worth.)
    @Test func newHardLinkToCountedFileAddsNothing() throws {
        let fx = try Fixture()
        try fx.dir("one")
        try fx.dir("two")
        try fx.file("one/data.bin", bytes: 300_000)
        #expect(link(fx.root + "/one/data.bin", fx.root + "/one/first-link.bin") == 0)
        let tree = try Scanner.scan(fx.root)
        let total = tree.size(tree.root)

        #expect(link(fx.root + "/one/data.bin", fx.root + "/two/link.bin") == 0)
        tree.refresh(try #require(tree.node(at: "two")))
        #expect(tree.size(tree.root) == total)
        #expect(tree.node(at: "two/link.bin").map(tree.flags)?.contains(.hardLinkDuplicate) == true)
    }

    @Test func manyRandomChangesStayConsistent() throws {
        let fx = try Fixture()
        var rng = SystemRandomNumberGenerator()
        for d in 0 ..< 6 {
            try fx.dir("d\(d)/s")
            for f in 0 ..< 5 { try fx.file("d\(d)/f\(f).bin", bytes: Int.random(in: 1 ... 200_000, using: &rng)) }
            try fx.file("d\(d)/s/deep.bin", bytes: Int.random(in: 1 ... 200_000, using: &rng))
        }
        let tree = try Scanner.scan(fx.root)

        for round in 0 ..< 5 {
            var touched: Set<String> = []
            for _ in 0 ..< 8 {
                let d = Int.random(in: 0 ..< 6, using: &rng)
                switch Int.random(in: 0 ..< 4, using: &rng) {
                case 0: try fx.file("d\(d)/f\(Int.random(in: 0 ..< 8, using: &rng)).bin", bytes: Int.random(in: 1 ... 300_000, using: &rng))
                case 1: try? FileManager.default.removeItem(atPath: fx.root + "/d\(d)/f\(Int.random(in: 0 ..< 8, using: &rng)).bin")
                case 2:
                    try fx.dir("d\(d)/r\(round)/x")
                    try fx.file("d\(d)/r\(round)/x/n.bin", bytes: Int.random(in: 1 ... 300_000, using: &rng))
                default: try? FileManager.default.removeItem(atPath: fx.root + "/d\(d)/s")
                }
                touched.insert("d\(d)")
            }
            // What file-system events would report: each directory whose entries changed.
            for name in touched.sorted() {
                if let id = tree.node(at: name) { tree.refresh(id) }
            }
            #expect(contents(tree) == contents(try Scanner.scan(fx.root)), "round \(round)")
        }
    }
}
