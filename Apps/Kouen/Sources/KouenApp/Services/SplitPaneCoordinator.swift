import AppKit
import Foundation
import KouenCore
import KouenTerminalKit

/// Browser panes an agent created via `kouenBrowserOpen`, keyed by the surface that asked.
/// Only panes created for an agent are tracked — a pane the user opened (or one an agent call
/// merely reused) is never in here, so it is never auto-closed.
struct AgentBrowserPaneTracker {
    private var panes: [SurfaceID: Set<PaneID>] = [:]

    mutating func track(_ paneID: PaneID, origin: SurfaceID) {
        panes[origin, default: []].insert(paneID)
    }

    /// Returns and forgets the panes tracked for `origin`.
    mutating func drain(origin: SurfaceID) -> Set<PaneID> {
        panes.removeValue(forKey: origin) ?? []
    }

    func count(for origin: SurfaceID) -> Int {
        panes[origin]?.count ?? 0
    }

    /// Returns and forgets all tracked panes across every origin.
    mutating func drainAll() -> Set<PaneID> {
        let all = panes.values.reduce(into: Set<PaneID>()) { $0.formUnion($1) }
        panes.removeAll()
        return all
    }

    /// Forgets a single pane wherever it is tracked. Called when the pane is closed by any
    /// means so a later `drain` cannot try to close it again.
    mutating func untrack(_ paneID: PaneID) {
        for (origin, ids) in panes where ids.contains(paneID) {
            var updated = ids
            updated.remove(paneID)
            if updated.isEmpty {
                panes.removeValue(forKey: origin)
            } else {
                panes[origin] = updated
            }
        }
    }
}

/// Handles split pane creation, focus, killing, and pane-tree navigation.
@MainActor
final class SplitPaneCoordinator {
    private unowned let coord: SessionCoordinator
    private var agentBrowserPanes = AgentBrowserPaneTracker()
    private var backgroundBrowserPanes: [PaneID: BrowserPaneView] = [:]
    private var trustedLocalHTMLFiles: [PaneID: URL] = [:]
    private let worktreePicker = SplitWorktreePickerController()

    func takeBackgroundBrowserPane(for paneID: PaneID) -> BrowserPaneView? {
        backgroundBrowserPanes.removeValue(forKey: paneID)
    }

    /// A tab can close without the app's own close actions (`kouen close-tab`, shell exit), so drop
    /// every waiting pane whose leaf is gone from the snapshot.
    func disposeBackgroundBrowserPanes(missingFrom snapshot: SessionSnapshot) {
        guard !backgroundBrowserPanes.isEmpty || !trustedLocalHTMLFiles.isEmpty else { return }
        let live = Set(snapshot.workspaces.flatMap(\.sessions).flatMap(\.tabs)
            .flatMap { $0.rootPane.allBrowserLeaves().map(\.id) })
        for paneID in trustedLocalHTMLFiles.keys where !live.contains(paneID) {
            trustedLocalHTMLFiles.removeValue(forKey: paneID)
        }
        for (paneID, pane) in backgroundBrowserPanes where !live.contains(paneID) {
            backgroundBrowserPanes.removeValue(forKey: paneID)
            pane.prepareForDisposal()
            agentBrowserPanes.untrack(paneID)
            BrowserPaneRegistry.shared.unregister(paneID)
        }
    }

    func consumeTrustedLocalHTML(for paneID: PaneID, url: URL) -> Bool {
        guard let trusted = trustedLocalHTMLFiles.removeValue(forKey: paneID),
              let normalized = BrowserPaneView.normalizedLocalFileURL(url),
              trusted == normalized,
              BrowserPaneView.isAllowedLocalHTMLFileURL(url)
        else { return false }
        return true
    }

    func trackAgentBrowserPane(_ paneID: PaneID, origin: SurfaceID) {
        agentBrowserPanes.track(paneID, origin: origin)
    }

    /// Closes the browser panes `origin` opened for itself — called when its agent goes idle.
    func closeAgentBrowserPanes(origin: SurfaceID) {
        for paneID in agentBrowserPanes.drain(origin: origin) {
            closeBrowserPane(paneID: paneID)
        }
    }

    /// Drops tracked browser-pane ownership when `origin` retires so the dictionary cannot retain dead IDs.
    func forgetOrigin(_ origin: SurfaceID) {
        _ = agentBrowserPanes.drain(origin: origin)
    }

    func trackedAgentBrowserPaneCount(for origin: SurfaceID) -> Int {
        agentBrowserPanes.count(for: origin)
    }

    init(coordinator: SessionCoordinator) {
        self.coord = coordinator
    }

    func splitActivePane(direction: SplitDirection, before: Bool = false) {
        guard let workspace = coord.snapshot.activeWorkspace,
              let tab = workspace.activeTab,
              // Fall back to the last TERMINAL leaf, never a browser leaf — the daemon has no
              // record of browser panes (local-only, see openBrowserPane), so targeting one here
              // would fail server-side with "Pane not found".
              let paneID = coord.activeSurfaceID.flatMap({ paneID(for: $0, in: tab.rootPane) })
                ?? tab.rootPane.allLeaves().last?.id
        else {
            NSLog("[DBG-activestate] splitActivePane() no-op: workspace=\(coord.snapshot.activeWorkspace?.id.uuidString ?? "nil") tab=\(coord.snapshot.activeWorkspace?.activeTab?.id.uuidString ?? "nil") activeSurfaceID=\(coord.activeSurfaceID?.uuidString ?? "nil")")
            return
        }
        NSLog("[DBG-activestate] splitActivePane() workspace=\(workspace.id) tab=\(tab.id) paneID=\(paneID)")
        // Before the picker, which points at the terminal: a section at full size hides it.
        NotificationCenter.default.post(name: .kouenWillSplitPane, object: tab.id.uuidString)
        let anchor = coord.activeSurfaceID.flatMap { coord.terminalHosts.host(for: $0) }
        worktreePicker.choose(tabID: tab.id, currentFolder: currentFolder(of: tab, paneID: paneID), anchor: anchor) { [self] outcome in
            guard case let .split(cwd) = outcome else { return }
            Task {
                let response = await coord.requestDaemon(.newSplit(tabID: tab.id, paneID: paneID, direction: direction, shell: coord.settings.defaultShell, before: before, cwd: cwd))
                await coord.syncFromDaemon()
                if case let .paneID(newPaneID)? = response,
                   let activeTab = coord.snapshot.activeWorkspace?.activeTab,
                   let surfaceID = surfaceID(forPaneID: newPaneID, in: activeTab.rootPane) {
                    coord.setActiveSurface(surfaceID)
                    coord.terminalHosts.host(for: surfaceID)?.focusTerminal()
                }
                worktreePicker.refresh(folder: currentFolder(of: tab, paneID: paneID))
            }
        }
    }

    /// Warms the worktree cache for a tab (no git on the main thread).
    func refreshWorktreeCache(forTab tabID: TabID) {
        for workspace in coord.snapshot.workspaces {
            for session in workspace.sessions {
                if let tab = session.tabs.first(where: { $0.id == tabID }) {
                    worktreePicker.refresh(folder: currentFolder(of: tab, paneID: nil))
                    return
                }
            }
        }
    }

    /// Live cwd of the pane's active surface, else the tab's worktree/cwd.
    private func currentFolder(of tab: Tab, paneID: PaneID?) -> String? {
        let surfaceCwd = paneID.flatMap { leaf(forPaneID: $0, in: tab.rootPane) }.flatMap { leaf in
            leaf.surfaces.first { $0.id == (leaf.activeSurfaceID ?? leaf.surfaceID) }?.cwd
        }
        return [surfaceCwd, tab.worktreePath, tab.cwd].compactMap { $0 }.first { !$0.isEmpty }
    }

    func splitActivePaneAndRun(direction: SplitDirection, command: String) {
        guard let workspace = coord.snapshot.activeWorkspace,
              let tab = workspace.activeTab,
              let paneID = coord.activeSurfaceID.flatMap({ paneID(for: $0, in: tab.rootPane) })
                ?? tab.rootPane.allPaneIDs().last
        else { return }
        NotificationCenter.default.post(name: .kouenWillSplitPane, object: tab.id.uuidString)
        Task {
            guard case let .paneID(newPaneID)? = await coord.requestDaemon(.newSplit(
                tabID: tab.id,
                paneID: paneID,
                direction: direction,
                shell: coord.settings.defaultShell
            )) else {
                await coord.syncFromDaemon()
                return
            }
            await coord.syncFromDaemon()
            guard let activeTab = coord.snapshot.activeWorkspace?.activeTab,
                  let surfaceID = surfaceID(forPaneID: newPaneID, in: activeTab.rootPane)
            else { return }
            coord.setActiveSurface(surfaceID)
            coord.terminalHosts.host(for: surfaceID)?.focusTerminal()
            await coord.requestDaemon(.sendData(surfaceID: surfaceID.uuidString, data: Data((command + "\r").utf8), origin: .human))
        }
    }

    // MARK: - Saved Layouts (M5)

    func listSavedLayouts() async -> [SavedLayout] {
        guard case let .savedLayouts(list)? = await coord.requestDaemon(.savedLayoutList) else { return [] }
        return list
    }

    func saveCurrentLayout(name: String) {
        guard let tab = coord.snapshot.activeWorkspace?.activeTab else { return }
        Task {
            _ = await coord.requestDaemon(.savedLayoutSave(name: name, tabID: tab.id))
        }
    }

    func deleteSavedLayout(id: UUID) {
        Task {
            _ = await coord.requestDaemon(.savedLayoutDelete(id: id))
        }
    }

    /// Creates a new tab in the active workspace and rebuilds `layout.shape` inside it —
    /// fresh empty shells at every leaf, matching only the split structure. Never restores
    /// any running process; that's daemon session-restore's job, a separate feature.
    func applySavedLayout(_ layout: SavedLayout) {
        guard let workspaceID = coord.snapshot.activeWorkspace?.id else { return }
        Task {
            guard case let .tabID(newTabID)? = await coord.requestDaemon(
                .newTab(workspaceID: workspaceID, cwd: nil, shell: nil)
            ) else {
                await coord.syncFromDaemon()
                return
            }
            await coord.syncFromDaemon()
            guard let rootPaneID = coord.snapshot.activeWorkspace?.sessions
                .flatMap({ $0.tabs })
                .first(where: { $0.id == newTabID })?
                .rootPane.allPaneIDs().first
            else { return }
            await applyLayoutShape(layout.shape, at: rootPaneID, tabID: newTabID)
            await coord.syncFromDaemon()
        }
    }

    private func applyLayoutShape(_ shape: PaneLayoutShape, at paneID: PaneID, tabID: TabID) async {
        guard case let .branch(direction, _, first, second) = shape else { return }
        guard case let .paneID(newPaneID)? = await coord.requestDaemon(.newSplit(
            tabID: tabID, paneID: paneID, direction: direction, shell: coord.settings.defaultShell
        )) else {
            return
        }
        // Ratio is not restored in v1 (documented cut, design.md) — every split lands at
        // the daemon's default 0.5.
        await applyLayoutShape(first, at: paneID, tabID: tabID)
        await applyLayoutShape(second, at: newPaneID, tabID: tabID)
    }

    func focusPaneDirectional(_ direction: DirectionalAxis) {
        guard let workspace = coord.snapshot.activeWorkspace,
              let tab = workspace.activeTab,
              let paneID = coord.activeSurfaceID.flatMap({ paneID(for: $0, in: tab.rootPane) })
                ?? tab.rootPane.allPaneIDs().last
        else { return }
        Task {
            if case let .surfaceID(raw)? = await coord.requestDaemon(.selectPaneDirectional(currentPaneID: paneID, direction: direction)),
               let surfaceID = UUID(uuidString: raw) {
                await coord.syncFromDaemon()
                coord.setActiveSurface(surfaceID)
                coord.terminalHosts.host(for: surfaceID)?.focusTerminal()
            } else {
                await coord.syncFromDaemon()
            }
        }
    }

    func splitPaneSurface(
        tabID: TabID,
        sourcePaneID: PaneID,
        surfaceID: SurfaceID,
        targetPaneID: PaneID,
        direction: SplitDirection,
        beforeTarget: Bool
    ) {
        coord.requestDaemon(.splitPaneSurface(
            tabID: tabID,
            sourcePaneID: sourcePaneID,
            surfaceID: surfaceID,
            targetPaneID: targetPaneID,
            direction: direction,
            beforeTarget: beforeTarget
        ))
        coord.syncFromDaemon()
    }

    func splitTab(workspaceID: WorkspaceID, tabID: TabID, direction: SplitDirection) {
        coord.selectTab(workspaceID: workspaceID, tabID: tabID)
        splitActivePane(direction: direction)
    }

    func splitSession(workspaceID: WorkspaceID, sessionID: SessionID, direction: SplitDirection) {
        coord.selectSession(workspaceID: workspaceID, sessionID: sessionID)
        splitActivePane(direction: direction)
    }

    func killActivePane() {
        guard let workspace = coord.snapshot.activeWorkspace,
              let tab = workspace.activeTab
        else { return }
        // If a browser pane is currently active in the tab, close that browser pane directly
        // rather than killing the underlying terminal pane.
        let activeBrowserPaneID = tab.activePaneID.flatMap { activeID in
            tab.rootPane.allBrowserLeaves().contains(where: { $0.id == activeID }) ? activeID : nil
        }
        guard let paneID = activeBrowserPaneID
                ?? coord.activeSurfaceID.flatMap({ paneID(for: $0, in: tab.rootPane) })
                ?? tab.rootPane.allPaneIDs().last
        else { return }
        killPane(paneID: paneID)
    }

    func killPane(paneID: PaneID) {
        if coord.snapshot.workspaces.contains(where: { ws in
            ws.sessions.contains(where: { session in
                session.tabs.contains(where: { tab in
                    tab.rootPane.allBrowserLeaves().contains(where: { $0.id == paneID })
                })
            })
        }) {
            closeBrowserPane(paneID: paneID)
            return
        }
        // An agent's browser panes are owned by the terminal surface(s) it ran in — if the
        // agent's pane is killed, those browser panes must not outlive it.
        for surfaceID in surfaceIDs(forPaneID: paneID) {
            closeAgentBrowserPanes(origin: surfaceID)
        }
        coord.requestDaemon(.killPane(paneID: paneID))
        coord.syncFromDaemon()
    }

    /// Dispose and unregister every browser pane inside `tabs`, and drain any agent-owned
    /// browser panes belonging to those tabs' terminal surfaces.
    func disposeBrowserPanes(in tabs: [Tab]) {
        for tab in tabs {
            for browserLeaf in tab.rootPane.allBrowserLeaves() {
                trustedLocalHTMLFiles.removeValue(forKey: browserLeaf.id)
                let pending = backgroundBrowserPanes.removeValue(forKey: browserLeaf.id)
                (pending ?? BrowserPaneRegistry.shared.get(browserLeaf.id))?.prepareForDisposal()
                agentBrowserPanes.untrack(browserLeaf.id)
                BrowserPaneRegistry.shared.unregister(browserLeaf.id)
            }
            for surfaceID in tab.rootPane.allSurfaceIDs() {
                closeAgentBrowserPanes(origin: surfaceID)
            }
        }
    }

    /// Tear down all registered browser panes and drain tracker state on app quit (`⌘Q`).
    func disposeAllBrowserPanesForQuit() {
        trustedLocalHTMLFiles.removeAll()
        let pendingPanes = Array(backgroundBrowserPanes.values)
        backgroundBrowserPanes.removeAll()
        for pane in pendingPanes {
            pane.prepareForDisposal()
            BrowserPaneRegistry.shared.unregister(pane.paneID)
        }
        let tracked = agentBrowserPanes.drainAll()
        for paneID in tracked {
            BrowserPaneRegistry.shared.get(paneID)?.prepareForDisposal()
            BrowserPaneRegistry.shared.unregister(paneID)
        }
        for pane in BrowserPaneRegistry.shared.allRegisteredPanes() {
            pane.prepareForDisposal()
            BrowserPaneRegistry.shared.unregister(pane.paneID)
        }
    }

    /// Every surface hosted anywhere in `paneID`'s leaf, across all workspaces/sessions/tabs.
    private func surfaceIDs(forPaneID paneID: PaneID) -> [SurfaceID] {
        var found: [SurfaceID] = []
        for workspace in coord.snapshot.workspaces {
            for session in workspace.sessions {
                for tab in session.tabs {
                    if let leaf = leaf(forPaneID: paneID, in: tab.rootPane) {
                        found.append(contentsOf: leaf.surfaceIDs)
                    }
                }
            }
        }
        return found
    }

    private func leaf(forPaneID paneID: PaneID, in node: PaneNode) -> PaneLeaf? {
        switch node {
        case let .leaf(leaf):
            return leaf.id == paneID ? leaf : nil
        case let .branch(_, _, first, second):
            return leaf(forPaneID: paneID, in: first) ?? leaf(forPaneID: paneID, in: second)
        case .browser:
            return nil
        }
    }

    // MARK: - Pane tree helpers

    func paneID(for surfaceID: SurfaceID, in node: PaneNode) -> PaneID? {
        switch node {
        case let .leaf(leaf) where leaf.surfaceIDs.contains(surfaceID):
            return leaf.id
        case let .branch(_, _, first, second):
            return paneID(for: surfaceID, in: first) ?? paneID(for: surfaceID, in: second)
        default:
            return nil
        }
    }

    func preferredSurfaceID(forTab tabID: TabID) -> SurfaceID? {
        tab(forID: tabID).flatMap { Self.preferredSurfaceID(in: $0) }
    }

    private func tab(forID tabID: TabID) -> Tab? {
        for workspace in coord.snapshot.workspaces {
            for session in workspace.sessions {
                if let tab = session.tabs.first(where: { $0.id == tabID }) {
                    return tab
                }
            }
        }
        return nil
    }

    nonisolated static func preferredSurfaceID(in tab: Tab) -> SurfaceID? {
        if let activePaneID = tab.activePaneID,
           let activeLeaf = tab.rootPane.allLeaves().first(where: { $0.id == activePaneID }) {
            return activeLeaf.activeSurfaceID ?? activeLeaf.surfaceID
        }
        return tab.rootPane.allSurfaceIDs().first
    }

    func surfaceID(forPaneID paneID: PaneID, in node: PaneNode) -> SurfaceID? {
        switch node {
        case let .leaf(leaf): return leaf.id == paneID ? leaf.surfaceID : nil
        case let .branch(_, _, first, second):
            return surfaceID(forPaneID: paneID, in: first) ?? surfaceID(forPaneID: paneID, in: second)
        case .browser:
            return nil
        }
    }

    func surfaceID(forPane paneID: PaneID, in node: PaneNode) -> SurfaceID? {
        switch node {
        case let .leaf(leaf) where leaf.id == paneID:
            return leaf.activeSurfaceID ?? leaf.surfaceID
        case let .branch(_, _, first, second):
            return surfaceID(forPane: paneID, in: first) ?? surfaceID(forPane: paneID, in: second)
        default:
            return nil
        }
    }

    /// `originSurfaceID`: anchors the new browser pane to the tab that surface actually
    /// lives in (e.g. the MCP-calling agent's own pane, via its `KOUEN_SURFACE` env var)
    /// instead of whatever tab the human currently has focused — an agent working in
    /// session A shouldn't have its `kouenBrowserOpen` land in session B just because a
    /// human happened to be looking at B. Falls back to the active tab only when there is
    /// no origin surface at all (menu/keyboard-triggered opens have no originating agent
    /// surface); a present-but-unresolvable origin surface no-ops instead of misrouting.
    @discardableResult
    func openBrowserPane(
        url: URL,
        direction: SplitDirection,
        paneID: PaneID = UUID(),
        originSurfaceID: SurfaceID? = nil,
        allowLocalHTMLFile: Bool = true
    ) -> PaneID? {
        let tab: Tab?
        if let originSurfaceID {
            tab = coord.surfaceIndex[originSurfaceID]?.tab
        } else {
            tab = coord.snapshot.activeWorkspace?.activeTab
        }
        guard let tab else { return nil }

        let resolvedURL: URL
        if let savedURLString = UserDefaults.standard.string(forKey: "browserPane.\(paneID.uuidString).url"),
           let savedURL = URL(string: savedURLString) {
            resolvedURL = savedURL
        } else {
            resolvedURL = url
        }

        let isTrustedLocalHTML: Bool
        if resolvedURL.isFileURL {
            // Only user-initiated opens (no origin surface, not MCP) of an existing
            // local .html/.htm file are allowed.
            guard originSurfaceID == nil,
                  allowLocalHTMLFile,
                  BrowserPaneView.isAllowedLocalHTMLFileURL(resolvedURL)
            else { return nil }
            isTrustedLocalHTML = true
        } else {
            guard BrowserPaneView.isAllowedNavigationURL(resolvedURL) else { return nil }
            isTrustedLocalHTML = false
        }

        // Reuse existing browser pane in this tab by creating a new tab instead of splitting a new pane
        if let existingPaneID = DaemonSyncService.existingBrowserPaneID(inTab: tab),
           let existing = BrowserPaneRegistry.shared.get(existingPaneID) {
            existing.createTab(url: resolvedURL, allowLocalFile: isTrustedLocalHTML)
            NotificationCenter.default.post(
                name: .kouenBrowserActivated,
                object: tab.id.uuidString,
                userInfo: ["userInitiated": originSurfaceID == nil]
            )
            existing.window?.makeFirstResponder(existing.webView)
            return existingPaneID
        }

        let browserLeaf = BrowserLeaf(id: paneID, url: resolvedURL)

        var updatedSnapshot = coord.snapshot
        for (wIdx, ws) in updatedSnapshot.workspaces.enumerated() {
            for (sIdx, session) in ws.sessions.enumerated() {
                for (tIdx, t) in session.tabs.enumerated() {
                    if t.id == tab.id {
                        var updatedTab = t
                        var root = updatedTab.rootPane
                        // Insert browser at the root level (right/bottom of entire tab)
                        // so it sits beside all terminal panes, not nested inside one split.
                        let existing = root
                        root = .branch(direction: direction, ratio: 0.6, first: existing, second: .browser(browserLeaf))
                        updatedTab.rootPane = root
                        updatedTab.activePaneID = paneID
                        updatedTab.lastActivePaneID = tab.activePaneID
                        updatedSnapshot.workspaces[wIdx].sessions[sIdx].tabs[tIdx] = updatedTab

                        let isBackgroundTab = tab.id != coord.snapshot.activeWorkspace?.activeTab?.id
                        if isBackgroundTab {
                            // Eagerly create and hold background-tab browser panes so MCP calls
                            // find them in BrowserPaneRegistry before the user switches to the tab.
                            backgroundBrowserPanes[paneID] = BrowserPaneView(
                                url: resolvedURL, paneID: paneID, allowLocalFile: isTrustedLocalHTML
                            )
                        } else if isTrustedLocalHTML, let normalized = BrowserPaneView.normalizedLocalFileURL(resolvedURL) {
                            trustedLocalHTMLFiles[paneID] = normalized
                        }
                        NotificationCenter.default.post(
                            name: .kouenBrowserActivated,
                            object: tab.id.uuidString,
                            userInfo: ["userInitiated": originSurfaceID == nil]
                        )
                        coord.daemonSyncService.applyLocalSnapshot(updatedSnapshot)
                        return paneID
                    }
                }
            }
        }
        return nil
    }

    private func insertBrowserLeaf(
        _ browserLeaf: BrowserLeaf,
        into node: inout PaneNode,
        targetPaneID: PaneID,
        direction: SplitDirection
    ) -> Bool {
        switch node {
        case let .leaf(leaf):
            if leaf.id == targetPaneID {
                node = .branch(direction: direction, ratio: 0.5, first: .leaf(leaf), second: .browser(browserLeaf))
                return true
            }
            return false
        case let .browser(bleaf):
            if bleaf.id == targetPaneID {
                node = .branch(direction: direction, ratio: 0.5, first: .browser(bleaf), second: .browser(browserLeaf))
                return true
            }
            return false
        case .branch(let d, let r, var first, var second):
            if insertBrowserLeaf(browserLeaf, into: &first, targetPaneID: targetPaneID, direction: direction) {
                node = .branch(direction: d, ratio: r, first: first, second: second)
                return true
            }
            if insertBrowserLeaf(browserLeaf, into: &second, targetPaneID: targetPaneID, direction: direction) {
                node = .branch(direction: d, ratio: r, first: first, second: second)
                return true
            }
            return false
        }
    }

    /// Remove a browser pane from the app-side snapshot and deregister it.
    func closeBrowserPane(paneID: PaneID) {
        // Deterministic teardown: stop navigation/timers and detach the web views before the
        // registry drops its reference, so the WebKit content process can exit promptly and no
        // work item survives the pane. Then forget the pane so a later drain cannot re-close it.
        trustedLocalHTMLFiles.removeValue(forKey: paneID)
        let pending = backgroundBrowserPanes.removeValue(forKey: paneID)
        (pending ?? BrowserPaneRegistry.shared.get(paneID))?.prepareForDisposal()
        agentBrowserPanes.untrack(paneID)
        BrowserPaneRegistry.shared.unregister(paneID)
        var updatedSnapshot = coord.snapshot
        for (wIdx, ws) in updatedSnapshot.workspaces.enumerated() {
            for (sIdx, session) in ws.sessions.enumerated() {
                for (tIdx, tab) in session.tabs.enumerated() {
                    var root = tab.rootPane
                    if removePaneNode(paneID: paneID, from: &root) {
                        updatedSnapshot.workspaces[wIdx].sessions[sIdx].tabs[tIdx].rootPane = root
                        coord.daemonSyncService.applyLocalSnapshot(updatedSnapshot)
                        return
                    }
                }
            }
        }
    }

    /// Returns true and removes the node with matching paneID, collapsing the branch.
    @discardableResult
    func removePaneNode(paneID: PaneID, from node: inout PaneNode) -> Bool {
        switch node {
        case let .leaf(leaf) where leaf.id == paneID: return true
        case let .browser(leaf) where leaf.id == paneID: return true
        case .branch(let dir, let ratio, var first, var second):
            if removePaneNode(paneID: paneID, from: &first) {
                if first.paneID == paneID {
                    node = second
                } else {
                    node = .branch(direction: dir, ratio: ratio, first: first, second: second)
                }
                return true
            }
            if removePaneNode(paneID: paneID, from: &second) {
                if second.paneID == paneID {
                    node = first
                } else {
                    node = .branch(direction: dir, ratio: ratio, first: first, second: second)
                }
                return true
            }
            return false
        default: return false
        }
    }

    // MARK: - Drag-and-drop (P27)

    func swapPanes(srcPaneID: PaneID, dstPaneID: PaneID) {
        Task {
            await coord.requestDaemon(.swapPanes(srcPaneID: srcPaneID, dstPaneID: dstPaneID))
            await coord.syncFromDaemon()
        }
    }

    func movePaneToDirection(sourcePaneID: PaneID, destPaneID: PaneID, direction: SplitDirection, before: Bool) {
        Task {
            await coord.requestDaemon(.joinPane(sourcePaneID: sourcePaneID, destPaneID: destPaneID, direction: direction, before: before))
            await coord.syncFromDaemon()
        }
    }
}
