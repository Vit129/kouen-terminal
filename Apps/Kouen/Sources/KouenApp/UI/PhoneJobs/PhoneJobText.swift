import Foundation
import KouenCommands
import KouenCore

/// What a phone job says about itself.
enum PhoneJobText {
    static func status(_ job: PhoneJob) -> String { job.isWorking ? "Working" : "Idle" }

    /// "Working · Personal", or "Personal · 5m" when it is idle.
    static func detail(_ job: PhoneJob, now: Date = Date()) -> String {
        let folder = (job.projectPath as NSString).lastPathComponent
        if job.isWorking { return "\(status(job)) · \(folder)" }
        return [folder, job.updatedAt.map { AgentListFormatter.age(from: $0, to: now) }].compactMap(\.self).joined(separator: " · ")
    }

    static func origin(_ job: PhoneJob) -> String { "\(job.agent.displayName) on your phone" }

    static func help(_ job: PhoneJob) -> String { [job.title, origin(job), job.projectPath].joined(separator: "\n") }
}
