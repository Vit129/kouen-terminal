import XCTest
import KouenCore
import KouenIPC
@testable import KouenApp

@MainActor
final class SessionTitleBarTests: XCTestCase {
    private func content(_ tabs: [KouenIPC.Tab], active: TabID?, sessions: [SessionGroup]) -> SessionTitleBarContent? {
        SessionTitleBarContent(tabs: tabs, activeTabID: active, sessions: sessions) {
            SessionName(title: $0.title, subtitle: "app ⎇ \($0.gitBranch ?? "")")
        }
    }

    // Behaviour 1
    func testBarDescribesOnlyTheCurrentSession() throws {
        let other = Tab(title: "Other task", gitBranch: "main")
        let current = Tab(title: "Fix login", gitBranch: "feature", notificationText: "Run?", status: .waiting)
        let sessions = [SessionGroup(tabs: [other]), SessionGroup(tabs: [current], persistent: true)]

        let shown = try XCTUnwrap(content([other, current], active: current.id, sessions: sessions))

        XCTAssertEqual(shown.name, "Fix login")
        XCTAssertEqual(shown.detail, "app ⎇ feature")
        XCTAssertEqual(shown.status, .waiting)
        XCTAssertEqual(shown.sessionID, sessions[1].id)
        XCTAssertEqual(shown.notificationText, "Run?")
        XCTAssertTrue(shown.isPinned)
        XCTAssertEqual(shown.subagentCount, 0)
    }

    func testNoCurrentSessionShowsNoTitle() {
        XCTAssertNil(content([], active: nil, sessions: []))
    }

    // Behaviour 6
    func testTitleBarHasNoWaitingButtonBesideTheNeedYouPill() throws {
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Apps/Kouen/Sources/KouenApp/UI/Terminal/SessionTitleBarView.swift")
        let code = try String(contentsOf: source, encoding: .utf8)

        XCTAssertFalse(code.contains(") waiting\""))
        XCTAssertFalse(code.contains("cycleNextWaitingTab"))
        XCTAssertTrue(code.contains("NeedYouPanelView"))
    }
}
