import AppKit
import DiskScan
import Quartz

/// End-to-end check of the column browser and Move to Trash against a throwaway folder,
/// using the real window, table views and key events. Run with `Hoardscope --self-test`.
@MainActor enum SelfTest {
    static func run(model: ScanModel) async -> Bool {
        var failures = 0, skipped = 0
        func check(_ ok: Bool, _ what: String) {
            print(ok ? "  ✔ \(what)" : "  ✘ \(what)")
            if !ok { failures += 1 }
        }
        /// Some checks need a window that is really on screen and active: with the screen locked or
        /// another app in front, panels can't animate and tables don't lay out rows.
        func windowIsLive() -> Bool {
            NSApp.isActive && NSApp.windows.contains { $0.isVisible && $0.occlusionState.contains(.visible) }
        }
        func skip(_ what: String) {
            print("  – skipped: \(what) (needs an active, visible window; screen locked or another app in front?)")
            skipped += 1
        }
        func settle() async { try? await Task.sleep(for: .milliseconds(250)) }
        func waitFor(_ condition: () -> Bool) async {
            for _ in 0 ..< 40 where !condition() { try? await Task.sleep(for: .milliseconds(100)) }
        }

        let fm = FileManager.default
        // Everything this test saves (scans, recent folders) goes to a scratch store, never the real one.
        let scratchStore = fm.temporaryDirectory.appendingPathComponent("hoardscope-selftest-store-\(UUID().uuidString)")
        ScanStore.directoryOverride = scratchStore
        defer {
            ScanStore.directoryOverride = nil
            try? fm.removeItem(at: scratchStore)
        }
        let root = fm.temporaryDirectory.appendingPathComponent("hoardscope-selftest-\(UUID().uuidString)")
        func file(_ path: String, _ bytes: Int) throws {
            let url = root.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            var data = Data(count: bytes)
            data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, bytes) }
            try data.write(to: url)
        }
        do {
            try file("dirA/big.bin", 2_000_000)
            try file("dirA/small.bin", 10_000)
            try file("dirB/mid.bin", 500_000)
            try file("top.bin", 100_000)
            try file("deep/d2/d3/d4/d5/leaf.bin", 1_000)
            for i in 0 ..< 80 { try file("many/f\(i).txt", 1) }
            try file("deep/node_modules/m.js", 1_000)
            try file("deep/package.json", 100)
            try file("clones/orig.bin", 20_000)
            guard clonefile(root.appendingPathComponent("clones/orig.bin").path,
                            root.appendingPathComponent("clones/copy.bin").path, 0) == 0 else {
                throw CocoaError(.fileWriteUnknown)
            }
        } catch {
            print("fixture: \(error)")
            return false
        }
        defer { try? fm.removeItem(at: root) }
        var trashed: [URL] = []

        print("Self-test in \(root.path)")
        model.scan(.folder(root))
        while model.phase == .scanning { await settle() }
        await settle()
        guard let tree = model.tree else { check(false, "scan finished"); return false }

        func tables() -> [ColumnTableView] {
            var found: [ColumnTableView] = []
            func walk(_ v: NSView) {
                if let t = v as? ColumnTableView, t.identifier != SearchResultsController.tableIdentifier { found.append(t) }
                v.subviews.forEach(walk)
            }
            NSApp.windows.compactMap(\.contentView).forEach(walk)
            return found.sorted { $0.convert(NSPoint.zero, to: nil).x < $1.convert(NSPoint.zero, to: nil).x }
        }
        func names(_ t: ColumnTableView) -> [String] {
            (0 ..< t.numberOfRows).compactMap { (t.view(atColumn: 0, row: $0, makeIfNecessary: true) as? NSTableCellView)?.textField?.stringValue }
        }
        func key(_ code: UInt16, to table: NSTableView) {
            let scalar: UInt32 = switch code {
            case 123: 0xF702
            case 124: 0xF703
            case 125: 0xF701
            case 126: 0xF700
            case 36: 0x0D
            default: 0x20
            }
            let chars = String(UnicodeScalar(scalar)!)
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                         windowNumber: table.window?.windowNumber ?? 0, context: nil,
                                         characters: chars, charactersIgnoringModifiers: chars,
                                         isARepeat: false, keyCode: code)!
            table.keyDown(with: event)
        }
        func selectedNames() -> [String] { model.selection.dropFirst().map(tree.name) }

        check(tables().count == 1, "one column after scan")
        check(tables()[0].window?.titlebarSeparatorStyle == NSTitlebarSeparatorStyle.none,
              "no title-bar separator (AppKit draws it through the toolbar)")
        check(names(tables()[0]) == ["dirA", "dirB", "many", "top.bin", "clones", "deep"], "root column sorted by size: \(names(tables()[0]))")

        tables()[0].selectRowIndexes([0], byExtendingSelection: false)
        await settle()
        check(selectedNames() == ["dirA"], "click dirA selects it")
        check(tables().count == 2 && names(tables()[1]) == ["big.bin", "small.bin"], "dirA opens a second column")

        key(124, to: tables()[0])  // →
        await settle()
        check(selectedNames() == ["dirA", "big.bin"], "→ steps into dirA and selects its first item")
        check(tables()[0].window?.firstResponder === tables()[1], "→ moves focus to the second column")

        key(123, to: tables()[1])  // ←
        await settle()
        check(selectedNames() == ["dirA"], "← goes back, keeping dirA selected")
        check(tables()[0].window?.firstResponder === tables()[0], "← moves focus back")

        // Quick Look shows the selected file and follows the selection; Space toggles it.
        if windowIsLive() {
            tables()[1].selectRowIndexes([0], byExtendingSelection: false)  // big.bin
            await settle()
            model.toggleQuickLook()
            await settle()
            let panel = QLPreviewPanel.shared()!
            func previewing() -> String? { (panel.currentPreviewItem as? NSURL)?.lastPathComponent }
            check(panel.isVisible && previewing() == "big.bin", "Quick Look opens on the selection (\(previewing() ?? "nothing"))")
            key(125, to: tables()[1])  // ↓
            await waitFor { previewing() == "small.bin" }
            check(previewing() == "small.bin", "Quick Look follows ↓ to small.bin")
            key(49, to: tables()[1])  // Space
            await settle()
            check(!panel.isVisible, "Space closes Quick Look")
        } else {
            skip("Quick Look opens, follows ↓, Space closes it")
        }
        tables()[0].window?.makeKeyAndOrderFront(nil)
        tables()[0].selectRowIndexes([0], byExtendingSelection: false)
        model.select(Array(model.selection.prefix(2)))  // back to just dirA selected
        await settle()

        let dirA = tree.children(tree.root)[0]
        let before = tree.size(dirA)
        guard let small = tree.children(dirA).first(where: { tree.name($0) == "small.bin" }) else {
            check(false, "small.bin in tree"); return false
        }
        model.moveToTrash([small])
        trashed += model.lastTrashed
        await settle()
        check(!fm.fileExists(atPath: root.appendingPathComponent("dirA/small.bin").path), "small.bin is gone from disk")
        check(model.lastTrashed.count == 1 && fm.fileExists(atPath: model.lastTrashed[0].path), "…and sits in the Trash")
        check(tree.size(dirA) < before && tree.itemCount(dirA) == 1, "dirA size and count updated without rescan")
        check(names(tables()[1]) == ["big.bin"], "column shows the change")

        // Undo puts it back — on disk, in the tree, selected — and Redo trashes it again.
        let smallPath = root.appendingPathComponent("dirA/small.bin").path
        check(model.canUndo && model.undoTitle == "Undo Move to Trash", "menu offers \"\(model.undoTitle)\"")
        model.undo()
        await waitFor { names(tables().count > 1 ? tables()[1] : tables()[0]).contains("small.bin") }
        check(fm.fileExists(atPath: smallPath), "Undo moves small.bin back from the Trash")
        check(tables().count > 1 && names(tables()[1]) == ["big.bin", "small.bin"], "…and it is back in its column")
        check(tree.size(dirA) == before && tree.itemCount(dirA) == 2, "dirA size restored")
        check(selectedNames() == ["dirA", "small.bin"], "restored item is selected: \(selectedNames())")
        check(model.canRedo && model.redoTitle == "Redo Move to Trash", "menu offers \"\(model.redoTitle)\"")
        model.redo()
        trashed += model.lastTrashed
        await waitFor { tables().count > 1 && names(tables()[1]) == ["big.bin"] }
        check(!fm.fileExists(atPath: smallPath), "Redo trashes it again")
        check(tables().count > 1 && names(tables()[1]) == ["big.bin"], "column updated after Redo")
        check(model.canUndo, "and it can be undone again")

        tables()[0].selectRowIndexes([1], byExtendingSelection: false)  // dirB
        await settle()
        model.moveSelectionToTrash()
        trashed += model.lastTrashed
        await settle()
        check(!fm.fileExists(atPath: root.appendingPathComponent("dirB").path), "selected folder dirB trashed")
        check(names(tables()[0]) == ["dirA", "many", "top.bin", "clones", "deep"], "root column updated: \(names(tables()[0]))")
        check(model.selection == [tree.root] && tables().count == 1, "selection falls back to the root")
        check(!model.largestFiles.contains { tree.name($0) == "mid.bin" }, "largest-files list drops trashed files")

        // Several items at once: selected together in a column, trashed together, put back together.
        if let manyRow = names(tables()[0]).firstIndex(of: "many") {
            tables()[0].selectRowIndexes([manyRow], byExtendingSelection: false)
            await settle()
            let column = tables()[1]
            let picked = (0 ..< 3).compactMap { (column.view(atColumn: 0, row: $0, makeIfNecessary: true) as? NSTableCellView)?.textField?.stringValue }
            column.selectRowIndexes([0, 1, 2], byExtendingSelection: false)
            await settle()
            check(model.multiSelection.count == 3 && model.selectedNode == nil && tables().count == 2,
                  "three rows selected in one column: a multi-selection, no column opened for it")
            check(model.selectedNodes.map(tree.name) == picked, "…the items picked: \(model.selectedNodes.map(tree.name))")
            model.moveSelectionToTrash()
            trashed += model.lastTrashed
            await settle()
            let gone = picked.filter { !fm.fileExists(atPath: root.appendingPathComponent("many/\($0)").path) }
            check(gone.count == 3 && model.lastTrashed.count == 3, "Move to Trash trashes all three")
            check(model.undoTitle == "Undo Move 3 Items to Trash" && tables()[1].numberOfRows == 77,
                  "…as one undoable step (\(model.undoTitle)), column updated")
            check(model.multiSelection.isEmpty && model.selection.count == 2, "selection falls back to their folder")
            model.undo()
            await waitFor { tables().count > 1 && tables()[1].numberOfRows == 80 }
            check(picked.allSatisfy { fm.fileExists(atPath: root.appendingPathComponent("many/\($0)").path) },
                  "Undo puts all three back")
            check(Set(model.multiSelection.map(tree.name)) == Set(picked) && tables()[1].selectedRowIndexes.count == 3,
                  "…and selects them again: \(model.multiSelection.map(tree.name))")
            model.select(Array(model.selection.prefix(1)))
            await settle()
        } else {
            check(false, "many in the root column")
        }

        // Several search results; leaving search shows them in the columns when they share a folder.
        model.searchText = "f7"
        await waitFor { model.searchResult?.query == "f7" && !model.isSearching }
        let matches = model.searchResult?.matches ?? []
        model.select(searchResults: matches)
        check(matches.count == 11 && model.selectedNodes.count == 11, "selecting 11 search results selects 11 items")
        model.searchText = ""
        await settle()
        check(model.multiSelection.count == 11 && tables().count == 2 && tables()[1].selectedRowIndexes.count == 11,
              "…which stay selected in the columns after search")
        model.select([tree.root])
        await settle()

        // Sideways scrolling over a column must move the column strip, not get swallowed by the
        // column's own (vertical) scroll view.
        if let leaf = tree.largestFiles(limit: 100).first(where: { tree.name($0) == "leaf.bin" }) {
            model.reveal(leaf)
            await settle()
            let columns = tables()
            let outer = columns.first?.enclosingScrollView?.superview?.enclosingScrollView
            check(columns.count == 6, "deep path opens 6 columns")
            if let outer, let inner = columns.last?.enclosingScrollView {
                let start = outer.contentView.bounds.origin.x
                check(start > 0, "strip is scrolled to show the deepest column (x = \(start))")
                func scroll(_ dx: Int32, _ dy: Int32) {
                    let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0)!
                    inner.scrollWheel(with: NSEvent(cgEvent: cg)!)
                }
                scroll(300, 0)
                await settle()
                let afterSideways = outer.contentView.bounds.origin.x
                check(afterSideways < start, "sideways scroll over a column moves the strip (x: \(start) → \(afterSideways))")
                scroll(0, -40)
                await settle()
                check(outer.contentView.bounds.origin.x == afterSideways, "vertical scroll leaves the strip alone")
            }
        } else {
            check(false, "leaf.bin found")
        }

        if let many = tree.children(tree.root).first(where: { tree.name($0) == "many" }) {
            model.reveal(many)
            await settle()
            if !windowIsLive() {
                skip("vertical scroll inside a long column")
            } else if let column = tables().last, let inner = column.enclosingScrollView {
                let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: -200, wheel2: 0, wheel3: 0)!
                inner.scrollWheel(with: NSEvent(cgEvent: cg)!)
                await settle()
                check(column.numberOfRows == 80 && inner.contentView.bounds.origin.y > 0,
                      "vertical scroll still scrolls inside a long column (y = \(inner.contentView.bounds.origin.y))")
            }
            // A live update must not yank a scrolled column back to its selected row.
            if windowIsLive(), let first = tree.children(many).first {
                model.reveal(first)  // a selected row near the top of the "many" column
                await settle()
                if let column = tables().last, let inner = column.enclosingScrollView {
                    let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: -300, wheel2: 0, wheel3: 0)!
                    inner.scrollWheel(with: NSEvent(cgEvent: cg)!)
                    await settle()
                    let scrolled = inner.contentView.bounds.origin.y
                    let before = model.revision
                    try? file("dirA/tick-\(UUID().uuidString.prefix(6)).bin", 5_000)  // something changes on disk
                    await waitFor { model.revision > before }
                    await settle()
                    check(scrolled > 0 && model.revision > before && inner.contentView.bounds.origin.y == scrolled,
                          "a live update keeps a scrolled column where it is (y \(scrolled) → \(inner.contentView.bounds.origin.y))")
                }
            } else {
                skip("live update keeps a scrolled column in place")
            }
        }

        // Sorting by name and back; the selection survives. (The preference is restored after.)
        let savedOrder = model.sortOrder
        if let dirA = tree.node(atPath: tree.rootPath + "/dirA") {
            model.select(tree.ancestry(dirA))
            model.sortOrder = .name
            await settle()
            let byName = names(tables()[0])
            check(byName == byName.sorted { $0.localizedStandardCompare($1) == .orderedAscending } && byName.count > 2,
                  "sorted by name: \(byName)")
            check(tables()[0].selectedRow >= 0 && byName[tables()[0].selectedRow] == "dirA", "…selection kept")
            model.sortOrder = .size
            await settle()
            let sizes = tree.children(tree.root).map(tree.name)
            check(names(tables()[0]) == sizes, "back to size order")
        }
        model.sortOrder = savedOrder

        // Search: results replace the columns; double-click (showInColumns) jumps to the match.
        model.searchText = "leaf"
        await waitFor { model.searchResult?.query == "leaf" }
        let found = model.searchResult?.matches.map(tree.name) ?? []
        check(found == ["leaf.bin"] && tables().isEmpty, "search finds leaf.bin and replaces the columns: \(found)")
        var resultsTable: NSTableView?
        func findResults(_ v: NSView) {
            if let t = v as? NSTableView, t.identifier == SearchResultsController.tableIdentifier { resultsTable = t }
            v.subviews.forEach(findResults)
        }
        NSApp.windows.compactMap(\.contentView).forEach(findResults)
        if let leaf = model.searchResult?.matches.first, let results = resultsTable {
            check(results.numberOfRows == 1, "results list shows the match")
            results.selectRowIndexes([0], byExtendingSelection: false)
            await settle()
            check(model.selectedNode == leaf, "selecting a result selects that item (status bar, ⌘⌫, Quick Look)")
            key(36, to: results)  // Return
            await settle()
            check(model.searchText.isEmpty && model.selectedNode == leaf && tables().count == 6,
                  "Return shows the result in the columns")
        } else {
            check(false, "results list present")
        }

        // Regenerable view: the same columns, pruned to regenerable folders and the folders leading
        // to them; inside a regenerable folder everything shows.
        if let big = tree.node(atPath: tree.rootPath + "/dirA/big.bin") { model.reveal(big) }
        await settle()
        model.showRegenerable = true
        await waitFor { model.regenerable != nil }
        await settle()
        check(model.selection == [tree.root], "turning it on trims a selection that leads elsewhere")
        check(names(tables()[0]) == ["deep"], "Regenerable keeps only folders leading to it: \(names(tables()[0]))")
        check(model.regenerableOverview.map(\.folder.title) == ["JavaScript packages"], "…with a total per kind")
        if let deep = tree.node(atPath: tree.rootPath + "/deep"),
           let nm = tree.node(atPath: tree.rootPath + "/deep/node_modules") {
            model.select(tree.ancestry(deep))
            await settle()
            check(tables().count == 2 && names(tables()[1]) == ["node_modules"], "…inside deep: just node_modules")
            model.select(tree.ancestry(nm))
            await settle()
            check(tables().count == 3 && names(tables()[2]) == ["m.js"], "a regenerable folder shows everything inside")
        }
        model.showRegenerable = false
        await waitFor { model.regenerable == nil }
        await settle()
        check(names(tables()[0]).count > 1, "turning it off shows everything again")

        // "What would deleting free?" counts a clone pair once, not twice.
        if let clones = tree.children(tree.root).first(where: { tree.name($0) == "clones" }) {
            var st = stat()
            lstat(root.appendingPathComponent("clones/orig.bin").path, &st)
            let one = UInt64(st.st_blocks) * 512
            model.reveal(clones)
            model.calculateReclaimable(clones)
            await waitFor { if case .done = model.reclaimable[clones] { true } else { false } }
            check(tree.size(clones) == 2 * one, "clone pair shows twice the size on disk")
            check(model.reclaimable[clones] == .done(one, sizeThen: 2 * one),
                  "…but deleting it frees one copy: \(String(describing: model.reclaimable[clones]))")
        }

        // Saved scans: Close Scan saves; a change made while closed is caught up from FSEvents history
        // when reopening (which loads the saved file instead of scanning); live changes follow.
        let rootPath = tree.rootPath
        let cacheURL = ScanStore.url(forRoot: rootPath)
        if let target = model.target {
            await model.closeScan()
            check(model.phase == .idle && fm.fileExists(atPath: cacheURL.path), "Close Scan saves the scan")
            try? file("dirA/offline.bin", 250_000)
            try? await Task.sleep(for: .milliseconds(1500))
            let opening = ContinuousClock.now
            model.open(target)
            await waitFor { model.phase == .ready }
            check(model.loadedFromCache, "reopening loads the saved scan (\(ContinuousClock.now - opening))")
            if let reopened = model.tree {
                let offline = rootPath + "/dirA/offline.bin", live = rootPath + "/dirA/live.bin"
                await waitFor { reopened.node(atPath: offline) != nil && !model.isRefreshing && !model.isCatchingUp }
                check(reopened.node(atPath: offline) != nil, "a change made while closed is caught up from FSEvents history")
                try? file("dirA/live.bin", 120_000)
                await waitFor { reopened.node(atPath: live) != nil && !model.isRefreshing }
                check(reopened.node(atPath: live) != nil, "a live change shows up without rescanning")
                let fresh = try? Scanner.scan(rootPath)
                check(fresh.map { reopened.size(reopened.root) == $0.size($0.root)
                    && reopened.itemCount(reopened.root) == $0.itemCount($0.root) } == true,
                      "the kept-up-to-date tree matches a fresh scan")
                check(tables().first.map(names)?.first == "dirA", "columns show the updated tree")
            }
        }
        // A volume without a Trash: Move to Trash asks first, then deletes for real.
        if let tree = model.tree, let topNode = tree.node(atPath: rootPath + "/top.bin") {
            model.trashItem = { _ in throw CocoaError(.featureUnsupported) }
            model.moveToTrash([topNode])
            check(model.pendingDelete?.names == ["top.bin"] && fm.fileExists(atPath: rootPath + "/top.bin"),
                  "without a Trash, it asks before deleting (nothing deleted yet)")
            if let request = model.pendingDelete { model.deleteImmediately(request) }
            check(!fm.fileExists(atPath: rootPath + "/top.bin") && tree.isRemoved(topNode),
                  "Delete Immediately removes it from disk and tree")
            model.trashItem = { url in
                var trashed: NSURL?
                try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
                return trashed as URL?
            }
        }

        // Network shares: nothing to watch, so no live updates; a saved scan opens instantly and is
        // then rescanned in the background.
        let share = ScanTarget(name: "share", path: rootPath, systemImage: ScanTarget.networkImage, isNetwork: true)
        model.scan(share)
        await waitFor { model.phase == .ready }
        let serverSide = rootPath + "/dirA/server-side.bin"
        try? file("dirA/server-side.bin", 60_000)
        try? await Task.sleep(for: .seconds(2.5))
        check(model.tree?.node(atPath: serverSide) == nil, "network share: not watched (no live updates)")
        await model.closeScan()
        model.open(share)
        await waitFor { model.phase == .ready }
        check(model.loadedFromCache, "network share: saved scan opens instantly")
        if let t = model.tree, let many = t.node(atPath: rootPath + "/many"), let f = t.children(many).first {
            model.reveal(f)  // browsing while the background rescan runs
        }
        let browsing = model.selection.dropFirst().map { model.tree!.name($0) }
        await waitFor { model.tree?.node(atPath: serverSide) != nil && !model.isRefreshing }
        check(model.tree?.node(atPath: serverSide) != nil, "…and is rescanned in the background")
        let after = model.selection.dropFirst().map { model.tree!.name($0) }
        check(browsing.count == 2 && after == browsing && !model.selection.contains(where: model.tree!.isRemoved),
              "the rescan keeps the selection where it was: \(after)")
        check(model.contentsAsOf.map { Date().timeIntervalSince($0) < 30 } == true, "…which updates its \"as of\" time")
        await model.closeScan()

        // The recent list keeps 10 folders; one that drops off takes its saved scan along. Drives
        // don't take slots. (In a scratch store: real saved scans are never touched.)
        let store = fm.temporaryDirectory.appendingPathComponent("hoardscope-store-\(UUID().uuidString)")
        try? fm.createDirectory(at: store, withIntermediateDirectories: true)
        let outerStore = ScanStore.directoryOverride
        ScanStore.directoryOverride = store
        var folders: [ScanTarget] = []
        for i in 0 ..< 11 {
            let dir = root.appendingPathComponent("recent-\(i)")
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            fm.createFile(atPath: ScanStore.url(forRoot: ScanStore.canonical(dir.path)).path, contents: Data())
            let target = ScanTarget.folder(dir)
            folders.append(target)
            RecentScans.record(target)
        }
        func savedScanExists(_ t: ScanTarget) -> Bool {
            fm.fileExists(atPath: ScanStore.url(forRoot: ScanStore.canonical(t.path)).path)
        }
        check(RecentScans.load().count == RecentScans.limit && !savedScanExists(folders[0]) && savedScanExists(folders[10]),
              "the 11th recent folder evicts the oldest and deletes its saved scan")
        RecentScans.record(ScanTarget(name: "drive", path: root.path, systemImage: "internaldrive", isPinned: true))
        check(RecentScans.load().first?.path == folders[10].path && savedScanExists(folders[1]),
              "drives don't take recent slots")
        ScanStore.directoryOverride = outerStore
        try? fm.removeItem(at: store)

        // Recent folders: what was opened is listed, and opening a chosen folder again (as
        // Choose Folder… does) uses its saved scan instead of rescanning.
        let folder = ScanTarget.folder(root)
        check(RecentScans.load().first?.path == folder.path || RecentScans.load().contains { $0.path == rootPath },
              "opened folders are remembered")
        check(RecentScans.targets(excluding: []).contains { ScanStore.canonical($0.path) == rootPath },
              "…and offered on the start screen")
        model.open(folder)
        await waitFor { model.phase == .ready }
        check(model.loadedFromCache, "opening a chosen folder again uses its saved scan")
        await model.closeScan()
        RecentScans.forget(folder.path)
        RecentScans.forget(rootPath)
        check(!RecentScans.load().contains { ScanStore.canonical($0.path) == rootPath } && !fm.fileExists(atPath: cacheURL.path),
              "forgetting a folder drops it and deletes its saved scan")

        trashed.forEach { try? fm.removeItem(at: $0) }
        check(!trashed.isEmpty && trashed.allSatisfy { !fm.fileExists(atPath: $0.path) }, "test items removed from the Trash again")

        let skippedNote = skipped > 0 ? " (\(skipped) skipped)" : ""
        print(failures == 0 ? "PASS\(skippedNote)" : "FAIL (\(failures))\(skippedNote)")
        return failures == 0
    }
}
