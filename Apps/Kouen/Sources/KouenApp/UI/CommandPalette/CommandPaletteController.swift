import AppKit
import SwiftUI
import KouenCore
import KouenLSP
import KouenTerminalKit

/// One row in the palette — title + subtitle + SF Symbol + optional shortcut +
/// section. Sections are surfaced as a tinted header above their first row.
@MainActor
struct PaletteAction: Identifiable {
    enum Section: Int, CaseIterable {
        /// Declared in the order of equally good matches.
        case recent, tabs, files, projects, actions, navigation, recipes, ranCommands, symbols, themes, errors, otherFiles, grep, history

        var title: String {
            switch self {
            case .recent: "Recent"
            case .tabs: "Sessions"
            case .files: "Files"
            case .projects: "Projects & Folders"
            case .actions: "Commands"
            case .navigation: "Navigation"
            case .recipes: "Recipes"
            case .ranCommands: "Commands You Ran"
            case .symbols: "Symbols"
            case .themes: "Themes"
            case .errors: "Compiler Errors"
            case .otherFiles: "Files in Other Open Projects"
            case .grep: "In Files"
            case .history: "Session History"
            }
        }

        /// The subtitle is a path: both its project and its folder must stay readable.
        var showsPath: Bool { self == .files || self == .otherFiles || self == .recent }
    }

    let id: String
    let title: String
    let subtitle: String
    let symbol: String
    let shortcut: String
    let section: Section
    /// The past session this row opens, shown beside the list.
    var history: PaletteHistoryEntry?
    /// Choosing the row changes the list instead of closing the window.
    enum Stays { case filter(PaletteFilter), openSessions }
    var stays: Stays?
    /// Open sessions are listed by it: 0 waits for the user, 1 is working.
    var urgency = 2
    /// What ⌘↩ does; nil runs `handler`.
    var alternate: (() -> Void)?
    let handler: () -> Void
}

/// Borderless panel that can still take key focus (needed for the search field).
@MainActor
private final class PalettePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
enum CommandPaletteController {
    private static var panel: NSPanel?
    private static var windowDelegate: PaletteWindowDelegate?

    fileprivate static func clearReferences() {
        panel = nil
        windowDelegate = nil
    }
    /// MRU stack of action IDs the user has just run. Persisted across launches so
    /// the palette feels like it learns from the user.
    private static let recentLimit = 5

    // Zoxide cache — refreshed in background every 60s so buildActions() never blocks
    // the main thread with waitUntilExit().
    private static var zoxideCachedPaths: [String] = []
    private static var zoxideLastFetch: TimeInterval = 0  // CACurrentMediaTime epoch

    private static func prefetchZoxideAsync() {
        let now = CACurrentMediaTime()
        guard now - zoxideLastFetch >= 60 else { return }
        zoxideLastFetch = now
        Task.detached(priority: .utility) {
            let paths = (try? Process.zoxideQueryAll())?
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty } ?? []
            await MainActor.run { CommandPaletteController.zoxideCachedPaths = paths }
        }
    }

    enum PaletteMode: Equatable {
        case normal
        case errors
        case grep(query: String, isRegex: Bool = false)
    }

    static func present(relativeTo parent: NSWindow?, mode: PaletteMode = .normal, filter: PaletteFilter = .all) {
        // ⌘P in the open window: the window it belongs to, not itself.
        let parent = parent is PalettePanel ? NSApp.mainWindow : parent
        panel?.close()
        let actions: [PaletteAction]
        if case .errors = mode, let diagInfo = getActiveDiagnostics() {
            var errorActions: [PaletteAction] = []
            for diag in diagInfo.diagnostics {
                let lineNum = diag.range.start.line + 1
                let colNum = diag.range.start.character + 1
                let severitySymbol = diag.severity == .error ? "xmark.octagon.fill" : "exclamationmark.triangle.fill"
                errorActions.append(PaletteAction(
                    id: "error.\(diagInfo.filePath).\(lineNum).\(colNum)",
                    title: diag.message,
                    subtitle: "\((diagInfo.filePath as NSString).lastPathComponent):\(lineNum):\(colNum)",
                    symbol: severitySymbol,
                    shortcut: "",
                    section: .errors
                ) {
                    guard let split = NSApp.keyWindow?.contentViewController as? MainSplitViewController
                        ?? NSApp.mainWindow?.contentViewController as? MainSplitViewController
                    else { return }
                    split.contentVC.openFileTab(path: diagInfo.filePath)
                    split.contentVC.navigateCurrentFile(line: lineNum, column: colNum)
                })
            }
            actions = errorActions
        } else {
            actions = mode == .normal ? buildActions(parent: parent) : []
        }
        let model = PaletteModel(
            actions: actions, recentIDs: loadRecents(), parentWindow: parent, mode: mode, filter: filter,
            deferredSearches: deferredSearches(for: mode, parent: parent)
        )
        let controller = NSHostingController(rootView: PaletteView(model: model))
        let panel = PalettePanel(
            contentRect: NSRect(origin: .zero, size: PaletteView.size),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.isRestorable = false
        panel.preventsApplicationTerminationWhenModal = false
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.contentViewController = controller
        panel.setContentSize(PaletteView.size)
        let delegate = PaletteWindowDelegate()
        delegate.panel = panel
        panel.delegate = delegate
        windowDelegate = delegate

        // In the middle of the window, just under its title bar; without one, centered on the parent. With no parent the
        // screen center keeps it usable from an empty-app launch. Origins are rounded so the
        // borderless panel lands on whole points (no half-pixel blur on its text).
        if let button = split(of: parent)?.searchButton, let window = button.window, window === parent, window.isVisible {
            let titleBarRow = window.convertToScreen(button.convert(button.bounds, to: nil))
            let visible = window.screen?.visibleFrame ?? window.frame
            let x = min(max(window.frame.midX - panel.frame.width / 2, visible.minX), visible.maxX - panel.frame.width)
            panel.setFrameOrigin(NSPoint(
                x: x.rounded(),
                y: (titleBarRow.minY - KouenDesign.Spacing.lg - panel.frame.height).rounded()
            ))
        } else if let frame = parent?.frame {
            panel.setFrameOrigin(NSPoint(
                x: (frame.midX - panel.frame.width / 2).rounded(),
                y: (frame.midY - panel.frame.height / 2).rounded()
            ))
        } else if let screenFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame {
            panel.setFrameOrigin(NSPoint(
                x: (screenFrame.midX - panel.frame.width / 2).rounded(),
                y: (screenFrame.midY - panel.frame.height / 2).rounded()
            ))
        } else {
            panel.center()
        }
        self.panel = panel
        model.panel = panel
        NSApp.activate(ignoringOtherApps: true)
        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        KouenMotion.animate(KouenDesign.Motion.fast, timing: KouenDesign.Motion.spring) { _ in
            panel.animator().alphaValue = 1
        }
        model.startFileScan()
        model.loadHistory { [weak parent] in await split(of: parent)?.pastSessions(isFresh: $0) ?? PaletteHistory() }
    }

    @MainActor
    private static func getActiveDiagnostics() -> (filePath: String, diagnostics: [LSPDiagnostic])? {
        let split = NSApp.keyWindow?.contentViewController as? MainSplitViewController
            ?? NSApp.mainWindow?.contentViewController as? MainSplitViewController
        guard let contentVC = split?.contentVC else { return nil }
        guard let filePath = contentVC.currentFilePath else { return nil }
        return (filePath, contentVC.activeDiagnostics)
    }

    static func recordUsage(_ actionID: String) {
        var current = loadRecents()
        current.removeAll { $0 == actionID }
        current.insert(actionID, at: 0)
        if current.count > recentLimit { current = Array(current.prefix(recentLimit)) }
        PalettePersistence.saveRecents(current)
    }

    private static func loadRecents() -> [String] {
        PalettePersistence.loadRecents()
    }

    // MARK: - Configurable palette commands

    private struct PaletteCommandConfig: Codable {
        let id: String
        let title: String
        let subtitle: String
        let symbol: String
        let shortcut: String
        let section: String
    }

    private static func loadPaletteConfig() -> [PaletteCommandConfig]? {
        let file = KouenPaths.applicationSupport.appendingPathComponent("palette-commands.json")
        guard let data = PalettePersistence.loadData(from: file),
              let configs = try? JSONDecoder().decode([PaletteCommandConfig].self, from: data),
              !configs.isEmpty else { return nil }
        return configs
    }

    private static func sectionFromString(_ str: String) -> PaletteAction.Section {
        switch str {
        case "actions": return .actions
        case "navigation": return .navigation
        case "tabs": return .tabs
        case "projects": return .projects
        default: return .actions
        }
    }

    private static func buildActions(parent: NSWindow?) -> [PaletteAction] {
        let coordinator = SessionCoordinator.shared
        let snapshot = coordinator.snapshot

        var actions: [PaletteAction] = []

        // Handler registry — keyed by action ID. Display metadata comes from config or defaults.
        let handlers: [String: () -> Void] = [
            "action.newSession": { if let id = coordinator.snapshot.activeWorkspaceID { coordinator.addSession(to: id) } },
            // What ⌘T does: the tab bar shows sessions, so a tab inside one would hide what is open.
            "action.newTab": { if let id = coordinator.snapshot.activeWorkspaceID { coordinator.addSession(to: id) } },
            "action.reopenTab": {
                guard coordinator.canReopenClosedTab else { return DisplayMessage.show("No closed tab to reopen") }
                coordinator.reopenLastClosedTab()
            },
            "action.teleport": { split(of: parent)?.teleportCloudSession() },
            "action.newAgentTask": {
                guard let id = coordinator.snapshot.activeWorkspaceID else { return }
                let alert = NSAlert()
                alert.messageText = "New Agent Task"
                alert.informativeText = "Creates an isolated git worktree + branch for this task."
                alert.alertStyle = .informational
                alert.addButton(withTitle: "Create")
                alert.addButton(withTitle: "Cancel")
                let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 22))
                alert.accessoryView = input
                alert.window.initialFirstResponder = input
                guard alert.runModal() == .alertFirstButtonReturn else { return }
                let name = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return }
                if let error = coordinator.addAgentTask(to: id, taskName: name) {
                    let errorAlert = NSAlert()
                    errorAlert.messageText = "Couldn't Create Agent Task"
                    errorAlert.informativeText = error
                    errorAlert.alertStyle = .warning
                    errorAlert.runModal()
                }
            },
            "action.splitH": { coordinator.splitActivePane(direction: .horizontal) },
            "action.splitV": { coordinator.splitActivePane(direction: .vertical) },
            "action.zoomPane": { coordinator.zoomActivePane() },
            "action.killPane": { coordinator.killActivePane() },
            "action.copyMode": { coordinator.toggleCopyMode() },
            "action.renameTab": { coordinator.beginRenameActiveTab() },
            "action.installCLI": { CLIInstaller.install() },
            "action.settings": { SettingsWindowController.show() },
            "action.artifacts": { SessionPanelMenu.open(SessionPanelMenu.galleryURL) },
            "action.automations": { SettingsWindowController.show(page: SettingsRootView.Page.automations.rawValue) },
            "action.findInFiles": { present(relativeTo: parent, mode: .grep(query: "")) },
            "action.refreshProjects": {
                Task {
                    await split(of: parent)?.refreshProjects()
                    DisplayMessage.show("Projects refreshed")
                }
            },
            "nav.history": { split(of: parent)?.showSessionHistory() },
            "action.reimport": { coordinator.reimportTerminalConfig() },
            "nav.jumpNotification": { coordinator.jumpToLatestNotification() },
            "nav.prevSession": { coordinator.selectAdjacentSession(offset: -1) },
            "nav.nextSession": { coordinator.selectAdjacentSession(offset: 1) },
            "nav.cyclePane": { coordinator.cycleActivePane(forward: true) },
            "pr.openInBrowser": {
                guard let cwd = coordinator.snapshot.activeWorkspace?.activeTab?.cwd else { return }
                let client = GitHubCLIClient()
                DispatchQueue.global(qos: .userInitiated).async {
                    guard let pr = client.prForCurrentBranch(repoPath: cwd),
                          let url = URL(string: pr.url) else { return }
                    DispatchQueue.main.async {
                        coordinator.splitPaneCoordinator.openBrowserPane(url: url, direction: .horizontal)
                    }
                }
            },
            "pr.rerunFailed": {
                guard let cwd = coordinator.snapshot.activeWorkspace?.activeTab?.cwd else { return }
                let client = GitHubCLIClient()
                DispatchQueue.global(qos: .userInitiated).async {
                    let runs = client.ciRuns(repoPath: cwd, limit: 1)
                    if let failedRun = runs.first(where: { $0.conclusion == "failure" }) {
                        client.rerunFailed(repoPath: cwd, runID: failedRun.id)
                    }
                }
            },
        ]

        let defaultConfigs: [PaletteCommandConfig] = [
            .init(id: "action.newSession",    title: "New Session",               subtitle: "Create a fresh session",                         symbol: "rectangle.stack.badge.plus",         shortcut: "⇧⌘N",      section: "actions"),
            .init(id: "action.newTab",        title: "New Tab",                   subtitle: "Open a new session with a shell",                symbol: "plus.rectangle.on.rectangle",        shortcut: "",          section: "actions"),
            .init(id: "action.reopenTab",     title: "Reopen Closed Tab",         subtitle: "Bring back the last closed tab or session",      symbol: "arrow.uturn.backward",               shortcut: BannerShortcutRegistry.reopenClosedTab.displayKey, section: "actions"),
            .init(id: "action.teleport",      title: "Teleport Cloud Session",    subtitle: "claude --teleport: continue a cloud session on this Mac", symbol: "icloud.and.arrow.down", shortcut: "", section: "actions"),
            .init(id: "action.newAgentTask",  title: "New Agent Task",            subtitle: "Create an isolated worktree + branch for a named task", symbol: "shippingbox",                  shortcut: "",          section: "actions"),
            .init(id: "action.splitH",        title: "Split Right",               subtitle: "Split the active pane to the right",             symbol: "square.split.2x1",                   shortcut: "⌘D",       section: "actions"),
            .init(id: "action.splitV",        title: "Split Down",                subtitle: "Split the active pane down",                     symbol: "square.split.1x2",                   shortcut: "⌘⇧D",      section: "actions"),
            .init(id: "action.zoomPane",      title: "Zoom Pane",                 subtitle: "Toggle full-tab zoom on the active pane",        symbol: "arrow.up.left.and.arrow.down.right",  shortcut: "Prefix z",  section: "actions"),
            .init(id: "action.killPane",      title: "Kill Pane",                 subtitle: "Close the active pane and its shell",            symbol: "xmark.square",                       shortcut: "Prefix x",  section: "actions"),
            .init(id: "action.copyMode",      title: "Toggle Copy Mode",          subtitle: "Enter scrollback / selection mode",              symbol: "doc.on.clipboard",                   shortcut: "Prefix [",  section: "actions"),
            .init(id: "action.renameTab",     title: "Rename Active Tab",         subtitle: "Set a custom title for the current tab",         symbol: "pencil",                             shortcut: "Prefix ,",  section: "actions"),
            .init(id: "action.installCLI",    title: "Install kouen-cli to PATH", subtitle: "Copy the CLI to Application Support",          symbol: "arrow.down.app",                     shortcut: "",          section: "actions"),
            .init(id: "action.settings",      title: "Open Settings",             subtitle: "Theme, font, agents, key bindings",              symbol: "gearshape",                          shortcut: "⌘,",       section: "actions"),
            .init(id: "action.automations",   title: "Automations: Fleet Monitor", subtitle: "Scheduled background tasks, status, and execution", symbol: "bolt.badge.clock",                  shortcut: "",          section: "actions"),
            .init(id: "action.artifacts",     title: "Claude Artifacts",          subtitle: "Open your artifacts gallery in the browser pane", symbol: "square.grid.2x2",                 shortcut: "",          section: "actions"),
            .init(id: "action.reimport",      title: "Re-import Terminal Config", subtitle: "Reload theme, colors & font from your terminal config", symbol: "arrow.triangle.2.circlepath", shortcut: "Prefix r",  section: "actions"),
            .init(id: "action.findInFiles",   title: "Find in Files",             subtitle: "Search the text of every file of this session", symbol: "text.magnifyingglass",               shortcut: "",          section: "actions"),
            .init(id: "action.refreshProjects", title: "Refresh Projects",        subtitle: "Rescan project folders and worktrees",           symbol: "arrow.clockwise",                    shortcut: "",          section: "actions"),
            .init(id: "nav.history",          title: "Session History",           subtitle: "Browse and resume earlier agent sessions",       symbol: "clock.arrow.circlepath",             shortcut: "",          section: "navigation"),
            .init(id: "nav.jumpNotification", title: "Jump to Notification",      subtitle: "Focus the next tab waiting on input",            symbol: "bell.badge",                         shortcut: "⇧⌘U",      section: "navigation"),
            .init(id: "nav.prevSession",      title: "Previous Session",          subtitle: "Cycle to the previous session",                  symbol: "chevron.left.square",                shortcut: "⌘⇧[",     section: "navigation"),
            .init(id: "nav.nextSession",      title: "Next Session",              subtitle: "Cycle to the next session",                      symbol: "chevron.right.square",               shortcut: "⌘⇧]",     section: "navigation"),
            .init(id: "nav.cyclePane",        title: "Cycle Pane",                subtitle: "Move focus to the next pane in the tab",         symbol: "rectangle.3.group",                  shortcut: "⌘]",       section: "navigation"),
            .init(id: "pr.openInBrowser",    title: "Open PR in Browser Pane",   subtitle: "View the current branch's PR inline",            symbol: "arrow.up.right.square",              shortcut: "⌃⌘G",      section: "actions"),
            .init(id: "pr.rerunFailed",      title: "Re-run Failed CI",          subtitle: "Re-run failed jobs for the latest workflow run",  symbol: "arrow.clockwise",                    shortcut: "",          section: "actions"),
        ]

        let configs = loadPaletteConfig() ?? defaultConfigs
        for config in configs {
            guard let handler = handlers[config.id] else { continue }
            actions.append(PaletteAction(
                id: config.id,
                title: config.title,
                subtitle: config.subtitle,
                symbol: config.symbol,
                shortcut: config.shortcut,
                section: sectionFromString(config.section),
                handler: handler
            ))
        }

        actions += sessionActions(in: snapshot)

        // Folders of open sessions are found as sessions.
        let openTabs = snapshot.workspaces.flatMap(\.sessions).flatMap(\.tabs)
        let openPaths = Set(openTabs.flatMap { [$0.cwd, $0.worktreePath, KouenDesign.projectGroupRootPath(for: $0.cwd)].compactMap(\.self) })
        let candidates = split(of: parent)?.searchableProjects() ?? []
        actions += projectActions(candidates: candidates, openPaths: openPaths) { [weak parent] path in
            split(of: parent)?.openProject(path)
        }
        // zoxide answers from a 60s cache, so the first window after launch has only Kouen's own list.
        prefetchZoxideAsync()
        actions += folderActions(
            paths: zoxideCachedPaths + FrecencyDirectoryStore.shared.ranked(),
            excluding: openPaths.union(candidates.map(\.path))
        )
        actions += recipeActions(RecipesStore.shared.recipes)
        actions += ranCommandActions()

        // MARK: - Themes (featured first)
        for theme in ThemeManager.featuredThemes {
            actions.append(PaletteAction(
                id: "theme.\(theme)",
                title: theme,
                subtitle: "Apply theme",
                symbol: "paintpalette",
                shortcut: "",
                section: .themes
            ) {
                coordinator.setTheme(theme)
            })
        }

        return actions
    }

}


// MARK: - SwiftUI palette

@MainActor
private struct PaletteView: View {
    @Bindable var model: PaletteModel
    @FocusState private var searchFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isShown = false
    static let size = NSSize(width: 780, height: 520)

    var body: some View {
        let c = KouenChrome.current
        VStack(spacing: 0) {
            HStack(spacing: KouenDesign.Spacing.md) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(Color(nsColor: c.textSecondary))
                    .accessibilityHidden(true)
                TextField(text: $model.query) {
                    EmptyView()
                }
                .textFieldStyle(.plain)
                .foregroundStyle(Color(nsColor: c.textPrimary))
                .tint(Color(nsColor: c.textPrimary))
                .focused($searchFocused)
                .accessibilityLabel(model.placeholder)
                .accessibilityIdentifier("field_search_commandPalette")
                // AppKit dims a field's own prompt until it cannot be read on black.
                .background(alignment: .leading) {
                    if model.query.isEmpty {
                        Text(model.placeholder)
                            .foregroundStyle(Color(nsColor: c.textSecondary))
                            .lineLimit(1)
                            .accessibilityHidden(true)
                    }
                }
                Button { model.close() } label: {
                    Image(systemName: "xmark")
                        .font(KouenDesign.Typography.SUI.caption)
                        .foregroundStyle(Color(nsColor: c.textSecondary))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Close (esc)")
                .accessibilityLabel("Close search")
                .accessibilityIdentifier("btn_close_commandPalette")
            }
            .font(.system(size: 15))
            .padding(.horizontal, 18)
            .frame(height: 52)
            .onSubmit { model.activateSelected() }
            .onChange(of: model.query) { _, newValue in
                model.updateQuery(newValue)
            }

            if model.mode == .normal { PaletteFilterBar(model: model) }

            Divider()
                .overlay(Color(nsColor: c.border))

            HStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: 0) {
                            ForEach(model.identifiedRows, id: \.id) { rowID, index, row in
                                switch row {
                                case let .header(title):
                                    PaletteSectionHeader(title: title.uppercased())
                                        .frame(height: 26)
                                        .id(rowID)
                                case let .item(action):
                                    PaletteItemRow(
                                        action: action,
                                        query: model.query,
                                        isSelected: index == model.selectedIndex
                                    )
                                    .frame(height: 48)
                                    .id(rowID)
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        let wasSelected = model.selectedIndex == index
                                        model.selectedIndex = index
                                        // A past session is read beside the list first; a click must not start an agent.
                                        if action.history == nil || wasSelected { model.activate(rowIndex: index) }
                                    }
                                    .contextMenu {
                                        if let entry = action.history { PaletteHistoryMenu(entry: entry) { model.close() } }
                                    }
                                    if let id = action.history?.id, let count = model.similarRuns[id] {
                                        HistoryRunsButton(count: count, isShown: model.unfoldedRuns.contains(id)) {
                                            model.toggleSimilarRuns(of: id)
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.leading, 62)
                                        .padding(.bottom, KouenDesign.Spacing.sm)
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .overlay {
                        if model.selectableIndexes.isEmpty {
                            Text(model.isSearching ? "Searching…" : "No results")
                                .font(.system(size: 13))
                                .foregroundStyle(Color(nsColor: c.textTertiary))
                        }
                    }
                    .onChange(of: model.selectedIndex) { _, newValue in
                        withAnimation(.easeOut(duration: KouenDesign.Motion.fast)) {
                            proxy.scrollTo(model.rowID(at: newValue), anchor: .center)
                        }
                    }
                }

                if let entry = model.selectedAction?.history {
                    Divider().overlay(Color(nsColor: c.border))
                    PaletteHistoryPreview(
                        entry: entry, projectName: model.history.projectName(of: entry.projectPath),
                        open: { model.activateSelected() }, close: { model.close() }
                    )
                    .frame(width: 330)
                    .id(entry.id)
                }
            }

            PaletteFooter(alternate: model.selectedAction?.history != nil ? "Hand off" : "Folder in new session")
                .frame(height: 40)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(OverlayBackground())
        .clipShape(RoundedRectangle(cornerRadius: KouenDesign.Radius.overlay, style: .continuous))
        .scaleEffect(isShown || reduceMotion ? 1 : 0.92, anchor: .top)
        .onAppear {
            searchFocused = true
            withAnimation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.7)) {
                isShown = true
            } completion: {
                // The window server took the shadow of the smaller first frame.
                model.panel?.invalidateShadow()
            }
        }
        .onKeyPress(.return, phases: .down) { press in
            guard press.modifiers.contains(.command) else { return .ignored }
            model.activateSelected(alternate: true)
            return .handled
        }
        .onKeyPress(.tab) {
            guard model.mode == .normal else { return .ignored }
            model.select(filter: model.filter.next)
            return .handled
        }
        .onKeyPress(.upArrow) {
            model.moveSelection(by: -1)
            return .handled
        }
        .onKeyPress(.downArrow) {
            model.moveSelection(by: 1)
            return .handled
        }
        .onKeyPress(.escape) {
            model.close()
            return .handled
        }
    }
}

@MainActor
private struct PaletteSectionHeader: View {
    let title: String

    var body: some View {
        HStack {
            Text(title)
                .font(.system(size: 10, weight: .heavy))
                .foregroundStyle(Color(nsColor: KouenChrome.current.textTertiary))
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, KouenDesign.Spacing.xl)
        .padding(.top, 6)
    }
}

@MainActor
private struct PaletteItemRow: View {
    let action: PaletteAction
    let query: String
    let isSelected: Bool

    var body: some View {
        let c = KouenChrome.current
        HStack(spacing: KouenDesign.Spacing.lg) {
            ZStack {
                RoundedRectangle(cornerRadius: KouenDesign.Radius.control, style: .continuous)
                    .fill(Color(nsColor: c.textPrimary.withAlphaComponent(c.isDark ? 0.06 : 0.07)))
                Image(systemName: action.symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color(nsColor: c.textSecondary))
            }
            .frame(width: 30, height: 30)

            VStack(alignment: .leading, spacing: 2) {
                Text(highlightedTitle(primary: c.textPrimary, accent: c.accent))
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(Color(nsColor: c.textPrimary))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(action.subtitle)
                    .font(.system(size: 11.5, weight: .regular))
                    .foregroundStyle(Color(nsColor: isSelected ? c.textSecondary : c.textTertiary))
                    .lineLimit(1)
                    .truncationMode(action.section.showsPath ? .middle : .tail)
            }

            Spacer(minLength: KouenDesign.Spacing.md)

            if !action.shortcut.isEmpty {
                Text(action.shortcut)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color(nsColor: c.textTertiary))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.horizontal, KouenDesign.Spacing.xl)
        .frame(maxHeight: .infinity)
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: KouenDesign.Radius.control, style: .continuous)
                    // Filled with the text colour: a theme's accent can be too close to the background to see.
                    .fill(Color(nsColor: c.textPrimary.withAlphaComponent(c.isDark ? 0.16 : 0.12)))
                    .overlay {
                        RoundedRectangle(cornerRadius: KouenDesign.Radius.control, style: .continuous)
                            .strokeBorder(Color(nsColor: c.accent), lineWidth: 1.5)
                    }
                    .padding(.horizontal, KouenDesign.Spacing.md)
                    .padding(.vertical, 3)
            }
        }
    }

    private func highlightedTitle(primary: NSColor, accent: NSColor) -> AttributedString {
        var result = AttributedString(action.title)
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return result }
        func highlight(_ range: Range<AttributedString.Index>) {
            result[range].foregroundColor = Color(nsColor: accent)
            result[range].font = .system(size: 13.5, weight: .heavy)
        }
        if let range = result.range(of: query, options: .caseInsensitive) {
            highlight(range)
            return result
        }
        var searchStart = result.startIndex
        for char in query.lowercased() {
            guard let found = result.characters[searchStart...].firstIndex(where: { $0.lowercased() == String(char) }) else { break }
            let next = result.index(afterCharacter: found)
            highlight(found..<next)
            searchStart = next
        }
        return result
    }
}

@MainActor
private struct PaletteFooter: View {
    let alternate: String

    var body: some View {
        let c = KouenChrome.current
        HStack(spacing: KouenDesign.Spacing.lg) {
            hint(keys: "↑↓", label: "Navigate")
            hint(keys: "↩", label: "Open")
            hint(keys: "⌘↩", label: alternate)
            hint(keys: "esc", label: "Close")
        }
        .frame(maxWidth: .infinity)
        .background(Color(nsColor: c.textPrimary.withAlphaComponent(c.isDark ? 0.04 : 0.05)))
    }

    private func hint(keys: String, label: String) -> some View {
        let c = KouenChrome.current
        return HStack(spacing: 4) {
            Text(keys)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(Color(nsColor: c.textSecondary))
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(Color(nsColor: c.textPrimary.withAlphaComponent(c.isDark ? 0.08 : 0.10)))
                )
            Text(label)
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(Color(nsColor: c.textTertiary))
        }
    }
}

private struct OverlayBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> KouenOverlayBackground { KouenOverlayBackground() }
    func updateNSView(_ v: KouenOverlayBackground, context: Context) {}
}

@MainActor
private final class PaletteWindowDelegate: NSObject, NSWindowDelegate {
    weak var panel: NSPanel?
    func windowDidResignKey(_ notification: Notification) { panel?.close() }
    func windowWillClose(_ notification: Notification) {
        CommandPaletteController.clearReferences()
    }
}

// MARK: - Zoxide helper

extension Process {
    /// Resolves a CLI's absolute path by checking common install locations before relying on
    /// PATH — a GUI-launched app inherits a minimal launchd PATH (`/usr/bin:/bin:…`) that
    /// misses Homebrew *and* version-manager-installed tools (zoxide, npm, pnpm, yarn, bun,
    /// pytest, …). `nil` means "not found anywhere obvious" — callers fall back to
    /// bare-name-via-PATH as a last resort.
    /// ponytail: this list is evidence-based (confirmed via a live PATH-stripped test, not
    /// guessed) — Homebrew + Volta, since that's what was actually found installed. nvm/asdf/fnm
    /// node installs are a known gap this doesn't cover; add their prefixes here if that ever
    /// bites (same pattern, just another `NSHomeDirectory()`-relative candidate).
    static func resolveExecutablePath(_ name: String) -> String? {
        [
            "/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)", "/usr/bin/\(name)",
            (NSHomeDirectory() as NSString).appendingPathComponent(".volta/bin/\(name)"),
        ]
        .first(where: { FileManager.default.isExecutableFile(atPath: $0) })
    }

    /// Run `zoxide query -l` synchronously and return stdout. Returns nil if zoxide is not found
    /// or exits non-zero.
    static func zoxideQueryAll() throws -> String? {
        let binary = resolveExecutablePath("zoxide") ?? "zoxide"
        let res = ProcessRunner.run(executable: binary, arguments: ["query", "-l"], timeout: 10)
        guard res.isSuccess else { return nil }
        return res.stdout
    }
}
