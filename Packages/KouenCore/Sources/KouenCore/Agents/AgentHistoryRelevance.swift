import Foundation

/// How well one session answers a query, split by who said the matching words.
struct AgentHistorySignal: Equatable, Sendable {
    /// Match strength in the person's own prompts and the title. Higher is better.
    var asked = 0.0
    /// Match strength in the rest of the transcript, branch and file names. Higher is better.
    var mentioned = 0.0
    var askedAllWords = false
    var hasAllWords = false
    /// Prompts the person typed; nil when the transcript format does not tell.
    var promptCount: Int?
}

/// Turns search signals into one score. The numbers were tuned on half of a set of real
/// known-answer queries and checked on the other half (`HistorySearchQualityTests`).
enum AgentHistoryRelevance {
    static let askedWeight = 2.0
    static let askedAllWordsBoost = 1.5
    static let missingWordPenalty = 0.25
    /// A session keeps at least this share of its score however old it is: recency breaks near
    /// ties, it does not bury an old exact answer.
    static let oldestShare = 0.6
    static let halfLifeDays = 30.0
    /// One prompt and no follow-up is nearly always a job another agent delegated.
    static let oneShotShare = 0.4

    static func score(_ signal: AgentHistorySignal, updatedAt: Date, messageCount: Int, now: Date) -> Double {
        let words = askedWeight * signal.asked + signal.mentioned
        return words
            * (signal.askedAllWords ? askedAllWordsBoost : 1)
            * (signal.hasAllWords ? 1 : missingWordPenalty)
            * recency(updatedAt, now: now)
            * (isOneShot(promptCount: signal.promptCount, messageCount: messageCount) ? oneShotShare : 1)
    }

    static func recency(_ date: Date, now: Date) -> Double {
        let days = max(0, now.timeIntervalSince(date) / 86_400)
        return oldestShare + (1 - oldestShare) * pow(0.5, days / halfLifeDays)
    }

    static func isOneShot(promptCount: Int?, messageCount: Int) -> Bool {
        if let promptCount { return promptCount <= 1 }
        return messageCount <= 2
    }
}
