import Foundation

public enum AutomationGrace: Sendable {
    public static let defaultSeconds = 43_200
    public static let maxSeconds = 2_592_000
    public static let choices: [(label: String, seconds: Int)] = [
        ("1 hour", 3600),
        ("6 hours", 21_600),
        ("12 hours", 43_200),
        ("24 hours", 86_400),
        ("Unlimited", 0)
    ]
    public static let tooltip = "If Kouen or the Mac was asleep at the scheduled time, run one missed occurrence when it wakes within this window. Older misses are skipped."

    public static func isValid(_ s: Int) -> Bool {
        s == 0 || (60...maxSeconds).contains(s)
    }

    public static func isMissed(nextRunAt: Date?, graceSeconds: Int?, now: Date) -> Bool {
        guard let nextRunAt, let grace = graceSeconds, grace > 0 else { return false }
        return now.timeIntervalSince(nextRunAt) > TimeInterval(grace)
    }

    public static func missedStatus(scheduled: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return "missed: \(formatter.string(from: scheduled))"
    }
}
