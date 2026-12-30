import Foundation
import KouenCore
import KouenIPC

/// Where phone jobs stand in the session list: with the project or group whose folder they work in.
struct PhoneJobPlaces {
    /// By the project's resolved path.
    var byProject: [String: [PhoneJob]] = [:]
    var byCategory: [String: [PhoneJob]] = [:]
    /// Jobs in a folder that no project or group holds, so that none goes unseen.
    var elsewhere: [PhoneJob] = []

    /// `projects` are resolved paths, each with the folders that count as the project: itself and its worktrees.
    init(_ jobs: [PhoneJob], projects: [(path: String, folders: [String])], categories: [ProjectCategory], identity: (String) -> String) {
        let folders = projects.flatMap { project in project.folders.map { (folder: $0, project: project.path) } }
        for job in jobs {
            let path = identity(job.projectPath)
            let holder = folders.filter { path == $0.folder || path.hasPrefix($0.folder + "/") }.max { $0.folder.count < $1.folder.count }
            if let holder {
                byProject[holder.project, default: []].append(job)
            } else if let category = SidebarListModel.categoryID(holding: job.projectPath, in: categories, identity: identity) {
                byCategory[category, default: []].append(job)
            } else {
                elsewhere.append(job)
            }
        }
    }

    static func rows(_ jobs: [PhoneJob]?) -> [SidebarSessionRow] { (jobs ?? []).map { .phoneJob($0, isInTree: true) } }

    var elsewhereRows: [SidebarSessionRow] {
        elsewhere.isEmpty ? [] : [.phoneJobsHeader] + elsewhere.map { .phoneJob($0, isInTree: false) }
    }
}
