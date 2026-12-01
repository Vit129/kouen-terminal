import Foundation
import KouenIPC

/// Pure input-parsing, validation, and preview model for the automation schedule form.
public struct AutomationScheduleDraft: Sendable, Equatable {
    public enum Choice: Sendable, Equatable {
        case manual
        case interval(Int)
        case hourly
        case daily
        case weekdays
        case weekly
        case cron
    }

    public enum Outcome: Sendable, Equatable {
        case valid(schedule: AutomationSchedule, cron: String?, nextRun: Date?)
        case invalid(String)
    }

    public var choice: Choice
    public var timeText: String
    public var minuteText: String
    public var weekday: Int
    public var cronText: String

    public init(
        choice: Choice = .manual,
        timeText: String = "09:00",
        minuteText: String = "0",
        weekday: Int = 1,
        cronText: String = ""
    ) {
        self.choice = choice
        self.timeText = timeText
        self.minuteText = minuteText
        self.weekday = weekday
        self.cronText = cronText
    }

    /// Parses 24-hour `HH:mm` or `H:mm` (requires 2-digit minute, e.g. `9:05` or `09:05`).
    public static func parseTime(_ text: String) -> (hour: Int, minute: Int)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let hourPart = parts[0]
        let minutePart = parts[1]
        guard (1...2).contains(hourPart.count),
              minutePart.count == 2,
              hourPart.allSatisfy(\.isASCII), hourPart.allSatisfy(\.isNumber),
              minutePart.allSatisfy(\.isASCII), minutePart.allSatisfy(\.isNumber),
              let hour = Int(hourPart), (0...23).contains(hour),
              let minute = Int(minutePart), (0...59).contains(minute)
        else {
            return nil
        }
        return (hour, minute)
    }

    public func resolve(now: Date = Date(), calendar: Calendar = .current) -> Outcome {
        let schedule: AutomationSchedule
        switch choice {
        case .manual:
            schedule = .manual
            return .valid(schedule: schedule, cron: nil, nextRun: nil)

        case .interval(let minutes):
            schedule = .interval(minutes)
            if let err = schedule.validationError() {
                return .invalid(err)
            }
            return .valid(schedule: schedule, cron: nil, nextRun: nil)

        case .hourly:
            let trimmed = minuteText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed.allSatisfy(\.isASCII), trimmed.allSatisfy(\.isNumber),
                  let minute = Int(trimmed), (0...59).contains(minute)
            else {
                return .invalid("Minute must be 0-59")
            }
            schedule = .hourly(minute: minute)

        case .daily:
            guard let parsed = Self.parseTime(timeText) else {
                return .invalid("Time must be HH:mm, 24-hour, e.g. 09:30")
            }
            schedule = .daily(hour: parsed.hour, minute: parsed.minute)

        case .weekdays:
            guard let parsed = Self.parseTime(timeText) else {
                return .invalid("Time must be HH:mm, 24-hour, e.g. 09:30")
            }
            schedule = .weekdays(hour: parsed.hour, minute: parsed.minute)

        case .weekly:
            guard let parsed = Self.parseTime(timeText) else {
                return .invalid("Time must be HH:mm, 24-hour, e.g. 09:30")
            }
            schedule = .weekly(weekday: weekday, hour: parsed.hour, minute: parsed.minute)

        case .cron:
            let fields = cronText
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .split(whereSeparator: { $0.isWhitespace })
                .map(String.init)
            guard !fields.isEmpty else {
                return .invalid("Enter a 5-field cron expression: minute hour day-of-month month day-of-week")
            }
            do {
                _ = try CronExpression(cronText)
            } catch CronExpression.ParseError.fieldCount {
                return .invalid("Expected 5 fields (minute hour day-of-month month day-of-week), got \(fields.count)")
            } catch CronExpression.ParseError.badToken(let token) {
                return .invalid("Unrecognized value '\(token)'")
            } catch CronExpression.ParseError.outOfRange(let token) {
                return .invalid("Out of range: '\(token)'")
            } catch {
                return .invalid("Invalid cron expression")
            }
            schedule = .cron(fields.joined(separator: " "))
        }

        if let err = schedule.validationError() {
            return .invalid(err)
        }
        let cron = schedule.cronExpression
        guard let nextRun = schedule.nextRun(after: now, calendar: calendar) else {
            return .invalid("This expression never matches a date")
        }
        return .valid(schedule: schedule, cron: cron, nextRun: nextRun)
    }
}
