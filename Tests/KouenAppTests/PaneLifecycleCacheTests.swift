import AppKit
import KouenCore
import KouenIPC
import KouenTerminalKit
import XCTest
@testable import KouenApp

@MainActor
final class PaneLifecycleCacheTests: XCTestCase {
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
        let terminalHost: NSView
        let lifecycle: PaneLifecycleManager
        var createdBrowserIDs: [PaneID] = []

        init() {
            let coord = SessionCoordinator.shared
            prevSnapshot = coord.snapshot
            prevActiveSurfaceID = coord.activeSurfaceID
            prevSurfaceIndex = coord.surfaceIndex
            prevSuppress = coord.suppressActivePaneSync
            prevHosts = Set(coord.terminalHosts.allHosts().map { $0.surfaceID })
            unusedEndpoint = Endpoint.unix(
                path: FileManager.default.temporaryDirectory
                    .appendingPathComponent("kouen-lifecycle-test-\(UUID().uuidString).sock")
                    .path
            )
            window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 800, height: 400),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            containerView = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
            terminalHost = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
            containerView.addSubview(terminalHost)
            window.contentView = containerView
            lifecycle = PaneLifecycleManager(terminalHost: terminalHost, containerView: containerView)
        }

        func tearDown() {
            for id in createdBrowserIDs {
                BrowserPaneRegistry.shared.get(id)?.prepareForDisposal()
                BrowserPaneRegistry.shared.unregister(id)
            }
            createdBrowserIDs.removeAll()
            window.contentView = nil
            let coord = SessionCoordinator.shared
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

        func applySnapshot(_ snap: SessionSnapshot) {
            let coord = SessionCoordinator.shared
            coord.suppressActivePaneSync = true
            coord.daemonSyncService.applyLocalSnapshot(snap)
            coord.surfaceIndex = coord.daemonSyncService.buildSurfaceIndex(snap)
            coord.suppressActivePaneSync = false
        }
    }

    func testCachedTabRebuildsWhenBrowserPaneAddedWhileHidden() {
        let f = Fixture(); defer { f.tearDown() }
        let (wsID, s1ID, s2ID, surfA, surfB) = (UUID(), UUID(), UUID(), UUID(), UUID())
        _ = f.makeHost(surfA); _ = f.makeHost(surfB)

        let tabA = Tab(id: UUID(), title: "A", cwd: "/tmp", rootPane: .leaf(f.makeLeaf(surfaceID: surfA)))
        let tabB = Tab(id: UUID(), title: "B", cwd: "/tmp", rootPane: .leaf(f.makeLeaf(surfaceID: surfB)))
        let sesA = SessionGroup(id: s1ID, name: "A", tabs: [tabA], activeTabID: tabA.id)
        let sesB = SessionGroup(id: s2ID, name: "B", tabs: [tabB], activeTabID: tabB.id)

        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesA, sesB], activeSessionID: s1ID)], activeWorkspaceID: wsID))
        f.lifecycle.reloadIfNeeded(force: true)
        XCTAssertTrue(f.lifecycle.paneContainer?.collectBrowserPanes().isEmpty == true)

        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesA, sesB], activeSessionID: s2ID)], activeWorkspaceID: wsID))
        f.lifecycle.reloadIfNeeded(force: false)

        let browserID = UUID()
        f.createdBrowserIDs.append(browserID)
        var tabAWithBrowser = tabA
        tabAWithBrowser.rootPane = .branch(
            direction: .horizontal,
            ratio: 0.6,
            first: tabA.rootPane,
            second: .browser(BrowserLeaf(id: browserID, url: URL(string: "about:blank")!))
        )
        let sesAWithBrowser = SessionGroup(id: s1ID, name: "A", tabs: [tabAWithBrowser], activeTabID: tabA.id)

        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesAWithBrowser, sesB], activeSessionID: s1ID)], activeWorkspaceID: wsID))
        f.lifecycle.reloadIfNeeded(force: false)

        XCTAssertEqual(Set(f.lifecycle.paneContainer?.collectBrowserPanes().keys.map { $0 } ?? []), [browserID],
                       "Switching back to a cached tab must rebuild when a browser pane was added while hidden")
    }

    func testCachedTabRebuildsWhenBrowserPaneRemovedWhileHidden() {
        let f = Fixture(); defer { f.tearDown() }
        let (wsID, s1ID, s2ID, surfA, surfB) = (UUID(), UUID(), UUID(), UUID(), UUID())
        _ = f.makeHost(surfA); _ = f.makeHost(surfB)

        let browserID = UUID()
        f.createdBrowserIDs.append(browserID)
        let termOnlyRoot: PaneNode = .leaf(f.makeLeaf(surfaceID: surfA))
        let withBrowserRoot: PaneNode = .branch(
            direction: .horizontal,
            ratio: 0.6,
            first: termOnlyRoot,
            second: .browser(BrowserLeaf(id: browserID, url: URL(string: "about:blank")!))
        )

        let tabAWithBrowser = Tab(id: UUID(), title: "A", cwd: "/tmp", rootPane: withBrowserRoot)
        let tabB = Tab(id: UUID(), title: "B", cwd: "/tmp", rootPane: .leaf(f.makeLeaf(surfaceID: surfB)))
        let sesAWithBrowser = SessionGroup(id: s1ID, name: "A", tabs: [tabAWithBrowser], activeTabID: tabAWithBrowser.id)
        let sesB = SessionGroup(id: s2ID, name: "B", tabs: [tabB], activeTabID: tabB.id)

        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesAWithBrowser, sesB], activeSessionID: s1ID)], activeWorkspaceID: wsID))
        f.lifecycle.reloadIfNeeded(force: true)
        XCTAssertEqual(Set(f.lifecycle.paneContainer?.collectBrowserPanes().keys.map { $0 } ?? []), [browserID])

        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesAWithBrowser, sesB], activeSessionID: s2ID)], activeWorkspaceID: wsID))
        f.lifecycle.reloadIfNeeded(force: false)

        var tabATermOnly = tabAWithBrowser
        tabATermOnly.rootPane = termOnlyRoot
        let sesATermOnly = SessionGroup(id: s1ID, name: "A", tabs: [tabATermOnly], activeTabID: tabATermOnly.id)

        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesATermOnly, sesB], activeSessionID: s1ID)], activeWorkspaceID: wsID))
        f.lifecycle.reloadIfNeeded(force: false)

        XCTAssertTrue(f.lifecycle.paneContainer?.collectBrowserPanes().isEmpty == true,
                      "Switching back to a cached tab must rebuild when a browser pane was removed while hidden")
    }

    func testCachedTabRebuildsWhenTerminalPaneClosedWhileHidden() {
        let f = Fixture(); defer { f.tearDown() }
        let (wsID, s1ID, s2ID, surfA1, surfA2, surfB) = (UUID(), UUID(), UUID(), UUID(), UUID(), UUID())
        _ = f.makeHost(surfA1); _ = f.makeHost(surfA2); _ = f.makeHost(surfB)

        let leafA1 = f.makeLeaf(surfaceID: surfA1)
        let leafA2 = f.makeLeaf(surfaceID: surfA2)
        let splitRoot: PaneNode = .branch(direction: .horizontal, ratio: 0.5, first: .leaf(leafA1), second: .leaf(leafA2))

        let tabASplit = Tab(id: UUID(), title: "A", cwd: "/tmp", rootPane: splitRoot)
        let tabB = Tab(id: UUID(), title: "B", cwd: "/tmp", rootPane: .leaf(f.makeLeaf(surfaceID: surfB)))
        let sesASplit = SessionGroup(id: s1ID, name: "A", tabs: [tabASplit], activeTabID: tabASplit.id)
        let sesB = SessionGroup(id: s2ID, name: "B", tabs: [tabB], activeTabID: tabB.id)

        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesASplit, sesB], activeSessionID: s1ID)], activeWorkspaceID: wsID))
        f.lifecycle.reloadIfNeeded(force: true)
        XCTAssertEqual(Set(f.lifecycle.paneContainer?.collectTerminalHosts().keys.map { $0 } ?? []), [surfA1, surfA2])

        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesASplit, sesB], activeSessionID: s2ID)], activeWorkspaceID: wsID))
        f.lifecycle.reloadIfNeeded(force: false)

        var tabASingle = tabASplit
        tabASingle.rootPane = .leaf(leafA1)
        let sesASingle = SessionGroup(id: s1ID, name: "A", tabs: [tabASingle], activeTabID: tabASingle.id)

        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesASingle, sesB], activeSessionID: s1ID)], activeWorkspaceID: wsID))
        f.lifecycle.reloadIfNeeded(force: false)

        XCTAssertEqual(Set(f.lifecycle.paneContainer?.collectTerminalHosts().keys.map { $0 } ?? []), [surfA1],
                       "Switching back to a cached tab must rebuild when a terminal pane was closed while hidden")
    }

    func testCachedTabRebuildsWhenZoomChangedWhileHidden() {
        let f = Fixture(); defer { f.tearDown() }
        let (wsID, s1ID, s2ID, surfA1, surfA2, surfB) = (UUID(), UUID(), UUID(), UUID(), UUID(), UUID())
        _ = f.makeHost(surfA1); _ = f.makeHost(surfA2); _ = f.makeHost(surfB)

        let leafA1 = f.makeLeaf(surfaceID: surfA1)
        let leafA2 = f.makeLeaf(surfaceID: surfA2)
        let splitRoot: PaneNode = .branch(direction: .horizontal, ratio: 0.5, first: .leaf(leafA1), second: .leaf(leafA2))

        let tabAUnzoomed = Tab(id: UUID(), title: "A", cwd: "/tmp", rootPane: splitRoot)
        let tabB = Tab(id: UUID(), title: "B", cwd: "/tmp", rootPane: .leaf(f.makeLeaf(surfaceID: surfB)))
        let sesAUnzoomed = SessionGroup(id: s1ID, name: "A", tabs: [tabAUnzoomed], activeTabID: tabAUnzoomed.id)
        let sesB = SessionGroup(id: s2ID, name: "B", tabs: [tabB], activeTabID: tabB.id)

        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesAUnzoomed, sesB], activeSessionID: s1ID)], activeWorkspaceID: wsID))
        f.lifecycle.reloadIfNeeded(force: true)
        XCTAssertEqual(Set(f.lifecycle.paneContainer?.collectTerminalHosts().keys.map { $0 } ?? []), [surfA1, surfA2])

        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesAUnzoomed, sesB], activeSessionID: s2ID)], activeWorkspaceID: wsID))
        f.lifecycle.reloadIfNeeded(force: false)

        var tabAZoomed = tabAUnzoomed
        tabAZoomed.zoomedPaneID = leafA1.id
        let sesAZoomed = SessionGroup(id: s1ID, name: "A", tabs: [tabAZoomed], activeTabID: tabAZoomed.id)

        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesAZoomed, sesB], activeSessionID: s1ID)], activeWorkspaceID: wsID))
        f.lifecycle.reloadIfNeeded(force: false)

        XCTAssertEqual(Set(f.lifecycle.paneContainer?.collectTerminalHosts().keys.map { $0 } ?? []), [surfA1],
                       "Switching back to a cached tab must rebuild when zoom changed while hidden")
    }

    func testUnchangedCachedTabReusesSameContainerAndBrowserPane() {
        let f = Fixture(); defer { f.tearDown() }
        let (wsID, s1ID, s2ID, surfA, surfB) = (UUID(), UUID(), UUID(), UUID(), UUID())
        _ = f.makeHost(surfA); _ = f.makeHost(surfB)

        let browserID = UUID()
        f.createdBrowserIDs.append(browserID)
        let tabA = Tab(
            id: UUID(),
            title: "A",
            cwd: "/tmp",
            rootPane: .branch(direction: .horizontal, ratio: 0.6, first: .leaf(f.makeLeaf(surfaceID: surfA)), second: .browser(BrowserLeaf(id: browserID, url: URL(string: "about:blank")!)))
        )
        let tabB = Tab(id: UUID(), title: "B", cwd: "/tmp", rootPane: .leaf(f.makeLeaf(surfaceID: surfB)))
        let sesA = SessionGroup(id: s1ID, name: "A", tabs: [tabA], activeTabID: tabA.id)
        let sesB = SessionGroup(id: s2ID, name: "B", tabs: [tabB], activeTabID: tabB.id)

        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesA, sesB], activeSessionID: s1ID)], activeWorkspaceID: wsID))
        f.lifecycle.reloadIfNeeded(force: true)
        let initialContainer = f.lifecycle.paneContainer
        let initialBrowser = initialContainer?.collectBrowserPanes()[browserID]

        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesA, sesB], activeSessionID: s2ID)], activeWorkspaceID: wsID))
        f.lifecycle.reloadIfNeeded(force: false)

        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesA, sesB], activeSessionID: s1ID)], activeWorkspaceID: wsID))
        f.lifecycle.reloadIfNeeded(force: false)

        XCTAssertTrue(f.lifecycle.paneContainer === initialContainer)
        XCTAssertTrue(f.lifecycle.paneContainer?.collectBrowserPanes()[browserID] === initialBrowser)
    }

    func testCanReuseCachedContainerRejectsSubsetMismatchesAndKeyChanges() {
        let s1 = SurfaceID(), s2 = SurfaceID()
        let b1 = PaneID(), b2 = PaneID()
        XCTAssertTrue(PaneLifecycleManager.canReuseCachedContainer(
            cachedKey: "k1", expectedKey: "k1",
            cachedSurfaces: [s1], expectedSurfaces: [s1],
            cachedBrowserPanes: [b1], expectedBrowserPanes: [b1]
        ))
        XCTAssertFalse(PaneLifecycleManager.canReuseCachedContainer(
            cachedKey: "k1", expectedKey: "k1",
            cachedSurfaces: [s1, s2], expectedSurfaces: [s1],
            cachedBrowserPanes: [], expectedBrowserPanes: []
        ), "extra closed terminal surface must invalidate cache")
        XCTAssertFalse(PaneLifecycleManager.canReuseCachedContainer(
            cachedKey: "k1", expectedKey: "k1",
            cachedSurfaces: [s1], expectedSurfaces: [s1],
            cachedBrowserPanes: [], expectedBrowserPanes: [b1]
        ), "added browser pane must invalidate cache")
        XCTAssertFalse(PaneLifecycleManager.canReuseCachedContainer(
            cachedKey: "k1", expectedKey: "k1",
            cachedSurfaces: [s1], expectedSurfaces: [s1],
            cachedBrowserPanes: [b1, b2], expectedBrowserPanes: [b1]
        ), "removed browser pane must invalidate cache")
        XCTAssertFalse(PaneLifecycleManager.canReuseCachedContainer(
            cachedKey: "unzoomed", expectedKey: "zoomed",
            cachedSurfaces: [s1], expectedSurfaces: [s1],
            cachedBrowserPanes: [], expectedBrowserPanes: []
        ), "structure or zoom key mismatch must invalidate cache")
    }
}
