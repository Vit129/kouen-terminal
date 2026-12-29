import AppKit
import KouenCore

extension Notification.Name {
    static let kouenBrowserActivated = Notification.Name("KouenBrowserActivated")
    static let kouenWillSplitPane = Notification.Name("KouenWillSplitPane")
}

/// Where a tab's browser leaf is drawn.
enum BrowserHosting: Equatable, Sendable {
    case none
    case paneTree
    case workbench
}

/// Pure tree pruning and hosting decisions shared by `PaneLifecycleManager` and `SideBrowserHost`.
enum BrowserPlacementLogic {
    static func hasBrowserLeaf(in node: PaneNode) -> Bool {
        firstBrowserLeaf(in: node) != nil
    }

    static func firstBrowserLeaf(in node: PaneNode) -> BrowserLeaf? {
        switch node {
        case let .browser(leaf):
            return leaf
        case .leaf:
            return nil
        case let .branch(_, _, first, second):
            return firstBrowserLeaf(in: first) ?? firstBrowserLeaf(in: second)
        }
    }

    /// Removes every `.browser` leaf and collapses empty branches.
    /// Returns `nil` when the entire tree contains only browser leaves.
    static func pruningBrowsers(from node: PaneNode) -> PaneNode? {
        switch node {
        case .leaf:
            return node
        case .browser:
            return nil
        case let .branch(direction, ratio, first, second):
            let prunedFirst = pruningBrowsers(from: first)
            let prunedSecond = pruningBrowsers(from: second)
            switch (prunedFirst, prunedSecond) {
            case let (f?, s?):
                return .branch(direction: direction, ratio: ratio, first: f, second: s)
            case let (f?, nil):
                return f
            case let (nil, s?):
                return s
            case (nil, nil):
                return nil
            }
        }
    }

    static func effectiveHosting(
        for tab: Tab,
        sessionFirstLayout: Bool
    ) -> BrowserHosting {
        guard hasBrowserLeaf(in: tab.rootPane) else { return .none }
        guard sessionFirstLayout else { return .paneTree }
        // A browser-only tab cannot be pruned to an empty split tree, so keep it in the pane tree.
        return pruningBrowsers(from: tab.rootPane) == nil ? .paneTree : .workbench
    }

    /// Returns the pane tree node passed to `PaneContainerView`.
    /// When `sessionFirstLayout` is off, returns `zoomedNode ?? tab.rootPane` unchanged.
    static func displayNode(
        for tab: Tab,
        zoomedNode: PaneNode?,
        sessionFirstLayout: Bool
    ) -> PaneNode {
        if let zoomedNode { return zoomedNode }
        guard sessionFirstLayout else { return tab.rootPane }
        return pruningBrowsers(from: tab.rootPane) ?? tab.rootPane
    }
}

/// Owns side-hosted `BrowserPaneView` instances, keeps inactive tabs' views parked inside a
/// hidden window-attached view so they stay registered in `BrowserPaneRegistry`, and coordinates
/// instance-preserving moves between the workbench and the terminal split tree.
@MainActor
final class SideBrowserHost {
    private unowned let containerView: NSView
    private unowned let workbench: WorkbenchLayoutController
    private let parkingView = NSView()

    private var sideViewsByTabID: [String: BrowserPaneView] = [:]
    private var activeTabID: String?
    private var observers: [NSObjectProtocol] = []

    var onCloseBrowserPane: @MainActor (PaneID) -> Void = { paneID in
        SessionCoordinator.shared.splitPaneCoordinator.closeBrowserPane(paneID: paneID)
    }
    var browserViewFactory: @MainActor (BrowserLeaf) -> BrowserPaneView = { leaf in
        if let pending = SessionCoordinator.shared.splitPaneCoordinator.takeBackgroundBrowserPane(for: leaf.id) {
            return pending
        }
        let allowLocalFile = SessionCoordinator.shared.splitPaneCoordinator.consumeTrustedLocalHTML(for: leaf.id, url: leaf.url)
        return BrowserPaneView(url: leaf.url, paneID: leaf.id, allowLocalFile: allowLocalFile)
    }
    var repaintBrowser: @MainActor (BrowserPaneView) -> Void = { $0.forceRepaint() }

    init(
        containerView: NSView,
        workbench: WorkbenchLayoutController
    ) {
        self.containerView = containerView
        self.workbench = workbench

        parkingView.isHidden = true
        parkingView.translatesAutoresizingMaskIntoConstraints = false
        containerView.addSubview(parkingView, positioned: .below, relativeTo: nil)
        NSLayoutConstraint.activate([
            parkingView.topAnchor.constraint(equalTo: containerView.topAnchor),
            parkingView.leadingAnchor.constraint(equalTo: containerView.leadingAnchor),
            parkingView.widthAnchor.constraint(equalToConstant: 1),
            parkingView.heightAnchor.constraint(equalToConstant: 1),
        ])

        wireWorkbenchHooks()
        installObservers()
    }

    isolated deinit {
        let nc = NotificationCenter.default
        for token in observers {
            nc.removeObserver(token)
        }
    }

    private func wireWorkbenchHooks() {
        workbench.onParkBrowserView = { [weak self] view in
            self?.park(view)
        }
        workbench.onBrowserPresented = { [weak self] view in
            guard let browser = view as? BrowserPaneView else { return }
            self?.repaintBrowser(browser)
        }
        workbench.onRequestCloseBrowser = { [weak self] in
            self?.requestCloseActiveBrowser()
        }
    }

    private func installObservers() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .kouenBrowserActivated, object: nil, queue: .main) { [weak self] note in
            let tabID = note.object as? String
            let userInitiated = (note.userInfo?["userInitiated"] as? Bool) ?? true
            MainActor.assumeIsolated {
                guard let tabID else { return }
                self?.handleBrowserActivated(tabID: tabID, userInitiated: userInitiated)
            }
        })
        observers.append(nc.addObserver(forName: .kouenWillSplitPane, object: nil, queue: .main) { [weak self] note in
            let tabID = note.object as? String
            MainActor.assumeIsolated {
                self?.restoreFullSectionBeforeSplit(tabID: tabID)
            }
        })
    }

    // MARK: - Queries

    func sideHostedView(forTabID tabID: String) -> BrowserPaneView? {
        sideViewsByTabID[tabID]
    }

    func isParked(_ view: BrowserPaneView) -> Bool {
        view.superview === parkingView
    }

    // MARK: - Lifecycle Sync

    func prepareForTabSwitch(to tab: Tab?) {
        let nextTabID = tab?.id.uuidString
        guard nextTabID != activeTabID else { return }
        if let prev = activeTabID, let prevView = sideViewsByTabID[prev] {
            park(prevView)
        }
        activeTabID = nextTabID
        // Clear the mounted view before `workbench.switchToTab` runs so the incoming tab's
        // browser is never flashed into the outgoing tab's container. `prepareForPaneReload`
        // mounts the incoming tab's view once into its own container after the switch.
        workbench.setContentView(nil, for: .browser, parkReplaced: true)
    }

    /// Reconciles owned browser views against the latest snapshot so daemon-sync removals
    /// immediately dispose the view and close the Browser section.
    func syncWithSnapshot(_ snapshot: SessionSnapshot, activeTab: Tab?) {
        var liveTabsByID: [String: Tab] = [:]
        for ws in snapshot.workspaces {
            for session in ws.sessions {
                for tab in session.tabs {
                    liveTabsByID[tab.id.uuidString] = tab
                }
            }
        }

        for (tabID, view) in sideViewsByTabID {
            let liveLeafID = liveTabsByID[tabID].flatMap { BrowserPlacementLogic.firstBrowserLeaf(in: $0.rootPane)?.id }
            if liveLeafID != view.paneID {
                disposeSideView(forTabID: tabID)
                workbench.close(.browser, inTabID: tabID)
            }
        }

        if let activeTab {
            let tabID = activeTab.id.uuidString
            let hosting = BrowserPlacementLogic.effectiveHosting(
                for: activeTab,
                sessionFirstLayout: true
            )
            if case .none = hosting {
                workbench.setContentView(nil, for: .browser, parkReplaced: true)
                workbench.close(.browser, inTabID: tabID)
            }
        }
    }

    func pruneTabs(keepingTabIDs liveTabIDs: Set<String>) {
        let staleSide = sideViewsByTabID.keys.filter { !liveTabIDs.contains($0) }
        for tabID in staleSide {
            disposeSideView(forTabID: tabID)
        }
    }

    // MARK: - PaneLifecycle Integration

    struct ReloadPreparation {
        let displayNode: PaneNode
        let hosting: BrowserHosting
        let paneExistingBrowsers: [PaneID: BrowserPaneView]
    }

    /// Computes the pruned display node and transfers surviving `BrowserPaneView` instances
    /// between the pane tree and `SideBrowserHost` without recreating or disposing them.
    func prepareForPaneReload(
        tab: Tab,
        zoomedNode: PaneNode?,
        harvestedPaneBrowsers: [PaneID: BrowserPaneView]
    ) -> ReloadPreparation {
        let tabID = tab.id.uuidString
        activeTabID = tabID
        var remainingBrowsers = harvestedPaneBrowsers
        let hosting = BrowserPlacementLogic.effectiveHosting(
            for: tab,
            sessionFirstLayout: true
        )
        let displayNode = BrowserPlacementLogic.displayNode(
            for: tab,
            zoomedNode: zoomedNode,
            sessionFirstLayout: true
        )

        switch hosting {
        case .workbench:
            guard let leaf = BrowserPlacementLogic.firstBrowserLeaf(in: tab.rootPane) else {
                break
            }
            let view: BrowserPaneView
            if let harvested = remainingBrowsers.removeValue(forKey: leaf.id) {
                view = harvested
            } else if let existing = sideViewsByTabID[tabID], existing.paneID == leaf.id {
                view = existing
            } else {
                if let stale = sideViewsByTabID.removeValue(forKey: tabID) {
                    stale.prepareForDisposal()
                    stale.removeFromSuperview()
                }
                view = browserViewFactory(leaf)
            }
            configureView(view, paneID: leaf.id, isInPanel: true)
            sideViewsByTabID[tabID] = view
            if !workbench.state(forTabID: tabID).isOpen(.browser) {
                // `handleBrowserActivated` brings a page that was just opened to the front.
                workbench.open(.browser, inTabID: tabID, select: false)
            }
            workbench.setContentView(view, for: .browser, parkReplaced: true)

        case .paneTree:
            // The tab's last terminal closed: its browser is all that is left of it.
            if let sideView = sideViewsByTabID.removeValue(forKey: tabID) {
                workbench.setContentView(nil, for: .browser, parkReplaced: false)
                remainingBrowsers[sideView.paneID] = sideView
            }
            workbench.close(.browser, inTabID: tabID)

        case .none:
            if sideViewsByTabID[tabID] != nil {
                disposeSideView(forTabID: tabID)
            }
            workbench.setContentView(nil, for: .browser, parkReplaced: true)
            workbench.close(.browser, inTabID: tabID)
        }

        return ReloadPreparation(
            displayNode: displayNode,
            hosting: hosting,
            paneExistingBrowsers: remainingBrowsers
        )
    }

    func didBuildPaneContainer(containerBrowsers: [PaneID: BrowserPaneView]) {
        for (paneID, view) in containerBrowsers {
            // Closing the section or parking the view hid it; as a pane it is always shown.
            view.isHidden = false
            configureView(view, paneID: paneID, isInPanel: false)
        }
    }

    // MARK: - Actions

    func handleBrowserActivated(tabID: String, userInitiated: Bool) {
        // One that an agent opens must not replace what someone reads at full size.
        workbench.open(.browser, inTabID: tabID, select: userInitiated || !workbench.state(forTabID: tabID).isFull)
    }

    func restoreFullSectionBeforeSplit(tabID: String?) {
        guard let tabID = tabID ?? activeTabID else { return }
        workbench.setFull(false, inTabID: tabID)
    }

    func requestCloseActiveBrowser() {
        guard let tabID = activeTabID else { return }
        if let paneID = sideViewsByTabID[tabID]?.paneID {
            onCloseBrowserPane(paneID)
        } else {
            workbench.close(.browser, inTabID: tabID)
        }
    }

    // MARK: - Private Helpers

    private func configureView(_ view: BrowserPaneView, paneID: PaneID, isInPanel: Bool) {
        BrowserIntegrationController.configureCallbacks(for: view, paneID: paneID)
        view.onTabsChanged = { [weak self] in self?.workbench.refreshCounts() }
        view.showAsSection(isInPanel: isInPanel)
    }

    private func park(_ view: BrowserPaneView) {
        guard view.superview !== parkingView else { return }
        view.removeFromSuperview()
        view.translatesAutoresizingMaskIntoConstraints = false
        parkingView.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: parkingView.topAnchor),
            view.leadingAnchor.constraint(equalTo: parkingView.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: parkingView.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: parkingView.bottomAnchor),
        ])
        view.isHidden = true
    }

    private func disposeSideView(forTabID tabID: String) {
        guard let view = sideViewsByTabID.removeValue(forKey: tabID) else { return }
        if activeTabID == tabID, workbench.contentView(for: .browser) === view {
            workbench.setContentView(nil, for: .browser, parkReplaced: false)
        }
        view.prepareForDisposal()
        view.removeFromSuperview()
    }
}
