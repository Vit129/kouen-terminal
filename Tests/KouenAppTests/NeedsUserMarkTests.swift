import KouenIPC
import XCTest
@testable import KouenApp

@MainActor
final class NeedsUserMarkTests: XCTestCase {
    func testOnlySessionsThatNeedTheUserGetADot() {
        for status in [TabStatus.idle, .running, .done] {
            XCTAssertNil(NeedsUserMark.color(for: status), "\(status)")
        }
        XCTAssertEqual(NeedsUserMark.color(for: .waiting), KouenDesign.chrome.waiting)
        XCTAssertEqual(NeedsUserMark.color(for: .error), KouenDesign.chrome.danger)
    }

    func testAnIconIsDimmedOnlyWhileItsAgentRests() {
        XCTAssertEqual([TabStatus.idle, .done].map(NeedsUserMark.iconOpacity), [0.5, 0.5])
        XCTAssertEqual([TabStatus.running, .waiting, .error].map(NeedsUserMark.iconOpacity), [1, 1, 1])
    }
}
