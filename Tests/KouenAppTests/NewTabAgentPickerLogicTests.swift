import XCTest
import KouenCore
import KouenIPC
@testable import KouenApp

final class NewTabAgentPickerLogicTests: XCTestCase {
    private func choice(for kind: AgentKind) -> AutomationFormChoices.AgentChoice {
        AutomationFormChoices.AgentChoice(
            id: kind.rawValue,
            title: AutomationFormChoices.displayTitle(for: kind),
            kind: kind
        )
    }

    func testPlainShellPlanHasNilCommand() {
        let selection = NewTabAgentPickerLogic.Selection()
        let plan = NewTabAgentPickerLogic.makePlan(
            selection,
            cwd: "/tmp/project",
            repoRoot: "/tmp/project",
            settings: KouenSettings()
        )
        XCTAssertNil(plan.kind)
        XCTAssertNil(plan.command)
        XCTAssertNil(plan.followUpText)
        XCTAssertNil(plan.worktree)
        XCTAssertEqual(plan.cwd, "/tmp/project")
    }

    func testClaudeLocalCommandWithModelAndEffort() {
        var settings = KouenSettings()
        settings.agentSessionModes[.claudeCode] = .local

        let selection = NewTabAgentPickerLogic.Selection(
            agent: choice(for: .claudeCode),
            model: "claude-opus-4-8",
            effort: "high",
            prompt: "  fix the tests  "
        )
        let plan = NewTabAgentPickerLogic.makePlan(
            selection,
            cwd: "/tmp/project",
            repoRoot: "/tmp/project",
            settings: settings
        )
        XCTAssertEqual(plan.kind, .claudeCode)
        XCTAssertEqual(plan.command, "claude --model claude-opus-4-8 --effort high")
        XCTAssertEqual(plan.followUpText, "fix the tests")
        XCTAssertEqual(plan.tabName, AgentKind.claudeCode.displayName)
    }

    func testCodexCommandWithModelAndEffort() {
        var settings = KouenSettings()
        settings.agentSessionModes[.codex] = .local

        let selection = NewTabAgentPickerLogic.Selection(
            agent: choice(for: .codex),
            model: "gpt-5",
            effort: "high"
        )
        let plan = NewTabAgentPickerLogic.makePlan(
            selection,
            cwd: "/tmp/project",
            repoRoot: nil,
            settings: settings
        )
        XCTAssertEqual(plan.command, "codex -m gpt-5 -c model_reasoning_effort=high")
    }

    func testEffortAndModelDroppedWhenUnsupported() {
        var settings = KouenSettings()
        settings.agentSessionModes[.gemini] = .local
        settings.agentSessionModes[.copilot] = .local

        let geminiSelection = NewTabAgentPickerLogic.Selection(
            agent: choice(for: .gemini),
            model: "gemini-2.5-pro",
            effort: "high"
        )
        let geminiPlan = NewTabAgentPickerLogic.makePlan(
            geminiSelection,
            cwd: "/tmp/project",
            repoRoot: nil,
            settings: settings
        )
        XCTAssertFalse(geminiPlan.command?.contains("high") ?? true)
        XCTAssertTrue(geminiPlan.command?.contains("gemini-2.5-pro") ?? false)

        let copilotSelection = NewTabAgentPickerLogic.Selection(
            agent: choice(for: .copilot),
            model: "some-model",
            effort: "high"
        )
        let copilotPlan = NewTabAgentPickerLogic.makePlan(
            copilotSelection,
            cwd: "/tmp/project",
            repoRoot: nil,
            settings: settings
        )
        XCTAssertEqual(copilotPlan.command, "copilot")
    }

    func testPromptTrimmedAndEmptyBecomesNil() {
        let selection = NewTabAgentPickerLogic.Selection(
            agent: choice(for: .claudeCode),
            prompt: "   \n\t  "
        )
        let plan = NewTabAgentPickerLogic.makePlan(
            selection,
            cwd: "/tmp/project",
            repoRoot: nil,
            settings: KouenSettings()
        )
        XCTAssertNil(plan.followUpText)
    }

    func testValidationRejectsInvalidModelAndMissingRepoForWorktree() {
        let badModel = NewTabAgentPickerLogic.Selection(
            agent: choice(for: .claudeCode),
            model: "a b;rm"
        )
        XCTAssertNotNil(NewTabAgentPickerLogic.validate(badModel, repoRoot: nil))

        let noRepo = NewTabAgentPickerLogic.Selection(
            agent: choice(for: .claudeCode),
            useWorktree: true
        )
        XCTAssertEqual(
            NewTabAgentPickerLogic.validate(noRepo, repoRoot: nil),
            "This folder is not inside a git repository"
        )

        let promptWithoutAgent = NewTabAgentPickerLogic.Selection(
            agent: nil,
            prompt: "hello"
        )
        XCTAssertEqual(
            NewTabAgentPickerLogic.validate(promptWithoutAgent, repoRoot: nil),
            "Pick an agent to send a prompt to"
        )
    }

    func testAgentChoicesFiltersOutAuto() {
        let choices = NewTabAgentPickerLogic.agentChoices()
        XCTAssertFalse(choices.contains(where: { $0.id == "auto" }))
        XCTAssertEqual(choices.compactMap(\.kind), [.claudeCode, .antigravity])
    }

    func testPickerModelsComeFromRealSources() {
        let catalog = AgyModelCatalog.parse("gemini-4-neon-high\tGemini 4 Neon (High)\ngemini-4-neon-low\tGemini 4 Neon (Low)\n")
        XCTAssertEqual(NewTabAgentPickerLogic.models(for: .antigravity, agyCatalog: catalog), ["gemini-4-neon"])
        XCTAssertEqual(NewTabAgentPickerLogic.models(for: .antigravity, agyCatalog: nil), [])
        XCTAssertEqual(NewTabAgentPickerLogic.models(for: .claudeCode, agyCatalog: nil), ["fable", "opus", "sonnet", "haiku"])
        XCTAssertEqual(NewTabAgentPickerLogic.modelLabel("sonnet", agyCatalog: nil), "Sonnet")
        let listed = [["sonnet", "Sonnet 5.6"], ["claude-haiku-4-5-20251001", "Haiku 4.5"]]
        XCTAssertEqual(NewTabAgentPickerLogic.models(for: .claudeCode, agyCatalog: nil, claudeModels: listed),
                       ["sonnet", "claude-haiku-4-5-20251001"])
        XCTAssertEqual(listed.map { NewTabAgentPickerLogic.modelLabel($0[0], agyCatalog: nil, claudeModels: listed) },
                       ["Sonnet 5.6", "Haiku 4.5"])
        XCTAssertEqual(NewTabAgentPickerLogic.modelLabel("claude-opus-5-5", agyCatalog: nil, claudeModels: listed), "Opus 5.5")
        XCTAssertEqual(NewTabAgentPickerLogic.modelLabel("gemini-4-neon", agyCatalog: catalog), "Gemini 4 Neon")
    }

    func testPickerEffortsUseDiscoveredListElseFallback() {
        XCTAssertEqual(NewTabAgentPickerLogic.efforts(for: .claudeCode, agyCatalog: nil, claudeEfforts: ["low", "ultra"]), ["low", "ultra"])
        XCTAssertEqual(NewTabAgentPickerLogic.efforts(for: .claudeCode, agyCatalog: nil, claudeEfforts: nil),
                       AutomationFormChoices.efforts(for: .claudeCode))
        let agy = AgyModelCatalog.parse("gemini-4-neon-high\tGemini 4 Neon (High)\n")
        XCTAssertEqual(NewTabAgentPickerLogic.efforts(for: .antigravity, agyCatalog: agy, claudeEfforts: ["max"]), ["high"])
    }

    func testValidateEffortIsSafeTokenAndInDiscoveredList() {
        let claude = choice(for: .claudeCode)
        func check(_ effort: String, _ discovered: [String]?) -> String? {
            NewTabAgentPickerLogic.validate(.init(agent: claude, effort: effort), repoRoot: nil, discoveredEfforts: discovered)
        }
        XCTAssertNil(check("ultra", ["low", "ultra"]))
        XCTAssertNil(check("ultra", nil))
        XCTAssertEqual(check("max", ["low", "ultra"]), "Invalid effort level")
        XCTAssertEqual(check("rm -rf", nil), "Invalid effort level")
        XCTAssertEqual(check("LOW", ["LOW"]), "Invalid effort level")
    }

    func testDefaultsLoadFallsBackToFirstAgent() {
        let suiteName = "NewTabAgentPickerDefaultsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let agents = NewTabAgentPickerLogic.agentChoices()
        XCTAssertEqual(NewTabAgentPickerDefaults.load(agents: agents, defaults: defaults).agent, agents.first)
    }

    func testWorktreeNamesValidForAllAgentKinds() {
        let date = Date(timeIntervalSince1970: 1_796_117_405)
        let tz = TimeZone(secondsFromGMT: 0)!
        for kind in AgentKind.allCases {
            let names = NewTabAgentPickerLogic.worktreeNames(agent: kind, now: date, timeZone: tz)
            XCTAssertTrue(
                AutomationOptions.isValidBranchName(names.folder),
                "Invalid folder name for \(kind): \(names.folder)"
            )
            XCTAssertTrue(
                AutomationOptions.isValidBranchName(names.branch),
                "Invalid branch name for \(kind): \(names.branch)"
            )
        }
    }

    func testCursorCommandBuiltFromGivenCwd() {
        let selection = NewTabAgentPickerLogic.Selection(agent: choice(for: .cursor))
        let cmd = NewTabAgentPickerLogic.command(for: selection, mode: .local, cwd: "/tmp/wt-path")
        XCTAssertEqual(cmd, "cursor /tmp/wt-path")
    }

    func testDefaultsRoundTripExcludesPrompt() {
        let suiteName = "NewTabAgentPickerDefaultsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let agents = NewTabAgentPickerLogic.agentChoices()
        let claude = agents.first(where: { $0.kind == .claudeCode })!
        let saved = NewTabAgentPickerLogic.Selection(
            agent: claude,
            model: "claude-opus-4-8",
            effort: "high",
            prompt: "secret prompt",
            useWorktree: true,
            baseBranch: "main"
        )
        NewTabAgentPickerDefaults.save(saved, defaults: defaults)

        let loaded = NewTabAgentPickerDefaults.load(agents: agents, defaults: defaults)
        XCTAssertEqual(loaded.agent, claude)
        XCTAssertEqual(loaded.model, "claude-opus-4-8")
        XCTAssertEqual(loaded.effort, "high")
        XCTAssertEqual(loaded.prompt, "")
        XCTAssertTrue(loaded.useWorktree)
    }

    func testOtherProjectLaunchesInThatProject() {
        let claude = choice(for: .claudeCode)
        var s = NewTabAgentPickerLogic.Selection(agent: claude, projectPath: "")
        XCTAssertEqual(NewTabAgentPickerLogic.location(of: s), .otherProject)
        XCTAssertEqual(NewTabAgentPickerLogic.validate(s, repoRoot: "/cur"), "Pick a project")

        s.projectPath = "/other"
        XCTAssertNil(NewTabAgentPickerLogic.validate(s, repoRoot: nil))
        let plan = NewTabAgentPickerLogic.makePlan(s, cwd: "/cur/sub", repoRoot: "/cur", settings: KouenSettings())
        XCTAssertEqual(plan.cwd, "/other")
        XCTAssertNil(plan.worktree)

        s.useWorktree = true
        let wtPlan = NewTabAgentPickerLogic.makePlan(s, cwd: "/cur/sub", repoRoot: "/cur", settings: KouenSettings())
        XCTAssertEqual(wtPlan.worktree?.repoPath, "/other")
    }

    func testLocationForCurrentRepo() {
        XCTAssertEqual(NewTabAgentPickerLogic.location(of: .init()), .thisWorktree)
        XCTAssertEqual(NewTabAgentPickerLogic.location(of: .init(useWorktree: true)), .newWorktree)
    }

    func testApplyLocationTransitionsAndIsIdempotent() {
        var s = NewTabAgentPickerLogic.Selection(
            agent: choice(for: .claudeCode),
            useWorktree: false,
            baseBranch: "main"
        )

        NewTabAgentPickerLogic.applyLocation(.newWorktree, to: &s)
        XCTAssertEqual(NewTabAgentPickerLogic.location(of: s), .newWorktree)
        XCTAssertNil(s.projectPath)
        XCTAssertTrue(s.useWorktree)
        XCTAssertNil(s.baseBranch)

        s.baseBranch = "develop"
        NewTabAgentPickerLogic.applyLocation(.otherProject, to: &s)
        XCTAssertEqual(NewTabAgentPickerLogic.location(of: s), .otherProject)
        XCTAssertEqual(s.projectPath, "")
        XCTAssertFalse(s.useWorktree)
        XCTAssertNil(s.baseBranch)

        // Picking a project and re-selecting .otherProject must not wipe the picked path or branch.
        s.projectPath = "/other/repo"
        s.useWorktree = true
        s.baseBranch = "release"
        NewTabAgentPickerLogic.applyLocation(.otherProject, to: &s)
        XCTAssertEqual(s.projectPath, "/other/repo")
        XCTAssertTrue(s.useWorktree)
        XCTAssertEqual(s.baseBranch, "release")

        NewTabAgentPickerLogic.applyLocation(.thisWorktree, to: &s)
        XCTAssertEqual(NewTabAgentPickerLogic.location(of: s), .thisWorktree)
        XCTAssertNil(s.projectPath)
        XCTAssertFalse(s.useWorktree)
        XCTAssertNil(s.baseBranch)
    }

    func testSessionPanelProjectsMatchSidebarOrderAndIncludeNonGitEntries() {
        let catWork = ProjectCategory(id: "cat-work", name: "Work")
        let catPersonal = ProjectCategory(id: "cat-personal", name: "Personal")
        let entries = [
            ProjectEntry(path: "/repos/zeta", categoryID: nil),
            ProjectEntry(path: "/repos/beta", categoryID: "cat-work"),
            ProjectEntry(path: "/repos/alpha", categoryID: "cat-work"),
            ProjectEntry(path: "/repos/plain-folder", categoryID: "cat-personal"),
            ProjectEntry(path: "/repos/missing", categoryID: "cat-personal"),
            ProjectEntry(path: "/repos/pending-move", categoryID: "cat-personal"),
            ProjectEntry(path: "/repos/alpha", categoryID: nil) // duplicate path
        ]

        let ws = Workspace(
            id: UUID(),
            name: "Main",
            sessions: [
                SessionGroup(tabs: [
                    Tab(cwd: "/repos/alpha/sub", parentRepoPath: "/repos/alpha"),
                    Tab(cwd: "/repos/active-only/sub", parentRepoPath: nil)
                ])
            ]
        )
        let snap = SessionSnapshot(workspaces: [ws])

        let items = NewTabAgentPickerLogic.sessionPanelProjects(
            entries: entries,
            categories: [catWork, catPersonal],
            pendingReconciliationPaths: ["/repos/pending-move"],
            snapshot: snap,
            repoRoot: { path in
                if path.hasPrefix("/repos/alpha") { return "/repos/alpha" }
                if path.hasPrefix("/repos/active-only") { return "/repos/active-only" }
                return nil
            },
            fileExists: { $0 != "/repos/missing" }
        )

        XCTAssertEqual(
            items.map(\.rootPath),
            ["/repos/alpha", "/repos/beta", "/repos/plain-folder", "/repos/zeta", "/repos/active-only"]
        )
        XCTAssertEqual(items.last?.workspaceID, ws.id)
    }

    func testMatchingCategoryIDUsesLongestContainingSourceFolder() {
        let categories = [
            ProjectCategory(id: "root", name: "Git", sourceFolder: "/tmp/git"),
            ProjectCategory(id: "personal", name: "Personal", sourceFolder: "/tmp/git/personal"),
            ProjectCategory(id: "empty", name: "Empty", sourceFolder: nil)
        ]

        XCTAssertEqual(
            NewTabAgentPickerLogic.matchingCategoryID(for: "/tmp/git/personal/testing", categories: categories),
            "personal"
        )
        XCTAssertEqual(
            NewTabAgentPickerLogic.matchingCategoryID(for: "/tmp/git/work/app", categories: categories),
            "root"
        )
        XCTAssertNil(
            NewTabAgentPickerLogic.matchingCategoryID(for: "/tmp/elsewhere/testing", categories: categories)
        )
    }

    func testMatchingCategoryIDFallsBackToExistingProjectsParentFolder() {
        let categories = [
            ProjectCategory(id: "personal", name: "Personal", sourceFolder: nil),
            ProjectCategory(id: "work", name: "Work", sourceFolder: nil)
        ]
        let projects = [
            ProjectEntry(path: "/tmp/Git/Personal/kouen-terminal", categoryID: "personal"),
            ProjectEntry(path: "/tmp/Git/Personal/line-bot", categoryID: "personal"),
            ProjectEntry(path: "/tmp/Git/Work/service", categoryID: "work")
        ]

        XCTAssertEqual(
            NewTabAgentPickerLogic.matchingCategoryID(
                for: "/tmp/Git/Personal/testing",
                categories: categories,
                projects: projects
            ),
            "personal"
        )
        XCTAssertNil(
            NewTabAgentPickerLogic.matchingCategoryID(
                for: "/tmp/Other/testing",
                categories: categories,
                projects: projects
            )
        )
    }

    func testValidationRejectsWorktreeForNonGitOtherProject() {
        let s = NewTabAgentPickerLogic.Selection(
            agent: choice(for: .claudeCode),
            useWorktree: true,
            projectPath: "/tmp/plain-folder"
        )
        XCTAssertEqual(
            NewTabAgentPickerLogic.validate(s, repoRoot: "/tmp/current-repo", otherProjectIsGitRepo: false),
            "Selected folder is not a git repository"
        )
        XCTAssertNil(
            NewTabAgentPickerLogic.validate(s, repoRoot: "/tmp/current-repo", otherProjectIsGitRepo: true)
        )
    }
}
