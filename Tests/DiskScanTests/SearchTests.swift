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
