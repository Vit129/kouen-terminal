import AppKit
import KouenCore

extension Notification.Name {
    static let kouenBrowserActivated = Notification.Name("KouenBrowserActivated")
    static let kouenWillSplitPane = Notification.Name("KouenWillSplitPane")
}

/// Where a tab's browser leaf is drawn when `sessionFirstLayout` is enabled.
/// `.pulledOut` leaves it inside the terminal split tree; `.side` and `.full` prune it
/// from the split tree and host the same `BrowserPaneView` inside the workbench.
enum BrowserPlacement: Equatable, Hashable, Sendable {
    case side
    case pulledOut
    case full

    var asSectionPlacement: SectionPlacement {
        switch self {
        case .side: return .side
        case .pulledOut: return .column
        case .full: return .full
        }
    }
}

/// Computed rendering target for a tab's browser leaf.
enum BrowserHosting: Equatable, Sendable {
    case none
    case paneTree
    case workbench(SectionPlacement)
}

/// In-memory per-tab browser placement state. Restored tabs default to `.side`.
struct BrowserPlacementState: Equatable, Sendable {
    private(set) var placementsByTabID: [String: BrowserPlacement] = [:]
    private(set) var previousBeforeFullByTabID: [String: BrowserPlacement] = [:]

    var trackedTabIDs: Set<String> {
        Set(placementsByTabID.keys).union(previousBeforeFullByTabID.keys)
    }

    func placement(forTabID tabID: String) -> BrowserPlacement {
        placementsByTabID[tabID] ?? .side
    }

    func restoredPlacement(forTabID tabID: String) -> BrowserPlacement {
        let current = placement(forTabID: tabID)
        if current == .full {
            return previousBeforeFullByTabID[tabID] ?? .side
        }
        return current
    }

    mutating func pullOut(tabID: String) {
        previousBeforeFullByTabID.removeValue(forKey: tabID)
        placementsByTabID[tabID] = .pulledOut
    }

    mutating func moveToSide(tabID: String) {
        previousBeforeFullByTabID.removeValue(forKey: tabID)
        placementsByTabID[tabID] = .side
    }

    @discardableResult
    mutating func toggleFull(tabID: String) -> BrowserPlacement {
        let current = placement(forTabID: tabID)
        if current == .full {
            let restored = previousBeforeFullByTabID.removeValue(forKey: tabID) ?? .side
            placementsByTabID[tabID] = restored
            return restored
        }
        previousBeforeFullByTabID[tabID] = current
        placementsByTabID[tabID] = .full
        return .full
    }

    mutating func clear(tabID: String) {
        placementsByTabID.removeValue(forKey: tabID)
        previousBeforeFullByTabID.removeValue(forKey: tabID)
    }

    mutating func prune(keepingTabIDs liveTabIDs: Set<String>) {
        placementsByTabID = placementsByTabID.filter { liveTabIDs.contains($0.key) }
        previousBeforeFullByTabID = previousBeforeFullByTabID.filter { liveTabIDs.contains($0.key) }
    }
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
        placement: BrowserPlacement,
        sessionFirstLayout: Bool
    ) -> BrowserHosting {
        guard hasBrowserLeaf(in: tab.rootPane) else { return .none }
        guard sessionFirstLayout else { return .paneTree }
        // A browser-only tab cannot be pruned to an empty split tree, so keep it in the pane tree.
        guard pruningBrowsers(from: tab.rootPane) != nil else { return .paneTree }
        switch placement {
        case .side:
            return .workbench(.side)
        case .full:
            return .workbench(.full)
        case .pulledOut:
            return .paneTree
        }
    }

    /// Returns the pane tree node passed to `PaneContainerView`.
    /// When `sessionFirstLayout` is off, returns `zoomedNode ?? tab.rootPane` unchanged.
    static func displayNode(
        for tab: Tab,
        zoomedNode: PaneNode?,
        placement: BrowserPlacement,
        sessionFirstLayout: Bool
    ) -> PaneNode {
        guard sessionFirstLayout else {
            return zoomedNode ?? tab.rootPane
        }
        if let zoomedNode {
            return zoomedNode
        }
        switch placement {
        case .pulledOut:
            return tab.rootPane
        case .side, .full:
            return pruningBrowsers(from: tab.rootPane) ?? tab.rootPane
        }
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

    private(set) var placementState = BrowserPlacementState()
    private var sideViewsByTabID: [String: BrowserPaneView] = [:]
    private var parkedForZoomByTabID: [String: BrowserPaneView] = [:]
    private var activeTabID: String?
    private var observers: [NSObjectProtocol] = []

    var onRequestReload: (() -> Void)?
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
        workbench: WorkbenchLayoutController,
        onRequestReload: (() -> Void)? = nil
    ) {
        self.containerView = containerView
        self.workbench = workbench
        self.onRequestReload = onRequestReload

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
        workbench.onRequestPullOutBrowser = { [weak self] in
            guard let self, let tabID = self.activeTabID else { return }
            self.pullOut(tabID: tabID)
        }
        workbench.onRequestPutBackBrowser = { [weak self] in
            guard let self, let tabID = self.activeTabID else { return }
            self.moveToSide(tabID: tabID)
        }
        workbench.onRequestToggleFullBrowser = { [weak self] in
            guard let self, let tabID = self.activeTabID else { return }
            self.toggleFull(tabID: tabID)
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

    func placement(forTabID tabID: String) -> BrowserPlacement {
        placementState.placement(forTabID: tabID)
    }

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
                placementState.clear(tabID: tabID)
                workbench.close(.browser, inTabID: tabID)
            }
        }

        for (tabID, view) in parkedForZoomByTabID {
            let liveLeafID = liveTabsByID[tabID].flatMap { BrowserPlacementLogic.firstBrowserLeaf(in: $0.rootPane)?.id }
            if liveLeafID != view.paneID {
                parkedForZoomByTabID.removeValue(forKey: tabID)
                view.prepareForDisposal()
                view.removeFromSuperview()
            }
        }

        for tabID in placementState.trackedTabIDs {
            guard let tab = liveTabsByID[tabID] else {
                placementState.clear(tabID: tabID)
                continue
            }
            if !BrowserPlacementLogic.hasBrowserLeaf(in: tab.rootPane) {
                placementState.clear(tabID: tabID)
                workbench.close(.browser, inTabID: tabID)
            }
        }

        if let activeTab {
            let tabID = activeTab.id.uuidString
            let hosting = BrowserPlacementLogic.effectiveHosting(
                for: activeTab,
                placement: placementState.placement(forTabID: tabID),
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
        let staleZoom = parkedForZoomByTabID.keys.filter { !liveTabIDs.contains($0) }
        for tabID in staleZoom {
            if let view = parkedForZoomByTabID.removeValue(forKey: tabID) {
                view.prepareForDisposal()
                view.removeFromSuperview()
            }
        }
        placementState.prune(keepingTabIDs: liveTabIDs)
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
        let placement = placementState.placement(forTabID: tabID)
        let hosting = BrowserPlacementLogic.effectiveHosting(
            for: tab,
            placement: placement,
            sessionFirstLayout: true
        )
        let displayNode = BrowserPlacementLogic.displayNode(
            for: tab,
            zoomedNode: zoomedNode,
            placement: placement,
            sessionFirstLayout: true
        )

        switch hosting {
        case let .workbench(sectionPlacement):
            guard let leaf = BrowserPlacementLogic.firstBrowserLeaf(in: tab.rootPane) else {
                break
            }
            let view: BrowserPaneView
            if let harvested = remainingBrowsers.removeValue(forKey: leaf.id) {
                view = harvested
            } else if let parked = parkedForZoomByTabID.removeValue(forKey: tabID), parked.paneID == leaf.id {
                view = parked
            } else if let existing = sideViewsByTabID[tabID], existing.paneID == leaf.id {
                view = existing
            } else {
                if let stale = sideViewsByTabID.removeValue(forKey: tabID) {
                    stale.prepareForDisposal()
                    stale.removeFromSuperview()
                }
                view = browserViewFactory(leaf)
            }
            configureView(view, paneID: leaf.id, tabID: tabID, pulledOut: false)
            sideViewsByTabID[tabID] = view
            applyWorkbenchPlacement(sectionPlacement, view: view, tabID: tabID)

        case .paneTree:
            guard let leaf = BrowserPlacementLogic.firstBrowserLeaf(in: tab.rootPane) else {
                break
            }
            let viewInDisplayNode = BrowserPlacementLogic.hasBrowserLeaf(in: displayNode)
            if let sideView = sideViewsByTabID.removeValue(forKey: tabID), sideView.paneID == leaf.id {
                workbench.setContentView(nil, for: .browser, parkReplaced: false)
                workbench.close(.browser, inTabID: tabID)
                if viewInDisplayNode {
                    configureView(sideView, paneID: leaf.id, tabID: tabID, pulledOut: true)
                    remainingBrowsers[leaf.id] = sideView
                } else {
                    // Terminal pane is zoomed over a pulled-out browser; keep it alive until unzoom.
                    park(sideView)
                    parkedForZoomByTabID[tabID] = sideView
                }
            } else if viewInDisplayNode,
                      let parked = parkedForZoomByTabID.removeValue(forKey: tabID),
                      parked.paneID == leaf.id {
                configureView(parked, paneID: leaf.id, tabID: tabID, pulledOut: true)
                remainingBrowsers[leaf.id] = parked
            } else if !viewInDisplayNode,
                      let harvested = remainingBrowsers.removeValue(forKey: leaf.id) {
                park(harvested)
                parkedForZoomByTabID[tabID] = harvested
            } else {
                workbench.setContentView(nil, for: .browser, parkReplaced: true)
                workbench.close(.browser, inTabID: tabID)
            }

        case .none:
            if sideViewsByTabID[tabID] != nil {
                disposeSideView(forTabID: tabID)
            }
            if let parked = parkedForZoomByTabID.removeValue(forKey: tabID) {
                parked.prepareForDisposal()
                parked.removeFromSuperview()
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

    func didBuildPaneContainer(tab: Tab, containerBrowsers: [PaneID: BrowserPaneView]) {
        let tabID = tab.id.uuidString
        for (paneID, view) in containerBrowsers {
            // Closing the section or parking the view hid it; as a pane it is always shown.
            view.isHidden = false
            configureView(view, paneID: paneID, tabID: tabID, pulledOut: true)
        }
    }

    // MARK: - Actions

    func pullOut(tabID: String) {
        let wasFull = placementState.placement(forTabID: tabID) == .full
        placementState.pullOut(tabID: tabID)
        if wasFull, workbench.state(forTabID: tabID).fullSection == .browser {
            workbench.close(.browser, inTabID: tabID, restorePreviousSide: true)
        } else {
            workbench.close(.browser, inTabID: tabID)
        }
        onRequestReload?()
    }

    func moveToSide(tabID: String) {
        placementState.moveToSide(tabID: tabID)
        workbench.open(.browser, inTabID: tabID, select: true)
        onRequestReload?()
    }

    /// Returns false when the active tab has no pulled-out browser.
    func putBackPulledOutBrowser() -> Bool {
        guard let tabID = activeTabID, placementState.placement(forTabID: tabID) == .pulledOut else { return false }
        moveToSide(tabID: tabID)
        return true
    }

    func toggleFull(tabID: String) {
        let oldPlacement = placementState.placement(forTabID: tabID)
        let newPlacement = placementState.toggleFull(tabID: tabID)
        switch (oldPlacement, newPlacement) {
        case (.side, .full), (.full, .side):
            workbench.setBrowserRestoredPlacement(.side, inTabID: tabID)
            workbench.toggleFull(.browser, inTabID: tabID)
        case (.pulledOut, .full):
            workbench.setBrowserRestoredPlacement(.column, inTabID: tabID)
            workbench.open(.browser, inTabID: tabID, select: true)
            workbench.toggleFull(.browser, inTabID: tabID)
            onRequestReload?()
        case (.full, .pulledOut):
            workbench.close(.browser, inTabID: tabID, restorePreviousSide: true)
            onRequestReload?()
        default:
            break
        }
    }

    func handleBrowserActivated(tabID: String, userInitiated: Bool) {
        let placement = placementState.placement(forTabID: tabID)
        switch placement {
        case .side:
            let hasOtherFull = workbench.state(forTabID: tabID).fullSection.map { $0 != .browser } ?? false
            let select = userInitiated || !hasOtherFull
            workbench.open(.browser, inTabID: tabID, select: select)
        case .full:
            workbench.open(.browser, inTabID: tabID, select: true)
        case .pulledOut:
            if userInitiated, let full = workbench.state(forTabID: tabID).fullSection {
                workbench.toggleFull(full, inTabID: tabID)
            }
        }
    }

    func restoreFullSectionBeforeSplit(tabID: String?) {
        let targetTabID = tabID ?? activeTabID
        guard let targetTabID else { return }
        if let full = workbench.state(forTabID: targetTabID).fullSection {
            if full == .browser {
                toggleFull(tabID: targetTabID)
            } else {
                workbench.toggleFull(full, inTabID: targetTabID)
            }
        }
    }

    func requestCloseActiveBrowser() {
        guard let tabID = activeTabID else { return }
        if let paneID = sideViewsByTabID[tabID]?.paneID ?? parkedForZoomByTabID[tabID]?.paneID {
            onCloseBrowserPane(paneID)
        } else {
            workbench.close(.browser, inTabID: tabID)
        }
    }

    // MARK: - Private Helpers

    private func applyWorkbenchPlacement(_ sectionPlacement: SectionPlacement, view: BrowserPaneView, tabID: String) {
        workbench.setBrowserRestoredPlacement(
            placementState.restoredPlacement(forTabID: tabID).asSectionPlacement,
            inTabID: tabID
        )
        let isAlreadyOpen = workbench.state(forTabID: tabID).isOpen(.browser)
        if !isAlreadyOpen {
            workbench.open(.browser, inTabID: tabID, select: true)
        }
        if sectionPlacement == .full, workbench.state(forTabID: tabID).fullSection != .browser {
            workbench.toggleFull(.browser, inTabID: tabID)
        } else if sectionPlacement == .side, workbench.state(forTabID: tabID).fullSection == .browser {
            workbench.toggleFull(.browser, inTabID: tabID)
        }
        workbench.setContentView(view, for: .browser, parkReplaced: true)
    }

    private func configureView(
        _ view: BrowserPaneView,
        paneID: PaneID,
        tabID: String,
        pulledOut: Bool
    ) {
        BrowserIntegrationController.configureCallbacks(for: view, paneID: paneID)
        view.onTabsChanged = { [weak self] in self?.workbench.refreshCounts() }
        view.showAsSection(pulledOut: pulledOut)
        let header = view.sectionChrome.header
        header.onPutBack = { [weak self] _ in self?.moveToSide(tabID: tabID) }
        header.onToggleFull = { [weak self] _ in self?.toggleFull(tabID: tabID) }
        header.onClose = { [weak view] _ in view?.closePaneClicked() }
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
