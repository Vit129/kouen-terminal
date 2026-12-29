import AppKit
import KouenCore

/// Past sessions of the search window: where they come from and what a row does.
@MainActor
enum PaletteHistoryCommands {
    static func openTitle(_ entry: PaletteHistoryEntry) -> String {
        if let external = entry.external { return external.plan == .copy ? "Open copy" : "Open" }
        return entry.record.map(AgentSessionCommands.isLive) == true ? "Go to session" : "Resume"
    }

    static func canOpen(_ entry: PaletteHistoryEntry) -> Bool {
        if let external = entry.external { return external.plan != .unavailable }
        return entry.record.map { AgentSessionCommands.isLive($0) || AgentSessionCommands.canResume($0) } ?? false
    }

    static func copyResumeCommand(_ entry: PaletteHistoryEntry) {
        if let record = entry.record {
            AgentSessionCommands.copyResumeCommand(record)
        } else if let session = entry.external?.session {
            AgentSessionCommands.copyResumeCommand(session)
        }
    }

    /// Empty without a transcript to hand over.
    static func handoffTargets(_ entry: PaletteHistoryEntry) -> [AgentKind] {
        entry.record.map { AgentSessionCommands.handoffTargets(from: $0.agentKind) } ?? []
    }

    static func handOff(_ entry: PaletteHistoryEntry, to agent: AgentKind) {
        guard let record = entry.record else { return }
        CommandPaletteController.split(of: nil)?.handOff(record, to: agent)
    }

    /// ⌘↩: which agent takes over is always chosen, never guessed.
    static func showHandoffMenu(_ entry: PaletteHistoryEntry, in view: NSView, done: @escaping () -> Void) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let targets = handoffTargets(entry).map { agent in
            HandoffTarget(title: "Hand off to \(agent.displayName)") {
                done()
                handOff(entry, to: agent)
            }
        }
        guard !targets.isEmpty else { return NSSound.beep() }
        for target in targets {
            let item = NSMenuItem(title: target.title, action: #selector(HandoffTarget.choose), keyEquivalent: "")
            item.target = target
            item.representedObject = target
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: view.bounds.maxX - 260, y: view.isFlipped ? view.bounds.maxY - 80 : 80), in: view)
    }

    private final class HandoffTarget: NSObject {
        let title: String
        private let run: () -> Void

        init(title: String, run: @escaping () -> Void) {
            self.title = title
            self.run = run
        }

        @objc func choose() { run() }
    }
}

extension CommandPaletteController {
    static func historyAction(
        _ entry: PaletteHistoryEntry, projectName: String, evidence: String? = nil, parent: NSWindow?
    ) -> PaletteAction {
        let source = entry.external?.session.origin.rawValue ?? AgentProviderRegistry.descriptor(for: entry.agentKind).shortName
        return PaletteAction(
            id: "history.\(entry.id)",
            title: entry.title.split(whereSeparator: \.isWhitespace).joined(separator: " "),
            subtitle: [source, projectName, evidence].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: " · ")
                .replacingOccurrences(of: "\n", with: " "),
            symbol: entry.external == nil ? "clock.arrow.circlepath" : "iphone",
            shortcut: entry.updatedAt.formatted(.relative(presentation: .numeric, unitsStyle: .narrow)),
            section: .history,
            history: entry
        ) { [weak parent] in split(of: parent)?.openPastSession(entry) }
    }

    /// Every session that matches, best first; the window decides how many it shows.
    static func historyActions(query: String, parent: NSWindow?) async -> [PaletteAction] {
        let search = Task.detached(priority: .userInitiated) { () -> [AgentHistorySearch.Hit] in
            let records = await AgentHistoryScanner.shared.getOrScan(force: false)
            // The next letter was typed already.
            guard !Task.isCancelled else { return [] }
            // Results by meaning only are guesses.
            return Array(AgentHistorySearch.rank(query: query, records: records).filter { !$0.isSemanticMatch }.prefix(200))
        }
        let hits = await withTaskCancellationHandler { await search.value } onCancel: { search.cancel() }
        return hits.map { hit in
            historyAction(PaletteHistoryEntry(hit.record), projectName: hit.record.projectName, evidence: hit.snippet, parent: parent)
        }
    }
}

extension KouenSidebarPanelViewController {
    func openPastSession(_ entry: PaletteHistoryEntry) {
        if let external = entry.external {
            Task { await externalSessionsModel.open(external.session) }
        } else if let record = entry.record {
            AgentSessionCommands.isLive(record) ? goToTabForAgentSession(record) : resumeAgentSession(record)
        }
    }

    func pastSessions(isFresh: Bool) async -> PaletteHistory {
        let records = await AgentHistoryScanner.shared.getOrScan(force: isFresh)
        let paths = Set(records.map(\.projectPath)).union(externalSessionsModel.rows.map(\.session.projectPath))
        let roots = await Task.detached(priority: .userInitiated) {
            Dictionary(uniqueKeysWithValues: paths.map { ($0, ProjectGroupResolver.projectGroupRootPath(for: $0)) })
        }.value
        let tabs = SessionCoordinator.shared.snapshot.workspaces.flatMap(\.sessions).flatMap(\.tabs)
        return PaletteHistory(
            records: records, external: externalSessionsModel.rows,
            openIDs: Set(tabs.flatMap(SessionNameLogic.recordedSessionKeys).map(\.sessionID)), roots: roots
        )
    }
}
