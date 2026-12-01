import Foundation
import KouenIPC
import XCTest
@testable import KouenCore

final class CronExpressionTests: XCTestCase {
    private var utcCal: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        return cal
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
        utcCal.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))!
    }

    func testEveryFifteenMinutesStrictlyAfter() throws {
        let cron = try CronExpression("*/15 * * * *")
        XCTAssertEqual(cron.nextRun(after: date(2026, 12, 2, 10, 7), calendar: utcCal), date(2026, 12, 2, 10, 15))
        XCTAssertEqual(cron.nextRun(after: date(2026, 12, 2, 10, 15), calendar: utcCal), date(2026, 12, 2, 10, 30))
    }

    func testDailyNextDay() throws {
        let cron = try CronExpression("0 9 * * *")
        XCTAssertEqual(cron.nextRun(after: date(2026, 12, 2, 9, 0), calendar: utcCal), date(2026, 12, 3, 9, 0))
    }

    func testWeekdaysSkipsWeekend() throws {
        let cron = try CronExpression("30 9 * * 1-5")
        // 2026-12-04 is Friday
        XCTAssertEqual(cron.nextRun(after: date(2026, 12, 4, 10, 0), calendar: utcCal), date(2026, 12, 7, 9, 30))
    }

    func testSundayZeroAndSevenMatch() throws {
        let c0 = try CronExpression("0 9 * * 0")
        let c7 = try CronExpression("0 9 * * 7")
        let fri = date(2026, 12, 4, 10, 0)
        let sun = date(2026, 12, 6, 9, 0)
        XCTAssertEqual(c0.nextRun(after: fri, calendar: utcCal), sun)
        XCTAssertEqual(c7.nextRun(after: fri, calendar: utcCal), sun)
    }

    func testMonthRolloverLeapDayAndDomOrDow() throws {
        let monthly = try CronExpression("0 0 1 * *")
        XCTAssertEqual(monthly.nextRun(after: date(2026, 12, 15, 0, 0), calendar: utcCal), date(2027, 1, 1, 0, 0))

        let leap = try CronExpression("0 0 29 2 *")
        XCTAssertEqual(leap.nextRun(after: date(2026, 3, 1, 0, 0), calendar: utcCal), date(2028, 2, 29, 0, 0))

        // 0 0 13 * 5 -> either 13th OR Friday
        let friOr13 = try CronExpression("0 0 13 * 5")
        // After 2026-12-02 (Wed), next Friday is 2026-12-04
        XCTAssertEqual(friOr13.nextRun(after: date(2026, 12, 2, 10, 0), calendar: utcCal), date(2026, 12, 4, 0, 0))
    }

    func testListsRangesAndSteps() throws {
        let listCron = try CronExpression("1,2,3 * * * *")
        XCTAssertEqual(listCron.nextRun(after: date(2026, 12, 2, 10, 1), calendar: utcCal), date(2026, 12, 2, 10, 2))

        let stepRange = try CronExpression("10-20/5 * * * *")
        XCTAssertEqual(stepRange.nextRun(after: date(2026, 12, 2, 10, 11), calendar: utcCal), date(2026, 12, 2, 10, 15))
        XCTAssertEqual(stepRange.nextRun(after: date(2026, 12, 2, 10, 15), calendar: utcCal), date(2026, 12, 2, 10, 20))
    }

    func testParseErrors() {
        XCTAssertThrowsError(try CronExpression("* * * *")) { err in
            XCTAssertEqual(err as? CronExpression.ParseError, .fieldCount)
        }
        XCTAssertThrowsError(try CronExpression("60 * * * *"))
        XCTAssertThrowsError(try CronExpression("*/0 * * * *"))
        XCTAssertThrowsError(try CronExpression("a * * * *"))
        XCTAssertThrowsError(try CronExpression("* * * * 8"))
    }

    func testAutomationScheduleNextRunAndSyntaxError() {
        let base = date(2026, 12, 2, 10, 0)
        XCTAssertNil(AutomationSchedule.manual.nextRun(after: base, calendar: utcCal))
        XCTAssertEqual(AutomationSchedule.interval(10).nextRun(after: base, calendar: utcCal), date(2026, 12, 2, 10, 10))
        XCTAssertEqual(AutomationSchedule.daily(hour: 9, minute: 30).nextRun(after: base, calendar: utcCal), date(2026, 12, 3, 9, 30))

        XCTAssertNil(AutomationSchedule.daily(hour: 9, minute: 30).syntaxError())
        XCTAssertNotNil(AutomationSchedule.cron("* * * *").syntaxError())
    }
}
