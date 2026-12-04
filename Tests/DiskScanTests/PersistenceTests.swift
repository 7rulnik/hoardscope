import Foundation
import Synchronization
import Testing
@testable import DiskScan

@Suite struct PersistenceTests {
    @Test func roundTripKeepsEverythingAndDropsGarbage() throws {
        let fx = try Fixture()
        try fx.dir("a/b")
        try fx.file("a/b/big.bin", bytes: 900_000)
        try fx.file("a/small.bin", bytes: 3_000)
        try fx.dir("gone")
        try fx.file("gone/x.bin", bytes: 50_000)
        try fx.file("Ünïcødé 文件.txt", bytes: 2_000)
        try fx.dir("hl")
        try fx.file("hl/one.bin", bytes: 10_000)
        #expect(link(fx.root + "/hl/one.bin", fx.root + "/hl/two.bin") == 0)

        let tree = try Scanner.scan(fx.root)
        try FileManager.default.removeItem(atPath: fx.root + "/gone")  // as Move to Trash would
        tree.remove(try #require(tree.node(at: "gone")))
        try fx.file("a/new.bin", bytes: 70_000)
        tree.refresh(try #require(tree.node(at: "a")))
        tree.eventID = 4242

        let url = URL(fileURLWithPath: fx.root + "/../\(UUID().uuidString).cleanerscan")
        defer { try? FileManager.default.removeItem(at: url) }
        try tree.write(to: url)
        let loaded = try FileTree.read(from: url)

        #expect(contents(loaded) == contents(tree))
        #expect(loaded.rootPath == tree.rootPath)
        #expect(loaded.eventID == 4242)
        #expect(loaded.nodeCount < tree.nodeCount, "removed and replaced nodes are not written")
        #expect(loaded.stats.items == loaded.itemCount(loaded.root))
        #expect(loaded.largestFiles(limit: 2).map(loaded.name) == ["big.bin", "new.bin"])
        #expect(loaded.name(try #require(loaded.node(at: "Ünïcødé 文件.txt"))) == "Ünïcødé 文件.txt")

        // A loaded tree keeps working: refresh and remove, hard links still counted once.
        try FileManager.default.removeItem(atPath: fx.root + "/a/small.bin")
        loaded.refresh(try #require(loaded.node(at: "a")))
        #expect(contents(loaded) == contents(try Scanner.scan(fx.root)))
        #expect(link(fx.root + "/hl/one.bin", fx.root + "/hl/three.bin") == 0)
        let before = loaded.size(loaded.root)
        loaded.refresh(try #require(loaded.node(at: "hl")))
        #expect(loaded.size(loaded.root) == before)
    }

    @Test func rejectsForeignFiles() throws {
        let fx = try Fixture()
        try fx.file("junk.cleanerscan", bytes: 1_000)
        #expect(throws: (any Error).self) { try FileTree.read(from: URL(fileURLWithPath: fx.root + "/junk.cleanerscan")) }
    }
}

@Suite(.serialized) struct WatcherTests {
    /// Collects changed paths until `predicate` holds or the timeout passes.
    final class Collector: Sendable {
        let paths = Mutex<[String]>([])
        let historyDone = Mutex(false)
        func handle(_ event: TreeWatcher.Event) {
            switch event {
            case .changed(let changes, _): paths.withLock { $0 += changes.map(\.path) }
            case .historyDone: historyDone.withLock { $0 = true }
            case .rescanNeeded: break
            }
        }
        func wait(seconds: Double = 8, until predicate: () -> Bool) async {
            let deadline = ContinuousClock.now + .seconds(seconds)
            while !predicate(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        }
    }

    @Test func reportsLiveChanges() async throws {
        let fx = try Fixture()
        try fx.dir("sub")
        let collector = Collector()
        let watcher = try #require(TreeWatcher(path: fx.root, latency: 0.1) { collector.handle($0) })
        try await Task.sleep(for: .milliseconds(300))
        try fx.file("sub/new.bin", bytes: 1_000)
        await collector.wait { collector.paths.withLock { $0.contains(fx.root + "/sub") } }
        #expect(collector.paths.withLock { $0.contains(fx.root + "/sub") })
        watcher.stop()
    }

    @Test func replaysWhatHappenedWhileNotWatching() async throws {
        let fx = try Fixture()
        try fx.dir("offline")
        let since = TreeWatcher.currentEventID
        try fx.file("offline/while-closed.bin", bytes: 1_000)
        try await Task.sleep(for: .milliseconds(1500))  // let fseventsd record it

        let collector = Collector()
        let watcher = try #require(TreeWatcher(path: fx.root, since: since, latency: 0.1) { collector.handle($0) })
        await collector.wait { collector.historyDone.withLock { $0 } }
        #expect(collector.historyDone.withLock { $0 })
        #expect(collector.paths.withLock { $0.contains(fx.root + "/offline") })
        watcher.stop()
    }

    @Test func eventsDriveRefreshesToMatchAFreshScan() throws {
        let fx = try Fixture()
        try fx.dir("x/y")
        try fx.file("x/y/f.bin", bytes: 20_000)
        try fx.file("x/g.bin", bytes: 5_000)
        let tree = try Scanner.scan(fx.root)

        try fx.dir("x/y/new/deeper")
        try fx.file("x/y/new/deeper/n.bin", bytes: 400_000)
        try FileManager.default.removeItem(atPath: fx.root + "/x/g.bin")
        try fx.file("top.bin", bytes: 9_000)

        // What FSEvents would report: the directories whose entries changed — including ones that
        // didn't exist at scan time, and paths in the firmlinked form on the Data volume.
        let reported = [fx.root + "/x/y/new/deeper", fx.root + "/x/y/new", fx.root + "/x/y", fx.root + "/x", fx.root]
            .map { TreeWatcher.Change(path: $0.replacingOccurrences(of: "/System/Volumes/Data", with: ""), recursive: false) }
        let work = tree.directoriesToRefresh(for: reported)
        #expect(Set(work.map(\.directory)) == Set([tree.root, try #require(tree.node(at: "x")),
                                                    try #require(tree.node(at: "x/y"))]))
        for item in work.sorted(by: { tree.path($0.directory).count < tree.path($1.directory).count }) {
            tree.refresh(item.directory, deep: item.deep)
        }
        #expect(contents(tree) == contents(try Scanner.scan(fx.root)))
        #expect(tree.directoriesToRefresh(for: [.init(path: "/somewhere/else", recursive: false)]).isEmpty)
    }

    @Test func recursiveChangeCoversDescendants() throws {
        let fx = try Fixture()
        try fx.dir("p/q/r")
        let tree = try Scanner.scan(fx.root)
        let work = tree.directoriesToRefresh(for: [
            .init(path: fx.root + "/p", recursive: true),
            .init(path: fx.root + "/p/q", recursive: false),
            .init(path: fx.root + "/p/q/r", recursive: false),
        ])
        #expect(work.count == 1)
        #expect(work.first?.directory == tree.node(at: "p") && work.first?.deep == true)
    }
}
