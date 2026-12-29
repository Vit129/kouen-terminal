import AppKit

/// How the tabs of the side panel are drawn. All of them always show, so a narrow panel drops the
/// counts first and then the titles.
enum SidePanelTabStyle: Equatable {
    case titlesWithCounts, titles, icons

    static let iconWidth: CGFloat = 24

    static func fitting(width: CGFloat, titles: [CGFloat], titlesWithCounts: [CGFloat]) -> SidePanelTabStyle {
        if titlesWithCounts.reduce(0, +) <= width { return .titlesWithCounts }
        return titles.reduce(0, +) <= width ? .titles : .icons
    }
}

extension WorkbenchSection {
    func title(count: Int?) -> String {
        count.map { "\(title) \($0)" } ?? title
    }
}

@MainActor
final class SidePanelTabButton: NSButton {
    let section: WorkbenchSection
    private var isSelected = false
    private var isOpen = true
    private var style = SidePanelTabStyle.titlesWithCounts
    private var count: Int?
    private var trackingArea: NSTrackingArea?
    private var isHovered = false { didSet { applyChrome() } }

    init(section: WorkbenchSection) {
        self.section = section
        super.init(frame: .zero)
        wantsLayer = true
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        title = section.title
        font = KouenDesign.Typography.sectionLabel
        lineBreakMode = .byTruncatingTail
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        layer?.cornerRadius = KouenDesign.Radius.pill
        layer?.cornerCurve = .continuous
        setAccessibilityIdentifier("side_panel_tab_\(section.identifierSegment)")
        setAccessibilityLabel(section.title)
        toolTip = section.title
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 22).isActive = true
        applyChrome()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        NSSize(width: style == .icons ? SidePanelTabStyle.iconWidth : Self.width(of: shownTitle), height: 22)
    }

    static func width(of title: String) -> CGFloat {
        ceil((title as NSString).size(withAttributes: [.font: KouenDesign.Typography.sectionLabel]).width)
            + KouenDesign.Spacing.lg
    }

    private var shownTitle: String {
        section.title(count: style == .titlesWithCounts ? count : nil)
    }

    func show(_ style: SidePanelTabStyle, count: Int?) {
        guard style != self.style || count != self.count else { return }
        self.style = style
        self.count = count
        applyChrome()
    }

    func configure(isSelected: Bool, isOpen: Bool) {
        self.isSelected = isSelected
        self.isOpen = isOpen
        applyChrome()
    }

    func applyChrome() {
        let c = KouenDesign.chrome
        let color = isSelected ? c.textPrimary : isOpen ? c.textSecondary : c.textTertiary
        if style == .icons {
            imagePosition = .imageOnly
            image = NSImage(systemSymbolName: section.symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(KouenDesign.symbolConfig(pointSize: KouenDesign.IconSize.small, weight: .medium))
            contentTintColor = color
        } else {
            imagePosition = .noImage
            attributedTitle = NSAttributedString(
                string: shownTitle,
                attributes: [.font: KouenDesign.Typography.sectionLabel, .foregroundColor: color]
            )
        }
        if isSelected {
            layer?.backgroundColor = c.rowSelectedFill.cgColor
        } else if isHovered {
            layer?.backgroundColor = c.rowHoverFill.cgColor
        } else {
            layer?.backgroundColor = nil
        }
        invalidateIntrinsicContentSize()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        guard window != nil else { trackingArea = nil; return }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
}
