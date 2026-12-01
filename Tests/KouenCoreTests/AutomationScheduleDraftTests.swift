import Foundation
import KouenIPC
import XCTest
@testable import KouenCore

final class AutomationScheduleDraftTests: XCTestCase {
    private var utcCal: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        return cal
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        utcCal.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    func testParseTime() {
        XCTAssertEqual(AutomationScheduleDraft.parseTime("9:05")?.hour, 9)
        XCTAssertEqual(AutomationScheduleDraft.parseTime("9:05")?.minute, 5)
        XCTAssertEqual(AutomationScheduleDraft.parseTime("09:05")?.hour, 9)
        XCTAssertEqual(AutomationScheduleDraft.parseTime("23:59")?.hour, 23)
        XCTAssertEqual(AutomationScheduleDraft.parseTime("23:59")?.minute, 59)
        XCTAssertEqual(AutomationScheduleDraft.parseTime("0:00")?.hour, 0)

        XCTAssertNil(AutomationScheduleDraft.parseTime("24:00"))
        XCTAssertNil(AutomationScheduleDraft.parseTime("9:5"))
        XCTAssertNil(AutomationScheduleDraft.parseTime("0905"))
        XCTAssertNil(AutomationScheduleDraft.parseTime("9am"))
        XCTAssertNil(AutomationScheduleDraft.parseTime(""))
        XCTAssertNil(AutomationScheduleDraft.parseTime("12:60"))
    }

    func testDailyWeekdaysWeeklyAndHourly() {
        // Wed 2026-12-02 10:00 UTC
        let now = date(2026, 12, 2, 10, 0)

        let daily = AutomationScheduleDraft(choice: .daily, timeText: "9:30")
        if case let .valid(schedule, cron, nextRun) = daily.resolve(now: now, calendar: utcCal) {
            XCTAssertEqual(schedule, .daily(hour: 9, minute: 30))
            XCTAssertEqual(cron, "30 9 * * *")
            XCTAssertEqual(nextRun, date(2026, 12, 3, 9, 30))
        } else {
            XCTFail("Expected valid daily")
        }

        // Friday 2026-12-04 10:00 UTC -> Monday 2026-12-07 09:00
        let friday = date(2026, 12, 4, 10, 0)
        let weekdays = AutomationScheduleDraft(choice: .weekdays, timeText: "09:00")
        if case let .valid(_, _, nextRun) = weekdays.resolve(now: friday, calendar: utcCal) {
            XCTAssertEqual(nextRun, date(2026, 12, 7, 9, 0))
        } else {
            XCTFail("Expected valid weekdays")
        }

        // Weekly weekday 3 (Wed) 18:00 -> same day 18:00
        let weekly = AutomationScheduleDraft(choice: .weekly, timeText: "18:00", weekday: 3)
        if case let .valid(_, cron, nextRun) = weekly.resolve(now: now, calendar: utcCal) {
            XCTAssertEqual(cron, "0 18 * * 3")
            XCTAssertEqual(nextRun, date(2026, 12, 2, 18, 0))
        } else {
            XCTFail("Expected valid weekly")
        }

        // Hourly minute 15 -> 10:15
        let hourly = AutomationScheduleDraft(choice: .hourly, minuteText: "15")
        if case let .valid(_, cron, nextRun) = hourly.resolve(now: now, calendar: utcCal) {
            XCTAssertEqual(cron, "15 * * * *")
            XCTAssertEqual(nextRun, date(2026, 12, 2, 10, 15))
        } else {
            XCTFail("Expected valid hourly")
        }

        for bad in ["60", "x", ""] {
            if case .invalid(let msg) = AutomationScheduleDraft(choice: .hourly, minuteText: bad).resolve(now: now, calendar: utcCal) {
                XCTAssertEqual(msg, "Minute must be 0-59")
            } else {
                XCTFail("Expected invalid for minute '\(bad)'")
            }
        }
    }

    func testCronAndManualAndInterval() {
        let now = date(2026, 12, 2, 10, 0)

        let cron15 = AutomationScheduleDraft(choice: .cron, cronText: "*/15 * * * *")
        if case let .valid(_, cron, nextRun) = cron15.resolve(now: now, calendar: utcCal) {
            XCTAssertEqual(cron, "*/15 * * * *")
            XCTAssertEqual(nextRun, date(2026, 12, 2, 10, 15))
        } else {
            XCTFail("Expected valid cron")
        }

        let normalized = AutomationScheduleDraft(choice: .cron, cronText: "  0   9  *  *  1-5 ")
        if case let .valid(schedule, cron, _) = normalized.resolve(now: now, calendar: utcCal) {
            XCTAssertEqual(schedule, .cron("0 9 * * 1-5"))
            XCTAssertEqual(cron, "0 9 * * 1-5")
        } else {
            XCTFail("Expected valid normalized cron")
        }

        if case .invalid(let msg) = AutomationScheduleDraft(choice: .cron, cronText: "").resolve(now: now, calendar: utcCal) {
            XCTAssertEqual(msg, "Enter a 5-field cron expression: minute hour day-of-month month day-of-week")
        } else {
            XCTFail("Expected invalid empty cron")
        }

        if case .invalid(let msg) = AutomationScheduleDraft(choice: .cron, cronText: "* * * *").resolve(now: now, calendar: utcCal) {
            XCTAssertTrue(msg.contains("got 4"))
        } else {
            XCTFail("Expected invalid field count")
        }

        if case .invalid(let msg) = AutomationScheduleDraft(choice: .cron, cronText: "60 * * * *").resolve(now: now, calendar: utcCal) {
            XCTAssertTrue(msg.contains("Out of range"))
        } else {
            XCTFail("Expected out of range")
        }

        if case .invalid(let msg) = AutomationScheduleDraft(choice: .cron, cronText: "a * * * *").resolve(now: now, calendar: utcCal) {
            XCTAssertTrue(msg.contains("Unrecognized value"))
        } else {
            XCTFail("Expected bad token")
        }

        if case .invalid(let msg) = AutomationScheduleDraft(choice: .cron, cronText: "0 0 31 2 *").resolve(now: now, calendar: utcCal) {
            XCTAssertEqual(msg, "This expression never matches a date")
        } else {
            XCTFail("Expected impossible date error")
        }

        XCTAssertEqual(
            AutomationScheduleDraft(choice: .manual).resolve(now: now, calendar: utcCal),
            .valid(schedule: .manual, cron: nil, nextRun: nil)
        )
        XCTAssertEqual(
            AutomationScheduleDraft(choice: .interval(30)).resolve(now: now, calendar: utcCal),
            .valid(schedule: .interval(30), cron: nil, nextRun: nil)
        )
    }
}
