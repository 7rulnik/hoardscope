import DiskScan
import SwiftUI

struct ContentView: View {
    @Bindable var model: ScanModel
    @State private var showLargest = true
    @State private var targets = ScanTarget.available()

    var body: some View {
        content
            .background(HideTitlebarSeparator())
            .navigationTitle(model.target?.name ?? "Hoardscope")
            .navigationSubtitle(subtitle)
            .toolbar { toolbar }
            .searchable(text: $model.searchText, placement: .toolbar,
                        prompt: model.showRegenerable ? "Filter by name" : "Search names")
            .inspector(isPresented: inspectorShown) {
                LargestFilesView(model: model)
                    .inspectorColumnWidth(min: 260, ideal: 340, max: 520)
            }
            .alert("Delete immediately?", isPresented: Binding(
                get: { model.pendingDelete != nil }, set: { if !$0 { model.cancelPendingDelete() } }
            ), presenting: model.pendingDelete) { request in
                Button("Delete", role: .destructive) { model.deleteImmediately(request) }
                Button("Cancel", role: .cancel) {}
            } message: { request in
                Text("\(ListFormatter.localizedString(byJoining: request.names.map { "“\($0)”" })) can’t be moved "
                    + "to the Trash on this volume. Delete permanently? This can’t be undone.")
            }
            .alert("Couldn’t move to Trash", isPresented: Binding(
                get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } }
            )) {
                Button("OK") {}
            } message: {
                Text(model.errorMessage ?? "")
            }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .idle:
            StartView(model: model, targets: targets)
        case .scanning:
            ScanningView(model: model)
        case .loading:
            VStack(spacing: 12) {
                ProgressView().controlSize(.large)
                Text("Opening saved scan of \(model.target?.name ?? "")…").font(.title3.weight(.semibold))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            ContentUnavailableView {
                Label("Scan failed", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again") { model.rescan() }
                Button("Choose Another Folder…") { model.chooseFolderAndScan() }
            }
        case .ready:
            VStack(spacing: 0) {
                if let tree = model.tree, !tree.stats.unreadable.isEmpty, !model.hasFullDiskAccess {
                    FullDiskAccessNotice(unreadable: tree.stats.unreadable.count)
                    Divider()
                }
                if model.showRegenerable {
                    RegenerableHeader(model: model)
                    Divider()
                }
                if !model.isFiltering {
                    ColumnBrowser(model: model, revision: model.revision, selection: model.selection,
                                  multiSelection: model.multiSelection,
                                  highlight: model.highlightLargest, sortOrder: model.sortOrder,
                                  filterRevision: model.regenerableRevision,
                                  showsHiddenSpace: model.hiddenSpace != nil && !model.showRegenerable)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    SearchResultsView(model: model)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                Divider()
                StatusBar(model: model)
            }
        }
    }

    private var inspectorShown: Binding<Bool> {
        Binding(get: { showLargest && model.phase == .ready }, set: { showLargest = $0 })
    }

    private var subtitle: String {
        guard model.phase == .ready, let tree = model.tree else { return "" }
        _ = model.revision
        let status: String
        if model.target?.isNetwork == true {
            // Can't be watched: say how current it is instead of claiming "up to date".
            let asOf = model.contentsAsOf.map { $0.formatted(date: .omitted, time: .shortened) } ?? "?"
            status = model.isRevalidating ? "network share · rescanning…" : "network share · as of \(asOf)"
        } else {
            // Live updates are routine and take milliseconds: they don't change the text (it would
            // flicker every couple of seconds on a busy disk). Only the one-time catch-up shows.
            status = model.isCatchingUp ? "catching up on changes…"
                : model.loadedFromCache ? "opened from saved scan · up to date"
                : "scanned in \(Format.duration(tree.stats.duration)) · up to date"
        }
        return "\(Format.bytes(tree.size(tree.root))) · \(tree.itemCount(tree.root).formatted()) files · \(status)"
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Menu {
                ForEach(targets) { target in
                    Button { model.open(target) } label: { Label(target.name, systemImage: target.systemImage) }
                }
                let recents = RecentScans.targets(excluding: targets)
                if !recents.isEmpty {
                    Section("Recent Folders") {
                        ForEach(recents) { target in
                            Button { model.open(target) } label: { Label(target.name, systemImage: target.systemImage) }
                        }
                    }
                }
                Divider()
                Button("Choose Folder…") { model.chooseFolderAndScan() }
            } label: {
                Label("Scan", systemImage: "internaldrive")
            }
            .help("Choose what to scan")
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Picker("Sort", selection: $model.sortOrder) {
                Label("By Size", systemImage: "chart.bar.xaxis").tag(SortOrder.size)
                Label("By Name", systemImage: "textformat").tag(SortOrder.name)
            }
            .pickerStyle(.segmented)
            .help("Sort columns by size or by name")
            Toggle(isOn: $model.showRegenerable) {
                Label("Regenerable", systemImage: "arrow.triangle.2.circlepath")
            }
            .help("Show only folders their tools recreate: node_modules, build output, caches")
            .disabled(model.phase != .ready)
            Button { model.rescan() } label: { Label("Rescan", systemImage: "arrow.clockwise") }
                .help("Scan again from scratch (the tree already follows changes on disk)")
                .disabled(model.target == nil || model.phase == .scanning)
            Toggle(isOn: $model.highlightLargest) { Label("Highlight Largest", systemImage: "flame") }
                .help("Tint the \(ScanModel.hotFileCount) largest files and flag the folders that contain them")
            Button { model.moveSelectionToTrash() } label: { Label("Move to Trash", systemImage: "trash") }
                .help("Move the selected items to the Trash (⌘⌫)")
                .disabled(model.selectedNodes.isEmpty)
            Button { showLargest.toggle() } label: { Label("Largest Files", systemImage: "sidebar.right") }
                .help("Show or hide the largest files")
                .disabled(model.phase != .ready)
        }
    }
}

/// Turns off the window's title-bar separator. AppKit lays it out 28 pt from the top, the height of
/// a title bar without a toolbar, so it draws a hairline straight through the toolbar's controls
/// (traffic lights, title, search field), whatever the separator or toolbar style. The toolbar has
/// its own background, so the window doesn't need the separator.
private struct HideTitlebarSeparator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { WindowHook() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class WindowHook: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.titlebarSeparatorStyle = .none
        }
    }
}

// MARK: - Start

struct StartView: View {
    let model: ScanModel
    let targets: [ScanTarget]
    @State private var recents: [ScanTarget] = []
    /// Recent folders shown here; the Scan menu lists them all.
    static let shownRecents = 6

    var body: some View {
        // Scrolls when the window is too short (small screens, the 480 pt minimum); otherwise the
        // content sits centered as before.
        GeometryReader { proxy in
            ScrollView {
                content
                    .padding(32)
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .onAppear { recents = RecentScans.targets(excluding: targets) }
    }

    private var content: some View {
        VStack(spacing: 18) {
            VStack(spacing: 4) {
                Text("What should Hoardscope look at?")
                    .font(.title2.weight(.semibold))
                Text("One scan, then browse instantly — sizes are kept in memory.")
                    .foregroundStyle(.secondary)
            }
            // Drives and recent folders side by side when the window is wide enough (it usually is);
            // stacked otherwise.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 24) {
                    drives.frame(width: 340)
                    if !recents.isEmpty { recentFolders.frame(width: 340) }
                }
                VStack(spacing: 14) {
                    drives
                    if !recents.isEmpty { recentFolders }
                }
                .frame(maxWidth: 380)
            }
            Button("Choose Folder…") { model.chooseFolderAndScan() }
            if !model.hasFullDiskAccess {
                FullDiskAccessNotice(unreadable: nil)
                    .frame(maxWidth: 480)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private var drives: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("Drives")
            ForEach(targets) { target in
                Button { model.open(target) } label: { TargetRow(target: target) }
                    .buttonStyle(.plain)
            }
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.leading, 2)
    }

    /// One-line rows in one box, so even a full list stays short.
    private var recentFolders: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("Recent Folders")
            VStack(spacing: 0) {
                ForEach(Array(recents.prefix(Self.shownRecents).enumerated()), id: \.element.id) { index, target in
                    if index > 0 { Divider().padding(.leading, 34) }
                    Button { model.open(target) } label: { RecentRow(target: target) }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("Remove from Recents and Delete Saved Scan") {
                                RecentScans.forget(target.path)
                                recents = RecentScans.targets(excluding: targets)
                            }
                        }
                }
            }
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
            if recents.count > Self.shownRecents {
                Text("\(recents.count - Self.shownRecents) more in the Scan menu")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct RecentRow: View {
    let target: ScanTarget

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: target.systemImage)
                .foregroundStyle(.secondary)
                .frame(width: 16)
            Text(target.name)
                .lineLimit(1)
                .layoutPriority(1)
            Text((target.path as NSString).abbreviatingWithTildeInPath)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 6)
            if let saved = ScanStore.savedDate(forTarget: target.path) {
                Text(saved.formatted(.relative(presentation: .named, unitsStyle: .abbreviated)))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .help(target.path)
    }
}

private struct TargetRow: View {
    let target: ScanTarget

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: target.systemImage)
                .font(.title2)
                .frame(width: 30)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(target.name).font(.headline)
                if let used = target.usedBytes, let total = target.totalBytes {
                    // A share reports its server volume's space, which may hold more than this share.
                    Text("\(Format.bytes(used)) of \(Format.bytes(total)) used\(target.isNetwork ? " on the server" : "")")
                        .font(.caption).foregroundStyle(.secondary)
                    ProgressView(value: Double(used), total: Double(max(total, 1)))
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                } else {
                    Text((target.path as NSString).abbreviatingWithTildeInPath)
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let saved = ScanStore.savedDate(forTarget: target.path) {
                    Text("Saved \(saved.formatted(.relative(presentation: .named))) · opens instantly"
                        + (target.isNetwork ? ", then rescans" : ""))
                        .font(.caption)
                        .foregroundStyle(.tint)
                }
            }
            Spacer()
            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
        }
        .padding(12)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
        .contentShape(RoundedRectangle(cornerRadius: 10))
    }
}

struct FullDiskAccessNotice: View {
    /// Number of unreadable entries from a finished scan, or nil before scanning.
    let unreadable: Int?

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "lock.shield")
                .font(.title3)
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 4) {
                Text(unreadable.map { "\($0.formatted()) folders couldn’t be read" } ?? "Full Disk Access is off")
                    .font(.headline)
                // No fixedSize here: sized for a narrow width, the wrapped text grew thousands of
                // points tall and became the window content's minimum height, pushing the rest
                // (status bar included) out of the window.
                Text("macOS hides parts of Library (Mail, Messages, Safari, other apps’ data) unless Hoardscope has Full Disk Access, so totals can be incomplete. Grant it in Privacy & Security, then rescan.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("Open Privacy Settings…") { Privacy.openFullDiskAccessSettings() }
        }
        .padding(12)
        .background(.orange.opacity(0.08))
    }
}

// MARK: - Scanning

struct ScanningView: View {
    let model: ScanModel

    var body: some View {
        VStack(spacing: 16) {
            if let fraction = model.estimatedFraction {
                ProgressView(value: fraction).frame(width: 340)
            } else {
                ProgressView().controlSize(.large)
            }
            Text("Scanning \(model.target?.name ?? "")…")
                .font(.title3.weight(.semibold))
            TimelineView(.periodic(from: .now, by: 0.2)) { context in
                let elapsed = model.scanStarted.map { ContinuousClock.now - $0 } ?? .zero
                Text("\(model.scannedEntries.formatted()) items · \(Format.bytes(model.scannedBytes)) · \(Format.duration(elapsed))")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Button("Cancel") { model.cancelScan() }
                .keyboardShortcut(.cancelAction)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Space the scan can't see

/// The last row of the root column on a drive scan: used space the scan found no files for
/// (the other volumes sharing the disk, snapshots, unreadable folders). Click for the breakdown.
struct HiddenSpaceRow: View {
    let model: ScanModel
    @State private var showDetails = false
    /// The row and the divider above it; the column gives the footer exactly this height.
    static let height: CGFloat = 29

    var body: some View {
        if let space = model.hiddenSpace, !model.showRegenerable {
            VStack(spacing: 0) {
                Divider()
                Button { showDetails.toggle() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "eye.slash").frame(width: 16)
                        Text("Not visible to the scan").lineLimit(1)
                        Spacer(minLength: 4)
                        Text(Format.bytes(space.bytes)).font(.system(size: 12).monospacedDigit())
                        Image(systemName: "info.circle").font(.system(size: 11)).foregroundStyle(.tertiary)
                    }
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .frame(height: Self.height - 1)
                    .background(alignment: .leading) {
                        // The share of the used space, like the size bars of the rows above.
                        GeometryReader { proxy in
                            RoundedRectangle(cornerRadius: 3)
                                .fill(Color.primary.opacity(0.06))
                                .frame(width: max(0, (proxy.size.width - 4) * CGFloat(space.bytes) / CGFloat(max(1, space.usedBytes))))
                                .padding(2)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Used space the scan found no files for. Click for details.")
                .popover(isPresented: $showDetails, arrowEdge: .trailing) {
                    HiddenSpaceDetails(space: space, driveName: model.target?.name ?? "This drive",
                                       unreadable: model.hasFullDiskAccess ? 0 : model.tree?.stats.unreadable.count ?? 0)
                }
            }
        }
    }
}

private struct HiddenSpaceDetails: View {
    let space: HiddenSpace
    let driveName: String
    let unreadable: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Not visible to the scan").font(.headline)
                    Spacer()
                    Text(Format.bytes(space.bytes)).font(.headline.monospacedDigit())
                }
                Text("\(driveName) has \(Format.bytes(space.usedBytes)) used; the scan found \(Format.bytes(space.scannedBytes)) in its files.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            ForEach(space.parts) { part in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: symbol(part.kind)).foregroundStyle(.secondary).frame(width: 16)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(part.title)
                            Spacer(minLength: 12)
                            Text(Format.bytes(part.bytes)).monospacedDigit()
                        }
                        Text(part.detail)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if let purgeable = space.purgeableBytes, purgeable >= HiddenSpace.threshold || unreadable > 0 {
                Divider()
            }
            if let purgeable = space.purgeableBytes, purgeable >= HiddenSpace.threshold {
                Text("\(Format.bytes(purgeable)) of the used space is purgeable: macOS frees it by itself when space runs low (snapshots, caches, downloaded iCloud files). Some of it is in scanned files.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if unreadable > 0 {
                Label("The scan couldn’t read \(unreadable.formatted()) folders. With Full Disk Access and a rescan, they move out of this total.",
                      systemImage: "lock")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(width: 400)
    }

    private func symbol(_ kind: HiddenSpace.Part.Kind) -> String {
        switch kind {
        case .volume: "internaldrive"
        case .remainder: "questionmark.folder"
        case .server: "server.rack"
        }
    }
}

// MARK: - Status bar

struct StatusBar: View {
    let model: ScanModel

    var body: some View {
        HStack(spacing: 8) {
            if let tree = model.tree, model.multiSelection.count > 1 {
                let _ = model.revision
                Image(systemName: "square.stack.3d.up").foregroundStyle(.secondary)
                Text("\(model.multiSelection.count.formatted()) items selected")
                Spacer(minLength: 16)
                Text(multiDetails(tree, model.multiSelection))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else if let tree = model.tree {
                let _ = model.revision
                let id = model.selectedNode ?? tree.root
                Image(nsImage: Icons.icon(for: tree.name(id), kind: tree.kind(id)))
                Text(model.displayPath(id))
                    .lineLimit(1)
                    .truncationMode(.head)
                    .textSelection(.enabled)
                if let mark = Icons.mark(tree, id) {
                    Label(mark.title, systemImage: mark.symbol)
                        .foregroundStyle(Color(nsColor: mark.color))
                        .lineLimit(1)
                        .help(mark.detail)
                        .layoutPriority(1)
                }
                Spacer(minLength: 16)
                Text(details(tree, id))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                ReclaimableLabel(model: model, id: id)
            }
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private func details(_ tree: FileTree, _ id: NodeID) -> String {
        var parts = ["\(Format.bytes(tree.size(id))) on disk"]
        if let regenerable = model.regenerable?.bytes[id], regenerable != tree.size(id) {
            parts.append("\(Format.bytes(regenerable)) regenerable")
        }
        if tree.logicalSize(id) != tree.size(id) { parts.append("\(Format.bytes(tree.logicalSize(id))) logical") }
        if tree.isDirectory(id) { parts.append("\(tree.itemCount(id).formatted()) files") }
        return parts.joined(separator: " · ")
    }

    /// Totals for several items. Search results never nest (nested matches are folded), and items
    /// picked in a column are siblings, so plain sums don't count anything twice.
    private func multiDetails(_ tree: FileTree, _ ids: [NodeID]) -> String {
        let live = ids.filter { !tree.isRemoved($0) }
        let bytes = live.reduce(UInt64(0)) { $0 + tree.size($1) }
        let files = live.reduce(0) { $0 + (tree.isDirectory($1) ? tree.itemCount($1) : 1) }
        return "\(Format.bytes(bytes)) on disk · \(files.formatted()) files"
    }
}

/// "Frees ≈ X" for the selected item, calculated on request.
private struct ReclaimableLabel: View {
    let model: ScanModel
    let id: NodeID

    static let explanation = "How much space deleting this would give back. Blocks shared with other files "
        + "are not counted; copies of the same data (APFS clones, hard links) count once when every copy "
        + "is inside, and not at all otherwise. Blocks still held by local Time Machine snapshots come "
        + "back only when those snapshots expire."

    var body: some View {
        switch model.reclaimable[id] {
        case nil:
            Button("What would deleting free?") { model.calculateReclaimable(id) }
                .buttonStyle(.link)
                .help(Self.explanation)
        case .calculating:
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini)
                Text("Calculating…").foregroundStyle(.secondary)
            }
        case .done(let bytes, _):
            Text("· frees ≈ \(Format.bytes(bytes))")
                .monospacedDigit()
                .fontWeight(.medium)
                .help(Self.explanation)
        case .failed(let message):
            Text("· couldn’t calculate").foregroundStyle(.secondary).help(message)
        }
    }
}

// MARK: - Search results

/// Name matches across the whole scan, largest first (or by name), with nested matches folded
/// into the folder that contains them.
struct SearchResultsView: View {
    let model: ScanModel

    struct Row: Identifiable {
        let id: NodeID
        let name: String
        let size: UInt64
        let location: String
        let icon: NSImage?
        let tint: NSColor?
    }

    var body: some View {
        let _ = model.revision
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if let r = model.searchResult {
                    Text(summary(r)).monospacedDigit()
                }
                ProgressView().controlSize(.mini).opacity(model.isSearching ? 1 : 0)
                Spacer()
                Text("Return or double-click: show in columns").foregroundStyle(.tertiary)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .frame(height: 30)
            Divider()
            // AppKit underneath, like the columns: SwiftUI's Table trips an NSTableView
            // reentrancy warning when it fills hundreds of rows.
            SearchResultsTable(model: model, rows: rows, selected: model.selectedNodes)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if let r = model.searchResult, r.totalMatches == 0 {
                    if model.showRegenerable && r.query.isEmpty {
                        ContentUnavailableView("No regenerable folders", systemImage: "checkmark.circle",
                                               description: Text("Nothing here that tools recreate on their own."))
                    } else {
                        ContentUnavailableView.search(text: r.query)
                    }
                }
            }
        }
    }

    private func summary(_ r: SearchResult) -> String {
        let noun = model.showRegenerable ? (r.totalMatches == 1 ? "folder" : "folders") : (r.totalMatches == 1 ? "match" : "matches")
        var s = "\(r.totalMatches.formatted()) \(noun) · \(Format.bytes(r.totalBytes))"
        if r.nestedMatches > 0 { s += " · \(r.nestedMatches.formatted()) more inside them" }
        if r.totalMatches > r.matches.count { s += " · showing the largest \(r.matches.count)" }
        return s
    }

    private var rows: [Row] {
        guard let tree = model.tree, let result = model.searchResult else { return [] }
        let rootPath = tree.path(tree.root)
        var rows = result.matches.filter(tree.contains).map { id -> Row in
            let mark = Icons.mark(tree, id)
            let parentPath = tree.parent(id).map(tree.path) ?? ""
            let location = parentPath == rootPath ? "" : String(parentPath.dropFirst(rootPath.count + 1))
            return Row(id: id, name: tree.name(id), size: tree.size(id), location: location,
                       icon: mark.flatMap { Icons.symbol(named: $0.symbol) } ?? Icons.icon(for: tree.name(id), kind: tree.kind(id)),
                       tint: mark?.color)
        }
        if model.sortOrder == .name {
            rows.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        return rows
    }
}

/// Total of what tools can recreate, and one chip per kind of folder to narrow the list.
private struct RegenerableHeader: View {
    let model: ScanModel

    var body: some View {
        let groups = model.regenerableOverview
        let total = groups.reduce(UInt64(0)) { $0 + $1.bytes }
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.secondary)
                if groups.isEmpty, model.regenerable == nil {
                    Text("Finding folders their tools can recreate…").font(.headline)
                    ProgressView().controlSize(.mini)
                } else {
                    Text("\(Format.bytes(total)) in folders their tools can recreate").font(.headline)
                    Text("— showing only those and the folders leading to them").foregroundStyle(.secondary)
                }
                Spacer()
                if model.regenerableGroup != nil {
                    Button("Show All") { model.regenerableGroup = nil }.buttonStyle(.link)
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(groups, id: \.folder) { group in
                        let selected = model.regenerableGroup == group.folder
                        let tint = Color(nsColor: Icons.color(for: group.folder))
                        Button {
                            model.regenerableGroup = selected ? nil : group.folder
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: Icons.symbolName(for: group.folder)).foregroundStyle(tint)
                                Text(group.folder.title)
                                Text(Format.bytes(group.bytes)).foregroundStyle(.secondary).monospacedDigit()
                            }
                            .font(.callout)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(selected ? tint.opacity(0.22) : Color.secondary.opacity(0.1), in: Capsule())
                            .overlay(Capsule().strokeBorder(selected ? tint : .clear, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .help("\(group.count.formatted()) folders. \(group.folder.regenerate)")
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}

// MARK: - Largest files

struct LargestFilesView: View {
    let model: ScanModel

    var body: some View {
        let _ = model.revision
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Largest Files").font(.headline)
                if let scope = model.largestScope {
                    Text("in \(model.displayName(scope))")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            Divider()
            List(model.largestFiles, id: \.self, selection: Binding(
                get: { model.selectedNode }, set: { if let id = $0 { model.reveal(id) } }
            )) { id in
                LargestFileRow(model: model, id: id)
                    .contextMenu {
                        Button("Reveal in Finder") { model.revealInFinder(id) }
                        Button("Copy Path") { model.copyPath(id) }
                        Divider()
                        Button("Move to Trash") { model.moveToTrash([id]) }
                    }
            }
            .listStyle(.inset)
            .overlay {
                if model.largestFiles.isEmpty {
                    Text("No files here").foregroundStyle(.secondary)
                }
            }
        }
    }
}

private struct LargestFileRow: View {
    let model: ScanModel
    let id: NodeID

    var body: some View {
        // The list can re-render a row from the previous scan while switching to a new one; its ID
        // means nothing in the new tree (reading it crashed with an index out of range).
        if let tree = model.tree, tree.contains(id) {
            HStack(spacing: 8) {
                Image(nsImage: Icons.icon(for: tree.name(id), kind: tree.kind(id)))
                VStack(alignment: .leading, spacing: 1) {
                    Text(tree.name(id))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(location(tree))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                Spacer(minLength: 8)
                Text(Format.bytes(tree.size(id)))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
        }
    }

    /// Folder of the file, relative to the list's scope.
    private func location(_ tree: FileTree) -> String {
        guard let parent = tree.parent(id) else { return "" }
        let scope = model.largestScope ?? tree.root
        if parent == scope { return "here" }
        let scopePath = tree.path(scope), parentPath = tree.path(parent)
        return parentPath.hasPrefix(scopePath + "/") ? String(parentPath.dropFirst(scopePath.count + 1)) : model.displayPath(parent)
    }
}
