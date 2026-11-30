import AppKit
import Combine
import KouenCore
import KouenIPC
import SwiftUI

public struct AgentSessionHistoryView: View {
    @ObservedObject var model: AgentSessionHistoryModel
    var onResume: ((AgentSessionRecord) -> Void)?
    var onHandoff: ((AgentSessionRecord, AgentKind) -> Void)?
    var onGoToTab: ((AgentSessionRecord) -> Void)?
    var isVisible: () -> Bool

    @FocusState private var isSearchFocused: Bool
    @State private var isManagingAgentShortcuts = false

    public init(
        model: AgentSessionHistoryModel,
        onResume: ((AgentSessionRecord) -> Void)? = nil,
        onHandoff: ((AgentSessionRecord, AgentKind) -> Void)? = nil,
        onGoToTab: ((AgentSessionRecord) -> Void)? = nil,
        isVisible: @escaping () -> Bool = { true }
    ) {
        self.model = model
        self.onResume = onResume
        self.onHandoff = onHandoff
        self.onGoToTab = onGoToTab
        self.isVisible = isVisible
    }

    public var body: some View {
        let c = KouenDesign.chrome
        let visible = isVisible()
        VStack(spacing: 0) {
            // Search bar on top
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(KouenDesign.Typography.SUI.history(.body))
                    .foregroundStyle(Color(nsColor: c.textTertiary))
                TextField(HistoryStrings.searchPlaceholder, text: $model.searchQuery)
                    .textFieldStyle(.plain)
                    .font(KouenDesign.Typography.SUI.history(.body))
                    .focused($isSearchFocused)
                if !model.searchQuery.isEmpty {
                    Button {
                        model.searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(KouenDesign.Typography.SUI.history(.label))
                            .foregroundStyle(Color(nsColor: c.textTertiary))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color(nsColor: c.surfaceElevated))
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(Color(nsColor: c.border), lineWidth: 1)
            )
            .padding(.horizontal, KouenDesign.Spacing.sm)
            .padding(.top, KouenDesign.Spacing.sm)
            .padding(.bottom, KouenDesign.Spacing.xs)

            // Scope selector follows the active workspace, project, or full history index.
            Picker(HistoryStrings.scopePicker, selection: $model.selectedScope) {
                ForEach(HistoryScope.allCases) { scope in
                    Text(HistoryStrings.scopeTitle(scope)).tag(scope)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, KouenDesign.Spacing.sm)
            .padding(.bottom, KouenDesign.Spacing.xs)

            // Compact multi-select agent filter
            agentFilterMenu
                .padding(.horizontal, KouenDesign.Spacing.sm)
                .padding(.bottom, KouenDesign.Spacing.xs)

            // Sub-header with count and refresh
            subHeaderView
                .padding(.horizontal, KouenDesign.Spacing.sm)
                .padding(.bottom, KouenDesign.Spacing.xs)

            Divider()
                .overlay(Color(nsColor: c.border))

            // Sessions List
            if model.isLoading && model.records.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    ProgressView()
                        .controlSize(.small)
                    Text(HistoryStrings.scanningTranscripts)
                        .font(KouenDesign.Typography.SUI.history(.body))
                        .foregroundStyle(Color(nsColor: c.textTertiary))
                    Spacer()
                }
            } else if model.filteredRecords.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "clock.arrow.circlepath")
                        .font(KouenDesign.Typography.SUI.history(.display))
                        .foregroundStyle(Color(nsColor: c.textTertiary))
                    Text(emptyStateTitle)
                        .font(KouenDesign.Typography.SUI.history(.body, weight: .medium))
                        .foregroundStyle(Color(nsColor: c.textSecondary))
                    if !model.searchQuery.isEmpty || model.selectedScope != .repo || !model.selectedAgents.isEmpty {
                        HStack(spacing: 8) {
                            if !model.searchQuery.isEmpty {
                                Button(HistoryStrings.clearSearch) { model.searchQuery = "" }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(Color(nsColor: c.accent))
                            }
                            Button(HistoryStrings.resetFilters) {
                                model.searchQuery = ""
                                model.selectedScope = .repo
                                model.selectedAgents.removeAll()
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(Color(nsColor: c.accent))
                        }
                        .font(KouenDesign.Typography.SUI.history(.label))
                    }
                    if model.records.isEmpty && model.searchQuery.isEmpty {
                        // Cloud Agents started on the web leave no local transcript to scan (P55).
                        Text(HistoryStrings.cloudAgentsNote)
                            .font(KouenDesign.Typography.SUI.history(.label))
                            .foregroundStyle(Color(nsColor: c.textTertiary))
                    }
                    Spacer()
                }
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(model.groupedRecords) { group in
                                historySection(group: group)
                            }
                            if model.hasMoreToLoad {
                                Button {
                                    model.loadMore()
                                } label: {
                                    Text(HistoryStrings.loadMore)
                                        .font(KouenDesign.Typography.SUI.history(.body, weight: .medium))
                                        .foregroundStyle(Color(nsColor: c.textSecondary))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 6)
                                        .background(Color(nsColor: c.surfaceElevated))
                                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, KouenDesign.Spacing.sm)
                        .padding(.vertical, KouenDesign.Spacing.sm)
                    }
                    .onChange(of: model.selectedIndex) { _, newIndex in
                        let list = model.displayRecords
                        if newIndex >= 0 && newIndex < list.count {
                            withAnimation(.easeInOut(duration: 0.1)) {
                                proxy.scrollTo(list[newIndex].id, anchor: .center)
                            }
                        }
                    }
                }
            }

            // Footer bar
            Divider()
                .overlay(Color(nsColor: c.border))
            footerView
                .padding(.horizontal, KouenDesign.Spacing.sm)
                .padding(.vertical, 5)
        }
        .task(id: visible) {
            guard visible else { return }
            await model.watchLiveHistory()
        }
        .onKeyPress(.upArrow) {
            model.moveSelection(by: -1)
            return .handled
        }
        .onKeyPress(.downArrow) {
            model.moveSelection(by: 1)
            return .handled
        }
        .onKeyPress(.return, phases: .down) { press in
            guard let selected = model.selectedRecord else { return .ignored }
            if press.modifiers.contains(.option) {
                showOptionMenu(for: selected)
                return .handled
            } else {
                triggerPrimaryAction(for: selected)
                return .handled
            }
        }
    }

    // MARK: - Agent Filter Menu
    @ViewBuilder
    private var agentFilterMenu: some View {
        let c = KouenDesign.chrome
        HStack(spacing: 4) {
            agentFilterChip(title: HistoryStrings.allAgents, kind: nil)
                .fixedSize()

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(model.agentShortcutKinds, id: \.self) { kind in
                        agentFilterChip(title: kind.filterChipName, kind: kind)
                    }
                }
                .padding(.horizontal, 1)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .layoutPriority(0)

            Menu {
                ForEach(AgentKind.allCases.filter { !model.agentShortcutKinds.contains($0) }, id: \.self) { kind in
                    Button {
                        model.toggleAgentFilter(kind)
                    } label: {
                        Label(kind.displayName, systemImage: model.selectedAgents.contains(kind) ? "checkmark" : "circle")
                    }
                }

                Divider()

                Button {
                    isManagingAgentShortcuts = true
                } label: {
                    Label(HistoryStrings.manageShortcutsMenu, systemImage: "slider.horizontal.3")
                }
            } label: {
                HStack(spacing: 4) {
                    Text(HistoryStrings.more)
                    Image(systemName: "chevron.down")
                        .font(KouenDesign.Typography.SUI.history(.micro, weight: .semibold))
                }
                .font(KouenDesign.Typography.SUI.history(.label, weight: .medium))
                .foregroundStyle(Color(nsColor: c.textSecondary))
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(Color(nsColor: c.surfaceElevated))
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color(nsColor: c.border), lineWidth: 1))
                .contentShape(Rectangle())
            }
            .fixedSize()
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .help(HistoryStrings.moreFiltersHelp)
        }
        .accessibilityElement(children: .contain)
        .popover(isPresented: $isManagingAgentShortcuts, arrowEdge: .bottom) {
            AgentSessionShortcutManagerView(model: model) {
                isManagingAgentShortcuts = false
            }
        }
    }

    private func agentFilterChip(title: String, kind: AgentKind?) -> some View {
        let c = KouenDesign.chrome
        let isSelected = kind.map { model.selectedAgents.contains($0) } ?? model.selectedAgents.isEmpty
        let tint = kind.flatMap { NSColor.fromHex($0.dotHex) } ?? c.accent

        return Button {
            if let kind {
                model.toggleAgentFilter(kind)
            } else {
                model.selectedAgents.removeAll()
            }
        } label: {
            HStack(spacing: 4) {
                if let kind {
                    Image(nsImage: AgentIconRenderer.templateOrMonogramImage(for: kind, size: 9))
                        .resizable()
                        .frame(width: 9, height: 9)
                        .foregroundStyle(Color(nsColor: tint))
                }
                Text(title)
                    .font(KouenDesign.Typography.SUI.history(.label, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(Color(nsColor: isSelected ? c.textPrimary : c.textSecondary))
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(isSelected ? Color(nsColor: tint).opacity(0.14) : Color(nsColor: c.surfaceElevated))
            .clipShape(Capsule())
            .overlay(Capsule().stroke(isSelected ? Color(nsColor: tint).opacity(0.55) : Color(nsColor: c.border), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help(HistoryStrings.filterChipHelp(agentName: kind?.displayName))
    }

    private var emptyStateTitle: String {
        if !model.searchQuery.isEmpty { return HistoryStrings.noMatchSearch }
        if !model.selectedAgents.isEmpty || model.selectedScope != .repo { return HistoryStrings.noMatchFilters }
        return HistoryStrings.noHistory
    }

    // MARK: - Sub-header
    @ViewBuilder
    private var subHeaderView: some View {
        let c = KouenDesign.chrome
        HStack(alignment: .center) {
            Text(historyCountText)
                .font(KouenDesign.Typography.SUI.history(.label))
                .foregroundStyle(Color(nsColor: c.textTertiary))
                .lineLimit(1)
                .help(HistoryStrings.countsHelp)
            Spacer()
            Button {
                model.refresh(force: true)
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(KouenDesign.Typography.SUI.history(.label, weight: .medium))
                    .foregroundStyle(Color(nsColor: c.textSecondary))
            }
            .buttonStyle(.plain)
            .help(HistoryStrings.refreshHelp)
        }
    }

    private var historyCountText: String {
        if model.isLoading { return HistoryStrings.scanningIncomplete }
        if model.isSearching { return HistoryStrings.searching }
        if !model.searchQuery.isEmpty {
            return HistoryStrings.sessionsOf(model.filteredRecords.count, model.searchableRecordsCount)
        }
        return HistoryStrings.sessionsOf(model.windowedRecords.count, model.filteredRecords.count)
    }

    // MARK: - Section
    @ViewBuilder
    private func historySection(group: AgentSessionHistoryModel.Section) -> some View {
        let c = KouenDesign.chrome
        let isCollapsed = model.collapsedSections.contains(group.id)

        VStack(spacing: 3) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    model.toggleSectionCollapse(id: group.id)
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(KouenDesign.Typography.SUI.history(.micro, weight: .semibold))
                        .foregroundStyle(Color(nsColor: c.textTertiary))
                    Text(group.title.uppercased())
                        .lineLimit(1)
                        .help(group.projectRoot ?? group.title)
                        .font(KouenDesign.Typography.SUI.history(.label, weight: .bold))
                        .foregroundStyle(Color(nsColor: c.textTertiary))
                    Spacer()
                    Text(String(group.records.count))
                        .font(KouenDesign.Typography.SUI.history(.caption, weight: .medium))
                        .foregroundStyle(Color(nsColor: c.textTertiary))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color(nsColor: c.surfaceElevated))
                        .clipShape(Capsule())
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, 3)

            if !isCollapsed {
                LazyVStack(spacing: 4) {
                    ForEach(group.records) { record in
                        sessionRow(record: record)
                    }
                }
            }
        }
    }

    // MARK: - Footer
    @ViewBuilder
    private var footerView: some View {
        let c = KouenDesign.chrome
        let totalCount = model.displayRecords.count
        let countText = HistoryStrings.footerCount(totalCount, allRepos: model.selectedScope == .all)

        HStack {
            Text(countText)
                .font(KouenDesign.Typography.SUI.history(.label))
                .foregroundStyle(Color(nsColor: c.textTertiary))
            Spacer()
            Text(HistoryStrings.footerHints)
                .font(KouenDesign.Typography.SUI.history(.label))
                .foregroundStyle(Color(nsColor: c.textTertiary))
        }
    }

    // MARK: - Compact Row
    @ViewBuilder
    private func sessionRow(record: AgentSessionRecord) -> some View {
        let c = KouenDesign.chrome
        let isSelected = model.selectedRecordID == record.id
        let isLive = record.liveStatus != nil || record.placement == .cloud || record.placement == .background || record.placement == .remoteControl
        let showRepo = !model.searchQuery.isEmpty
        let isNotMainBranch = record.gitBranch != nil && !record.gitBranch!.isEmpty && record.gitBranch != "main" && record.gitBranch != "master"

        VStack(alignment: .leading, spacing: 3) {
            Button {
                if let idx = model.displayRecords.firstIndex(where: { $0.id == record.id }) {
                    model.selectedIndex = idx
                }
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    // Line 1: Title
                    highlightedText(
                        record.title.isEmpty ? HistoryStrings.untitledSession : record.title,
                        query: model.searchQuery,
                        baseColor: isSelected ? c.textPrimary : c.textSecondary,
                        highlightColor: NSColor.controlAccentColor,
                        fontSize: 11,
                        weight: isSelected ? .semibold : .medium
                    )
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)

                    // Line 2: Metadata (agent · live · msgs · age · repo · branch)
                    HStack(spacing: 4) {
                        AgentBadgeView(kind: record.agentKind, iconSize: 10, fontSize: 8.5, showName: false)

                        if let tag = record.surfaceTag {
                            Text(tag)
                                .font(KouenDesign.Typography.SUI.history(.micro, weight: .semibold))
                                .padding(.horizontal, 3)
                                .padding(.vertical, 1)
                                .background(Color(nsColor: c.surfaceElevated))
                                .cornerRadius(3)
                                .foregroundStyle(Color(nsColor: c.textSecondary))
                        }

                        if isLive {
                            HStack(spacing: 2) {
                                Circle()
                                    .fill(Color(nsColor: c.success))
                                    .frame(width: 5, height: 5)
                                Text(HistoryStrings.live)
                                    .font(KouenDesign.Typography.SUI.history(.caption, weight: .medium))
                                    .foregroundStyle(Color(nsColor: c.success))
                            }
                            Text(HistoryStrings.separator)
                                .font(KouenDesign.Typography.SUI.history(.micro))
                                .foregroundStyle(Color(nsColor: c.textTertiary))
                        }

                        Text(HistoryStrings.messages(record.messageCount))
                            .font(KouenDesign.Typography.SUI.history(.caption))
                            .foregroundStyle(Color(nsColor: c.textTertiary))

                        Text(HistoryStrings.separator)
                            .font(KouenDesign.Typography.SUI.history(.micro))
                            .foregroundStyle(Color(nsColor: c.textTertiary))

                        Text(relativeDate(record.updatedAt))
                            .font(KouenDesign.Typography.SUI.history(.caption))
                            .foregroundStyle(Color(nsColor: c.textTertiary))

                        if !record.worktreeAvailable {
                            Text(HistoryStrings.separator)
                                .font(KouenDesign.Typography.SUI.history(.micro))
                                .foregroundStyle(Color(nsColor: c.textTertiary))
                            Text(HistoryStrings.worktreeUnavailable)
                                .font(KouenDesign.Typography.SUI.history(.caption, weight: .medium))
                                .foregroundStyle(Color(nsColor: c.danger))
                        }

                        if showRepo {
                            Text(HistoryStrings.separator)
                                .font(KouenDesign.Typography.SUI.history(.micro))
                                .foregroundStyle(Color(nsColor: c.textTertiary))
                            highlightedText(
                                model.projectName(for: record.projectPath),
                                query: model.searchQuery,
                                baseColor: c.textSecondary,
                                highlightColor: NSColor.controlAccentColor,
                                fontSize: 9,
                                weight: .regular
                            )
                            .lineLimit(1)
                        }

                        if isNotMainBranch, let branch = record.gitBranch {
                            Text(HistoryStrings.separator)
                                .font(KouenDesign.Typography.SUI.history(.micro))
                                .foregroundStyle(Color(nsColor: c.textTertiary))
                            HStack(spacing: 2) {
                                Image(systemName: "arrow.triangle.branch")
                                    .font(KouenDesign.Typography.SUI.history(.micro))
                                highlightedText(
                                    branch,
                                    query: model.searchQuery,
                                    baseColor: c.textTertiary,
                                    highlightColor: NSColor.controlAccentColor,
                                    fontSize: 9,
                                    weight: .regular
                                )
                                .lineLimit(1)
                            }
                            .foregroundStyle(Color(nsColor: c.textTertiary))
                        }

                        if model.isSemanticMatch(for: record) {
                            Text(HistoryStrings.separator)
                                .font(KouenDesign.Typography.SUI.history(.micro))
                                .foregroundStyle(Color(nsColor: c.textTertiary))
                            Text(HistoryStrings.semantic)
                                .font(KouenDesign.Typography.SUI.history(.micro, weight: .semibold))
                                .padding(.horizontal, 3.5)
                                .padding(.vertical, 0.5)
                                .background(KouenDesign.Colors.SUI.semantic.opacity(0.18))
                                .foregroundStyle(KouenDesign.Colors.SUI.semantic)
                                .clipShape(RoundedRectangle(cornerRadius: 2.5))
                        }

                        if !model.searchQuery.isEmpty, let loc = model.matchLocation(for: record) {
                            Text(HistoryStrings.separator)
                                .font(KouenDesign.Typography.SUI.history(.micro))
                                .foregroundStyle(Color(nsColor: c.textTertiary))
                            Text(loc.description)
                                .font(KouenDesign.Typography.SUI.history(.caption, weight: .medium))
                                .foregroundStyle(Color(nsColor: KouenDesign.chrome.accent))
                                .lineLimit(1)
                        }

                        Spacer(minLength: 0)
                    }

                    HistorySearchEvidence(
                        query: model.searchQuery,
                        title: record.title,
                        branch: record.gitBranch,
                        repo: model.projectName(for: record.projectPath),
                        agent: record.agentKind.displayName,
                        file: model.matchMetadata(for: record, field: "File"),
                        tool: model.matchMetadata(for: record, field: "Tool"),
                        snippet: model.matchSnippet(for: record),
                        isSemantic: model.isSemanticMatch(for: record)
                    )
                    .task(id: "\(record.id):\(model.searchQuery)") {
                        await model.loadEvidence(for: record)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // Selected Row Details & Actions
            if isSelected {
                VStack(alignment: .leading, spacing: 4) {
                    HistorySessionDetailsView(
                        record: record,
                        projectRoot: model.projectRoot,
                        recoverTurnProjects: model.recoverTurnProjects
                    )

                    HStack(spacing: 0) {
                        Spacer()
                        splitActionButton(for: record, isLive: isLive)
                    }
                }
                .padding(.top, 2)
            }
        }
        .id(record.id)
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(isSelected ? Color(nsColor: KouenDesign.chrome.accent).opacity(0.12) : Color(nsColor: c.surfaceElevated))
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(isSelected ? Color(nsColor: KouenDesign.chrome.accent).opacity(0.4) : Color(nsColor: c.border), lineWidth: 1)
        )
        .contextMenu {
            sessionContextMenuItems(for: record)
        }
    }

    // MARK: - Split Action Button
    @ViewBuilder
    private func splitActionButton(for record: AgentSessionRecord, isLive: Bool) -> some View {
        let mainTitle = isLive ? HistoryStrings.goToTab : HistoryStrings.resume
        let mainIcon = isLive ? "arrow.right.circle.fill" : "play.fill"

        HStack(spacing: 0) {
            // Main button
            Button {
                triggerPrimaryAction(for: record)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: mainIcon)
                        .font(KouenDesign.Typography.SUI.history(.caption))
                    Text(mainTitle)
                        .font(KouenDesign.Typography.SUI.history(.label, weight: .semibold))
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(Color(nsColor: KouenDesign.chrome.accent))
                .foregroundStyle(Color.white)
            }
            .buttonStyle(.plain)
            .disabled(!isLive && !canResume(record))
            .help(!isLive && !canResume(record) ? HistoryStrings.resumeUnavailableHelp : mainTitle)

            Divider()
                .frame(height: 12)
                .overlay(Color.white.opacity(0.3))

            // Caret dropdown menu
            Menu {
                sessionContextMenuItems(for: record)
            } label: {
                Image(systemName: "chevron.down")
                    .font(KouenDesign.Typography.SUI.history(.micro, weight: .bold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 3.5)
                    .background(Color(nsColor: KouenDesign.chrome.accent))
                    .foregroundStyle(Color.white)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
        }
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    @ViewBuilder
    private func sessionContextMenuItems(for record: AgentSessionRecord) -> some View {
        let isLive = record.liveStatus != nil || record.placement == .cloud || record.placement == .background || record.placement == .remoteControl
        let mainTitle = isLive ? HistoryStrings.goToTab : HistoryStrings.resume
        let mainIcon = isLive ? "arrow.right.circle.fill" : "play.fill"
        let candidates = AgentLaunchCommands.configs.keys
            .filter { $0 != .cursor && $0 != record.agentKind }
            .sorted { $0.displayName < $1.displayName }

        Button {
            triggerPrimaryAction(for: record)
        } label: {
            Label(mainTitle, systemImage: mainIcon)
        }
        .disabled(!isLive && !canResume(record))

        if isLive {
            Button {
                onResume?(record)
            } label: {
                Label(HistoryStrings.resumeInNewTab, systemImage: "play.fill")
            }
            .disabled(!canResume(record))
        }

        if !candidates.isEmpty {
            Divider()
            ForEach(candidates, id: \.self) { target in
                Button {
                    onHandoff?(record, target)
                } label: {
                    Text(HistoryStrings.handOff(to: target.displayName))
                }
            }
        }

        Divider()

        if let loc = model.matchLocation(for: record), let turn = loc.turnIndex {
            Button {
                copyResumeCommand(record, turnIndex: turn)
            } label: {
                Label(HistoryStrings.copyCommandForTurn(turn + 1, position: loc.relativePosition), systemImage: "arrow.turn.down.right")
            }
        }

        Button {
            copyResumeCommand(record)
        } label: {
            Label(HistoryStrings.copyResumeCommand, systemImage: "doc.on.doc")
        }

        Button {
            copyToPasteboard(record.id)
        } label: {
            Label(HistoryStrings.copySessionID, systemImage: "number")
        }
    }

    private func showOptionMenu(for record: AgentSessionRecord) {
        let menu = NSMenu(title: HistoryStrings.sessionOptions)
        let isLive = record.liveStatus != nil || record.placement == .cloud || record.placement == .background || record.placement == .remoteControl
        let mainTitle = isLive ? HistoryStrings.goToTab : HistoryStrings.resume
        let mainIcon = isLive ? "arrow.right.circle.fill" : "play.fill"
        let candidates = AgentLaunchCommands.configs.keys
            .filter { $0 != .cursor && $0 != record.agentKind }
            .sorted { $0.displayName < $1.displayName }

        let primaryItem = makeMenuItem(title: mainTitle, systemImage: mainIcon) { [self] in
            self.triggerPrimaryAction(for: record)
        }
        primaryItem.isEnabled = isLive || canResume(record)
        menu.addItem(primaryItem)

        if isLive {
            let resumeItem = makeMenuItem(title: HistoryStrings.resumeInNewTab, systemImage: "play.fill") { [self] in
                self.onResume?(record)
            }
            resumeItem.isEnabled = canResume(record)
            menu.addItem(resumeItem)
        }

        if !candidates.isEmpty {
            menu.addItem(NSMenuItem.separator())
            for target in candidates {
                menu.addItem(makeMenuItem(title: HistoryStrings.handOff(to: target.displayName)) { [self] in
                    self.onHandoff?(record, target)
                })
            }
        }

        menu.addItem(NSMenuItem.separator())
        if let loc = model.matchLocation(for: record), let turn = loc.turnIndex {
            menu.addItem(makeMenuItem(title: HistoryStrings.copyCommandForTurn(turn + 1, position: loc.relativePosition), systemImage: "arrow.turn.down.right") { [self] in
                self.copyResumeCommand(record, turnIndex: turn)
            })
        }
        menu.addItem(makeMenuItem(title: HistoryStrings.copyResumeCommand, systemImage: "doc.on.doc") { [self] in
            self.copyResumeCommand(record)
        })
        // Antigravity 2.0 / summary-only rows have no CLI resume; the ID is what the app needs.
        menu.addItem(makeMenuItem(title: HistoryStrings.copySessionID, systemImage: "number") { [self] in
            self.copyToPasteboard(record.id)
        })

        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    private func makeMenuItem(title: String, systemImage: String? = nil, action: @escaping () -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(HistoryMenuProxy.menuAction(_:)), keyEquivalent: "")
        let proxy = HistoryMenuProxy(action: action)
        item.target = proxy
        item.representedObject = proxy
        if let systemImage, let img = NSImage(systemSymbolName: systemImage, accessibilityDescription: nil) {
            item.image = img
        }
        return item
    }

    private func latestTurnSnippet(for record: AgentSessionRecord) -> String? {
        if let lastTurn = record.latestTurns.last?.content.trimmingCharacters(in: .whitespacesAndNewlines), !lastTurn.isEmpty {
            return lastTurn
        }
        let prompt = record.firstPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return prompt.isEmpty ? nil : prompt
    }

    private func highlightedText(
        _ text: String,
        query: String,
        baseColor: NSColor,
        highlightColor: NSColor = .controlAccentColor,
        fontSize: CGFloat = 11,
        weight: NSFont.Weight = .regular
    ) -> Text {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return Text(text)
        }
        let tokens = trimmed.lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
            .filter { $0.count >= 2 }
        guard !tokens.isEmpty else {
            return Text(text)
        }

        let baseFont = NSFont.systemFont(ofSize: fontSize, weight: weight)
        let boldFont = NSFont.systemFont(ofSize: fontSize, weight: .bold)

        let mas = NSMutableAttributedString(string: text, attributes: [
            .font: baseFont,
            .foregroundColor: baseColor
        ])

        let lower = text.lowercased()
        for token in tokens {
            var searchStart = lower.startIndex
            while searchStart < lower.endIndex,
                  let range = lower.range(of: token, range: searchStart..<lower.endIndex) {
                let nsRange = NSRange(range, in: text)
                mas.addAttributes([
                    .foregroundColor: highlightColor,
                    .font: boldFont
                ], range: nsRange)
                searchStart = range.upperBound
            }
        }

        return Text(AttributedString(mas))
    }

    private func triggerPrimaryAction(for record: AgentSessionRecord) {
        let isLive = record.liveStatus != nil || record.placement == .cloud || record.placement == .background || record.placement == .remoteControl
        if isLive, let onGoToTab {
            onGoToTab(record)
        } else {
            guard canResume(record) else { return }
            onResume?(record)
        }
    }

    private func canResume(_ record: AgentSessionRecord) -> Bool {
        guard record.worktreeAvailable else { return false }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: record.projectPath, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private func copyResumeCommand(_ record: AgentSessionRecord, turnIndex: Int? = nil) {
        let settings = KouenSettings.load()
        let mode = settings.sessionMode(for: record.agentKind)
        let baseCmd = record.effectiveResumeCommand(mode: mode)
        let cmd: String
        if let turnIndex {
            cmd = "\(baseCmd) # turn \(turnIndex + 1)"
        } else {
            cmd = baseCmd
        }
        copyToPasteboard(cmd)
    }

    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func relativeDate(_ date: Date) -> String {
        let interval = Date().timeIntervalSince(date)
        if interval < 60 {
            return "just now"
        } else if interval < 3600 {
            let mins = max(1, Int(interval / 60))
            return "\(mins)m ago"
        } else if interval < 86400 {
            let hours = max(1, Int(interval / 3600))
            return "\(hours)h ago"
        } else {
            let days = max(1, Int(interval / 86400))
            return "\(days)d ago"
        }
    }
}

@MainActor
private final class HistoryMenuProxy: NSObject {
    let action: () -> Void
    init(action: @escaping () -> Void) {
        self.action = action
    }
    @objc func menuAction(_ sender: Any?) {
        action()
    }
}

private extension AgentKind {
    var filterChipName: String {
        switch self {
        case .claudeCode: return HistoryStrings.chipClaude
        case .copilot: return HistoryStrings.chipCopilot
        case .codex: return HistoryStrings.chipCodex
        case .antigravity: return HistoryStrings.chipAntigravity
        default: return displayName
        }
    }
}

