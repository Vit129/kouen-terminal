import AppKit
import KouenCore

/// Phone jobs: a click shows the conversation in the centre, "Continue here" opens it in a terminal.
extension KouenSidebarPanelViewController {
    private var content: ContentAreaViewController? { (view.window?.contentViewController as? MainSplitViewController)?.contentVC }

    func phoneJobsChanged(_ jobs: [PhoneJob]) {
        sidebarListModel.phoneJobs = jobs
        content?.updatePhoneJob(from: jobs)
    }

    func showPhoneJob(_ job: PhoneJob) {
        guard let content else { return }
        content.showPhoneJob(
            job,
            onContinue: { [weak self] job in
                Task {
                    guard await self?.externalSessionsModel.continueHere(job) == .unavailable else { return }
                    DisplayMessage.show("The folder of this job no longer exists")
                }
            },
            onClose: { [weak self] in
                self?.sidebarListModel.shownJobID = nil
                self?.focusActiveTerminal()
            })
        sidebarListModel.shownJobID = job.id
    }

    func closePhoneJob() { content?.closePhoneJob() }

    private func focusActiveTerminal() {
        let coordinator = SessionCoordinator.shared
        guard let surface = coordinator.activeSurfaceID else { return }
        coordinator.terminalHosts.host(for: surface)?.focusTerminal()
    }
}
