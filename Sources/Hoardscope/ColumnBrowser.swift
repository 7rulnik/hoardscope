import AppKit
import DiskScan
import SwiftUI

/// Miller-column browser over a `FileTree`, OmniDiskSweeper / Finder style.
/// AppKit underneath: view-based `NSTableView`s only build rows that are on screen,
/// so folders with hundreds of thousands of entries stay instant.
struct ColumnBrowser: NSViewControllerRepresentable {
    let model: ScanModel
    // Passed explicitly so SwiftUI calls `update` whenever one of them changes.
    let revision: Int
    let selection: [NodeID]
    let multiSelection: [NodeID]
    let highlight: Bool
    let sortOrder: SortOrder
    /// Changes when the regenerable view is switched on, off, or recomputed.
    let filterRevision: Int
    /// The root column's "not visible to the scan" row is shown.
    let showsHiddenSpace: Bool

    func makeNSViewController(context: Context) -> ColumnBrowserController {
        ColumnBrowserController(model: model)
    }

    func updateNSViewController(_ controller: ColumnBrowserController, context: Context) {
        controller.sync(revision: revision, selection: selection, multiSelection: multiSelection, highlight: highlight,
                        sortOrder: sortOrder, filterRevision: filterRevision)
    }

    /// Fill whatever space SwiftUI offers; the Auto Layout fitting size of a scroll view is ~0.
    func sizeThatFits(_ proposal: ProposedViewSize, nsViewController: ColumnBrowserController,
                      context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 600, height: proposal.height ?? 400)
    }
}

final class ColumnBrowserController: NSViewController {
    static let columnWidth: CGFloat = 300

    let model: ScanModel
    private let scrollView = NSScrollView()
    private let document = FlippedView()
    private var columns: [BrowserColumn] = []
    private var revision = -1
    private(set) var sortOrder = SortOrder.size
    private var filterRevision = -1
    private var laidOutWidth: CGFloat = 0
    private(set) var highlight = true

    init(model: ScanModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        scrollView.hasHorizontalScroller = true
        scrollView.hasVerticalScroller = false
        scrollView.verticalScrollElasticity = .none
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.documentView = document
        view = scrollView
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        layoutColumns()
        // When the browser narrows (window resize, inspector opening), keep the deepest column in view.
        if scrollView.frame.width != laidOutWidth {
            laidOutWidth = scrollView.frame.width
            scrollToLastColumn()
        }
    }

    private func scrollToLastColumn() {
        if let last = columns.last { document.scrollToVisible(last.container.frame) }
    }

    /// Fixed-width, full-height columns side by side; plain frames are simpler than constraints here.
    private func layoutColumns() {
        let width = Self.columnWidth, height = scrollView.contentSize.height
        document.frame = NSRect(x: 0, y: 0, width: CGFloat(columns.count) * width, height: height)
        for (i, column) in columns.enumerated() {
            column.container.frame = NSRect(x: CGFloat(i) * width, y: 0, width: width, height: height)
        }
    }

    /// Brings the columns in line with the model: column *i* lists the *i*-th folder of the selection
    /// path; a multi-selection is shown in the last column.
    func sync(revision newRevision: Int, selection: [NodeID], multiSelection: [NodeID], highlight newHighlight: Bool,
              sortOrder newOrder: SortOrder, filterRevision newFilter: Int) {
        guard let tree = model.tree else {
            columns.forEach { $0.container.removeFromSuperview() }
            columns = []
            return
        }
        let treeOrHighlightChanged = newRevision != revision || newHighlight != highlight
        let orderChanged = newOrder != sortOrder || newFilter != filterRevision
        revision = newRevision
        highlight = newHighlight
        sortOrder = newOrder
        filterRevision = newFilter

        let folders = selection.filter(tree.isDirectory)  // only the last element can be a file
        let hadColumns = columns.count
        for (i, folder) in folders.enumerated() {
            if i == columns.count {
                let column = BrowserColumn(index: i, controller: self)
                columns.append(column)
                document.addSubview(column.container)
                column.show(folder, in: tree)
            } else if columns[i].folder != folder || orderChanged {
                columns[i].show(folder, in: tree)
            } else if treeOrHighlightChanged {
                columns[i].update(in: tree)
            }
            columns[i].setSelected(i + 1 < selection.count ? [selection[i + 1]]
                                   : i == folders.count - 1 ? multiSelection : [])
        }
        while columns.count > folders.count { columns.removeLast().container.removeFromSuperview() }
        columns.first?.setFooterShown(model.hiddenSpace != nil && !model.showRegenerable)

        if columns.count != hadColumns {
            layoutColumns()
            scrollToLastColumn()
        }
    }

    // MARK: Events from columns

    func column(_ column: BrowserColumn, selectedRows rows: IndexSet) {
        let base = Array(model.selection.prefix(column.index + 1))
        model.select(rows.compactMap(column.child(at:)), in: base)
    }

    /// → / double-click: step into the selected folder.
    func moveRight(from column: BrowserColumn) {
        sync(revision: model.revision, selection: model.selection, multiSelection: model.multiSelection,
             highlight: model.highlightLargest, sortOrder: model.sortOrder, filterRevision: model.regenerableRevision)
        let next = column.index + 1
        guard next < columns.count, columns[next].rowCount > 0 else { return }
        view.window?.makeFirstResponder(columns[next].tableView)
        if columns[next].tableView.selectedRow < 0 {
            columns[next].tableView.selectRowIndexes([0], byExtendingSelection: false)
        }
    }

    /// ←: back to the parent column, keeping the folder selected there.
    func moveLeft(from column: BrowserColumn) {
        guard column.index > 0 else { return }
        model.select(Array(model.selection.prefix(column.index + 1)))
        view.window?.makeFirstResponder(columns[column.index - 1].tableView)
    }
}

// MARK: - One column

@MainActor
final class BrowserColumn: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    let index: Int
    let container = NSView()
    let tableView = ColumnTableView()
    private(set) var folder: NodeID?
    private var tree: FileTree?
    /// The rows, in display order: the tree's size order, or sorted by name.
    private var rowIDs: [NodeID] = []
    /// The rows selected in this column, to tell a new selection from a refresh of the same one.
    private var selectedIDs: [NodeID] = []
    /// Pruned to regenerable space (the regenerable view is on and this folder isn't inside a
    /// regenerable folder, where everything counts and is shown).
    private var pruned: RegenerableIndex?
    private var folderSize: UInt64 = 0
    private var isSyncing = false
    private unowned let controller: ColumnBrowserController
    private var footerHeight: NSLayoutConstraint!

    /// Shows or hides the root column's "not visible to the scan" row.
    func setFooterShown(_ shown: Bool) {
        let height = shown ? HiddenSpaceRow.height : 0
        if footerHeight.constant != height { footerHeight.constant = height }
    }

    var rowCount: Int { rowIDs.count }
    func child(at row: Int) -> NodeID? { row >= 0 && row < rowIDs.count ? rowIDs[row] : nil }

    init(index: Int, controller: ColumnBrowserController) {
        self.index = index
        self.controller = controller
        super.init()

        let column = NSTableColumn(identifier: .init("name"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.rowHeight = 24
        tableView.style = .plain
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.backgroundColor = .clear
        tableView.allowsMultipleSelection = true  // ⌘- and ⇧-click, ⇧-arrows: several items to trash at once
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(doubleClicked)
        tableView.menu = NSMenu()
        tableView.menu?.delegate = self
        tableView.onLeft = { [unowned self] in controller.moveLeft(from: self) }
        tableView.onRight = { [unowned self] in controller.moveRight(from: self) }
        tableView.onSpace = { [unowned controller] in controller.model.toggleQuickLook() }

        let scroll = ColumnScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.horizontalScrollElasticity = .none
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false

        // The root column ends with the space the scan can't see (drive scans only; zero height
        // otherwise). The column sets its height: a hosting view that sizes itself inside this
        // layout sends AppKit into an endless constraint-update loop.
        let footer: NSView
        if index == 0 {
            let hosting = NSHostingView(rootView: HiddenSpaceRow(model: controller.model))
            hosting.sizingOptions = []
            footer = hosting
        } else {
            footer = NSView()
        }
        footer.translatesAutoresizingMaskIntoConstraints = false
        footerHeight = footer.heightAnchor.constraint(equalToConstant: 0)
        footerHeight.isActive = true

        container.addSubview(scroll)
        container.addSubview(footer)
        container.addSubview(divider)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.topAnchor.constraint(equalTo: container.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: footer.topAnchor),
            scroll.trailingAnchor.constraint(equalTo: divider.leadingAnchor),
            footer.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: divider.leadingAnchor),
            footer.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            divider.topAnchor.constraint(equalTo: container.topAnchor),
            divider.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            divider.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1),
        ])
    }

    func show(_ folder: NodeID, in tree: FileTree) {
        let otherFolder = folder != self.folder
        self.folder = folder
        self.tree = tree
        pruned = Self.pruning(folder, in: tree, model: controller.model)
        rowIDs = Self.rows(of: folder, in: tree, order: controller.sortOrder, pruned: pruned)
        folderSize = pruned?.bytes[folder] ?? tree.size(folder)
        isSyncing = true
        tableView.reloadData()
        isSyncing = false
        if otherFolder {
            // A column reused for another folder starts at the top, not at the old one's offset.
            selectedIDs = []
            tableView.scroll(.zero)
        }
    }

    /// The tree changed somewhere. If this column still lists the same children in the same order
    /// (the common case — most changes happen elsewhere), only refresh the cells on screen; a full
    /// `reloadData` makes the table build every visible row from scratch.
    func update(in tree: FileTree) {
        guard let folder else { return }
        let fresh = tree.children(folder)
        let unchanged: Bool
        if let pruned {
            unchanged = Self.rows(of: folder, in: tree, order: controller.sortOrder, pruned: pruned) == rowIDs
        } else {
            switch controller.sortOrder {
            case .size: unchanged = fresh.count == rowIDs.count && fresh.elementsEqual(rowIDs)
            // Name order only changes when entries come or go (a node's name never changes).
            case .name: unchanged = fresh.count == rowIDs.count && Set(fresh) == Set(rowIDs)
            }
        }
        guard unchanged else { return show(folder, in: tree) }
        folderSize = pruned?.bytes[folder] ?? tree.size(folder)
        tableView.enumerateAvailableRowViews { rowView, row in
            if let cell = rowView.view(atColumn: 0) as? RowView { configure(cell, row: row) }
        }
    }

    /// Finder-like name order: case-insensitive, numbers compared by value ("file2" before "file10").
    static func rows(of folder: NodeID, in tree: FileTree, order: SortOrder, pruned: RegenerableIndex?) -> [NodeID] {
        let children = tree.children(folder)
        if let pruned {
            // Only what leads to regenerable space, ordered by the regenerable bytes it holds.
            let kept = children.filter(pruned.leadsToRegenerable)
            switch order {
            case .size:
                return kept.enumerated()
                    .sorted { (pruned.bytes[$0.element] ?? 0, -$0.offset) > (pruned.bytes[$1.element] ?? 0, -$1.offset) }
                    .map(\.element)
            case .name:
                return kept.sorted { tree.name($0).localizedStandardCompare(tree.name($1)) == .orderedAscending }
            }
        }
        switch order {
        case .size:
            return Array(children)
        case .name:
            return children.map { ($0, tree.name($0)) }
                .sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }
                .map(\.0)
        }
    }

    /// The index to prune `folder`'s column with, or nil when the regenerable view is off or the
    /// folder is inside (or is) a regenerable folder — then all of its contents count.
    static func pruning(_ folder: NodeID, in tree: FileTree, model: ScanModel) -> RegenerableIndex? {
        guard let index = model.regenerable else { return nil }
        var cur: NodeID? = folder
        while let c = cur {
            if index.roots.contains(c) { return nil }
            cur = tree.parent(c)
        }
        return index
    }

    private func configure(_ cell: RowView, row: Int) {
        guard let tree, let id = child(at: row) else { return }
        let highlight = controller.highlight
        cell.configure(tree: tree, id: id, parentSize: folderSize, displaySize: pruned?.bytes[id],
                       hotFile: highlight && controller.model.hotFiles.contains(id),
                       hotFolder: highlight && controller.model.hotFolders.contains(id))
    }

    func setSelected(_ ids: [NodeID]) {
        isSyncing = true
        defer { isSyncing = false }
        let isNewSelection = ids != selectedIDs
        selectedIDs = ids
        let wanted = Set(ids)
        let rows = IndexSet(rowIDs.indices.filter { wanted.contains(rowIDs[$0]) })
        guard !rows.isEmpty else {
            tableView.deselectAll(nil)
            return
        }
        if tableView.selectedRowIndexes != rows { tableView.selectRowIndexes(rows, byExtendingSelection: false) }
        // Bring a new single selection into view, but don't fight the user's scrolling when a refresh
        // (every couple of seconds on a busy disk) re-applies the same selection. Several items were
        // just clicked, so they are already in view.
        if isNewSelection, rows.count == 1, let row = rows.first { tableView.scrollRowToVisible(row) }
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { rowCount }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard child(at: row) != nil else { return nil }
        let cell = tableView.makeView(withIdentifier: RowView.identifier, owner: nil) as? RowView ?? RowView()
        configure(cell, row: row)
        return cell
    }

    /// Type-to-select: typing a name jumps to it.
    func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
        guard let tree, let id = child(at: row) else { return nil }
        return tree.name(id)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isSyncing else { return }
        controller.column(self, selectedRows: tableView.selectedRowIndexes)
    }

    @objc private func doubleClicked() {
        guard let tree, let id = child(at: tableView.clickedRow) else { return }
        if tree.isDirectory(id) { controller.moveRight(from: self) } else { controller.model.open(id) }
    }

    // MARK: Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let id = child(at: tableView.clickedRow) else { return }
        let model = controller.model
        // Right-clicking one of several selected rows acts on all of them, like Finder.
        let selected = tableView.selectedRowIndexes
        if selected.count > 1, selected.contains(tableView.clickedRow) {
            let ids = selected.compactMap(child(at:))
            menu.addItem(ClosureMenuItem("Reveal \(ids.count) Items in Finder") { model.revealInFinder(ids) })
            menu.addItem(ClosureMenuItem("Copy Paths") { model.copyPaths(ids) })
            menu.addItem(.separator())
            menu.addItem(ClosureMenuItem("Move \(ids.count) Items to Trash") { model.moveToTrash(ids) })
            return
        }
        menu.addItem(ClosureMenuItem("Reveal in Finder") { model.revealInFinder(id) })
        menu.addItem(ClosureMenuItem("Open") { model.open(id) })
        menu.addItem(ClosureMenuItem("Copy Path") { model.copyPath(id) })
        menu.addItem(ClosureMenuItem("Calculate Space Freed by Deleting") {
            model.reveal(id)
            model.calculateReclaimable(id)
        })
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem("Move to Trash") { model.moveToTrash([id]) })
    }
}

/// A column's own scroll view only scrolls vertically. Sideways gestures (trackpad swipes,
/// Shift + mouse wheel) go to the enclosing strip of columns instead; NSScrollView would
/// otherwise swallow them. The axis is decided once per gesture, so momentum stays consistent.
final class ColumnScrollView: NSScrollView {
    private enum Axis { case horizontal, vertical }
    private var gestureAxis: Axis?

    override func scrollWheel(with event: NSEvent) {
        let dx = abs(event.scrollingDeltaX), dy = abs(event.scrollingDeltaY)
        let isGesture = !event.phase.isEmpty || !event.momentumPhase.isEmpty
        if !isGesture {
            gestureAxis = dx > dy ? .horizontal : .vertical       // classic mouse wheel: per event
        } else if event.phase.contains(.mayBegin) || event.phase.contains(.began) {
            gestureAxis = nil
        }
        if gestureAxis == nil, dx != dy {
            gestureAxis = dx > dy ? .horizontal : .vertical       // first event that moves
        }
        if gestureAxis == .horizontal, let strip = superview?.enclosingScrollView {
            strip.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }
}

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

final class ColumnTableView: NSTableView {
    var onLeft: (() -> Void)?
    var onRight: (() -> Void)?
    var onSpace: (() -> Void)?
    var onReturn: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123: onLeft?()   // ←
        case 124: onRight?()  // →
        case 49 where event.modifierFlags.isDisjoint(with: [.command, .control, .option]): onSpace?()  // Space
        case 36 where onReturn != nil, 76 where onReturn != nil: onReturn?()  // Return, Enter
        default: super.keyDown(with: event)
        }
    }
}

final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable) required init(coder: NSCoder) { fatalError() }

    @objc private func run() { handler() }
}

// MARK: - Row

final class RowView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("row")

    private let bar = NSView()
    private let icon = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private let size = NSTextField(labelWithString: "")
    private let badge = NSImageView()
    private let chevron = NSImageView()
    private var fraction: CGFloat = 0
    private var barColor = NSColor.clear
    private var sizeColor = NSColor.secondaryLabelColor

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        imageView = icon
        textField = name

        bar.wantsLayer = true
        bar.layer?.cornerRadius = 3
        name.lineBreakMode = .byTruncatingMiddle
        name.font = .systemFont(ofSize: 13)
        size.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        size.alignment = .right
        chevron.image = Self.chevronImage
        chevron.contentTintColor = .tertiaryLabelColor
        badge.symbolConfiguration = .init(pointSize: 11, weight: .regular)

        addSubview(bar)
        for v in [icon, name, badge, size, chevron] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        size.setContentCompressionResistancePriority(.required, for: .horizontal)
        size.setContentHuggingPriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
            name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            name.centerYAnchor.constraint(equalTo: centerYAnchor),
            badge.leadingAnchor.constraint(greaterThanOrEqualTo: name.trailingAnchor, constant: 4),
            badge.centerYAnchor.constraint(equalTo: centerYAnchor),
            size.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 4),
            size.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevron.leadingAnchor.constraint(equalTo: size.trailingAnchor, constant: 6),
            chevron.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            chevron.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevron.widthAnchor.constraint(equalToConstant: 8),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private static let chevronImage = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
    private static var symbols: [String: NSImage] = [:]
    private static func symbol(_ name: String) -> NSImage? {
        if let cached = symbols[name] { return cached }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        symbols[name] = image
        return image
    }

    /// `displaySize` overrides the node's size (the regenerable bytes in the pruned view).
    func configure(tree: FileTree, id: NodeID, parentSize: UInt64, displaySize: UInt64? = nil, hotFile: Bool, hotFolder: Bool) {
        let bytes = displaySize ?? tree.size(id)
        let isDirectory = tree.isDirectory(id)
        let flags = tree.flags(id)
        name.stringValue = tree.name(id)
        size.stringValue = Format.bytes(bytes)
        let mark = isDirectory ? Icons.mark(tree, id) : nil
        if let mark {
            icon.image = Icons.symbol(named: mark.symbol)
            icon.contentTintColor = mark.color
        } else {
            icon.image = Icons.icon(for: tree.name(id), kind: tree.kind(id))
            icon.contentTintColor = nil
        }
        chevron.isHidden = !isDirectory
        let newFraction = parentSize > 0 ? CGFloat(Double(bytes) / Double(parentSize)) : 0
        if newFraction != fraction {
            fraction = newFraction
            needsLayout = true
        }

        barColor = hotFile ? .systemOrange.withAlphaComponent(0.32) : .labelColor.withAlphaComponent(0.08)
        sizeColor = hotFile ? .systemOrange : .secondaryLabelColor

        let (symbol, tint): (String?, NSColor) =
            if flags.contains(.unreadable) { ("lock.fill", .secondaryLabelColor) }
            else if flags.contains(.dataless) { ("icloud", .secondaryLabelColor) }
            else if flags.contains(.mountPoint) || flags.contains(.firmlink) { ("arrow.turn.up.right", .secondaryLabelColor) }
            else if hotFolder { ("flame.fill", .systemOrange) }
            else { (nil, .clear) }
        badge.image = symbol.flatMap(Self.symbol)
        badge.contentTintColor = tint
        badge.isHidden = symbol == nil
        let tip = flags.contains(.unreadable) ? "Not readable — Full Disk Access is needed"
            : flags.contains(.dataless) ? "In iCloud, not stored on this Mac"
            : flags.contains(.mountPoint) ? "Another volume is mounted here (not scanned)"
            : flags.contains(.firmlink) ? "Firmlink — its contents are counted where they really live"
            : mark.map { "\($0.title). \($0.detail)" }
            ?? (hotFolder ? "Contains some of the largest files" : nil)
        if tip != toolTip { toolTip = tip }
        // VoiceOver: say what the symbols and colors show (regenerable kind, Git, locked, hot…).
        icon.setAccessibilityLabel(mark?.title ?? (isDirectory ? "Folder" : "File"))
        badge.setAccessibilityLabel(badge.isHidden ? nil : tip)
        applyColors()
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { applyColors() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    private func applyColors() {
        let selected = backgroundStyle == .emphasized
        size.textColor = selected ? .alternateSelectedControlTextColor : sizeColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            bar.layer?.backgroundColor = (selected ? NSColor.white.withAlphaComponent(0.18) : barColor).cgColor
        }
    }

    override func layout() {
        super.layout()
        bar.frame = NSRect(x: 2, y: 2, width: max(0, (bounds.width - 4) * min(1, fraction)), height: bounds.height - 4)
    }
}
