import AppKit
import KouenCore

/// Applies `WorkbenchFramePlan` geometry to AppKit views, owns the side-panel/column/full
/// containers and dividers, and reparents section views without recreating them.
@MainActor
final class WorkbenchLayoutController {
    private unowned let containerView: NSView
    private unowned let terminalHost: NSView
    private unowned let topAnchorView: NSView

    var onRequestCloseSection: ((WorkbenchSection) -> Void)?
    var onSectionSelectionChanged: ((WorkbenchSection?) -> Void)?
    /// A tab of a section that is not open was clicked.
    var onRequestOpenSection: ((WorkbenchSection) -> Void)?
    /// How many items Changes or Files holds; the browser is counted here.
    var countOfSection: ((WorkbenchSection) -> Int?)?
    var onParkBrowserView: ((BrowserPaneView) -> Void)?
    var onBrowserPresented: ((NSView) -> Void)?
    var onRequestPullOutBrowser: (() -> Void)?
    var onRequestPutBackBrowser: (() -> Void)?
    var onRequestToggleFullBrowser: (() -> Void)?
    var onRequestCloseBrowser: (() -> Void)?

    private var statesByTabID: [String: SessionWorkbenchState] = [:]
    private var browserRestoredPlacementsByTabID: [String: SectionPlacement] = [:]
    private var currentTabID: String?
    private var contentViews: [WorkbenchSection: NSView] = [:]
    private weak var lastPresentedBrowserView: NSView?
    private weak var lastPresentedBrowserContainer: NSView?

    private var columnContainers: [WorkbenchSection: SectionContainerView] = [:]
    private var sidePanelContainer: SectionContainerView?
    private var fullContainer: SectionContainerView?
    private var collapsedStrip: SidePanelCollapsedStripView?
    private var dividerViews: [WorkbenchDividerView] = []

    private var terminalLeadingConstraint: NSLayoutConstraint?
    private var terminalWidthConstraint: NSLayoutConstraint?
    private var terminalTrailingConstraint: NSLayoutConstraint?

    private var containerFrames: [ObjectIdentifier: ContainerConstraints] = [:]
    private var lastAppliedSize: CGSize = .zero
    private var wasTerminalHidden = false

    private struct ContainerConstraints {
        let leading: NSLayoutConstraint
        let width: NSLayoutConstraint
    }

    init(containerView: NSView, terminalHost: NSView, topAnchorView: NSView) {
        self.containerView = containerView
        self.terminalHost = terminalHost
        self.topAnchorView = topAnchorView
    }

    // MARK: - Setup

    func setupTerminalConstraints() {
        let leading = terminalHost.leadingAnchor.constraint(equalTo: containerView.leadingAnchor)
        let trailing = terminalHost.trailingAnchor.constraint(equalTo: containerView.trailingAnchor)
        leading.isActive = true
        trailing.isActive = true
        terminalLeadingConstraint = leading
        terminalTrailingConstraint = trailing
    }

    // MARK: - Section Content Registration

    /// Registers the view representing a section (`.files`, `.changes`, or `.browser`).
    /// The same NSView instance is reparented whenever its placement changes.
    func setContentView(_ view: NSView?, for section: WorkbenchSection, parkReplaced: Bool = true) {
        guard contentViews[section] !== view else { return }
        if let existing = contentViews[section], existing !== view {
            if section == .browser, parkReplaced, let browser = existing as? BrowserPaneView, let onParkBrowserView {
                onParkBrowserView(browser)
            } else {
                existing.removeFromSuperview()
            }
            if section == .browser, lastPresentedBrowserView === existing {
                lastPresentedBrowserView = nil
                lastPresentedBrowserContainer = nil
            }
        }
        contentViews[section] = view
        applyLayout()
    }

    func contentView(for section: WorkbenchSection) -> NSView? {
        contentViews[section]
    }

    // MARK: - Per-Tab State

    var currentState: SessionWorkbenchState {
        guard let currentTabID else { return SessionWorkbenchState() }
        return statesByTabID[currentTabID] ?? SessionWorkbenchState()
    }

    func state(forTabID tabID: String) -> SessionWorkbenchState {
        statesByTabID[tabID] ?? SessionWorkbenchState()
    }

    func isSectionOpen(_ section: WorkbenchSection) -> Bool {
        currentState.isOpen(section)
    }

    func isSectionVisible(_ section: WorkbenchSection) -> Bool {
        let s = currentState
        guard s.isOpen(section) else { return false }
        if let full = s.fullSection { return full == section }
        switch s.placement(of: section) {
        case .column: return true
        case .side: return !s.isSideHidden && s.effectiveSelectedSideSection == section
        case .full: return true
        case nil: return false
        }
    }

    func switchToTab(tabID: String?) {
        currentTabID = tabID
        applyLayout()
    }

    func pruneStates(keepingTabIDs liveTabIDs: Set<String>) {
        statesByTabID = statesByTabID.filter { liveTabIDs.contains($0.key) }
        browserRestoredPlacementsByTabID = browserRestoredPlacementsByTabID.filter { liveTabIDs.contains($0.key) }
    }

    func setBrowserRestoredPlacement(_ placement: SectionPlacement, inTabID tabID: String) {
        browserRestoredPlacementsByTabID[tabID] = placement
        var state = statesByTabID[tabID] ?? SessionWorkbenchState()
        state.setRestoredPlacementBeforeFull(placement, for: .browser)
        statesByTabID[tabID] = state
    }

    // MARK: - Transitions

    func open(_ section: WorkbenchSection, select: Bool = true) {
        updateState { $0.open(section, select: select) }
    }

    func open(_ section: WorkbenchSection, inTabID tabID: String, select: Bool = true) {
        updateState(forTabID: tabID) { $0.open(section, select: select) }
    }

    func close(_ section: WorkbenchSection) {
        updateState { $0.close(section) }
    }

    func close(_ section: WorkbenchSection, inTabID tabID: String, restorePreviousSide: Bool = false) {
        updateState(forTabID: tabID) { $0.close(section, restorePreviousSide: restorePreviousSide) }
    }

    /// Hides the side panel or brings it back as it was. Full size goes back to normal first.
    func toggleSidePanel() {
        if let full = currentState.fullSection {
            toggleFull(full)
        } else if currentState.sideSections.isEmpty {
            onRequestOpenSection?(.files)
        } else {
            updateState { $0.toggleSideHidden() }
        }
    }

    func hideSidePanel() {
        updateState { state in
            if let full = state.fullSection { state.toggleFull(full) }
            if !state.isSideHidden { state.toggleSideHidden() }
        }
    }

    /// A click on one of the panel's tabs, which are always all there.
    func activateTab(_ section: WorkbenchSection) {
        switch currentState.placement(of: section) {
        case .side: selectSide(section)
        case .column: putBack(section)
        case .full: break
        case nil: onRequestOpenSection?(section)
        }
    }

    private var sectionCounts: [WorkbenchSection: Int] {
        var counts: [WorkbenchSection: Int] = [:]
        for section in WorkbenchSection.allCases {
            let count = section == .browser
                ? (contentViews[.browser] as? BrowserPaneView)?.tabCount
                : countOfSection?(section)
            if let count, count > 0 { counts[section] = count }
        }
        return counts
    }

    func refreshCounts() {
        sidePanelContainer?.header.setCounts(sectionCounts)
    }

    func selectSide(_ section: WorkbenchSection) {
        updateState { $0.selectSide(section) }
        onSectionSelectionChanged?(currentState.effectiveSelectedSideSection)
    }

    func pullOut(_ section: WorkbenchSection) {
        if section == .browser, let onRequestPullOutBrowser {
            onRequestPullOutBrowser()
            return
        }
        updateState { $0.pullOut(section) }
    }

    func putBack(_ section: WorkbenchSection) {
        if section == .browser, let onRequestPutBackBrowser {
            onRequestPutBackBrowser()
            return
        }
        updateState { $0.putBack(section) }
    }

    func toggleFull(_ section: WorkbenchSection) {
        if section == .browser, let onRequestToggleFullBrowser {
            onRequestToggleFullBrowser()
            return
        }
        updateState { $0.toggleFull(section) }
    }

    func toggleFull(_ section: WorkbenchSection, inTabID tabID: String) {
        updateState(forTabID: tabID) { $0.toggleFull(section) }
    }

    func resizeSidePanel(toWidth width: CGFloat) {
        let available = containerView.bounds.width
        guard available > 0 else { return }
        updateState { $0.resizeSidePanel(toWidth: width, availableWidth: available) }
    }

    private func updateState(_ mutate: (inout SessionWorkbenchState) -> Void) {
        guard let currentTabID else { return }
        updateState(forTabID: currentTabID, mutate)
    }

    private func updateState(forTabID tabID: String, _ mutate: (inout SessionWorkbenchState) -> Void) {
        var state = statesByTabID[tabID] ?? SessionWorkbenchState()
        let before = state
        mutate(&state)
        guard state != before else { return }
        statesByTabID[tabID] = state
        if tabID == currentTabID {
            applyLayout()
        }
    }

    // MARK: - Layout Application

    func containerDidLayout() {
        let size = containerView.bounds.size
        guard abs(size.width - lastAppliedSize.width) > 0.5
            || abs(size.height - lastAppliedSize.height) > 0.5 else {
            return
        }
        applyLayout()
    }

    func applyChrome() {
        sidePanelContainer?.applyChrome()
        fullContainer?.applyChrome()
        collapsedStrip?.applyChrome()
        for container in columnContainers.values {
            container.applyChrome()
        }
        for divider in dividerViews {
            divider.applyChrome()
        }
    }

    func teardownAllContainers() {
        for view in contentViews.values {
            view.removeFromSuperview()
        }
        sidePanelContainer?.removeFromSuperview()
        sidePanelContainer = nil
        fullContainer?.removeFromSuperview()
        fullContainer = nil
        collapsedStrip?.removeFromSuperview()
        collapsedStrip = nil
        for container in columnContainers.values {
            container.removeFromSuperview()
        }
        columnContainers.removeAll()
        for divider in dividerViews {
            divider.removeFromSuperview()
        }
        dividerViews.removeAll()
        containerFrames.removeAll()
        terminalHost.isHidden = false
        wasTerminalHidden = false
    }

    /// Recomputes frames and applies them synchronously so Metal terminal hosts never flash black.
    func applyLayout() {
        let state = currentState
        let size = containerView.bounds.size
        lastAppliedSize = size
        let plan = WorkbenchLayoutEngine.layout(state: state, in: size)

        // Update terminal host visibility and horizontal span.
        let hasActivePanel = plan.fullFrame != nil
            || !plan.columns.isEmpty
            || plan.sidePanelFrame != nil
            || plan.collapsedSideStripFrame != nil

        terminalHost.isHidden = plan.terminalHidden
        if plan.terminalHidden {
            // Keep the hidden terminal's width: resizing it would make every shell redraw.
        } else if !hasActivePanel {
            terminalWidthConstraint?.isActive = false
            terminalLeadingConstraint?.constant = 0
            terminalTrailingConstraint?.isActive = true
        } else {
            terminalTrailingConstraint?.isActive = false
            terminalLeadingConstraint?.constant = plan.terminalFrame.minX
            if let widthC = terminalWidthConstraint {
                widthC.constant = plan.terminalFrame.width
                widthC.isActive = true
            } else {
                let widthC = terminalHost.widthAnchor.constraint(equalToConstant: plan.terminalFrame.width)
                widthC.priority = .defaultHigh
                widthC.isActive = true
                terminalWidthConstraint = widthC
            }
        }

        // Full-size container
        var presentedBrowser: (view: NSView, container: NSView)?
        if let fullSection = state.fullSection, let fullFrame = plan.fullFrame {
            let full = ensureFullContainer()
            full.isHidden = false
            let restored = (fullSection == .browser ? currentTabID.flatMap { browserRestoredPlacementsByTabID[$0] } : nil)
                ?? state.restoredPlacement(of: fullSection)
            full.header.configure(
                tabs: [fullSection],
                activeSection: fullSection,
                placement: .full,
                restoredPlacement: restored
            )
            mountContentView(for: fullSection, into: full)
            if fullSection == .browser, let browserView = contentViews[.browser] {
                presentedBrowser = (browserView, full)
            }
            applyFrame(fullFrame, to: full)
            if containerView.subviews.last !== full {
                containerView.addSubview(full, positioned: .above, relativeTo: nil)
            }
        } else {
            fullContainer?.isHidden = true
        }

        // Pulled-out columns
        let activeColumnSections = Set(plan.columns.map(\.section))
        for (section, container) in columnContainers where !activeColumnSections.contains(section) {
            container.isHidden = true
        }
        for col in plan.columns {
            let container = ensureColumnContainer(for: col.section)
            container.isHidden = false
            container.header.configure(
                tabs: [col.section],
                activeSection: col.section,
                placement: .column,
                restoredPlacement: .column
            )
            mountContentView(for: col.section, into: container)
            applyFrame(col.frame, to: container)
        }

        // Side panel
        if let sideFrame = plan.sidePanelFrame, let visibleSection = plan.visibleSideSection {
            let panel = ensureSidePanelContainer()
            panel.isHidden = false
            panel.header.configure(
                tabs: WorkbenchSection.allCases,
                activeSection: visibleSection,
                placement: .side,
                restoredPlacement: .side,
                open: Set(state.sideSections),
                counts: sectionCounts
            )
            mountContentView(for: visibleSection, into: panel)
            if visibleSection == .browser, let browserView = contentViews[.browser] {
                presentedBrowser = (browserView, panel)
            }
            applyFrame(sideFrame, to: panel)
        } else {
            sidePanelContainer?.isHidden = true
        }

        // Collapsed slim strip when window is too narrow for the side panel
        if let stripFrame = plan.collapsedSideStripFrame {
            let strip = ensureCollapsedStrip()
            strip.isHidden = false
            strip.configure(sections: state.sideSections, selected: state.effectiveSelectedSideSection)
            applyFrame(stripFrame, to: strip)
        } else {
            collapsedStrip?.isHidden = true
        }

        // Hide content views for sections that are not currently visible in any slot
        // (without tearing them down or discarding state).
        for (section, view) in contentViews {
            let isShownInFull = state.fullSection == section
            let isShownInColumn = activeColumnSections.contains(section) && plan.fullFrame == nil
            let isShownInSide = plan.sidePanelFrame != nil && plan.visibleSideSection == section
            view.isHidden = !(isShownInFull || isShownInColumn || isShownInSide)
        }

        // Dividers
        syncDividers(with: plan.dividers)

        let justUnhidTerminal = wasTerminalHidden && !plan.terminalHidden
        wasTerminalHidden = plan.terminalHidden
        performSynchronizedLayout(repaintTerminals: justUnhidTerminal)

        if let presentedBrowser {
            if lastPresentedBrowserView !== presentedBrowser.view
                || lastPresentedBrowserContainer !== presentedBrowser.container {
                lastPresentedBrowserView = presentedBrowser.view
                lastPresentedBrowserContainer = presentedBrowser.container
                onBrowserPresented?(presentedBrowser.view)
            }
        } else {
            lastPresentedBrowserView = nil
            lastPresentedBrowserContainer = nil
        }
    }

    /// Runs container layout inside a disabled-animation transaction so Metal terminal views
    /// resize atomically without flashing black frames.
    func performSynchronizedLayout(repaintTerminals: Bool = false) {
        let hosts = SessionCoordinator.shared.terminalHosts.allHosts()
        hosts.forEach { $0.setPresentsWithTransaction(true) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        containerView.layout()
        CATransaction.commit()
        hosts.forEach { $0.setPresentsWithTransaction(false) }
        if repaintTerminals {
            hosts.forEach { $0.forceRepaint() }
        }
    }

    // MARK: - Container Management

    private func ensureSidePanelContainer() -> SectionContainerView {
        if let sidePanelContainer { return sidePanelContainer }
        let container = makeSectionContainer()
        sidePanelContainer = container
        return container
    }

    private func ensureFullContainer() -> SectionContainerView {
        if let fullContainer { return fullContainer }
        let container = makeSectionContainer()
        fullContainer = container
        return container
    }

    private func ensureColumnContainer(for section: WorkbenchSection) -> SectionContainerView {
        if let existing = columnContainers[section] { return existing }
        let container = makeSectionContainer()
        columnContainers[section] = container
        return container
    }

    private func ensureCollapsedStrip() -> SidePanelCollapsedStripView {
        if let collapsedStrip { return collapsedStrip }
        let strip = SidePanelCollapsedStripView()
        strip.onActivateSection = { [weak self] section in
            self?.toggleFull(section)
        }
        containerView.addSubview(strip)
        NSLayoutConstraint.activate([
            strip.topAnchor.constraint(equalTo: topAnchorView.bottomAnchor, constant: KouenDesign.Spacing.xxs),
            strip.bottomAnchor.constraint(equalTo: containerView.bottomAnchor),
        ])
        let leading = strip.leadingAnchor.constraint(equalTo: containerView.leadingAnchor)
        let width = strip.widthAnchor.constraint(equalToConstant: WorkbenchLayoutEngine.collapsedStripWidth)
        leading.isActive = true
        width.isActive = true
        containerFrames[ObjectIdentifier(strip)] = ContainerConstraints(leading: leading, width: width)
        collapsedStrip = strip
        return strip
    }

    private func makeSectionContainer() -> SectionContainerView {
        let container = SectionContainerView()
        container.header.onSelectSection = { [weak self] section in
            self?.activateTab(section)
        }
        container.header.onHidePanel = { [weak self] in self?.hideSidePanel() }
        container.header.onPullOut = { [weak self] section in
            self?.pullOut(section)
        }
        container.header.onPutBack = { [weak self] section in
            self?.putBack(section)
        }
        container.header.onToggleFull = { [weak self] section in
            self?.toggleFull(section)
        }
        container.header.onClose = { [weak self] section in
            if section == .browser, let onRequestCloseBrowser = self?.onRequestCloseBrowser {
                onRequestCloseBrowser()
            } else {
                self?.onRequestCloseSection?(section)
            }
        }
        containerView.addSubview(container)
        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: topAnchorView.bottomAnchor, constant: KouenDesign.Spacing.xxs),
            container.bottomAnchor.constraint(equalTo: containerView.bottomAnchor),
        ])
        let leading = container.leadingAnchor.constraint(equalTo: containerView.leadingAnchor)
        let width = container.widthAnchor.constraint(equalToConstant: 0)
        leading.isActive = true
        width.isActive = true
        containerFrames[ObjectIdentifier(container)] = ContainerConstraints(leading: leading, width: width)
        return container
    }

    private func applyFrame(_ frame: CGRect, to view: NSView) {
        let id = ObjectIdentifier(view)
        guard let constraints = containerFrames[id] else { return }
        constraints.leading.constant = frame.minX
        constraints.width.constant = frame.width
    }

    /// Reparents the section's existing NSView into `container.contentSlot` without recreating it.
    /// Avoids churn when the view is already mounted in the right slot.
    private func mountContentView(for section: WorkbenchSection, into container: SectionContainerView) {
        guard let content = contentViews[section] else {
            container.clearMountedView(onUnmount: unmountHandler)
            return
        }
        if content.superview === container.contentSlot {
            content.isHidden = false
            return
        }
        container.mount(content, onUnmount: unmountHandler)
    }

    private var unmountHandler: ((NSView) -> Void)? {
        guard let onParkBrowserView else { return nil }
        return { view in
            if let browser = view as? BrowserPaneView {
                onParkBrowserView(browser)
            } else {
                view.removeFromSuperview()
            }
        }
    }

    private func syncDividers(with layouts: [WorkbenchDividerLayout]) {
        while dividerViews.count < layouts.count {
            let divider = WorkbenchDividerView()
            divider.onResizeSidePanel = { [weak self] newSideWidth in
                self?.resizeSidePanel(toWidth: newSideWidth)
            }
            divider.containerView = containerView
            containerView.addSubview(divider)
            NSLayoutConstraint.activate([
                divider.topAnchor.constraint(equalTo: topAnchorView.bottomAnchor, constant: KouenDesign.Spacing.xxs),
                divider.bottomAnchor.constraint(equalTo: containerView.bottomAnchor),
            ])
            let leading = divider.leadingAnchor.constraint(equalTo: containerView.leadingAnchor)
            let width = divider.widthAnchor.constraint(equalToConstant: 5)
            leading.isActive = true
            width.isActive = true
            containerFrames[ObjectIdentifier(divider)] = ContainerConstraints(leading: leading, width: width)
            dividerViews.append(divider)
        }

        for (index, divider) in dividerViews.enumerated() {
            if index < layouts.count {
                let item = layouts[index]
                divider.isHidden = false
                divider.kind = item.kind
                divider.isDraggable = (item.kind == .sidePanelLeading)
                // Center a 5 pt hit target over the 2 pt visual divider.
                let hitFrame = CGRect(
                    x: item.frame.minX - 1.5,
                    y: item.frame.minY,
                    width: 5,
                    height: item.frame.height
                )
                applyFrame(hitFrame, to: divider)
            } else {
                divider.isHidden = true
            }
        }
    }

    // MARK: - Test/Debug Accessors

    var sidePanelViewForTesting: NSView? { sidePanelContainer }
    var fullContainerViewForTesting: NSView? { fullContainer }
    var collapsedStripViewForTesting: NSView? { collapsedStrip }
    func columnContainerViewForTesting(for section: WorkbenchSection) -> NSView? {
        columnContainers[section]
    }
}

/// Framed container pairing a `SidePanelHeaderView` with a slot holding the section's NSView.
@MainActor
final class SectionContainerView: NSView {
    let header = SidePanelHeaderView()
    let contentSlot = NSView()
    private weak var mountedView: NSView?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.borderWidth = 1
        translatesAutoresizingMaskIntoConstraints = false

        contentSlot.translatesAutoresizingMaskIntoConstraints = false
        addSubview(header)
        addSubview(contentSlot)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor),
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),

            contentSlot.topAnchor.constraint(equalTo: header.bottomAnchor),
            contentSlot.leadingAnchor.constraint(equalTo: leadingAnchor),
            contentSlot.trailingAnchor.constraint(equalTo: trailingAnchor),
            contentSlot.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        applyChrome()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func mount(_ view: NSView, onUnmount: ((NSView) -> Void)? = nil) {
        if let mountedView, mountedView !== view, mountedView.superview === contentSlot {
            if let onUnmount {
                onUnmount(mountedView)
            } else {
                mountedView.removeFromSuperview()
            }
        }
        view.removeFromSuperview()
        view.translatesAutoresizingMaskIntoConstraints = false
        contentSlot.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: contentSlot.topAnchor),
            view.leadingAnchor.constraint(equalTo: contentSlot.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: contentSlot.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: contentSlot.bottomAnchor),
        ])
        view.isHidden = false
        mountedView = view
    }

    func clearMountedView(onUnmount: ((NSView) -> Void)? = nil) {
        if let mountedView, mountedView.superview === contentSlot {
            if let onUnmount {
                onUnmount(mountedView)
            } else {
                mountedView.removeFromSuperview()
            }
        }
        mountedView = nil
    }

    func applyChrome() {
        let c = KouenDesign.chrome
        let opacity = CGFloat(KouenSettings.clampedOpacity(SessionCoordinator.shared.settings.backgroundOpacity))
        layer?.borderColor = c.border.cgColor
        layer?.backgroundColor = c.terminalBackground.withAlphaComponent(opacity).cgColor
        header.applyChrome()
    }
}

/// Visual + draggable divider between columns and the right-hand side panel.
@MainActor
private final class WorkbenchDividerView: NSView {
    var kind: WorkbenchDividerKind = .sidePanelLeading
    var isDraggable = false
    weak var containerView: NSView?
    var onResizeSidePanel: ((CGFloat) -> Void)?

    private let line = NSView()
    private var dragStartX: CGFloat = 0
    private var dragStartSideWidth: CGFloat = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        line.wantsLayer = true
        line.translatesAutoresizingMaskIntoConstraints = false
        addSubview(line)
        NSLayoutConstraint.activate([
            line.topAnchor.constraint(equalTo: topAnchor),
            line.bottomAnchor.constraint(equalTo: bottomAnchor),
            line.centerXAnchor.constraint(equalTo: centerXAnchor),
            line.widthAnchor.constraint(equalToConstant: KouenDesign.Divider.thickness),
        ])
        applyChrome()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func applyChrome() {
        line.layer?.backgroundColor = KouenChrome.current.paneDivider.cgColor
    }

    override func resetCursorRects() {
        if isDraggable {
            addCursorRect(bounds, cursor: .resizeLeftRight)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard isDraggable, let container = containerView else { return }
        dragStartX = event.locationInWindow.x
        dragStartSideWidth = max(0, container.bounds.width - frame.midX)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDraggable else { return }
        // Dragging the side panel's left edge leftward widens the panel.
        let delta = dragStartX - event.locationInWindow.x
        onResizeSidePanel?(dragStartSideWidth + delta)
    }
}
