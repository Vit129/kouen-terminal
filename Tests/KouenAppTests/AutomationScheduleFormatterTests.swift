import Foundation
import KouenCore
import KouenIPC
import XCTest
@testable import KouenApp

final class AutomationScheduleFormatterTests: XCTestCase {
    func testLabelForAllScheduleKindsAndLegacyFallback() {
        XCTAssertEqual(AutomationScheduleFormatter.label(.manual, intervalMinutes: 0), "Manual")
        XCTAssertEqual(AutomationScheduleFormatter.label(.interval(30), intervalMinutes: 30), "30m")
        XCTAssertEqual(AutomationScheduleFormatter.label(.hourly(minute: 15), intervalMinutes: 0), "Hourly :15")
        XCTAssertEqual(AutomationScheduleFormatter.label(.daily(hour: 9, minute: 5), intervalMinutes: 0), "Daily 09:05")
        XCTAssertEqual(AutomationScheduleFormatter.label(.weekdays(hour: 8, minute: 30), intervalMinutes: 0), "Weekdays 08:30")
        XCTAssertEqual(AutomationScheduleFormatter.label(.weekly(weekday: 1, hour: 9, minute: 0), intervalMinutes: 0), "Weekly Mon 09:00")
        XCTAssertEqual(AutomationScheduleFormatter.label(.cron("*/30 * * * *"), intervalMinutes: 0), "Cron */30 * * * *")

        // Legacy nil schedule fallback
        XCTAssertEqual(AutomationScheduleFormatter.label(nil, intervalMinutes: 60), "60m")
        XCTAssertEqual(AutomationScheduleFormatter.label(nil, intervalMinutes: 0), "Manual")
        XCTAssertNil(AutomationScheduleFormatter.label(nil, intervalMinutes: nil))
    }

    func testPreviewLineWithFixedLocaleAndTimeZone() {
        let locale = Locale(identifier: "en_US_POSIX")
        let tz = TimeZone(identifier: "UTC")!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        let next = cal.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 9, minute: 30))!

        XCTAssertEqual(
            AutomationScheduleFormatter.previewLine(choice: .manual, cron: nil, nextRun: nil, locale: locale, timeZone: tz),
            "Runs only when you click Run now"
        )
        XCTAssertEqual(
            AutomationScheduleFormatter.previewLine(choice: .interval(30), cron: nil, nextRun: nil, locale: locale, timeZone: tz),
            "Every 30 minutes"
        )
        let dailyPreview = AutomationScheduleFormatter.previewLine(
            choice: .daily, cron: "30 9 * * *", nextRun: next, locale: locale, timeZone: tz
        )
        XCTAssertTrue(dailyPreview.hasPrefix("Cron: 30 9 * * * | Next run: "))
        XCTAssertTrue(dailyPreview.contains("Dec 3, 2026"))
    }

    func testLaunchdLine() {
        XCTAssertEqual(AutomationScheduleFormatter.launchdLine(.interval(30)).text, "launchd: every 30 minutes")
        XCTAssertEqual(AutomationScheduleFormatter.launchdLine(.daily(hour: 9, minute: 0)).text, "launchd: 1 calendar entry")
        XCTAssertEqual(AutomationScheduleFormatter.launchdLine(.cron("*/15 * * * *")).text, "launchd: 4 calendar entries")
        let bad = AutomationScheduleFormatter.launchdLine(.cron("0 0 13 * 5"))
        XCTAssertTrue(bad.isError)
        XCTAssertTrue(bad.text.hasPrefix("launchd cannot combine"))
        XCTAssertFalse(AutomationScheduleFormatter.launchdLine(.manual).isError)
    }
}
