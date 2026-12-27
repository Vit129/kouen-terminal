import AppKit
import KouenCore

/// Read-only table for CSV/TSV files, shared by `FileEditorView` and `FileViewerViewController`.
/// Text mode (⌘E in either host) stays the place to search and edit.
@MainActor
final class DelimitedTableView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    /// shortcut: every NSTableColumn costs layout time, so only the first 200 are shown;
    /// upgrade to a virtualized grid if wider files turn up.
    static let maxColumns = 200
    /// Larger text is parsed off the main thread.
    private static let syncParseBytes = 256_000

    private let infoLabel = NSTextField(labelWithString: "")
    private let scrollView = NSScrollView()
    private let tableView = CopyableTableView()
    private(set) var table = DelimitedTable(records: [])
    private var parseTask: Task<Void, Never>?

    /// ⌘F while the table has focus: the host switches to text mode, which has a find bar.
    var onFind: (() -> Void)?
    var infoText: String { infoLabel.stringValue }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func load(text: String, fileExtension ext: String, resetScroll: Bool) {
        parseTask?.cancel()
        guard text.utf8.count > Self.syncParseBytes else {
            show(DelimitedTextParser.parse(text, fileExtension: ext), resetScroll: resetScroll)
            return
        }
        parseTask = Task { [weak self] in
            let parsed = await Task.detached(priority: .userInitiated) {
                DelimitedTextParser.parse(text, fileExtension: ext)
            }.value
            guard !Task.isCancelled else { return }
            self?.show(parsed, resetScroll: resetScroll)
        }
    }

    func focus() {
        window?.makeFirstResponder(tableView)
    }

    func selectRows(_ indexes: IndexSet) {
        tableView.selectRowIndexes(indexes, byExtendingSelection: false)
    }

    @objc func copy(_ sender: Any?) {
        guard let text = selectedText() else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Selected rows as tab separated text, the form spreadsheets paste into cells.
    func selectedText() -> String? {
        guard !tableView.selectedRowIndexes.isEmpty else { return nil }
        return tableView.selectedRowIndexes
            .map { table.rows[$0].map(Self.singleLine).joined(separator: "\t") }
            .joined(separator: "\n")
    }

    // MARK: - Display

    private func show(_ newTable: DelimitedTable, resetScroll: Bool) {
        let origin = scrollView.contentView.bounds.origin
        let selection = tableView.selectedRowIndexes
        let columnsChanged = newTable.header != table.header || newTable.columnCount != table.columnCount
        table = newTable
        if columnsChanged || resetScroll { rebuildColumns() }
        tableView.reloadData()

        let shown = min(table.columnCount, Self.maxColumns)
        let columns = shown < table.columnCount ? "first \(shown) of \(table.columnCount)" : "\(shown)"
        infoLabel.stringValue = "\(table.rows.count) row\(table.rows.count == 1 ? "" : "s") × \(columns) column\(shown == 1 ? "" : "s")"

        if resetScroll {
            tableView.deselectAll(nil)
            tableView.scrollRowToVisible(0)
        } else {
            tableView.selectRowIndexes(selection.filteredIndexSet { $0 < table.rows.count }, byExtendingSelection: false)
            scrollView.contentView.scroll(to: origin)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    private func rebuildColumns() {
        tableView.tableColumns.forEach(tableView.removeTableColumn)
        for index in 0..<min(table.columnCount, Self.maxColumns) {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("\(index)"))
            column.title = index < table.header.count ? Self.singleLine(table.header[index]) : ""
            column.minWidth = 40
            column.width = width(ofColumn: index)
            tableView.addTableColumn(column)
        }
    }

    /// Fits the header and the first 100 rows, so one long cell further down cannot stretch a column.
    private func width(ofColumn index: Int) -> CGFloat {
        let samples = [table.header] + table.rows.prefix(100)
        let longest = samples.reduce(0) { index < $1.count ? max($0, $1[index].prefix(60).count) : $0 }
        return min(320, max(60, CGFloat(longest) * 7.5 + 18))
    }

    private static func singleLine(_ value: String) -> String {
        value.components(separatedBy: .newlines).joined(separator: " ").replacingOccurrences(of: "\t", with: " ")
    }

    // MARK: - NSTableViewDataSource & NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int { table.rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, let column = Int(tableColumn.identifier.rawValue) else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("cell")
        let label: NSTextField
        if let reused = tableView.makeView(withIdentifier: identifier, owner: nil) as? NSTextField {
            label = reused
        } else {
            label = NSTextField(labelWithString: "")
            label.identifier = identifier
            label.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
        }
        let cells = table.rows[row]
        let value = column < cells.count ? cells[column] : ""
        label.stringValue = Self.singleLine(value)
        label.toolTip = value.isEmpty ? nil : value
        label.textColor = KouenDesign.chrome.textPrimary
        return label
    }

    // MARK: - Setup

    private func setup() {
        infoLabel.translatesAutoresizingMaskIntoConstraints = false
        infoLabel.font = KouenDesign.Typography.sidebarLabel
        infoLabel.textColor = KouenDesign.chrome.textTertiary
        infoLabel.lineBreakMode = .byTruncatingTail
        infoLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(infoLabel)

        tableView.dataSource = self
        tableView.delegate = self
        tableView.onCopy = { [weak self] in self?.copy(nil) }
        tableView.style = .plain
        tableView.backgroundColor = .clear
        tableView.gridStyleMask = [.solidVerticalGridLineMask, .solidHorizontalGridLineMask]
        tableView.gridColor = KouenDesign.chrome.border
        tableView.rowHeight = 20
        tableView.allowsMultipleSelection = true
        tableView.allowsTypeSelect = false
        tableView.columnAutoresizingStyle = .noColumnAutoresizing
        tableView.setAccessibilityLabel("CSV table")

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.documentView = tableView
        addSubview(scrollView)

        NSLayoutConstraint.activate([
            infoLabel.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            infoLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: KouenDesign.Spacing.md),
            // Leaves room for the text/table toggle that `FileEditorView` floats in this corner.
            infoLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -48),
            infoLabel.heightAnchor.constraint(equalToConstant: 20),
            scrollView.topAnchor.constraint(equalTo: topAnchor, constant: 34),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
}

/// NSTableView has no `copy(_:)`, so Edit > Copy would skip a focused table.
private final class CopyableTableView: NSTableView {
    var onCopy: (() -> Void)?
    @objc func copy(_ sender: Any?) { onCopy?() }
}
