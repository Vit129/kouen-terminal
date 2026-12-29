import CoreGraphics
import Foundation

/// The sections of the session-first side panel, in the order of its tabs.
enum WorkbenchSection: String, CaseIterable, Hashable, Sendable {
    case files
    case changes
    case checks
    case browser
    case history
    case automations

    var title: String {
        switch self {
        case .files: return "Files"
        case .changes: return "Changes"
        case .browser: return "Browser"
        case .history: return "History"
        case .checks: return "Checks"
        case .automations: return "Automations"
        }
    }

    /// Stands in for the title when the panel is too narrow for all of them.
    var symbol: String {
        switch self {
        case .files: return "folder"
        case .changes: return "plusminus"
        case .browser: return "globe"
        case .history: return "clock.arrow.circlepath"
        case .checks: return "checkmark.circle"
        case .automations: return "bolt.badge.clock"
        }
    }

    /// Shows the same view in every session, so it is kept alive instead of taken down.
    var isShared: Bool { self == .history || self == .automations }

    var identifierSegment: String { rawValue }
}

/// What the side panel keeps when another session is chosen: it stays as it is until the user puts
/// it away, and only its content changes. `section` is nil once it is put away.
struct SidePanelCarry: Equatable, Sendable {
    var section: WorkbenchSection?
    var widthFraction: Double
}

/// Per-terminal-tab state of the side panel.
struct SessionWorkbenchState: Equatable, Sendable {
    private(set) var openSections: [WorkbenchSection] = []
    private(set) var selectedSection: WorkbenchSection?
    /// The panel is put away with its sections still open.
    private(set) var isHidden = false
    /// The panel covers the terminals; its tabs stay.
    private(set) var isFull = false
    private(set) var widthFraction: Double = WorkbenchLayoutEngine.defaultSidePanelFraction
    /// Open only because the panel showed it in the session before; gone again on the next switch.
    private(set) var followedSection: WorkbenchSection?

    /// The section on screen, or nil when the panel shows nothing.
    var visibleSection: WorkbenchSection? { isHidden ? nil : selectedSection }

    func isOpen(_ section: WorkbenchSection) -> Bool { openSections.contains(section) }

    var carry: SidePanelCarry { SidePanelCarry(section: visibleSection, widthFraction: widthFraction) }

    /// Passing `select: false` adds the section without covering the one that is showing, or
    /// bringing back a panel that was put away.
    mutating func open(_ section: WorkbenchSection, select: Bool = true) {
        if !isOpen(section) { openSections.append(section) }
        if followedSection == section { followedSection = nil }
        if select {
            selectedSection = section
            isHidden = false
        } else if selectedSection == nil {
            selectedSection = section
        }
    }

    /// Takes over the panel of the session before.
    mutating func follow(_ panel: SidePanelCarry) {
        if let followedSection {
            openSections.removeAll { $0 == followedSection }
            if selectedSection == followedSection { selectedSection = openSections.first }
            self.followedSection = nil
        }
        widthFraction = panel.widthFraction
        guard let wanted = panel.section else { return hide() }
        // A page is opened on purpose, never because another session shows one.
        let section = wanted == .browser && !isOpen(.browser) ? .files : wanted
        let isNew = !isOpen(section)
        open(section)
        if isNew { followedSection = section }
    }

    mutating func close(_ section: WorkbenchSection) {
        guard let index = openSections.firstIndex(of: section) else { return }
        openSections.remove(at: index)
        if followedSection == section { followedSection = nil }
        if selectedSection == section { selectedSection = openSections.first }
        if openSections.isEmpty {
            isHidden = false
            isFull = false
        }
    }

    /// The terminals show again, so full size ends too.
    mutating func hide() {
        isHidden = true
        isFull = false
    }

    mutating func show() { isHidden = false }

    mutating func setFull(_ full: Bool) {
        guard visibleSection != nil else { return }
        isFull = full
    }

    mutating func resize(toWidth width: CGFloat, availableWidth: CGFloat) {
        guard availableWidth > 0, width.isFinite else { return }
        let smallest = WorkbenchLayoutEngine.minSidePanelWidth
        let widest = max(smallest, WorkbenchLayoutEngine.widestSidePanel(in: availableWidth))
        widthFraction = min(
            max(Double(min(max(width, smallest), widest) / availableWidth), WorkbenchLayoutEngine.minSidePanelFraction),
            WorkbenchLayoutEngine.maxSidePanelFraction
        )
    }
}

/// Concrete horizontal frames computed for a given state and content size.
struct WorkbenchFramePlan: Equatable, Sendable {
    var terminalFrame: CGRect
    var terminalHidden = false
    var sidePanelFrame: CGRect?
    var collapsedStripFrame: CGRect?
    var dividerFrame: CGRect?
}

/// Pure frame solver implementing the rules from DESIGN.md § "Side panel".
enum WorkbenchLayoutEngine {
    static let defaultSidePanelFraction: Double = 0.4
    static let minSidePanelFraction: Double = 0.15
    static let maxSidePanelFraction: Double = 0.75
    static let minTerminalWidth: CGFloat = 320
    /// Room for the icons of all tabs and the full-size button.
    static let minSidePanelWidth: CGFloat = 212
    static let collapsedStripWidth: CGFloat = 28
    static let dividerThickness: CGFloat = 2

    static func widestSidePanel(in width: CGFloat) -> CGFloat {
        width - minTerminalWidth - dividerThickness
    }

    static func layout(state: SessionWorkbenchState, in size: CGSize) -> WorkbenchFramePlan {
        let whole = CGRect(x: 0, y: 0, width: max(0, size.width), height: max(0, size.height))
        guard state.visibleSection != nil, whole.width > 0, whole.height > 0 else {
            return WorkbenchFramePlan(terminalFrame: whole)
        }
        // Full size keeps the terminal laid out behind the panel (hidden, not resized to zero)
        // so restoring avoids a needless PTY SIGWINCH bounce.
        if state.isFull {
            return WorkbenchFramePlan(terminalFrame: whole, terminalHidden: true, sidePanelFrame: whole)
        }
        // The panel gives way first: it shrinks to its minimum, then becomes the strip.
        let widest = widestSidePanel(in: whole.width)
        guard widest >= minSidePanelWidth else {
            let (strip, terminal) = whole.divided(atDistance: collapsedStripWidth, from: .maxXEdge)
            return WorkbenchFramePlan(terminalFrame: terminal, collapsedStripFrame: strip)
        }
        let wanted = max(minSidePanelWidth, whole.width * CGFloat(state.widthFraction))
        let (panel, rest) = whole.divided(atDistance: min(wanted, widest), from: .maxXEdge)
        let (divider, terminal) = rest.divided(atDistance: dividerThickness, from: .maxXEdge)
        return WorkbenchFramePlan(terminalFrame: terminal, sidePanelFrame: panel, dividerFrame: divider)
    }
}
