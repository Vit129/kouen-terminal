import Foundation

/// Standard 5-field cron parser and DST-safe next-run calculator.
/// Fields: `minute (0-59) hour (0-23) day-of-month (1-31) month (1-12) day-of-week (0-7, 0 & 7 = Sunday)`.
public struct CronExpression: Sendable, Equatable {
    public enum ParseError: Error, Equatable {
        case fieldCount
        case badToken(String)
        case outOfRange(String)
    }

    public let minutes: Set<Int>
    public let hours: Set<Int>
    public let daysOfMonth: Set<Int>
    public let months: Set<Int>
    public let daysOfWeek: Set<Int>
    public let domRestricted: Bool
    public let dowRestricted: Bool

    public init(_ text: String) throws {
        let fields = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        guard fields.count == 5 else {
            throw ParseError.fieldCount
        }

        self.minutes = try Self.parseField(fields[0], min: 0, max: 59, normalizeDow: false).values
        self.hours = try Self.parseField(fields[1], min: 0, max: 23, normalizeDow: false).values
        let dom = try Self.parseField(fields[2], min: 1, max: 31, normalizeDow: false)
        self.daysOfMonth = dom.values
        self.domRestricted = dom.restricted
        self.months = try Self.parseField(fields[3], min: 1, max: 12, normalizeDow: false).values
        let dow = try Self.parseField(fields[4], min: 0, max: 7, normalizeDow: true)
        self.daysOfWeek = dow.values
        self.dowRestricted = dow.restricted
    }

    public func nextRun(after: Date, calendar: Calendar = .current) -> Date? {
        let afterComps = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: after)
        guard let minuteStart = calendar.date(from: afterComps),
              var t = calendar.date(byAdding: .minute, value: 1, to: minuteStart),
              let limit = calendar.date(byAdding: .year, value: 5, to: after)
        else {
            return nil
        }

        // Cap iterations defensively (5 years of days + hours + minutes).
        var iterations = 0
        let maxIterations = 5 * 366 * 24 + 1000
        while t <= limit, iterations < maxIterations {
            iterations += 1
            let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute, .weekday], from: t)
            guard let year = comps.year,
                  let month = comps.month,
                  let day = comps.day,
                  let hour = comps.hour,
                  let minute = comps.minute,
                  let weekday = comps.weekday
            else {
                return nil
            }

            if !months.contains(month) {
                guard let monthStart = calendar.date(from: DateComponents(year: year, month: month, day: 1)),
                      let nextMonth = calendar.date(byAdding: .month, value: 1, to: monthStart)
                else { return nil }
                t = nextMonth
                continue
            }

            let domOk = !domRestricted || daysOfMonth.contains(day)
            let dowOk = !dowRestricted || daysOfWeek.contains(weekday - 1)
            let dayOk = (domRestricted && dowRestricted) ? (domOk || dowOk) : (domOk && dowOk)
            if !dayOk {
                guard let nextDay = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: t)) else {
                    return nil
                }
                t = nextDay
                continue
            }

            if !hours.contains(hour) {
                guard let hourStart = calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour)),
                      let nextHour = calendar.date(byAdding: .hour, value: 1, to: hourStart)
                else { return nil }
                t = nextHour
                continue
            }

            if !minutes.contains(minute) {
                guard let nextMinute = calendar.date(byAdding: .minute, value: 1, to: t) else {
                    return nil
                }
                t = nextMinute
                continue
            }

            return t
        }
        return nil
    }

    private static func parseField(
        _ field: String,
        min minVal: Int,
        max maxVal: Int,
        normalizeDow: Bool
    ) throws -> (values: Set<Int>, restricted: Bool) {
        let restricted = field != "*"
        var result: Set<Int> = []
        let parts = field.split(separator: ",", omittingEmptySubsequences: false)
        guard !parts.isEmpty else {
            throw ParseError.badToken(field)
        }

        for rawPart in parts {
            let part = String(rawPart)
            guard !part.isEmpty else {
                throw ParseError.badToken(field)
            }

            let stepSplit = part.split(separator: "/", omittingEmptySubsequences: false)
            guard stepSplit.count <= 2 else {
                throw ParseError.badToken(part)
            }

            let rangeStr = String(stepSplit[0])
            let step: Int
            if stepSplit.count == 2 {
                let stepStr = String(stepSplit[1])
                guard let parsedStep = Int(stepStr), parsedStep > 0 else {
                    throw ParseError.badToken(part)
                }
                step = parsedStep
            } else {
                step = 1
            }

            let start: Int
            let end: Int
            if rangeStr == "*" {
                start = minVal
                end = maxVal
            } else if rangeStr.contains("-") {
                let bounds = rangeStr.split(separator: "-", omittingEmptySubsequences: false)
                guard bounds.count == 2,
                      let a = Int(bounds[0]),
                      let b = Int(bounds[1])
                else {
                    throw ParseError.badToken(part)
                }
                guard (minVal...maxVal).contains(a), (minVal...maxVal).contains(b), a <= b else {
                    throw ParseError.outOfRange(part)
                }
                start = a
                end = b
            } else {
                guard let single = Int(rangeStr) else {
                    throw ParseError.badToken(part)
                }
                guard (minVal...maxVal).contains(single) else {
                    throw ParseError.outOfRange(part)
                }
                if stepSplit.count == 2 {
                    // A/S means A-max/S
                    start = single
                    end = maxVal
                } else {
                    start = single
                    end = single
                }
            }

            var v = start
            while v <= end {
                result.insert(normalizeDow && v == 7 ? 0 : v)
                v += step
            }
        }

        return (result, restricted)
    }
}
