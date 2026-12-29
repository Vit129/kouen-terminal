import AppKit
import KouenCore
import KouenIPC
import KouenTerminalKit
import XCTest
@testable import KouenApp

@MainActor
final class BrowserPlacementTests: XCTestCase {
    @MainActor
    private final class Fixture {
        let prevSnapshot: SessionSnapshot
        let prevActiveSurfaceID: SurfaceID?
        let prevSurfaceIndex: [SurfaceID: (tab: Tab, tabID: TabID)]
        let prevSuppress: Bool
        let prevHosts: Set<SurfaceID>
        let unusedEndpoint: Endpoint

        let window: NSWindow
        let containerView: NSView
        let topAnchor: NSView
        let terminalHost: NSView
        let workbench: WorkbenchLayoutController
        let sideBrowserHost: SideBrowserHost
        let lifecycle: PaneLifecycleManager
        var repaintCounts: [PaneID: Int] = [:]
        var closedPaneIDs: [PaneID] = []
        var createdBrowserIDs: [PaneID] = []

        init(sessionFirst: Bool = true) {
            let coord = SessionCoordinator.shared
            prevSnapshot = coord.snapshot
            prevActiveSurfaceID = coord.activeSurfaceID
            prevSurfaceIndex = coord.surfaceIndex
            prevSuppress = coord.suppressActivePaneSync
            prevHosts = Set(coord.terminalHosts.allHosts().map(\.surfaceID))
            unusedEndpoint = Endpoint.unix(
                path: FileManager.default.temporaryDirectory
                    .appendingPathComponent("kouen-browser-placement-test-\(UUID().uuidString).sock")
                    .path
            )

            window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1200, height: 700),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            containerView = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 700))
            topAnchor = NSView()
            terminalHost = NSView()
            topAnchor.translatesAutoresizingMaskIntoConstraints = false
            terminalHost.translatesAutoresizingMaskIntoConstraints = false
            containerView.addSubview(topAnchor)
            containerView.addSubview(terminalHost)
            NSLayoutConstraint.activate([
                topAnchor.topAnchor.constraint(equalTo: containerView.topAnchor),
                topAnchor.leadingAnchor.constraint(equalTo: containerView.leadingAnchor),
                topAnchor.trailingAnchor.constraint(equalTo: containerView.trailingAnchor),
                topAnchor.heightAnchor.constraint(equalToConstant: 1),
                terminalHost.topAnchor.constraint(equalTo: topAnchor.bottomAnchor),
                terminalHost.bottomAnchor.constraint(equalTo: containerView.bottomAnchor),
            ])
            window.contentView = containerView

            workbench = WorkbenchLayoutController(
                containerView: containerView,
                terminalHost: terminalHost,
                topAnchorView: topAnchor
            )
            if sessionFirst {
                workbench.setupTerminalConstraints()
            } else {
                terminalHost.leadingAnchor.constraint(equalTo: containerView.leadingAnchor).isActive = true
                terminalHost.trailingAnchor.constraint(equalTo: containerView.trailingAnchor).isActive = true
            }

            lifecycle = PaneLifecycleManager(terminalHost: terminalHost, containerView: containerView)
            sideBrowserHost = SideBrowserHost(containerView: containerView, workbench: workbench)
            if sessionFirst {
                lifecycle.sideBrowserHost = sideBrowserHost
            }
            sideBrowserHost.onRequestReload = { [weak self] in
                self?.lifecycle.reloadIfNeeded(force: false)
            }
            sideBrowserHost.onCloseBrowserPane = { [weak self] paneID in
                self?.closedPaneIDs.append(paneID)
                SessionCoordinator.shared.splitPaneCoordinator.closeBrowserPane(paneID: paneID)
            }
            sideBrowserHost.repaintBrowser = { [weak self] browser in
                self?.repaintCounts[browser.paneID, default: 0] += 1
            }
            sideBrowserHost.browserViewFactory = { [weak self] leaf in
                self?.createdBrowserIDs.append(leaf.id)
                return BrowserPaneView(url: leaf.url, paneID: leaf.id, allowLocalFile: false)
            }
            containerView.layoutSubtreeIfNeeded()
        }

        func tearDown() {
            let coord = SessionCoordinator.shared
            for id in createdBrowserIDs {
                BrowserPaneRegistry.shared.get(id)?.prepareForDisposal()
                BrowserPaneRegistry.shared.unregister(id)
            }
            createdBrowserIDs.removeAll()
            workbench.teardownAllContainers()
            window.contentView = nil
            coord.suppressActivePaneSync = prevSuppress
            coord.daemonSyncService.applyLocalSnapshot(prevSnapshot)
            coord.activeSurfaceID = prevActiveSurfaceID
            coord.surfaceIndex = prevSurfaceIndex
            coord.terminalHosts.prune(keeping: prevHosts)
        }

        func makeHost(_ surfaceID: SurfaceID) -> TerminalHostView {
            let coord = SessionCoordinator.shared
            let host = TerminalHostView(
                surfaceID: surfaceID,
                workingDirectory: "/tmp",
                settings: coord.settings,
                themeName: coord.snapshot.themeName,
                endpoint: unusedEndpoint
            )
            host.hostDelegate = coord
            coord.terminalHosts.register(host)
            return host
        }

        func makeLeaf(surfaceID: SurfaceID, id: PaneID = UUID()) -> PaneLeaf {
            PaneLeaf(
                id: id,
                surfaceID: surfaceID,
                surfaces: [PaneSurface(id: surfaceID, title: "Shell")],
                activeSurfaceID: surfaceID
            )
        }

        func applySnapshot(_ snap: SessionSnapshot, structureChanged: Bool = false) {
            let coord = SessionCoordinator.shared
            let prevActive = coord.snapshot.activeWorkspace?.activeTab
            coord.suppressActivePaneSync = true
            coord.daemonSyncService.applyLocalSnapshot(snap)
            coord.surfaceIndex = coord.daemonSyncService.buildSurfaceIndex(snap)
            coord.suppressActivePaneSync = false

            let nextActive = snap.activeWorkspace?.activeTab
            if lifecycle.sideBrowserHost != nil {
                sideBrowserHost.syncWithSnapshot(snap, activeTab: nextActive)
                if prevActive?.id != nextActive?.id {
                    sideBrowserHost.prepareForTabSwitch(to: nextActive)
                    workbench.switchToTab(tabID: nextActive?.id.uuidString)
                }
            }
            if structureChanged {
                let liveTabIDs = Set(snap.workspaces.flatMap { $0.sessions.flatMap { $0.tabs.map { $0.id.uuidString } } })
                lifecycle.pruneCache(keepingTabIDs: liveTabIDs)
                if lifecycle.sideBrowserHost != nil {
                    sideBrowserHost.pruneTabs(keepingTabIDs: liveTabIDs)
                }
                workbench.pruneStates(keepingTabIDs: liveTabIDs)
            }
            lifecycle.reloadIfNeeded(force: structureChanged)
            containerView.layoutSubtreeIfNeeded()
        }

        func findButton(identifier: String, in root: NSView) -> NSButton? {
            if let button = root as? NSButton, button.accessibilityIdentifier() == identifier {
                return button
            }
            for sub in root.subviews {
                if let found = findButton(identifier: identifier, in: sub) {
                    return found
                }
            }
            return nil
        }

        func browserTabRoot(surfaceID: SurfaceID, browserID: PaneID) -> PaneNode {
            createdBrowserIDs.append(browserID)
            return .branch(
                direction: .horizontal,
                ratio: 0.6,
                first: .leaf(makeLeaf(surfaceID: surfaceID)),
                second: .browser(BrowserLeaf(id: browserID, url: URL(string: "about:blank")!))
            )
        }
    }

    // MARK: - Pure logic tests

    func testPruningRemovesBrowserLeavesAndReturnsNilForBrowserOnlyTree() {
        let t1 = PaneLeaf(id: UUID(), surfaceID: UUID(), surfaces: [], activeSurfaceID: nil)
        let t2 = PaneLeaf(id: UUID(), surfaceID: UUID(), surfaces: [], activeSurfaceID: nil)
        let b1 = BrowserLeaf(id: UUID(), url: URL(string: "about:blank")!)

        let onlyBrowser = PaneNode.browser(b1)
        XCTAssertNil(BrowserPlacementLogic.pruningBrowsers(from: onlyBrowser))

        let termAndBrowser = PaneNode.branch(direction: .horizontal, ratio: 0.6, first: .leaf(t1), second: .browser(b1))
        XCTAssertEqual(BrowserPlacementLogic.pruningBrowsers(from: termAndBrowser), .leaf(t1))

        let nested = PaneNode.branch(
            direction: .horizontal,
            ratio: 0.6,
            first: .branch(direction: .vertical, ratio: 0.5, first: .leaf(t1), second: .leaf(t2)),
            second: .browser(b1)
        )
        XCTAssertEqual(
            BrowserPlacementLogic.pruningBrowsers(from: nested),
            .branch(direction: .vertical, ratio: 0.5, first: .leaf(t1), second: .leaf(t2))
        )
    }

    func testBrowserPlacementStateFullRoundTripFromSideAndPulledOut() {
        var state = BrowserPlacementState()
        XCTAssertEqual(state.placement(forTabID: "A"), .side)

        XCTAssertEqual(state.toggleFull(tabID: "A"), .full)
        XCTAssertEqual(state.restoredPlacement(forTabID: "A"), .side)
        XCTAssertEqual(state.toggleFull(tabID: "A"), .side)

        state.pullOut(tabID: "A")
        XCTAssertEqual(state.placement(forTabID: "A"), .pulledOut)
        XCTAssertEqual(state.toggleFull(tabID: "A"), .full)
        XCTAssertEqual(state.restoredPlacement(forTabID: "A"), .pulledOut)
        XCTAssertEqual(state.toggleFull(tabID: "A"), .pulledOut)
    }

    func testSessionFirstOffLeavesDisplayNodeUnchanged() {
        let term = PaneLeaf(id: UUID(), surfaceID: UUID(), surfaces: [], activeSurfaceID: nil)
        let browser = BrowserLeaf(id: UUID(), url: URL(string: "about:blank")!)
        let root = PaneNode.branch(direction: .horizontal, ratio: 0.6, first: .leaf(term), second: .browser(browser))
        let tab = Tab(id: UUID(), title: "Legacy", cwd: "/tmp", rootPane: root)

        let display = BrowserPlacementLogic.displayNode(for: tab, zoomedNode: nil, placement: .side, sessionFirstLayout: false)
        XCTAssertEqual(display, root)
        XCTAssertEqual(
            BrowserPlacementLogic.effectiveHosting(for: tab, placement: .side, sessionFirstLayout: false),
            .paneTree
        )
    }

    func testBrowserOnlyTabRendersInPaneTreeLogic() {
        let browser = BrowserLeaf(id: UUID(), url: URL(string: "about:blank")!)
        let root = PaneNode.browser(browser)
        let tab = Tab(id: UUID(), title: "OnlyBrowser", cwd: "/tmp", rootPane: root)

        XCTAssertEqual(
            BrowserPlacementLogic.effectiveHosting(for: tab, placement: .side, sessionFirstLayout: true),
            .paneTree
        )
        XCTAssertEqual(
            BrowserPlacementLogic.displayNode(for: tab, zoomedNode: nil, placement: .side, sessionFirstLayout: true),
            root
        )
    }

    // MARK: - Behaviour 1

    func testOpenBrowserShowsInSidePanelWithoutSplittingTerminals() {
        let f = Fixture(); defer { f.tearDown() }
        let (wsID, sID, surf, bID) = (UUID(), UUID(), UUID(), UUID())
        _ = f.makeHost(surf)
        let tab = Tab(id: UUID(), title: "T", cwd: "/tmp", rootPane: f.browserTabRoot(surfaceID: surf, browserID: bID))
        let ses = SessionGroup(id: sID, name: "S", tabs: [tab], activeTabID: tab.id)
        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [ses], activeSessionID: sID)], activeWorkspaceID: wsID), structureChanged: true)

        XCTAssertTrue(f.lifecycle.paneContainer?.collectBrowserPanes().isEmpty == true, "side browser must be pruned from PaneContainerView")
        XCTAssertEqual(f.workbench.currentState.placement(of: .browser), .side)
        XCTAssertEqual(f.workbench.currentState.effectiveSelectedSideSection, .browser)
        XCTAssertTrue(f.workbench.isSectionVisible(.browser))
        XCTAssertNotNil(f.sideBrowserHost.sideHostedView(forTabID: tab.id.uuidString))
        XCTAssertEqual(Set(f.lifecycle.paneContainer?.collectTerminalHosts().keys.map { $0 } ?? []), [surf])
    }

    func testUserOpenBrowserLeavesAnotherFullSectionWhileMCPOpenPreservesFullSize() {
        let f = Fixture(); defer { f.tearDown() }
        let (wsID, sID, surf, bID) = (UUID(), UUID(), UUID(), UUID())
        _ = f.makeHost(surf)
        let tab = Tab(id: UUID(), title: "T", cwd: "/tmp", rootPane: .leaf(f.makeLeaf(surfaceID: surf)))
        let ses = SessionGroup(id: sID, name: "S", tabs: [tab], activeTabID: tab.id)
        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [ses], activeSessionID: sID)], activeWorkspaceID: wsID), structureChanged: true)

        f.workbench.open(.files, select: true)
        f.workbench.toggleFull(.files)
        XCTAssertEqual(f.workbench.currentState.fullSection, .files)

        // MCP open (non-user) must not exit another full section.
        f.sideBrowserHost.handleBrowserActivated(tabID: tab.id.uuidString, userInitiated: false)
        XCTAssertEqual(f.workbench.currentState.fullSection, .files)
        XCTAssertTrue(f.workbench.isSectionOpen(.browser))

        // User open must leave full size and select Browser.
        f.sideBrowserHost.handleBrowserActivated(tabID: tab.id.uuidString, userInitiated: true)
        XCTAssertNil(f.workbench.currentState.fullSection)
        XCTAssertEqual(f.workbench.currentState.effectiveSelectedSideSection, .browser)
        XCTAssertFalse(f.terminalHost.isHidden)
        _ = bID
    }

    // MARK: - Behaviour 2

    func testPullOutAndMoveBackPreserveSameBrowserInstanceAndButtonVisibility() throws {
        let f = Fixture(); defer { f.tearDown() }
        let (wsID, sID, surf, bID) = (UUID(), UUID(), UUID(), UUID())
        _ = f.makeHost(surf)
        let tab = Tab(id: UUID(), title: "T", cwd: "/tmp", rootPane: f.browserTabRoot(surfaceID: surf, browserID: bID))
        let ses = SessionGroup(id: sID, name: "S", tabs: [tab], activeTabID: tab.id)
        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [ses], activeSessionID: sID)], activeWorkspaceID: wsID), structureChanged: true)

        let tabID = tab.id.uuidString
        let browser = try XCTUnwrap(f.sideBrowserHost.sideHostedView(forTabID: tabID))
        XCTAssertTrue(browser.sectionChrome.header.isHidden, "the panel draws the header while the browser is in it")
        XCTAssertNotNil(f.findButton(identifier: "side_panel_pull_out_browser", in: try XCTUnwrap(f.workbench.sidePanelViewForTesting)))
        let initialTabs = browser.tabCount

        // Pull out via workbench header action -> moves to pane tree, no workbench column.
        f.workbench.pullOut(.browser)
        XCTAssertEqual(f.sideBrowserHost.placement(forTabID: tabID), .pulledOut)
        XCTAssertFalse(f.workbench.isSectionOpen(.browser))
        XCTAssertTrue(f.workbench.currentState.columnSections.isEmpty)
        XCTAssertNil(f.workbench.columnContainerViewForTesting(for: .browser))
        let pulledOut = try XCTUnwrap(f.lifecycle.paneContainer?.collectBrowserPanes()[bID])
        XCTAssertTrue(pulledOut === browser)
        XCTAssertEqual(pulledOut.tabCount, initialTabs)
        XCTAssertFalse(pulledOut.sectionChrome.header.isHidden, "a pulled-out browser carries its own section header")
        XCTAssertNotNil(f.findButton(identifier: "side_panel_put_back_browser", in: pulledOut))
        XCTAssertFalse(pulledOut.isHiddenOrHasHiddenAncestor, "pulled-out browser must be visible")
        XCTAssertTrue(BrowserPaneRegistry.shared.get(bID) === browser)

        // Move back via the pane button callback -> returns exact same instance to side panel.
        pulledOut.sectionChrome.header.onPutBack?(.browser)
        XCTAssertEqual(f.sideBrowserHost.placement(forTabID: tabID), .side)
        XCTAssertTrue(f.lifecycle.paneContainer?.collectBrowserPanes().isEmpty == true)
        let backInSide = try XCTUnwrap(f.sideBrowserHost.sideHostedView(forTabID: tabID))
        XCTAssertTrue(backInSide === browser)
        XCTAssertTrue(backInSide.sectionChrome.header.isHidden)
        XCTAssertTrue(f.workbench.isSectionVisible(.browser))
        XCTAssertTrue(BrowserPaneRegistry.shared.get(bID) === browser)
    }

    // MARK: - Behaviour 3

    func testFullSizeAndRestoreKeepSameInstanceAndReturnToPreviousPlacement() throws {
        let f = Fixture(); defer { f.tearDown() }
        let (wsID, sID, surf, bID) = (UUID(), UUID(), UUID(), UUID())
        _ = f.makeHost(surf)
        let tab = Tab(id: UUID(), title: "T", cwd: "/tmp", rootPane: f.browserTabRoot(surfaceID: surf, browserID: bID))
        let ses = SessionGroup(id: sID, name: "S", tabs: [tab], activeTabID: tab.id)
        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [ses], activeSessionID: sID)], activeWorkspaceID: wsID), structureChanged: true)

        let tabID = tab.id.uuidString
        let browser = try XCTUnwrap(f.sideBrowserHost.sideHostedView(forTabID: tabID))

        // Side -> Full -> Side
        f.workbench.toggleFull(.browser)
        XCTAssertEqual(f.sideBrowserHost.placement(forTabID: tabID), .full)
        XCTAssertEqual(f.workbench.currentState.fullSection, .browser)
        XCTAssertTrue(f.terminalHost.isHidden)
        XCTAssertTrue(f.sideBrowserHost.sideHostedView(forTabID: tabID) === browser)

        f.workbench.toggleFull(.browser)
        XCTAssertEqual(f.sideBrowserHost.placement(forTabID: tabID), .side)
        XCTAssertNil(f.workbench.currentState.fullSection)
        XCTAssertFalse(f.terminalHost.isHidden)
        XCTAssertTrue(f.sideBrowserHost.sideHostedView(forTabID: tabID) === browser)

        // Pulled out -> Full -> Pulled out
        f.workbench.pullOut(.browser)
        XCTAssertTrue(f.lifecycle.paneContainer?.collectBrowserPanes()[bID] === browser)

        f.sideBrowserHost.toggleFull(tabID: tabID)
        XCTAssertEqual(f.sideBrowserHost.placement(forTabID: tabID), .full)
        XCTAssertEqual(f.workbench.currentState.fullSection, .browser)
        XCTAssertTrue(f.lifecycle.paneContainer?.collectBrowserPanes().isEmpty == true)
        XCTAssertTrue(f.sideBrowserHost.sideHostedView(forTabID: tabID) === browser)

        f.workbench.toggleFull(.browser)
        XCTAssertEqual(f.sideBrowserHost.placement(forTabID: tabID), .pulledOut)
        XCTAssertNil(f.workbench.currentState.fullSection)
        XCTAssertFalse(f.workbench.isSectionOpen(.browser))
        XCTAssertTrue(f.lifecycle.paneContainer?.collectBrowserPanes()[bID] === browser)
    }

    // MARK: - Behaviour 4

    func testClosingSectionUsesCloseBrowserPaneAndDaemonSyncDisposesView() throws {
        let f = Fixture(); defer { f.tearDown() }
        let (wsID, sID, surf, bID) = (UUID(), UUID(), UUID(), UUID())
        _ = f.makeHost(surf)
        let termLeaf = f.makeLeaf(surfaceID: surf)
        let tabWithBrowser = Tab(id: UUID(), title: "T", cwd: "/tmp", rootPane: .branch(direction: .horizontal, ratio: 0.6, first: .leaf(termLeaf), second: .browser(BrowserLeaf(id: bID, url: URL(string: "about:blank")!))))
        f.createdBrowserIDs.append(bID)
        let ses = SessionGroup(id: sID, name: "S", tabs: [tabWithBrowser], activeTabID: tabWithBrowser.id)
        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [ses], activeSessionID: sID)], activeWorkspaceID: wsID), structureChanged: true)

        let tabID = tabWithBrowser.id.uuidString
        let browser = try XCTUnwrap(f.sideBrowserHost.sideHostedView(forTabID: tabID))
        f.workbench.onRequestCloseBrowser?()
        XCTAssertEqual(f.closedPaneIDs, [bID])
        XCTAssertEqual(browser.tabCount, 0)
        XCTAssertNil(BrowserPaneRegistry.shared.get(bID))

        // Daemon sync removing the leaf (without calling closeBrowserPane) also disposes and closes the section.
        let b2 = UUID()
        f.createdBrowserIDs.append(b2)
        var tab2 = tabWithBrowser
        tab2.rootPane = .branch(direction: .horizontal, ratio: 0.6, first: .leaf(termLeaf), second: .browser(BrowserLeaf(id: b2, url: URL(string: "about:blank")!)))
        let ses2 = SessionGroup(id: sID, name: "S", tabs: [tab2], activeTabID: tab2.id)
        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [ses2], activeSessionID: sID)], activeWorkspaceID: wsID), structureChanged: false)
        let browser2 = try XCTUnwrap(f.sideBrowserHost.sideHostedView(forTabID: tabID))

        var tabNoBrowser = tab2
        tabNoBrowser.rootPane = .leaf(termLeaf)
        let sesNoBrowser = SessionGroup(id: sID, name: "S", tabs: [tabNoBrowser], activeTabID: tabNoBrowser.id)
        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesNoBrowser], activeSessionID: sID)], activeWorkspaceID: wsID), structureChanged: false)

        XCTAssertFalse(f.workbench.isSectionOpen(.browser))
        XCTAssertNil(f.sideBrowserHost.sideHostedView(forTabID: tabID))
        XCTAssertEqual(browser2.tabCount, 0)
        XCTAssertNil(BrowserPaneRegistry.shared.get(b2))
    }

    // MARK: - Behaviour 5

    func testSwitchingSessionsIsolatesPlacementKeepsOtherBrowserAliveAndRegistered() throws {
        let f = Fixture(); defer { f.tearDown() }
        let (wsID, sAID, sBID, surfA, surfB, bAID) = (UUID(), UUID(), UUID(), UUID(), UUID(), UUID())
        _ = f.makeHost(surfA); _ = f.makeHost(surfB)

        let tabA = Tab(id: UUID(), title: "A", cwd: "/tmp", rootPane: f.browserTabRoot(surfaceID: surfA, browserID: bAID))
        let tabB = Tab(id: UUID(), title: "B", cwd: "/tmp", rootPane: .leaf(f.makeLeaf(surfaceID: surfB)))
        let sesA = SessionGroup(id: sAID, name: "A", tabs: [tabA], activeTabID: tabA.id)
        let sesB = SessionGroup(id: sBID, name: "B", tabs: [tabB], activeTabID: tabB.id)

        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesA, sesB], activeSessionID: sAID)], activeWorkspaceID: wsID), structureChanged: true)
        let browserA = try XCTUnwrap(f.sideBrowserHost.sideHostedView(forTabID: tabA.id.uuidString))

        // Switch to B (no browser): A's browser stays alive, parked in window, registered for MCP, and hidden.
        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesA, sesB], activeSessionID: sBID)], activeWorkspaceID: wsID), structureChanged: false)
        XCTAssertFalse(f.workbench.isSectionOpen(.browser))
        XCTAssertTrue(f.sideBrowserHost.isParked(browserA))
        XCTAssertTrue(browserA.isHidden)
        XCTAssertNotNil(browserA.window, "parked browser must stay attached to window so it is never unregistered")
        XCTAssertTrue(BrowserPaneRegistry.shared.get(bAID) === browserA)
        XCTAssertGreaterThan(browserA.tabCount, 0)

        // Switch back to A: exact same instance is shown again.
        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesA, sesB], activeSessionID: sAID)], activeWorkspaceID: wsID), structureChanged: false)
        XCTAssertTrue(f.workbench.isSectionVisible(.browser))
        XCTAssertTrue(f.sideBrowserHost.sideHostedView(forTabID: tabA.id.uuidString) === browserA)
        XCTAssertFalse(f.sideBrowserHost.isParked(browserA))
        XCTAssertFalse(browserA.isHidden)
    }

    // MARK: - Behaviour 6

    func testPruningClosedTabDisposesBrowserInEveryPlacement() throws {
        let f = Fixture(); defer { f.tearDown() }
        let (wsID, s1, s2, s3, surf1, surf2, surf3) = (UUID(), UUID(), UUID(), UUID(), UUID(), UUID(), UUID())
        let (b1, b2, b3) = (UUID(), UUID(), UUID())
        _ = f.makeHost(surf1); _ = f.makeHost(surf2); _ = f.makeHost(surf3)

        let tSide = Tab(id: UUID(), title: "Side", cwd: "/tmp", rootPane: f.browserTabRoot(surfaceID: surf1, browserID: b1))
        let tFull = Tab(id: UUID(), title: "Full", cwd: "/tmp", rootPane: f.browserTabRoot(surfaceID: surf2, browserID: b2))
        let tOut = Tab(id: UUID(), title: "Out", cwd: "/tmp", rootPane: f.browserTabRoot(surfaceID: surf3, browserID: b3))
        let ses1 = SessionGroup(id: s1, name: "1", tabs: [tSide], activeTabID: tSide.id)
        let ses2 = SessionGroup(id: s2, name: "2", tabs: [tFull], activeTabID: tFull.id)
        let ses3 = SessionGroup(id: s3, name: "3", tabs: [tOut], activeTabID: tOut.id)

        // Visit Side
        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [ses1, ses2, ses3], activeSessionID: s1)], activeWorkspaceID: wsID), structureChanged: true)
        let vSide = try XCTUnwrap(f.sideBrowserHost.sideHostedView(forTabID: tSide.id.uuidString))

        // Visit Full
        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [ses1, ses2, ses3], activeSessionID: s2)], activeWorkspaceID: wsID), structureChanged: false)
        let vFull = try XCTUnwrap(f.sideBrowserHost.sideHostedView(forTabID: tFull.id.uuidString))
        f.workbench.toggleFull(.browser)

        // Visit Pulled out
        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [ses1, ses2, ses3], activeSessionID: s3)], activeWorkspaceID: wsID), structureChanged: false)
        f.workbench.pullOut(.browser)
        let vOut = try XCTUnwrap(f.lifecycle.paneContainer?.collectBrowserPanes()[b3])

        // Close all three tabs in snapshot.
        let survSurf = UUID(); _ = f.makeHost(survSurf)
        let tKeep = Tab(id: UUID(), title: "Keep", cwd: "/tmp", rootPane: .leaf(f.makeLeaf(surfaceID: survSurf)))
        let sKeep = UUID()
        let sesKeep = SessionGroup(id: sKeep, name: "Keep", tabs: [tKeep], activeTabID: tKeep.id)
        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesKeep], activeSessionID: sKeep)], activeWorkspaceID: wsID), structureChanged: true)

        for (view, id) in [(vSide, b1), (vFull, b2), (vOut, b3)] {
            XCTAssertEqual(view.tabCount, 0)
            XCTAssertNil(BrowserPaneRegistry.shared.get(id))
        }
        XCTAssertTrue(f.sideBrowserHost.placementState.trackedTabIDs.isEmpty)
    }

    // MARK: - Behaviour 7

    func testSplitCloseAndZoomKeepSideHostedBrowserWithoutRebuildAndRestoreFull() throws {
        let f = Fixture(); defer { f.tearDown() }
        let (wsID, sID, surf1, surf2, bID) = (UUID(), UUID(), UUID(), UUID(), UUID())
        _ = f.makeHost(surf1); _ = f.makeHost(surf2)
        let leaf1 = f.makeLeaf(surfaceID: surf1)
        let leaf2 = f.makeLeaf(surfaceID: surf2)
        let browserLeaf = BrowserLeaf(id: bID, url: URL(string: "about:blank")!)
        f.createdBrowserIDs.append(bID)

        let tab1 = Tab(id: UUID(), title: "T", cwd: "/tmp", rootPane: .branch(direction: .horizontal, ratio: 0.6, first: .leaf(leaf1), second: .browser(browserLeaf)))
        let ses1 = SessionGroup(id: sID, name: "S", tabs: [tab1], activeTabID: tab1.id)
        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [ses1], activeSessionID: sID)], activeWorkspaceID: wsID), structureChanged: true)

        let tabID = tab1.id.uuidString
        let browser = try XCTUnwrap(f.sideBrowserHost.sideHostedView(forTabID: tabID))
        let countBeforeSplit = f.repaintCounts[bID, default: 0]

        // Split terminal while browser is in side panel -> browser is untouched (same instance, 0 repaints).
        var tabSplit = tab1
        tabSplit.rootPane = .branch(
            direction: .horizontal,
            ratio: 0.6,
            first: .branch(direction: .horizontal, ratio: 0.5, first: .leaf(leaf1), second: .leaf(leaf2)),
            second: .browser(browserLeaf)
        )
        let sesSplit = SessionGroup(id: sID, name: "S", tabs: [tabSplit], activeTabID: tabSplit.id)
        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesSplit], activeSessionID: sID)], activeWorkspaceID: wsID), structureChanged: false)
        XCTAssertTrue(f.sideBrowserHost.sideHostedView(forTabID: tabID) === browser)
        XCTAssertEqual(f.repaintCounts[bID, default: 0], countBeforeSplit)

        // Zoom terminal while browser is in side panel -> browser remains alive and same instance.
        var tabZoom = tabSplit
        tabZoom.zoomedPaneID = leaf1.id
        let sesZoom = SessionGroup(id: sID, name: "S", tabs: [tabZoom], activeTabID: tabZoom.id)
        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesZoom], activeSessionID: sID)], activeWorkspaceID: wsID), structureChanged: false)
        XCTAssertTrue(f.sideBrowserHost.sideHostedView(forTabID: tabID) === browser)

        // Zoom terminal while browser is pulled out -> unzoom brings exact same instance back.
        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesSplit], activeSessionID: sID)], activeWorkspaceID: wsID), structureChanged: false)
        f.workbench.pullOut(.browser)
        XCTAssertTrue(f.lifecycle.paneContainer?.collectBrowserPanes()[bID] === browser)
        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesZoom], activeSessionID: sID)], activeWorkspaceID: wsID), structureChanged: false)
        XCTAssertTrue(f.lifecycle.paneContainer?.collectBrowserPanes().isEmpty == true)
        XCTAssertTrue(BrowserPaneRegistry.shared.get(bID) === browser)
        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesSplit], activeSessionID: sID)], activeWorkspaceID: wsID), structureChanged: false)
        XCTAssertTrue(f.lifecycle.paneContainer?.collectBrowserPanes()[bID] === browser)

        // Splitting while any section is at full size first restores it.
        f.workbench.open(.files, select: true)
        f.workbench.toggleFull(.files)
        XCTAssertEqual(f.workbench.currentState.fullSection, .files)
        f.sideBrowserHost.restoreFullSectionBeforeSplit(tabID: tabID)
        XCTAssertNil(f.workbench.currentState.fullSection)
        XCTAssertFalse(f.terminalHost.isHidden)

        // Also when Browser itself is full size.
        f.sideBrowserHost.toggleFull(tabID: tabID)
        XCTAssertEqual(f.workbench.currentState.fullSection, .browser)
        f.sideBrowserHost.restoreFullSectionBeforeSplit(tabID: tabID)
        XCTAssertNil(f.workbench.currentState.fullSection)
        XCTAssertEqual(f.sideBrowserHost.placement(forTabID: tabID), .pulledOut)
    }

    // MARK: - Behaviour 8

    func testBrowserOnlyTabRendersInPaneTreeAndNotInWorkbench() {
        let f = Fixture(); defer { f.tearDown() }
        let (wsID, sID, bID) = (UUID(), UUID(), UUID())
        f.createdBrowserIDs.append(bID)
        let tab = Tab(id: UUID(), title: "Only", cwd: "/tmp", rootPane: .browser(BrowserLeaf(id: bID, url: URL(string: "about:blank")!)))
        let ses = SessionGroup(id: sID, name: "S", tabs: [tab], activeTabID: tab.id)
        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [ses], activeSessionID: sID)], activeWorkspaceID: wsID), structureChanged: true)

        XCTAssertEqual(Set(f.lifecycle.paneContainer?.collectBrowserPanes().keys.map { $0 } ?? []), [bID])
        XCTAssertFalse(f.workbench.isSectionOpen(.browser))
    }

    // MARK: - Behaviour 9

    func testForceRepaintRunsOncePerMoveAndSessionSwitchBack() {
        let f = Fixture(); defer { f.tearDown() }
        let (wsID, sAID, sBID, surfA, surfB, bID) = (UUID(), UUID(), UUID(), UUID(), UUID(), UUID())
        _ = f.makeHost(surfA); _ = f.makeHost(surfB)
        let tabA = Tab(id: UUID(), title: "A", cwd: "/tmp", rootPane: f.browserTabRoot(surfaceID: surfA, browserID: bID))
        let tabB = Tab(id: UUID(), title: "B", cwd: "/tmp", rootPane: .leaf(f.makeLeaf(surfaceID: surfB)))
        let sesA = SessionGroup(id: sAID, name: "A", tabs: [tabA], activeTabID: tabA.id)
        let sesB = SessionGroup(id: sBID, name: "B", tabs: [tabB], activeTabID: tabB.id)

        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesA, sesB], activeSessionID: sAID)], activeWorkspaceID: wsID), structureChanged: true)
        f.repaintCounts[bID] = 0

        // Move side -> pulledOut
        f.workbench.pullOut(.browser)
        XCTAssertEqual(f.repaintCounts[bID], 1)

        // Move pulledOut -> side
        f.sideBrowserHost.moveToSide(tabID: tabA.id.uuidString)
        XCTAssertEqual(f.repaintCounts[bID], 2)

        // Move side -> full
        f.workbench.toggleFull(.browser)
        XCTAssertEqual(f.repaintCounts[bID], 3)

        // Move full -> side
        f.workbench.toggleFull(.browser)
        XCTAssertEqual(f.repaintCounts[bID], 4)

        // Switch away to B (0 repaints for A) and back to A (1 repaint for A).
        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesA, sesB], activeSessionID: sBID)], activeWorkspaceID: wsID), structureChanged: false)
        XCTAssertEqual(f.repaintCounts[bID], 4)
        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesA, sesB], activeSessionID: sAID)], activeWorkspaceID: wsID), structureChanged: false)
        XCTAssertEqual(f.repaintCounts[bID], 5)
    }

    // MARK: - Behaviour 10

    func testLegacyLayoutKeepsBrowserInPaneTreeWithoutSectionChrome() throws {
        let f = Fixture(sessionFirst: false); defer { f.tearDown() }
        let (wsID, sID, surf, bID) = (UUID(), UUID(), UUID(), UUID())
        _ = f.makeHost(surf)
        let tab = Tab(id: UUID(), title: "Legacy", cwd: "/tmp", rootPane: f.browserTabRoot(surfaceID: surf, browserID: bID))
        let ses = SessionGroup(id: sID, name: "S", tabs: [tab], activeTabID: tab.id)
        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [ses], activeSessionID: sID)], activeWorkspaceID: wsID), structureChanged: true)

        let browser = try XCTUnwrap(f.lifecycle.paneContainer?.collectBrowserPanes()[bID])
        XCTAssertTrue(browser.sectionChrome.header.isHidden)
        XCTAssertFalse(browser.closePaneButton.isHidden)
        browser.setFrameSize(NSSize(width: 1000, height: 600))
        XCTAssertFalse(browser.sectionChrome.isListShown, "the old layout keeps its tab strip")
        XCTAssertFalse(f.workbench.isSectionOpen(.browser))
    }
}
