import Foundation
import KouenCore
import KouenIPC

public enum AutomationScheduleFormatter {
    private static let weekdayNames = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]

    public static func label(_ schedule: AutomationSchedule?, intervalMinutes: Int?) -> String? {
        guard let schedule else {
            guard let intervalMinutes else { return nil }
            return intervalMinutes == 0 ? "Manual" : "\(intervalMinutes)m"
        }
        switch schedule.kind {
        case .manual:
            return "Manual"
        case .interval:
            let m = schedule.intervalMinutes ?? intervalMinutes ?? 0
            return m == 0 ? "Manual" : "\(m)m"
        case .hourly:
            return String(format: "Hourly :%02d", schedule.minute ?? 0)
        case .daily:
            return String(format: "Daily %02d:%02d", schedule.hour ?? 9, schedule.minute ?? 0)
        case .weekdays:
            return String(format: "Weekdays %02d:%02d", schedule.hour ?? 9, schedule.minute ?? 0)
        case .weekly:
            let idx = max(0, min(6, schedule.weekday ?? 1))
            return String(format: "Weekly %@ %02d:%02d", weekdayNames[idx], schedule.hour ?? 9, schedule.minute ?? 0)
        case .cron:
            return "Cron \(schedule.cron ?? "")"
        }
    }

    /// Extra preview line for the launchd runner: the mapping summary, or the error that blocks Create.
    public static func launchdLine(_ schedule: AutomationSchedule) -> (text: String, isError: Bool) {
        switch LaunchdCalendar.mapping(for: schedule) {
        case .failure(let error):
            return (error.message, true)
        case .success(.none):
            return ("launchd: runs only when you click Run now", false)
        case .success(.interval(let seconds)):
            return ("launchd: every \(seconds / 60) minutes", false)
        case .success(.calendar(let entries)):
            return ("launchd: \(entries.count) calendar \(entries.count == 1 ? "entry" : "entries")", false)
        }
    }

    public static func previewLine(
        choice: AutomationScheduleDraft.Choice,
        cron: String?,
        nextRun: Date?,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        switch choice {
        case .manual:
            return "Runs only when you click Run now"
        case .interval(let n):
            switch n {
            case 60: return "Every 1 hour"
            case 120: return "Every 2 hours"
            case 1440: return "Every 24 hours"
            default: return "Every \(n) minutes"
            }
        case .hourly, .daily, .weekdays, .weekly, .cron:
            let cronText = cron ?? ""
            guard let nextRun else { return "Cron: \(cronText)" }
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.timeZone = timeZone
            formatter.dateStyle = .medium
            formatter.timeStyle = .short
            return "Cron: \(cronText) | Next run: \(formatter.string(from: nextRun))"
        }
    }
}
