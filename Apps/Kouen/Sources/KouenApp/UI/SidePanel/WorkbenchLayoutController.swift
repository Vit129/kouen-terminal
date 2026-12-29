import AppKit
import KouenCore

/// Applies `WorkbenchFramePlan` geometry to AppKit views, owns the side panel with its divider and
/// narrow-window strip, and swaps section views in it without recreating them.
@MainActor
final class WorkbenchLayoutController {
    private unowned let containerView: NSView
    private unowned let terminalHost: NSView
    private unowned let topAnchorView: NSView

    var onRequestCloseSection: ((WorkbenchSection) -> Void)?
    var onSectionSelectionChanged: ((WorkbenchSection?) -> Void)?
    /// A tab of a section that is not open was clicked.
    var onRequestOpenSection: ((WorkbenchSection) -> Void)?
    /// How many items a section holds; the browser is counted here.
    var countOfSection: ((WorkbenchSection) -> Int?)?
    /// The section on screen changed, by a click, a session switch or a resize.
    var onShownSectionChanged: ((WorkbenchSection?) -> Void)?
    var onFilesShown: (() -> Void)?
    /// Whether a layout was asked for inside `withOneLayout`; nil outside it.
    private var layoutAsked: Bool?
    var onParkBrowserView: ((BrowserPaneView) -> Void)?
    var onBrowserPresented: ((NSView) -> Void)?
    var onRequestCloseBrowser: (() -> Void)?
    /// Whether the session just created was opened by choosing a project, like going to any session.
    var newSessionKeepsPanel: (() -> Bool)?

    /// Automations also opens while no session exists.
    private static let noTab = ""
    private var statesByTabID: [String: SessionWorkbenchState] = [:]
    private var currentTabID: String?
    /// The panel as the user left it; nil until something was opened.
    private var carry: SidePanelCarry?
    /// Tabs in which something was opened while they were not on screen: they show that first.
    private var tabsWithNews: Set<String> = []
    private var knownTabIDs: Set<String> = []
    private var contentViews: [WorkbenchSection: NSView] = [:]
    private weak var lastPresentedBrowserView: NSView?
    private var lastShownSection: WorkbenchSection?

    private var sidePanelContainer: SectionContainerView?
    private var collapsedStrip: SidePanelCollapsedStripView?
    private var dividerView: WorkbenchDividerView?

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

    /// Registers the view representing a section of the current tab.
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
        state(forTabID: currentTabID ?? Self.noTab)
    }

    func state(forTabID tabID: String) -> SessionWorkbenchState {
        statesByTabID[tabID] ?? SessionWorkbenchState()
    }

    func isSectionOpen(_ section: WorkbenchSection) -> Bool {
        currentState.isOpen(section)
    }

    func isSectionVisible(_ section: WorkbenchSection) -> Bool {
        currentState.visibleSection == section
    }

    func switchToTab(tabID: String?) {
        let isSwitch = tabID != currentTabID
        currentTabID = tabID
        if isSwitch, let tabID, let carry, tabsWithNews.remove(tabID) == nil,
           !isNewTab(tabID) || newSessionKeepsPanel?() == true {
            statesByTabID[tabID, default: SessionWorkbenchState()].follow(carry)
        }
        applyLayout()
    }

    /// A session just created with ⌘T starts with its terminal alone.
    private func isNewTab(_ tabID: String) -> Bool {
        !knownTabIDs.isEmpty && !knownTabIDs.contains(tabID)
    }

    func pruneStates(keepingTabIDs liveTabIDs: Set<String>) {
        knownTabIDs = liveTabIDs
        tabsWithNews.formIntersection(liveTabIDs)
        statesByTabID = statesByTabID.filter { $0.key == Self.noTab || liveTabIDs.contains($0.key) }
    }

    // MARK: - Transitions

    func open(_ section: WorkbenchSection, select: Bool = true) {
        updateState { $0.open(section, select: select) }
    }

    func open(_ section: WorkbenchSection, inTabID tabID: String, select: Bool = true) {
        if select, tabID != currentTabID { tabsWithNews.insert(tabID) }
        updateState(forTabID: tabID) { $0.open(section, select: select) }
    }

    func close(_ section: WorkbenchSection) {
        updateState { $0.close(section) }
    }

    func close(_ section: WorkbenchSection, inTabID tabID: String) {
        updateState(forTabID: tabID) { $0.close(section) }
    }

    /// Hides the side panel or brings it back.
    func toggleSidePanel() {
        if currentState.openSections.isEmpty {
            onRequestOpenSection?(.files)
        } else {
            updateState { $0.isHidden ? $0.show() : $0.hide() }
        }
    }

    func setFull(_ full: Bool) {
        updateState { $0.setFull(full) }
    }

    func setFull(_ full: Bool, inTabID tabID: String) {
        updateState(forTabID: tabID) { $0.setFull(full) }
    }

    /// A click on one of the panel's tabs, which are always all there.
    func activateTab(_ section: WorkbenchSection) {
        guard currentState.isOpen(section) else {
            onRequestOpenSection?(section)
            return
        }
        open(section)
        onSectionSelectionChanged?(section)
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

    func resizeSidePanel(toWidth width: CGFloat) {
        let available = containerView.bounds.width
        guard available > 0 else { return }
        updateState { $0.resize(toWidth: width, availableWidth: available) }
    }

    private func updateState(_ mutate: (inout SessionWorkbenchState) -> Void) {
        updateState(forTabID: currentTabID ?? Self.noTab, mutate)
    }

    private func updateState(forTabID tabID: String, _ mutate: (inout SessionWorkbenchState) -> Void) {
        var state = statesByTabID[tabID] ?? SessionWorkbenchState()
        let before = state
        mutate(&state)
        guard state != before else { return }
        statesByTabID[tabID] = state
        if tabID == currentTabID ?? Self.noTab {
            if state.carry != before.carry { carry = state.carry }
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
        collapsedStrip?.applyChrome()
        dividerView?.applyChrome()
    }

    func teardownAllContainers() {
        for view in contentViews.values {
            view.removeFromSuperview()
        }
        sidePanelContainer?.removeFromSuperview()
        sidePanelContainer = nil
        collapsedStrip?.removeFromSuperview()
        collapsedStrip = nil
        dividerView?.removeFromSuperview()
        dividerView = nil
        containerFrames.removeAll()
        terminalHost.isHidden = false
        wasTerminalHidden = false
    }

    /// Going to another session changes several sections; every terminal waits for each layout.
    func withOneLayout(_ changes: () -> Void) {
        guard layoutAsked == nil else { return changes() }
        layoutAsked = false
        changes()
        let asked = layoutAsked == true
        layoutAsked = nil
        if asked { applyLayout() }
    }

    /// Recomputes frames and applies them synchronously so Metal terminal hosts never flash black.
    func applyLayout() {
        guard layoutAsked == nil else {
            layoutAsked = true
            return
        }
        let state = currentState
        let size = containerView.bounds.size
        lastAppliedSize = size
        let plan = WorkbenchLayoutEngine.layout(state: state, in: size)

        // Update terminal host visibility and horizontal span.
        let hasActivePanel = plan.sidePanelFrame != nil || plan.collapsedStripFrame != nil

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

        if let frame = plan.sidePanelFrame, let section = state.visibleSection {
            let panel = ensureSidePanelContainer()
            panel.isHidden = false
            panel.header.configure(
                selected: section, isFull: state.isFull, open: Set(state.openSections), counts: sectionCounts
            )
            (contentViews[section] as? BrowserPaneView)?.showFullSize(state.isFull)
            mountContentView(for: section, into: panel)
            applyFrame(frame, to: panel)
        } else {
            sidePanelContainer?.isHidden = true
        }

        // Collapsed slim strip when window is too narrow for the side panel
        if let frame = plan.collapsedStripFrame {
            let strip = ensureCollapsedStrip()
            strip.isHidden = false
            strip.configure(selected: state.selectedSection)
            applyFrame(frame, to: strip)
        } else {
            collapsedStrip?.isHidden = true
        }

        let shownSection = plan.sidePanelFrame == nil ? nil : state.visibleSection
        for (section, view) in contentViews {
            view.isHidden = section != shownSection
        }

        if let frame = plan.dividerFrame {
            let divider = ensureDivider()
            divider.isHidden = false
            // Center a 5 pt hit target over the 2 pt visual divider.
            applyFrame(CGRect(x: frame.minX - 1.5, y: 0, width: 5, height: frame.height), to: divider)
        } else {
            dividerView?.isHidden = true
        }

        let justUnhidTerminal = wasTerminalHidden && !plan.terminalHidden
        wasTerminalHidden = plan.terminalHidden
        performSynchronizedLayout(repaintTerminals: justUnhidTerminal)

        let presentedBrowser = shownSection == .browser ? contentViews[.browser] : nil
        if lastPresentedBrowserView !== presentedBrowser {
            lastPresentedBrowserView = presentedBrowser
            if let presentedBrowser { onBrowserPresented?(presentedBrowser) }
        }
        if lastShownSection != shownSection {
            lastShownSection = shownSection
            onShownSectionChanged?(shownSection)
            if shownSection == .files { onFilesShown?() }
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

    private func ensureCollapsedStrip() -> SidePanelCollapsedStripView {
        if let collapsedStrip { return collapsedStrip }
        let strip = SidePanelCollapsedStripView()
        strip.onActivateSection = { [weak self] section in
            self?.activateTab(section)
            self?.setFull(true)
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
        container.header.onSetFull = { [weak self] in self?.setFull($0) }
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
    private func mountContentView(for section: WorkbenchSection, into container: SectionContainerView) {
        guard let content = contentViews[section] else {
            container.clearMountedView(onUnmount: unmountHandler)
            return
        }
        container.mount(content, onUnmount: unmountHandler)
    }

    private var unmountHandler: (NSView) -> Void {
        { [weak self] view in
            guard let self else { return }
            if let browser = view as? BrowserPaneView, let onParkBrowserView {
                onParkBrowserView(browser)
            } else if contentViews.contains(where: { $0.key.isShared && $0.value === view }) {
                // Automations keeps watching for finished runs while another section shows.
                view.isHidden = true
            } else {
                view.removeFromSuperview()
            }
        }
    }

    private func ensureDivider() -> WorkbenchDividerView {
        if let dividerView { return dividerView }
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
        dividerView = divider
        return divider
    }

    // MARK: - Test/Debug Accessors

    var sidePanelViewForTesting: NSView? { sidePanelContainer }
    var collapsedStripViewForTesting: NSView? { collapsedStrip }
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

    /// Does nothing when `view` is the mounted one.
    func mount(_ view: NSView, onUnmount: (NSView) -> Void) {
        if mountedView !== view { clearMountedView(onUnmount: onUnmount) }
        if view.superview !== contentSlot {
            view.removeFromSuperview()
            view.translatesAutoresizingMaskIntoConstraints = false
            contentSlot.addSubview(view)
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: contentSlot.topAnchor),
                view.leadingAnchor.constraint(equalTo: contentSlot.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: contentSlot.trailingAnchor),
                view.bottomAnchor.constraint(equalTo: contentSlot.bottomAnchor),
            ])
        }
        view.isHidden = false
        mountedView = view
    }

    func clearMountedView(onUnmount: (NSView) -> Void) {
        if let mountedView, mountedView.superview === contentSlot { onUnmount(mountedView) }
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

/// Draggable divider between the terminals and the side panel.
@MainActor
private final class WorkbenchDividerView: NSView {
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
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func mouseDown(with event: NSEvent) {
        guard let container = containerView else { return }
        dragStartX = event.locationInWindow.x
        dragStartSideWidth = max(0, container.bounds.width - frame.midX)
    }

    override func mouseDragged(with event: NSEvent) {
        // Dragging the side panel's left edge leftward widens the panel.
        let delta = dragStartX - event.locationInWindow.x
        onResizeSidePanel?(dragStartSideWidth + delta)
    }
}
