import Foundation
import KouenCommands
import KouenCore

/// What a phone job says about itself.
enum PhoneJobText {
    static func status(_ job: PhoneJob) -> String { job.isWorking ? "Working" : "Idle" }

    /// What the sidebar calls the program that runs the job.
    static func runner(_ job: PhoneJob) -> String { job.agent == .antigravity ? "agy rc" : "Claude rc" }

    /// "Claude rc · Working", or "agy rc · 5m" when it is idle, then the folder where the row does not stand in it.
    static func detail(_ job: PhoneJob, showsFolder: Bool, now: Date = Date()) -> String {
        let state = job.isWorking ? status(job) : job.updatedAt.map { AgentListFormatter.age(from: $0, to: now) }
        let folder = showsFolder ? (job.projectPath as NSString).lastPathComponent : nil
        return [runner(job), state, folder].compactMap(\.self).joined(separator: " · ")
    }

    static func origin(_ job: PhoneJob) -> String { "\(job.agent.displayName) on your phone" }

    static func help(_ job: PhoneJob) -> String { [job.title, origin(job), job.projectPath].joined(separator: "\n") }
}
