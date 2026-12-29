import AppKit
import WebKit

/// The screen a page is shown for.
enum BrowserViewport: CaseIterable {
    case fit, phone, phoneLandscape, tablet, tabletLandscape, desktop

    var title: String {
        switch self {
        case .fit: "Auto (panel width)"
        case .phone: "Mobile"
        case .phoneLandscape: "Mobile landscape"
        case .tablet: "Tablet"
        case .tabletLandscape: "Tablet landscape"
        case .desktop: "Desktop"
        }
    }

    var symbol: String {
        switch self {
        case .fit: "arrow.left.and.right"
        case .phone: "iphone"
        case .phoneLandscape: "iphone.landscape"
        case .tablet: "ipad"
        case .tabletLandscape: "ipad.landscape"
        case .desktop: "desktopcomputer"
        }
    }

    /// Page width in CSS pixels; nil follows the panel.
    var pageWidth: CGFloat? {
        switch self {
        case .fit: nil
        case .phone: 390
        case .phoneLandscape: 844
        case .tablet: 820
        case .tabletLandscape: 1180
        case .desktop: 1280
        }
    }

    /// Page height in CSS pixels; nil fills the panel. A landscape page must also be lower than it is
    /// wide, or its `orientation: landscape` rules do not apply.
    var pageHeight: CGFloat? {
        switch self {
        case .phoneLandscape: 390
        case .tabletLandscape: 820
        case .fit, .phone, .tablet, .desktop: nil
        }
    }

    /// A screen wider than the room is scaled down, so the page still lays out for its full width.
    func placement(in room: CGFloat) -> (margin: CGFloat, zoom: CGFloat) {
        guard let pageWidth, room > 0 else { return (0, 1) }
        return room >= pageWidth ? (((room - pageWidth) / 2).rounded(.down), 1) : (0, room / pageWidth)
    }
}

/// Holds the page of a browser pane at the width of the chosen screen.
@MainActor
final class BrowserViewportController: NSObject {
    private(set) var viewport = BrowserViewport.fit
    var onChange: (() -> Void)?
    private weak var page: WKWebView?
    private weak var container: NSStackView?
    /// The empty room under a page that is lower than the panel.
    private let filler = NSView()
    private var height: NSLayoutConstraint?
    private var edges: (leading: NSLayoutConstraint, trailing: NSLayoutConstraint)?
    private var room: CGFloat = 0

    /// `page` must already be a row of `container`. The constraints of the page before went with it.
    func pin(_ page: WKWebView, to container: NSStackView) {
        let leading = page.leadingAnchor.constraint(equalTo: container.leadingAnchor)
        let trailing = page.trailingAnchor.constraint(equalTo: container.trailingAnchor)
        NSLayoutConstraint.activate([leading, trailing])
        if filler.superview == nil, let row = container.arrangedSubviews.firstIndex(of: page) {
            filler.isHidden = true
            container.insertArrangedSubview(filler, at: row + 1)
        }
        height = page.heightAnchor.constraint(equalToConstant: 0)
        // Below the priority that keeps a window's size: a low panel cuts the page and never grows.
        height?.priority = NSLayoutConstraint.Priority(NSLayoutConstraint.Priority.windowSizeStayPut.rawValue - 10)
        self.page = page
        self.container = container
        edges = (leading, trailing)
        apply()
    }

    func setRoom(_ width: CGFloat) {
        room = width
        apply()
    }

    func select(_ viewport: BrowserViewport) {
        guard viewport != self.viewport else { return }
        self.viewport = viewport
        onChange?()
        guard let page, let container else { return apply() }
        PageTransitionCover.run(over: page, and: filler, in: container) { [weak self] in self?.apply() }
    }

    private func apply() {
        let (margin, zoom) = viewport.placement(in: room)
        edges?.leading.constant = margin
        edges?.trailing.constant = -margin
        let pageHeight = viewport.pageHeight
        height?.constant = (pageHeight ?? 0) * zoom
        height?.isActive = pageHeight != nil
        filler.isHidden = pageHeight == nil
        if let page, page.pageZoom != zoom { page.pageZoom = zoom }
    }

    func showMenu(from button: NSView) {
        let menu = NSMenu()
        for viewport in BrowserViewport.allCases {
            let title = viewport.pageWidth.map { "\(viewport.title) (\(Int($0)))" } ?? viewport.title
            let item = NSMenuItem(title: title, action: #selector(menuItemChosen), keyEquivalent: "")
            item.target = self
            item.representedObject = viewport
            item.image = NSImage(systemSymbolName: viewport.symbol, accessibilityDescription: nil)
            item.state = viewport == self.viewport ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.isFlipped ? button.bounds.maxY : 0), in: button)
    }

    @objc private func menuItemChosen(_ item: NSMenuItem) {
        if let viewport = item.representedObject as? BrowserViewport { select(viewport) }
    }
}
