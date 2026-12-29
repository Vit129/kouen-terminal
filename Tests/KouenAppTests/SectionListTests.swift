import AppKit
import XCTest
@testable import KouenApp

@MainActor
final class SectionListTests: XCTestCase {
    func testListColumnNeedsAWideEnoughSection() {
        XCTAssertNil(SectionListColumn.width(inSection: 439))
        XCTAssertEqual(SectionListColumn.width(inSection: 440), 154)
        XCTAssertEqual(SectionListColumn.width(inSection: 2000), 220)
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
        state.toggleSideHidden()
        let size = CGSize(width: 1200, height: 800)
        let hidden = WorkbenchLayoutEngine.layout(state: state, in: size)
        XCTAssertNil(hidden.sidePanelFrame)
        XCTAssertNil(hidden.collapsedSideStripFrame)
        XCTAssertEqual(state.sideSections, [.changes, .files])

        state.close(.files)
        XCTAssertTrue(state.isSideHidden, "closing a section must not bring the panel back")
        state.toggleSideHidden()
        XCTAssertEqual(WorkbenchLayoutEngine.layout(state: state, in: size).visibleSideSection, .changes)

        state.toggleSideHidden()
        state.open(.files)
        XCTAssertEqual(WorkbenchLayoutEngine.layout(state: state, in: size).visibleSideSection, .files)
        state.toggleSideHidden()
        state.close(.files)
        state.close(.changes)
        XCTAssertFalse(state.isSideHidden, "an empty panel starts visible next time")
    }

    func testClosingTheLastFileKeepsTheTreeOnScreen() throws {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        let (terminal, divider) = (NSView(), NSView())
        container.addSubview(terminal)
        container.addSubview(divider)
        let files = FilePreviewCoordinator(
            containerView: container, terminalHost: terminal, tabBarDivider: divider, sessionFirstLayout: true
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

        let hide = try XCTUnwrap(buttons(in: container).first { $0.accessibilityIdentifier() == "side_panel_hide" })
        hide.performClick(nil)
        XCTAssertFalse(workbench.isSectionVisible(.files))
        workbench.toggleSidePanel()
        XCTAssertTrue(workbench.isSectionVisible(.files))

        workbench.toggleFull(.files)
        workbench.hideSidePanel()
        XCTAssertNil(workbench.currentState.fullSection, "hiding from full size shows the terminals")
        XCTAssertFalse(workbench.isSectionVisible(.files))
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
        XCTAssertEqual(ids, ["changes", "checks", "files", "browser"].map { "side_panel_tab_" + $0 })
        XCTAssertEqual(WorkbenchSection.allCases.map(\.title), ["Changes", "Checks", "Files", "Browser"])

        workbench.activateTab(.checks)
        XCTAssertEqual(requested, [.checks])
        workbench.open(.files)
        workbench.activateTab(.changes)
        XCTAssertEqual(workbench.currentState.effectiveSelectedSideSection, .changes)
        workbench.pullOut(.files)
        workbench.activateTab(.files)
        XCTAssertEqual(workbench.currentState.placement(of: .files), .side, "the tab of a pulled-out section brings it back")
        XCTAssertEqual(requested, [.checks])
    }

    private func buttons(in view: NSView) -> [NSButton] {
        view.subviews.flatMap { [$0 as? NSButton].compactMap { $0 } + buttons(in: $0) }
    }
}
