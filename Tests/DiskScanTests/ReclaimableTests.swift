import Darwin
import Foundation
import Testing
@testable import DiskScan

@Suite struct ReclaimableTests {
    func clone(_ fx: Fixture, _ from: String, _ to: String) {
        #expect(clonefile(fx.root + "/" + from, fx.root + "/" + to, 0) == 0, "clonefile \(from) → \(to)")
    }

    func estimate(_ fx: Fixture, _ path: String) throws -> UInt64 {
        try Scanner.reclaimableBytes(atPath: fx.root + "/" + path)
    }

    @Test func plainFilesFreeTheirSize() throws {
        let fx = try Fixture()
        try fx.dir("solo")
        try fx.file("solo/a.bin", bytes: 400_000)
        try fx.file("solo/b.bin", bytes: 30_000)
        #expect(try estimate(fx, "solo") == fx.allocated("solo/a.bin") + fx.allocated("solo/b.bin"))
        #expect(try estimate(fx, "solo/a.bin") == fx.allocated("solo/a.bin"))
    }

    @Test func clonesCountOnceWhenEveryCopyIsInside() throws {
        let fx = try Fixture()
        try fx.dir("pair")
        try fx.file("pair/orig.bin", bytes: 800_000)
        clone(fx, "pair/orig.bin", "pair/copy.bin")

        // On disk both look full-size; deleting both frees one copy, deleting one frees nothing.
        let tree = try Scanner.scan(fx.root)
        #expect(tree.size(try #require(tree.node(at: "pair"))) == 2 * fx.allocated("pair/orig.bin"))
        #expect(try estimate(fx, "pair") == fx.allocated("pair/orig.bin"))
        #expect(try estimate(fx, "pair/orig.bin") == 0)
    }

    @Test func clonesSplitAcrossFoldersFreeNothingOnTheirOwn() throws {
        let fx = try Fixture()
        try fx.dir("split/in")
        try fx.dir("split/out")
        try fx.file("split/in/x.bin", bytes: 600_000)
        try fx.file("split/in/own.bin", bytes: 50_000)
        clone(fx, "split/in/x.bin", "split/out/x-copy.bin")

        #expect(try estimate(fx, "split/in") == fx.allocated("split/in/own.bin"))
        #expect(try estimate(fx, "split") == fx.allocated("split/in/x.bin") + fx.allocated("split/in/own.bin"))
    }

    @Test func hardLinksCountOnlyWhenEveryLinkIsInside() throws {
        let fx = try Fixture()
        try fx.dir("links/a")
        try fx.dir("links/b")
        try fx.file("links/a/f.bin", bytes: 300_000)
        #expect(link(fx.root + "/links/a/f.bin", fx.root + "/links/b/f-link.bin") == 0)

        #expect(try estimate(fx, "links/a") == 0)
        #expect(try estimate(fx, "links/a/f.bin") == 0)
        #expect(try estimate(fx, "links") == fx.allocated("links/a/f.bin"))
    }

    @Test func normalScansDoNotEstimate() throws {
        let fx = try Fixture()
        try fx.file("f.bin", bytes: 1_000)
        #expect(try Scanner.scan(fx.root).reclaimableEstimate == nil)
    }
}
