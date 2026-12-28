import Foundation
import KouenCore
import KouenIPC

/// Decides when Review Changes opens by itself: once an agent's turn has changed the worktree
/// of the terminal tab on screen. Each turn is compared with the worktree as it was when the
/// turn began, so changes that were already there never open the panel.
@MainActor
final class ReviewAutoShowController {
    struct TabState: Equatable {
        let id: String
        let cwd: String
        /// `nil` keeps the current turn as it is (the agent waits for an answer mid-turn).
        let isWorking: Bool?
    }

    private struct Turn {
        let id = UUID()
        let cwd: String
        var baseline: ReviewDiff.Fingerprint?
        var isRunning = true
        var isDismissed = false
    }

    private let fingerprint: @Sendable (String) async -> ReviewDiff.Fingerprint?
    private let show: (_ tabID: String, _ cwd: String) -> Void
    private var turns: [String: Turn] = [:]
    private var activeTabID: String?
    /// The active tab already got its panel; cleared when another tab becomes active.
    private var hasShownActiveTab = false
    private var watched: (turnID: UUID, task: Task<Void, Never>)?
    private var inFlightChecks: Set<UUID> = []

    init(
        fingerprint: @escaping @Sendable (String) async -> ReviewDiff.Fingerprint? = { await ReviewDiff.fingerprint(cwd: $0) },
        show: @escaping (_ tabID: String, _ cwd: String) -> Void
    ) {
        self.fingerprint = fingerprint
        self.show = show
    }

    func update(tabs: [TabState], activeTabID: String?) {
        let liveIDs = Set(tabs.map(\.id))
        turns = turns.filter { liveIDs.contains($0.key) }

        var needsCheck = self.activeTabID != activeTabID
        if needsCheck {
            self.activeTabID = activeTabID
            hasShownActiveTab = false
        }
        for tab in tabs {
            let wasRunning = turns[tab.id]?.isRunning == true
            if tab.isWorking == true, !wasRunning {
                beginTurn(tab)
            } else if tab.isWorking == false, wasRunning {
                turns[tab.id]?.isRunning = false
                if tab.id == activeTabID { needsCheck = true }
            }
        }
        updateWatcher()
        if needsCheck, let activeTabID { Task { await check(tabID: activeTabID) } }
    }

    /// The user closed the panel: keep it closed until the tab's next turn.
    func dismiss(tabID: String) {
        turns[tabID]?.isDismissed = true
    }

    func check(tabID: String) async {
        guard let turn = pendingTurn(tabID: tabID), let baseline = turn.baseline,
              !inFlightChecks.contains(turn.id) else { return }
        inFlightChecks.insert(turn.id)
        defer { inFlightChecks.remove(turn.id) }
        guard let current = await fingerprint(turn.cwd),
              current != baseline, !current.isClean,
              pendingTurn(tabID: tabID)?.id == turn.id else { return }
        hasShownActiveTab = true
        show(tabID, turn.cwd)
    }

    private func pendingTurn(tabID: String) -> Turn? {
        guard tabID == activeTabID, !hasShownActiveTab,
              let turn = turns[tabID], !turn.isDismissed else { return nil }
        return turn
    }

    private func beginTurn(_ tab: TabState) {
        let turn = Turn(cwd: tab.cwd)
        turns[tab.id] = turn
        if tab.id == activeTabID { hasShownActiveTab = false }
        Task {
            let baseline = await fingerprint(tab.cwd)
            guard turns[tab.id]?.id == turn.id else { return }
            turns[tab.id]?.baseline = baseline
            updateWatcher()
        }
    }

    /// Only the running turn of the tab on screen is watched.
    private func updateWatcher() {
        let turn = activeTabID.flatMap { turns[$0] }.flatMap { $0.isRunning ? $0 : nil }
        guard let tabID = activeTabID, let turn, let root = turn.baseline?.root else {
            watched?.task.cancel()
            watched = nil
            return
        }
        guard watched?.turnID != turn.id else { return }
        watched?.task.cancel()
        watched = (turn.id, Task { [weak self] in
            for await _ in WorktreeChanges.stream(root: root) {
                await self?.check(tabID: tabID)
            }
        })
    }
}

extension ReviewAutoShowController.TabState {
    /// A tab counts as working while any of its panes has a working agent, and that pane's
    /// folder is the one reviewed.
    init(tab: Tab) {
        let panes = tab.rootPane.allLeaves().flatMap(\.surfaces).compactMap { surface in
            tab.paneAgents?[surface.id.uuidString].map { (activity: $0.activity, cwd: surface.cwd) }
        }
        let working = panes.first { $0.activity == .working }
        let activities = panes.map(\.activity) + [tab.agent?.activity].compactMap { $0 }
        id = tab.id.uuidString
        cwd = working?.cwd ?? tab.cwd
        isWorking = activities.contains(.working) ? true : activities.contains(.awaiting) ? nil : false
    }
}
