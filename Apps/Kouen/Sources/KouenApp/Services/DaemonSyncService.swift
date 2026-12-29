import AppKit
import Foundation
import KouenCore
import KouenTerminalEngine
import KouenTerminalKit
import KouenTheme

/// Handles daemon IPC, snapshot hydration, metadata refresh, and structure indexing.
@MainActor
final class DaemonSyncService {
    private unowned let coord: SessionCoordinator
    private let daemon = DaemonSessionService()
    private(set) var snapshot = SessionSnapshot()
    private var cachedStructureFingerprint: StructureFingerprint?
    private(set) var lastRevision = -1
    private var metadataTask: Task<Void, Never>?
    private(set) var snapshotRefreshTask: Task<Void, Never>?
    var pendingSnapshotRevision: Int?
    private let snapshotSub = ResubscribingSlot<DaemonSubscription>()
    private let taskSub = ResubscribingSlot<DaemonSubscription>()

    init(coordinator: SessionCoordinator) {
        self.coord = coordinator
    }

    // MARK: - Endpoint

    func switchEndpoint(_ endpoint: Endpoint) {
        daemon.switchEndpoint(endpoint)
        snapshotSub.reset()
        taskSub.reset()
        ensureSnapshotSubscription()
    }

    func ensureSnapshotSubscription() {
        ensureTaskSubscription()
        snapshotSub.ensure { [weak self] onEnd in
            // `onEnd` (daemon restart / dropped socket) re-subscribes through the slot, which
            // ignores the end of a subscription `switchEndpoint` already replaced.
            let client = DaemonClient(endpoint: self?.daemon.endpoint ?? .localControlSocket)
            return try client.subscribeSnapshot(
                label: "KouenGUI",
                onRevision: { [weak self] revision in
                    guard let self else { return }
                    Task { @MainActor in
                        guard revision != self.lastRevision,
                              revision != self.pendingSnapshotRevision else { return }
                        self.pendingSnapshotRevision = revision
                        self.scheduleSnapshotRefresh()
                    }
                },
                onBrowserRequest: { [weak self] id, paneID, req in
                    guard let self else { return }
                    Task { @MainActor in
                        await self.handleBrowserRequest(id: id, req: req)
                    }
                },
                onOpenGitPanel: { repoPath in
                    Task { @MainActor in
                        NotificationCenter.default.post(
                            name: .kouenOpenGitPanel,
                            object: nil,
                            userInfo: repoPath.map { ["repoPath": $0] }
                        )
                    }
                },
                onActivateWindow: {
                    // `kouen-cli workspace-open` drove the select; bring the Mac window forward to it.
                    Task { @MainActor in WindowActivator.bringKouenToFront() }
                },
                onCopyModeRequested: { surfaceID, enabled in
                    Task { @MainActor in Self.applyCopyMode(surfaceID: surfaceID, enabled: enabled) }
                },
                onEnd: onEnd
            )
        }
    }

    /// `kouen-cli copy-mode`: enter/leave copy mode on the surface; no-op when the surface has no
    /// host in this app or is already in the requested state.
    static func applyCopyMode(surfaceID: String, enabled: Bool) {
        guard let id = SurfaceID(uuidString: surfaceID),
              let host = TerminalPaneRegistryAccess.host(for: id), host.isInCopyMode != enabled else { return }
        if enabled { host.enterCopyMode(modeKeys: KouenOptions.shared.get("mode-keys", scope: .global)?.stringValue ?? "vi") }
        else { host.exitCopyMode() }
    }

    private func ensureTaskSubscription() {
        let hadSub = taskSub.current != nil
        taskSub.ensure { [weak self] onEnd in
            try DaemonClient(endpoint: self?.daemon.endpoint ?? .localControlSocket).subscribeSnapshot(
                label: "KouenGUI.tasks",
                onRevision: { _ in },
                onTasksChanged: {
                    DispatchQueue.main.async {
                        NotificationCenter.default.post(name: NotificationBus.shared.tasksChanged, object: nil)
                    }
                },
                onEnd: onEnd
            )
        }
        if !hadSub, taskSub.current != nil {
            NotificationCenter.default.post(name: NotificationBus.shared.tasksChanged, object: nil)
        }
    }

    /// Resolves which tab a `kouenBrowserOpen` request targets: the origin surface's own tab
    /// when known. Falls back to whatever tab is currently active ONLY when there is no origin
    /// surface at all (menu/keyboard-triggered opens have no originating agent surface) — an
    /// agent call that DOES have an origin surface but fails to resolve it (stale/race) must
    /// never silently land wherever the human happens to be looking instead.
    nonisolated static func targetTab(originSurfaceID: SurfaceID?, surfaceIndex: [SurfaceID: (tab: Tab, tabID: TabID)], activeTab: Tab?) -> Tab? {
        guard let originSurfaceID else { return activeTab }
        return surfaceIndex[originSurfaceID]?.tab
    }

    /// The pane id of a browser pane already open in `tab`, if any — reuse must be scoped to
    /// the request's own target tab, not any browser pane open anywhere in the app (that used
    /// to hijack an agent's kouenBrowserOpen into whatever tab happened to have one already,
    /// defeating the origin-tab routing above entirely).
    nonisolated static func existingBrowserPaneID(inTab tab: Tab?) -> PaneID? {
        tab?.rootPane.allBrowserLeaves().first?.id
    }

    static func browserOpenValidationError(for url: URL) -> BrowserResponsePayload? {
        guard !BrowserPaneView.isAllowedNavigationURL(url) else { return nil }
        let schemeDesc = url.scheme ?? "unknown"
        return .error("Blocked unsupported URL scheme '\(schemeDesc)' — only http, https, and about:blank are allowed")
    }

    private func handleBrowserRequest(id: UUID, req: BrowserRequestPayload) async {
        switch req {
        case let .open(url, direction, originSurfaceID):
            if let errorResponse = Self.browserOpenValidationError(for: url) {
                _ = await request(.browserResponse(id: id, response: errorResponse))
                return
            }
            let targetTab = Self.targetTab(
                originSurfaceID: originSurfaceID, surfaceIndex: coord.surfaceIndex, activeTab: coord.snapshot.activeWorkspace?.activeTab
            )
            guard targetTab != nil || originSurfaceID == nil else {
                _ = await request(.browserResponse(id: id, response: .error("Origin session not found — refusing to open browser in a different session")))
                return
            }
            if let existingPaneID = Self.existingBrowserPaneID(inTab: targetTab),
               let existing = BrowserPaneRegistry.shared.get(existingPaneID) {
                existing.createTab(url: url)
                if let tabID = targetTab?.id.uuidString {
                    NotificationCenter.default.post(
                        name: .kouenBrowserActivated,
                        object: tabID,
                        userInfo: ["userInitiated": originSurfaceID == nil]
                    )
                }
                _ = await request(.browserResponse(id: id, response: .open(paneID: existing.paneID)))
            } else {
                let newPaneID = UUID()
                coord.splitPaneCoordinator.openBrowserPane(
                    url: url, direction: direction ?? .horizontal, paneID: newPaneID,
                    originSurfaceID: originSurfaceID, allowLocalHTMLFile: false
                )
                if let originSurfaceID {
                    coord.splitPaneCoordinator.trackAgentBrowserPane(newPaneID, origin: originSurfaceID)
                }
                _ = await request(.browserResponse(id: id, response: .open(paneID: newPaneID)))
            }

        case let .navigate(paneID, url):
            guard let view = BrowserPaneRegistry.shared.get(paneID) else {
                _ = await request(.browserResponse(id: id, response: .error("Browser pane not found")))
                return
            }
            if view.navigate(to: url) {
                _ = await request(.browserResponse(id: id, response: .ok))
            } else {
                let schemeDesc = url.scheme ?? "unknown"
                _ = await request(.browserResponse(id: id, response: .error("Blocked unsupported URL scheme '\(schemeDesc)' — only http, https, and about:blank are allowed")))
            }

        case let .wait(paneID, timeoutSeconds):
            guard let view = BrowserPaneRegistry.shared.get(paneID) else {
                _ = await request(.browserResponse(id: id, response: .error("Browser pane not found")))
                return
            }
            do {
                try await view.waitForLoad(timeout: timeoutSeconds ?? 30.0)
                _ = await request(.browserResponse(id: id, response: .ok))
            } catch {
                _ = await request(.browserResponse(id: id, response: .error(error.localizedDescription)))
            }

        case let .snapshot(paneID, interactive):
            guard let view = BrowserPaneRegistry.shared.get(paneID) else {
                _ = await request(.browserResponse(id: id, response: .error("Browser pane not found")))
                return
            }
            do {
                let snap = try await view.snapshot(interactive: interactive ?? false)
                _ = await request(.browserResponse(id: id, response: .snapshot(snap)))
            } catch {
                _ = await request(.browserResponse(id: id, response: .error(error.localizedDescription)))
            }

        case let .interact(paneID, action, elementID, text):
            guard let view = BrowserPaneRegistry.shared.get(paneID) else {
                _ = await request(.browserResponse(id: id, response: .error("Browser pane not found")))
                return
            }

            // Look the element up by the `data-kouen-ref` attribute `snapshot()` stamped it
            // with (BrowserPaneView.swift), not by re-enumerating a selector list and indexing
            // positionally. The old positional approach used a DIFFERENT (shorter) selector
            // list than snapshot's, so any element matched only by snapshot's extra selectors
            // ([role=link]/[role=checkbox]/etc.) ahead of the target silently shifted every
            // index after it — interact would click the wrong element with no error. Attribute
            // lookup is also immune to the DOM reshaping between the snapshot call and this one
            // (ads/lazy-load/SPA re-render): a stale or already-gone ref now correctly reports
            // "element not found" instead of hitting whatever now happens to sit at that index.
            guard let script = Self.interactScript(action: action, elementID: elementID, text: text) else {
                _ = await request(.browserResponse(id: id, response: .error("Unknown action '\(action)'")))
                return
            }

            do {
                let jsonResult = try await view.evaluateJS(script)
                struct JSResult: Codable {
                    var ok: Bool
                    var error: String?
                }
                if let data = jsonResult.data(using: .utf8),
                   let parsed = try? JSONDecoder().decode(JSResult.self, from: data) {
                    if parsed.ok {
                        _ = await request(.browserResponse(id: id, response: .ok))
                    } else {
                        _ = await request(.browserResponse(id: id, response: .error(parsed.error ?? "Interaction failed")))
                    }
                } else {
                    _ = await request(.browserResponse(id: id, response: .ok))
                }
            } catch {
                _ = await request(.browserResponse(id: id, response: .error(error.localizedDescription)))
            }

        case let .cookies(paneID):
            guard let view = BrowserPaneRegistry.shared.get(paneID) else {
                _ = await request(.browserResponse(id: id, response: .error("Browser pane not found")))
                return
            }
            let jar = await view.cookies()
            _ = await request(.browserResponse(id: id, response: .cookies(jar)))

        case let .storage(paneID, storageType):
            guard let view = BrowserPaneRegistry.shared.get(paneID) else {
                _ = await request(.browserResponse(id: id, response: .error("Browser pane not found")))
                return
            }
            do {
                let items = try await view.storage(type: storageType)
                _ = await request(.browserResponse(id: id, response: .storage(items)))
            } catch {
                _ = await request(.browserResponse(id: id, response: .error(error.localizedDescription)))
            }

        case let .network(paneID):
            guard let view = BrowserPaneRegistry.shared.get(paneID) else {
                _ = await request(.browserResponse(id: id, response: .error("Browser pane not found")))
                return
            }
            do {
                let entries = try await view.networkRequests()
                _ = await request(.browserResponse(id: id, response: .network(entries)))
            } catch {
                _ = await request(.browserResponse(id: id, response: .error(error.localizedDescription)))
            }

        case let .screenshot(paneID):
            guard let view = BrowserPaneRegistry.shared.get(paneID) else {
                _ = await request(.browserResponse(id: id, response: .error("Browser pane not found")))
                return
            }
            do {
                let base64 = try await view.screenshot()
                _ = await request(.browserResponse(id: id, response: .screenshot(base64)))
            } catch {
                _ = await request(.browserResponse(id: id, response: .error(error.localizedDescription)))
            }

        case let .close(paneID):
            coord.splitPaneCoordinator.killPane(paneID: paneID)
            _ = await request(.browserResponse(id: id, response: .ok))

        case let .evaluate(paneID, script):
            guard let view = BrowserPaneRegistry.shared.get(paneID) else {
                _ = await request(.browserResponse(id: id, response: .error("Browser pane not found")))
                return
            }
            do {
                let result = try await view.evaluateJS(script)
                _ = await request(.browserResponse(id: id, response: .text(result)))
            } catch {
                _ = await request(.browserResponse(id: id, response: .error(error.localizedDescription)))
            }

        case let .goBack(paneID):
            guard let view = BrowserPaneRegistry.shared.get(paneID) else {
                _ = await request(.browserResponse(id: id, response: .error("Browser pane not found")))
                return
            }
            view.webView.goBack()
            _ = await request(.browserResponse(id: id, response: .ok))

        case let .goForward(paneID):
            guard let view = BrowserPaneRegistry.shared.get(paneID) else {
                _ = await request(.browserResponse(id: id, response: .error("Browser pane not found")))
                return
            }
            view.webView.goForward()
            _ = await request(.browserResponse(id: id, response: .ok))

        case let .reload(paneID):
            guard let view = BrowserPaneRegistry.shared.get(paneID) else {
                _ = await request(.browserResponse(id: id, response: .error("Browser pane not found")))
                return
            }
            view.reloadActiveTab()
            _ = await request(.browserResponse(id: id, response: .ok))
        }
    }

    // MARK: - Sync

    func scheduleSnapshotRefresh() {
        guard !AppIdleThrottle.shared.isSuspended else { return }
        guard snapshotRefreshTask == nil else { return }
        snapshotRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while true {
                pendingSnapshotRevision = nil
                _ = await coord.syncFromDaemon()
                guard let pendingSnapshotRevision, pendingSnapshotRevision != lastRevision else {
                    snapshotRefreshTask = nil
                    return
                }
            }
        }
    }

    var ensureSubscriptionForTest: (() -> Void)?
    var noteDaemonErrorForTest: ((Error) -> Void)?
    var syncFetchSnapshotForTest: (() throws -> SessionSnapshot)?
    var asyncFetchSnapshotForTest: (() async throws -> SessionSnapshot)?
    var requestForTest: ((IPCRequest) -> IPCResponse?)?

    @discardableResult
    func sync(metadataOnly: Bool = false) -> Bool {
        if let hook = ensureSubscriptionForTest {
            hook()
        } else {
            ensureSnapshotSubscription()
        }
        snapshotFetchSeq &+= 1
        let seq = snapshotFetchSeq
        let remote: SessionSnapshot
        do {
            remote = try syncFetchSnapshotForTest?() ?? daemon.fetchSnapshot()
        } catch {
            fputs("Kouen: snapshot fetch failed: \(error)\n", kouenStderr)
            if seq > lastAppliedFetchSeq {
                if let hook = noteDaemonErrorForTest { hook(error) } else { coord.noteDaemonError(error) }
            }
            return false
        }
        guard seq > lastAppliedFetchSeq else { return true }
        lastAppliedFetchSeq = seq
        StartupMetrics.shared.mark(.firstSnapshot)
        applySnapshot(remote, metadataOnly: metadataOnly)
        return true
    }

    private var snapshotFetchSeq: UInt64 = 0
    private var lastAppliedFetchSeq: UInt64 = 0

    @discardableResult
    func sync(metadataOnly: Bool = false) async -> Bool {
        if let hook = ensureSubscriptionForTest {
            hook()
        } else {
            ensureSnapshotSubscription()
        }
        snapshotFetchSeq &+= 1
        let seq = snapshotFetchSeq
        let remote: SessionSnapshot
        do {
            if let override = asyncFetchSnapshotForTest {
                remote = try await override()
            } else {
                remote = try await daemon.fetchSnapshot()
            }
        } catch {
            fputs("Kouen: snapshot fetch failed: \(error)\n", kouenStderr)
            if seq > lastAppliedFetchSeq {
                if let hook = noteDaemonErrorForTest { hook(error) } else { coord.noteDaemonError(error) }
            }
            return false
        }
        // Drop responses from earlier async fetches that returned after a newer fetch already applied.
        // Return true so callers do not treat a dropped stale response as a daemon error.
        guard seq > lastAppliedFetchSeq else { return true }
        lastAppliedFetchSeq = seq
        StartupMetrics.shared.mark(.firstSnapshot)
        applySnapshot(remote, metadataOnly: metadataOnly)
        return true
    }

    private func applySnapshot(_ remote: SessionSnapshot, metadataOnly: Bool, preserveBrowserPanes: Bool = true) {
        let remoteStructure = Self.structureFingerprint(remote)
        let localStructure = cachedStructureFingerprint ?? Self.structureFingerprint(snapshot)
        let structureChanged = remoteStructure != localStructure
        let merged = preserveBrowserPanes
            ? Self.snapshotPreservingBrowserPanes(local: snapshot, remote: remote) { [coord] paneID, node in
                _ = coord.splitPaneCoordinator.removePaneNode(paneID: paneID, from: &node)
            }
            : remote
        snapshot = merged
        cachedStructureFingerprint = structureChanged && preserveBrowserPanes
            ? Self.structureFingerprint(merged)
            : (structureChanged ? remoteStructure : localStructure)
        lastRevision = remote.revision
        if structureChanged {
            coord.structureRevision += 1
            let live = Set(remote.workspaces.flatMap { ws in
                ws.sessions.flatMap { session in
                    session.tabs.flatMap { $0.rootPane.allSurfaceIDs() }
                }
            })
            coord.terminalHosts.prune(keeping: live)
        }
        coord.notificationCoordinator.pushNewRemoteNotifications(from: remote)
        coord.notificationCoordinator.pushVerificationFailureNotifications(from: remote)
        coord.notificationCoordinator.pushAgentActivityNotifications(from: remote)
        ActivityAssertionManager.shared.update(from: remote)
        // Surface index needs rebuild when the terminal pane tree changes OR when a local
        // snapshot edit (open/close browser pane) bypassed structureFingerprint.
        if structureChanged || !preserveBrowserPanes {
            coord.surfaceIndex = buildSurfaceIndex(merged)
            coord.splitPaneCoordinator.disposeBackgroundBrowserPanes(missingFrom: merged)
        }
        if !metadataOnly {
            let themeKey = "\(remote.themeName)|\(coord.settings.backgroundOpacity)|\(coord.settings.backgroundBlur)|\(coord.settings.customBackgroundHex ?? "")|\(coord.settings.customForegroundHex ?? "")|\(coord.settings.customCursorHex ?? "")"
            if themeKey != coord.appliedThemeKey {
                coord.appliedThemeKey = themeKey
                coord.applyThemeToAllHosts()
            }
        }
        coord.syncWaitingRings()
        coord.updateDockAttentionBadge()
        coord.reflectRemoteActivePane()
        NotificationBus.shared.postSnapshotChanged(SnapshotChangedPayload(
            revision: remote.revision,
            structureChanged: structureChanged,
            metadataOnly: metadataOnly,
            chromeChanged: !metadataOnly
        ))
    }

    func applyLocalSnapshot(_ updated: SessionSnapshot) {
        // `updated` already reflects the desired local pane tree (including any
        // browser pane additions/removals), so skip the daemon-sync re-injection
        // that would otherwise restore a just-closed browser pane.
        applySnapshot(updated, metadataOnly: false, preserveBrowserPanes: false)
    }

    // MARK: - Ephemeral cleanup

    func closeEphemeralSessionsBeforeQuit() {
        for attempt in 0 ..< 2 {
            if (try? daemon.request(.closeEphemeralSessions, timeout: 4)) != nil { return }
            if attempt == 0 { Thread.sleep(forTimeInterval: 0.1) }
        }
        fputs("Kouen: closeEphemeralSessions did not confirm before quit\n", kouenStderr)
    }

    // MARK: - Index

    func buildSurfaceIndex(_ snap: SessionSnapshot) -> [SurfaceID: (tab: Tab, tabID: TabID)] {
        var index: [SurfaceID: (tab: Tab, tabID: TabID)] = [:]
        for workspace in snap.workspaces {
            for session in workspace.sessions {
                for tab in session.tabs {
                    for sid in tab.rootPane.allSurfaceIDs() {
                        index[sid] = (tab, tab.id)
                    }
                }
            }
        }
        return index
    }

    /// Re-attaches the local-only browser leaves of `local` onto the daemon's `remote` snapshot.
    /// Fast path: skips the O(W×S×T) merge entirely when no browser panes exist.
    nonisolated static func snapshotPreservingBrowserPanes(
        local: SessionSnapshot,
        remote: SessionSnapshot,
        removePane: (PaneID, inout PaneNode) -> Void
    ) -> SessionSnapshot {
        var merged = remote
        let hasBrowserPanes = local.workspaces.contains { ws in
            ws.sessions.contains { session in
                session.tabs.contains { !$0.rootPane.allBrowserLeaves().isEmpty }
            }
        }
        guard hasBrowserPanes else { return merged }
        // Match by id, never by position: closing or reordering a tab shifts every later index and
        // would re-attach a browser leaf to a neighbouring tab.
        for ws in local.workspaces {
            guard let wIdx = merged.workspaces.firstIndex(where: { $0.id == ws.id }) else { continue }
            for session in ws.sessions {
                guard let sIdx = merged.workspaces[wIdx].sessions.firstIndex(where: { $0.id == session.id }) else { continue }
                for tab in session.tabs {
                    guard let tIdx = merged.workspaces[wIdx].sessions[sIdx].tabs.firstIndex(where: { $0.id == tab.id }) else { continue }
                    let browserLeaves = tab.rootPane.allBrowserLeaves()
                    guard !browserLeaves.isEmpty else { continue }
                    var localTerminalOnly = tab.rootPane
                    for leaf in browserLeaves { removePane(leaf.id, &localTerminalOnly) }
                    let incomingTree = merged.workspaces[wIdx].sessions[sIdx].tabs[tIdx].rootPane
                    merged.workspaces[wIdx].sessions[sIdx].tabs[tIdx].rootPane = mergedRootPane(
                        localTree: tab.rootPane,
                        localTerminalOnly: localTerminalOnly,
                        incomingTree: incomingTree,
                        browserLeaves: browserLeaves
                    )
                }
            }
        }
        return merged
    }

    /// Decides whether a tab's incoming (daemon) pane tree reflects a real structural change or
    /// just the absence of local-only browser leaves the daemon never learns about (RL-068).
    /// Comparing `incomingTree` against `localTerminalOnly` (the local tree with browser leaves
    /// already stripped) — not against "does incoming have any browser leaves" — is what makes
    /// this correct: the latter is unconditionally true and would silently discard every real
    /// daemon-side change (new split, killed pane, ...) for as long as a browser pane is open.
    nonisolated static func mergedRootPane(
        localTree: PaneNode,
        localTerminalOnly: PaneNode,
        incomingTree: PaneNode,
        browserLeaves: [BrowserLeaf]
    ) -> PaneNode {
        if Set(localTerminalOnly.allPaneIDs()) == Set(incomingTree.allPaneIDs()) {
            // Keep the browser split layout, but take the daemon's current terminal surfaces.
            let incomingLeaves = Dictionary(incomingTree.allLeaves().map { ($0.id, $0) },
                                            uniquingKeysWith: { first, _ in first })
            func updatingTerminalLeaves(in node: PaneNode) -> PaneNode {
                switch node {
                case .leaf(let leaf):
                    return .leaf(incomingLeaves[leaf.id] ?? leaf)
                case .browser:
                    return node
                case .branch(let direction, let ratio, let first, let second):
                    return .branch(direction: direction, ratio: ratio,
                                   first: updatingTerminalLeaves(in: first),
                                   second: updatingTerminalLeaves(in: second))
                }
            }
            return updatingTerminalLeaves(in: localTree)
        }
        var rebuilt = incomingTree
        for leaf in browserLeaves {
            rebuilt = .branch(direction: .horizontal, ratio: 0.6, first: rebuilt, second: .browser(leaf))
        }
        return rebuilt
    }

    struct StructureFingerprint: Equatable {
        let surfaces: Set<UUID>
        let panes: Set<UUID>
    }

    static func structureFingerprint(_ snap: SessionSnapshot) -> StructureFingerprint {
        // Hash ALL tabs across every workspace/session so pane kills in non-active tabs
        // trigger structureChanged and prune() runs. allSurfaceIDs() already returns []
        // for .browser nodes, so browser-pane IDs are excluded automatically — no risk
        // of the blink loop (daemon snapshot never contains browser IDs either).
        let surfaces = Set(snap.workspaces.flatMap { ws in
            ws.sessions.flatMap { session in
                session.tabs.flatMap { $0.rootPane.allSurfaceIDs() }
            }
        })
        let panes = Set(snap.workspaces.flatMap { ws in
            ws.sessions.flatMap { session in
                session.tabs.flatMap { $0.rootPane.allLeaves() }
            }
        }.map(\.id))
        return StructureFingerprint(surfaces: surfaces, panes: panes)
    }

    // MARK: - Daemon request

    @discardableResult
    func request(_ request: IPCRequest) -> IPCResponse? {
        if let hook = requestForTest { return hook(request) }
        do {
            return try daemon.request(request)
        } catch {
            fputs("Kouen daemon request failed: \(error)\n", kouenStderr)
            coord.noteDaemonError(error)
            return nil
        }
    }

    @discardableResult
    func request(_ request: IPCRequest) async -> IPCResponse? {
        if let hook = requestForTest { return hook(request) }
        do {
            return try await daemon.request(request)
        } catch {
            fputs("Kouen daemon request failed: \(error)\n", kouenStderr)
            coord.noteDaemonError(error)
            return nil
        }
    }

    func logIfFailed(_ request: IPCRequest) {
        do {
            _ = try daemon.request(request)
        } catch {
            fputs("Kouen daemon metadata update failed: \(error)\n", kouenStderr)
        }
    }

    func logIfFailed(_ request: IPCRequest) async {
        do {
            _ = try await daemon.request(request)
        } catch {
            fputs("Kouen daemon metadata update failed: \(error)\n", kouenStderr)
        }
    }

    // MARK: - Metadata refresh

    /// Tab IDs to report via `KouenActiveTabGitBranchDidChange` for a batch of git-branch
    /// changes. Every changed tab is included — never filtered down to only the currently
    /// focused one, or a background tab (an agent session not in view) that switches branch
    /// never reaches `WorktreeAutoIsolateService` and stays pinned to the repo root forever
    /// (P38 live-testing regression, 2026-07-15).
    nonisolated static func tabIDsToNotify(forChanges updates: [(WorkspaceID, TabID, String?)]) -> [TabID] {
        updates.map { $0.1 }
    }

    func startMetadataRefresh() {
        metadataTask?.cancel()
        metadataTask = Task.detached(priority: .utility) { [weak self] in
            let git = GitMetadataProvider()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                let work = await MainActor.run { () -> [(WorkspaceID, Tab)] in
                    guard let self,
                          !AppIdleThrottle.shared.isSuspended,
                          let workspace = self.snapshot.activeWorkspace else { return [] }
                    return workspace.sessions.flatMap { $0.tabs }.map { (workspace.id, $0) }
                }
                var probedCWDs = [String: String?]() // probePath → branch result
                let updates = work.compactMap { workspaceID, tab -> (WorkspaceID, TabID, String?)? in
                    let probePath = tab.worktreePath ?? tab.cwd
                    let branch: String?
                    if let cached = probedCWDs[probePath] {
                        branch = cached
                    } else {
                        let updated = git.refresh(tab: tab)
                        branch = updated.gitBranch
                        probedCWDs[probePath] = branch
                    }
                    guard branch != tab.gitBranch else { return nil }
                    return (workspaceID, tab.id, branch)
                }
                guard !updates.isEmpty else { continue }
                await MainActor.run { [weak self] in
                    Task { [weak self] in
                        guard let self else { return }
                        for update in updates {
                            await self.logIfFailed(.updateTabGitBranch(
                                workspaceID: update.0,
                                tabID: update.1,
                                branch: update.2
                            ))
                        }
                        await self.coord.syncFromDaemon(metadataOnly: true)
                    }
                    let changedTabIDs = Self.tabIDsToNotify(forChanges: updates)
                    if !changedTabIDs.isEmpty {
                        NotificationCenter.default.post(
                            name: Notification.Name("KouenActiveTabGitBranchDidChange"),
                            object: nil,
                            userInfo: ["tabIDs": changedTabIDs]
                        )
                    }
                }
            }
        }
    }
}
