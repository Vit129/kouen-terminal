import XCTest
@testable import KouenTerminalEngine

/// v4.24.5 crash (`TerminalScreen.snapshot` → `CellGrid.array` index out of range): the grid's spare
/// rows were sized with the column count from *before* a widening reflow, and a multi-row scroll
/// larger than the spare band slid the window past the end of storage.
final class CellGridSlideCrashTests: XCTestCase {
    func testScrollAfterWideningResizeDoesNotOverrunGrid() {
        let t = TerminalEmulator(cols: 1, rows: 3)
        t.resize(cols: 200, rows: 50)
        for i in 0 ..< 200 { t.feed("line \(i)\r\n") }
        t.feed("\u{1b}[49S")
        XCTAssertEqual(t.readGrid().cells.count, 200 * 50)
    }

    func testTallScreenScrollLargerThanSpareRows() {
        let t = TerminalEmulator(cols: 10, rows: 300)
        for _ in 0 ..< 5 {
            t.feed("\u{1b}[299S")
            XCTAssertEqual(t.readGrid().cells.count, 10 * 300)
        }
    }
}
