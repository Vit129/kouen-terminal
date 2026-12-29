import CoreGraphics
import Foundation

/// Sections that can live in the session-first side panel, a pulled-out column, or full size.
/// `browser` is reserved here so step 6 can plug in a view without changing layout rules.
/// The order is the order of the panel's tabs.
enum WorkbenchSection: String, CaseIterable, Hashable, Sendable {
    case changes
    case checks
    case files
    case browser

    var title: String {
        switch self {
        case .changes: return "Changes"
        case .checks: return "Checks"
        case .files: return "Files"
        case .browser: return "Browser"
        }
    }

    var identifierSegment: String { rawValue }
}

/// Exactly one placement holds for each open section at any time.
enum SectionPlacement: Equatable, Hashable, Sendable {
    case side
    case column
    case full
}

/// Per-terminal-tab layout state for the side panel and pulled-out columns.
struct SessionWorkbenchState: Equatable, Sendable {
    private(set) var openSections: [WorkbenchSection] = []
    private(set) var placements: [WorkbenchSection: SectionPlacement] = [:]
    private(set) var selectedSideSection: WorkbenchSection? {
        // Whatever picks a section wants it seen.
        didSet { if selectedSideSection != nil { isSideHidden = false } }
    }
    /// The panel is put away with its sections still open.
    private(set) var isSideHidden = false
    private(set) var sidePanelWidthFraction: Double = WorkbenchLayoutEngine.defaultSidePanelFraction
    private(set) var previousPlacementBeforeFull: [WorkbenchSection: SectionPlacement] = [:]
    private(set) var previousSelectedSideBeforeFull: WorkbenchSection?

    var sideSections: [WorkbenchSection] {
        openSections.filter { placements[$0] == .side }
    }

    var columnSections: [WorkbenchSection] {
        // Browser pulls out into the terminal split tree instead of becoming a workbench column.
        openSections.filter { $0 != .browser && placements[$0] == .column }
    }

    var fullSection: WorkbenchSection? {
        openSections.first { placements[$0] == .full }
    }

    var effectiveSelectedSideSection: WorkbenchSection? {
        if let selectedSideSection,
           openSections.contains(selectedSideSection),
           placements[selectedSideSection] == .side {
            return selectedSideSection
        }
        return sideSections.first
    }

    func placement(of section: WorkbenchSection) -> SectionPlacement? {
        guard openSections.contains(section) else { return nil }
        return placements[section]
    }

    /// Placement a full-size section will return to on restore.
    func restoredPlacement(of section: WorkbenchSection) -> SectionPlacement {
        if placements[section] == .full {
            return previousPlacementBeforeFull[section] ?? .side
        }
        return placements[section] ?? .side
    }

    func isOpen(_ section: WorkbenchSection) -> Bool {
        openSections.contains(section)
    }

    /// Opens `section` in the side panel (or leaves an already-open section in place).
    /// Passing `select: false` adds the tab without covering whichever side tab is showing.
    /// A selected section also ends another section's full size, which would hide it.
    mutating func open(_ section: WorkbenchSection, select: Bool = true) {
        if select, let full = fullSection, full != section { restoreFromFull(full) }
        if openSections.contains(section) {
            if select && placements[section] == .side {
                selectedSideSection = section
            }
            return
        }
        openSections.append(section)
        placements[section] = .side
        if select || effectiveSelectedSideSection == nil || effectiveSelectedSideSection == section {
            selectedSideSection = section
        }
    }

    mutating func close(_ section: WorkbenchSection, restorePreviousSide: Bool = false) {
        guard let index = openSections.firstIndex(of: section) else { return }
        openSections.remove(at: index)
        let wasFull = placements.removeValue(forKey: section) == .full
        previousPlacementBeforeFull.removeValue(forKey: section)
        if wasFull {
            if restorePreviousSide,
               let prior = previousSelectedSideBeforeFull,
               prior != section,
               openSections.contains(prior),
               placements[prior] == .side {
                selectedSideSection = prior
            }
            previousSelectedSideBeforeFull = nil
        }
        if selectedSideSection == section {
            let wasHidden = isSideHidden
            selectedSideSection = sideSections.first
            isSideHidden = wasHidden && !sideSections.isEmpty
        }
        if previousSelectedSideBeforeFull == section {
            previousSelectedSideBeforeFull = nil
        }
    }

    mutating func setRestoredPlacementBeforeFull(_ placement: SectionPlacement, for section: WorkbenchSection) {
        if placements[section] == .full {
            previousPlacementBeforeFull[section] = placement
        }
    }

    mutating func toggleSideHidden() {
        isSideHidden.toggle()
    }

    mutating func selectSide(_ section: WorkbenchSection) {
        guard openSections.contains(section), placements[section] == .side else { return }
        selectedSideSection = section
    }

    /// Moves an open section into its own column between the terminals and the side panel.
    mutating func pullOut(_ section: WorkbenchSection) {
        guard openSections.contains(section) else { return }
        if placements[section] == .full {
            previousPlacementBeforeFull.removeValue(forKey: section)
            previousSelectedSideBeforeFull = nil
        }
        placements[section] = .column
        if selectedSideSection == section {
            selectedSideSection = sideSections.first
        }
    }

    /// Returns an open section to the side panel and selects it there.
    mutating func putBack(_ section: WorkbenchSection) {
        guard openSections.contains(section) else { return }
        if placements[section] == .full {
            previousPlacementBeforeFull.removeValue(forKey: section)
            previousSelectedSideBeforeFull = nil
        }
        placements[section] = .side
        selectedSideSection = section
    }

    /// Toggles full-size mode for `section`. At most one section is full at a time;
    /// restoring returns `section` and the side panel selection to their exact prior state.
    mutating func toggleFull(_ section: WorkbenchSection) {
        guard openSections.contains(section) else { return }
        if placements[section] == .full {
            restoreFromFull(section)
            return
        }
        if let currentFull = fullSection {
            restoreFromFull(currentFull)
        }
        previousPlacementBeforeFull[section] = placements[section] ?? .side
        previousSelectedSideBeforeFull = selectedSideSection
        placements[section] = .full
    }

    mutating func setSidePanelWidthFraction(_ fraction: Double) {
        guard fraction.isFinite else { return }
        sidePanelWidthFraction = min(
            max(fraction, WorkbenchLayoutEngine.minSidePanelFraction),
            WorkbenchLayoutEngine.maxSidePanelFraction
        )
    }

    mutating func resizeSidePanel(toWidth width: CGFloat, availableWidth: CGFloat) {
        guard availableWidth > 0 else { return }
        let clamped = WorkbenchLayoutEngine.clampedSidePanelWidth(
            proposed: width,
            state: self,
            availableWidth: availableWidth
        )
        setSidePanelWidthFraction(Double(clamped / availableWidth))
    }

    private mutating func restoreFromFull(_ section: WorkbenchSection) {
        let target = previousPlacementBeforeFull.removeValue(forKey: section) ?? .side
        placements[section] = target
        if let priorSelected = previousSelectedSideBeforeFull,
           openSections.contains(priorSelected),
           placements[priorSelected] == .side {
            selectedSideSection = priorSelected
        } else if target == .side {
            selectedSideSection = section
        } else {
            selectedSideSection = sideSections.first
        }
        previousSelectedSideBeforeFull = nil
    }
}

enum WorkbenchDividerKind: Equatable, Sendable {
    case columnLeading(WorkbenchSection)
    case sidePanelLeading
}

struct WorkbenchDividerLayout: Equatable, Sendable {
    let kind: WorkbenchDividerKind
    let frame: CGRect
}

struct WorkbenchColumnLayout: Equatable, Sendable {
    let section: WorkbenchSection
    let frame: CGRect
}

/// Concrete horizontal frames computed for a given state and content size.
struct WorkbenchFramePlan: Equatable, Sendable {
    let terminalFrame: CGRect
    let terminalHidden: Bool
    let columns: [WorkbenchColumnLayout]
    let sidePanelFrame: CGRect?
    let collapsedSideStripFrame: CGRect?
    let fullFrame: CGRect?
    let visibleSideSection: WorkbenchSection?
    let dividers: [WorkbenchDividerLayout]
}

/// Pure frame solver implementing the rules from DESIGN.md § "Side panel".
enum WorkbenchLayoutEngine {
    static let defaultSidePanelFraction: Double = 0.4
    static let minSidePanelFraction: Double = 0.15
    static let maxSidePanelFraction: Double = 0.75
    static let minTerminalWidth: CGFloat = 320
    static let minSidePanelWidth: CGFloat = 200
    static let minColumnWidth: CGFloat = 200
    static let collapsedStripWidth: CGFloat = 28
    static let dividerThickness: CGFloat = 2

    static func clampedSidePanelWidth(
        proposed: CGFloat,
        state: SessionWorkbenchState,
        availableWidth: CGFloat
    ) -> CGFloat {
        let columnCount = state.columnSections.count
        let dividerCount = columnCount + 1
        let minMainWidth = CGFloat(columnCount + 1) * minTerminalWidth
            + CGFloat(dividerCount) * dividerThickness
        let maxSide = max(minSidePanelWidth, availableWidth - minMainWidth)
        return min(max(proposed, minSidePanelWidth), maxSide)
    }

    static func layout(state: SessionWorkbenchState, in size: CGSize) -> WorkbenchFramePlan {
        let width = max(0, size.width)
        let height = max(0, size.height)
        guard width > 0, height > 0 else {
            return WorkbenchFramePlan(
                terminalFrame: .zero,
                terminalHidden: state.fullSection != nil,
                columns: [],
                sidePanelFrame: nil,
                collapsedSideStripFrame: nil,
                fullFrame: nil,
                visibleSideSection: state.effectiveSelectedSideSection,
                dividers: []
            )
        }

        // Full size keeps the terminal laid out behind it (hidden, not resized to zero)
        // so restoring avoids a needless PTY SIGWINCH bounce.
        if state.fullSection != nil {
            let full = CGRect(x: 0, y: 0, width: width, height: height)
            return WorkbenchFramePlan(
                terminalFrame: full,
                terminalHidden: true,
                columns: [],
                sidePanelFrame: nil,
                collapsedSideStripFrame: nil,
                fullFrame: full,
                visibleSideSection: nil,
                dividers: []
            )
        }

        let colSections = state.columnSections
        let colCount = colSections.count
        let hasSide = !state.sideSections.isEmpty && !state.isSideHidden

        if colCount == 0 && !hasSide {
            return WorkbenchFramePlan(
                terminalFrame: CGRect(x: 0, y: 0, width: width, height: height),
                terminalHidden: false,
                columns: [],
                sidePanelFrame: nil,
                collapsedSideStripFrame: nil,
                fullFrame: nil,
                visibleSideSection: nil,
                dividers: []
            )
        }

        // Side panel gives way first: shrink it down to minSidePanelWidth before shrinking
        // terminals/columns, and collapse it to the slim reachability strip when it still won't fit.
        var showSide = false
        var showStrip = false
        var sideWidth: CGFloat = 0
        var terminalWidth: CGFloat = 0
        var columnWidth: CGFloat = 0

        if hasSide {
            let dividersWithSide = CGFloat(colCount + 1) * dividerThickness
            let desiredSide = max(minSidePanelWidth, width * CGFloat(state.sidePanelWidthFraction))
            let minMain = CGFloat(colCount + 1) * minTerminalWidth + dividersWithSide
            let maxSide = width - minMain

            if maxSide >= minSidePanelWidth {
                showSide = true
                sideWidth = min(desiredSide, maxSide)
                let share = (width - sideWidth - dividersWithSide) / CGFloat(colCount + 1)
                terminalWidth = share
                columnWidth = share
            } else {
                showStrip = true
                let stripW = min(collapsedStripWidth, width)
                let remaining = max(0, width - stripW)
                (terminalWidth, columnWidth) = solveMainWidths(
                    available: remaining,
                    columnCount: colCount
                )
            }
        } else {
            (terminalWidth, columnWidth) = solveMainWidths(
                available: width,
                columnCount: colCount
            )
        }

        var cursorX: CGFloat = 0
        let terminalFrame = CGRect(x: cursorX, y: 0, width: terminalWidth, height: height)
        cursorX += terminalWidth

        var columns: [WorkbenchColumnLayout] = []
        var dividers: [WorkbenchDividerLayout] = []
        for section in colSections {
            dividers.append(
                WorkbenchDividerLayout(
                    kind: .columnLeading(section),
                    frame: CGRect(x: cursorX, y: 0, width: dividerThickness, height: height)
                )
            )
            cursorX += dividerThickness
            columns.append(
                WorkbenchColumnLayout(
                    section: section,
                    frame: CGRect(x: cursorX, y: 0, width: columnWidth, height: height)
                )
            )
            cursorX += columnWidth
        }

        var sidePanelFrame: CGRect?
        var collapsedStripFrame: CGRect?
        if showSide {
            dividers.append(
                WorkbenchDividerLayout(
                    kind: .sidePanelLeading,
                    frame: CGRect(x: cursorX, y: 0, width: dividerThickness, height: height)
                )
            )
            cursorX += dividerThickness
            sidePanelFrame = CGRect(x: cursorX, y: 0, width: sideWidth, height: height)
        } else if showStrip {
            let stripW = min(collapsedStripWidth, width)
            collapsedStripFrame = CGRect(x: width - stripW, y: 0, width: stripW, height: height)
        }

        return WorkbenchFramePlan(
            terminalFrame: terminalFrame,
            terminalHidden: false,
            columns: columns,
            sidePanelFrame: sidePanelFrame,
            collapsedSideStripFrame: collapsedStripFrame,
            fullFrame: nil,
            visibleSideSection: state.effectiveSelectedSideSection,
            dividers: dividers
        )
    }

    private static func solveMainWidths(
        available: CGFloat,
        columnCount: Int
    ) -> (terminal: CGFloat, column: CGFloat) {
        if columnCount == 0 {
            return (available, 0)
        }
        let dividers = CGFloat(columnCount) * dividerThickness
        let usable = max(0, available - dividers)
        let equalShare = usable / CGFloat(columnCount + 1)
        if equalShare >= minTerminalWidth {
            return (equalShare, equalShare)
        }
        if usable >= minTerminalWidth {
            let remainingForColumns = usable - minTerminalWidth
            return (minTerminalWidth, remainingForColumns / CGFloat(columnCount))
        }
        // Window itself is narrower than minTerminalWidth: give the terminal all usable width.
        return (usable, 0)
    }
}
