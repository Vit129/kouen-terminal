@testable import KouenCore
import KouenIPC
import XCTest
@testable import KouenApp

final class FleetRowTextTests: XCTestCase {
    private func item(status: TabStatus = .running, question: String? = nil) -> FleetSessionItem {
        FleetSessionItem(
            id: "5942E44A-0000", tabID: "t", workspaceID: UUID(), workspaceName: "Default",
            title: "claude rc", agentName: "Claude Code", status: status, activity: "working",
            cwd: "/Users/me/Git/kouen-terminal", gitBranch: "main", taskName: nil,
            notificationText: question, isActive: false
        )
    }

    private let sessionName = SessionName(title: "Fix the login crash", subtitle: "kouen-terminal ⎇ main")

    func testRowLeadsWithTheTaskAndKeepsIDAndPathInHelp() {
        let text = FleetRowText(item: item(), name: sessionName)
        XCTAssertEqual(text.title, "Fix the login crash")
        XCTAssertEqual(text.detail, "kouen-terminal ⎇ main")
        XCTAssertTrue(text.help.contains("5942E44A"))
        XCTAssertTrue(text.help.contains("/Users/me/Git/kouen-terminal"))
    }

    func testWaitingRowShowsTheQuestionOnOneLine() {
        let text = FleetRowText(item: item(status: .waiting, question: "Run git push?\n  Yes or no"), name: sessionName)
        XCTAssertEqual(text.detail, "Run git push? Yes or no")
    }

    func testWaitingRowWithoutAQuestionStillSaysWhereItIs() {
        XCTAssertEqual(FleetRowText(item: item(status: .waiting, question: " \n"), name: sessionName).detail, "kouen-terminal ⎇ main")
    }

    func testRowWithoutItsTabFallsBackToTheListedTitle() {
        let text = FleetRowText(item: item(), name: nil)
        XCTAssertEqual(text.title, "claude rc")
        XCTAssertEqual(text.detail, "⎇ main")
    }
}
