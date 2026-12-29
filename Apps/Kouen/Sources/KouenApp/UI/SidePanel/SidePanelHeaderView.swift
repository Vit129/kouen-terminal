import AppKit

/// Header of the side panel. Its tabs keep their place at every size, and the buttons their
/// order: full size / restore, then hide into the right edge.
@MainActor
final class SidePanelHeaderView: NSView {
    static let headerHeight: CGFloat = 32

    var onSelectSection: ((WorkbenchSection) -> Void)?
    var onHidePanel: (() -> Void)?
    var onSetFull: ((Bool) -> Void)?
    var onClose: ((WorkbenchSection) -> Void)?

    private let tabsStack = NSStackView()
    private let actionsStack = NSStackView()
    private let bottomHairline = NSView()

    private let fullButton = SidePanelHeaderIconButton()
    private let hideButton = SidePanelHeaderIconButton()

    private var counts: [WorkbenchSection: Int] = [:]
    private var isFull = false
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

        fullButton.target = self
        fullButton.action = #selector(handleFull)
        hideButton.target = self
        hideButton.action = #selector(handleHide)
        hideButton.configure(
            image: SidePanelIcons.hidePanel,
            tooltip: "Hide side panel",
            accessibilityLabel: "Hide side panel",
            identifier: "side_panel_hide"
        )

        for section in WorkbenchSection.allCases {
            let button = SidePanelTabButton(section: section)
            button.target = self
            button.action = #selector(handleSelectTab(_:))
            button.menu = closeMenu(for: section)
            tabsStack.addArrangedSubview(button)
            tabButtons[section] = button
        }

        actionsStack.addArrangedSubview(fullButton)
        actionsStack.addArrangedSubview(hideButton)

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
        selected: WorkbenchSection, isFull: Bool, open: Set<WorkbenchSection>, counts: [WorkbenchSection: Int]
    ) {
        self.isFull = isFull
        self.counts = counts
        for (section, button) in tabButtons {
            button.configure(isSelected: section == selected, isOpen: open.contains(section))
            button.menu?.items.first?.isEnabled = open.contains(section)
        }
        fitTabs()
        let label = isFull ? "Restore side panel size" : "Show side panel full size"
        fullButton.configure(
            symbol: isFull ? SidePanelIcons.restoreSymbol : SidePanelIcons.fullSizeSymbol,
            tooltip: label,
            accessibilityLabel: label,
            identifier: isFull ? "side_panel_restore" : "side_panel_full"
        )
        applyChrome()
    }

    func setCounts(_ counts: [WorkbenchSection: Int]) {
        guard self.counts != counts else { return }
        self.counts = counts
        fitTabs()
    }

    private func fitTabs() {
        let gaps = tabsStack.spacing * CGFloat(tabButtons.count - 1)
        let buttons = SidePanelHeaderIconButton.side * 2 + actionsStack.spacing
        let style = SidePanelTabStyle.fitting(
            width: bounds.width - gaps - buttons - KouenDesign.Spacing.sm * 3,
            titles: tabButtons.keys.map { SidePanelTabButton.width(of: $0.title) },
            titlesWithCounts: tabButtons.keys.map { SidePanelTabButton.width(of: $0.title(count: counts[$0])) }
        )
        for (section, button) in tabButtons {
            button.show(style, count: counts[section])
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        fitTabs()
    }

    func applyChrome() {
        let c = KouenDesign.chrome
        layer?.backgroundColor = c.surfaceElevated.cgColor
        bottomHairline.layer?.backgroundColor = c.border.cgColor
        for button in tabButtons.values {
            button.applyChrome()
        }
        fullButton.applyChrome()
        hideButton.applyChrome()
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

    @objc private func handleFull() { onSetFull?(!isFull) }

    @objc private func handleHide() { onHidePanel?() }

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

        for section in WorkbenchSection.allCases {
            let button = VerticalStripButton(section: section)
            button.target = self
            button.action = #selector(handleSectionClick(_:))
            stack.addArrangedSubview(button)
        }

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

    func configure(selected: WorkbenchSection?) {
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
private final class SidePanelHeaderIconButton: NSButton {
    static let side: CGFloat = 22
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
            widthAnchor.constraint(equalToConstant: Self.side),
            heightAnchor.constraint(equalToConstant: Self.side),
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
