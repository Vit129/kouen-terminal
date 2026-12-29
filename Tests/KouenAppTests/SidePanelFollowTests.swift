import AppKit
@testable import KouenApp
import XCTest

/// The panel stays open, on the same section, while the user goes from session to session.
@MainActor
final class SidePanelFollowTests: XCTestCase {
    private func makeCoordinator() throws -> (FilePreviewCoordinator, WorkbenchLayoutController) {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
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
