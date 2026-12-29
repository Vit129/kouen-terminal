import AppKit

/// Header shown at the top of the side panel, each pulled-out column, and full-size view.
/// Always presents actions in the same order: pull out, full / restore, then put away into the right edge.
@MainActor
final class SidePanelHeaderView: NSView {
    static let headerHeight: CGFloat = 32
    /// Four tabs with counts and the buttons fit from here; below it the counts go first.
    private static let minWidthForCounts: CGFloat = 400

    var onSelectSection: ((WorkbenchSection) -> Void)?
    var onHidePanel: (() -> Void)?
    var onPullOut: ((WorkbenchSection) -> Void)?
    var onPutBack: ((WorkbenchSection) -> Void)?
    var onToggleFull: ((WorkbenchSection) -> Void)?
    var onClose: ((WorkbenchSection) -> Void)?

    private let tabsStack = NSStackView()
    private let actionsStack = NSStackView()
    private let bottomHairline = NSView()

    private let pullOutButton = SidePanelHeaderIconButton()
    private let fullButton = SidePanelHeaderIconButton()
    private let intoPanelButton = SidePanelHeaderIconButton()

    private var counts: [WorkbenchSection: Int] = [:]
    private var activeSection: WorkbenchSection?
    private var currentPlacement: SectionPlacement = .side
    private var restoredPlacement: SectionPlacement = .side
    private var renderedTabSections: [WorkbenchSection] = []
    private var tabButtons: [WorkbenchSection: SidePanelTabButton] = [:]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func setup() {
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        tabsStack.orientation = .horizontal
        tabsStack.spacing = KouenDesign.Spacing.xs
        tabsStack.alignment = .centerY
        tabsStack.translatesAutoresizingMaskIntoConstraints = false

        actionsStack.orientation = .horizontal
        actionsStack.spacing = KouenDesign.Spacing.xxs
        actionsStack.alignment = .centerY
        actionsStack.translatesAutoresizingMaskIntoConstraints = false

        pullOutButton.target = self
        pullOutButton.action = #selector(handlePullOut)
        fullButton.target = self
        fullButton.action = #selector(handleFull)
        intoPanelButton.target = self
        intoPanelButton.action = #selector(handleIntoPanel)

        actionsStack.addArrangedSubview(pullOutButton)
        actionsStack.addArrangedSubview(fullButton)
        actionsStack.addArrangedSubview(intoPanelButton)

        bottomHairline.wantsLayer = true
        bottomHairline.translatesAutoresizingMaskIntoConstraints = false

        addSubview(tabsStack)
        addSubview(actionsStack)
        addSubview(bottomHairline)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.headerHeight),

            tabsStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: KouenDesign.Spacing.sm),
            tabsStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            tabsStack.trailingAnchor.constraint(lessThanOrEqualTo: actionsStack.leadingAnchor, constant: -KouenDesign.Spacing.sm),

            actionsStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -KouenDesign.Spacing.sm),
            actionsStack.centerYAnchor.constraint(equalTo: centerYAnchor),

            bottomHairline.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottomHairline.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottomHairline.bottomAnchor.constraint(equalTo: bottomAnchor),
            bottomHairline.heightAnchor.constraint(equalToConstant: 1),
        ])

        applyChrome()
    }

    func configure(
        tabs: [WorkbenchSection],
        activeSection: WorkbenchSection,
        placement: SectionPlacement,
        restoredPlacement: SectionPlacement,
        open: Set<WorkbenchSection> = Set(WorkbenchSection.allCases),
        counts: [WorkbenchSection: Int] = [:]
    ) {
        self.counts = counts
        self.activeSection = activeSection
        self.currentPlacement = placement
        self.restoredPlacement = restoredPlacement

        if renderedTabSections != tabs {
            for view in tabsStack.arrangedSubviews {
                tabsStack.removeArrangedSubview(view)
                view.removeFromSuperview()
            }
            tabButtons.removeAll()
            renderedTabSections = tabs

            for section in tabs {
                let button = SidePanelTabButton(section: section)
                button.target = self
                button.action = #selector(handleSelectTab(_:))
                button.menu = closeMenu(for: section)
                tabsStack.addArrangedSubview(button)
                tabButtons[section] = button
            }
        }

        let isMultiTab = tabs.count > 1
        for section in tabs {
            tabButtons[section]?.configure(
                isSelected: section == activeSection,
                interactive: isMultiTab,
                isOpen: open.contains(section)
            )
            tabButtons[section]?.menu?.items.first?.isEnabled = open.contains(section)
        }
        showCounts()

        updateActionButtons(for: activeSection, placement: placement, restoredPlacement: restoredPlacement)
        applyChrome()
    }

    func setCounts(_ counts: [WorkbenchSection: Int]) {
        guard self.counts != counts else { return }
        self.counts = counts
        showCounts()
    }

    private func showCounts() {
        for (section, button) in tabButtons {
            button.count = bounds.width >= Self.minWidthForCounts ? counts[section] : nil
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        showCounts()
    }

    func applyChrome() {
        let c = KouenDesign.chrome
        layer?.backgroundColor = c.surfaceElevated.cgColor
        bottomHairline.layer?.backgroundColor = c.border.cgColor
        for button in tabButtons.values {
            button.applyChrome()
        }
        pullOutButton.applyChrome()
        fullButton.applyChrome()
        intoPanelButton.applyChrome()
    }

    private func updateActionButtons(
        for section: WorkbenchSection,
        placement: SectionPlacement,
        restoredPlacement: SectionPlacement
    ) {
        let seg = section.identifierSegment
        pullOutButton.isHidden = placement != .side
        pullOutButton.configure(
            symbol: SidePanelIcons.pullOutSymbol,
            tooltip: section == .browser ? "Pull out as pane" : "Pull out as column",
            accessibilityLabel: "Pull out \(section.title)",
            identifier: "side_panel_pull_out_\(seg)"
        )

        if placement == .full {
            fullButton.configure(
                symbol: SidePanelIcons.restoreSymbol,
                tooltip: "Restore \(section.title) size",
                accessibilityLabel: "Restore \(section.title) size",
                identifier: "side_panel_restore_\(seg)"
            )
        } else {
            fullButton.configure(
                symbol: SidePanelIcons.fullSizeSymbol,
                tooltip: "Show \(section.title) full size",
                accessibilityLabel: "Show \(section.title) full size",
                identifier: "side_panel_full_\(seg)"
            )
        }

        let putsBack = returnsToColumn
        let label = putsBack ? "Put back \(section.title)" : "Hide side panel"
        intoPanelButton.configure(
            image: SidePanelIcons.intoPanel(label),
            tooltip: putsBack ? "Put back in side panel" : label,
            accessibilityLabel: label,
            identifier: putsBack ? "side_panel_put_back_\(seg)" : "side_panel_hide"
        )
    }

    /// The section is a pulled-out column, also while it is at full size.
    private var returnsToColumn: Bool {
        (currentPlacement == .full ? restoredPlacement : currentPlacement) == .column
    }

    private func closeMenu(for section: WorkbenchSection) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let item = NSMenuItem(title: "Close \(section.title)", action: #selector(handleClose(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = section
        menu.addItem(item)
        return menu
    }

    @objc private func handleSelectTab(_ sender: SidePanelTabButton) {
        onSelectSection?(sender.section)
    }

    @objc private func handlePullOut() {
        guard let activeSection else { return }
        onPullOut?(activeSection)
    }

    @objc private func handleIntoPanel() {
        guard let activeSection else { return }
        if returnsToColumn {
            onPutBack?(activeSection)
        } else {
            onHidePanel?()
        }
    }

    @objc private func handleFull() {
        guard let activeSection else { return }
        onToggleFull?(activeSection)
    }

    @objc private func handleClose(_ sender: NSMenuItem) {
        guard let section = sender.representedObject as? WorkbenchSection else { return }
        onClose?(section)
    }
}

/// Slim vertical strip anchored to the right edge when the window is too narrow to show the
/// side panel while keeping terminals at least 320 pt wide.
@MainActor
final class SidePanelCollapsedStripView: NSView {
    var onActivateSection: ((WorkbenchSection) -> Void)?

    private let stack = NSStackView()
    private let leadingHairline = NSView()
    private var renderedSections: [WorkbenchSection] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        leadingHairline.wantsLayer = true
        leadingHairline.translatesAutoresizingMaskIntoConstraints = false

        stack.orientation = .vertical
        stack.spacing = KouenDesign.Spacing.sm
        stack.alignment = .centerX
        stack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(leadingHairline)
        addSubview(stack)
        NSLayoutConstraint.activate([
            leadingHairline.topAnchor.constraint(equalTo: topAnchor),
            leadingHairline.bottomAnchor.constraint(equalTo: bottomAnchor),
            leadingHairline.leadingAnchor.constraint(equalTo: leadingAnchor),
            leadingHairline.widthAnchor.constraint(equalToConstant: 1),

            stack.topAnchor.constraint(equalTo: topAnchor, constant: KouenDesign.Spacing.md),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: KouenDesign.Spacing.xxs),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -KouenDesign.Spacing.xxs),
        ])
        applyChrome()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(sections: [WorkbenchSection], selected: WorkbenchSection?) {
        if renderedSections != sections {
            for view in stack.arrangedSubviews {
                stack.removeArrangedSubview(view)
                view.removeFromSuperview()
            }
            renderedSections = sections
            for section in sections {
                let button = VerticalStripButton(section: section)
                button.target = self
                button.action = #selector(handleSectionClick(_:))
                stack.addArrangedSubview(button)
            }
        }
        for case let button as VerticalStripButton in stack.arrangedSubviews {
            button.isSelected = button.section == selected
            button.applyChrome()
        }
        applyChrome()
    }

    func applyChrome() {
        let c = KouenDesign.chrome
        layer?.backgroundColor = c.surfaceElevated.cgColor
        leadingHairline.layer?.backgroundColor = c.border.cgColor
        for case let button as VerticalStripButton in stack.arrangedSubviews {
            button.applyChrome()
        }
    }

    @objc private func handleSectionClick(_ sender: VerticalStripButton) {
        onActivateSection?(sender.section)
    }
}

@MainActor
private final class SidePanelTabButton: NSButton {
    let section: WorkbenchSection
    private var isSelected = false
    private var isInteractive = true
    private var isOpen = true
    var count: Int? { didSet { if count != oldValue { applyChrome() } } }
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
        let base = super.intrinsicContentSize
        return NSSize(width: base.width + KouenDesign.Spacing.lg, height: 22)
    }

    func configure(isSelected: Bool, interactive: Bool, isOpen: Bool) {
        self.isSelected = isSelected
        self.isInteractive = interactive
        self.isOpen = isOpen
        applyChrome()
    }

    func applyChrome() {
        let c = KouenDesign.chrome
        let color = isSelected ? c.textPrimary : isOpen ? c.textSecondary : c.textTertiary
        attributedTitle = NSAttributedString(
            string: count.map { "\(section.title) \($0)" } ?? section.title,
            attributes: [.font: KouenDesign.Typography.sectionLabel, .foregroundColor: color]
        )
        // The only section of a column or full size is a title, not a tab.
        if isSelected && isInteractive {
            layer?.backgroundColor = c.rowSelectedFill.cgColor
        } else if isHovered && isInteractive {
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

@MainActor
private final class SidePanelHeaderIconButton: NSButton {
    private var trackingArea: NSTrackingArea?
    private var isHovered = false { didSet { applyChrome() } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageOnly
        setButtonType(.momentaryChange)
        layer?.cornerRadius = KouenDesign.Radius.badge
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 22),
            heightAnchor.constraint(equalToConstant: 22),
        ])
        applyChrome()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(symbol: String, tooltip: String, accessibilityLabel: String, identifier: String) {
        configure(
            image: NSImage(systemSymbolName: symbol, accessibilityDescription: accessibilityLabel)?
                .withSymbolConfiguration(KouenDesign.symbolConfig(pointSize: KouenDesign.IconSize.small, weight: .medium)),
            tooltip: tooltip,
            accessibilityLabel: accessibilityLabel,
            identifier: identifier
        )
    }

    func configure(image: NSImage?, tooltip: String, accessibilityLabel: String, identifier: String) {
        self.image = image
        toolTip = tooltip
        setAccessibilityLabel(accessibilityLabel)
        setAccessibilityIdentifier(identifier)
        applyChrome()
    }

    func applyChrome() {
        let c = KouenDesign.chrome
        contentTintColor = isHovered ? c.textPrimary : c.textSecondary
        layer?.backgroundColor = isHovered ? c.textPrimary.withAlphaComponent(0.08).cgColor : nil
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

@MainActor
private final class VerticalStripButton: NSButton {
    let section: WorkbenchSection
    var isSelected = false

    init(section: WorkbenchSection) {
        self.section = section
        super.init(frame: .zero)
        wantsLayer = true
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        title = ""
        toolTip = "Open \(section.title)"
        setAccessibilityLabel("Open \(section.title)")
        setAccessibilityIdentifier("side_panel_strip_\(section.identifierSegment)")
        layer?.cornerRadius = KouenDesign.Radius.badge
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false
        applyChrome()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        let font = KouenDesign.Typography.sectionLabel
        let textWidth = (section.title as NSString).size(withAttributes: [.font: font]).width
        return NSSize(width: 22, height: ceil(textWidth) + KouenDesign.Spacing.lg)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let c = KouenDesign.chrome
        let attrs: [NSAttributedString.Key: Any] = [
            .font: KouenDesign.Typography.sectionLabel,
            .foregroundColor: isSelected ? c.textPrimary : c.textSecondary,
        ]
        let text = section.title as NSString
        let size = text.size(withAttributes: attrs)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.translateBy(x: bounds.midX + size.height / 2, y: bounds.midY - size.width / 2)
        ctx.rotate(by: .pi / 2)
        text.draw(at: .zero, withAttributes: attrs)
        ctx.restoreGState()
    }

    func applyChrome() {
        let c = KouenDesign.chrome
        layer?.backgroundColor = isSelected ? c.rowSelectedFill.cgColor : nil
        needsDisplay = true
    }
}
