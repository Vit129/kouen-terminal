import AppKit
import WebKit

/// The device a page is shown on.
enum BrowserViewport: CaseIterable {
    case fit, phone, tablet, laptop

    var title: String {
        switch self {
        case .fit: "Auto (panel width)"
        case .phone: "iPhone 16 Plus"
        case .tablet: "iPad mini"
        case .laptop: "MacBook Pro 14\u{2033}"
        }
    }

    func symbol(isLandscape: Bool = false) -> String {
        switch self {
        case .fit: "arrow.up.and.down.and.arrow.left.and.right"
        case .phone: isLandscape ? "iphone.landscape" : "iphone"
        case .tablet: isLandscape ? "ipad.landscape" : "ipad"
        case .laptop: "laptopcomputer"
        }
    }

    var canRotate: Bool { self == .phone || self == .tablet }

    /// The screen in CSS pixels; nil fills the panel.
    func screen(isLandscape: Bool = false) -> CGSize? {
        let size: CGSize? = switch self {
        case .fit: nil
        case .phone: CGSize(width: 430, height: 932)
        case .tablet: CGSize(width: 744, height: 1133)
        case .laptop: CGSize(width: 1512, height: 982)
        }
        guard let size, isLandscape, canRotate else { return size }
        return CGSize(width: size.height, height: size.width)
    }
}

/// Where a screen goes in the panel. One wider than the room is scaled down, so the page still
/// lays out for its full width.
struct BrowserViewportPlacement: Equatable {
    var margin: CGFloat = 0
    var zoom: CGFloat = 1
    /// nil fills the panel.
    var height: CGFloat?

    init(screen: CGSize?, room: CGFloat) {
        guard let screen, room > 0 else { return }
        if room >= screen.width {
            margin = ((room - screen.width) / 2).rounded(.down)
        } else {
            zoom = room / screen.width
        }
        height = screen.height * zoom
    }
}

/// Holds the page of a browser pane at the width of the chosen screen.
@MainActor
final class BrowserViewportController: NSObject {
    private(set) var viewport = BrowserViewport.fit
    private(set) var isLandscape = false
    var onChange: (() -> Void)?
    private weak var page: WKWebView?
    private weak var container: NSStackView?
    /// The empty room above and below a page that is lower than the panel, half each.
    private let fillers = (above: NSView(), below: NSView())
    private var height: NSLayoutConstraint?
    private var edges: (leading: NSLayoutConstraint, trailing: NSLayoutConstraint)?
    private var room: CGFloat = 0

    /// `page` must already be a row of `container`. The constraints of the page before went with it.
    func pin(_ page: WKWebView, to container: NSStackView) {
        let leading = page.leadingAnchor.constraint(equalTo: container.leadingAnchor)
        let trailing = page.trailingAnchor.constraint(equalTo: container.trailingAnchor)
        NSLayoutConstraint.activate([leading, trailing])
        if fillers.above.superview == nil, let row = container.arrangedSubviews.firstIndex(of: page) {
            fillers.above.isHidden = true
            fillers.below.isHidden = true
            container.insertArrangedSubview(fillers.below, at: row + 1)
            container.insertArrangedSubview(fillers.above, at: row)
            fillers.above.heightAnchor.constraint(equalTo: fillers.below.heightAnchor).isActive = true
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

    func select(_ viewport: BrowserViewport, isLandscape: Bool = false) {
        guard viewport != self.viewport || isLandscape != self.isLandscape else { return }
        self.viewport = viewport
        self.isLandscape = isLandscape
        onChange?()
        guard let page, let container else { return apply() }
        PageTransitionCover.run(over: page, and: [fillers.above, fillers.below], in: container) { [weak self] in self?.apply() }
    }

    private func apply() {
        let placement = BrowserViewportPlacement(screen: viewport.screen(isLandscape: isLandscape), room: room)
        edges?.leading.constant = placement.margin
        edges?.trailing.constant = -placement.margin
        height?.constant = placement.height ?? 0
        height?.isActive = placement.height != nil
        fillers.above.isHidden = placement.height == nil
        fillers.below.isHidden = placement.height == nil
        if let page, page.pageZoom != placement.zoom { page.pageZoom = placement.zoom }
    }

    func showMenu(from button: NSView) {
        let menu = NSMenu()
        for viewport in BrowserViewport.allCases {
            let title = viewport.screen().map { "\(viewport.title) (\(Int($0.width)) × \(Int($0.height)))" } ?? viewport.title
            let item = NSMenuItem(title: title, action: #selector(menuItemChosen), keyEquivalent: "")
            item.target = self
            item.representedObject = viewport
            item.image = NSImage(systemSymbolName: viewport.symbol(), accessibilityDescription: nil)
            item.state = viewport == self.viewport ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let rotate = NSMenuItem(title: "Landscape", action: viewport.canRotate ? #selector(rotateChosen) : nil, keyEquivalent: "")
        rotate.target = self
        rotate.image = NSImage(systemSymbolName: "rotate.right", accessibilityDescription: nil)
        rotate.state = isLandscape ? .on : .off
        menu.addItem(rotate)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.isFlipped ? button.bounds.maxY : 0), in: button)
    }

    @objc private func menuItemChosen(_ item: NSMenuItem) {
        if let viewport = item.representedObject as? BrowserViewport { select(viewport) }
    }

    @objc private func rotateChosen() { select(viewport, isLandscape: !isLandscape) }
}
