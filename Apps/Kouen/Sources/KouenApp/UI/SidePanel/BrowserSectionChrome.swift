import AppKit
import SwiftUI

/// The tab list the session-first layout puts beside a wide enough page.
/// Nothing is added until `show` is called, so the old layout keeps its look.
@MainActor
final class BrowserSectionChrome {
    let model = BrowserTabListModel()
    private let list: NSHostingView<BrowserTabListView>
    private let contentLeading: NSLayoutConstraint
    private let listWidth: NSLayoutConstraint
    private var isInUse = false
    private var paneWidth: CGFloat = 0
    /// Nil until the user drags the edge, which sets how wide the page is.
    private var draggedWidth: CGFloat?
    var onPageWidth: ((CGFloat) -> Void)?
    private(set) var divider: SectionListDivider!

    private(set) var isListShown = false
    /// At full size the tabs are a row above the page, which then gets the whole width.
    var isFullSize = false {
        didSet { if isFullSize != oldValue { updateList(paneWidth: paneWidth) } }
    }

    /// `content` must not have top or leading constraints of its own.
    init(
        in pane: NSView, content: NSView,
        select: @escaping (Int) -> Void, close: @escaping (Int) -> Void, newTab: @escaping () -> Void
    ) {
        list = NSHostingView(rootView: BrowserTabListView(model: model, select: select, close: close, newTab: newTab))
        list.sizingOptions = []
        list.isHidden = true
        list.translatesAutoresizingMaskIntoConstraints = false
        pane.addSubview(list)
        contentLeading = content.leadingAnchor.constraint(equalTo: pane.leadingAnchor)
        listWidth = list.widthAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: pane.topAnchor),
            contentLeading,
            list.topAnchor.constraint(equalTo: content.topAnchor),
            list.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            list.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            listWidth,
        ])
        divider = SectionListDivider { [weak self] in self?.resizeList(to: $0) }
        divider.isHidden = true
        pane.addSubview(divider)
        NSLayoutConstraint.activate([
            divider.topAnchor.constraint(equalTo: content.topAnchor),
            divider.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            divider.centerXAnchor.constraint(equalTo: content.leadingAnchor),
            divider.widthAnchor.constraint(equalToConstant: SectionListDivider.thickness),
        ])
    }

    func show(paneWidth: CGFloat) {
        isInUse = true
        updateList(paneWidth: paneWidth)
    }

    func resizeList(to width: CGFloat?) {
        draggedWidth = width
        updateList(paneWidth: paneWidth)
    }

    /// Returns the left list width, or nil when tabs belong above the page.
    static func listWidth(
        isInUse: Bool,
        isFullSize: Bool,
        tabCount: Int,
        paneWidth: CGFloat,
        dragged: CGFloat?
    ) -> CGFloat? {
        guard isInUse, !isFullSize, tabCount >= 2 else { return nil }
        return SectionListColumn.width(inSection: paneWidth, dragged: dragged)
    }

    func updateList(paneWidth: CGFloat) {
        self.paneWidth = paneWidth
        let width = Self.listWidth(
            isInUse: isInUse, isFullSize: isFullSize, tabCount: model.items.count,
            paneWidth: paneWidth, dragged: draggedWidth
        )
        isListShown = width != nil
        list.isHidden = width == nil
        divider.isHidden = width == nil
        listWidth.constant = width ?? 0
        contentLeading.constant = width ?? 0
        onPageWidth?(paneWidth - (width ?? 0))
    }
}
