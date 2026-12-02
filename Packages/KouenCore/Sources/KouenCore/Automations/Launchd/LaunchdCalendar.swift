import Foundation
import KouenIPC

public struct LaunchdCalendarError: Error, Equatable, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
}

/// Maps an `AutomationSchedule` onto launchd's `StartInterval` / `StartCalendarInterval`.
public enum LaunchdCalendar {
    public enum Mapping: Equatable, Sendable {
        case none
        case interval(seconds: Int)
        case calendar([[String: Int]])
    }

    public static let maxEntries = 64

    public static func mapping(for schedule: AutomationSchedule) -> Result<Mapping, LaunchdCalendarError> {
        switch schedule.kind {
        case .manual:
            return .success(.none)
        case .interval:
            guard let n = schedule.intervalMinutes, n >= 1 else {
                return .failure(LaunchdCalendarError("Interval must be at least 1 minute"))
            }
            return .success(.interval(seconds: n * 60))
        case .hourly, .daily, .weekdays, .weekly, .cron:
            guard let text = schedule.cronExpression, let cron = try? CronExpression(text) else {
                return .failure(LaunchdCalendarError("Invalid cron expression"))
            }
            return calendarMapping(cron)
        }
    }

    private static func calendarMapping(_ cron: CronExpression) -> Result<Mapping, LaunchdCalendarError> {
        // launchd ANDs day-of-month with weekday, cron ORs them.
        if cron.domRestricted && cron.dowRestricted {
            return .failure(LaunchdCalendarError(
                "launchd cannot combine day-of-month and day-of-week; use the Kouen runner or pick one"))
        }
        // An unrestricted field omits its key (a full-range set is the same as `*`).
        func axis(_ key: String, _ values: Set<Int>, fullCount: Int) -> (String, [Int])? {
            values.count >= fullCount ? nil : (key, values.sorted())
        }
        let axes: [(String, [Int])] = [
            axis("Minute", cron.minutes, fullCount: 60),
            axis("Hour", cron.hours, fullCount: 24),
            cron.domRestricted ? axis("Day", cron.daysOfMonth, fullCount: 31) : nil,
            axis("Month", cron.months, fullCount: 12),
            cron.dowRestricted ? axis("Weekday", cron.daysOfWeek, fullCount: 7) : nil,
        ].compactMap { $0 }

        let total = axes.reduce(1) { $0 * $1.1.count }
        guard total <= maxEntries else {
            return .failure(LaunchdCalendarError(
                "This expression needs \(total) launchd entries (limit \(maxEntries)); simplify it or use the Kouen runner"))
        }
        var entries: [[String: Int]] = [[:]]
        for (key, values) in axes {
            entries = entries.flatMap { entry in
                values.map { v in
                    var e = entry
                    e[key] = v
                    return e
                }
            }
        }
        return .success(.calendar(entries))
    }
}
