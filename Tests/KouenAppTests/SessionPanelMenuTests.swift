import AppKit
import KouenCore
import KouenIPC
import XCTest
@testable import KouenApp

/// TC-1021: artifacts open from the pane without asking the agent.
@MainActor
final class SessionPanelMenuTests: XCTestCase {
    private func artifact(_ key: String, _ title: String) -> ClaudeArtifact {
        ClaudeArtifact(url: URL(string: "https://claude.ai/artifact/\(key)")!, title: title)
    }

    func testMenuListsArtifactsThenGalleryAndChanges() {
        let menu = SessionPanelMenu.shared.makeMenu(artifacts: [artifact("A", "ฝึกภาษาญี่ปุ่น"), artifact("B", "Board")])
        XCTAssertEqual(menu.items.map(\.title), [
            "Artifacts in this session (2)", "ฝึกภาษาญี่ปุ่น", "Board", "All Artifacts…", "", "Changes",
        ])
        XCTAssertEqual(menu.items[1].representedObject as? URL, URL(string: "https://claude.ai/artifact/A"))
        XCTAssertEqual(menu.items[3].representedObject as? URL, SessionPanelMenu.galleryURL)
        for item in menu.items where item.action != nil {
            XCTAssertTrue((item.target as? NSObject)?.responds(to: item.action) == true, item.title)
        }
    }

    func testEmptySessionStillOffersTheGallery() {
        let menu = SessionPanelMenu.shared.makeMenu(artifacts: [])
        XCTAssertEqual(menu.items.map(\.title), ["All Artifacts…", "", "Changes"])
    }

    func testTitleBarMenuStartsWithTheBrowser() {
        let menu = SessionPanelMenu.shared.makeMenu(artifacts: [artifact("A", "Board")], includesBrowser: true)
        XCTAssertEqual(menu.items.map(\.title), [
            "Browser", "", "Artifacts in this session (1)", "Board", "All Artifacts…", "", "Changes",
        ])
        XCTAssertTrue((menu.items[0].target as? NSObject)?.responds(to: menu.items[0].action) == true)
    }

    func testMenuListsWhatAgyWrote() {
        let page = AntigravityArtifact(url: URL(fileURLWithPath: "/tmp/preview.html"), title: "Preview", summary: "Mock")
        let menu = SessionPanelMenu.shared.makeMenu(artifacts: [], documents: [page])
        XCTAssertEqual(menu.items.map(\.title), [
            "Written by agy in this session (1)", "Preview", "All Artifacts…", "", "Changes",
        ])
        XCTAssertEqual(menu.items[1].representedObject as? URL, page.url)
        XCTAssertTrue((menu.items[1].target as? NSObject)?.responds(to: menu.items[1].action) == true)
    }

    func testAgySessionComesFromTheRightPaneAndOnlyWhileItRuns() {
        let recovery = PaneRecoveryInfo(agentKind: .antigravity, agentSessionID: "agy-1", cwd: "/tmp", preCrashActivity: .working)
        let surfaceID = SurfaceID()
        let left = PaneLeaf()
        let right = PaneLeaf(id: UUID(), surfaceID: surfaceID,
                             surfaces: [PaneSurface(id: surfaceID, title: "Shell", recovery: recovery)], activeSurfaceID: surfaceID)
        let split = PaneNode.branch(direction: .horizontal, ratio: 0.5, first: .leaf(left), second: .leaf(right))
        let agy = AgentSnapshot(kind: .antigravity, executable: "agy", pid: 22)

        let live = Tab(rootPane: split, paneAgents: [surfaceID.uuidString: agy])
        XCTAssertEqual(SessionPanelMenu.antigravitySessionID(paneID: right.id, in: live), "agy-1")
        XCTAssertNil(SessionPanelMenu.antigravitySessionID(paneID: left.id, in: live))
        XCTAssertNil(SessionPanelMenu.antigravitySessionID(paneID: right.id, in: Tab(rootPane: split)))
    }

    func testPIDComesFromTheRightPane() {
        let left = PaneLeaf(), right = PaneLeaf()
        let claude = AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 11)
        let other = AgentSnapshot(kind: .antigravity, executable: "agy", pid: 22)

        let single = Tab(rootPane: .leaf(left), agent: claude)
        XCTAssertEqual(SessionPanelMenu.claudePID(paneID: left.id, in: single), 11)
        XCTAssertNil(SessionPanelMenu.claudePID(paneID: right.id, in: single))

        let split = PaneNode.branch(direction: .horizontal, ratio: 0.5, first: .leaf(left), second: .leaf(right))
        let mixed = Tab(rootPane: split, agent: claude,
                        paneAgents: [left.surfaceID.uuidString: claude, right.surfaceID.uuidString: other])
        XCTAssertEqual(SessionPanelMenu.claudePID(paneID: left.id, in: mixed), 11)
        XCTAssertNil(SessionPanelMenu.claudePID(paneID: right.id, in: mixed))
        XCTAssertNil(SessionPanelMenu.claudePID(paneID: right.id, in: Tab(rootPane: split, agent: claude)))
    }
}
