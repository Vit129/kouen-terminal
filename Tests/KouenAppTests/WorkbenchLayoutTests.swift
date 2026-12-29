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
        XCTAssertNil(plan.fullFrame)
        XCTAssertNil(plan.collapsedSideStripFrame)
        XCTAssertTrue(plan.columns.isEmpty)

        let side = try! XCTUnwrap(plan.sidePanelFrame)
        XCTAssertEqual(side.width, 480, accuracy: 0.5)
        XCTAssertEqual(plan.terminalFrame.minX, 0, accuracy: 0.5)
        XCTAssertGreaterThan(side.minX, plan.terminalFrame.maxX - 0.1)
        XCTAssertEqual(side.maxX, wideSize.width, accuracy: 0.5)
        XCTAssertEqual(plan.visibleSideSection, .files)
    }

    func testSidePanelResizingClampsToMinimumTerminalAndPanelWidths() {
        var state = SessionWorkbenchState()
        state.open(.files)

        // Attempt to make side panel way too wide — terminal must stay >= 320.
        state.resizeSidePanel(toWidth: 1100, availableWidth: 1000)
        let widePlan = WorkbenchLayoutEngine.layout(state: state, in: CGSize(width: 1000, height: 600))
        XCTAssertGreaterThanOrEqual(widePlan.terminalFrame.width, WorkbenchLayoutEngine.minTerminalWidth)

        // Attempt to make side panel way too narrow — panel stays >= 200.
        state.resizeSidePanel(toWidth: 50, availableWidth: 1000)
        let narrowPlan = WorkbenchLayoutEngine.layout(state: state, in: CGSize(width: 1000, height: 600))
        XCTAssertGreaterThanOrEqual(narrowPlan.sidePanelFrame?.width ?? 0, WorkbenchLayoutEngine.minSidePanelWidth)
    }

    func testBothSideSectionsOpenAndSelectWithoutCovering() {
        var state = SessionWorkbenchState()
        state.open(.files, select: true)
        XCTAssertEqual(state.effectiveSelectedSideSection, .files)

        // Review opening by itself adds its tab without covering Files.
        state.open(.changes, select: false)
        XCTAssertEqual(state.sideSections, [.files, .changes])
        XCTAssertEqual(state.effectiveSelectedSideSection, .files)

        // Explicitly selecting Changes switches the visible side section.
        state.selectSide(.changes)
        XCTAssertEqual(state.effectiveSelectedSideSection, .changes)

        // Re-opening Files selects Files again.
        state.open(.files, select: true)
        XCTAssertEqual(state.effectiveSelectedSideSection, .files)
    }

    func testPullOutTwoColumnsAndPutBackMaintainSinglePlacementAndOrder() {
        var state = SessionWorkbenchState()
        state.open(.files)
        state.open(.changes)
        state.open(.browser)

        // Pull out Files -> row order: terminals, Files column, side panel (Changes/Browser).
        state.pullOut(.files)
        XCTAssertEqual(state.placement(of: .files), .column)
        XCTAssertEqual(state.placement(of: .changes), .side)
        XCTAssertEqual(state.placement(of: .browser), .side)

        let oneColPlan = WorkbenchLayoutEngine.layout(state: state, in: CGSize(width: 1400, height: 800))
        XCTAssertEqual(oneColPlan.columns.map(\.section), [.files])
        let colFrame = oneColPlan.columns[0].frame
        XCTAssertEqual(colFrame.width, oneColPlan.terminalFrame.width, accuracy: 0.5)
        let sideFrame = try! XCTUnwrap(oneColPlan.sidePanelFrame)
        XCTAssertLessThan(oneColPlan.terminalFrame.maxX, colFrame.minX)
        XCTAssertLessThan(colFrame.maxX, sideFrame.minX)

        // Pull out Changes too -> two columns can be out at once.
        state.pullOut(.changes)
        XCTAssertEqual(state.columnSections, [.files, .changes])
        XCTAssertEqual(state.sideSections, [.browser])

        let twoColPlan = WorkbenchLayoutEngine.layout(state: state, in: CGSize(width: 1800, height: 800))
        XCTAssertEqual(twoColPlan.columns.map(\.section), [.files, .changes])
        XCTAssertEqual(twoColPlan.columns[0].frame.width, twoColPlan.terminalFrame.width, accuracy: 0.5)
        XCTAssertEqual(twoColPlan.columns[1].frame.width, twoColPlan.terminalFrame.width, accuracy: 0.5)

        // Every open section lives in exactly one place.
        let allPlaced = twoColPlan.columns.map(\.section) + state.sideSections + (state.fullSection.map { [$0] } ?? [])
        XCTAssertEqual(Set(allPlaced), Set(state.openSections))
        XCTAssertEqual(allPlaced.count, state.openSections.count)

        // Put back returns Files to side panel and selects it.
        state.putBack(.files)
        XCTAssertEqual(state.placement(of: .files), .side)
        XCTAssertEqual(state.effectiveSelectedSideSection, .files)
        XCTAssertEqual(state.columnSections, [.changes])
    }

    func testToggleFullCoversEverythingAndRestoresExactPreviousArrangement() {
        var state = SessionWorkbenchState()
        state.open(.files)
        state.open(.changes)
        state.selectSide(.files)
        state.pullOut(.files)
        state.open(.browser)
        state.selectSide(.changes)

        // Make Browser (unselected side section) full size.
        state.toggleFull(.browser)
        XCTAssertEqual(state.fullSection, .browser)
        let fullPlan = WorkbenchLayoutEngine.layout(state: state, in: wideSize)
        XCTAssertTrue(fullPlan.terminalHidden)
        XCTAssertEqual(fullPlan.terminalFrame, CGRect(origin: .zero, size: wideSize))
        XCTAssertEqual(fullPlan.fullFrame, CGRect(origin: .zero, size: wideSize))
        XCTAssertTrue(fullPlan.columns.isEmpty)
        XCTAssertNil(fullPlan.sidePanelFrame)

        // Restore brings back Files in column and Changes selected in side.
        state.toggleFull(.browser)
        XCTAssertNil(state.fullSection)
        XCTAssertEqual(state.placement(of: .files), .column)
        XCTAssertEqual(state.placement(of: .changes), .side)
        XCTAssertEqual(state.placement(of: .browser), .side)
        XCTAssertEqual(state.effectiveSelectedSideSection, .changes)

        // At most one section can be full at a time.
        state.toggleFull(.files)
        XCTAssertEqual(state.fullSection, .files)
        state.toggleFull(.changes)
        XCTAssertEqual(state.fullSection, .changes)
        XCTAssertEqual(state.placement(of: .files), .column)
        state.toggleFull(.changes)
        XCTAssertNil(state.fullSection)
        XCTAssertEqual(state.placement(of: .files), .column)
        XCTAssertEqual(state.placement(of: .changes), .side)
    }

    func testNarrowWindowGivesWayFromSidePanelFirstAndShowsReachableStrip() {
        var state = SessionWorkbenchState()
        state.open(.files)
        state.open(.changes)

        // Slightly narrow: side panel shrinks before terminals drop below 320.
        let tight = WorkbenchLayoutEngine.layout(state: state, in: CGSize(width: 560, height: 600))
        XCTAssertGreaterThanOrEqual(tight.terminalFrame.width, WorkbenchLayoutEngine.minTerminalWidth)
        XCTAssertNotNil(tight.sidePanelFrame)
        XCTAssertNil(tight.collapsedSideStripFrame)

        // Too narrow for side panel at minSidePanelWidth + terminal at minTerminalWidth.
        let collapsed = WorkbenchLayoutEngine.layout(state: state, in: CGSize(width: 480, height: 600))
        XCTAssertNil(collapsed.sidePanelFrame)
        let strip = try! XCTUnwrap(collapsed.collapsedSideStripFrame)
        XCTAssertEqual(strip.maxX, 480, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(collapsed.terminalFrame.width, WorkbenchLayoutEngine.minTerminalWidth)

        // Window itself smaller than 320 pt: terminal gets positive usable width without negative frames.
        let tiny = WorkbenchLayoutEngine.layout(state: state, in: CGSize(width: 260, height: 600))
        XCTAssertNil(tiny.sidePanelFrame)
        XCTAssertNotNil(tiny.collapsedSideStripFrame)
        XCTAssertGreaterThan(tiny.terminalFrame.width, 0)
    }

    func testClosingLastSectionReturnsAllWidthToTerminals() {
        var state = SessionWorkbenchState()
        state.open(.files)
        state.close(.files)

        let plan = WorkbenchLayoutEngine.layout(state: state, in: wideSize)
        XCTAssertFalse(plan.terminalHidden)
        XCTAssertEqual(plan.terminalFrame, CGRect(origin: .zero, size: wideSize))
        XCTAssertTrue(plan.columns.isEmpty)
        XCTAssertNil(plan.sidePanelFrame)
        XCTAssertNil(plan.collapsedSideStripFrame)
        XCTAssertTrue(plan.dividers.isEmpty)
    }

    func testOpeningAnotherSectionLeavesFullSizeSoItIsNotHiddenBehind() {
        var state = SessionWorkbenchState()
        state.open(.changes)
        state.pullOut(.changes)
        state.toggleFull(.changes)

        state.open(.files, select: false)
        XCTAssertEqual(state.fullSection, .changes, "a background open must not disturb full size")

        state.open(.files)
        XCTAssertNil(state.fullSection)
        XCTAssertEqual(state.placement(of: .changes), .column)
        XCTAssertEqual(state.effectiveSelectedSideSection, .files)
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

        controller.toggleFull(.changes)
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
        controller.switchToTab(tabID: "first")
        controller.open(.files)
        controller.toggleFull(.files)
        XCTAssertTrue(terminal.isHidden)

        controller.switchToTab(tabID: "new")
        XCTAssertFalse(terminal.isHidden)
        XCTAssertTrue(controller.currentState.openSections.isEmpty)

        controller.switchToTab(tabID: "first")
        XCTAssertEqual(controller.currentState.fullSection, .files)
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
