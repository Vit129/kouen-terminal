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

    private(set) var isListShown = false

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
    }

    func show(paneWidth: CGFloat) {
        isInUse = true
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
