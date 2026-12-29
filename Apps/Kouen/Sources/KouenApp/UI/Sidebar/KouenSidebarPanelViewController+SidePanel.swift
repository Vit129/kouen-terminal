import AppKit
import Observation

/// The session-first layout leaves only sessions in the sidebar.
extension KouenSidebarPanelViewController {
    /// Saved projects and discovered worktrees, for the search window.
    func searchableProjects() -> [CommandPaletteController.ProjectCandidate] {
        let projects = projectStore.projects.filter { !projectStore.missingProjectPaths.contains($0.path) }.map {
            CommandPaletteController.ProjectCandidate(title: KouenDesign.pathDisplayName($0.path), path: $0.path)
        }
        let worktrees = sidebarListModel.projectWorktrees.sorted { $0.key < $1.key }.flatMap { root, entries in
            entries.filter { !$0.isMain }.map {
                CommandPaletteController.ProjectCandidate(
                    title: "\(KouenDesign.pathDisplayName(root)) ⎇ \($0.branch)", path: $0.path, isWorktree: true
                )
            }
        }
        return projects + worktrees
    }

    func moveListsToSidePanel(of content: ContentAreaViewController) {
        content.useFileTree(fileTreeView)
        sessionHistoryHostingView?.sizingOptions = []
        jobsHostingView?.sizingOptions = []
        guard let workbench = content.workbench else { return }
        workbench.setContentView(sessionHistoryHostingView, for: .history)
        workbench.setContentView(jobsHostingView, for: .automations)
        workbench.onShownSectionChanged = { [weak self] section in
            guard let self else { return }
            sidebarSectionModel.isHistoryInPanel = section == .history
            if section == .automations {
                Task { await self.jobsModel.load() }
            }
        }
        content.countHistory { [weak self] in self?.externalSessionsModel.rows.count ?? 0 }
        refreshHistoryCount(in: workbench)
    }

    private func refreshHistoryCount(in workbench: WorkbenchLayoutController) {
        withObservationTracking {
            _ = externalSessionsModel.rows
        } onChange: { [weak self, weak workbench] in
            Task { @MainActor in
                guard let self, let workbench else { return }
                self.refreshHistoryCount(in: workbench)
            }
        }
        workbench.refreshCounts()
    }
}
