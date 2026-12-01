import Foundation
import XCTest
@testable import KouenCore

final class AutomationWorktreeNamingTests: XCTestCase {
    func testFixedDateAndDistinctSeconds() {
        let id = UUID(uuidString: "A1B2C3D4-E5F6-4789-ABCD-0123456789AB")!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let d1 = cal.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 9, minute: 5, second: 3))!
        let d2 = d1.addingTimeInterval(1)

        let n1 = AutomationWorktreeNaming.names(automationID: id, at: d1)
        XCTAssertEqual(n1.folder, "auto-a1b2c3d4-20261202-090503")
        XCTAssertEqual(n1.branch, "auto/a1b2c3d4-20261202-090503")

        let n2 = AutomationWorktreeNaming.names(automationID: id, at: d2)
        XCTAssertNotEqual(n1.folder, n2.folder)
        XCTAssertNotEqual(n1.branch, n2.branch)
    }
}
