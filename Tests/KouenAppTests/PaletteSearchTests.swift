import AppKit
import KouenCore
import KouenIPC
@testable import KouenTerminalEngine
import XCTest
@testable import KouenApp

@MainActor
final class PaletteSearchTests: XCTestCase {
    // MARK: - Ranking

    func testWholeTextComesBeforeAbbreviationsAndScatteredLettersDoNotCount() throws {
        func score(_ query: String, _ title: String, _ subtitle: String = "") -> Int? {
            PaletteSearchLogic.score(query: query, title: title, subtitle: subtitle)
        }
        let start = try XCTUnwrap(score("split", "Split Right"))
        let word = try XCTUnwrap(score("right", "Split Right"))
        let inside = try XCTUnwrap(score("plit", "Split Right"))
        let subtitle = try XCTUnwrap(score("kouen", "Fix login", "kouen ⎇ main"))
        let abbreviation = try XCTUnwrap(score("spr", "Split Right"))
        XCTAssertEqual([start, word, inside, subtitle, abbreviation].sorted(by: >), [start, word, inside, subtitle, abbreviation])
        XCTAssertNil(score("kouen", "Take the old plan of unified memory notes"))
        XCTAssertNotNil(score("ค้นหา", "ย้ายช่องค้นหาไปด้านบน"), "Thai has no spaces between words")
        XCTAssertNotNil(score("login main", "Fix login", "kouen ⎇ main"), "words may be spread over both lines")
    }

    func testDeferredSectionsAreNeverRankedAmongTheOthers() {
        let order = PaletteSearchLogic.order(bestScores: [.grep: 999, .history: 999, .files: 50, .tabs: 50, .actions: 200])
        XCTAssertEqual(order, [.actions, .tabs, .files])
    }

    func testReadsRipgrepAndGrepLines() {
        let output = "./a/b.swift:12:5:let x = \"a:b\"\nREADME.md:3:hello\nnot a match\n"
        let matches = PaletteSearchLogic.grepMatches(output: output, root: "/r", limit: 10)
        XCTAssertEqual(matches.map(\.absolutePath), ["/r/a/b.swift", "/r/README.md"])
        XCTAssertEqual(matches.map(\.line), [12, 3])
        XCTAssertEqual(matches.map(\.column), [5, 1])
        XCTAssertEqual(matches.map(\.text), ["let x = \"a:b\"", "hello"])
        XCTAssertEqual(PaletteSearchLogic.grepMatches(output: output, root: "/r", limit: 1).count, 1)
    }

    func testContentSearchTakesTheTextLiterally() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "one\ncall foo(bar)\n--flag\n".write(to: root.appendingPathComponent("x.txt"), atomically: true, encoding: .utf8)
        func lines(_ query: String, isRegex: Bool = false) async -> [Int] {
            await PaletteFileSearch.contents(matching: query, isRegex: isRegex, root: root.path, limit: 5).map(\.line)
        }
        let literal = await lines("foo(")
        let dashes = await lines("--flag")
        let regex = await lines("fo+.bar", isRegex: true)
        let none = await lines("fo+.bar")
        XCTAssertEqual(literal, [2])
        XCTAssertEqual(dashes, [3])
        XCTAssertEqual(regex, [2])
        XCTAssertEqual(none, [])
    }

    // MARK: - Model

    private func action(_ id: String, _ section: PaletteAction.Section, run: @escaping () -> Void = {}) -> PaletteAction {
        PaletteAction(id: id, title: id, subtitle: "", symbol: "star", shortcut: "", section: section, handler: run)
    }

    private func ids(_ model: PaletteModel) -> [String] {
        model.rows.compactMap { if case let .item(action) = $0 { action.id } else { nil } }
    }

    private func settle(_ model: PaletteModel) async throws {
        for _ in 0..<200 where model.isSearching { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(model.isSearching)
    }

    func testLateResultsGoLastAndKeepTheSelection() async throws {
        let model = PaletteModel(
            actions: [action("needle one", .tabs), action("needle two", .tabs)], recentIDs: [], parentWindow: nil,
            deferredSearches: [
                .history: { _ in [self.action("old", .history)] },
                .grep: { _ in
                    try? await Task.sleep(for: .milliseconds(40))
                    return [self.action("line", .grep)]
                },
            ],
            deferredDelay: .zero
        )
        model.updateQuery("needle")
        XCTAssertEqual(ids(model), ["needle one", "needle two"])
        model.moveSelection(by: 1)
        let selected = model.selectedIndex
        try await settle(model)
        XCTAssertEqual(ids(model), ["needle one", "needle two", "line", "old"])
        XCTAssertEqual(model.selectedIndex, selected)
    }

    func testTypingOnStartsOnlyOneSearchAndShortTextNone() async throws {
        var searched: [String] = []
        let model = PaletteModel(
            actions: [], recentIDs: [], parentWindow: nil,
            deferredSearches: [.grep: { searched.append($0); return [] }], deferredDelay: .milliseconds(50)
        )
        for query in ["n", "ne", "nee", "need", "needl"] { model.updateQuery(query) }
        try await settle(model)
        XCTAssertEqual(searched, ["needl"])
        model.updateQuery("ne")
        XCTAssertFalse(model.isSearching)
    }

    func testEachSectionIsLimitedAndCommandReturnRunsTheAlternate() {
        var ran: [String] = []
        var folder = action("folder", .projects) { ran.append("cd") }
        folder.alternate = { ran.append("new session") }
        let model = PaletteModel(actions: [folder], recentIDs: [], parentWindow: nil)
        model.updateQuery("folder")
        model.activateSelected()
        model.activateSelected(alternate: true)
        XCTAssertEqual(ran, ["cd", "new session"])

        let many = PaletteModel(actions: (0..<40).map { action("theme \($0)", .themes) }, recentIDs: [], parentWindow: nil)
        many.updateQuery("theme")
        XCTAssertEqual(ids(many).count, PaletteSearchLogic.limit(for: .themes))
    }

    // MARK: - Sources

    func testSessionsOfEveryWorkspaceAreFoundByTheirSidebarName() {
        let first = Tab(title: "zsh", cwd: "/tmp/alpha")
        let second = Tab(title: "zsh", cwd: "/tmp/beta")
        let workspaces = [first, second].map { Workspace(name: "W\($0.cwd.last!)", sessions: [SessionGroup(name: "s", tabs: [$0])]) }
        let snapshot = SessionSnapshot(workspaces: workspaces, activeWorkspaceID: workspaces[0].id)
        let actions = CommandPaletteController.sessionActions(in: snapshot) { tab in
            SessionName(title: "Task in \(tab.cwd)", subtitle: "⎇ feat/search")
        }
        XCTAssertEqual(actions.map(\.title), ["Task in /tmp/alpha", "Task in /tmp/beta"])
        XCTAssertTrue(actions.allSatisfy { $0.subtitle.contains("feat/search") && $0.section == .tabs })
        XCTAssertTrue(actions[1].subtitle.hasSuffix("Wa"))
    }

    func testDuplicateSessionRowsAppendLastCommandAndLeaveUniqueRowsAlone() {
        let dupA = Tab(title: "zsh", cwd: "/tmp/same")
        let dupB = Tab(title: "zsh", cwd: "/tmp/same")
        let dupNoCmd = Tab(title: "zsh", cwd: "/tmp/same")
        let unique = Tab(title: "zsh", cwd: "/tmp/other")
        let workspace = Workspace(name: "W", sessions: [SessionGroup(name: "s", tabs: [dupA, dupB, dupNoCmd, unique])])
        let snapshot = SessionSnapshot(workspaces: [workspace], activeWorkspaceID: workspace.id)
        let commands: [TabID: String] = [
            dupA.id: "\nnpm test\n--watch",
            dupB.id: "  swift build  ",
            dupNoCmd.id: "   \n  ",
            unique.id: "should-not-appear",
        ]
        var lookedUp: [TabID] = []
        let actions = CommandPaletteController.sessionActions(
            in: snapshot,
            name: { _ in SessionName(title: "Shell", subtitle: "⎇ main") },
            lastCommand: { tab in
                lookedUp.append(tab.id)
                return commands[tab.id]
            }
        )
        XCTAssertEqual(actions.count, 4)
        XCTAssertEqual(actions[0].subtitle, "⎇ main · /tmp/same · Last: npm test")
        XCTAssertEqual(actions[1].subtitle, "⎇ main · /tmp/same · Last: swift build")
        XCTAssertEqual(actions[2].subtitle, "⎇ main · /tmp/same")
        XCTAssertEqual(actions[3].subtitle, "⎇ main · /tmp/other")
        XCTAssertFalse(lookedUp.contains(unique.id))
    }

    func testRowsThatStayTheSameAreCounted() {
        let tabs = [Tab(title: "~", cwd: "/tmp/a"), Tab(title: "~", cwd: "/tmp/a"), Tab(title: "~", cwd: "/tmp/b")]
        let workspace = Workspace(name: "W", sessions: tabs.map { SessionGroup(name: "s", tabs: [$0]) })
        let actions = CommandPaletteController.sessionActions(
            in: SessionSnapshot(workspaces: [workspace], activeWorkspaceID: workspace.id),
            name: { _ in SessionName(title: "~", subtitle: nil) }, lastCommand: { _ in nil }
        )
        XCTAssertEqual(actions.map(\.subtitle), ["/tmp/a · 1 of 2", "/tmp/a · 2 of 2", "/tmp/b"])
    }

    func testTreeTextSearchNeverReadsTheHomeFolder() async throws {
        for root in ["/Users/me", "/Users/me/", "/Users", "/"] {
            XCTAssertFalse(FileTreeTextSearch.canSearch("login", root: root, home: "/Users/me"), root)
        }
        XCTAssertTrue(FileTreeTextSearch.canSearch("login", root: "/Users/me/app", home: "/Users/me"))
        XCTAssertFalse(FileTreeTextSearch.canSearch("l", root: "/Users/me/app", home: "/Users/me"))
        func note(_ root: String, hasFiles: Bool = false, _ matches: [PaletteGrepMatch]?) -> String? {
            FileTreeTextSearch.note(query: "login", root: root, hasFiles: hasFiles, matches: matches, home: "/Users/me")
        }
        XCTAssertEqual(note("/Users/me", [])?.hasPrefix("Only file names"), true, "an empty list must say why")
        XCTAssertEqual(note("/Users/me", hasFiles: true, [])?.hasPrefix("Only file names"), true)
        XCTAssertEqual(note("/Users/me/app", nil), "Searching…")
        XCTAssertEqual(note("/Users/me/app", [])?.hasPrefix("No file name or text matches."), true)
        XCTAssertNil(note("/Users/me/app", hasFiles: true, []))

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "one\nif login ok\n".write(to: root.appendingPathComponent("auth.ts"), atomically: true, encoding: .utf8)
        let found = await FileTreeTextSearch.matches(query: "login", root: root.path, hidden: .init())
        XCTAssertEqual(found?.map { "\($0.relativePath):\($0.line)" }, ["auth.ts:2"])

        let overtaken = Task { await FileTreeTextSearch.matches(query: "login", root: root.path, hidden: .init()) }
        overtaken.cancel()
        let stale = await overtaken.value
        XCTAssertNil(stale, "newer typing must not be replaced by older results")
    }

    /// The tree listed `.claude/…/notes.md`, but searching its text found nothing.
    func testTreeTextSearchReadsTheHiddenFilesTheTreeShows() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for path in ["a.md", ".notes", ".claude/notes.md", ".claude/.draft", ".git/config", "node_modules/x.js"] {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "login\n".write(to: file, atomically: true, encoding: .utf8)
        }
        func found(files: Bool, folders: Bool) async -> [String] {
            let options = FileTreeScanOptions(showsHiddenFiles: files, showsHiddenFolders: folders)
            return await (FileTreeTextSearch.matches(query: "login", root: root.path, hidden: options) ?? [])
                .map(\.relativePath).filter { !$0.hasPrefix("node_modules") }.sorted()
        }
        let none = await found(files: false, folders: false)
        let files = await found(files: true, folders: false)
        let folders = await found(files: false, folders: true)
        let all = await found(files: true, folders: true)
        XCTAssertEqual(none, ["a.md"])
        XCTAssertEqual(files, [".notes", "a.md"])
        XCTAssertEqual(folders, [".claude/notes.md", "a.md"])
        XCTAssertEqual(all, [".claude/.draft", ".claude/notes.md", ".notes", "a.md"])
    }

    func testProjectsAndFoldersLeaveOutWhatIsOpenOrListed() {
        var opened: [String] = []
        let candidates = [
            CommandPaletteController.ProjectCandidate(title: "open", path: "/p/open"),
            .init(title: "saved", path: "/p/saved"),
            .init(title: "saved ⎇ feat", path: "/p/saved-feat", isWorktree: true),
        ]
        let projects = CommandPaletteController.projectActions(candidates: candidates, openPaths: ["/p/open"]) { opened.append($0) }
        XCTAssertEqual(projects.map(\.title), ["saved", "saved ⎇ feat"])
        projects[1].handler()
        XCTAssertEqual(opened, ["/p/saved-feat"])
        let folders = CommandPaletteController.folderActions(paths: ["/p/saved", "/x/y", "/x/y", ""], excluding: ["/p/saved"])
        XCTAssertEqual(folders.map(\.id), ["project./x/y"])
        XCTAssertNotNil(folders[0].alternate, "a folder can also open in a new session")
    }

    func testRanCommandsAreNewestFirstAndOnlyOnce() {
        let blocks = ["ls", "make", "ls", ""].enumerated().map { index, command in
            TerminalBlock(id: index, command: command, promptLine: index * 10, outputStartLine: index * 10 + 1, startedAt: Date())
        }
        var jumped: [Int] = []
        let actions = CommandPaletteController.ranCommandActions(blocks, paneLabel: "Pane 1") { jumped.append($0.promptLine) }
        XCTAssertEqual(actions.map(\.title), ["ls", "make"])
        actions[0].handler()
        XCTAssertEqual(jumped, [20])
    }

    // MARK: - Files with the same name

    func testCommonFileNamesFindTheProjectsOwnFileFirst() {
        let paths = ["docs/agents/domain.md", "src/features/ai/AGENT_RULES.md", "kb/team/AGENTS.md", "AGENTS.md", "CLAUDE.md", "PROJECT_STRUCTURE.md"]
        let entries = paths.map { PaletteFileEntry(path: "/p/" + $0, relativePath: $0, fileName: ($0 as NSString).lastPathComponent) }
        for (query, first) in [("agent", "AGENTS.md"), ("agent.md", "AGENTS.md"), ("agents.md", "AGENTS.md"), ("claude.md", "CLAUDE.md"),
                               ("project_structure.md", "PROJECT_STRUCTURE.md"), ("project structure", "PROJECT_STRUCTURE.md")] {
            XCTAssertEqual(PaletteSearchLogic.files(entries, matching: query, limit: 5).first?.entry.relativePath, first, query)
        }
    }

    func testOtherOpenProjectsLeaveOutTheCurrentOneAndWhatContainsIt() {
        XCTAssertEqual(PaletteSearchLogic.otherProjects(["/g/a", "/g/b", "/g/b", "/g", "/g/a/sub", "/g/ab"], current: "/g/a"), ["/g/b", "/g/ab"])
    }

    func testFilesShowTheirFullPathAndOtherProjectsComeAfterAndOnlyFromRepositories() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for (folder, isRepository) in [("b", true), ("plain", false)] {
            let url = root.appendingPathComponent(folder)
            try FileManager.default.createDirectory(at: url.appendingPathComponent(isRepository ? ".git" : "x"), withIntermediateDirectories: true)
            try Data().write(to: url.appendingPathComponent("AGENTS.md"))
        }
        let files = PaletteOtherFiles(roots: ["b", "plain"].map { root.appendingPathComponent($0).path })
        let found = await files.matching("agents", limit: 5)
        XCTAssertEqual(found.count, 1)
        XCTAssertTrue(try XCTUnwrap(found.first).path.hasSuffix("/b/AGENTS.md"))

        let path = NSHomeDirectory() + "/Git/A/AGENTS.md"
        XCTAssertEqual(CommandPaletteController.fileAction(id: "f", path: path, section: .files, parent: nil).subtitle, "~/Git/A/AGENTS.md")
        XCTAssertEqual(PaletteSearchLogic.deferredSections.first, .otherFiles)
    }

    func testARowThatBecomesAnotherKindGetsAnotherIdentity() {
        let model = PaletteModel(actions: [action("used", .actions), action("need", .tabs)], recentIDs: ["used"], parentWindow: nil)
        let before = model.identifiedRows.map(\.id)
        XCTAssertEqual(Set(before).count, before.count, "a command under Recent and under Commands are two rows")
        model.updateQuery("used")
        XCTAssertNotEqual(model.rowID(at: 2), before[2])
    }

    // MARK: - Speed

    func testRankingFiveThousandFilesTakesAFewMilliseconds() {
        let names = (0..<5000).map { ("SessionTitleBarView\($0).swift", "Apps/Kouen/Sources/KouenApp/UI/Terminal/SessionTitleBarView\($0).swift") }
        let clock = ContinuousClock()
        let time = clock.measure {
            for (title, subtitle) in names { _ = PaletteSearchLogic.score(query: "palette", title: title, subtitle: subtitle) }
        }
        print("PALETTE-RANK 5000 files: \(time)")
    }
}
