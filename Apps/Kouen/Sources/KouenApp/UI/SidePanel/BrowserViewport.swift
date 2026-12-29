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

    /// The width of the screen in CSS pixels; nil follows the panel.
    func pageWidth(isLandscape: Bool = false) -> CGFloat? {
        switch self {
        case .fit: nil
        case .phone: isLandscape ? 932 : 430
        case .tablet: isLandscape ? 1133 : 744
        case .laptop: 1512
        }
    }

    /// The page always fills the height of the panel: the room a device leaves empty is of no use.
    /// A screen wider than the room is scaled down, so the page still lays out for its full width.
    func placement(in room: CGFloat, isLandscape: Bool = false) -> (margin: CGFloat, scale: CGFloat) {
        guard let pageWidth = pageWidth(isLandscape: isLandscape), room > 0 else { return (0, 1) }
        return room >= pageWidth ? (((room - pageWidth) / 2).rounded(.down), 1) : (0, room / pageWidth)
    }
}

extension WKWebView {
    /// Lays the page out for a larger view and draws it smaller, as Safari's Responsive Design Mode
    /// does. `pageZoom` cannot do this: WebKit never draws text below 9 pt, so in a page zoomed to
    /// 0.21 a 12 px text becomes 42 px and breaks the layout. The calls are not public; without them
    /// the page falls back to `pageZoom`.
    func setLayoutScale(_ scale: CGFloat) {
        let setMode = Selector(("_setLayoutMode:")), setScale = Selector(("_setViewScale:"))
        guard responds(to: setMode), responds(to: setScale) else {
            if pageZoom != scale { pageZoom = scale }
            return
        }
        typealias SetMode = @convention(c) (AnyObject, Selector, UInt) -> Void
        typealias SetScale = @convention(c) (AnyObject, Selector, CGFloat) -> Void
        let layoutFromViewScale: UInt = 2, layoutFromView: UInt = 0
        unsafeBitCast(method(for: setMode), to: SetMode.self)(self, setMode, scale == 1 ? layoutFromView : layoutFromViewScale)
        unsafeBitCast(method(for: setScale), to: SetScale.self)(self, setScale, scale)
    }
}

/// Holds the page of a browser pane at the width of the chosen screen.
@MainActor
final class BrowserViewportController: NSObject {
    private(set) var viewport = BrowserViewport.fit
    private(set) var isLandscape = false
    var onChange: (() -> Void)?
    private weak var page: WKWebView?
    private weak var container: NSView?
    private var edges: (leading: NSLayoutConstraint, trailing: NSLayoutConstraint)?
    private var room: CGFloat = 0
    /// What each page was last given: every browser tab has a page of its own. One not listed is at 1.
    private let scales = NSMapTable<WKWebView, NSNumber>.weakToStrongObjects()

    /// `page` must already be inside `container`. The constraints of the page before went with it.
    func pin(_ page: WKWebView, to container: NSView) {
        let leading = page.leadingAnchor.constraint(equalTo: container.leadingAnchor)
        let trailing = page.trailingAnchor.constraint(equalTo: container.trailingAnchor)
        NSLayoutConstraint.activate([leading, trailing])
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
        PageTransitionCover.run(over: page, in: container) { [weak self] in self?.apply() }
    }

    private func apply() {
        let (margin, scale) = viewport.placement(in: room, isLandscape: isLandscape)
        edges?.leading.constant = margin
        edges?.trailing.constant = -margin
        guard let page, scale != scales.object(forKey: page)?.doubleValue ?? 1 else { return }
        scales.setObject(scale as NSNumber, forKey: page)
        page.setLayoutScale(scale)
    }

    func showMenu(from button: NSView) {
        let menu = NSMenu()
        for viewport in BrowserViewport.allCases {
            let title = viewport.pageWidth(isLandscape: isLandscape && viewport == self.viewport).map { "\(viewport.title) (\(Int($0)))" } ?? viewport.title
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
