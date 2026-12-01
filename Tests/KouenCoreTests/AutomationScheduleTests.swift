import Foundation
import KouenIPC
import XCTest

final class AutomationScheduleTests: XCTestCase {
    func testCodableRoundTripAllKinds() throws {
        let samples: [AutomationSchedule] = [
            .manual,
            .interval(30),
            .hourly(minute: 15),
            .daily(hour: 9, minute: 30),
            .weekdays(hour: 8, minute: 45),
            .weekly(weekday: 5, hour: 17, minute: 0),
            .cron("*/15 9-17 * * 1-5")
        ]
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for sample in samples {
            let data = try encoder.encode(sample)
            let decoded = try decoder.decode(AutomationSchedule.self, from: data)
            XCTAssertEqual(decoded, sample)
        }
    }

    func testCronExpressionStringsForPresets() {
        XCTAssertNil(AutomationSchedule.manual.cronExpression)
        XCTAssertNil(AutomationSchedule.interval(15).cronExpression)
        XCTAssertEqual(AutomationSchedule.hourly(minute: 15).cronExpression, "15 * * * *")
        XCTAssertEqual(AutomationSchedule.daily(hour: 9, minute: 30).cronExpression, "30 9 * * *")
        XCTAssertEqual(AutomationSchedule.weekdays(hour: 8, minute: 5).cronExpression, "5 8 * * 1-5")
        XCTAssertEqual(AutomationSchedule.weekly(weekday: 0, hour: 18, minute: 0).cronExpression, "0 18 * * 0")
        XCTAssertEqual(AutomationSchedule.cron("0 0 1 * *").cronExpression, "0 0 1 * *")
    }

    func testIsValidModel() {
        XCTAssertTrue(AutomationOptions.isValidModel("claude-opus-4-5"))
        XCTAssertTrue(AutomationOptions.isValidModel("gpt-5.1"))
        XCTAssertTrue(AutomationOptions.isValidModel("anthropic/claude-3.7:latest"))

        XCTAssertFalse(AutomationOptions.isValidModel(""))
        XCTAssertFalse(AutomationOptions.isValidModel("a b"))
        XCTAssertFalse(AutomationOptions.isValidModel("x;rm"))
        XCTAssertFalse(AutomationOptions.isValidModel("$(x)"))
        XCTAssertFalse(AutomationOptions.isValidModel(String(repeating: "a", count: 65)))
    }

    func testValidationError() {
        XCTAssertNil(AutomationSchedule.manual.validationError())
        XCTAssertNil(AutomationSchedule.interval(1).validationError())
        XCTAssertNotNil(AutomationSchedule.interval(0).validationError())

        XCTAssertNotNil(AutomationSchedule.daily(hour: 24, minute: 0).validationError())
        XCTAssertNotNil(AutomationSchedule.daily(hour: 9, minute: 60).validationError())
        XCTAssertNotNil(AutomationSchedule.hourly(minute: -1).validationError())
        XCTAssertNotNil(AutomationSchedule.weekly(weekday: 7, hour: 9, minute: 0).validationError())
        XCTAssertNotNil(AutomationSchedule.cron("   ").validationError())
        XCTAssertNil(AutomationSchedule.cron("0 9 * * *").validationError())
    }

    func testClampedTimeout() {
        XCTAssertEqual(AutomationOptions().clampedTimeout(), 60)
        XCTAssertEqual(AutomationOptions(precheckTimeoutSeconds: 0).clampedTimeout(), 1)
        XCTAssertEqual(AutomationOptions(precheckTimeoutSeconds: 999).clampedTimeout(), 600)
        XCTAssertEqual(AutomationOptions(precheckTimeoutSeconds: 120).clampedTimeout(), 120)
    }

    func testIsValidBranchName() {
        XCTAssertTrue(AutomationOptions.isValidBranchName("main"))
        XCTAssertTrue(AutomationOptions.isValidBranchName("release/1.2"))
        XCTAssertTrue(AutomationOptions.isValidBranchName("feature/x_y"))

        XCTAssertFalse(AutomationOptions.isValidBranchName("-rf"))
        XCTAssertFalse(AutomationOptions.isValidBranchName("a b"))
        XCTAssertFalse(AutomationOptions.isValidBranchName("x;y"))
        XCTAssertFalse(AutomationOptions.isValidBranchName("a..b"))
        XCTAssertFalse(AutomationOptions.isValidBranchName(""))
        XCTAssertFalse(AutomationOptions.isValidBranchName("feature/"))
        XCTAssertFalse(AutomationOptions.isValidBranchName("main.lock"))
        XCTAssertFalse(AutomationOptions.isValidBranchName(String(repeating: "a", count: 101)))
    }
}
