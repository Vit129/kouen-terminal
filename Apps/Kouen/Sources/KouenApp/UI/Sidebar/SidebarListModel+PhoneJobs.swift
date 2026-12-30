import Foundation
import KouenCore
import KouenIPC

/// Where phone jobs stand in the session list.
extension SidebarListModel {
    /// The jobs that `claude rc` runs in a pane of `session`.
    func jobRows(of session: SessionGroup) -> [SidebarSessionRow] {
        guard !phoneJobs.isEmpty else { return [] }
        let hosts = ExternalSessionsModel.agentPIDs(.claudeCode, in: session.tabs)
        return phoneJobs.filter { $0.hostPID.map(hosts.contains) ?? false }.map { .phoneJob($0, isUnderSession: true) }
    }

    /// Jobs that no session of this workspace runs, so that none goes unseen.
    func looseJobRows() -> [SidebarSessionRow] {
        let hosts = ExternalSessionsModel.agentPIDs(.claudeCode, in: sessions.flatMap(\.tabs))
        let loose = phoneJobs.filter { job in !(job.hostPID.map(hosts.contains) ?? false) }
        return loose.isEmpty ? [] : [.phoneJobsHeader] + loose.map { .phoneJob($0, isUnderSession: false) }
    }
}
