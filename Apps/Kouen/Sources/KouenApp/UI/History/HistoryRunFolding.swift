import Foundation
import KouenCore

/// Folds repeated runs of the same job into one row. Delegated work (an agent started ten times
/// with the same brief) otherwise fills the list and hides the sessions worth resuming.
enum HistoryRunFolding {
    struct Result: Equatable {
        /// What the list shows, in the original order.
        var visible: [AgentSessionRecord]
        /// Runs hidden behind a visible row, by that row's session id.
        var hidden: [String: [AgentSessionRecord]]

        /// The visible row that stands for a hidden run.
        func leader(ofHidden id: String) -> String? {
            for (leader, runs) in hidden where runs.contains(where: { $0.id == id }) { return leader }
            return nil
        }
    }

    /// Short prompts ("continue", "ทำต่อ") are typed in unrelated sessions, so they never fold.
    static let minimumPromptLength = 24
    private static let comparedLength = 80

    static func fold(_ records: [AgentSessionRecord], unfolded: Set<String>) -> Result {
        var leaderByJob: [String: String] = [:]
        var result = Result(visible: [], hidden: [:])
        for record in records {
            guard let job = job(of: record) else { result.visible.append(record); continue }
            if let leader = leaderByJob[job] {
                result.hidden[leader, default: []].append(record)
            } else {
                leaderByJob[job] = record.id
                result.visible.append(record)
            }
        }
        // An unfolded row keeps its count, so the same button can fold it again.
        result.visible = result.visible.flatMap { record in
            unfolded.contains(record.id) ? [record] + (result.hidden[record.id] ?? []) : [record]
        }
        return result
    }

    /// nil when the record must keep its own row: it is live, or its prompt says too little.
    private static func job(of record: AgentSessionRecord) -> String? {
        guard record.liveStatus == nil, record.placement == .local else { return nil }
        let prompt = record.firstPrompt.isEmpty ? record.title : record.firstPrompt
        let start = prompt.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(comparedLength)
        guard start.count >= minimumPromptLength else { return nil }
        return "\(record.agentKind.rawValue)|\(record.projectPath)|\(start)"
    }
}
