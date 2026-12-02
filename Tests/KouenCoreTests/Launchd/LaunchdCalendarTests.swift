import KouenCore
import KouenIPC
import XCTest

final class LaunchdCalendarTests: XCTestCase {
    private func entries(_ cron: String) -> [[String: Int]]? {
        guard case .success(.calendar(let e)) = LaunchdCalendar.mapping(for: .cron(cron)) else { return nil }
        return e
    }

    private func error(_ cron: String) -> String? {
        if case .failure(let e) = LaunchdCalendar.mapping(for: .cron(cron)) { return e.message }
        return nil
    }

    func testDaily() { XCTAssertEqual(entries("0 9 * * *"), [["Minute": 0, "Hour": 9]]) }

    func testWeekdaysFiveEntries() {
        let e = entries("30 9 * * 1-5")
        XCTAssertEqual(e?.count, 5)
        XCTAssertEqual(Set(e?.compactMap { $0["Weekday"] } ?? []), [1, 2, 3, 4, 5])
    }

    func testEveryFifteen() {
        let e = entries("*/15 * * * *")
        XCTAssertEqual(e?.count, 4)
        XCTAssertEqual(Set(e?.compactMap { $0["Minute"] } ?? []), [0, 15, 30, 45])
        XCTAssertTrue(e?.allSatisfy { $0.count == 1 } ?? false)
    }

    func testHourlyAndLeapDay() {
        XCTAssertEqual(entries("0 * * * *"), [["Minute": 0]])
        XCTAssertEqual(entries("0 0 29 2 *"), [["Minute": 0, "Hour": 0, "Day": 29, "Month": 2]])
    }

    func testSevenIsSunday() { XCTAssertEqual(entries("0 9 * * 7"), [["Minute": 0, "Hour": 9, "Weekday": 0]]) }

    func testTooManyEntries() {
        XCTAssertEqual(error("*/15 9-17 * * 1-5"),
                       "This expression needs 180 launchd entries (limit 64); simplify it or use the Kouen runner")
    }

    func testDomAndDowRejected() {
        XCTAssertEqual(error("0 0 13 * 5"),
                       "launchd cannot combine day-of-month and day-of-week; use the Kouen runner or pick one")
    }

    func testManualAndInterval() {
        XCTAssertEqual(try? LaunchdCalendar.mapping(for: .manual).get(), LaunchdCalendar.Mapping.none)
        XCTAssertEqual(try? LaunchdCalendar.mapping(for: .interval(30)).get(), .interval(seconds: 1800))
    }
}
