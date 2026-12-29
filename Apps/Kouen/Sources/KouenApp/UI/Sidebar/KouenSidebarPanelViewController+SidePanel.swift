import AppKit
import Observation

/// The session-first layout leaves only sessions in the sidebar.
extension KouenSidebarPanelViewController {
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
