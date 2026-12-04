import Foundation
import Testing
@testable import DiskScan

@Suite struct SearchTests {
    @Test func caseInsensitiveSubstringLargestFirst() throws {
        let fx = try Fixture()
        try fx.dir("Movies")
        try fx.file("Movies/Holiday.MKV", bytes: 300_000)
        try fx.file("Movies/trailer.mkv", bytes: 20_000)
        try fx.file("notes.txt", bytes: 100)
        let tree = try Scanner.scan(fx.root)

        let r = try #require(tree.snapshot().search("mkv"))
        #expect(r.matches.map(tree.name) == ["Holiday.MKV", "trailer.mkv"])
        #expect(r.totalMatches == 2 && r.nestedMatches == 0)
        #expect(r.totalBytes == fx.allocated("Movies/Holiday.MKV") + fx.allocated("Movies/trailer.mkv"))
        #expect(try #require(tree.snapshot().search("HOLI")).matches.map(tree.name) == ["Holiday.MKV"])
        #expect(try #require(tree.snapshot().search("zzz")).matches.isEmpty)
        #expect(tree.snapshot().search("") == nil)
    }

    @Test func unicodeNamesMatchWhateverTheirForm() throws {
        let fx = try Fixture()
        try fx.dir("семейные архивы")
        try fx.file("семейные архивы/Видео.mkv", bytes: 1_000)
        try fx.file("Cafe\u{301}.txt", bytes: 1_000)  // decomposed é, as some apps write it
        let tree = try Scanner.scan(fx.root)
        let snap = tree.snapshot()

        #expect(try #require(snap.search("АРХИВ")).matches.map(tree.name) == ["семейные архивы"])
        #expect(try #require(snap.search("видео")).matches.map(tree.name) == ["Видео.mkv"])
        #expect(try #require(snap.search("café")).matches.count == 1)  // typed precomposed
    }

    @Test func nestedMatchesAreCollapsedAndNotCountedTwice() throws {
        let fx = try Fixture()
        try fx.dir("app/node_modules/a/node_modules/b/node_modules")
        try fx.file("app/node_modules/a/node_modules/b/index.js", bytes: 50_000)
        try fx.dir("other/node_modules")
        try fx.file("other/node_modules/x.js", bytes: 10_000)
        let tree = try Scanner.scan(fx.root)

        let r = try #require(tree.snapshot().search("node_modules"))
        #expect(r.totalMatches == 2)
        #expect(r.nestedMatches == 2)
        #expect(Set(r.matches.map(tree.path)) == [fx.root + "/app/node_modules", fx.root + "/other/node_modules"])
        #expect(r.totalBytes == tree.size(tree.root))
    }

    @Test func regenerableOnlyListsKnownFoldersWithTotalsPerKind() throws {
        let fx = try Fixture()
        try fx.dir("web/node_modules/a/node_modules")
        try fx.file("web/node_modules/a/node_modules/x.js", bytes: 200_000)
        try fx.file("web/package.json", bytes: 100)
        try fx.file("web/node_modules/a/package.json", bytes: 100)  // every npm package has one
        try fx.dir("api/node_modules")
        try fx.file("api/node_modules/y.js", bytes: 50_000)
        try fx.file("api/package.json", bytes: 100)
        try fx.dir("rs/target/debug")
        try fx.file("rs/Cargo.toml", bytes: 100)
        try fx.file("rs/target/debug/app", bytes: 400_000)
        try fx.dir("photos/target")  // not a Rust project: not regenerable
        try fx.file("photos/target/img.jpg", bytes: 300_000)
        let tree = try Scanner.scan(fx.root)
        let snap = tree.snapshot()

        let all = try #require(snap.search("", regenerableOnly: true))
        #expect(Set(all.matches.map(tree.path)) == [fx.root + "/web/node_modules", fx.root + "/api/node_modules",
                                                   fx.root + "/rs/target"])
        #expect(all.nestedMatches == 1)  // node_modules inside node_modules
        #expect(all.groups.map(\.folder.title) == ["Rust build artifacts", "JavaScript packages"])
        #expect(all.groups.map(\.count) == [1, 2])
        #expect(all.totalBytes == all.groups.map(\.bytes).reduce(0, +))

        let rust = try #require(snap.search("", regenerableOnly: true, group: all.groups[0].folder))
        #expect(rust.matches.map(tree.name) == ["target"])
        let byName = try #require(snap.search("node", regenerableOnly: true))
        #expect(byName.totalMatches == 2 && byName.groups.count == 1)
        #expect(snap.search("", regenerableOnly: false) == nil)
    }

    @Test func regenerableIndexSumsBytesIntoEveryFolderAbove() throws {
        let fx = try Fixture()
        try fx.dir("work/web/node_modules/a/node_modules")
        try fx.file("work/web/node_modules/a/node_modules/x.js", bytes: 200_000)
        try fx.file("work/web/src.js", bytes: 70_000)  // not regenerable
        try fx.file("work/web/package.json", bytes: 100)
        try fx.dir("work/rs/target")
        try fx.file("work/rs/Cargo.toml", bytes: 100)
        try fx.file("work/rs/target/app", bytes: 400_000)
        try fx.dir("photos")
        try fx.file("photos/big.jpg", bytes: 900_000)
        let tree = try Scanner.scan(fx.root)
        let index = tree.snapshot().regenerableIndex()
        func node(_ p: String) throws -> NodeID { try #require(tree.node(at: p)) }

        let nm = try node("work/web/node_modules"), target = try node("work/rs/target")
        #expect(index.roots == [nm, target])
        #expect(index.bytes[nm] == tree.size(nm))
        #expect(index.bytes[try node("work/web")] == tree.size(nm))         // src.js not counted
        #expect(index.bytes[try node("work")] == tree.size(nm) + tree.size(target))
        #expect(index.bytes[tree.root] == index.totalBytes)
        #expect(!index.leadsToRegenerable(try node("photos")))
        #expect(!index.leadsToRegenerable(try node("work/web/node_modules/a")))  // inside a root, not above one
        #expect(index.groups.count == 2)

        let rustOnly = tree.snapshot().regenerableIndex(group: index.groups.first { $0.folder.ecosystem == .rust }?.folder)
        #expect(rustOnly.roots == [target])
        #expect(!rustOnly.leadsToRegenerable(try node("work/web")))
    }

    @Test func removedNodesAreNotFoundAndLimitIsRespected() throws {
        let fx = try Fixture()
        for i in 0 ..< 30 { try fx.file("log-\(i).txt", bytes: 1_000 * (i + 1)) }
        let tree = try Scanner.scan(fx.root)
        tree.remove(try #require(tree.node(at: "log-29.txt")))

        let r = try #require(tree.snapshot().search("log-", limit: 5))
        #expect(r.totalMatches == 29)
        #expect(r.matches.count == 5)
        #expect(r.matches.first.map(tree.name) == "log-28.txt")
        #expect(!r.matches.contains(where: tree.isRemoved))
    }
}
