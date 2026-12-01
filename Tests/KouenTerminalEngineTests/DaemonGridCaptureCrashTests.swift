import XCTest
@testable import KouenTerminalEngine

/// The daemon's `capture-pane` / `kouenGetBlock` / paste-review paths (`RealPty.captureGrid`,
/// `block(id:)`, `reviewPasteSequence`) replay retained output through a fresh
/// `KouenGridTerminal` at the pane's size, with no resize. These pin that replay path against the
/// v4.24.5 `CellGrid.slide` overrun.
final class DaemonGridCaptureCrashTests: XCTestCase {
    /// Mirrors `captureGrid` on a pane taller than the grid's 128 spare rows.
    func testCaptureOnTallPaneWithMultiRowScroll() throws {
        let term = try XCTUnwrap(KouenGridTerminal(cols: 80, rows: 200))
        term.maxScrollbackLines = 100_000
        term.feed("top\r\n\u{1b}[199S")
        term.feed("\u{1b}[200;1Hbottom")
        let lines = term.captureLines(joinWrapped: false)
        XCTAssertEqual(lines.last, "bottom")
    }

    /// Mirrors `reviewPasteSequence`'s fixed 80×24 replay: a huge `CSI n S` is clamped to the
    /// region height, so it never slides past the spare rows (safe before and after the fix).
    func testPasteReviewSizedReplayWithHugeScroll() throws {
        let term = try XCTUnwrap(KouenGridTerminal(cols: 80, rows: 24))
        term.feed("a\r\n\u{1b}[65535S\u{1b}[?2004h")
        XCTAssertEqual(term.readGrid()?.cells.count, 80 * 24)
    }
}
