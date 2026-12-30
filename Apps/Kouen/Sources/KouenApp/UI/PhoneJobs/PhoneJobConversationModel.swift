import Foundation
import KouenCore
import Observation

/// Follows the transcript of the phone job on screen.
@Observable @MainActor
final class PhoneJobConversationModel {
    private(set) var job: PhoneJob
    private(set) var conversation: PhoneJobConversation?
    /// No transcript on this Mac, or it cannot be read.
    private(set) var isUnreadable = false
    @ObservationIgnored private var version: PhoneJobConversation.Version?

    init(job: PhoneJob) { self.job = job }

    /// A job that left the list has ended; what it said stays on screen.
    func update(from jobs: [PhoneJob]) {
        if let latest = jobs.first(where: { $0.id == job.id }) {
            job = latest
        } else if job.isWorking {
            job = PhoneJob(id: job.id, agent: job.agent, hostPID: job.hostPID, title: job.title,
                           projectPath: job.projectPath, isWorking: false, updatedAt: job.updatedAt)
        }
    }

    func follow(every pause: Duration = .seconds(2)) async {
        while !Task.isCancelled {
            await load()
            guard (try? await Task.sleep(for: pause)) != nil else { return }
        }
    }

    func load() async {
        let job = job, known = version
        let result = await Task.detached(priority: .userInitiated) { () -> (PhoneJobConversation.Version, PhoneJobConversation?)? in
            guard let url = PhoneJobConversation.url(of: job), let version = PhoneJobConversation.version(of: url) else { return nil }
            return (version, version == known ? nil : PhoneJobConversation.read(url, agent: job.agent))
        }.value
        guard let result else { return isUnreadable = conversation == nil }
        guard let latest = result.1 else { return }
        isUnreadable = false
        version = result.0
        conversation = latest
    }
}
