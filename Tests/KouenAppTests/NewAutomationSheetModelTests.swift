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
            "Current folder is on a protected branch. Switch to Worktree so automation can run safely."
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
        XCTAssertEqual(model.selectedAgentID, AgentKind.claudeCode.rawValue)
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

    func testAgentsLimitedToClaudeAndAgyAndCustomCronPrefillsFromPreset() {
        let model = NewAutomationSheetModel(
            snapshot: SessionSnapshot(),
            activeCwd: nil,
            fallbackRepoPath: "/tmp/repo"
        )
        XCTAssertEqual(model.agentChoices.compactMap(\.kind), [.claudeCode, .antigravity])
        XCTAssertEqual(model.cronText, "0 9 * * 1-5")

        model.schedulePresetID = 7 // Daily
        model.timeText = "08:30"
        model.schedulePresetID = 10 // Custom cron
        XCTAssertEqual(model.cronText, "30 8 * * *")

        let catalog = AgyModelCatalog.parse("gemini-4-neon-high\tGemini 4 Neon (High)\n")
        model.agyCatalog = catalog
        model.selectedAgentID = AgentKind.antigravity.rawValue
        XCTAssertEqual(model.availableModels, ["gemini-4-neon"])
        XCTAssertEqual(model.availableEfforts, ["high"])

        model.setCronField("15", at: 0)
        model.setCronField("10", at: 1)
        XCTAssertEqual(model.cronField(at: 0), "15")
        XCTAssertEqual(model.cronField(at: 1), "10")
        XCTAssertEqual(model.cronText, "15 10 * * *")
    }

    func testLaunchAgentFilterExcludesUpdatersAndKeepAliveServices() {
        XCTAssertFalse(AutomationsFleetModel.isIncludedLaunchAgent(
            label: "com.microsoft.EdgeUpdater.wake",
            plist: ["StartInterval": 3600]
        ))
        XCTAssertFalse(AutomationsFleetModel.isIncludedLaunchAgent(
            label: "com.claude.ha-mcp-proxy",
            plist: ["KeepAlive": true]
        ))
        XCTAssertFalse(AutomationsFleetModel.isIncludedLaunchAgent(
            label: "com.line-bot.tunnel",
            plist: ["KeepAlive": true, "RunAtLoad": true]
        ))
        XCTAssertFalse(AutomationsFleetModel.isIncludedLaunchAgent(
            label: "com.vit129.agent-usage-bar",
            plist: ["RunAtLoad": true]
        ))
        XCTAssertTrue(AutomationsFleetModel.isIncludedLaunchAgent(
            label: "com.claude.stock-report",
            plist: ["StartCalendarInterval": ["Hour": 8, "Minute": 0]]
        ))
        XCTAssertTrue(AutomationsFleetModel.isIncludedLaunchAgent(
            label: "dev.kouen.job.manual-audit",
            plist: [:]
        ))
    }
}
