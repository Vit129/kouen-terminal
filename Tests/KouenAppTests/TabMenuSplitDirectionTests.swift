import XCTest
import KouenIPC
@testable import KouenApp

final class TabMenuSplitDirectionTests: XCTestCase {
    func testSplitRightIsHorizontalAndSplitDownIsVertical() {
        // NSSplitView.isVertical = (direction == .horizontal): side-by-side (Right) uses .horizontal.
        XCTAssertEqual(TabMenuSplitAction.right.direction, .horizontal)
        XCTAssertEqual(TabMenuSplitAction.down.direction, .vertical)
    }
}
