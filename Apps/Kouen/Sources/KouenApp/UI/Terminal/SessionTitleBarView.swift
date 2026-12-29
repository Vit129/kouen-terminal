import AppKit
import KouenCore
import KouenIPC
import SwiftUI

/// What the title bar of the session-first layout says about the current session.
struct SessionTitleBarContent: Equatable {
    let tabID: TabID
    let sessionID: SessionID?
    let status: TabStatus
    let name: String
    /// Project and branch.
    let detail: String?
    let isPinned: Bool
    let subagentCount: Int
    let notificationText: String?

    /// Nil without a current session. `tabs` are one per session, each carrying its session's status.
    @MainActor
    init?(tabs: [Tab], activeTabID: TabID?, sessions: [SessionGroup], name: (Tab) -> SessionName) {
        guard let tab = tabs.first(where: { $0.id == activeTabID }) else { return nil }
        let session = sessions.first { $0.tabs.contains { $0.id == tab.id } }
        let sessionName = name(tab)
        tabID = tab.id
        sessionID = session?.id
        status = tab.status
        self.name = sessionName.title
        detail = sessionName.subtitle
        isPinned = session.map(SidebarSessionRowMenu.isPinned) ?? tab.persistent
        subagentCount = tab.subagents?.count ?? 0
        notificationText = tab.notificationText
    }
}

/// Stands where the tab strip was: the sidebar is the only session list.
@MainActor
struct SessionTitleBarBody: View {
    var model: TerminalTabBarModel
    private let resourcePoller = PaneResourcePoller.shared
    private let edgeInset: CGFloat = 10

    @State private var tasks: [TaskSummary] = []
    @State private var showsMCPBadge = false
    /// Too narrow for a search field between the title and the buttons.
    @State private var isCompact = false
    private static let compactWidth: CGFloat = 960

    var body: some View {
        let _ = model.chromeEpoch
        let c = KouenDesign.chrome
        let content = SessionTitleBarContent(
            tabs: model.tabs,
            activeTabID: model.activeTabID,
            sessions: model.sessions,
            name: { tabSessionName($0) }
        )
        let lastMCPControlAt = model.tabs.first { $0.id == model.activeTabID }?.lastMCPControlAt

        // Two equal sides keep the search field in the middle, whatever the session is called.
        HStack(spacing: KouenDesign.Spacing.xs) {
            HStack(spacing: KouenDesign.Spacing.xs) {
                Color.clear
                    .frame(width: edgeInset + model.leadingInset)

                if let content {
                    title(content)
                }

                TabBarNewTabControls(model: model)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // A narrow window keeps the search button beside the window controls.
            if !isCompact { TitleBarSearchField() }

            HStack(spacing: KouenDesign.Spacing.xs) {
                if let summary = model.activeSessionID.flatMap({ resourcePoller.summary(for: $0) }) {
                    SidebarSessionResourceView(summary: summary, textTertiary: c.textTertiary)
                }

                // Always there, and before the buttons: a longer count must not push them.
                NeedYouPanelView(model: model.needYouModel, isAlwaysShown: true)

                SessionTitleBarActions(tabID: content?.tabID, status: content?.status)

                Color.clear
                    .frame(width: max(0, edgeInset + model.trailingInset))
            }
            .frame(maxWidth: isCompact ? nil : .infinity, alignment: .trailing)
            .layoutPriority(isCompact ? 1 : 0)
        }
        .onGeometryChange(for: Bool.self) { $0.size.width < Self.compactWidth } action: { isCompact = $0 }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color(c.border))
                .frame(height: 1)
        }
        .ignoresSafeArea()
        .task(id: lastMCPControlAt) { await updateMCPBadge(lastAt: lastMCPControlAt) }
        .task(id: TaskReload(sessionID: content?.sessionID, refresh: model.taskRefreshToken)) {
            await updateTasks(sessionID: content?.sessionID)
        }
        .onReceive(NotificationCenter.default.publisher(for: NotificationBus.shared.snapshotChanged)) { _ in
            let workspaces = SessionCoordinator.shared.snapshot.workspaces
            model.needYouModel.update(from: SessionCoordinator.shared.snapshot)
            guard model.taskRefreshWorkspaces != workspaces else { return }
            model.taskRefreshWorkspaces = workspaces
            model.scheduleTaskRefresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NotificationBus.shared.tasksChanged)) { _ in
            model.scheduleTaskRefresh()
        }
    }

    private func title(_ content: SessionTitleBarContent) -> some View {
        let c = KouenDesign.chrome
        return HStack(spacing: KouenDesign.Spacing.sm) {
            Group {
                if content.status == .waiting {
                    AttentionBeaconDotView(isWaiting: true, color: tabStatusColor(for: content.status))
                        .help(content.notificationText.map { "Waiting: \($0)" } ?? tabStatusHelp(for: content.status))
                } else {
                    Circle()
                        .fill(Color(tabStatusColor(for: content.status)))
                        .help(tabStatusHelp(for: content.status))
                }
            }
            .frame(width: KouenDesign.Spacing.sm, height: KouenDesign.Spacing.sm)

            Text(content.name)
                .font(KouenDesign.Typography.SUI.bodyStrong)
                .foregroundStyle(Color(c.textPrimary))
                .lineLimit(1)
                .layoutPriority(1)

            if let detail = content.detail {
                Text(detail)
                    .font(KouenDesign.Typography.SUI.caption)
                    .foregroundStyle(Color(c.textTertiary))
                    .lineLimit(1)
            }

            badges(content)
        }
        .contentShape(Rectangle())
        .help([content.name, content.detail].compactMap(\.self).joined(separator: "\n"))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("title_currentSession_titleBar")
        .onTapGesture(count: 2) {
            model.delegate?.tabBarDidRequestRename(tabID: content.tabID)
        }
        .contextMenu {
            SidebarSessionMenuItems(sessionID: content.sessionID, sessions: model.sessions)
        }
    }

    /// What a tab pill showed that the sidebar row does not.
    @ViewBuilder
    private func badges(_ content: SessionTitleBarContent) -> some View {
        let c = KouenDesign.chrome
        if content.subagentCount > 0 {
            Text("+\(content.subagentCount)")
                .font(KouenDesign.Typography.SUI.caption2)
                .foregroundStyle(Color(c.accent))
                .help("\(content.subagentCount) subagents")
        }
        if showsMCPBadge {
            Text("MCP")
                .font(KouenDesign.Typography.SUI.caption2)
                .foregroundStyle(Color(c.accent))
                .help("Controlled through MCP just now")
        }
        if !tasks.isEmpty {
            HStack(spacing: KouenDesign.Spacing.xxs) {
                Image(systemName: "checklist")
                Text("\(tasks.filter(\.done).count)/\(tasks.count)")
                    .monospacedDigit()
            }
            .font(KouenDesign.Typography.SUI.caption2)
            .foregroundStyle(Color(nsColor: tasks.aggregateBoardStatus.color))
            .help(tasks.taskTooltipSummary)
        }
        if content.isPinned {
            Image(systemName: "pin.fill")
                .font(KouenDesign.Typography.SUI.caption2)
                .foregroundStyle(Color(c.accent))
                .help("Pinned: kept running after quit")
        }
    }

    private struct TaskReload: Equatable {
        let sessionID: SessionID?
        let refresh: UUID
    }

    private func updateTasks(sessionID: SessionID?) async {
        guard let sessionID else {
            tasks = []
            return
        }
        let updated = await model.taskRequests.list(sessionID: sessionID, refresh: model.taskRefreshToken) {
            await TaskDaemonBridge.list(sessionID: sessionID)
        }
        guard !Task.isCancelled else { return }
        tasks = updated
    }

    /// The badge lasts five seconds after the last MCP control, as it did on the tab pill.
    private func updateMCPBadge(lastAt: Date?) async {
        let remaining = lastAt.map { 5 - Date().timeIntervalSince($0) } ?? 0
        showsMCPBadge = remaining > 0
        guard remaining > 0 else { return }
        do {
            try await Task.sleep(for: .seconds(remaining))
        } catch {
            return
        }
        showsMCPBadge = false
    }
}
