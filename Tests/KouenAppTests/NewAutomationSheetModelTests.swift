import XCTest
import KouenCore
import KouenIPC
@testable import KouenApp

@MainActor
final class NewAutomationSheetModelTests: XCTestCase {
    func testValidationRejectsEmptyPromptAndProtectedBranchInCurrentFolder() {
        let model = NewAutomationSheetModel(
            snapshot: SessionSnapshot(),
            activeCwd: nil,
            fallbackRepoPath: "/tmp/repo"
        )
        XCTAssertEqual(model.validateForSubmit(), "Prompt cannot be empty.")

        model.prompt = "Run audit"
        model.isWorktreeMode = false
        model.isProtectedBranch = true
        XCTAssertEqual(
            model.validateForSubmit(),
            "Selected repository is on a protected branch; switch to Worktree."
        )

        model.isWorktreeMode = true
        XCTAssertNil(model.validateForSubmit())
    }

    func testLaunchdRunnerDisablesWorktreeAndAutoAgentAndBuildsResult() {
        let model = NewAutomationSheetModel(
            snapshot: SessionSnapshot(),
            activeCwd: nil,
            fallbackRepoPath: "/tmp/repo"
        )
        model.prompt = "Check dependencies"
        model.selectedAgentID = "auto"
        model.isWorktreeMode = true
        model.reuseSession = true

        model.runner = .launchd

        XCTAssertTrue(model.isLaunchd)
        XCTAssertFalse(model.isWorktreeMode)
        XCTAssertFalse(model.reuseSession)
        XCTAssertNotEqual(model.selectedAgentID, "auto")
        XCTAssertFalse(model.showGraceRow)

        model.schedulePresetID = 8 // Weekdays
        model.timeText = "09:00"
        let result = model.buildFormResult()
        XCTAssertNotNil(result)
        XCTAssertTrue(result?.isLaunchd == true)
        XCTAssertEqual(result?.options.workspaceMode, "current")
        XCTAssertNil(result?.options.graceSeconds)
        XCTAssertEqual(result?.schedule, .weekdays(hour: 9, minute: 0))
    }

    func testDaemonCustomCronBuildsScheduleAndGrace() {
        let model = NewAutomationSheetModel(
            snapshot: SessionSnapshot(),
            activeCwd: nil,
            fallbackRepoPath: "/tmp/repo"
        )
        model.prompt = "Nightly check"
        model.schedulePresetID = 10 // Custom cron
        model.cronText = "30 9 * * 1-5"
        model.graceIndex = 1
        model.precheckCommand = "git status"
        model.timeoutText = "45"

        let result = model.buildFormResult()
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.schedule, .cron("30 9 * * 1-5"))
        XCTAssertEqual(result?.options.precheckCommand, "git status")
        XCTAssertEqual(result?.options.precheckTimeoutSeconds, 45)
        XCTAssertEqual(result?.options.graceSeconds, AutomationGrace.choices[1].seconds)
    }
}
