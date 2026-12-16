import XCTest
@testable import KouenTerminalKit

final class SoftWrapCopyTests: XCTestCase {
    @MainActor
    func testSelectionJoinsSoftWrappedRowsWithoutNewline() {
        let view = KouenTerminalSurfaceView(offMainParserFramePipeline: false)
        view.testingResizeGrid(cols: 10, rows: 5)
        view.receive("abcdefghijklmnop\r\nqrs")

        XCTAssertEqual(
            view.testingLinearSelectionText(startRow: 0, startCol: 0, endRow: 2, endCol: 2),
            "abcdefghijklmnop\nqrs"
        )
    }
}
