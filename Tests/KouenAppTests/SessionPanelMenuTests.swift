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

    func testMenuListsArtifactsThenGalleryAndPanels() {
        let menu = SessionPanelMenu.shared.makeMenu(artifacts: [artifact("A", "ฝึกภาษาญี่ปุ่น"), artifact("B", "Board")])
        XCTAssertEqual(menu.items.map(\.title), [
            "Artifacts in this session (2)", "ฝึกภาษาญี่ปุ่น", "Board", "All Artifacts…", "",
            "Changes", "Browser", "Files", "Terminal",
        ])
        XCTAssertEqual(menu.items[1].representedObject as? URL, URL(string: "https://claude.ai/artifact/A"))
        XCTAssertEqual(menu.items[3].representedObject as? URL, SessionPanelMenu.galleryURL)
        for item in menu.items where item.action != nil {
            XCTAssertTrue((item.target as? NSObject)?.responds(to: item.action) == true, item.title)
        }
    }

    func testEmptySessionStillOffersTheGallery() {
        let menu = SessionPanelMenu.shared.makeMenu(artifacts: [])
        XCTAssertEqual(menu.items.prefix(3).map(\.title), ["Artifacts", "None in this session yet", "All Artifacts…"])
        XCTAssertFalse(menu.items[1].isEnabled)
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
