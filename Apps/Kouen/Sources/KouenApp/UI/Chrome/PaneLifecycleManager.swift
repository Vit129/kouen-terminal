import AppKit
import KouenCore
import KouenTerminalKit

/// Manages pane rebuild lifecycle: structural reloads, zombie-hold of detached views,
/// and pane lookup. Owned by ContentAreaViewController.
@MainActor
final class PaneLifecycleManager {
    private unowned let terminalHost: NSView
    private unowned let containerView: NSView

    private(set) var paneContainer: PaneContainerView?
    weak var sideBrowserHost: SideBrowserHost?
    private var lastStructureKey = ""
    private var containerCache: [String: PaneContainerView] = [:] // tabID → cached container
    private var containerStructureKeys: [String: String] = [:] // tabID → full per-tab pane structure key
    private var activeTabID: String?
    var pendingReload: Bool?

    init(terminalHost: NSView, containerView: NSView) {
        self.terminalHost = terminalHost
        self.containerView = containerView
    }

    // MARK: - Reload

    func reloadIfNeeded(force: Bool) {
        guard terminalHost.bounds.width > 1, terminalHost.bounds.height > 1 else {
            pendingReload = (pendingReload ?? false) || force
            return
        }

        let coordinator = SessionCoordinator.shared
        guard let workspace = coordinator.snapshot.activeWorkspace,
              let tab = workspace.activeTab
        else { return }

        let tabID = tab.id.uuidString
        let zoomed = zoomedNode(for: tab)
        let displayNode: PaneNode
        if let sideBrowserHost {
            displayNode = BrowserPlacementLogic.displayNode(
                for: tab,
                zoomedNode: zoomed,
                placement: sideBrowserHost.placement(forTabID: tabID),
                sessionFirstLayout: true
            )
        } else {
            displayNode = zoomed ?? tab.rootPane
        }
        let paneStructureKey = paneKey(displayNode)
        let browserLeafKey = sideBrowserHost != nil
            ? "|br:\(BrowserPlacementLogic.firstBrowserLeaf(in: tab.rootPane)?.id.uuidString ?? "none")"
            : ""
        let tabStructureKey = "\(workspace.id)|\(tab.id)|\(tab.zoomedPaneID?.uuidString ?? "all")|\(paneStructureKey)\(browserLeafKey)"
        let key = "\(coordinator.structureRevision)|\(tabStructureKey)"
        guard force || key != lastStructureKey else {
            paneContainer?.refreshChrome(snapshot: coordinator.snapshot)
            return
        }

        // Fast path: if we have a cached container for THIS tab from a previous visit,
        // just swap visibility. Guard `cached !== paneContainer` ensures we only take
        // this path for tab-switch restores, not for in-place structural changes
        // (e.g. adding a browser pane) where a full rebuild is required.
        var evictedBrowserPanes: [PaneID: BrowserPaneView] = [:]
        if !force, let cached = containerCache[tabID], cached !== paneContainer, cached.superview == terminalHost {
            // Require the full per-tab pane structure (terminals, browser panes, split
            // layout, and zoom) plus exact surface/browser-pane sets to match. Hosts are
            // shared single-instance per surfaceID, and browser/close/zoom changes can
            // happen while a tab is hidden.
            let expectedSurfaces = Set(displayNode.allSurfaceIDs())
            let expectedBrowserPanes = Set(displayNode.allBrowserLeaves().map(\.id))
            let cachedHosts = cached.collectTerminalHosts()
            let cachedBrowsers = cached.collectBrowserPanes()
            if Self.canReuseCachedContainer(
                cachedKey: containerStructureKeys[tabID],
                expectedKey: tabStructureKey,
                cachedSurfaces: Set(cachedHosts.keys),
                expectedSurfaces: expectedSurfaces,
                cachedBrowserPanes: Set(cachedBrowsers.keys),
                expectedBrowserPanes: expectedBrowserPanes
            ) {
                paneContainer?.isHidden = true
                cached.isHidden = false
                paneContainer = cached
                lastStructureKey = key
                activeTabID = tabID
                coordinator.ensureActivePane(for: tab)
                paneContainer?.refreshChrome(snapshot: coordinator.snapshot)
                cachedHosts.values.forEach { $0.forceRepaint() }
                if let sideBrowserHost {
                    _ = sideBrowserHost.prepareForPaneReload(
                        tab: tab,
                        zoomedNode: zoomed,
                        harvestedPaneBrowsers: [:]
                    )
                    sideBrowserHost.didBuildPaneContainer(tab: tab, containerBrowsers: cachedBrowsers)
                    cachedBrowsers.values.forEach { sideBrowserHost.repaintBrowser($0) }
                } else {
                    // WKWebView's remote layer can go stale/black across the isHidden
                    // toggle above just like the Metal-rendered terminal hosts — nudge it
                    // the same way (see BrowserPaneView.forceRepaint()).
                    cachedBrowsers.values.forEach { $0.forceRepaint() }
                }
                return
            }
            // Hosts were stolen or structure is stale — evict and fall through to rebuild,
            // handing surviving browser panes to the rebuilt container so their web views
            // are reused rather than recreated (unclaimed ones are disposed by build).
            evictedBrowserPanes = cachedBrowsers
            containerCache.removeValue(forKey: tabID)
            containerStructureKeys.removeValue(forKey: tabID)
            cached.removeFromSuperview()
        }

        lastStructureKey = key

        if let window = containerView.window, window.firstResponder is KouenTerminalSurfaceView {
            window.makeFirstResponder(nil)
        }

        var affectedHosts: [TerminalHostView] = []
        if let oldHosts = paneContainer?.collectTerminalHosts().values {
            affectedHosts.append(contentsOf: oldHosts)
        }
        affectedHosts.forEach { $0.setPresentsWithTransaction(true) }

        // Harvest and detach hosts so the new container can reuse the surviving ones (same
        // surface IDs). This must happen for every IN-PLACE rebuild of the displayed tab —
        // not just `force` ones. A local structural edit reaches here with `force == false`:
        // `structureFingerprint` (DaemonSyncService) deliberately ignores `.browser` leaves,
        // so ⌘B inserting a browser pane never sets `structureChanged`, and split/close/zoom
        // edits on local snapshots go through `applyLocalSnapshot` the same way. Keying this
        // off `force` alone meant the browser panes of those rebuilds were dropped
        // (`existingBrowserPanes = [:]`) and a brand-new `BrowserPaneView` + WKWebView was
        // constructed every time — losing the page and re-entering the WKWebView black-pane
        // race for no reason. A genuine tab switch (`!force`, different tab) must still leave
        // the old container's hosts intact: they stay alive in the hidden view and the fast
        // path above renders them on the next switch back. Without that guard,
        // detachHostsOnly() empties the cached container so the fast path reveals black.
        let isInPlaceRebuild = force || activeTabID == tabID
        let existingHosts: [SurfaceID: TerminalHostView]
        let harvestedBrowserPanes: [PaneID: BrowserPaneView]
        if isInPlaceRebuild {
            existingHosts = paneContainer?.collectTerminalHosts() ?? [:]
            harvestedBrowserPanes = paneContainer?.collectBrowserPanes() ?? [:]
            paneContainer?.detachHostsOnly()
            for host in existingHosts.values { ZombieHoldRegistry.shared.hold(host) }
        } else {
            existingHosts = [:]
            harvestedBrowserPanes = evictedBrowserPanes
        }
        let existingBrowserPanes: [PaneID: BrowserPaneView]
        let finalDisplayNode: PaneNode
        if let sideBrowserHost {
            let prep = sideBrowserHost.prepareForPaneReload(
                tab: tab,
                zoomedNode: zoomed,
                harvestedPaneBrowsers: harvestedBrowserPanes
            )
            finalDisplayNode = prep.displayNode
            existingBrowserPanes = prep.paneExistingBrowsers
        } else {
            finalDisplayNode = displayNode
            existingBrowserPanes = harvestedBrowserPanes
        }

        // Hide old container.
        // Tab switch: hosts are intact — cache for fast-path revisit.
        // In-place rebuild: detachHostsOnly() already stripped the hosts — caching the
        //   empty shell causes a black screen on the next revisit. Evict instead.
        if let old = paneContainer {
            old.isHidden = true
            if let prevTabID = activeTabID {
                if isInPlaceRebuild {
                    containerCache.removeValue(forKey: prevTabID)
                    containerStructureKeys.removeValue(forKey: prevTabID)
                    old.removeFromSuperview()
                } else {
                    containerCache[prevTabID] = old
                }
            } else {
                if isInPlaceRebuild { ZombieHoldRegistry.shared.hold(old) }
                old.removeFromSuperview()
            }
        }

        let container = PaneContainerView(
            node: finalDisplayNode,
            cwd: tab.cwd,
            themeName: coordinator.snapshot.themeName,
            existingHosts: existingHosts,
            existingBrowserPanes: existingBrowserPanes
        )
        container.translatesAutoresizingMaskIntoConstraints = false
        terminalHost.addSubview(container)
        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: terminalHost.topAnchor),
            container.leadingAnchor.constraint(equalTo: terminalHost.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: terminalHost.trailingAnchor),
            container.bottomAnchor.constraint(equalTo: terminalHost.bottomAnchor),
        ])
        paneContainer = container
        activeTabID = tabID
        // Evict any previous entry for this tab before storing the new one — the old
        // container (if different) would become an orphaned hidden subview with a live
        // Metal surface and display link.
        if let orphan = containerCache[tabID], orphan !== container {
            orphan.removeFromSuperview()
        }
        containerCache[tabID] = container
        containerStructureKeys[tabID] = tabStructureKey
        coordinator.ensureActivePane(for: tab)

        for h in container.collectTerminalHosts().values where !affectedHosts.contains(where: { $0 === h }) {
            h.setPresentsWithTransaction(true)
            affectedHosts.append(h)
        }

        CATransaction.begin()
        CATransaction.setCompletionBlock {
            affectedHosts.forEach { $0.setPresentsWithTransaction(false) }
        }
        containerView.layout()
        CATransaction.commit()
        // Synchronously wake any browser panes attached in the rebuilt container
        // once layout is committed so their remote layer does not stay black.
        let builtBrowsers = container.collectBrowserPanes()
        if let sideBrowserHost {
            sideBrowserHost.didBuildPaneContainer(tab: tab, containerBrowsers: builtBrowsers)
            builtBrowsers.values.forEach { sideBrowserHost.repaintBrowser($0) }
        } else {
            builtBrowsers.values.forEach { $0.forceRepaint() }
        }
    }

    // MARK: - Cache Pruning

    /// Remove cached containers for tabs that no longer exist. Without pruning, every
    /// tab ever visited accumulates a hidden Metal-rendered container in memory forever.
    func pruneCache(keepingTabIDs liveTabIDs: Set<String>) {
        let staleKeys = containerCache.keys.filter { !liveTabIDs.contains($0) }
        for key in staleKeys {
            let container = containerCache.removeValue(forKey: key)
            containerStructureKeys.removeValue(forKey: key)
            container?.collectBrowserPanes().values.forEach { $0.prepareForDisposal() }
            container?.removeFromSuperview()
        }
    }

    // MARK: - Pane Lookup

    func paneShell(for paneID: PaneID) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("pane-\(paneID.uuidString)")
        return paneContainer?.findDescendant(withIdentifier: id)
    }

    // MARK: - Helpers

    static func canReuseCachedContainer(
        cachedKey: String?,
        expectedKey: String,
        cachedSurfaces: Set<SurfaceID>,
        expectedSurfaces: Set<SurfaceID>,
        cachedBrowserPanes: Set<PaneID>,
        expectedBrowserPanes: Set<PaneID>
    ) -> Bool {
        cachedKey == expectedKey
            && cachedSurfaces == expectedSurfaces
            && cachedBrowserPanes == expectedBrowserPanes
    }

    private func paneKey(_ node: PaneNode) -> String {
        switch node {
        case let .leaf(leaf):
            return "l:\(leaf.id.uuidString):\((leaf.activeSurfaceID ?? leaf.surfaceID).uuidString)"
        case let .browser(leaf):
            return "br:\(leaf.id.uuidString)"
        case let .branch(direction, _, first, second):
            return "b:\(direction.rawValue):\(paneKey(first)):\(paneKey(second))"
        }
    }

    private func zoomedNode(for tab: Tab) -> PaneNode? {
        guard let zoomedPaneID = tab.zoomedPaneID else { return nil }
        return leafNode(paneID: zoomedPaneID, in: tab.rootPane)
    }

    private func leafNode(paneID: PaneID, in node: PaneNode) -> PaneNode? {
        switch node {
        case let .leaf(leaf) where leaf.id == paneID:
            return .leaf(leaf)
        case let .branch(_, _, first, second):
            return leafNode(paneID: paneID, in: first) ?? leafNode(paneID: paneID, in: second)
        default:
            return nil
        }
    }
}
