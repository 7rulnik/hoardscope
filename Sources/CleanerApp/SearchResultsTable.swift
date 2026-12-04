import AppKit
import DiskScan
import SwiftUI

/// The search results list: one AppKit table, two-line rows (name over location, size at the right).
/// Selecting a row selects that item in the model, so the status bar, Move to Trash (⌘⌫) and
/// Quick Look (Space) act on it; Return or double-click shows it in the columns.
struct SearchResultsTable: NSViewControllerRepresentable {
    let model: ScanModel
    let rows: [SearchResultsView.Row]
    let selected: NodeID?

    func makeNSViewController(context: Context) -> SearchResultsController {
        SearchResultsController(model: model)
    }

    func updateNSViewController(_ controller: SearchResultsController, context: Context) {
        controller.update(rows: rows, selected: selected)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsViewController: SearchResultsController,
                      context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 600, height: proposal.height ?? 400)
    }
}

final class SearchResultsController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    let model: ScanModel
    private let tableView = ColumnTableView()
    private var rows: [SearchResultsView.Row] = []
    private var isSyncing = false
    static let tableIdentifier = NSUserInterfaceItemIdentifier("searchResults")

    init(model: ScanModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let column = NSTableColumn(identifier: .init("result"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.identifier = Self.tableIdentifier
        tableView.headerView = nil
        tableView.rowHeight = 38
        tableView.style = .inset
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(showClicked)
        tableView.menu = NSMenu()
        tableView.menu?.delegate = self
        tableView.onSpace = { [unowned self] in model.toggleQuickLook() }
        tableView.onReturn = { [unowned self] in
            if let id = row(tableView.selectedRow)?.id { model.showInColumns(id) }
        }

        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        view = scroll
    }

    private func row(_ index: Int) -> SearchResultsView.Row? {
        index >= 0 && index < rows.count ? rows[index] : nil
    }

    func update(rows newRows: [SearchResultsView.Row], selected: NodeID?) {
        isSyncing = true
        defer { isSyncing = false }
        if newRows.map(\.id) != rows.map(\.id) {
            rows = newRows
            tableView.reloadData()
        } else {
            rows = newRows  // same items; sizes may have changed
            tableView.enumerateAvailableRowViews { rowView, index in
                (rowView.view(atColumn: 0) as? SearchResultCell)?.configure(rows[index])
            }
        }
        if let selected, let index = rows.firstIndex(where: { $0.id == selected }) {
            if tableView.selectedRow != index { tableView.selectRowIndexes([index], byExtendingSelection: false) }
        } else if tableView.selectedRow >= 0 {
            tableView.deselectAll(nil)
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row index: Int) -> NSView? {
        guard let row = row(index) else { return nil }
        let cell = tableView.makeView(withIdentifier: SearchResultCell.identifier, owner: nil) as? SearchResultCell
            ?? SearchResultCell()
        cell.configure(row)
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isSyncing, let id = row(tableView.selectedRow)?.id else { return }
        model.reveal(id)
    }

    func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row index: Int) -> String? {
        row(index)?.name
    }

    @objc private func showClicked() {
        if let id = row(tableView.clickedRow)?.id { model.showInColumns(id) }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let id = row(tableView.clickedRow)?.id else { return }
        let model = self.model
        menu.addItem(ClosureMenuItem("Show in Columns") { model.showInColumns(id) })
        menu.addItem(ClosureMenuItem("Reveal in Finder") { model.revealInFinder(id) })
        menu.addItem(ClosureMenuItem("Copy Path") { model.copyPath(id) })
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem("Move to Trash") { model.moveToTrash([id]) })
    }
}

final class SearchResultCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("searchResult")

    private let icon = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private let location = NSTextField(labelWithString: "")
    private let size = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        imageView = icon
        textField = name
        name.font = .systemFont(ofSize: 13)
        name.lineBreakMode = .byTruncatingMiddle
        location.font = .systemFont(ofSize: 11)
        location.textColor = .secondaryLabelColor
        location.lineBreakMode = .byTruncatingHead
        size.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        size.textColor = .secondaryLabelColor
        size.alignment = .right
        for v in [icon, name, location, size] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        location.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        size.setContentCompressionResistancePriority(.required, for: .horizontal)
        size.setContentHuggingPriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            icon.heightAnchor.constraint(equalToConstant: 18),
            name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            name.bottomAnchor.constraint(equalTo: centerYAnchor, constant: 1),
            location.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            location.topAnchor.constraint(equalTo: centerYAnchor, constant: 1),
            size.leadingAnchor.constraint(greaterThanOrEqualTo: name.trailingAnchor, constant: 12),
            size.leadingAnchor.constraint(greaterThanOrEqualTo: location.trailingAnchor, constant: 12),
            size.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            size.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func configure(_ row: SearchResultsView.Row) {
        name.stringValue = row.name
        location.stringValue = row.location.isEmpty ? "at the top level" : row.location
        size.stringValue = Format.bytes(row.size)
        icon.image = row.icon
        icon.contentTintColor = row.tint
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            let selected = backgroundStyle == .emphasized
            location.textColor = selected ? .alternateSelectedControlTextColor : .secondaryLabelColor
            size.textColor = selected ? .alternateSelectedControlTextColor : .secondaryLabelColor
        }
    }
}
