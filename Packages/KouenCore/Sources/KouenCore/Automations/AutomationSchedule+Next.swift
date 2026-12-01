import Foundation
import KouenIPC

extension AutomationSchedule {
    public func nextRun(after: Date, calendar: Calendar = .current) -> Date? {
        switch kind {
        case .manual:
            return nil
        case .interval:
            guard let m = intervalMinutes, m >= 1 else { return nil }
            return after.addingTimeInterval(TimeInterval(m * 60))
        case .hourly, .daily, .weekdays, .weekly, .cron:
            guard let expr = cronExpression, let parsed = try? CronExpression(expr) else {
                return nil
            }
            return parsed.nextRun(after: after, calendar: calendar)
        }
    }

    public func syntaxError() -> String? {
        if let rangeErr = validationError() {
            return rangeErr
        }
        switch kind {
        case .manual, .interval:
            return nil
        case .hourly, .daily, .weekdays, .weekly, .cron:
            guard let expr = cronExpression else { return "Missing cron expression" }
            do {
                _ = try CronExpression(expr)
                return nil
            } catch CronExpression.ParseError.fieldCount {
                return "Cron expression must have 5 fields"
            } catch CronExpression.ParseError.badToken(let token) {
                return "Invalid cron token '\(token)'"
            } catch CronExpression.ParseError.outOfRange(let token) {
                return "Out-of-range cron value '\(token)'"
            } catch {
                return "Invalid cron expression"
            }
        }
    }
}
