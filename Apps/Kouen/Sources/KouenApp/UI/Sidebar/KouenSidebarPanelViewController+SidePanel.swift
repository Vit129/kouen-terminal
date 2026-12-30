import AppKit

/// The sidebar lists only sessions; the file tree and Automations sit in the side panel.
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
        jobsHostingView?.sizingOptions = []
        guard let workbench = content.workbench else { return }
        workbench.setContentView(jobsHostingView, for: .automations)
        workbench.onShownSectionChanged = { [weak self] section in
            guard let self, section == .automations else { return }
            Task { await self.jobsModel.load() }
        }
    }
}
