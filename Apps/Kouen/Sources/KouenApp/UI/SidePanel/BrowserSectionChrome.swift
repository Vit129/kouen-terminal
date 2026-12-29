import AppKit
import SwiftUI

/// What the session-first layout adds around a browser: the section header while it is pulled out
/// (the side panel and full size draw their own), and the tab list beside a wide enough page.
/// Nothing is added until `show` is called, so the old layout keeps its look.
@MainActor
final class BrowserSectionChrome {
    let header = SidePanelHeaderView()
    let model = BrowserTabListModel()
    private let list: NSHostingView<BrowserTabListView>
    private let contentTop: NSLayoutConstraint
    private let contentLeading: NSLayoutConstraint
    private let listWidth: NSLayoutConstraint
    private var isInUse = false

    private(set) var isListShown = false

    /// `content` must not have top or leading constraints of its own.
    init(
        in pane: NSView, content: NSView,
        select: @escaping (Int) -> Void, close: @escaping (Int) -> Void, newTab: @escaping () -> Void
    ) {
        list = NSHostingView(rootView: BrowserTabListView(model: model, select: select, close: close, newTab: newTab))
        list.sizingOptions = []
        list.isHidden = true
        header.isHidden = true
        list.translatesAutoresizingMaskIntoConstraints = false
        pane.addSubview(header)
        pane.addSubview(list)
        contentTop = content.topAnchor.constraint(equalTo: pane.topAnchor)
        contentLeading = content.leadingAnchor.constraint(equalTo: pane.leadingAnchor)
        listWidth = list.widthAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            contentTop, contentLeading,
            header.topAnchor.constraint(equalTo: pane.topAnchor),
            header.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            list.topAnchor.constraint(equalTo: content.topAnchor),
            list.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            list.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            listWidth,
        ])
    }

    func show(pulledOut: Bool, paneWidth: CGFloat) {
        isInUse = true
        header.isHidden = !pulledOut
        contentTop.constant = pulledOut ? SidePanelHeaderView.headerHeight : 0
        header.configure(tabs: [.browser], activeSection: .browser, placement: .column, restoredPlacement: .column)
        updateList(paneWidth: paneWidth)
    }

    func updateList(paneWidth: CGFloat) {
        let width = isInUse ? SectionListColumn.width(inSection: paneWidth) : nil
        isListShown = width != nil
        list.isHidden = width == nil
        listWidth.constant = width ?? 0
        contentLeading.constant = width ?? 0
    }
}
