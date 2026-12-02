import Foundation
import KouenCore
import KouenIPC
import XCTest
@testable import KouenApp

final class AutomationFormChoicesTests: XCTestCase {
    func testProjectsDeduplicateOrderAndDefault() {
        let ws1 = UUID()
        let ws2 = UUID()
        let tab1 = Tab(cwd: "/repos/alpha/sub", parentRepoPath: nil)
        let tab2 = Tab(cwd: "/repos/alpha/other", parentRepoPath: "/repos/alpha")
        let tab3 = Tab(cwd: "/tmp/non-git", parentRepoPath: nil)
        let tab4 = Tab(cwd: "/repos/beta", parentRepoPath: nil)

        let snap = SessionSnapshot(workspaces: [
            Workspace(id: ws1, name: "W1", sessions: [SessionGroup(tabs: [tab1, tab2, tab3])]),
            Workspace(id: ws2, name: "W2", sessions: [SessionGroup(tabs: [tab4])])
        ])

        let fakeRepoRoot: (String) -> String? = { path in
            if path.hasPrefix("/repos/alpha") { return "/repos/alpha" }
            if path.hasPrefix("/repos/beta") { return "/repos/beta" }
            if path.hasPrefix("/repos/gamma") { return "/repos/gamma" }
            return nil
        }

        let res = AutomationFormChoices.projects(
            snapshot: snap,
            recents: ["/repos/alpha", "/repos/gamma", "/tmp/other-nongit"],
            repoRoot: fakeRepoRoot,
            activeCwd: "/repos/beta/src"
        )
        XCTAssertEqual(res.items.map(\.rootPath), ["/repos/alpha", "/repos/beta", "/repos/gamma"])
        XCTAssertEqual(res.items[0].workspaceID, ws1)
        XCTAssertEqual(res.items[1].workspaceID, ws2)
        XCTAssertNil(res.items[2].workspaceID)
        XCTAssertEqual(res.defaultIndex, 1)
    }

    func testAgentsAndCapabilities() {
        let agents = AutomationFormChoices.agents()
        XCTAssertEqual(agents.first?.id, "auto")
        for choice in agents.dropFirst() {
            XCTAssertEqual(AgentLaunchCommands.kind(from: choice.id), choice.kind)
        }

        XCTAssertFalse(AutomationFormChoices.models(for: .claudeCode).isEmpty)
        XCTAssertEqual(
            AutomationFormChoices.efforts(for: .claudeCode),
            (AgentCatalog.agents[.claudeCode]?.effortLevels ?? []).filter { AutomationOptions.allowedEfforts.contains($0) }
        )

        XCTAssertFalse(AutomationFormChoices.models(for: .gemini).isEmpty)
        XCTAssertTrue(AutomationFormChoices.efforts(for: .gemini).isEmpty)

        XCTAssertEqual(AutomationFormChoices.efforts(for: .kiro), []) // kiro has no effortFlag in AgentLaunchCommands
        // Also test a catalog entry where kiro has effortLevels vs LaunchCommands support:
        let customCatalog: [AgentKind: AgentCatalog.AgentConfig] = [
            .claudeCode: AgentCatalog.AgentConfig(
                id: .claudeCode, binary: "claude", models: ["m1"],
                effortLevels: ["low", "medium", "high", "xhigh", "max"],
                modelFlag: "--model", effortFlag: "--effort", defaultEffort: "medium"
            ),
            .kiro: AgentCatalog.AgentConfig(
                id: .kiro, binary: "kiro", models: ["k1"],
                effortLevels: ["low", "medium", "high"],
                modelFlag: "--model", effortFlag: nil, defaultEffort: nil
            )
        ]
        XCTAssertEqual(
            AutomationFormChoices.efforts(for: .claudeCode, catalog: customCatalog),
            ["low", "medium", "high", "xhigh", "max"]
        )
        XCTAssertTrue(AutomationFormChoices.efforts(for: .kiro, catalog: customCatalog).isEmpty)
        XCTAssertTrue(AutomationFormChoices.models(for: nil).isEmpty)
        XCTAssertTrue(AutomationFormChoices.efforts(for: nil).isEmpty)
    }

    func testDefaultBranchSelection() {
        XCTAssertEqual(AutomationFormChoices.defaultBranchSelection(branches: ["dev", "main", "feat"], default: "main"), 1)
        XCTAssertEqual(AutomationFormChoices.defaultBranchSelection(branches: ["dev", "feat"], default: "main"), 0)
        XCTAssertNil(AutomationFormChoices.defaultBranchSelection(branches: [], default: "main"))
    }

    func testSessionReuseAvailable() {
        let claude = AutomationFormChoices.AgentChoice(id: "claude-code", title: "Claude Code", kind: .claudeCode)
        let codex = AutomationFormChoices.AgentChoice(id: "codex", title: "Codex", kind: .codex)
        let auto = AutomationFormChoices.AgentChoice(id: "auto", title: "Auto-routed (auto)", kind: nil)

        let claudeCurrent = AutomationFormChoices.sessionReuseAvailable(agent: claude, isWorktree: false)
        XCTAssertTrue(claudeCurrent.available)
        XCTAssertNil(claudeCurrent.reason)

        let claudeWorktree = AutomationFormChoices.sessionReuseAvailable(agent: claude, isWorktree: true)
        XCTAssertFalse(claudeWorktree.available)
        XCTAssertNotNil(claudeWorktree.reason)

        let codexCurrent = AutomationFormChoices.sessionReuseAvailable(agent: codex, isWorktree: false)
        XCTAssertFalse(codexCurrent.available)
        XCTAssertNotNil(codexCurrent.reason)

        let autoCurrent = AutomationFormChoices.sessionReuseAvailable(agent: auto, isWorktree: false)
        XCTAssertFalse(autoCurrent.available)
        XCTAssertNotNil(autoCurrent.reason)
    }
}
