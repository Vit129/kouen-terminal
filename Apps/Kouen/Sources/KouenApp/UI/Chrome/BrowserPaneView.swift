import AppKit
import SwiftUI
import WebKit
import KouenCore

@MainActor
public final class BrowserPaneView: NSView {
    public let paneID: PaneID
    public private(set) var webView: WKWebView

    // MARK: - Tab Model

    struct BrowserTab {
        let id: UUID
        let webView: WKWebView
        var title: String
        var allowedLocalFileURL: URL?
        var lastRequestedURL: URL?
    }

    private var tabs: [BrowserTab] = []
    var tabCount: Int { tabs.count }
    var activeTabTitle: String? { activeTab?.title }
    private var activeTabIndex: Int = 0
    private var activeTab: BrowserTab? { tabs.indices.contains(activeTabIndex) ? tabs[activeTabIndex] : nil }
    private var consoleLogs: [String] = []
    private var pendingLogLines: [String] = []
    private var logWriteScheduled = false
    /// Per web view: tabs load concurrently, and a kick from one must not cancel another's restore.
    private var compositorKicks: [ObjectIdentifier: (base: CGFloat, restore: DispatchWorkItem)] = [:]

    private let tabBar = NSView()
    private let tabScrollView = NSScrollView()
    private let tabBarStack = NSStackView()
    private let newTabButton = NSButton()
    private let tabNavigationButtons = TabNavigationButtons(accessibilityPrefix: "browser")

    private let toolbar = NSView()
    private let backButton = SoftIconButton(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
    private let forwardButton = SoftIconButton(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
    internal let reloadStopButton = SoftIconButton(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
    internal let urlTextField = SelectAllOnClickTextField()
    internal let closePaneButton = SoftIconButton(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
    internal let viewSourceButton = SoftIconButton(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
    internal let darkModeButton = SoftIconButton(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
    private var isWebDarkModeForced = false
    let viewportButton = SoftIconButton(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
    let viewportController = BrowserViewportController()
    internal let designModeButton = SoftIconButton(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
    internal let commentButton = SoftIconButton(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
    private var isDesignModeActive = false
    private var isCommentModeEnabled = true
    private var designModePopover: NSPopover?
    private var reviewDraftsByTab: [UUID: BrowserReviewDraft] = [:]
    private let fallbackReviewDraft = BrowserReviewDraft()
    private var reviewDrawerHost: NSHostingView<BrowserReviewDrawerView>?
    private var isSendingReviewComment = false
    private var reviewStatusMessage = ""
    private var pendingCommentFallbackTask: Task<Void, Never>?
    private var awaitingCommentReply = false
    /// Test seam invoked when a browser comment payload arrives from JS.
    var onRequestCommentForTest: ((BrowserReviewSelection) -> Void)?
    /// Style fields currently shown in the popover, keyed by CSS property — read back on
    /// "Copy CSS", kept in sync as the user edits each field.
    private var designModeOriginalStyles: [String: String] = [:]
    private var designModeCurrentStyles: [String: String] = [:]
    private var designModeCurrentSelector = ""
    private var designModeCurrentInfo: DesignModeElementInfo?
    private var designModeCurrentURL = ""
    public static var lastDesignModeInfo: [String: Any]?
    /// Called when user taps the close (×) button in the toolbar.
    public var onClosePaneRequested: (() -> Void)?
    /// Header and tab list of the session-first layout; adds nothing in the old layout.
    private(set) var sectionChrome: BrowserSectionChrome!
    var onTabsChanged: (() -> Void)?
    private var urlFieldMaxWidth: NSLayoutConstraint!
    private var urlFieldFill: NSLayoutConstraint!
    /// Called when user taps "View Source" while showing a local .html/.htm file:// URL.
    public var onViewSourceRequested: ((URL) -> Void)?

    internal let errorBanner = NSView()
    internal let errorLabel = NSTextField(labelWithString: "")
    internal let errorDismissButton = NSButton()
    internal var errorBannerHeightConstraint: NSLayoutConstraint?

    private var retryTimer: Timer?
    private var retryCount = 0
    private static let maxRetries = 10  // 10 × 3s = 30s then auto-close
    private var isDisposed = false

    private var loadStates: [ObjectIdentifier: [LoadCompletionState]] = [:]
    internal let progressLine = BrowserProgressLine()
    private var progressObservation: NSKeyValueObservation?
    private var isLoadingObservation: NSKeyValueObservation?
    private var titleObservation: NSKeyValueObservation?
    private var lastLaidOutWebViewSize: CGSize = .zero

    // WKWebView's default UA drops the "Version/x.y Safari/605.1.15" suffix real Safari
    // sends, which Google/Apple OAuth's embedded-webview detection keys on (disallowed_useragent).
    // ponytail: hardcoded to the Safari version installed at dev time (26.5) — rots as WebKit
    // updates; bump when OAuth starts failing again or a newer Safari version ships.
    static let desktopSafariUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.5 Safari/605.1.15"

    // ponytail: minimal allowlist of known OAuth/SSO authorization hosts. Kouen's own debug
    // script injection (console capture, network capture, scroll-fix) must not run here —
    // console/fetch/XHR overrides are exactly the "read every keystroke / intercept session"
    // capability Google's embedded-webview policy warns about, even though Kouen's intent is
    // only local debugging. Deliberately narrow: whole-domain identity hosts only (their
    // entire surface is auth), not broad app domains like github.com/facebook.com where a
    // wildcard would also kill debugging on unrelated pages. Extend if a new provider's login
    // page needs the same protection.
    private static let oauthOriginBlocklist = ["accounts.google.com", "appleid.apple.com"]

    private static var oauthGuardJS: String {
        let hosts = oauthOriginBlocklist.map { "'\($0)'" }.joined(separator: ", ")
        return "if ([\(hosts)].indexOf(location.hostname) !== -1) return;"
    }

    private static let logDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return df
    }()

    public convenience init(url: URL, paneID: PaneID = UUID(), allowLocalFile: Bool = false) {
        let web: WKWebView
        if let warmed = BrowserPaneRegistry.shared.dequeueWarmedWebView() {
            web = warmed
        } else {
            let config = WKWebViewConfiguration()
            config.limitsNavigationsToAppBoundDomains = false
            config.disableExtensibleSSO()
            // Initialize with a non-zero viewport frame so WebKit's WebPageProxy allocates
            // a valid tile backing store even when navigate() is called before first layout.
            web = KouenWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
            web.allowsMagnification = true
            web.allowsBackForwardNavigationGestures = true
            web.customUserAgent = Self.desktopSafariUserAgent
#if DEBUG
            web.configuration.preferences.setValue(true, forKey: "developerExtrasEnabled")
#endif
        }
        self.init(url: url, paneID: paneID, webView: web, allowLocalFile: allowLocalFile)
    }

    internal init(url: URL, paneID: PaneID, webView: WKWebView, allowLocalFile: Bool = false) {
        self.paneID = paneID
        self.webView = webView

        super.init(frame: .zero)
        webView.ignoreWindowOcclusion()
        wantsLayer = true

        // Create first tab
        let firstTab = BrowserTab(id: UUID(), webView: webView, title: "New Tab")
        tabs.append(firstTab)

        BrowserPanePersistence.createLog(paneID: paneID)

        setupConsoleLogRedirection(for: webView)
        setupNetworkCapture(for: webView)

        setupUI()
        setupTabBar()
        setupConstraints()

        webView.navigationDelegate = self
        webView.uiDelegate = self

        BrowserPaneRegistry.shared.register(self)
        setupProgressObservation()

        let resolvedURL: URL
        if let savedURLString = BrowserPanePersistence.savedURL(paneID: paneID),
           let savedURL = URL(string: savedURLString) {
            resolvedURL = savedURL
        } else {
            resolvedURL = url
        }

        if allowLocalFile && resolvedURL.isFileURL {
            if !loadLocalHTMLFile(resolvedURL, in: 0) {
                let schemeDesc = resolvedURL.scheme ?? "unknown"
                showErrorBanner(message: "Blocked unsupported URL scheme '\(schemeDesc)' — only http, https, and about:blank are allowed")
            }
        } else {
            navigate(to: resolvedURL)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    isolated deinit {
        retryTimer?.invalidate()
        let uuid = paneID.uuidString
        NSLog("[BrowserPane] deinit \(uuid)")
        BrowserPanePersistence.removeLog(paneID: paneID)
    }

    /// Stop browser work when a pane disappears from the pane tree. WebKit configuration,
    /// cookies, and website data are intentionally left intact for other panes and future tabs.
    func prepareForDisposal() {
        guard !isDisposed else { return }
        isDisposed = true
        BrowserPanePersistence.removeURL(paneID: paneID)
        BrowserPaneRegistry.shared.unregister(paneID)

        cancelRetry()
        pendingCommentFallbackTask?.cancel()
        pendingCommentFallbackTask = nil
        awaitingCommentReply = false
        reviewDraftsByTab.removeAll()
        progressObservation?.invalidate()
        progressObservation = nil
        isLoadingObservation?.invalidate()
        isLoadingObservation = nil
        titleObservation?.invalidate()
        titleObservation = nil
        designModePopover?.close()
        designModePopover = nil
        isDesignModeActive = false
        let disposedTabs = tabs
        tabs.removeAll()
        disposedTabs.forEach { disposeWebView($0.webView) }
    }

    private func disposeWebView(_ webView: WKWebView) {
        compositorKicks.removeValue(forKey: ObjectIdentifier(webView))?.restore.cancel()
        completeLoading(in: webView, error: CancellationError())
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.stopLoading()
        // Only strip script message handlers & user scripts when no surviving tab in this pane
        // shares the same WKUserContentController (popup tabs via window.open share the opener's).
        let controller = webView.configuration.userContentController
        let sharedWithSurvivor = tabs.contains {
            $0.webView !== webView && $0.webView.configuration.userContentController === controller
        }
        if !sharedWithSurvivor {
            controller.removeScriptMessageHandler(forName: "kouenConsoleLog")
            controller.removeScriptMessageHandler(forName: "kouenCompositorKick")
            controller.removeScriptMessageHandler(forName: "kouenDesignModeSelect")
            controller.removeScriptMessageHandler(forName: "kouenBrowserComment")
            controller.removeAllUserScripts()
        }
        webView.removeFromSuperview()
    }

    override public func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        // When the browser pane is reattached after a pane tree rebuild, WKWebView
        // may show a blank/pink frame until the next draw cycle.
        forceRepaint()
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // When added to a window (initial creation or container reparenting),
        // kick compositor immediately and queue a follow-up once layout settles.
        if window != nil {
            repaintAfterAttachment()
        }
    }

    private func repaintAfterAttachment() {
        forceRepaint()
        // Reattachment can leave the same size, so layout() may skip its repaint.
        DispatchQueue.main.async { [weak self, weak webView] in
            guard let self, self.webView === webView else { return }
            self.forceRepaint()
        }
    }

    override public func layout() {
        super.layout()
        let size = webView.bounds.size
        if size.width > 0, size.height > 0, size != lastLaidOutWebViewSize {
            lastLaidOutWebViewSize = size
            if window != nil {
                // Resize-driven layouts (e.g. docked Web Inspector / DOM splitter or drawer
                // toggles) only need a redraw — running `kickCompositorRelayout` here bounces
                // `magnification` by +1%/-1% and causes visible web↔DOM jitter.
                webView.setNeedsDisplay(webView.bounds)
            }
        }
    }

    /// Synchronously wake WKWebView's compositor so content repaints immediately.
    /// Mirrors TerminalHostView.forceRepaint()'s "hidden container revealed" fix for
    /// the Metal-rendered terminal path — WKWebView's remote layer can go stale/black
    /// across a superview reattach or an ancestor's `isHidden` toggle without this nudge.
    public func forceRepaint() {
        guard !isDisposed, superview != nil, window != nil else { return }
        webView.setNeedsDisplay(webView.bounds)
        // Nudge the web content process by evaluating a trivial script — this is the
        // most reliable way to wake WKWebView's compositor.
        webView.evaluateJavaScript("void(0)") { _, _ in }
        // setNeedsDisplay/evaluateJavaScript alone don't guarantee a synchronous layer
        // commit. kickCompositorRelayout's magnification nudge does — it's the same
        // mechanism didFinish already relies on to force a completed load off a stuck
        // black first paint (see testDidFinishTriggersCompositorKickToForcePaint).
        kickCompositorRelayout(for: webView)
    }

    override public func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            cancelRetry()
            // Defer unregister: during pane tree rebuilds, the view is briefly detached
            // then re-attached in the same runloop cycle. Only unregister if still
            // windowless after the rebuild completes.
            let id = paneID
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                if BrowserPaneRegistry.shared.get(id)?.window == nil {
                    BrowserPaneRegistry.shared.unregister(id)
                }
            }
        }
    }

    private func setupUI() {
        // Toolbar styling — translucent Liquid Glass backdrop matching backgroundOpacity setting
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        toolbar.wantsLayer = true
        KouenDesign.applyTabBarChrome(to: toolbar)

        // WebKit transparency configuration — prevents initial white background paint/flash
        webView.setValue(false, forKey: "drawsBackground")
        webView.setValue(NSColor.clear, forKey: "underPageBackgroundColor")

        let border = NSView()
        border.wantsLayer = true
        border.layer?.backgroundColor = KouenDesign.chrome.border.cgColor
        border.translatesAutoresizingMaskIntoConstraints = false
        toolbar.addSubview(border)
        NSLayoutConstraint.activate([
            border.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor),
            border.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor),
            border.bottomAnchor.constraint(equalTo: toolbar.bottomAnchor),
            border.heightAnchor.constraint(equalToConstant: 1)
        ])

        // Buttons configuration
        configureNavigationButton(backButton, symbolName: "chevron.left", action: #selector(backClicked))
        backButton.setAccessibilityIdentifier("browser-back-button")
        configureNavigationButton(forwardButton, symbolName: "chevron.right", action: #selector(forwardClicked))
        forwardButton.setAccessibilityIdentifier("browser-forward-button")
        configureNavigationButton(reloadStopButton, symbolName: "arrow.clockwise", action: #selector(reloadStopClicked))
        reloadStopButton.setAccessibilityIdentifier("browser-reload-button")
        configureNavigationButton(closePaneButton, symbolName: "xmark", action: #selector(closePaneClicked))
        closePaneButton.setAccessibilityIdentifier("browser-close-button")
        closePaneButton.toolTip = "Close Browser Pane"

        for btn in [backButton, forwardButton, reloadStopButton, closePaneButton, viewSourceButton, viewportButton, darkModeButton, designModeButton] {
            btn.setContentHuggingPriority(.required, for: .horizontal)
            btn.setContentCompressionResistancePriority(.required, for: .horizontal)
        }

        configureNavigationButton(viewSourceButton, symbolName: "chevron.left.slash.chevron.right", action: #selector(viewSourceClicked))
        viewSourceButton.setAccessibilityIdentifier("browser-view-source-button")
        viewSourceButton.toolTip = "View Source"
        viewSourceButton.isHidden = true

        configureNavigationButton(viewportButton, symbolName: BrowserViewport.fit.symbol(), action: #selector(viewportClicked))
        viewportButton.setAccessibilityIdentifier("btn_viewport_browser")
        viewportButton.toolTip = "Show the page as on an iPhone, an iPad or a MacBook"
        viewportButton.isHidden = true

        configureNavigationButton(darkModeButton, symbolName: "doc.on.doc", action: #selector(copyURLClicked))
        darkModeButton.setAccessibilityIdentifier("browser-copy-url-button")
        darkModeButton.toolTip = "Copy URL"

        configureNavigationButton(designModeButton, symbolName: "cursorarrow.square", action: #selector(designModeClicked))
        designModeButton.setAccessibilityIdentifier("browser-design-mode-button")
        designModeButton.toolTip = "Pick Element (DOM) — click any element (including iframes) to comment (select text or ⌥⌘M)"

        // URL Text Field container & configuration
        let urlContainer = NSView()
        urlContainer.translatesAutoresizingMaskIntoConstraints = false
        urlContainer.wantsLayer = true
        urlContainer.layer?.cornerRadius = 6
        urlContainer.layer?.cornerCurve = .continuous
        urlContainer.layer?.backgroundColor = KouenDesign.chrome.surfaceElevated.cgColor
        urlContainer.layer?.borderColor = KouenDesign.chrome.borderStrong.cgColor
        urlContainer.layer?.borderWidth = 1

        urlTextField.translatesAutoresizingMaskIntoConstraints = false
        urlTextField.isEditable = true
        urlTextField.drawsBackground = false
        urlTextField.textColor = KouenDesign.chrome.textPrimary
        urlTextField.isBezeled = false
        urlTextField.isBordered = false
        urlTextField.focusRingType = .none
        urlTextField.target = self
        urlTextField.action = #selector(urlEntered(_:))
        urlTextField.alignment = .left
        urlTextField.font = NSFont.systemFont(ofSize: KouenDesign.FontSize.chromeBody)
        urlTextField.setAccessibilityIdentifier("browser-url-text-field")

        urlContainer.addSubview(urlTextField)

        // Web View container background — solid dark canvas behind web content so wallpaper doesn't leak through
        wantsLayer = true
        layer?.backgroundColor = KouenChrome.current.terminalBackground.cgColor

        NSLayoutConstraint.activate([
            urlTextField.leadingAnchor.constraint(equalTo: urlContainer.leadingAnchor, constant: 8),
            urlTextField.trailingAnchor.constraint(equalTo: urlContainer.trailingAnchor, constant: -8),
            urlTextField.centerYAnchor.constraint(equalTo: urlContainer.centerYAnchor),
        ])

        // Two equal-priority flexible spacers straddling the url field center it in the
        // remaining space between the nav-button group (left) and the action-button group
        // (right), instead of pinning it to either edge.
        let leadingSpacer = NSView()
        leadingSpacer.translatesAutoresizingMaskIntoConstraints = false
        leadingSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        leadingSpacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let trailingSpacer = NSView()
        trailingSpacer.translatesAutoresizingMaskIntoConstraints = false
        trailingSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        trailingSpacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let toolbarStack = NSStackView(views: [backButton, forwardButton, reloadStopButton, leadingSpacer, urlContainer, trailingSpacer, viewSourceButton, viewportButton, darkModeButton, designModeButton, closePaneButton])
        toolbarStack.orientation = .horizontal
        toolbarStack.spacing = 6
        toolbarStack.edgeInsets = NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 8)
        toolbarStack.alignment = .centerY
        toolbarStack.distribution = .fill
        toolbarStack.translatesAutoresizingMaskIntoConstraints = false
        toolbar.addSubview(toolbarStack)

        urlContainer.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        urlContainer.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        // A side panel can be narrower than the field and its buttons.
        let urlFieldMinWidth = urlContainer.widthAnchor.constraint(greaterThanOrEqualToConstant: 240)
        urlFieldMinWidth.priority = .defaultHigh
        urlFieldMaxWidth = urlContainer.widthAnchor.constraint(lessThanOrEqualToConstant: 600)
        urlFieldFill = urlContainer.widthAnchor.constraint(equalTo: toolbar.widthAnchor)
        urlFieldFill.priority = .init(200)
        NSLayoutConstraint.activate([
            backButton.widthAnchor.constraint(equalToConstant: 24),
            forwardButton.widthAnchor.constraint(equalToConstant: 24),
            reloadStopButton.widthAnchor.constraint(equalToConstant: 24),
            darkModeButton.widthAnchor.constraint(equalToConstant: 24),
            designModeButton.widthAnchor.constraint(equalToConstant: 24),
            viewportButton.widthAnchor.constraint(equalToConstant: 24),
            closePaneButton.widthAnchor.constraint(equalToConstant: 24),
            urlFieldMinWidth,
            urlFieldMaxWidth,
            toolbarStack.topAnchor.constraint(equalTo: toolbar.topAnchor),
            toolbarStack.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor),
            toolbarStack.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor),
            toolbarStack.bottomAnchor.constraint(equalTo: toolbar.bottomAnchor),
            urlContainer.heightAnchor.constraint(equalToConstant: 24),
        ])

        // Default Web Browser to Dark Mode on start
        applyWebDarkMode()

        // Error Banner configuration
        errorBanner.wantsLayer = true
        errorBanner.layer?.backgroundColor = KouenDesign.chrome.danger.withAlphaComponent(0.15).cgColor
        errorBanner.translatesAutoresizingMaskIntoConstraints = false

        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        errorLabel.textColor = KouenDesign.chrome.danger
        errorLabel.font = NSFont.systemFont(ofSize: KouenDesign.FontSize.chromeSmall)
        errorLabel.lineBreakMode = .byTruncatingTail
        errorBanner.addSubview(errorLabel)

        errorDismissButton.translatesAutoresizingMaskIntoConstraints = false
        errorDismissButton.title = ""
        errorDismissButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Dismiss")
        errorDismissButton.bezelStyle = .rounded
        errorDismissButton.target = self
        errorDismissButton.action = #selector(dismissErrorBanner)
        errorDismissButton.widthAnchor.constraint(equalToConstant: 16).isActive = true
        errorDismissButton.heightAnchor.constraint(equalToConstant: 16).isActive = true
        errorBanner.addSubview(errorDismissButton)

        NSLayoutConstraint.activate([
            errorLabel.leadingAnchor.constraint(equalTo: errorBanner.leadingAnchor, constant: 8),
            errorLabel.centerYAnchor.constraint(equalTo: errorBanner.centerYAnchor),
            errorLabel.trailingAnchor.constraint(lessThanOrEqualTo: errorDismissButton.leadingAnchor, constant: -8),

            errorDismissButton.trailingAnchor.constraint(equalTo: errorBanner.trailingAnchor, constant: -8),
            errorDismissButton.centerYAnchor.constraint(equalTo: errorBanner.centerYAnchor)
        ])

        webView.translatesAutoresizingMaskIntoConstraints = false
    }

    private func setupTabBar() {
        tabBar.translatesAutoresizingMaskIntoConstraints = false
        tabBar.wantsLayer = true
        KouenDesign.applyTabBarChrome(to: tabBar)

        tabScrollView.translatesAutoresizingMaskIntoConstraints = false
        tabScrollView.hasHorizontalScroller = false
        tabScrollView.hasVerticalScroller = false
        tabScrollView.horizontalScrollElasticity = .none
        tabScrollView.drawsBackground = false
        tabScrollView.documentView = tabBarStack

        tabBarStack.orientation = .horizontal
        tabBarStack.spacing = 1
        tabBarStack.translatesAutoresizingMaskIntoConstraints = false
        tabBarStack.setContentHuggingPriority(.required, for: .horizontal)
        tabBarStack.setContentCompressionResistancePriority(.required, for: .horizontal)
        let clipView = tabScrollView.contentView
        NSLayoutConstraint.activate([
            tabBarStack.leadingAnchor.constraint(equalTo: clipView.leadingAnchor),
            tabBarStack.topAnchor.constraint(equalTo: clipView.topAnchor),
            tabBarStack.bottomAnchor.constraint(equalTo: clipView.bottomAnchor),
            tabBarStack.widthAnchor.constraint(greaterThanOrEqualTo: clipView.widthAnchor),
        ])

        tabNavigationButtons.onSelect = { [weak self] index in self?.selectTab(at: index) }

        tabBar.addSubview(tabScrollView)
        tabBar.addSubview(tabNavigationButtons)

        newTabButton.translatesAutoresizingMaskIntoConstraints = false
        newTabButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "New Tab")?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .medium))
        newTabButton.isBordered = false
        newTabButton.target = self
        newTabButton.action = #selector(addNewTab)
        tabBarStack.addArrangedSubview(newTabButton)

        NSLayoutConstraint.activate([
            tabScrollView.leadingAnchor.constraint(equalTo: tabBar.leadingAnchor, constant: 2),
            tabScrollView.trailingAnchor.constraint(equalTo: tabNavigationButtons.leadingAnchor, constant: -2),
            tabScrollView.topAnchor.constraint(equalTo: tabBar.topAnchor),
            tabScrollView.bottomAnchor.constraint(equalTo: tabBar.bottomAnchor),
            tabNavigationButtons.trailingAnchor.constraint(equalTo: tabBar.trailingAnchor, constant: -4),
            tabNavigationButtons.centerYAnchor.constraint(equalTo: tabBar.centerYAnchor),
        ])

        refreshTabBar()
    }

    private func refreshTabBar() {
        // Remove existing tab views (keep newTabButton)
        for view in tabBarStack.arrangedSubviews where view !== newTabButton {
            tabBarStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        // Add tab buttons
        for (i, tab) in tabs.enumerated() {
            let btn = BrowserTabButton(
                title: tab.title,
                isActive: i == activeTabIndex,
                onSelect: { [weak self] in self?.selectTab(at: i) },
                onClose: { [weak self] in self?.closeTab(at: i) }
            )
            tabBarStack.insertArrangedSubview(btn, at: i)
        }
        sectionChrome?.model.items = tabs.map {
            BrowserTabItem(id: $0.id, title: $0.title, url: $0.webView.url ?? $0.allowedLocalFileURL ?? $0.lastRequestedURL)
        }
        sectionChrome?.model.activeIndex = activeTabIndex
        sectionChrome?.updateList(paneWidth: bounds.width)
        // Always show tab bar (like Chrome/Safari), except when the left list replaces it.
        tabBar.isHidden = sectionChrome?.isListShown ?? false
        onTabsChanged?()
        tabBar.layoutSubtreeIfNeeded()
        tabBarStack.layoutSubtreeIfNeeded()
        if let activeButton = tabBarStack.arrangedSubviews.indices.contains(activeTabIndex)
            ? tabBarStack.arrangedSubviews[activeTabIndex] : nil {
            activeButton.scrollToVisible(activeButton.bounds)
        }
        tabNavigationButtons.update(activeIndex: activeTabIndex, count: tabs.count)
    }

    @objc private func addNewTab() {
        let home = SessionCoordinator.shared.settings.browserHomePage
        createTab(url: URL(string: home) ?? URL(string: "https://www.google.com")!)
    }

    @objc private func toggleWebDarkMode() {
        isWebDarkModeForced.toggle()
        applyWebDarkMode()
        let mode = isWebDarkModeForced ? "Force Dark Mode ON" : "Force Dark Mode OFF"
        Toast.show(mode, in: self)
    }

    private func applyWebDarkMode() {
        darkModeButton.contentTintColor = isWebDarkModeForced ? KouenDesign.chrome.accent : KouenDesign.chrome.textSecondary
        if #available(macOS 10.14, *) {
            webView.appearance = isWebDarkModeForced ? NSAppearance(named: .darkAqua) : nil
        }
        let script = """
        (function() {
            var id = 'kouen-force-dark-mode-style';
            var existing = document.getElementById(id);
            if (\(isWebDarkModeForced ? "true" : "false")) {
                if (!existing) {
                    var style = document.createElement('style');
                    style.id = id;
                    style.innerHTML = `
                        html, body { filter: invert(0.94) hue-rotate(180deg) !important; background-color: #121212 !important; }
                        img, video, iframe, canvas, svg, picture, [style*="background-image"] { filter: invert(1.06) hue-rotate(180deg) !important; }
                    `;
                    (document.head || document.documentElement).appendChild(style);
                }
            } else {
                if (existing) existing.remove();
            }
        })();
        """
        webView.evaluateJavaScript(script, completionHandler: nil)
    }

    @discardableResult
    func createTab(url: URL, configuration: WKWebViewConfiguration? = nil, skipLoad: Bool = false, allowLocalFile: Bool = false) -> WKWebView {
        // A URL we would refuse to load must not leave an empty tab behind: keep the current tab instead.
        let useLocalHTML = !skipLoad && allowLocalFile && url.isFileURL
        if useLocalHTML {
            guard Self.isAllowedLocalHTMLFileURL(url) else {
                showErrorBanner(message: "Blocked unsupported URL scheme 'file' — only http, https, and about:blank are allowed")
                return webView
            }
        } else if !skipLoad && !Self.isAllowedNavigationURL(url) {
            showErrorBanner(message: "Blocked unsupported URL scheme '\(url.scheme ?? "unknown")' — only http, https, and about:blank are allowed")
            return webView
        }
        let isFreshConfiguration = configuration == nil
        let config = configuration ?? WKWebViewConfiguration()
        if isFreshConfiguration {
            config.limitsNavigationsToAppBoundDomains = false
            config.disableExtensibleSSO()
        }
        let initialFrame = webView.bounds.width > 0 ? webView.bounds : NSRect(x: 0, y: 0, width: 800, height: 600)
        let newWeb = KouenWebView(frame: initialFrame, configuration: config)
        newWeb.ignoreWindowOcclusion()
        newWeb.setValue(false, forKey: "drawsBackground")
        newWeb.setValue(NSColor.clear, forKey: "underPageBackgroundColor")
        newWeb.appearance = isWebDarkModeForced ? NSAppearance(named: .darkAqua) : nil
        // Without this, kickCompositorRelayout()'s `guard webView.allowsMagnification`
        // silently no-ops for every tab opened here — the pane's first tab always gets
        // it set (L94/L1339), but a 2nd/3rd+ tab from Cmd+T or window.open never did,
        // leaving it permanently stuck on a black first paint that no reload can fix.
        newWeb.allowsMagnification = true
        newWeb.navigationDelegate = self
        newWeb.uiDelegate = self
        newWeb.translatesAutoresizingMaskIntoConstraints = false
        newWeb.customUserAgent = Self.desktopSafariUserAgent

        let darkModeUserScript = WKUserScript(
            source: """
            (function() {
                function inject() {
                    var id = 'kouen-force-dark-mode-style';
                    if (!document.getElementById(id)) {
                        var style = document.createElement('style');
                        style.id = id;
                        style.innerHTML = `
                            html, body { filter: invert(0.94) hue-rotate(180deg) !important; background-color: #121212 !important; }
                            img, video, iframe, canvas, svg, picture, [style*="background-image"] { filter: invert(1.06) hue-rotate(180deg) !important; }
                        `;
                        (document.head || document.documentElement).appendChild(style);
                    }
                }
                if (document.readyState === 'loading') {
                    document.addEventListener('DOMContentLoaded', inject);
                }
                inject();
            })();
            """,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        if isWebDarkModeForced {
            config.userContentController.addUserScript(darkModeUserScript)
        }

        // A reused configuration (popup/window.open via createWebViewWith) shares its
        // WKUserContentController with the opener tab, which already has these handlers
        // registered — adding "kouenConsoleLog" a second time throws and crashes the app.
        // The injected scripts stay active for the new tab either way since they live on
        // the shared controller, so skipping re-setup here loses nothing.
        if isFreshConfiguration {
            setupConsoleLogRedirection(for: newWeb)
            setupNetworkCapture(for: newWeb)
        }

        let tab = BrowserTab(id: UUID(), webView: newWeb, title: "New Tab")
        tabs.append(tab)
        selectTab(at: tabs.count - 1)
        // skipLoad: true for the createWebViewWith (window.open) path — WKWebView
        // auto-loads navigationAction.request into the view once we return it from that
        // delegate method. Calling .load() ourselves here starts a second, disconnected
        // navigation that severs window.opener (breaks postMessage-based OAuth handoffs).
        if !skipLoad {
            if useLocalHTML {
                _ = loadLocalHTMLFile(url, in: tabs.count - 1)
            } else {
                tabs[tabs.count - 1].lastRequestedURL = url
                newWeb.load(URLRequest(url: url))
            }
        }
        return newWeb
    }

    private var mainStack: NSStackView!

    /// Selects the browser tab that already shows `url`, ignoring query and fragment.
    func selectTab(showing url: URL) -> Bool {
        guard let index = tabs.firstIndex(where: { $0.webView.url?.host == url.host && $0.webView.url?.path == url.path }) else {
            return false
        }
        selectTab(at: index)
        return true
    }

    func selectTab(at index: Int) {
        guard tabs.indices.contains(index) else { return }
        let oldWeb = webView
        let newWeb = tabs[index].webView

        if oldWeb !== newWeb {
            teardownDesignModeIfActive(on: oldWeb)
            designModePopover?.close()
            designModePopover = nil
        }

        activeTabIndex = index

        if oldWeb !== newWeb {
            cancelRetry()
            dismissErrorBanner()
            // Swap webView in the stack
            if let stackIndex = mainStack.arrangedSubviews.firstIndex(of: oldWeb) {
                mainStack.removeArrangedSubview(oldWeb)
                oldWeb.removeFromSuperview()
                newWeb.translatesAutoresizingMaskIntoConstraints = false
                mainStack.insertArrangedSubview(newWeb, at: stackIndex)
                viewportController.pin(newWeb, to: mainStack)
            }
            webView = newWeb
            setupProgressObservation()
            updateReloadStopButton(isLoading: newWeb.isLoading)
            progressLine.setProgress(newWeb.estimatedProgress, isLoading: newWeb.isLoading)
            repaintAfterAttachment()
        }
        urlTextField.stringValue = newWeb.url?.absoluteString ?? tabs[index].allowedLocalFileURL?.absoluteString ?? ""
        updateViewSourceButtonVisibility(for: newWeb.url ?? tabs[index].allowedLocalFileURL)
        refreshTabBar()
        refreshReviewDrawer()
        syncCommentModeToActiveWebView()
    }

    func closeTab(at index: Int) {
        guard tabs.indices.contains(index) else { return }
        guard tabs.count > 1 else {
            closePaneClicked()
            return
        }
        let closedTab = tabs.remove(at: index)
        reviewDraftsByTab.removeValue(forKey: closedTab.id)
        let closedWebView = closedTab.webView
        let newIndex = tabs.firstIndex { $0.webView === webView } ?? min(index, tabs.count - 1)
        // Keep the outgoing view in the stack until selectTab has used its insertion slot.
        selectTab(at: newIndex)
        disposeWebView(closedWebView)
    }

    private func setupConstraints() {
        progressLine.translatesAutoresizingMaskIntoConstraints = false
        let mainStack = NSStackView(views: [tabBar, toolbar, progressLine, errorBanner, webView])
        mainStack.orientation = .vertical
        mainStack.spacing = 0
        mainStack.alignment = .width
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(mainStack)
        self.mainStack = mainStack
        sectionChrome = BrowserSectionChrome(
            in: self, content: mainStack,
            select: { [weak self] in self?.selectTab(at: $0) },
            close: { [weak self] in self?.closeTab(at: $0) },
            newTab: { [weak self] in self?.addNewTab() }
        )

        let errorConstraint = errorBanner.heightAnchor.constraint(equalToConstant: 0)
        errorBannerHeightConstraint = errorConstraint
        errorBanner.isHidden = true

        NSLayoutConstraint.activate([
            mainStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            // `mainStack.alignment = .width` alone doesn't reliably hold arranged rows to
            // the full pane width — they were observed shrinking to content size and
            // drifting off the left edge (NSStackView width-alignment constraints lose out
            // to the row's own internal layout). Pin every row explicitly.
            tabBar.leadingAnchor.constraint(equalTo: mainStack.leadingAnchor),
            tabBar.trailingAnchor.constraint(equalTo: mainStack.trailingAnchor),
            toolbar.leadingAnchor.constraint(equalTo: mainStack.leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: mainStack.trailingAnchor),
            progressLine.leadingAnchor.constraint(equalTo: mainStack.leadingAnchor),
            progressLine.trailingAnchor.constraint(equalTo: mainStack.trailingAnchor),
            errorBanner.leadingAnchor.constraint(equalTo: mainStack.leadingAnchor),
            errorBanner.trailingAnchor.constraint(equalTo: mainStack.trailingAnchor),
            mainStack.bottomAnchor.constraint(equalTo: bottomAnchor),

            tabBar.heightAnchor.constraint(equalToConstant: 28),
            toolbar.heightAnchor.constraint(equalToConstant: 32),
            progressLine.heightAnchor.constraint(equalToConstant: 2),
            errorConstraint
        ])
        viewportController.pin(webView, to: mainStack)
    }

    /// Dresses the pane for the session-first layout. In the side panel, the panel's tab holds Close.
    func showAsSection(isInPanel: Bool) {
        closePaneButton.isHidden = isInPanel
        for button in [backButton, forwardButton, reloadStopButton, viewSourceButton, viewportButton, darkModeButton, designModeButton] {
            button.isPlain = true
        }
        urlFieldMaxWidth.isActive = false
        urlFieldFill.isActive = true
        viewportButton.isHidden = false
        viewportController.onChange = { [weak self] in self?.updateViewportButton() }
        sectionChrome.onPageWidth = { [weak self] in self?.viewportController.setRoom($0) }
        if !isInPanel { sectionChrome.isFullSize = false }
        sectionChrome.show(paneWidth: bounds.width)
        refreshTabBar()
    }

    func showFullSize(_ isFullSize: Bool) {
        sectionChrome.isFullSize = isFullSize
        tabBar.isHidden = sectionChrome.isListShown
    }

    @objc private func viewportClicked() { viewportController.showMenu(from: viewportButton) }

    private func updateViewportButton() {
        let viewport = viewportController.viewport
        viewportButton.setSymbol(
            viewport.symbol(isLandscape: viewportController.isLandscape), accessibilityDescription: viewport.title, pointSize: 11, weight: .medium
        )
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard let sectionChrome else { return }
        sectionChrome.updateList(paneWidth: newSize.width)
        tabBar.isHidden = sectionChrome.isListShown
    }

    private func setupProgressObservation() {
        progressObservation = webView.observe(\.estimatedProgress, options: []) { [weak self] wv, _ in
            DispatchQueue.main.async {
                guard let self, self.isActiveWebView(wv) else { return }
                self.progressLine.setProgress(wv.estimatedProgress, isLoading: wv.isLoading)
            }
        }
        isLoadingObservation = webView.observe(\.isLoading, options: []) { [weak self] wv, _ in
            DispatchQueue.main.async {
                guard let self, self.isActiveWebView(wv) else { return }
                self.updateReloadStopButton(isLoading: wv.isLoading)
                self.progressLine.setProgress(wv.estimatedProgress, isLoading: wv.isLoading)
            }
        }
        titleObservation = webView.observe(\.title, options: [.new]) { [weak self] wv, _ in
            DispatchQueue.main.async {
                self?.updateTabTitle(for: wv)
            }
        }
    }

    private func updateTabTitle(for targetWebView: WKWebView) {
        if let idx = tabs.firstIndex(where: { $0.webView === targetWebView }) {
            let rawTitle = targetWebView.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let fallback = targetWebView.url?.host ?? targetWebView.url?.lastPathComponent ?? ""
            let resolved = !rawTitle.isEmpty ? rawTitle : fallback
            if !resolved.isEmpty && resolved != "New Tab" {
                tabs[idx].title = String(resolved.prefix(20))
                refreshTabBar()
            }
        }
    }

    private func setupConsoleLogRedirection(for webView: WKWebView) {
        let js = """
        (function() {
            \(Self.oauthGuardJS)
            if (window.__kouenConsoleRedirected) return;
            window.__kouenConsoleRedirected = true;
            var levels = ['log', 'info', 'warn', 'error', 'debug'];
            levels.forEach(function(level) {
                var original = console[level];
                console[level] = function() {
                    if (original) {
                        original.apply(console, arguments);
                    }
                    var args = Array.prototype.slice.call(arguments);
                    var msg = args.map(function(arg) {
                        if (typeof arg === 'object') {
                            try { return JSON.stringify(arg); } catch(e) { return String(arg); }
                        }
                        return String(arg);
                    }).join(' ').slice(0, 4000);
                    try {
                        window.webkit.messageHandlers.kouenConsoleLog.postMessage({
                            level: level,
                            message: msg
                        });
                    } catch(e) {}
                };
            });
        })();
        """
        let userScript = WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: false)
        let controller0 = webView.configuration.userContentController
        controller0.addUserScript(userScript)
        controller0.add(WeakScriptMessageHandler(self), name: "kouenConsoleLog")

        // Nested cross-origin iframe (e.g. a claude.ai artifact embed) doesn't get a
        // scrolling-tree node built at initial layout, so wheel scroll silently does
        // nothing until a relayout forces a commit (see kickCompositorRelayout). This
        // in-frame script fires that native relayout on the user's first pointer move
        // over the frame — before they scroll — so the node is committed by the time the
        // first wheel arrives. JS only *signals*; the native side does the fix.
        var kickJS = """
        (function() {
            \(Self.oauthGuardJS)
            if (window.self === window.top) return;   // nested frames only
            if (window.__kouenKickBound) return;
            window.__kouenKickBound = true;
            function kick() {
                try { window.webkit.messageHandlers.kouenCompositorKick.postMessage(1); } catch (e) {}
            }
            // Preemptive: fire as the pointer first crosses the frame, before the scroll.
            // Backstop: the first real wheel gets its own guaranteed shot, so a pre-scroll
            // hover can't consume the one chance that matters. Two one-shots — bounded, no
            // perpetual flicker on continued hovering.
            window.addEventListener('pointermove', kick, { capture: true, passive: true, once: true });
            window.addEventListener('wheel', kick, { capture: true, passive: true, once: true });
        })();
        """
        #if DEBUG
        // Proves from the log file alone whether the kick worked: for each wheel in a
        // nested frame it records the nearest scrollable ancestor's scrollTop before and
        // after the native scroll. moved=false before the kick lands, moved=true after.
        kickJS += """
        (function() {
            \(Self.oauthGuardJS)
            if (window.self === window.top || window.__kouenScrollProbe) return;
            window.__kouenScrollProbe = true;
            window.addEventListener('wheel', function(e) {
                var el = e.target;
                while (el && el.nodeType === 1) {
                    var oy = getComputedStyle(el).overflowY;
                    if ((oy === 'auto' || oy === 'scroll') && el.scrollHeight > el.clientHeight + 1) break;
                    el = el.parentElement;
                }
                var sc = el || document.scrollingElement || document.documentElement;
                var before = sc.scrollTop;
                requestAnimationFrame(function() {
                    console.log('kouen.scrollprobe dy=' + Math.round(e.deltaY) +
                        ' before=' + before + ' after=' + sc.scrollTop +
                        ' moved=' + (sc.scrollTop !== before));
                });
            }, { capture: true, passive: true });
        })();
        """
        #endif
        controller0.addUserScript(WKUserScript(source: kickJS, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        controller0.add(WeakScriptMessageHandler(self), name: "kouenCompositorKick")

        // Design Mode (M3) has no persistent WKUserScript — its overlay/listener script is
        // injected on demand via evaluateJS when the human toggles it on (toggleDesignMode()),
        // not at every document load like console/network capture. Only the message handler
        // (native callback for a click-selection) is registered up front here.
        controller0.add(WeakScriptMessageHandler(self), name: "kouenDesignModeSelect")

        // Page / Artifact comments + cross-frame DOM Element Picker:
        // Zero DOM mutation and no mousemove/click listeners until active.
        // Runs in every frame (including nested cross-origin / srcdoc iframes).
        let commentJS = "(function() {\n\(Self.oauthGuardJS)\n" + #"""
          if (window.__kouenBrowserCommentInstalled) return;
          window.__kouenBrowserCommentInstalled = true;

          var enabled = true;
          var pickerEnabled = false;
          var pill = null;
          var pickerOverlay = null;
          var styleProps = ['color','backgroundColor','fontSize','fontWeight','padding','margin','border','width','height'];

          function collapse(s, maxLen) {
            var out = (s || '').replace(/\s+/g, ' ').trim();
            return out.length > maxLen ? out.slice(0, maxLen) + '…' : out;
          }

          function escapeIdent(s) {
            return (window.CSS && CSS.escape) ? CSS.escape(s) : s.replace(/[^a-zA-Z0-9_-]/g, '\\$&');
          }

          function ensurePill() {
            if (pill) return pill;
            var btn = document.createElement('button');
            btn.type = 'button';
            btn.className = 'kouen-browser-comment-pill';
            btn.textContent = 'Comment';
            btn.setAttribute('aria-label', 'Add comment on selected text');
            btn.style.position = 'fixed';
            btn.style.zIndex = '2147483647';
            btn.style.display = 'none';
            btn.style.padding = '4px 10px';
            btn.style.fontSize = '11px';
            btn.style.fontWeight = '600';
            btn.style.fontFamily = '-apple-system, BlinkMacSystemFont, sans-serif';
            btn.style.borderRadius = '6px';
            btn.style.border = '1px solid rgba(128,128,128,0.45)';
            btn.style.background = '#232328';
            btn.style.color = '#f2f2f5';
            btn.style.boxShadow = '0 4px 12px rgba(0,0,0,0.35)';
            btn.style.cursor = 'pointer';
            btn.addEventListener('mousedown', function(e) {
              // Keep text selection alive until click reads it.
              e.preventDefault();
              e.stopPropagation();
            });
            btn.addEventListener('click', function(e) {
              e.preventDefault();
              e.stopPropagation();
              postSelectionIfAny(true);
              hidePill();
            });
            (document.body || document.documentElement).appendChild(btn);
            pill = btn;
            return btn;
          }

          function hidePill() {
            if (pill) pill.style.display = 'none';
          }

          function nearestHeading(node) {
            var el = node && node.nodeType === 1 ? node : (node ? node.parentElement : null);
            while (el && el !== document.body && el !== document.documentElement) {
              var prev = el.previousElementSibling;
              while (prev) {
                if (/^H[1-6]$/.test(prev.tagName)) {
                  return collapse(prev.textContent, 200);
                }
                var nested = prev.querySelectorAll ? prev.querySelectorAll('h1,h2,h3,h4,h5,h6') : [];
                if (nested.length > 0) {
                  return collapse(nested[nested.length - 1].textContent, 200);
                }
                prev = prev.previousElementSibling;
              }
              if (/^H[1-6]$/.test(el.tagName)) {
                return collapse(el.textContent, 200);
              }
              el = el.parentElement;
            }
            return '';
          }

          function buildUniqueSelector(node) {
            var el = node && node.nodeType === 1 ? node : (node ? node.parentElement : null);
            if (!el || el.nodeType !== 1) return '';
            if (el.id) return ('#' + escapeIdent(el.id)).slice(0, 200);
            var parts = [];
            var cur = el;
            while (cur && cur.nodeType === 1 && cur !== document.documentElement && cur !== document.body && parts.length < 6) {
              if (cur.id) {
                parts.unshift('#' + escapeIdent(cur.id));
                break;
              }
              var part = (cur.tagName || '').toLowerCase();
              var rawClass = (typeof cur.className === 'string') ? cur.className : (cur.getAttribute('class') || '');
              var cls = rawClass.split(/\s+/).filter(function(c) { return c && c.indexOf('__kouen') !== 0 && c.indexOf('kouen-browser-') !== 0; }).slice(0, 2);
              if (cls.length) part += '.' + cls.map(escapeIdent).join('.');
              var parent = cur.parentElement;
              if (parent) {
                var sameTag = Array.prototype.filter.call(parent.children, function(ch) { return ch.tagName === cur.tagName; });
                if (sameTag.length > 1) {
                  part += ':nth-of-type(' + (sameTag.indexOf(cur) + 1) + ')';
                }
              }
              parts.unshift(part);
              cur = parent;
            }
            return (parts.length ? parts.join(' > ') : (el.tagName || '').toLowerCase()).slice(0, 200);
          }

          function readElementStyles(el) {
            var cs = getComputedStyle(el);
            var styles = {};
            styleProps.forEach(function(p) { styles[p] = cs[p]; });
            return styles;
          }

          function clearDesignRefs() {
            document.querySelectorAll('[data-kouen-design-ref]').forEach(function(n) {
              n.removeAttribute('data-kouen-design-ref');
            });
          }

          function ensurePickerOverlay() {
            if (pickerOverlay) return pickerOverlay;
            var ov = document.createElement('div');
            ov.id = '__kouenDesignOverlay';
            ov.style.cssText = 'position:fixed;pointer-events:none;z-index:2147483647;' +
              'border:2px solid #2563eb;background:rgba(37,99,235,0.08);display:none;';
            document.documentElement.appendChild(ov);
            pickerOverlay = ov;
            return ov;
          }

          function onPickerMove(e) {
            if (!pickerEnabled || !e.target || e.target.nodeType !== 1) return;
            var ov = ensurePickerOverlay();
            var r = e.target.getBoundingClientRect();
            ov.style.display = 'block';
            ov.style.left = r.x + 'px';
            ov.style.top = r.y + 'px';
            ov.style.width = r.width + 'px';
            ov.style.height = r.height + 'px';
          }

          function onPickerClick(e) {
            if (!pickerEnabled || !e.target || e.target.nodeType !== 1) return;
            e.preventDefault();
            e.stopPropagation();
            clearDesignRefs();
            var el = e.target;
            var cleanHTML = collapse(el.outerHTML, 240);
            el.setAttribute('data-kouen-design-ref', '1');
            var info = {
              tag: (el.tagName || '').toLowerCase(),
              id: el.id || '',
              className: (typeof el.className === 'string') ? el.className : (el.getAttribute('class') || ''),
              styles: readElementStyles(el),
              selectorPath: buildUniqueSelector(el),
              textPreview: collapse(el.innerText || el.textContent, 120),
              htmlSnippet: cleanHTML,
              heading: nearestHeading(el),
              url: String(window.location.href || '').slice(0, 2000)
            };
            setPickerEnabledLocal(false);
            var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.kouenDesignModeSelect;
            if (handler) {
              handler.postMessage(info);
            }
          }

          function setPickerEnabledLocal(active) {
            var next = Boolean(active);
            if (next === pickerEnabled) return;
            pickerEnabled = next;
            if (pickerEnabled) {
              hidePill();
              ensurePickerOverlay();
              document.addEventListener('mousemove', onPickerMove, true);
              document.addEventListener('click', onPickerClick, true);
            } else {
              document.removeEventListener('mousemove', onPickerMove, true);
              document.removeEventListener('click', onPickerClick, true);
              if (pickerOverlay) {
                pickerOverlay.remove();
                pickerOverlay = null;
              }
            }
          }

          function selectionPayload(includeMetadata) {
            var sel = window.getSelection();
            if (!sel || sel.isCollapsed || sel.rangeCount === 0) return null;
            var quote = (sel.toString() || '').trim().slice(0, 1000);
            if (!quote) return null;
            var range = sel.getRangeAt(0);
            var startEl = range.startContainer && range.startContainer.nodeType === 1
              ? range.startContainer
              : (range.startContainer ? range.startContainer.parentElement : null);
            return {
              url: includeMetadata ? String(window.location.href || '').slice(0, 2000) : '',
              quote: quote,
              heading: includeMetadata ? (nearestHeading(range.startContainer) || null) : null,
              selector: includeMetadata ? (buildUniqueSelector(range.startContainer) || null) : null,
              htmlSnippet: (includeMetadata && startEl) ? collapse(startEl.outerHTML, 240) : null,
              rect: range.getBoundingClientRect()
            };
          }

          function updatePill() {
            if (!enabled || pickerEnabled) { hidePill(); return; }
            var sel = window.getSelection();
            if (!sel || sel.isCollapsed) { hidePill(); return; }
            var payload = selectionPayload(false);
            if (!payload || !payload.rect || (payload.rect.width === 0 && payload.rect.height === 0)) {
              hidePill();
              return;
            }
            var btn = ensurePill();
            var top = Math.max(8, payload.rect.top - 32);
            var left = Math.min(Math.max(8, payload.rect.right - 74), Math.max(8, window.innerWidth - 96));
            btn.style.top = top + 'px';
            btn.style.left = left + 'px';
            btn.style.display = 'inline-block';
          }

          function broadcastToChildFrames(msg) {
            var frames = window.frames || [];
            for (var i = 0; i < frames.length; i++) {
              try {
                frames[i].postMessage(msg, '*');
              } catch (e) {}
            }
          }

          function postSelectionIfAny(isDirect) {
            var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.kouenBrowserComment;
            var payload = selectionPayload(true);
            if (payload && handler) {
              handler.postMessage({
                url: payload.url,
                quote: payload.quote,
                heading: payload.heading,
                selector: payload.selector,
                htmlSnippet: payload.htmlSnippet,
                source: isDirect ? 'pill' : 'shortcut'
              });
              return true;
            }
            if (!isDirect) broadcastToChildFrames({ __kouen: 'requestComment' });
            return false;
          }

          window.__kouenSetBrowserCommentEnabled = function(value) {
            enabled = Boolean(value);
            if (!enabled) hidePill();
            broadcastToChildFrames({ __kouen: 'setCommentEnabled', enabled: enabled });
            return enabled;
          };

          window.__kouenSetElementPickerEnabled = function(value, clearRefs) {
            var next = Boolean(value);
            setPickerEnabledLocal(next);
            if (clearRefs) clearDesignRefs();
            broadcastToChildFrames({ __kouen: 'setElementPicker', enabled: next, clearRefs: Boolean(clearRefs) });
            return next;
          };

          window.__kouenApplyElementStyle = function(prop, value) {
            var el = document.querySelector('[data-kouen-design-ref]');
            if (el) {
              el.style[prop] = value;
            }
            broadcastToChildFrames({ __kouen: 'applyElementStyle', prop: prop, value: value });
          };

          window.__kouenTriggerBrowserComment = function() {
            return postSelectionIfAny(false);
          };

          function schedulePillUpdate() {
            if (!enabled || pickerEnabled) { hidePill(); return; }
            var sel = window.getSelection();
            if (!sel || sel.isCollapsed) { hidePill(); return; }
            setTimeout(updatePill, 0);
          }

          document.addEventListener('mouseup', schedulePillUpdate, true);
          document.addEventListener('keyup', schedulePillUpdate, true);
          document.addEventListener('selectionchange', function() {
            var sel = window.getSelection();
            if (!sel || sel.isCollapsed) hidePill();
          });
          window.addEventListener('scroll', hidePill, true);

          window.addEventListener('message', function(event) {
            if (!event || !event.data) return;
            if (event.data.__kouen === 'requestComment') {
              postSelectionIfAny(false);
            } else if (event.data.__kouen === 'setCommentEnabled') {
              enabled = Boolean(event.data.enabled);
              if (!enabled) hidePill();
              broadcastToChildFrames({ __kouen: 'setCommentEnabled', enabled: enabled });
            } else if (event.data.__kouen === 'setElementPicker') {
              setPickerEnabledLocal(Boolean(event.data.enabled));
              if (event.data.clearRefs) clearDesignRefs();
              broadcastToChildFrames({ __kouen: 'setElementPicker', enabled: Boolean(event.data.enabled), clearRefs: Boolean(event.data.clearRefs) });
            } else if (event.data.__kouen === 'applyElementStyle') {
              var el = document.querySelector('[data-kouen-design-ref]');
              if (el && event.data.prop) el.style[event.data.prop] = event.data.value;
              broadcastToChildFrames({ __kouen: 'applyElementStyle', prop: event.data.prop, value: event.data.value });
            }
          }, false);
        })();
        """#
        controller0.addUserScript(WKUserScript(source: commentJS, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        controller0.add(WeakScriptMessageHandler(self), name: "kouenBrowserComment")
    }

    // WebKit's async scrolling thread doesn't build a scrolling-tree node for a nested
    // cross-origin iframe's scrollable content at initial layout, so wheel scrolling (which
    // runs through the scrolling thread) does nothing — while dragging the scrollbar works,
    // since that path runs in the web process where the RenderLayer *is* scrollable. A scale
    // change forces a scrolling-tree commit that builds the node; that's why a manual pinch
    // fixes it. Real Safari and the top-level document don't need this — only nested frames.
    // We replicate the pinch at the AppKit level: nudge magnification, then revert once the
    // commit has run so the zoom is imperceptible. Triggered by the in-frame script above on
    // the user's first pointer move over the frame (see setupConsoleLogRedirection), so it
    // fires only when a nested frame exists and its content is laid out — not on a blind
    // timer. P35 investigation, 2026-07-06, see agent-memory/knowledge/ui/browser-pane.md.
    private func kickCompositorRelayout(for webView: WKWebView) {
        guard !isDisposed, !inLiveResize, webView.allowsMagnification else { return }
        let key = ObjectIdentifier(webView)
        let inFlight = compositorKicks[key]
        let base = inFlight?.base ?? webView.magnification
        if let inFlight {
            inFlight.restore.cancel()
            // Reset to base first so the subsequent +0.01 is a real delta for WebKit
            // rather than being coalesced as a no-op if a prior kick was in flight.
            webView.setMagnification(base, centeredAt: .zero)
        }
        // Delta must clear WebKit's internal rounding so the scale change is actually
        // applied (a sub-pixel nudge can be coalesced into a no-op that never commits).
        webView.setMagnification(base + 0.01, centeredAt: .zero)
        let workItem = DispatchWorkItem { [weak self, weak webView] in
            webView?.setMagnification(base, centeredAt: .zero)
            self?.compositorKicks[key] = nil
        }
        compositorKicks[key] = (base, workItem)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: workItem)
    }

    /// Body-capture gate for fetch responses: skip streams (text/event-stream never ends) and bodies
    /// with no Content-Length or one over 1 MB, so a clone is never buffered whole. Kept as JS source
    /// so the unit test can run the exact function the page runs.
    static let networkCaptureDecisionJS = """
    function __kouenShouldCaptureBody(contentType, contentLength) {
        if (contentType && String(contentType).toLowerCase().indexOf('text/event-stream') !== -1) return false;
        var n = contentLength === null || contentLength === undefined ? NaN : Number(contentLength);
        return isFinite(n) && n <= 1048576;
    }
    """

    static let maxConsoleLineLength = 4000

    /// One page log call can carry megabytes; cap it before it is stored, logged and snapshotted.
    static func consoleLogLine(level: String, text: String) -> String {
        "[\(level.uppercased())] \(text.prefix(maxConsoleLineLength))"
    }

    private func setupNetworkCapture(for webView: WKWebView) {
        let js = """
        (function() {
            \(Self.oauthGuardJS)
            \(Self.networkCaptureDecisionJS)
            if (window.__kouenNetworkCaptured) return;
            window.__kouenNetworkCaptured = true;
            window.__kouenNetwork = [];
            window.__kouenNetworkSeq = 0;
            // Cap the ring so a long-lived polling/streaming page can't grow this array without
            // bound (each entry holds up to 2 KB request + 4 KB response). Mirrors the console cap.
            var __cap = function() { while (window.__kouenNetwork.length > 500) window.__kouenNetwork.shift(); };
            var _fetch = window.fetch;
            window.fetch = function(input, init) {
                var url = typeof input === 'string' ? input : (input.url || String(input));
                var method = (init && init.method) || (typeof input === 'object' && input.method) || 'GET';
                var reqBody = (init && init.body) ? String(init.body).slice(0, 2000) : null;
                var t0 = Date.now();
                var entry = { id: 'r' + (++window.__kouenNetworkSeq), url: url, method: method, requestBody: reqBody, timestamp: t0 / 1000 };
                window.__kouenNetwork.push(entry); __cap();
                return _fetch.apply(this, arguments).then(function(res) {
                    entry.status = res.status;
                    entry.duration = (Date.now() - t0) / 1000;
                    if (!__kouenShouldCaptureBody(res.headers.get('content-type'), res.headers.get('content-length')) || !res.body) return res;
                    // Read at most 4 KB then cancel, so the clone never buffers the whole stream.
                    var reader = res.clone().body.getReader(), dec = new TextDecoder(), got = '';
                    (function pump() {
                        return reader.read().then(function(r) {
                            if (r.done) { entry.responseBody = got.slice(0, 4000); return; }
                            got += dec.decode(r.value, { stream: true });
                            if (got.length >= 4000) { entry.responseBody = got.slice(0, 4000); return reader.cancel(); }
                            return pump();
                        });
                    })().catch(function(){});
                    return res;
                }).catch(function(e) { entry.status = 0; throw e; });
            };
            var _open = XMLHttpRequest.prototype.open;
            var _send = XMLHttpRequest.prototype.send;
            XMLHttpRequest.prototype.open = function(method, url) {
                this.__kouenMethod = method;
                this.__kouenUrl = url;
                this.__kouenT0 = Date.now();
                return _open.apply(this, arguments);
            };
            XMLHttpRequest.prototype.send = function(body) {
                var entry = { id: 'r' + (++window.__kouenNetworkSeq), url: this.__kouenUrl || '', method: this.__kouenMethod || 'GET', requestBody: body ? String(body).slice(0, 2000) : null, timestamp: (this.__kouenT0 || Date.now()) / 1000 };
                window.__kouenNetwork.push(entry); __cap();
                this.addEventListener('load', function() {
                    entry.status = this.status;
                    entry.duration = (Date.now() - (this.__kouenT0 || Date.now())) / 1000;
                    entry.responseBody = this.responseText ? this.responseText.slice(0, 4000) : null;
                });
                return _send.apply(this, arguments);
            };
        })();
        """
        let userScript = WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: false)
        webView.configuration.userContentController.addUserScript(userScript)
    }

    public func cookies() async -> [BrowserCookie] {
        let pageURL = webView.url
        return await withCheckedContinuation { continuation in
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                let result = Self.filterCookies(cookies, forPageURL: pageURL)
                continuation.resume(returning: result)
            }
        }
    }

    static func filterCookies(_ cookies: [HTTPCookie], forPageURL pageURL: URL?) -> [BrowserCookie] {
        guard let pageURL,
              let host = pageURL.host?.lowercased(),
              !host.isEmpty else { return [] }
        let isHTTPS = pageURL.scheme?.lowercased() == "https"
        let requestPath = pageURL.path.isEmpty ? "/" : pageURL.path
        return cookies.compactMap { c in
            if c.isSecure && !isHTTPS {
                return nil
            }
            let cookieDomain = c.domain.lowercased()
            let domainMatches: Bool
            if cookieDomain.hasPrefix(".") {
                let bare = String(cookieDomain.dropFirst())
                domainMatches = !bare.isEmpty && (host == bare || host.hasSuffix(".\(bare)"))
            } else {
                domainMatches = (host == cookieDomain)
            }
            guard domainMatches else { return nil }
            guard cookiePathMatches(cookiePath: c.path, requestPath: requestPath) else { return nil }
            return BrowserCookie(
                name: c.name,
                value: c.isHTTPOnly ? "" : c.value,
                domain: c.domain,
                path: c.path,
                expires: c.expiresDate?.timeIntervalSince1970,
                isSecure: c.isSecure,
                isHTTPOnly: c.isHTTPOnly
            )
        }
    }

    /// RFC 6265 Section 5.1.4 path-match.
    private static func cookiePathMatches(cookiePath: String, requestPath: String) -> Bool {
        let normalizedCookiePath = cookiePath.isEmpty ? "/" : cookiePath
        if requestPath == normalizedCookiePath {
            return true
        }
        guard requestPath.hasPrefix(normalizedCookiePath) else {
            return false
        }
        let remainder = requestPath.dropFirst(normalizedCookiePath.count)
        return normalizedCookiePath.hasSuffix("/") || remainder.first == "/"
    }

    public func storage(type: String) async throws -> [String: String] {
        let store = type == "session" ? "sessionStorage" : "localStorage"
        let json = try await evaluateJS("""
        (function(){
          var result={};
          var s=window[\(store == "localStorage" ? "'localStorage'" : "'sessionStorage'")];
          for(var i=0;i<s.length;i++){var k=s.key(i);result[k]=s.getItem(k);}
          return JSON.stringify(result);
        })()
        """)
        guard let data = json.data(using: .utf8) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    public func networkRequests() async throws -> [BrowserNetworkEntry] {
        let json = try await evaluateJS("JSON.stringify(window.__kouenNetwork || [])")
        guard let data = json.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([BrowserNetworkEntry].self, from: data)) ?? []
    }

    /// Cross-frame Element Picker lives inside `commentJS` (`forMainFrameOnly: false`)
    /// so hovering/picking works in both the main document and nested `srcdoc` / cross-origin iframes.
    private static let designModeStyleProps = [
        "color", "backgroundColor", "fontSize", "fontWeight", "padding", "margin", "border", "width", "height",
    ]

    struct DesignModeElementInfo: Codable {
        let tag: String
        let id: String
        let className: String
        let styles: [String: String]
        let selectorPath: String?
        let textPreview: String?
        let htmlSnippet: String?
        let heading: String?
        let url: String?

        init(
            tag: String,
            id: String,
            className: String,
            styles: [String: String],
            selectorPath: String? = nil,
            textPreview: String? = nil,
            htmlSnippet: String? = nil,
            heading: String? = nil,
            url: String? = nil
        ) {
            self.tag = tag
            self.id = id
            self.className = className
            self.styles = styles
            self.selectorPath = selectorPath
            self.textPreview = textPreview
            self.htmlSnippet = htmlSnippet
            self.heading = heading
            self.url = url
        }
    }

    private func configureNavigationButton(_ button: SoftIconButton, symbolName: String, action: Selector) {
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setSymbol(symbolName, accessibilityDescription: nil, pointSize: 11, weight: .medium)
        button.target = self
        button.action = action
        button.widthAnchor.constraint(equalToConstant: 20).isActive = true
        button.heightAnchor.constraint(equalToConstant: 20).isActive = true
    }

    // MARK: - Actions

    @objc func closePaneClicked() {
        teardownDesignModeIfActive()
        NSLog("BROWSER_DEBUG: closePaneClicked, onClosePaneRequested=%d", onClosePaneRequested != nil ? 1 : 0)
        if let cb = onClosePaneRequested {
            cb()
        } else {
            // Fallback: remove from pane tree via coordinator
            SessionCoordinator.shared.splitPaneCoordinator.closeBrowserPane(paneID: paneID)
        }
    }

    @objc private func viewSourceClicked() {
        guard let url = webView.url, url.isFileURL else { return }
        onViewSourceRequested?(url)
    }

    @objc private func copyURLClicked() {
        guard let url = webView.url else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        Toast.show("URL copied", in: self)
    }

    // MARK: - Page / Artifact Comments

    private var activeReviewDraft: BrowserReviewDraft {
        guard let tab = activeTab else { return fallbackReviewDraft }
        if let existing = reviewDraftsByTab[tab.id] { return existing }
        let created = BrowserReviewDraft()
        reviewDraftsByTab[tab.id] = created
        return created
    }

    @objc internal func commentButtonClicked() {
        setCommentModeEnabled(!isCommentModeEnabled)
    }

    func setCommentModeEnabled(_ enabled: Bool) {
        isCommentModeEnabled = enabled
        commentButton.contentTintColor = enabled ? KouenDesign.chrome.accent : KouenDesign.chrome.textSecondary
        commentButton.toolTip = enabled
            ? "Comment Mode ON — select text to comment, click to pause, or press ⌥⌘M"
            : "Comment Mode OFF — click to enable floating pill, or press ⌥⌘M"
        syncCommentModeToActiveWebView()
        Toast.show(enabled ? "Comment Mode ON (select text or ⌥⌘M)" : "Comment Mode OFF (⌥⌘M still works)", in: self)
    }

    private func syncCommentModeToActiveWebView() {
        let value = isCommentModeEnabled ? "true" : "false"
        Task { @MainActor [weak self] in
            _ = try? await self?.evaluateJS("window.__kouenSetBrowserCommentEnabled && window.__kouenSetBrowserCommentEnabled(\(value))")
        }
    }

    func triggerCommentShortcut() {
        pendingCommentFallbackTask?.cancel()
        awaitingCommentReply = true
        let fallbackURL = webView.url?.absoluteString ?? urlTextField.stringValue
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = try? await self.evaluateJS("window.__kouenTriggerBrowserComment && window.__kouenTriggerBrowserComment()")
        }
        pendingCommentFallbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !Task.isCancelled, self.awaitingCommentReply else { return }
            self.awaitingCommentReply = false
            self.handleBrowserCommentSelection(BrowserReviewSelection.general(url: fallbackURL))
        }
    }

    private func resolvedPageURL(from raw: String?) -> String {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (trimmed.isEmpty || trimmed == "about:srcdoc")
            ? (webView.url?.absoluteString ?? "")
            : trimmed
    }

    private func handleBrowserCommentMessage(_ body: Any) {
        guard let dict = body as? [String: Any],
              let quote = dict["quote"] as? String else { return }
        let url = resolvedPageURL(from: dict["url"] as? String)
        let heading = dict["heading"] as? String
        let selector = dict["selector"] as? String
        let htmlSnippet = dict["htmlSnippet"] as? String
        let source = dict["source"] as? String
        let selection = BrowserReviewSelection(
            url: url,
            quote: quote,
            heading: heading,
            selector: selector,
            htmlSnippet: htmlSnippet
        )
        // Accept direct floating-pill clicks anytime; for ⌥⌘M broadcasts, first reply wins.
        guard source == "pill" || awaitingCommentReply || onRequestCommentForTest != nil else { return }
        pendingCommentFallbackTask?.cancel()
        pendingCommentFallbackTask = nil
        awaitingCommentReply = false
        handleBrowserCommentSelection(selection)
    }

    private func handleBrowserCommentSelection(_ selection: BrowserReviewSelection) {
        if let hook = onRequestCommentForTest {
            hook(selection)
            return
        }
        reviewStatusMessage = ""
        activeReviewDraft.beginComment(selection: selection)
        refreshReviewDrawer()
    }

    private func makeReviewDrawerView() -> BrowserReviewDrawerView {
        let draft = activeReviewDraft
        return BrowserReviewDrawerView(
            paneID: paneID,
            draft: draft,
            isSending: isSendingReviewComment,
            isElementPickerActive: isDesignModeActive,
            statusMessage: reviewStatusMessage,
            onToggleElementPicker: { [weak self] in
                self?.designModeClicked()
            },
            onEditDOMStyles: { [weak self] in
                guard let self, let info = self.designModeCurrentInfo else { return }
                self.showDesignModePopover(for: info)
            },
            onAdd: { [weak self] body in
                guard let self else { return }
                if draft.addNote(body: body) {
                    self.reviewStatusMessage = ""
                }
                self.refreshReviewDrawer()
            },
            onCancelComposing: { [weak self] in
                draft.cancelComposing()
                self?.designModePopover?.close()
                self?.designModePopover = nil
                self?.refreshReviewDrawer()
            },
            onSend: { [weak self] target in
                await self?.sendBrowserComments(to: target)
            },
            onVisibilityChange: { [weak self] in
                self?.refreshReviewDrawer()
            }
        )
    }

    private func refreshReviewDrawer() {
        let draft = activeReviewDraft
        let shouldShow = draft.isComposing || !draft.notes.isEmpty
        guard shouldShow else {
            reviewDrawerHost?.isHidden = true
            return
        }
        let view = makeReviewDrawerView()
        let host: NSHostingView<BrowserReviewDrawerView>
        if let existing = reviewDrawerHost {
            existing.rootView = view
            host = existing
        } else {
            let created = NSHostingView(rootView: view)
            created.translatesAutoresizingMaskIntoConstraints = false
            created.sizingOptions = [.intrinsicContentSize]
            mainStack.addArrangedSubview(created)
            NSLayoutConstraint.activate([
                created.leadingAnchor.constraint(equalTo: mainStack.leadingAnchor),
                created.trailingAnchor.constraint(equalTo: mainStack.trailingAnchor),
                created.heightAnchor.constraint(lessThanOrEqualToConstant: 260),
            ])
            reviewDrawerHost = created
            host = created
        }
        host.isHidden = false
        host.invalidateIntrinsicContentSize()
    }

    private func sendBrowserComments(to target: ReviewAgentTarget) async {
        guard !isSendingReviewComment else { return }
        isSendingReviewComment = true
        refreshReviewDrawer()
        defer {
            isSendingReviewComment = false
            refreshReviewDrawer()
        }

        let liveTargets = DocumentReviewTargetResolver.targets(
            in: SessionCoordinator.shared.snapshot,
            owner: .browserPane(paneID)
        )
        let allowed = Set(liveTargets.filter { $0.id == target.id && $0.agentPID == target.agentPID }.map(\.id))
        let result = await activeReviewDraft.send(to: target.id, allowed: allowed) { surfaceID, text in
            await ReviewAgentDelivery.send(text, to: surfaceID)
        }
        switch result {
        case .sent:
            reviewStatusMessage = "Sent to \(target.title)"
        case .unavailable:
            reviewStatusMessage = "Could not send. Check that the agent is still idle."
        case .deliveryFailed:
            reviewStatusMessage = "Could not send. Comments are still available."
        }
    }

    // MARK: - Unified DOM Element Picker & Live CSS (C + B)

    @objc private func designModeClicked() {
        if isDesignModeActive {
            teardownDesignModeIfActive()
            return
        }
        isDesignModeActive = true
        designModeButton.contentTintColor = KouenDesign.chrome.accent
        refreshReviewDrawer()
        Task { @MainActor [weak self] in
            // Clear stale data-kouen-design-ref markers across all frames before starting a new pick.
            _ = try? await self?.evaluateJS("window.__kouenSetElementPickerEnabled && window.__kouenSetElementPickerEnabled(true, true)")
        }
    }

    /// Toggle-off, pane close, or tab switch — always safe to call even when already off.
    private func teardownDesignModeIfActive(on targetWebView: WKWebView? = nil) {
        guard isDesignModeActive else { return }
        let webToTeardown = targetWebView ?? webView
        isDesignModeActive = false
        designModeButton.contentTintColor = KouenDesign.chrome.textSecondary
        designModePopover?.close()
        designModePopover = nil
        refreshReviewDrawer()
        webToTeardown.evaluateJavaScript(
            "window.__kouenSetElementPickerEnabled && window.__kouenSetElementPickerEnabled(false, true)",
            completionHandler: nil
        )
    }

    private func handleDesignModeSelection(_ body: Any) {
        guard isDesignModeActive,
              JSONSerialization.isValidJSONObject(body),
              let data = try? JSONSerialization.data(withJSONObject: body),
              let info = try? JSONDecoder().decode(DesignModeElementInfo.self, from: data)
        else { return }
        isDesignModeActive = false
        designModeButton.contentTintColor = KouenDesign.chrome.textSecondary
        Task { @MainActor [weak self] in
            // Turn off picker overlay across all frames while keeping data-kouen-design-ref for live CSS edits.
            _ = try? await self?.evaluateJS("window.__kouenSetElementPickerEnabled && window.__kouenSetElementPickerEnabled(false, false)")
        }
        pinElementToComments(info)
    }

    private func pinElementToComments(_ info: DesignModeElementInfo) {
        designModeOriginalStyles = info.styles
        designModeCurrentStyles = info.styles
        designModeCurrentInfo = info
        designModeCurrentSelector = Self.cssSelector(for: info)
        designModeCurrentURL = resolvedPageURL(from: info.url)
        Self.lastDesignModeInfo = [
            "selector": designModeCurrentSelector,
            "selectorPath": info.selectorPath ?? "",
            "tag": info.tag,
            "id": info.id,
            "className": info.className,
            "textPreview": info.textPreview ?? "",
            "htmlSnippet": info.htmlSnippet ?? "",
            "heading": info.heading ?? "",
            "url": designModeCurrentURL,
            "styles": info.styles
        ]
        designModePopover?.close()
        designModePopover = nil

        let cssBlock = Self.formatDesignModeCSSBlock(
            selector: designModeCurrentSelector,
            originalStyles: designModeOriginalStyles,
            currentStyles: designModeCurrentStyles,
            includeOnlyChangedIfAny: true
        )
        let selection = BrowserReviewSelection(
            url: designModeCurrentURL,
            quote: info.textPreview ?? "",
            heading: info.heading,
            selector: designModeCurrentSelector,
            htmlSnippet: info.htmlSnippet,
            styles: info.styles,
            cssDiff: cssBlock,
            isElementPin: true
        )
        if let hook = onRequestCommentForTest {
            hook(selection)
            return
        }
        reviewStatusMessage = ""
        activeReviewDraft.beginComment(selection: selection)
        refreshReviewDrawer()
    }

    private func showDesignModePopover(for info: DesignModeElementInfo) {
        designModePopover?.close()
        let targets = DocumentReviewTargetResolver.targets(
            in: SessionCoordinator.shared.snapshot,
            owner: .browserPane(paneID)
        )
        let title = designModeCurrentSelector
        let subtitle = Self.designModeSubtitle(info: info, pageURL: designModeCurrentURL)

        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = DesignModePopoverViewController(
            title: title,
            subtitle: subtitle,
            properties: Self.designModeStyleProps,
            styles: designModeCurrentStyles,
            targets: targets,
            onStyleChanged: { [weak self] prop, value in self?.applyLiveStyle(prop: prop, value: value) },
            onCopyCSS: { [weak self] in self?.copyDesignModeCSS() },
            onPromptAgent: { [weak self] target in self?.promptAgentWithDesignModeCSS(to: target) }
        )
        popover.show(relativeTo: designModeButton.bounds, of: designModeButton, preferredEdge: .maxY)
        designModePopover = popover
    }

    static func designModeSubtitle(info: DesignModeElementInfo, pageURL: String) -> String {
        var parts: [String] = []
        if let text = info.textPreview?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            parts.append("\"\(text)\"")
        }
        if let heading = info.heading?.trimmingCharacters(in: .whitespacesAndNewlines),
           !heading.isEmpty,
           heading != info.textPreview?.trimmingCharacters(in: .whitespacesAndNewlines) {
            parts.append("section \"\(heading)\"")
        }
        let displayURL = compactURLDisplay(pageURL)
        if !displayURL.isEmpty {
            parts.append(displayURL)
        }
        return parts.joined(separator: " · ")
    }

    private static func compactURLDisplay(_ urlString: String) -> String {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else { return trimmed }
        if let host = url.host {
            let path = url.path == "/" ? "" : url.path
            return host + path
        }
        return trimmed
    }

    static func liveStyleScript(prop: String, value: String) -> String? {
        guard designModeStyleProps.contains(prop) else { return nil }
        let propLiteral = DaemonSyncService.jsStringLiteral(prop)
        let valueLiteral = DaemonSyncService.jsStringLiteral(value)
        return "if (typeof window !== 'undefined' && window.__kouenApplyElementStyle) { window.__kouenApplyElementStyle(\(propLiteral), \(valueLiteral)); } else { var el=document.querySelector('[data-kouen-design-ref]'); if(el) el.style.\(prop) = \(valueLiteral); }"
    }

    func applyLiveStyle(prop: String, value: String) {
        guard let script = Self.liveStyleScript(prop: prop, value: value) else { return }
        designModeCurrentStyles[prop] = value
        let cssDiff = Self.formatDesignModeCSSBlock(
            selector: designModeCurrentSelector,
            originalStyles: designModeOriginalStyles,
            currentStyles: designModeCurrentStyles,
            includeOnlyChangedIfAny: true
        )
        activeReviewDraft.updateComposerStyles(styles: designModeCurrentStyles, cssDiff: cssDiff)
        Task { @MainActor [weak self] in
            _ = try? await self?.evaluateJS(script)
        }
    }

    static func formatDesignModeCSSBlock(
        selector: String,
        originalStyles: [String: String],
        currentStyles: [String: String],
        includeOnlyChangedIfAny: Bool = true
    ) -> String {
        let changedProps = designModeStyleProps.filter { prop in
            guard let cur = currentStyles[prop] else { return false }
            return cur != originalStyles[prop]
        }
        let propsToEmit = (includeOnlyChangedIfAny && !changedProps.isEmpty) ? changedProps : designModeStyleProps
        let body = propsToEmit
            .compactMap { prop -> String? in
                guard let value = currentStyles[prop] else { return nil }
                let cssProp = cssPropertyName(prop)
                if !changedProps.isEmpty, let prev = originalStyles[prop], prev != value {
                    return "  \(cssProp): \(value); /* was: \(prev) */"
                }
                return "  \(cssProp): \(value);"
            }
            .joined(separator: "\n")
        let safeSelector = selector.isEmpty ? ".selected-element" : selector
        return "\(safeSelector) {\n\(body)\n}"
    }

    static func formatDesignModePrompt(
        info: DesignModeElementInfo,
        selector: String,
        pageURL: String,
        originalStyles: [String: String],
        currentStyles: [String: String]
    ) -> String {
        let safeSelector = selector.isEmpty ? ".selected-element" : selector
        var lines: [String] = ["[Design Mode Style Update]"]
        let trimmedURL = pageURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedURL.isEmpty {
            lines.append("Page: \(trimmedURL)")
        }
        let text = info.textPreview?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let heading = info.heading?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !heading.isEmpty, heading != text {
            lines.append("Section: \"\(heading)\"")
        }
        lines.append("Target Element: `\(safeSelector)`")
        if !text.isEmpty {
            lines.append("Text: \"\(text)\"")
        }
        if let snippet = info.htmlSnippet?.trimmingCharacters(in: .whitespacesAndNewlines), !snippet.isEmpty {
            lines.append("HTML:")
            lines.append("```html")
            lines.append(snippet)
            lines.append("```")
        }
        let cssBlock = formatDesignModeCSSBlock(
            selector: safeSelector,
            originalStyles: originalStyles,
            currentStyles: currentStyles,
            includeOnlyChangedIfAny: true
        )
        let hasChanges = designModeStyleProps.contains { prop in
            currentStyles[prop] != nil && currentStyles[prop] != originalStyles[prop]
        }
        lines.append(hasChanges ? "Updated CSS (changed properties only):" : "Current CSS:")
        lines.append("```css")
        lines.append(cssBlock)
        lines.append("```")
        lines.append("Please update the styles in the project to apply these design changes.")
        return lines.joined(separator: "\n") + "\n"
    }

    private func copyDesignModeCSS() {
        let cssBlock = Self.formatDesignModeCSSBlock(
            selector: designModeCurrentSelector,
            originalStyles: designModeOriginalStyles,
            currentStyles: designModeCurrentStyles,
            includeOnlyChangedIfAny: true
        )
        var headerParts = ["Kouen Design Mode"]
        let displayURL = Self.compactURLDisplay(designModeCurrentURL)
        if !displayURL.isEmpty { headerParts.append(displayURL) }
        if let text = designModeCurrentInfo?.textPreview?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            headerParts.append("\"\(text)\"")
        }
        let block = "/* \(headerParts.joined(separator: " · ")) */\n\(cssBlock)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(block, forType: .string)
        Toast.show("CSS copied", in: self)
    }

    private func promptAgentWithDesignModeCSS(to target: ReviewAgentTarget?) {
        let info = designModeCurrentInfo ?? DesignModeElementInfo(tag: "div", id: "", className: "", styles: designModeCurrentStyles)
        let prompt = Self.formatDesignModePrompt(
            info: info,
            selector: designModeCurrentSelector,
            pageURL: designModeCurrentURL,
            originalStyles: designModeOriginalStyles,
            currentStyles: designModeCurrentStyles
        )
        guard let target else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(prompt, forType: .string)
            Toast.show("No scoped agent in this tab/session/project — prompt copied", in: self)
            return
        }
        let liveTargets = DocumentReviewTargetResolver.targets(
            in: SessionCoordinator.shared.snapshot,
            owner: .browserPane(paneID)
        )
        guard liveTargets.contains(where: { $0.id == target.id && $0.agentPID == target.agentPID }) else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(prompt, forType: .string)
            Toast.show("Target agent is no longer available — prompt copied", in: self)
            return
        }
        Task {
            let ok = await ReviewAgentDelivery.send(prompt, to: target.id)
            if ok {
                Toast.show("✓ Sent style prompt to \(target.title)", in: self)
            } else {
                Toast.show("Could not send — check that the agent is still idle", in: self)
            }
        }
    }

    /// Unique selector for the clicked element — prefers the JS-computed ancestor path
    /// (e.g. `div.card > h2:nth-of-type(1)` or `#submit-btn`), else falls back to `#id`,
    /// `tag.class1.class2`, or the bare tag.
    static func cssSelector(for info: DesignModeElementInfo) -> String {
        if let path = info.selectorPath?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
            return path
        }
        if !info.id.isEmpty { return "#\(info.id)" }
        let classes = info.className.split(separator: " ").filter { !$0.isEmpty }
        guard !classes.isEmpty else { return info.tag }
        return info.tag + classes.map { ".\($0)" }.joined()
    }

    static func cssPropertyName(_ camelCase: String) -> String {
        var result = ""
        for char in camelCase {
            if char.isUppercase { result += "-" + char.lowercased() } else { result.append(char) }
        }
        return result
    }

    /// Local .html/.htm files can round-trip to the file editor via `onViewSourceRequested`;
    /// every other URL (http/https, about:blank) has no source file to show.
    private func updateViewSourceButtonVisibility(for url: URL?) {
        let ext = url?.pathExtension.lowercased() ?? ""
        viewSourceButton.isHidden = !(url?.isFileURL == true && (ext == "html" || ext == "htm"))
    }

    @objc private func backClicked() {
        if webView.canGoBack {
            webView.goBack()
        }
    }

    @objc private func forwardClicked() {
        if webView.canGoForward {
            webView.goForward()
        }
    }

    @objc private func reloadStopClicked() {
        if webView.isLoading {
            webView.stopLoading()
        } else {
            reloadActiveTab()
        }
    }

    func reloadActiveTab(fromOrigin: Bool = false) {
        // Real WKWebView.reload() returns a non-nil navigation yet does nothing when no
        // page has ever committed (webView.url == nil), so re-issue the requested load.
        if webView.url == nil, tabs.indices.contains(activeTabIndex) {
            let tab = tabs[activeTabIndex]
            if let localURL = tab.allowedLocalFileURL, Self.isAllowedLocalHTMLFileURL(localURL) {
                _ = loadLocalHTMLFile(localURL, in: activeTabIndex)
                return
            }
            if let requestedURL = tab.lastRequestedURL, Self.isAllowedNavigationURL(requestedURL) {
                webView.load(URLRequest(url: requestedURL))
                return
            }
        }
        if fromOrigin {
            webView.reloadFromOrigin()
        } else {
            webView.reload()
        }
    }

    @objc private func urlEntered(_ sender: NSTextField) {
        let text = sender.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let url: URL
        let knownScheme = text.hasPrefix("http://") || text.hasPrefix("https://")
            || text.hasPrefix("file://") || text.hasPrefix("ftp://")
        let looksLikeDomain = !text.contains(" ")
            && (text.contains(".") || text.hasPrefix("localhost") || text.hasPrefix("127."))
        if knownScheme {
            url = URL(string: text) ?? searchURL(for: text)
        } else if looksLikeDomain {
            url = URL(string: "https://\(text)") ?? searchURL(for: text)
        } else {
            url = searchURL(for: text)
        }
        navigate(to: url)
    }

    private func searchURL(for query: String) -> URL {
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        return URL(string: "https://www.google.com/search?q=\(encoded)") ?? URL(string: "about:blank")!
    }

    @objc private func dismissErrorBanner() {
        errorBannerHeightConstraint?.constant = 0
        errorBanner.isHidden = true
    }

    private func showErrorBanner(message: String) {
        errorLabel.stringValue = message
        errorBannerHeightConstraint?.constant = 24
        errorBanner.isHidden = false
    }

    // MARK: - Auto-retry on connection loss

    private func startRetryIfConnectionError(_ error: Error) {
        let nsError = error as NSError
        // NSURLErrorDomain connection failures (server down, refused, timeout, network lost)
        let retryableCodes: Set<Int> = [
            NSURLErrorCannotConnectToHost,      // -1004
            NSURLErrorNetworkConnectionLost,    // -1005
            NSURLErrorNotConnectedToInternet,   // -1009
            NSURLErrorTimedOut,                 // -1001
            NSURLErrorCannotFindHost,           // -1003
        ]
        guard nsError.domain == NSURLErrorDomain, retryableCodes.contains(nsError.code) else { return }
        guard retryTimer == nil else { return }
        retryCount = 0
        showErrorBanner(message: "Server disconnected — reconnecting…")
        retryTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.attemptRetry()
            }
        }
    }

    internal func attemptRetry() {
        guard retryTimer != nil else { return }
        retryCount += 1
        if retryCount > Self.maxRetries {
            cancelRetry()
            // Auto-close: server didn't come back within 30s
            onClosePaneRequested?()
            return
        }
        errorLabel.stringValue = "Reconnecting… (\(retryCount)/\(Self.maxRetries))"
        reloadActiveTab()
    }

    private func cancelRetry() {
        retryTimer?.invalidate()
        retryTimer = nil
        retryCount = 0
    }

    private func updateReloadStopButton(isLoading: Bool) {
        let symbol = isLoading ? "xmark" : "arrow.clockwise"
        reloadStopButton.setSymbol(symbol, accessibilityDescription: nil, pointSize: 11, weight: .medium)
    }

    // MARK: - Public API

    public static func isAllowedNavigationURL(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        if scheme == "http" || scheme == "https" {
            return true
        }
        return url.absoluteString.lowercased() == "about:blank"
    }

    static func normalizedLocalFileURL(_ url: URL) -> URL? {
        guard url.isFileURL else { return nil }
        return url.standardizedFileURL.resolvingSymlinksInPath()
    }

    static func isAllowedLocalHTMLFileURL(_ url: URL) -> Bool {
        guard let resolved = normalizedLocalFileURL(url) else { return false }
        let ext = resolved.pathExtension.lowercased()
        guard ext == "html" || ext == "htm" else { return false }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }

    private func loadLocalHTMLFile(_ url: URL, in tabIndex: Int) -> Bool {
        guard tabs.indices.contains(tabIndex),
              Self.isAllowedLocalHTMLFileURL(url),
              let resolved = Self.normalizedLocalFileURL(url)
        else { return false }
        tabs[tabIndex].allowedLocalFileURL = resolved
        tabs[tabIndex].lastRequestedURL = resolved
        tabs[tabIndex].webView.loadFileURL(resolved, allowingReadAccessTo: resolved.deletingLastPathComponent())
        if tabIndex == activeTabIndex {
            urlTextField.stringValue = resolved.absoluteString
            updateViewSourceButtonVisibility(for: resolved)
            dismissErrorBanner()
        }
        return true
    }

    public static func isAllowedSubframeNavigationURL(_ url: URL) -> Bool {
        if isAllowedNavigationURL(url) {
            return true
        }
        let scheme = url.scheme?.lowercased()
        if scheme == "blob" || scheme == "data" {
            return true
        }
        return url.absoluteString.lowercased() == "about:srcdoc"
    }

    static func navigationActionPolicy(for url: URL?, isMainFrame: Bool) -> (policy: WKNavigationActionPolicy, blockedScheme: String?) {
        guard let url else { return (.allow, nil) }
        let allowed = isMainFrame
            ? isAllowedNavigationURL(url)
            : isAllowedSubframeNavigationURL(url)
        if allowed {
            return (.allow, nil)
        }
        return (.cancel, isMainFrame ? (url.scheme ?? "unknown") : nil)
    }

    @discardableResult
    public func navigate(to url: URL) -> Bool {
        guard Self.isAllowedNavigationURL(url) else {
            let schemeDesc = url.scheme ?? "unknown"
            showErrorBanner(message: "Blocked unsupported URL scheme '\(schemeDesc)' — only http, https, and about:blank are allowed")
            return false
        }
        if tabs.indices.contains(activeTabIndex) {
            tabs[activeTabIndex].allowedLocalFileURL = nil
            tabs[activeTabIndex].lastRequestedURL = url
        }
        webView.load(URLRequest(url: url))
        urlTextField.stringValue = url.absoluteString
        updateViewSourceButtonVisibility(for: url)
        dismissErrorBanner()
        return true
    }

    public func evaluateJS(_ script: String) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            webView.evaluateJavaScript(script) { result, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else if let resultString = result as? String {
                    continuation.resume(returning: resultString)
                } else {
                    continuation.resume(returning: "")
                }
            }
        }
    }

    public func snapshot(interactive: Bool) async throws -> BrowserSnapshot {
        // Best-effort: an MCP-driven agent that calls kouenBrowserOpen and immediately
        // follows with kouenBrowserSnapshot (without an explicit kouenBrowserWait in
        // between) would otherwise capture the page mid-navigation — empty DOM, no
        // elements — and only see real content once a human happens to look at the pane
        // later (which, e.g. via visibility-driven layout, lets the load actually finish).
        // Ignore a timeout here; a still-loading page after the grace period is still
        // worth snapshotting as-is rather than failing the call outright.
        try? await waitForLoad(timeout: 5)
        let script = """
        (function(){
          // Clear stale stamps from a prior snapshot first — an element that dropped out of
          // THIS snapshot must not keep answering to its old ref (that would make a later
          // querySelector('[data-kouen-ref="eN"]') resolve to a stale, wrong node in document
          // order instead of correctly missing).
          document.querySelectorAll('[data-kouen-ref]').forEach(function(e){e.removeAttribute('data-kouen-ref');});
          var els=[],i=0;
          document.querySelectorAll('a,button,input,select,textarea,[role=button],[role=link],[role=checkbox],[role=radio],[role=combobox],[role=menuitem]').forEach(function(el){
            var r=el.getBoundingClientRect();
            var visible=r.width>0&&r.height>0&&getComputedStyle(el).visibility!=='hidden'&&getComputedStyle(el).display!=='none';
            var id='e'+(++i);
            el.setAttribute('data-kouen-ref', id);
            els.push({
              id:id,
              tag:el.tagName.toLowerCase(),
              role:el.getAttribute('role')||el.tagName.toLowerCase(),
              text:(el.innerText||el.getAttribute('aria-label')||'').trim().slice(0,80),
              value:el.value||'',
              placeholder:el.placeholder||'',
              href:el.href||'',
              bounds:{x:Math.round(r.x),y:Math.round(r.y),width:Math.round(r.width),height:Math.round(r.height)},
              visible:visible
            });
          });
          return JSON.stringify({url:location.href,title:document.title,
            text:document.body.innerText.slice(0,3000),elements:els});
        })()
        """
        let jsonString = try await evaluateJS(script)
        guard let data = jsonString.data(using: .utf8) else {
            throw NSError(domain: "BrowserPaneView", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid snapshot format"])
        }
        var snapshot = try JSONDecoder().decode(BrowserSnapshot.self, from: data)
        snapshot.logs = self.consoleLogs
        return snapshot
    }

    public func screenshot() async throws -> String {
        // Same race as snapshot() above — give a just-opened pane a grace period to
        // finish its initial navigation before capturing pixels, best-effort.
        try? await waitForLoad(timeout: 5)
        return try await withCheckedThrowingContinuation { continuation in
            let config = WKSnapshotConfiguration()
            webView.takeSnapshot(with: config) { image, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let image,
                      let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                    continuation.resume(throwing: NSError(domain: "BrowserPaneView", code: 3,
                        userInfo: [NSLocalizedDescriptionKey: "Failed to encode screenshot"]))
                    return
                }
                let bitmap = NSBitmapImageRep(cgImage: cgImage)
                guard let pngData = bitmap.representation(using: .png, properties: [:]) else {
                    continuation.resume(throwing: NSError(domain: "BrowserPaneView", code: 3,
                        userInfo: [NSLocalizedDescriptionKey: "Failed to encode screenshot"]))
                    return
                }
                continuation.resume(returning: pngData.base64EncodedString())
            }
        }
    }

    /// `timeout` comes from an MCP/CLI caller: clamp to 0...120 s (NaN -> 0) so the `UInt64`
    /// conversion can never trap.
    nonisolated static func sleepNanoseconds(forTimeout timeout: TimeInterval) -> UInt64 {
        guard !timeout.isNaN else { return 0 }
        return UInt64(min(max(timeout, 0), 120) * 1_000_000_000)
    }

    public func waitForLoad(timeout: TimeInterval) async throws {
        guard !isDisposed else { throw CancellationError() }
        guard webView.isLoading else { return }
        let key = ObjectIdentifier(webView)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let state = LoadCompletionState(continuation: continuation)
            loadStates[key, default: []].append(state)

            Task { [weak self] in
                try? await Task.sleep(nanoseconds: Self.sleepNanoseconds(forTimeout: timeout))
                if let self, var states = self.loadStates[key] {
                    states.removeAll { $0 === state }
                    self.loadStates[key] = states.isEmpty ? nil : states
                }
                state.complete(error: NSError(domain: "BrowserPaneView", code: 1, userInfo: [NSLocalizedDescriptionKey: "Loading timed out"]))
            }
        }
    }

    private func completeLoading(in webView: WKWebView, error: Error? = nil) {
        loadStates.removeValue(forKey: ObjectIdentifier(webView))?.forEach { $0.complete(error: error) }
    }

    private func isActiveWebView(_ webView: WKWebView) -> Bool {
        !isDisposed && self.webView === webView
    }

    // MARK: - Key Equivalents

    override public func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let characters = event.charactersIgnoringModifiers else {
            return super.performKeyEquivalent(with: event)
        }
        let cmd = event.modifierFlags.contains(.command)
        if cmd && event.modifierFlags.contains(.option) && characters.lowercased() == "m" {
            triggerCommentShortcut()
            return true
        }
        if cmd && characters == "w" {
            // Intercept before WKWebView consumes it — close this browser pane
            closePaneClicked()
            return true
        }
        if cmd && characters.lowercased() == "l" {
            // Let the Review Changes menu shortcut pass through WKWebView.
            return false
        }
        if cmd && characters.lowercased() == "r" {
            // WKWebView has no ⌘R of its own and Kouen's menu doesn't claim it, so without this
            // the keys did nothing. ⌘⇧R skips caches, like Safari/Chrome.
            reloadActiveTab(fromOrigin: event.modifierFlags.contains(.shift))
            return true
        }
        if cmd && characters.lowercased() == "d" {
            // Don't let WKWebView (via super) silently swallow ⌘D/⌘⇧D — let it
            // propagate up so Kouen's Split Right / Split Down menu shortcuts fire.
            return false
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Selects the full text on every click, not just the first focus transition —
/// `NSTextFieldDelegate.controlTextDidBeginEditing` only fires once per focus session,
/// so a second click while already focused wouldn't reselect without this override.
final class SelectAllOnClickTextField: NSTextField {
    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        DispatchQueue.main.async { [weak self] in
            self?.currentEditor()?.selectAll(nil)
        }
    }
}

extension BrowserPaneView: WKNavigationDelegate {
    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        let isMainFrame = navigationAction.targetFrame?.isMainFrame != false
        let targetURL = navigationAction.request.url
        if isMainFrame, let url = targetURL, url.isFileURL {
            let tabIndex = tabs.firstIndex(where: { $0.webView === webView })
            let allowedLocal = tabIndex.flatMap { tabs[$0].allowedLocalFileURL }
            let navType = navigationAction.navigationType
            // A link to a section of the page already showing (`#part`) reads nothing new.
            let isSectionOfCurrentPage = url.fragment != nil
                && webView.url.flatMap(Self.normalizedLocalFileURL)?.path == allowedLocal?.path
            let isTrustedLoad = (navType != .linkActivated && navType != .formSubmitted) || isSectionOfCurrentPage
            if isTrustedLoad,
               let allowedLocal,
               Self.normalizedLocalFileURL(url)?.path == allowedLocal.path,
               Self.isAllowedLocalHTMLFileURL(url) {
                decisionHandler(.allow)
                return
            }
            if isActiveWebView(webView) {
                showErrorBanner(message: "Blocked unsupported URL scheme 'file' — only http, https, and about:blank are allowed")
            }
            decisionHandler(.cancel)
            return
        }
        let (policy, blockedScheme) = Self.navigationActionPolicy(for: targetURL, isMainFrame: isMainFrame)
        if policy == .allow, isMainFrame,
           let scheme = targetURL?.scheme?.lowercased(), scheme == "http" || scheme == "https",
           let tabIndex = tabs.firstIndex(where: { $0.webView === webView }) {
            // Navigating to a remote origin revokes any local-file allowance on this tab
            // so the remote page cannot later redirect back to the local file.
            tabs[tabIndex].allowedLocalFileURL = nil
        }
        if let schemeDesc = blockedScheme {
            showErrorBanner(message: "Blocked unsupported URL scheme '\(schemeDesc)' — only http, https, and about:blank are allowed")
        }
        decisionHandler(policy)
    }

    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        updateTabTitle(for: webView)
        // Flush the initial paint while subresources are still loading.
        webView.setNeedsDisplay(webView.bounds)
        kickCompositorRelayout(for: webView)
        if isActiveWebView(webView), let url = webView.url {
            urlTextField.stringValue = url.absoluteString
            updateViewSourceButtonVisibility(for: url)
        }
    }

    public func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard isActiveWebView(webView) else { return }
        updateReloadStopButton(isLoading: true)
        progressLine.setProgress(max(webView.estimatedProgress, 0.1), isLoading: true)
        dismissErrorBanner()
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        updateTabTitle(for: webView)
        // Commit the completed main frame even when a transparent WKWebView hasn't painted yet.
        kickCompositorRelayout(for: webView)
        completeLoading(in: webView)
        guard isActiveWebView(webView) else { return }
        updateReloadStopButton(isLoading: false)
        progressLine.setProgress(1.0, isLoading: false)
        cancelRetry()
        if let url = webView.url {
            urlTextField.stringValue = url.absoluteString
            updateViewSourceButtonVisibility(for: url)
            BrowserPanePersistence.saveURL(url.absoluteString, paneID: paneID)
        }
        applyWebDarkMode()
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        navigationFailed(in: webView, error: error)
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        navigationFailed(in: webView, error: error)
    }

    private func navigationFailed(in webView: WKWebView, error: Error) {
        completeLoading(in: webView, error: error)
        guard isActiveWebView(webView) else { return }
        updateReloadStopButton(isLoading: false)
        progressLine.setProgress(1.0, isLoading: false)
        showErrorBanner(message: error.localizedDescription)
        startRetryIfConnectionError(error)
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if isActiveWebView(webView) {
            showErrorBanner(message: "Page crashed, reloading…")
        }
        webView.reload()
    }
}

extension BrowserPaneView: WKUIDelegate {
    public func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard navigationAction.targetFrame == nil else { return nil }
        let url = navigationAction.request.url ?? URL(string: "about:blank")!
        // Must return the created view (not nil) — returning nil cancels window.open() at the
        // JS level, leaving window.opener unset in the new tab. OAuth popups (Google GSI's
        // gsi_transform relay page, and similar) rely on window.opener.postMessage(...) followed
        // by window.close() to hand the session back and dismiss themselves.
        // skipLoad: true — WKWebView loads navigationAction.request into the returned view
        // automatically; loading it again ourselves would sever the window.opener link.
        return createTab(url: url, configuration: configuration, skipLoad: true)
    }

    public func webViewDidClose(_ webView: WKWebView) {
        if let idx = tabs.firstIndex(where: { $0.webView === webView }) {
            closeTab(at: idx)
        }
    }
}

// MARK: - Registry Definition

@MainActor
public final class BrowserPaneRegistry {
    public static let shared = BrowserPaneRegistry()
    private var panes: [PaneID: WeakBrowserPaneView] = [:]
    private var warmPool: [WKWebView] = []

    private struct WeakBrowserPaneView {
        weak var view: BrowserPaneView?
    }

    /// Pre-create a WKWebView so the first browser open is instant.
    public func prewarm() {
        guard warmPool.isEmpty else { return }
        let config = WKWebViewConfiguration()
        config.limitsNavigationsToAppBoundDomains = false
        config.disableExtensibleSSO()
        let web = KouenWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
        web.allowsMagnification = true
        web.allowsBackForwardNavigationGestures = true
        web.customUserAgent = BrowserPaneView.desktopSafariUserAgent
#if DEBUG
        web.configuration.preferences.setValue(true, forKey: "developerExtrasEnabled")
#endif
        warmPool.append(web)
    }

    /// Dequeue a pre-warmed WKWebView, or nil if pool is empty.
    public func dequeueWarmedWebView() -> WKWebView? {
        warmPool.isEmpty ? nil : warmPool.removeFirst()
    }

    public func register(_ view: BrowserPaneView) {
        panes[view.paneID] = WeakBrowserPaneView(view: view)
    }

    public func unregister(_ paneID: PaneID) {
        panes.removeValue(forKey: paneID)
    }

    public func get(_ paneID: PaneID) -> BrowserPaneView? {
        return panes[paneID]?.view
    }

    /// All currently alive registered browser panes (pruning any deallocated weak entries).
    public func allRegisteredPanes() -> [BrowserPaneView] {
        var result: [BrowserPaneView] = []
        for (id, entry) in panes {
            if let view = entry.view {
                result.append(view)
            } else {
                panes.removeValue(forKey: id)
            }
        }
        return result
    }
}

private final class LoadCompletionState: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var isCompleted = false

    init(continuation: CheckedContinuation<Void, Error>) {
        self.continuation = continuation
    }

    func complete(error: Error? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard !isCompleted else { return }
        isCompleted = true
        if let error = error {
            continuation?.resume(throwing: error)
        } else {
            continuation?.resume(returning: ())
        }
        continuation = nil
    }
}

// MARK: - Browser Tab Button

@MainActor
private final class BrowserTabButton: NSView {
    private let label = NSTextField(labelWithString: "")
    private let closeBtn = SoftIconButton(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
    private var onSelect: () -> Void
    private var onClose: () -> Void

    init(title: String, isActive: Bool, onSelect: @escaping () -> Void, onClose: @escaping () -> Void) {
        self.onSelect = onSelect
        self.onClose = onClose
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.cornerCurve = .continuous
        KouenDesign.applyTabSelection(to: self, isActive: isActive)
        translatesAutoresizingMaskIntoConstraints = false

        label.stringValue = title.isEmpty ? "New Tab" : title
        label.font = .systemFont(ofSize: 11.5, weight: isActive ? .semibold : .regular)
        label.textColor = isActive ? KouenDesign.chrome.textPrimary : KouenDesign.chrome.textSecondary
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false

        closeBtn.setSymbol("xmark", accessibilityDescription: "Close Tab", pointSize: 8, weight: .semibold)
        closeBtn.target = self
        closeBtn.action = #selector(closeTapped)
        closeBtn.translatesAutoresizingMaskIntoConstraints = false

        addSubview(label)
        addSubview(closeBtn)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 80),
            widthAnchor.constraint(lessThanOrEqualToConstant: 180),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: closeBtn.leadingAnchor, constant: -4),
            closeBtn.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            closeBtn.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeBtn.widthAnchor.constraint(equalToConstant: 20),
            closeBtn.heightAnchor.constraint(equalToConstant: 20),
        ])

    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func mouseUp(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        if closeBtn.frame.contains(loc) {
            onClose()
        } else {
            onSelect()
        }
    }

    @objc private func closeTapped() {
        NSLog("BROWSER_DEBUG: closeTapped fired")
        onClose()
    }
}

// MARK: - Progress bar

@MainActor
internal final class BrowserProgressLine: NSView {
    private let fill = NSView()
    private var fillWidth: NSLayoutConstraint?
    private(set) var isShowingProgress = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        fill.wantsLayer = true
        fill.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        fill.translatesAutoresizingMaskIntoConstraints = false
        addSubview(fill)
        let widthConstraint = fill.widthAnchor.constraint(equalToConstant: 0)
        fillWidth = widthConstraint
        NSLayoutConstraint.activate([
            fill.leadingAnchor.constraint(equalTo: leadingAnchor),
            fill.topAnchor.constraint(equalTo: topAnchor),
            fill.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthConstraint,
        ])
        alphaValue = 0
    }
    required init?(coder: NSCoder) { fatalError() }

    func setProgress(_ progress: Double, isLoading: Bool) {
        let superW = superview?.bounds.width ?? 0
        let w = bounds.width > 0 ? bounds.width : (superW > 0 ? superW : 400)
        let target = w * CGFloat(min(max(progress, 0), 1))
        isShowingProgress = isLoading
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            fillWidth?.animator().constant = target
        }
        if isLoading {
            alphaValue = 1
        } else {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.2
                fillWidth?.animator().constant = w
            }, completionHandler: {
                Task { @MainActor [weak self] in
                    guard let self, !self.isShowingProgress else { return }
                    NSAnimationContext.runAnimationGroup { ctx in
                        ctx.duration = 0.25
                        self.animator().alphaValue = 0
                    }
                    self.fillWidth?.constant = 0
                }
            })
        }
    }
}

extension BrowserPaneView: WKScriptMessageHandler {
    public func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "kouenCompositorKick" {
            if let wv = message.webView { kickCompositorRelayout(for: wv) }
            return
        }
        if message.name == "kouenDesignModeSelect" {
            handleDesignModeSelection(message.body)
            return
        }
        if message.name == "kouenBrowserComment" {
            handleBrowserCommentMessage(message.body)
            return
        }
        guard let body = message.body as? [String: Any],
              let level = body["level"] as? String,
              let text = body["message"] as? String else {
            return
        }
        
        let logLine = Self.consoleLogLine(level: level, text: text)
        
        // Cap in-memory array
        if consoleLogs.count >= 200 {
            consoleLogs.removeFirst()
        }
        consoleLogs.append(logLine)
        
        // Batch file writes — throttle to avoid spawning a work item per console.log
        pendingLogLines.append(logLine)
        guard !logWriteScheduled else { return }
        logWriteScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }
            self.logWriteScheduled = false
            let batch = self.pendingLogLines
            self.pendingLogLines.removeAll(keepingCapacity: true)
            let ts = Self.logDateFormatter.string(from: Date())
            let lines = batch.map { "[\(ts)] \($0)\n" }.joined()
            guard let data = lines.data(using: .utf8) else { return }
            let paneID = self.paneID
            DispatchQueue.global(qos: .utility).async {
                BrowserPanePersistence.appendLog(data, paneID: paneID)
            }
        }
    }
}

@MainActor
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var handler: WKScriptMessageHandler?

    init(_ handler: WKScriptMessageHandler) {
        self.handler = handler
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        handler?.userContentController(userContentController, didReceive: message)
    }
}

/// Design Mode (M3) popover content — one labeled text field per editable style property,
/// plus a "Copy CSS" button. Every field edit calls back live (`onStyleChanged`); nothing
/// here talks to WebKit directly, that's the owning `BrowserPaneView`'s job.
@MainActor
private final class DesignModePopoverViewController: NSViewController {
    private let subtitle: String
    private let properties: [String]
    private let styles: [String: String]
    private let targets: [ReviewAgentTarget]
    private let onStyleChanged: (String, String) -> Void
    private let onCopyCSS: () -> Void
    private let onPromptAgent: (ReviewAgentTarget?) -> Void
    private let targetPopUp = NSPopUpButton()

    init(
        title: String,
        subtitle: String,
        properties: [String],
        styles: [String: String],
        targets: [ReviewAgentTarget],
        onStyleChanged: @escaping (String, String) -> Void,
        onCopyCSS: @escaping () -> Void,
        onPromptAgent: @escaping (ReviewAgentTarget?) -> Void
    ) {
        self.subtitle = subtitle
        self.properties = properties
        self.styles = styles
        self.targets = targets
        self.onStyleChanged = onStyleChanged
        self.onCopyCSS = onCopyCSS
        self.onPromptAgent = onPromptAgent
        super.init(nibName: nil, bundle: nil)
        self.title = title
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)

        let titleLabel = NSTextField(labelWithString: title ?? "")
        titleLabel.font = NSFont.monospacedSystemFont(ofSize: KouenDesign.FontSize.chromeBody, weight: .semibold)
        titleLabel.textColor = KouenDesign.chrome.textPrimary
        titleLabel.lineBreakMode = .byTruncatingHead
        titleLabel.toolTip = title
        titleLabel.maximumNumberOfLines = 1
        titleLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 310).isActive = true
        stack.addArrangedSubview(titleLabel)

        if !subtitle.isEmpty {
            let subtitleLabel = NSTextField(wrappingLabelWithString: subtitle)
            subtitleLabel.font = NSFont.systemFont(ofSize: KouenDesign.FontSize.chromeSmall)
            subtitleLabel.textColor = KouenDesign.chrome.textSecondary
            subtitleLabel.maximumNumberOfLines = 2
            subtitleLabel.toolTip = subtitle
            subtitleLabel.widthAnchor.constraint(equalToConstant: 310).isActive = true
            stack.addArrangedSubview(subtitleLabel)
        }

        for (index, prop) in properties.enumerated() {
            let row = NSStackView()
            row.orientation = .horizontal
            row.spacing = 6

            let label = NSTextField(labelWithString: prop)
            label.font = NSFont.systemFont(ofSize: KouenDesign.FontSize.chromeSmall)
            label.textColor = KouenDesign.chrome.textSecondary
            label.widthAnchor.constraint(equalToConstant: 102).isActive = true

            let field = NSTextField(string: styles[prop] ?? "")
            field.font = NSFont.systemFont(ofSize: KouenDesign.FontSize.chromeSmall)
            field.tag = index
            field.target = self
            field.action = #selector(fieldChanged(_:))
            field.widthAnchor.constraint(equalToConstant: 200).isActive = true

            row.addArrangedSubview(label)
            row.addArrangedSubview(field)
            stack.addArrangedSubview(row)
        }

        targetPopUp.font = NSFont.systemFont(ofSize: KouenDesign.FontSize.chromeSmall)
        targetPopUp.widthAnchor.constraint(equalToConstant: 308).isActive = true
        if targets.isEmpty {
            targetPopUp.addItem(withTitle: "No scoped agent in this tab/session/project")
            targetPopUp.isEnabled = false
        } else {
            for target in targets {
                targetPopUp.addItem(withTitle: target.title)
            }
            targetPopUp.selectItem(at: 0)
        }
        stack.addArrangedSubview(targetPopUp)

        let copyButton = NSButton(title: "Copy CSS", target: self, action: #selector(copyClicked))
        copyButton.bezelStyle = .rounded

        let promptButton = NSButton(title: "Prompt Agent to Apply", target: self, action: #selector(promptClicked))
        promptButton.bezelStyle = .rounded
        promptButton.contentTintColor = KouenDesign.chrome.accent

        let buttonRow = NSStackView(views: [copyButton, promptButton])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 8
        stack.addArrangedSubview(buttonRow)

        view = stack
    }

    @objc private func fieldChanged(_ sender: NSTextField) {
        guard properties.indices.contains(sender.tag) else { return }
        onStyleChanged(properties[sender.tag], sender.stringValue)
    }

    @objc private func copyClicked() {
        onCopyCSS()
    }

    @objc private func promptClicked() {
        let index = targetPopUp.indexOfSelectedItem
        let selected = (targetPopUp.isEnabled && targets.indices.contains(index)) ? targets[index] : nil
        onPromptAgent(selected)
    }
}
