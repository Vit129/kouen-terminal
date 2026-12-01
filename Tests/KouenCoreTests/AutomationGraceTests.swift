import Foundation
import XCTest
@testable import KouenIPC

final class AutomationGraceTests: XCTestCase {
    func testIsMissed() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let exact = now.addingTimeInterval(-3600)
        let beyond = now.addingTimeInterval(-3601)

        XCTAssertFalse(AutomationGrace.isMissed(nextRunAt: beyond, graceSeconds: nil, now: now))
        XCTAssertFalse(AutomationGrace.isMissed(nextRunAt: beyond, graceSeconds: 0, now: now))
        XCTAssertFalse(AutomationGrace.isMissed(nextRunAt: nil, graceSeconds: 3600, now: now))
        XCTAssertFalse(AutomationGrace.isMissed(nextRunAt: exact, graceSeconds: 3600, now: now))
        XCTAssertTrue(AutomationGrace.isMissed(nextRunAt: beyond, graceSeconds: 3600, now: now))
    }

    func testIsValid() {
        XCTAssertTrue(AutomationGrace.isValid(0))
        XCTAssertTrue(AutomationGrace.isValid(60))
        XCTAssertTrue(AutomationGrace.isValid(43_200))
        XCTAssertTrue(AutomationGrace.isValid(2_592_000))

        XCTAssertFalse(AutomationGrace.isValid(-1))
        XCTAssertFalse(AutomationGrace.isValid(59))
        XCTAssertFalse(AutomationGrace.isValid(2_592_001))
    }

    func testMissedStatusFormatting() {
        let scheduled = Date(timeIntervalSince1970: 1_796_100_000)
        let utc = TimeZone(identifier: "UTC")!
        XCTAssertEqual(
            AutomationGrace.missedStatus(scheduled: scheduled, timeZone: utc),
            "missed: 2026-12-01 04:40"
        )
    }

    func testCodableBackCompat() throws {
        let emptyOptions = try JSONDecoder().decode(AutomationOptions.self, from: Data("{}".utf8))
        XCTAssertNil(emptyOptions.graceSeconds)

        let summary = AutomationSummary(
            id: UUID(),
            repoPath: "/tmp/repo",
            workspaceID: nil,
            agent: "claude",
            prompt: "hi",
            intervalMinutes: 60,
            enabled: true,
            lastRunAt: nil,
            lastRunStatus: nil,
            nextRunAt: nil,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            graceSeconds: 3600
        )
        let data = try JSONEncoder().encode(summary)
        var obj = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        obj.removeValue(forKey: "graceSeconds")
        let legacyData = try JSONSerialization.data(withJSONObject: obj)
        let decoded = try JSONDecoder().decode(AutomationSummary.self, from: legacyData)
        XCTAssertNil(decoded.graceSeconds)
    }
}
