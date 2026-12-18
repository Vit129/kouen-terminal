import AppKit
import XCTest
import KouenCore
import KouenIPC
import KouenTerminalKit
@testable import KouenApp

@MainActor
final class PaneFocusRoutingTests: XCTestCase {
    func testPreferredSurfaceIDRespectsActiveRightPaneInsteadOfFirstLeftPane() {
        let leftSurface = UUID()
        let rightSurface = UUID()
        let leftLeaf = PaneLeaf(id: UUID(), surfaceID: leftSurface, surfaces: [PaneSurface(id: leftSurface, title: "Claude")], activeSurfaceID: leftSurface)
        let rightLeaf = PaneLeaf(id: UUID(), surfaceID: rightSurface, surfaces: [PaneSurface(id: rightSurface, title: "Antigravity")], activeSurfaceID: rightSurface)
        let root: PaneNode = .branch(direction: .horizontal, ratio: 0.5, first: .leaf(leftLeaf), second: .leaf(rightLeaf))
        let tab = Tab(title: "Work", cwd: "/tmp", rootPane: root, activePaneID: rightLeaf.id)

        XCTAssertEqual(SplitPaneCoordinator.preferredSurfaceID(in: tab), rightSurface)
    }

    func testPreferredSurfaceIDFallsBackToFirstSurfaceWhenActivePaneMissing() {
        let leftSurface = UUID()
        let rightSurface = UUID()
        let leftLeaf = PaneLeaf(id: UUID(), surfaceID: leftSurface, surfaces: [PaneSurface(id: leftSurface, title: "Left")], activeSurfaceID: leftSurface)
        let rightLeaf = PaneLeaf(id: UUID(), surfaceID: rightSurface, surfaces: [PaneSurface(id: rightSurface, title: "Right")], activeSurfaceID: rightSurface)
        let root: PaneNode = .branch(direction: .horizontal, ratio: 0.5, first: .leaf(leftLeaf), second: .leaf(rightLeaf))
        let tab = Tab(title: "Work", cwd: "/tmp", rootPane: root, activePaneID: UUID())

        XCTAssertEqual(SplitPaneCoordinator.preferredSurfaceID(in: tab), leftSurface)
    }

    /// Simulates the real AppKit split-container lifecycle end-to-end:
    /// 1. Building a 2-pane split with the right pane active focuses the right pane.
    /// 2. Triggering structural rebuilds keeps focus on whichever pane (right or left) was active.
    /// 3. Switching away to another tab and returning via the cached fast path restores right-pane focus.
    /// 4. Waiting notifications on a split tab target the active right pane rather than the left pane.
    func testMultiPaneContainerRebuildTabSwitchAndNotificationPreserveActivePaneFocus() {
        let coord = SessionCoordinator.shared
        let prevSnapshot = coord.snapshot
        let prevActiveSurfaceID = coord.activeSurfaceID
        let prevSurfaceIndex = coord.surfaceIndex
        let prevSuppress = coord.suppressActivePaneSync
        let prevHosts = Set(coord.terminalHosts.allHosts().map(\.surfaceID))

        let unusedEndpoint = Endpoint.unix(
            path: FileManager.default.temporaryDirectory
                .appendingPathComponent("kouen-focus-test-\(UUID().uuidString).sock")
                .path
        )

        let leftSurface = UUID()
        let rightSurface = UUID()
        let tab2Surface = UUID()

        func makeHost(_ surfaceID: SurfaceID) -> TerminalHostView {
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

        let leftHost = makeHost(leftSurface)
        let rightHost = makeHost(rightSurface)
        let tab2Host = makeHost(tab2Surface)

        let leftLeaf = PaneLeaf(id: UUID(), surfaceID: leftSurface, surfaces: [PaneSurface(id: leftSurface, title: "Claude")], activeSurfaceID: leftSurface)
        let rightLeaf = PaneLeaf(id: UUID(), surfaceID: rightSurface, surfaces: [PaneSurface(id: rightSurface, title: "Antigravity")], activeSurfaceID: rightSurface)
        let splitRoot: PaneNode = .branch(direction: .horizontal, ratio: 0.5, first: .leaf(leftLeaf), second: .leaf(rightLeaf))

        var tab1 = Tab(id: UUID(), title: "Split", cwd: "/tmp", rootPane: splitRoot, sortOrder: 0, activePaneID: rightLeaf.id)
        tab1.status = .waiting
        let tab2Leaf = PaneLeaf(id: UUID(), surfaceID: tab2Surface, surfaces: [PaneSurface(id: tab2Surface, title: "Other")], activeSurfaceID: tab2Surface)
        let tab2 = Tab(id: UUID(), title: "Other", cwd: "/tmp", rootPane: .leaf(tab2Leaf), sortOrder: 1, activePaneID: tab2Leaf.id)

        let session1 = SessionGroup(id: UUID(), name: "S1", tabs: [tab1], activeTabID: tab1.id)
        let session2 = SessionGroup(id: UUID(), name: "S2", tabs: [tab2], activeTabID: tab2.id)
        let wsID = UUID()
        let snapTab1Right = SessionSnapshot(
            workspaces: [Workspace(id: wsID, name: "W", sessions: [session1, session2], activeSessionID: session1.id)],
            activeWorkspaceID: wsID
        )
        let snapTab2 = SessionSnapshot(
            workspaces: [Workspace(id: wsID, name: "W", sessions: [session1, session2], activeSessionID: session2.id)],
            activeWorkspaceID: wsID
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let containerView = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        let terminalHost = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        containerView.addSubview(terminalHost)
        window.contentView = containerView

        defer {
            window.contentView = nil
            coord.suppressActivePaneSync = prevSuppress
            coord.daemonSyncService.applyLocalSnapshot(prevSnapshot)
            coord.activeSurfaceID = prevActiveSurfaceID
            coord.surfaceIndex = prevSurfaceIndex
            coord.terminalHosts.prune(keeping: prevHosts)
        }

        // 1. Initial multi-pane build with right pane active
        coord.suppressActivePaneSync = true
        coord.activeSurfaceID = nil
        coord.daemonSyncService.applyLocalSnapshot(snapTab1Right)
        coord.surfaceIndex = coord.daemonSyncService.buildSurfaceIndex(snapTab1Right)
        coord.suppressActivePaneSync = false

        let lifecycle = PaneLifecycleManager(terminalHost: terminalHost, containerView: containerView)
        lifecycle.reloadIfNeeded(force: true)

        XCTAssertTrue(window.firstResponder === rightHost.surfaceView, "Initial split build must focus active right pane")
        XCTAssertEqual(coord.activeSurfaceID, rightSurface)

        // 2. Structural rebuild while right pane is active must keep right pane focused
        lifecycle.reloadIfNeeded(force: true)
        XCTAssertTrue(window.firstResponder === rightHost.surfaceView, "Rebuild must preserve right pane focus")
        XCTAssertEqual(coord.activeSurfaceID, rightSurface)

        // 3. Focusing left pane then rebuilding must keep left pane focused (right must not steal)
        leftHost.focusTerminal()
        XCTAssertTrue(window.firstResponder === leftHost.surfaceView)
        lifecycle.reloadIfNeeded(force: true)
        XCTAssertTrue(window.firstResponder === leftHost.surfaceView, "Rebuild must preserve left pane focus when left was active")
        XCTAssertEqual(coord.activeSurfaceID, leftSurface)

        // 4. Focus right pane, switch to Tab 2, then return to Tab 1 (fast-path cached container)
        rightHost.focusTerminal()
        XCTAssertTrue(window.firstResponder === rightHost.surfaceView)

        coord.suppressActivePaneSync = true
        coord.activeSurfaceID = nil
        coord.daemonSyncService.applyLocalSnapshot(snapTab2)
        coord.surfaceIndex = coord.daemonSyncService.buildSurfaceIndex(snapTab2)
        coord.suppressActivePaneSync = false
        lifecycle.reloadIfNeeded(force: false)
        XCTAssertTrue(window.firstResponder === tab2Host.surfaceView)

        coord.suppressActivePaneSync = true
        coord.activeSurfaceID = nil
        coord.daemonSyncService.applyLocalSnapshot(snapTab1Right)
        coord.surfaceIndex = coord.daemonSyncService.buildSurfaceIndex(snapTab1Right)
        coord.suppressActivePaneSync = false
        lifecycle.reloadIfNeeded(force: false)

        XCTAssertTrue(window.firstResponder === rightHost.surfaceView, "Returning to split tab must restore right pane focus")
        XCTAssertEqual(coord.activeSurfaceID, rightSurface)

        // 5. Waiting notification entry on split tab must target right pane, not left pane
        let entries = coord.notificationsList()
        XCTAssertEqual(entries.first?.surfaceID, rightSurface)
    }
}
