import AppKit
import SwiftUI
import KouenCore

extension Notification.Name {
    static let openNewTabAgentPicker = Notification.Name("kouen.openNewTabAgentPicker")
    /// `:board`
    static let openNeedYouPanel = Notification.Name("kouen.openNeedYouPanel")
    static let registerProjectFromPicker = Notification.Name("kouen.registerProjectFromPicker")
}

// SwiftUI 5.1+ also exports `Tab` (TabView content). Disambiguate.
typealias Tab = KouenIPC.Tab

@MainActor
protocol TerminalTabBarDelegate: AnyObject {
    func tabBarDidRequestNewTab()
    func tabBarDidRequestAgentPicker()
    func tabBarDidRequestRename(tabID: TabID)
}

extension TerminalTabBarDelegate {
    func tabBarDidRequestAgentPicker() {}
    func tabBarDidRequestRename(tabID: TabID) {}
}

enum TabContextCommand {
    case close
    case closeOthers
    case rename
    case splitHorizontal
    case splitVertical
    case togglePersistent
}

@MainActor
@Observable
final class TerminalTabBarModel {
    var tabs: [Tab] = []
    var activeTabID: TabID?
    var activeSessionID: SessionID?
    var sessions: [SessionGroup] = []
    var leadingInset: CGFloat = 0
    var trailingInset: CGFloat = 0
    var chromeEpoch: Int = 0
    var showAgentPicker = false
    var pickerSelection = NewTabAgentPickerLogic.Selection()
    var pickerRepoRoot: String?
    var pickerCWD: String = ""
    var taskRefreshWorkspaces: [Workspace]?
    var taskRefreshToken = UUID()
    let needYouModel = NeedYouModel.live()
    @ObservationIgnored let taskRequests = TaskDaemonBridge.SessionTaskRequests()
    @ObservationIgnored private var taskRefreshTask: Task<Void, Never>?

    @ObservationIgnored weak var delegate: TerminalTabBarDelegate?

    func scheduleTaskRefresh() {
        taskRefreshTask?.cancel()
        taskRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled, let self else { return }
            self.taskRefreshToken = UUID()
            self.taskRefreshTask = nil
        }
    }
}

@MainActor
final class TerminalTabBarView: NSView {
    private let model: TerminalTabBarModel
    private let hostingView: NSHostingView<SessionTitleBarBody>

    weak var delegate: TerminalTabBarDelegate? {
        get { model.delegate }
        set { model.delegate = newValue }
    }

    var leadingInset: CGFloat {
        get { model.leadingInset }
        set { model.leadingInset = newValue }
    }

    var trailingInset: CGFloat {
        get { model.trailingInset }
        set { model.trailingInset = newValue }
    }

    init() {
        let model = TerminalTabBarModel()
        self.model = model
        self.hostingView = NSHostingView(rootView: SessionTitleBarBody(model: model))
        super.init(frame: .zero)
        setup()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError()
    }

    override var mouseDownCanMoveWindow: Bool { true }

    override func mouseUp(with event: NSEvent) {
        if zoomWindowIfDoubleClick(event) { return }
        super.mouseUp(with: event)
    }

    /// Loads start here, where the tab list changes, never from a SwiftUI body.
    private func refreshAgentTitles() {
        let snapshot = SessionCoordinator.shared.snapshot
        AgentTaskTitleStore.shared.refresh(
            tabs: snapshot.workspaces.flatMap(\.sessions).flatMap(\.tabs))
        model.needYouModel.update(from: snapshot)
        let sessions = snapshot.activeWorkspace?.sessions ?? []
        if model.sessions != sessions { model.sessions = sessions }
    }

    func reload(tabs: [Tab], activeTabID: TabID?, activeSessionID: SessionID? = nil) {
        refreshAgentTitles()
        if model.tabs != tabs { model.tabs = tabs }
        if model.activeTabID != activeTabID { model.activeTabID = activeTabID }
        if model.activeSessionID != activeSessionID { model.activeSessionID = activeSessionID }
    }

    func refreshMetadata(tabs: [Tab], activeTabID: TabID?, activeSessionID: SessionID? = nil) {
        refreshAgentTitles()
        let currentIDs = model.tabs.map(\.id)
        let newIDs = tabs.map(\.id)
        if currentIDs != newIDs {
            reload(tabs: tabs, activeTabID: activeTabID, activeSessionID: activeSessionID)
            return
        }

        // `isStableEqual` ignores pane recovery records, so compare the agent sessions too.
        guard !tabs.isStableEqual(to: model.tabs)
            || tabs.map(SessionNameLogic.agentSession) != model.tabs.map(SessionNameLogic.agentSession)
            || activeTabID != model.activeTabID
            || activeSessionID != model.activeSessionID
        else {
            return
        }

        if model.tabs != tabs { model.tabs = tabs }
        if model.activeTabID != activeTabID { model.activeTabID = activeTabID }
        if model.activeSessionID != activeSessionID { model.activeSessionID = activeSessionID }
    }

    private var heightConstraint: NSLayoutConstraint?

    func applyChrome() {
        KouenDesign.applyTabBarChrome(to: self)
        updateTrafficLightClearance()
        model.chromeEpoch += 1
    }

    func updateTrafficLightClearance() {
        let h = KouenDesign.tabBarHeight
        if heightConstraint?.constant != h {
            heightConstraint?.constant = h
        }
    }

    func setLeadingInset(_ inset: CGFloat) {
        leadingInset = inset
    }

    private func setup() {
        wantsLayer = true
        KouenDesign.applyTabBarChrome(to: self)
        // The row sits under the title bar on purpose. Counting that as a safe area makes the row too
        // high, or draws its content higher than the sidebar's buttons.
        hostingView.safeAreaRegions = []
        hostingView.sizingOptions = []
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hostingView)

        let height = heightAnchor.constraint(equalToConstant: KouenDesign.tabBarHeight)
        height.priority = .defaultHigh
        heightConstraint = height

        NSLayoutConstraint.activate([
            hostingView.leadingAnchor.constraint(equalTo: leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: trailingAnchor),
            hostingView.topAnchor.constraint(equalTo: topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: bottomAnchor),
            height,
        ])
    }
}

@MainActor
struct TabBarNewTabControls: View {
    var model: TerminalTabBarModel
    private let buttonSize: CGFloat = 24

    var body: some View {
        HStack(spacing: 0) {
            Button {
                if NSEvent.modifierFlags.contains(.option) {
                    openAgentPicker()
                } else {
                    model.delegate?.tabBarDidRequestNewTab()
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 22, height: buttonSize)
            }
            .buttonStyle(TabBarIconButtonStyle())
            .help("New tab (Option-click for agent)")
            .accessibilityIdentifier("btn_newTab_tabBar")

            Button {
                openAgentPicker()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .frame(width: 16, height: buttonSize)
            }
            .buttonStyle(TabBarIconButtonStyle())
            .help("New tab with agent...")
            .popover(
                isPresented: Binding(
                    get: { model.showAgentPicker },
                    set: { model.showAgentPicker = $0 }
                ),
                arrowEdge: .bottom
            ) {
                NewTabAgentPickerView(
                    selection: Binding(
                        get: { model.pickerSelection },
                        set: { model.pickerSelection = $0 }
                    ),
                    repoRoot: model.pickerRepoRoot,
                    onLaunch: { selection in
                        model.showAgentPicker = false
                        if let projectPath = selection.projectPath, !projectPath.isEmpty {
                            NotificationCenter.default.post(
                                name: .registerProjectFromPicker,
                                object: nil,
                                userInfo: ["path": projectPath]
                            )
                        }
                        let coord = SessionCoordinator.shared
                        guard let wsID = coord.snapshot.activeWorkspaceID else { return }
                        let plan = NewTabAgentPickerLogic.makePlan(
                            selection,
                            cwd: model.pickerCWD,
                            repoRoot: model.pickerRepoRoot,
                            settings: coord.settings
                        )
                        coord.launchAgentTab(plan: plan, workspaceID: wsID)
                    },
                    onCancel: {
                        model.showAgentPicker = false
                    },
                    onBrowseComplete: {
                        model.showAgentPicker = true
                    }
                )
            }
            .onReceive(NotificationCenter.default.publisher(for: .openNewTabAgentPicker)) { _ in
                openAgentPicker()
            }
        }
    }

    private func openAgentPicker() {
        let coord = SessionCoordinator.shared
        let cwd = coord.activeTabCWD ?? coord.settings.defaultCWD
        model.pickerSelection = NewTabAgentPickerDefaults.load(agents: NewTabAgentPickerLogic.agentChoices())
        model.pickerCWD = cwd
        model.pickerRepoRoot = nil
        model.showAgentPicker = true
        Task.detached(priority: .userInitiated) {
            let root = WorktreeManager().repoRoot(for: cwd)
            await MainActor.run {
                model.pickerRepoRoot = root
            }
        }
    }
}

@MainActor
struct TabBarIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Color(KouenDesign.chrome.textSecondary))
            .background(
                Circle()
                    .fill(configuration.isPressed ? Color(KouenDesign.chrome.iconHoverFill).opacity(0.85) : Color.clear)
            )
            .contentShape(Circle())
    }
}

enum TabMenuSplitAction {
    case right
    case down

    var direction: SplitDirection {
        switch self {
        case .right: return .horizontal
        case .down: return .vertical
        }
    }
}

@MainActor
func tabSessionName(
    _ tab: Tab,
    manuallyRenamedTabIDs: Set<TabID> = SessionCoordinator.shared.manuallyRenamedTabIDs,
    titles: AgentTaskTitleStore = .shared
) -> SessionName {
    SessionNameLogic.name(for: tab, isUserNamed: manuallyRenamedTabIDs.contains(tab.id), agentTitle: titles.title(for: tab))
}

@MainActor
func tabDisplayTitle(_ tab: Tab, manuallyRenamedTabIDs: Set<TabID> = SessionCoordinator.shared.manuallyRenamedTabIDs) -> String {
    tabSessionName(tab, manuallyRenamedTabIDs: manuallyRenamedTabIDs).title
}

func tabStatusHelp(for status: TabStatus) -> String {
    switch status {
    case .idle:
        return "Idle"
    case .waiting:
        return "Waiting"
    case .running:
        return "Running"
    case .done:
        return "Done"
    case .error:
        return "Error"
    }
}
