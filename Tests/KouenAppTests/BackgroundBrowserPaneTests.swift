import AppKit
import KouenCore
import KouenIPC
import KouenTerminalKit
import WebKit
import XCTest
@testable import KouenApp

@MainActor
final class BackgroundBrowserPaneTests: XCTestCase {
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
                    .appendingPathComponent("kouen-bg-browser-test-\(UUID().uuidString).sock")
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
            let coord = SessionCoordinator.shared
            for id in createdBrowserIDs {
                coord.splitPaneCoordinator.closeBrowserPane(paneID: id)
                BrowserPaneRegistry.shared.get(id)?.prepareForDisposal()
                BrowserPaneRegistry.shared.unregister(id)
            }
            createdBrowserIDs.removeAll()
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

        func makeLeaf(surfaceID: SurfaceID) -> PaneLeaf {
            PaneLeaf(
                id: UUID(),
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

    func testOpenBrowserPaneInBackgroundTabRegistersAndAdoptsSameView() async throws {
        let f = Fixture(); defer { f.tearDown() }
        let coord = SessionCoordinator.shared
        let (wsID, s1ID, s2ID, surfA, surfB) = (UUID(), UUID(), UUID(), UUID(), UUID())
        _ = f.makeHost(surfA); _ = f.makeHost(surfB)

        let tabA = Tab(id: UUID(), title: "A", cwd: "/tmp", rootPane: .leaf(f.makeLeaf(surfaceID: surfA)))
        let tabB = Tab(id: UUID(), title: "B", cwd: "/tmp", rootPane: .leaf(f.makeLeaf(surfaceID: surfB)))
        let sesA = SessionGroup(id: s1ID, name: "A", tabs: [tabA], activeTabID: tabA.id)
        let sesB = SessionGroup(id: s2ID, name: "B", tabs: [tabB], activeTabID: tabB.id)

        // Visit Tab A first so it is cached, then switch to Tab B.
        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesA, sesB], activeSessionID: s1ID)], activeWorkspaceID: wsID))
        f.lifecycle.reloadIfNeeded(force: true)
        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesA, sesB], activeSessionID: s2ID)], activeWorkspaceID: wsID))
        f.lifecycle.reloadIfNeeded(force: false)

        // Agent in background Tab A opens a browser pane while Tab B is active.
        let browserID = UUID()
        f.createdBrowserIDs.append(browserID)
        let returnedID = coord.splitPaneCoordinator.openBrowserPane(
            url: URL(string: "about:blank")!,
            direction: .horizontal,
            paneID: browserID,
            originSurfaceID: surfA
        )
        XCTAssertEqual(returnedID, browserID)

        let registered = try XCTUnwrap(
            BrowserPaneRegistry.shared.get(browserID),
            "Background-tab browser pane must be registered and usable while its tab is hidden"
        )
        let evalResult = try await registered.evaluateJS("String(1 + 1)")
        XCTAssertEqual(evalResult, "2", "Background-tab browser pane must be usable via evaluateJS while hidden")
        // A page laid out in a zero-size view has no visible elements to snapshot or click.
        XCTAssertGreaterThan(registered.webView.bounds.width, 300)
        XCTAssertGreaterThan(registered.webView.bounds.height, 200)

        // Switch back to Tab A: the exact same BrowserPaneView must be adopted.
        var snapWithA = coord.snapshot
        snapWithA.workspaces[0].activeSessionID = s1ID
        f.applySnapshot(snapWithA)
        f.lifecycle.reloadIfNeeded(force: false)

        let adopted = f.lifecycle.paneContainer?.collectBrowserPanes()[browserID]
        XCTAssertNotNil(adopted)
        XCTAssertTrue(adopted === registered, "Opening the background tab must adopt the exact same BrowserPaneView instance")
    }

    func testClosingBackgroundTabDisposesUnadoptedBrowserPane() {
        let f = Fixture()
        let coord = SessionCoordinator.shared
        let (wsID, s1ID, s2ID, surfA, surfB) = (UUID(), UUID(), UUID(), UUID(), UUID())
        _ = f.makeHost(surfA); _ = f.makeHost(surfB)

        let tabA = Tab(id: UUID(), title: "A", cwd: "/tmp", rootPane: .leaf(f.makeLeaf(surfaceID: surfA)))
        let tabB = Tab(id: UUID(), title: "B", cwd: "/tmp", rootPane: .leaf(f.makeLeaf(surfaceID: surfB)))
        let sesA = SessionGroup(id: s1ID, name: "A", tabs: [tabA], activeTabID: tabA.id)
        let sesB = SessionGroup(id: s2ID, name: "B", tabs: [tabB], activeTabID: tabB.id)

        // Stay on Tab B.
        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesA, sesB], activeSessionID: s2ID)], activeWorkspaceID: wsID))
        f.lifecycle.reloadIfNeeded(force: true)

        let browserID = UUID()
        f.createdBrowserIDs.append(browserID)
        weak var weakPane: BrowserPaneView?
        var webView: WKWebView?
        @inline(never) func openAndDispose() {
            _ = coord.splitPaneCoordinator.openBrowserPane(
                url: URL(string: "about:blank")!,
                direction: .horizontal,
                paneID: browserID,
                originSurfaceID: surfA
            )
            let pane = BrowserPaneRegistry.shared.get(browserID)
            XCTAssertNotNil(pane, "Background-tab browser pane must be registered before disposal")
            weakPane = pane
            webView = pane?.webView
            let updatedTabA = coord.snapshot.workspaces[0].sessions[0].tabs[0]
            coord.splitPaneCoordinator.disposeBrowserPanes(in: [updatedTabA])
        }
        autoreleasepool { openAndDispose() }

        XCTAssertNil(BrowserPaneRegistry.shared.get(browserID), "Closing the background tab must unregister its browser pane")
        XCTAssertNil(webView?.navigationDelegate, "Closing the background tab must dispose the BrowserPaneView")
        XCTAssertNil(webView?.uiDelegate, "Closing the background tab must clear uiDelegate")
        webView = nil
        XCTAssertNil(coord.splitPaneCoordinator.takeBackgroundBrowserPane(for: browserID),
                     "Closing the background tab must drop the strong reference held by SplitPaneCoordinator")
        f.tearDown()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        XCTAssertNil(weakPane, "Closing the background tab must release its unadopted BrowserPaneView")
    }

    func testBackgroundTabClosedByTheDaemonDisposesItsBrowserPane() {
        let f = Fixture(); defer { f.tearDown() }
        let coord = SessionCoordinator.shared
        let (surfA, surfB) = (UUID(), UUID())
        _ = f.makeHost(surfA); _ = f.makeHost(surfB)
        let tabA = Tab(id: UUID(), title: "A", cwd: "/tmp", rootPane: .leaf(f.makeLeaf(surfaceID: surfA)))
        let tabB = Tab(id: UUID(), title: "B", cwd: "/tmp", rootPane: .leaf(f.makeLeaf(surfaceID: surfB)))
        let sesA = SessionGroup(id: UUID(), name: "A", tabs: [tabA], activeTabID: tabA.id)
        let sesB = SessionGroup(id: UUID(), name: "B", tabs: [tabB], activeTabID: tabB.id)
        let wsID = UUID()
        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesA, sesB], activeSessionID: sesB.id)], activeWorkspaceID: wsID))

        let browserID = UUID()
        f.createdBrowserIDs.append(browserID)
        coord.splitPaneCoordinator.openBrowserPane(
            url: URL(string: "about:blank")!, direction: .horizontal, paneID: browserID, originSurfaceID: surfA
        )
        XCTAssertNotNil(BrowserPaneRegistry.shared.get(browserID))

        // `kouen close-tab` or a shell exit removes the tab without going through the app's close actions.
        f.applySnapshot(SessionSnapshot(workspaces: [Workspace(id: wsID, name: "W", sessions: [sesB], activeSessionID: sesB.id)], activeWorkspaceID: wsID))

        XCTAssertNil(BrowserPaneRegistry.shared.get(browserID))
        XCTAssertNil(coord.splitPaneCoordinator.takeBackgroundBrowserPane(for: browserID))
    }
}
