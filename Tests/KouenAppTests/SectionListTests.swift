import AppKit
import XCTest
@testable import KouenApp

@MainActor
final class SectionListTests: XCTestCase {
    func testListColumnNeedsAWideEnoughSection() {
        XCTAssertNil(SectionListColumn.width(inSection: 439))
        XCTAssertEqual(SectionListColumn.width(inSection: 440), 154)
        XCTAssertEqual(SectionListColumn.width(inSection: 2000), 220)
        // The user drags the edge to see the page as on a phone, a tablet or a desktop.
        XCTAssertEqual(SectionListColumn.width(inSection: 1150, dragged: 382), 382)
        XCTAssertEqual(SectionListColumn.width(inSection: 1150, dragged: 1100), 830)
        XCTAssertEqual(SectionListColumn.width(inSection: 1150, dragged: -20), 120)
        XCTAssertNil(SectionListColumn.width(inSection: 439, dragged: 200))
    }

    func testBrowserAddressKeepsHostAndEndOfPath() {
        func short(_ url: String) -> String { BrowserTabItem.shortAddress(URL(string: url)) }
        XCTAssertEqual(short("http://localhost:4321/install"), "localhost:4321/install")
        XCTAssertEqual(short("https://github.com/o/r/pull/42?a=1"), "github.com/.../pull/42")
        XCTAssertEqual(short("https://www.google.com/"), "google.com")
        XCTAssertEqual(short("file:///tmp/a/page.html"), "page.html")
        XCTAssertEqual(short("about:blank"), "")
        XCTAssertEqual(BrowserTabItem.shortAddress(nil), "")
    }

    func testFileTreeSitsBesideTheEditorOrAboveItWhenNarrow() {
        let (tree, bar, editor) = (NSView(), NSView(), NSView())
        let section = FilesSectionView(tree: tree)
        section.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        for view in [bar, editor] {
            view.translatesAutoresizingMaskIntoConstraints = false
            section.addSubview(view)
        }
        NSLayoutConstraint.activate([
            bar.heightAnchor.constraint(equalToConstant: 34),
            editor.topAnchor.constraint(equalTo: bar.bottomAnchor),
            editor.trailingAnchor.constraint(equalTo: section.trailingAnchor),
            editor.bottomAnchor.constraint(equalTo: section.bottomAnchor),
        ])
        section.arrange(tabBar: bar, editor: editor)
        section.layoutSubtreeIfNeeded()
        XCTAssertEqual(tree.convert(tree.bounds, to: section), NSRect(x: 0, y: 0, width: 220, height: 600))
        XCTAssertEqual(editor.frame, NSRect(x: 221, y: 0, width: 579, height: 566))

        section.setFrameSize(NSSize(width: 400, height: 600))
        section.layoutSubtreeIfNeeded()
        XCTAssertEqual(tree.convert(tree.bounds, to: section), NSRect(x: 0, y: 360, width: 400, height: 240))
        XCTAssertEqual(editor.frame, NSRect(x: 0, y: 0, width: 400, height: 325))

        section.showsEditor = false
        XCTAssertTrue(editor.isHidden && bar.isHidden)
        XCTAssertFalse(tree.isHiddenOrHasHiddenAncestor)
    }

    func testHidingThePanelKeepsItsSectionsAndOpeningOneShowsItAgain() {
        var state = SessionWorkbenchState()
        state.open(.changes)
        state.open(.files)
        state.hide()
        let size = CGSize(width: 1200, height: 800)
        let hidden = WorkbenchLayoutEngine.layout(state: state, in: size)
        XCTAssertNil(hidden.sidePanelFrame)
        XCTAssertNil(hidden.collapsedStripFrame)
        XCTAssertEqual(state.openSections, [.changes, .files])

        state.close(.files)
        XCTAssertTrue(state.isHidden, "closing a section must not bring the panel back")
        state.show()
        XCTAssertEqual(state.visibleSection, .changes)

        state.hide()
        state.open(.files)
        XCTAssertEqual(state.visibleSection, .files)
        state.hide()
        state.close(.files)
        state.close(.changes)
        XCTAssertFalse(state.isHidden, "an empty panel starts visible next time")
    }

    func testClosingTheLastFileKeepsTheTreeOnScreen() throws {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        let (terminal, divider) = (NSView(), NSView())
        container.addSubview(terminal)
        container.addSubview(divider)
        let files = FilePreviewCoordinator(
            containerView: container, terminalHost: terminal, tabBarDivider: divider
        )
        files.setupInitialLeadingConstraint()
        let tree = NSView()
        files.fileTreeView = tree
        files.switchToTab(tabID: "t")
        files.openFilesSection()
        let workbench = try XCTUnwrap(files.workbench)
        XCTAssertTrue(workbench.isSectionVisible(.files))

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).txt")
        try Data("a".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        files.openFileTab(path: url.path)
        let section = try XCTUnwrap(files.filesContentViewForTesting as? FilesSectionView)
        XCTAssertTrue(section.showsEditor)
        files.closeFileTab(id: try XCTUnwrap(files.fileTabManager.activeFileTabID))
        XCTAssertFalse(section.showsEditor)
        XCTAssertTrue(workbench.isSectionVisible(.files))
        XCTAssertFalse(tree.isHiddenOrHasHiddenAncestor)

        workbench.toggleSidePanel()
        XCTAssertFalse(workbench.isSectionVisible(.files))
        workbench.toggleSidePanel()
        XCTAssertTrue(workbench.isSectionVisible(.files))

        workbench.setFull(true)
        workbench.toggleSidePanel()
        XCTAssertFalse(workbench.currentState.isFull, "hiding from full size shows the terminals")
        XCTAssertFalse(workbench.isSectionVisible(.files))
    }

    /// The files of the last launch come back before the window hands over the tree.
    func testTreeArrivingAfterRestoredFilesIsShownWithThem() throws {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        let (terminal, divider) = (NSView(), NSView())
        container.addSubview(terminal)
        container.addSubview(divider)
        let files = FilePreviewCoordinator(
            containerView: container, terminalHost: terminal, tabBarDivider: divider
        )
        files.setupInitialLeadingConstraint()
        files.switchToTab(tabID: "t")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).txt")
        try Data("a".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        files.openFileTab(path: url.path)

        let tree = NSView()
        files.fileTreeView = tree
        let section = try XCTUnwrap(files.filesContentViewForTesting as? FilesSectionView)
        XCTAssertTrue(tree.isDescendant(of: container) && !tree.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(section.showsEditor)
        XCTAssertEqual(files.currentFilePath, url.path)

        files.switchToTab(tabID: "other")
        files.openFilesSection()
        XCTAssertFalse(section.showsEditor, "a file of another session must not stay on screen")
    }

    /// At launch the window does not exist yet when the tree arrives, and closing a Quick Look view
    /// outside a window aborts the app on every launch.
    func testTreeArrivingAfterARestoredQuickLookFileDoesNotAbort() throws {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        let (terminal, divider) = (NSView(), NSView())
        container.addSubview(terminal)
        container.addSubview(divider)
        let files = FilePreviewCoordinator(
            containerView: container, terminalHost: terminal, tabBarDivider: divider
        )
        files.setupInitialLeadingConstraint()
        files.switchToTab(tabID: "t")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).pdf")
        try Data("%PDF-1.4".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        files.openFileTab(path: url.path)
        XCTAssertNil(container.window)

        files.fileTreeView = NSView()
        XCTAssertTrue(files.filesContentViewForTesting is FilesSectionView)
        XCTAssertEqual(files.currentFilePath, url.path)
    }

    func testPanelAlwaysShowsAllTabsAndAsksToOpenAClosedOne() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        let (terminal, divider) = (NSView(), NSView())
        container.addSubview(terminal)
        container.addSubview(divider)
        let workbench = WorkbenchLayoutController(containerView: container, terminalHost: terminal, topAnchorView: divider)
        workbench.setupTerminalConstraints()
        workbench.switchToTab(tabID: "t")
        workbench.open(.changes)
        var requested: [WorkbenchSection] = []
        workbench.onRequestOpenSection = { requested.append($0) }

        let ids = buttons(in: container).map { $0.accessibilityIdentifier() }.filter { $0.hasPrefix("side_panel_tab_") }
        XCTAssertEqual(ids, ["files", "changes", "checks", "browser", "automations"].map { "side_panel_tab_" + $0 })
        XCTAssertEqual(WorkbenchSection.allCases.map(\.title), ["Files", "Changes", "Checks", "Browser", "Automations"])

        workbench.activateTab(.checks)
        XCTAssertEqual(requested, [.checks])
        workbench.open(.files)
        workbench.activateTab(.changes)
        XCTAssertEqual(workbench.currentState.visibleSection, .changes)
        XCTAssertEqual(requested, [.checks])
    }

    func testTabsDropTheirCountsAndThenTheirTitles() {
        func style(_ width: CGFloat) -> SidePanelTabStyle {
            .fitting(width: width, titles: [40, 60], titlesWithCounts: [50, 70])
        }
        XCTAssertEqual(style(120), .titlesWithCounts)
        XCTAssertEqual(style(119), .titles)
        XCTAssertEqual(style(100), .titles)
        XCTAssertEqual(style(99), .icons)
        XCTAssertEqual(WorkbenchSection.changes.title(count: 3), "Changes 3")
        XCTAssertEqual(WorkbenchSection.changes.title(count: nil), "Changes")
        for section in WorkbenchSection.allCases {
            XCTAssertNotNil(NSImage(systemSymbolName: section.symbol, accessibilityDescription: nil), section.symbol)
        }
    }

    func testEveryTabFitsTheNarrowestPanel() throws {
        for width in [WorkbenchLayoutEngine.minSidePanelWidth, 320, 480, 900] {
            let header = SidePanelHeaderView(frame: NSRect(x: 0, y: 0, width: width, height: 32))
            header.translatesAutoresizingMaskIntoConstraints = true
            header.configure(selected: .files, isFull: false, open: [.files], counts: [.changes: 12, .checks: 3])
            header.layoutSubtreeIfNeeded()
            let frames = buttons(in: header).map { $0.convert($0.bounds, to: header) }
            XCTAssertEqual(frames.count, WorkbenchSection.allCases.count + 1)
            for (left, right) in zip(frames, frames.dropFirst()) {
                XCTAssertLessThanOrEqual(left.maxX, right.minX, "\(width)")
            }
            for button in buttons(in: header) {
                XCTAssertGreaterThanOrEqual(button.frame.width, min(button.intrinsicContentSize.width, 22), "\(width)")
            }
            XCTAssertLessThanOrEqual(try XCTUnwrap(frames.last).maxX, width)
        }
    }

    func testAutomationsOpenWithoutASessionAndStaysAliveBehindAnotherSection() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        let (terminal, divider) = (NSView(), NSView())
        container.addSubview(terminal)
        container.addSubview(divider)
        let workbench = WorkbenchLayoutController(containerView: container, terminalHost: terminal, topAnchorView: divider)
        workbench.setupTerminalConstraints()
        let (automations, files) = (NSView(), NSView())
        workbench.setContentView(automations, for: .automations)
        workbench.setContentView(files, for: .files)
        var shown: [WorkbenchSection?] = []
        workbench.onShownSectionChanged = { shown.append($0) }

        workbench.open(.automations)
        XCTAssertFalse(automations.isHiddenOrHasHiddenAncestor)
        let slot = automations.superview

        workbench.switchToTab(tabID: "t")
        XCTAssertTrue(workbench.isSectionVisible(.automations), "the panel stays when a session is chosen")
        workbench.open(.files)
        XCTAssertTrue(automations.isHidden)
        XCTAssertTrue(automations.superview === slot, "it keeps running while another section shows")
        XCTAssertFalse(files.isHiddenOrHasHiddenAncestor)
        workbench.open(.automations)
        XCTAssertFalse(automations.isHiddenOrHasHiddenAncestor)
        XCTAssertNil(files.superview)
        XCTAssertEqual(shown, [.automations, .files, .automations])
    }

    private func buttons(in view: NSView) -> [NSButton] {
        view.subviews.flatMap { [$0 as? NSButton].compactMap { $0 } + buttons(in: $0) }
    }
}
