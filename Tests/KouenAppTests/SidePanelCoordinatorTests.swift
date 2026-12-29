import AppKit
import XCTest
@testable import KouenApp

@MainActor
final class SidePanelCoordinatorTests: XCTestCase {
    private var containerView: NSView!
    private var terminalHost: NSView!
    private var tabBarDivider: NSView!
    private var tempDir: URL!
    private var savedDefaults: [String: Any?] = [:]
    private let defaultKeys = ["kouen.fileEditorVisible", "kouen.fileEditorPaths", "kouen.fileEditorActivePath"]

    override func setUp() async throws {
        try await super.setUp()
        for key in defaultKeys {
            savedDefaults[key] = UserDefaults.standard.object(forKey: key)
        }
        containerView = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        terminalHost = NSView()
        tabBarDivider = NSView()
        terminalHost.translatesAutoresizingMaskIntoConstraints = false
        tabBarDivider.translatesAutoresizingMaskIntoConstraints = false
        containerView.addSubview(terminalHost)
        containerView.addSubview(tabBarDivider)
        NSLayoutConstraint.activate([
            tabBarDivider.topAnchor.constraint(equalTo: containerView.topAnchor, constant: 38),
            tabBarDivider.leadingAnchor.constraint(equalTo: containerView.leadingAnchor),
            tabBarDivider.trailingAnchor.constraint(equalTo: containerView.trailingAnchor),
            tabBarDivider.heightAnchor.constraint(equalToConstant: 1),
            terminalHost.topAnchor.constraint(equalTo: tabBarDivider.bottomAnchor),
            terminalHost.bottomAnchor.constraint(equalTo: containerView.bottomAnchor),
        ])
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kouen-side-panel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
        for key in defaultKeys {
            if let value = savedDefaults[key] ?? nil {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        try await super.tearDown()
    }

    private func writeTempFile(_ name: String, contents: String) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        return url
    }

    private func makeCoordinator(sessionFirst: Bool) -> FilePreviewCoordinator {
        let coordinator = FilePreviewCoordinator(
            containerView: containerView,
            terminalHost: terminalHost,
            tabBarDivider: tabBarDivider,
            sessionFirstLayout: sessionFirst
        )
        if !sessionFirst {
            terminalHost.trailingAnchor.constraint(equalTo: containerView.trailingAnchor).isActive = true
        }
        coordinator.setupInitialLeadingConstraint()
        return coordinator
    }

    private func findButton(identifier: String, in root: NSView) -> NSButton? {
        if let button = root as? NSButton, button.accessibilityIdentifier() == identifier {
            return button
        }
        for subview in root.subviews {
            if let found = findButton(identifier: identifier, in: subview) {
                return found
            }
        }
        return nil
    }

    func testReparentingPreservesSameViewObjectsUnsavedTextAndReviewDraft() throws {
        let file = try writeTempFile("notes.txt", contents: "initial")
        let coordinator = makeCoordinator(sessionFirst: true)
        let workbench = try XCTUnwrap(coordinator.workbench)

        coordinator.switchToTab(tabID: "tab-A")
        coordinator.openFileTab(path: file.path)
        let filesWrapper = try XCTUnwrap(coordinator.filesContentViewForTesting)
        let editor = try XCTUnwrap(coordinator.fileEditorViewForTesting)
        editor.debugSetText("unsaved edit")

        coordinator.toggleReviewChanges(tabID: "tab-A", cwd: tempDir.path)
        let reviewHost = try XCTUnwrap(coordinator.reviewViewForTesting(tabID: "tab-A"))
        let draft = coordinator.reviewDraft(forTabID: "tab-A", cwd: tempDir.path)
        draft.notes = [ReviewNote(path: "notes.txt", kind: .unstaged, line: 1, text: "+initial", body: "Keep me")]

        // Pull out Files -> exact same view objects, terminal still visible.
        workbench.pullOut(.files)
        XCTAssertTrue(coordinator.filesContentViewForTesting === filesWrapper)
        XCTAssertTrue(coordinator.fileEditorViewForTesting === editor)
        XCTAssertTrue(coordinator.reviewViewForTesting(tabID: "tab-A") === reviewHost)
        XCTAssertEqual(editor.loadedText, "unsaved edit")
        XCTAssertTrue(editor.isDirty)
        XCTAssertFalse(terminalHost.isHidden)

        // Full size Files -> terminal hidden (not removed), exact same views.
        workbench.toggleFull(.files)
        XCTAssertTrue(terminalHost.isHidden)
        XCTAssertNotNil(terminalHost.superview)
        XCTAssertTrue(coordinator.fileEditorViewForTesting === editor)
        XCTAssertEqual(editor.loadedText, "unsaved edit")

        // Restore -> terminal shown again, exact same placement (Files in column, Changes in side).
        workbench.toggleFull(.files)
        XCTAssertFalse(terminalHost.isHidden)
        XCTAssertEqual(workbench.currentState.placement(of: .files), .column)
        XCTAssertEqual(workbench.currentState.placement(of: .changes), .side)
        XCTAssertTrue(coordinator.fileEditorViewForTesting === editor)
        XCTAssertTrue(coordinator.reviewViewForTesting(tabID: "tab-A") === reviewHost)

        // Put back -> Files returns to side panel, unsaved edit & review note intact.
        workbench.putBack(.files)
        XCTAssertEqual(workbench.currentState.placement(of: .files), .side)
        XCTAssertEqual(editor.loadedText, "unsaved edit")
        XCTAssertEqual(draft.notes.map(\.body), ["Keep me"])

        // Switch to tab B (empty) and back to tab A -> exact same views & placement restored.
        coordinator.switchToTab(tabID: "tab-B")
        XCTAssertFalse(coordinator.isFileEditorVisible)
        XCTAssertFalse(workbench.isSectionOpen(.changes))

        coordinator.switchToTab(tabID: "tab-A")
        XCTAssertTrue(coordinator.filesContentViewForTesting === filesWrapper)
        XCTAssertTrue(coordinator.fileEditorViewForTesting === editor)
        XCTAssertTrue(coordinator.reviewViewForTesting(tabID: "tab-A") === reviewHost)
        XCTAssertEqual(editor.loadedText, "unsaved edit")
        XCTAssertEqual(draft.notes.map(\.body), ["Keep me"])
    }

    func testPerTabPlacementAndPrune() throws {
        let fileA = try writeTempFile("a.txt", contents: "A")
        let fileB = try writeTempFile("b.txt", contents: "B")
        let coordinator = makeCoordinator(sessionFirst: true)
        let workbench = try XCTUnwrap(coordinator.workbench)

        coordinator.switchToTab(tabID: "tab-A")
        coordinator.openFileTab(path: fileA.path)
        coordinator.toggleReviewChanges(tabID: "tab-A", cwd: tempDir.path)
        workbench.pullOut(.files)

        coordinator.switchToTab(tabID: "tab-B")
        coordinator.openFileTab(path: fileB.path)
        XCTAssertEqual(workbench.currentState.placement(of: .files), .side)
        XCTAssertFalse(workbench.isSectionOpen(.changes))

        coordinator.switchToTab(tabID: "tab-A")
        XCTAssertEqual(workbench.currentState.placement(of: .files), .column)
        XCTAssertEqual(workbench.currentState.placement(of: .changes), .side)

        coordinator.pruneFileTabManagers(keepingTabIDs: ["tab-B"])
        XCTAssertNil(coordinator.reviewViewForTesting(tabID: "tab-A"))
        XCTAssertTrue(workbench.state(forTabID: "tab-A").openSections.isEmpty)
        XCTAssertEqual(workbench.state(forTabID: "tab-B").openSections, [.files])
    }

    func testClosingDirtyFilesSectionRespectsSaveDiscardCancelRule() throws {
        let file = try writeTempFile("dirty.txt", contents: "original")
        let coordinator = makeCoordinator(sessionFirst: true)
        let workbench = try XCTUnwrap(coordinator.workbench)
        var prompts = 0
        var choice: FilePreviewCoordinator.DirtyCloseChoice = .cancel
        coordinator.confirmCloseDirtyTab = { _ in
            prompts += 1
            return choice
        }

        coordinator.switchToTab(tabID: "tab-A")
        coordinator.openFileTab(path: file.path)
        let editor = try XCTUnwrap(coordinator.fileEditorViewForTesting)
        editor.debugSetText("modified")

        // Cancel keeps section open.
        workbench.onRequestCloseSection?(.files)
        XCTAssertEqual(prompts, 1)
        XCTAssertTrue(workbench.isSectionOpen(.files))
        XCTAssertTrue(editor.isDirty)

        // Discard resolves dirty state; second close removes the section.
        choice = .discard
        workbench.onRequestCloseSection?(.files)
        XCTAssertEqual(prompts, 2)
        XCTAssertTrue(workbench.isSectionOpen(.files))
        XCTAssertFalse(editor.isDirty)

        workbench.onRequestCloseSection?(.files)
        XCTAssertEqual(prompts, 2)
        XCTAssertFalse(workbench.isSectionOpen(.files))
        XCTAssertFalse(coordinator.isFileEditorVisible)
    }

    func testNarrowContainerCollapsesSidePanelToSlimStrip() throws {
        let file = try writeTempFile("narrow.txt", contents: "hi")
        let coordinator = makeCoordinator(sessionFirst: true)
        let workbench = try XCTUnwrap(coordinator.workbench)

        coordinator.switchToTab(tabID: "tab-A")
        coordinator.openFileTab(path: file.path)
        coordinator.toggleReviewChanges(tabID: "tab-A", cwd: tempDir.path)

        containerView.setFrameSize(NSSize(width: 480, height: 800))
        coordinator.containerDidLayout()

        XCTAssertTrue(try XCTUnwrap(workbench.sidePanelViewForTesting).isHidden)
        let strip = try XCTUnwrap(workbench.collapsedStripViewForTesting)
        XCTAssertFalse(strip.isHidden)
        XCTAssertNotNil(findButton(identifier: "side_panel_strip_files", in: strip))
        XCTAssertNotNil(findButton(identifier: "side_panel_strip_changes", in: strip))
    }

    func testHeaderButtonsExposeExpectedIdentifiersLabelsAndTooltips() throws {
        let file = try writeTempFile("ids.txt", contents: "ok")
        let coordinator = makeCoordinator(sessionFirst: true)
        let workbench = try XCTUnwrap(coordinator.workbench)

        coordinator.switchToTab(tabID: "tab-A")
        coordinator.openFileTab(path: file.path)
        let sidePanel = try XCTUnwrap(workbench.sidePanelViewForTesting)

        let pullOut = try XCTUnwrap(findButton(identifier: "side_panel_pull_out_files", in: sidePanel))
        let full = try XCTUnwrap(findButton(identifier: "side_panel_full_files", in: sidePanel))
        let hide = try XCTUnwrap(findButton(identifier: "side_panel_hide", in: sidePanel))
        let xs = [pullOut, full, hide].map { $0.convert($0.bounds, to: sidePanel).minX }
        XCTAssertEqual(xs, xs.sorted(), "pull out, resize, then put away at the right edge")
        XCTAssertNotNil(pullOut.toolTip)
        XCTAssertNotNil(pullOut.accessibilityLabel())
        XCTAssertNotNil(full.toolTip)
        XCTAssertNotNil(full.accessibilityLabel())
        XCTAssertNotNil(hide.toolTip)
        XCTAssertNotNil(hide.accessibilityLabel())

        workbench.pullOut(.files)
        let column = try XCTUnwrap(workbench.columnContainerViewForTesting(for: .files))
        XCTAssertNotNil(findButton(identifier: "side_panel_put_back_files", in: column))

        workbench.toggleFull(.files)
        let fullContainer = try XCTUnwrap(workbench.fullContainerViewForTesting)
        XCTAssertNotNil(findButton(identifier: "side_panel_restore_files", in: fullContainer))
    }

    func testBrowserHeaderUsesPaneTooltipAndNeverCreatesWorkbenchColumn() throws {
        let coordinator = makeCoordinator(sessionFirst: true)
        let workbench = try XCTUnwrap(coordinator.workbench)
        var pullOutCalled = false
        var closeCalled = false
        workbench.onRequestPullOutBrowser = { pullOutCalled = true }
        workbench.onRequestCloseBrowser = { closeCalled = true }

        coordinator.switchToTab(tabID: "tab-A")
        workbench.open(.browser, select: true)
        let sidePanel = try XCTUnwrap(workbench.sidePanelViewForTesting)

        let pullOut = try XCTUnwrap(findButton(identifier: "side_panel_pull_out_browser", in: sidePanel))
        let full = try XCTUnwrap(findButton(identifier: "side_panel_full_browser", in: sidePanel))
        let tab = try XCTUnwrap(findButton(identifier: "side_panel_tab_browser", in: sidePanel))
        let close = try XCTUnwrap(tab.menu?.items.first)
        XCTAssertTrue(close.isEnabled)
        XCTAssertEqual(pullOut.toolTip, "Pull out as pane")
        XCTAssertNotNil(full.toolTip)
        XCTAssertEqual(close.title, "Close Browser")

        workbench.pullOut(.browser)
        XCTAssertTrue(pullOutCalled)
        XCTAssertNil(workbench.columnContainerViewForTesting(for: .browser))

        tab.menu?.performActionForItem(at: 0)
        XCTAssertTrue(closeCalled)
    }

    func testAutoShowReviewDoesNotCoverDirtyFileOrTakeFocus() throws {
        let file = try writeTempFile("editing.txt", contents: "original")
        let coordinator = makeCoordinator(sessionFirst: true)
        let workbench = try XCTUnwrap(coordinator.workbench)

        coordinator.switchToTab(tabID: "tab-A")
        coordinator.openFileTab(path: file.path)
        let editor = try XCTUnwrap(coordinator.fileEditorViewForTesting)
        editor.debugSetText("work in progress")

        coordinator.debugAutoShowReviewChanges(tabID: "tab-A", cwd: tempDir.path)

        XCTAssertTrue(workbench.isSectionOpen(.changes))
        XCTAssertEqual(workbench.currentState.effectiveSelectedSideSection, .files)
        XCTAssertTrue(workbench.isSectionVisible(.files))
        XCTAssertFalse(workbench.isSectionVisible(.changes))
    }

    func testSessionFirstOffUsesLegacyLeftPanel() throws {
        let file = try writeTempFile("legacy.txt", contents: "legacy")
        let coordinator = makeCoordinator(sessionFirst: false)
        XCTAssertNil(coordinator.workbench)
        XCTAssertNotNil(coordinator.terminalHostLeading)

        coordinator.switchToTab(tabID: "tab-A")
        coordinator.openFileTab(path: file.path)
        containerView.layoutSubtreeIfNeeded()
        XCTAssertTrue(coordinator.isFileEditorVisible)
        XCTAssertNotNil(coordinator.terminalHostLeading)
        XCTAssertNotEqual(coordinator.terminalHostLeading?.firstAttribute, .notAnAttribute)
        // Legacy panel sits on the left so terminal host starts past x == 0.
        XCTAssertGreaterThan(terminalHost.frame.minX, 0)
    }
}
