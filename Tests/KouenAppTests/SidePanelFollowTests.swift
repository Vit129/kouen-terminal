import AppKit
@testable import KouenApp
import XCTest

private final class CountingView: NSView {
    var layouts = 0
    override func layout() { layouts += 1; super.layout() }
}

/// The panel stays open, on the same section, while the user goes from session to session.
@MainActor
final class SidePanelFollowTests: XCTestCase {
    private var container: CountingView?

    private func makeCoordinator() throws -> (FilePreviewCoordinator, WorkbenchLayoutController) {
        let container = CountingView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        self.container = container
        let (terminal, divider) = (NSView(), NSView())
        container.addSubview(terminal)
        container.addSubview(divider)
        let files = FilePreviewCoordinator(
            containerView: container, terminalHost: terminal, tabBarDivider: divider, sessionFirstLayout: true
        )
        files.setupInitialLeadingConstraint()
        addTeardownBlock { @MainActor in _ = container }
        return (files, try XCTUnwrap(files.workbench))
    }

    func testStateFollowsAndForgetsWhatItOnlyFollowed() {
        var state = SessionWorkbenchState()
        state.follow(SidePanelCarry(section: .changes, widthFraction: 0.5))
        XCTAssertEqual(state.visibleSection, .changes)
        XCTAssertEqual(state.widthFraction, 0.5)

        state.follow(SidePanelCarry(section: .files, widthFraction: 0.5))
        XCTAssertEqual(state.openSections, [.files], "Changes was never opened here, so it can still open by itself")

        state.open(.files)
        state.follow(SidePanelCarry(section: .changes, widthFraction: 0.5))
        XCTAssertEqual(state.openSections, [.files, .changes], "Files was chosen here")
        state.close(.changes)
        XCTAssertEqual(state.visibleSection, .files)
        XCTAssertNil(state.followedSection)

        state.follow(SidePanelCarry(section: nil, widthFraction: 0.5))
        XCTAssertNil(state.visibleSection)
        state.follow(SidePanelCarry(section: .browser, widthFraction: 0.5))
        XCTAssertEqual(state.visibleSection, .files, "no page is opened by going to a session")
        state.open(.browser, select: false)
        state.follow(SidePanelCarry(section: .browser, widthFraction: 0.5))
        XCTAssertEqual(state.visibleSection, .browser)
    }

    func testPanelStaysUntilTheUserPutsItAway() throws {
        let (files, workbench) = try makeCoordinator()
        workbench.pruneStates(keepingTabIDs: ["a", "b", "c"])
        files.switchToTab(tabID: "a")
        files.openFilesSection()
        workbench.resizeSidePanel(toWidth: 600)
        for tab in ["b", "c", "a"] {
            files.switchToTab(tabID: tab)
            XCTAssertTrue(workbench.isSectionVisible(.files), tab)
            XCTAssertEqual(workbench.currentState.widthFraction, 0.5, accuracy: 0.001)
        }
        workbench.toggleSidePanel()
        for tab in ["b", "c", "a"] {
            files.switchToTab(tabID: tab)
            XCTAssertNil(workbench.currentState.visibleSection, tab)
        }
    }

    func testANewSessionStartsWithItsTerminalAndABackgroundPageShowsFirst() throws {
        let (files, workbench) = try makeCoordinator()
        workbench.pruneStates(keepingTabIDs: ["a", "b"])
        files.switchToTab(tabID: "a")
        files.openFilesSection()

        files.switchToTab(tabID: "new")
        XCTAssertNil(workbench.currentState.visibleSection)
        workbench.pruneStates(keepingTabIDs: ["a", "b", "new"])

        workbench.open(.browser, inTabID: "b", select: true)
        files.switchToTab(tabID: "b")
        XCTAssertTrue(workbench.isSectionVisible(.browser))
        files.switchToTab(tabID: "a")
        XCTAssertTrue(workbench.isSectionVisible(.files))
    }

    func testANewSessionOfAChosenProjectKeepsThePanelOpen() throws {
        let (files, workbench) = try makeCoordinator()
        workbench.pruneStates(keepingTabIDs: ["a"])
        files.switchToTab(tabID: "a")
        files.openFilesSection()
        workbench.setFull(true)

        var isChosenProject = true
        workbench.newSessionKeepsPanel = { isChosenProject }
        files.switchToTab(tabID: "project")
        XCTAssertTrue(workbench.isSectionVisible(.files))
        XCTAssertFalse(workbench.currentState.isFull, "its terminal is on screen")
        workbench.pruneStates(keepingTabIDs: ["a", "project"])

        workbench.toggleSidePanel()
        files.switchToTab(tabID: "second")
        XCTAssertNil(workbench.currentState.visibleSection, "the user put the panel away")
        workbench.pruneStates(keepingTabIDs: ["a", "project", "second"])

        workbench.toggleSidePanel()
        isChosenProject = false
        files.switchToTab(tabID: "blank")
        XCTAssertNil(workbench.currentState.visibleSection, "⌘T starts with the terminal alone")
    }

    func testOnlyAPlainSessionInAChosenFolderKeepsThePanel() {
        XCTAssertTrue(SessionLifecycleService.keepsSidePanel(cwd: "/repo", initialCommand: nil))
        XCTAssertFalse(SessionLifecycleService.keepsSidePanel(cwd: nil, initialCommand: nil))
        XCTAssertFalse(SessionLifecycleService.keepsSidePanel(cwd: "/repo", initialCommand: "claude"))
    }

    func testFullSizeStaysWithItsSession() throws {
        let (files, workbench) = try makeCoordinator()
        workbench.pruneStates(keepingTabIDs: ["a", "b"])
        files.switchToTab(tabID: "a")
        files.openFilesSection()
        workbench.setFull(true)
        files.switchToTab(tabID: "b")
        XCTAssertTrue(workbench.isSectionVisible(.files))
        XCTAssertFalse(workbench.currentState.isFull, "the terminal of the chosen session is on screen")
        files.switchToTab(tabID: "a")
        XCTAssertTrue(workbench.currentState.isFull)
    }

    /// Each layout makes every terminal wait for it.
    func testGoingToASessionLaysOutOnceAndReadsNoFileNobodySees() throws {
        let (files, workbench) = try makeCoordinator()
        let container = try XCTUnwrap(self.container)
        let defaults = ["kouen.fileEditorVisible", "kouen.fileEditorPaths", "kouen.fileEditorActivePath"]
        let saved = defaults.map { UserDefaults.standard.object(forKey: $0) }
        defer { zip(defaults, saved).forEach { UserDefaults.standard.set($1, forKey: $0) } }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        workbench.pruneStates(keepingTabIDs: ["a", "b"])
        files.activeTabAndCWD = { nil }
        for tab in ["a", "b"] {
            let path = folder.appendingPathComponent(tab + ".txt").path
            try Data(tab.utf8).write(to: URL(fileURLWithPath: path))
            files.switchToTab(tabID: tab)
            files.openFileTab(path: path)
            files.openChecks(tabID: tab, cwd: folder.path)
        }
        let editor = try XCTUnwrap(files.fileEditorViewForTesting)
        XCTAssertEqual(editor.loadedText, "b")

        container.layouts = 0
        files.switchToTab(tabID: "a")
        XCTAssertEqual(container.layouts, 1)
        XCTAssertEqual(editor.loadedText, "b", "Checks is on screen, not the file")

        workbench.open(.files)
        XCTAssertEqual(editor.loadedText, "a", "the file is read as soon as Files shows")
        editor.debugSetText("a!")
        XCTAssertTrue(editor.isDirty)
        workbench.open(.checks)
        files.switchToTab(tabID: "b")
        files.switchToTab(tabID: "a")
        workbench.open(.files)
        XCTAssertEqual(editor.loadedText, "a!", "unsaved text survives")
        files.switchToTab(tabID: "b")
        XCTAssertEqual(editor.loadedText, "b")
        files.switchToTab(tabID: "a")
        XCTAssertEqual(editor.loadedText, "a!")
    }

    func testChangesCatchUpWhenTheirSessionComesBack() async throws {
        let (files, workbench) = try makeCoordinator()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = try XCTUnwrap(window.contentView)
        let container = try XCTUnwrap(container)
        content.addSubview(container)
        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(equalToConstant: 1200),
            container.heightAnchor.constraint(equalToConstant: 800),
        ])
        window.setFrameOrigin(NSPoint(x: -5000, y: -5000))
        window.orderBack(nil)
        defer { window.close() }
        let repo = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        for arguments in [["init", "-q"], ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "x"]] {
            let git = Process()
            git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            git.arguments = ["-C", repo.path] + arguments
            try git.run()
            git.waitUntilExit()
        }
        func addFile(_ name: String) throws { try Data("x\n".utf8).write(to: repo.appendingPathComponent(name)) }
        func count() -> Int? { workbench.countOfSection?(.changes) }
        func wait(for expected: Int) async throws {
            for _ in 0..<150 where count() != expected { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(count(), expected)
        }
        workbench.pruneStates(keepingTabIDs: ["a", "b"])
        files.activeTabAndCWD = { nil }
        try addFile("one")
        files.switchToTab(tabID: "a")
        files.toggleReviewChanges(tabID: "a", cwd: repo.path)
        XCTAssertNotNil(files.reviewViewForTesting(tabID: "a")?.window)
        try await wait(for: 1)

        files.switchToTab(tabID: "b")
        try await Task.sleep(for: .milliseconds(100))
        try addFile("two")
        files.switchToTab(tabID: "a")
        try await wait(for: 2)
    }

    func testASectionLeftBeforeItLoadedLoadsWhenChosenAgain() async throws {
        let (files, workbench) = try makeCoordinator()
        workbench.pruneStates(keepingTabIDs: ["a", "b"])
        var current = "a"
        files.activeTabAndCWD = { (current, NSTemporaryDirectory()) }
        files.switchToTab(tabID: "a")
        files.toggleReviewChanges(tabID: "a", cwd: NSTemporaryDirectory())
        current = "b"
        workbench.open(.changes, inTabID: "b", select: true)
        files.switchToTab(tabID: "b")
        files.openFilesSection()
        try await Task.sleep(for: SectionLoadDelay.afterSwitch * 2)
        XCTAssertNil(files.reviewViewForTesting(tabID: "b"), "nobody is looking at Changes")

        workbench.activateTab(.changes)
        for _ in 0..<100 where files.reviewViewForTesting(tabID: "b") == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(files.reviewViewForTesting(tabID: "b"))
    }

    func testSessionsPassedOnTheWayLoadNothing() async throws {
        let (files, workbench) = try makeCoordinator()
        let tabs = (0..<6).map { "tab-\($0)" }
        workbench.pruneStates(keepingTabIDs: Set(tabs))
        var current = tabs[0]
        files.activeTabAndCWD = { (current, NSTemporaryDirectory()) }
        files.switchToTab(tabID: current)
        files.toggleReviewChanges(tabID: current, cwd: NSTemporaryDirectory())
        for tab in tabs.dropFirst() {
            current = tab
            files.switchToTab(tabID: tab)
            XCTAssertTrue(workbench.isSectionVisible(.changes))
        }
        for _ in 0..<100 where files.reviewViewForTesting(tabID: current) == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(tabs.filter { files.reviewViewForTesting(tabID: $0) != nil }, [tabs[0], tabs[5]])
        XCTAssertTrue(workbench.contentView(for: .changes) === files.reviewViewForTesting(tabID: current))
    }
}
