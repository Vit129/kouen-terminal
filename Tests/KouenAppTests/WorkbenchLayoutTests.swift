import AppKit
import CoreGraphics
import XCTest
@testable import KouenApp

final class WorkbenchLayoutTests: XCTestCase {
    private let wideSize = CGSize(width: 1200, height: 800)

    func testOpenShowsSidePanelAtRightAtFortyPercentWidth() {
        var state = SessionWorkbenchState()
        state.open(.files)

        let plan = WorkbenchLayoutEngine.layout(state: state, in: wideSize)
        XCTAssertFalse(plan.terminalHidden)
        XCTAssertNil(plan.collapsedStripFrame)

        let side = try! XCTUnwrap(plan.sidePanelFrame)
        XCTAssertEqual(side.width, 480, accuracy: 0.5)
        XCTAssertEqual(plan.terminalFrame.minX, 0, accuracy: 0.5)
        XCTAssertGreaterThan(side.minX, plan.terminalFrame.maxX - 0.1)
        XCTAssertEqual(side.maxX, wideSize.width, accuracy: 0.5)
        XCTAssertEqual(state.visibleSection, .files)
    }

    func testSidePanelResizingClampsToMinimumTerminalAndPanelWidths() {
        var state = SessionWorkbenchState()
        state.open(.files)

        // Attempt to make side panel way too wide — terminal must stay >= 320.
        state.resize(toWidth: 1100, availableWidth: 1000)
        let widePlan = WorkbenchLayoutEngine.layout(state: state, in: CGSize(width: 1000, height: 600))
        XCTAssertGreaterThanOrEqual(widePlan.terminalFrame.width, WorkbenchLayoutEngine.minTerminalWidth)

        // Attempt to make side panel way too narrow — panel stays >= 200.
        state.resize(toWidth: 50, availableWidth: 1000)
        let narrowPlan = WorkbenchLayoutEngine.layout(state: state, in: CGSize(width: 1000, height: 600))
        XCTAssertGreaterThanOrEqual(narrowPlan.sidePanelFrame?.width ?? 0, WorkbenchLayoutEngine.minSidePanelWidth)
    }

    func testBothSideSectionsOpenAndSelectWithoutCovering() {
        var state = SessionWorkbenchState()
        state.open(.files, select: true)
        XCTAssertEqual(state.visibleSection, .files)

        // Review opening by itself adds its tab without covering Files.
        state.open(.changes, select: false)
        XCTAssertEqual(state.openSections, [.files, .changes])
        XCTAssertEqual(state.visibleSection, .files)

        // Explicitly selecting Changes switches the visible side section.
        state.open(.changes)
        XCTAssertEqual(state.visibleSection, .changes)

        // Re-opening Files selects Files again.
        state.open(.files, select: true)
        XCTAssertEqual(state.visibleSection, .files)
    }

    func testFullSizeCoversTheTerminalsAndSwitchingSectionsKeepsTheSize() {
        var state = SessionWorkbenchState()
        state.setFull(true)
        XCTAssertFalse(state.isFull, "there is nothing to show at full size")

        state.open(.files)
        state.open(.changes)
        state.setFull(true)
        let full = WorkbenchLayoutEngine.layout(state: state, in: wideSize)
        XCTAssertTrue(full.terminalHidden)
        XCTAssertEqual(full.terminalFrame, CGRect(origin: .zero, size: wideSize))
        XCTAssertEqual(full.sidePanelFrame, CGRect(origin: .zero, size: wideSize))
        XCTAssertNil(full.dividerFrame)

        state.open(.files)
        XCTAssertTrue(state.isFull)
        XCTAssertEqual(state.visibleSection, .files)
        state.open(.browser, select: false)
        XCTAssertEqual(state.visibleSection, .files, "a background open must not replace what is being read")

        state.close(.files)
        XCTAssertTrue(state.isFull)
        XCTAssertEqual(state.visibleSection, .changes)

        state.setFull(false)
        let restored = WorkbenchLayoutEngine.layout(state: state, in: wideSize)
        XCTAssertFalse(restored.terminalHidden)
        XCTAssertEqual(restored.sidePanelFrame?.width ?? 0, 480, accuracy: 0.5)
    }

    func testHidingThePanelShowsTheTerminalsAndKeepsItsSections() {
        var state = SessionWorkbenchState()
        state.hide()
        state.open(.browser, select: false)
        XCTAssertNil(state.visibleSection, "a background open does not bring back a panel that was put away")
        state.close(.browser)

        state.open(.files)
        state.open(.changes)
        state.setFull(true)
        state.hide()
        XCTAssertNil(state.visibleSection)
        XCTAssertFalse(state.isFull)
        XCTAssertFalse(WorkbenchLayoutEngine.layout(state: state, in: wideSize).terminalHidden)
        state.close(.changes)
        XCTAssertNil(state.visibleSection, "closing one must not bring the panel back")

        state.show()
        XCTAssertEqual(state.visibleSection, .files)
        state.hide()
        state.open(.browser)
        XCTAssertEqual(state.visibleSection, .browser)

        state.setFull(true)
        state.close(.browser)
        state.close(.browser)
        state.close(.files)
        XCTAssertFalse(state.isFull)
    }

    func testNarrowWindowGivesWayFromSidePanelFirstAndShowsReachableStrip() {
        var state = SessionWorkbenchState()
        state.open(.files)
        state.open(.changes)

        // Slightly narrow: side panel shrinks before terminals drop below 320.
        let tight = WorkbenchLayoutEngine.layout(state: state, in: CGSize(width: 560, height: 600))
        XCTAssertGreaterThanOrEqual(tight.terminalFrame.width, WorkbenchLayoutEngine.minTerminalWidth)
        XCTAssertNotNil(tight.sidePanelFrame)
        XCTAssertNil(tight.collapsedStripFrame)

        // Too narrow for side panel at minSidePanelWidth + terminal at minTerminalWidth.
        let collapsed = WorkbenchLayoutEngine.layout(state: state, in: CGSize(width: 480, height: 600))
        XCTAssertNil(collapsed.sidePanelFrame)
        let strip = try! XCTUnwrap(collapsed.collapsedStripFrame)
        XCTAssertEqual(strip.maxX, 480, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(collapsed.terminalFrame.width, WorkbenchLayoutEngine.minTerminalWidth)

        // Window itself smaller than 320 pt: terminal gets positive usable width without negative frames.
        let tiny = WorkbenchLayoutEngine.layout(state: state, in: CGSize(width: 260, height: 600))
        XCTAssertNil(tiny.sidePanelFrame)
        XCTAssertNotNil(tiny.collapsedStripFrame)
        XCTAssertGreaterThan(tiny.terminalFrame.width, 0)
    }

    func testClosingLastSectionReturnsAllWidthToTerminals() {
        var state = SessionWorkbenchState()
        state.open(.files)
        state.close(.files)

        let plan = WorkbenchLayoutEngine.layout(state: state, in: wideSize)
        XCTAssertFalse(plan.terminalHidden)
        XCTAssertEqual(plan.terminalFrame, CGRect(origin: .zero, size: wideSize))
        XCTAssertNil(plan.sidePanelFrame)
        XCTAssertNil(plan.collapsedStripFrame)
        XCTAssertNil(plan.dividerFrame)
    }

    @MainActor
    func testFullSizeKeepsTheTerminalWidthSoTheShellIsNotResized() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 1400, height: 800))
        let top = NSView(), terminal = NSView()
        for view in [top, terminal] {
            view.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(view)
        }
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: container.topAnchor),
            top.heightAnchor.constraint(equalToConstant: 1),
            terminal.topAnchor.constraint(equalTo: top.bottomAnchor),
            terminal.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        let controller = WorkbenchLayoutController(containerView: container, terminalHost: terminal, topAnchorView: top)
        controller.setupTerminalConstraints()
        controller.switchToTab(tabID: "a")
        controller.open(.changes)
        container.layoutSubtreeIfNeeded()
        let width = terminal.frame.width
        XCTAssertLessThan(width, 1000)

        controller.setFull(true)
        container.layoutSubtreeIfNeeded()
        XCTAssertTrue(terminal.isHidden)
        XCTAssertEqual(terminal.frame.width, width)
    }

    @MainActor
    func testNewSessionIsVisibleWhileAnotherSessionKeepsItsFullSizeSection() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 1400, height: 800))
        let top = NSView(), terminal = NSView()
        [top, terminal].forEach(container.addSubview)
        let controller = WorkbenchLayoutController(containerView: container, terminalHost: terminal, topAnchorView: top)
        controller.setupTerminalConstraints()
        controller.pruneStates(keepingTabIDs: ["first"])
        controller.switchToTab(tabID: "first")
        controller.open(.files)
        controller.setFull(true)
        XCTAssertTrue(terminal.isHidden)

        controller.switchToTab(tabID: "new")
        XCTAssertFalse(terminal.isHidden)
        XCTAssertTrue(controller.currentState.openSections.isEmpty)

        controller.switchToTab(tabID: "first")
        XCTAssertTrue(controller.currentState.isFull)
        XCTAssertTrue(terminal.isHidden)
    }

    /// Every agent status change arrives as a snapshot, so a snapshot that moves nothing must not
    /// lay the window out again.
    @MainActor
    func testRepeatingTheSameStateDoesNotLayOutAgain() {
        let container = LayoutCountingView(frame: NSRect(x: 0, y: 0, width: 1400, height: 800))
        let top = NSView(), terminal = NSView(), content = NSView()
        [top, terminal].forEach(container.addSubview)
        let controller = WorkbenchLayoutController(containerView: container, terminalHost: terminal, topAnchorView: top)
        controller.setupTerminalConstraints()
        controller.switchToTab(tabID: "a")
        controller.setContentView(content, for: .files)
        controller.open(.files)
        let before = container.layoutCount

        controller.setContentView(nil, for: .browser)
        controller.close(.browser, inTabID: "a")
        controller.setContentView(content, for: .files)
        controller.open(.files)
        XCTAssertEqual(container.layoutCount, before)

        controller.close(.files)
        XCTAssertGreaterThan(container.layoutCount, before)
    }
}

private final class LayoutCountingView: NSView {
    private(set) var layoutCount = 0
    override func layout() {
        layoutCount += 1
        super.layout()
    }
}
