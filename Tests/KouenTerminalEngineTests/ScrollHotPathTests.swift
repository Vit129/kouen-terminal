import Foundation
import XCTest
@testable import KouenTerminalEngine

/// Semantics pinned for the scroll / print hot-path rewrite: per-row wrap + prompt-mark bookkeeping
/// across region scrolls, scrollback trimming of wrapped vs unwrapped rows, run-based damage
/// shifting, and the burst fast path of the codepoint run printer against the per-scalar path.
final class ScrollHotPathTests: XCTestCase {
    private func term(_ cols: Int, _ rows: Int) -> TerminalEmulator { TerminalEmulator(cols: cols, rows: rows) }

    private let promptMark = "\u{1b}]133;A\u{07}"

    // MARK: - Row state across scrolls

    /// A scroll inside a sub-region must move the soft-wrap flags and prompt marks with their rows
    /// and clear them on the freed bottom row; rows outside the region keep theirs.
    func testRegionScrollMovesWrapFlagsAndMarksWithRows() {
        let t = term(4, 6)
        // Row 0 soft-wraps into row 1 ("abcd" + "efgh"), row 2 is a marked prompt line "P".
        t.feed("abcdefgh\r\n")                 // rows 0,1 wrapped pair; cursor row 2
        t.feed(promptMark + "P\r\nQ\r\nR")     // row 2 marked "P", row 3 "Q", row 4 "R"
        XCTAssertNotNil(t.mark(atBufferLine: 2))
        t.feed("\u{1b}[3;5r")                  // region rows 2...4 (1-based 3..5)
        t.feed("\u{1b}[5;1H\n")                // LF at region bottom: rows 2..4 scroll up by one
        // The marked "P" row left the region (no history for a sub-region): mark gone, others shift.
        XCTAssertNil(t.mark(atBufferLine: 2))
        XCTAssertNil(t.mark(atBufferLine: 3))
        XCTAssertEqual(t.captureLines(joinWrapped: false), ["abcd", "efgh", "Q", "R", "", ""])
        // Rows 0/1 are outside the region: still one wrapped logical line.
        XCTAssertEqual(t.captureLines(joinWrapped: true).first, "abcdefgh")
        XCTAssertEqual(t.historyCount, 0)
    }

    func testMarkAndWrapFlagTravelIntoHistoryOnFullScroll() {
        let t = term(4, 3)
        t.feed(promptMark + "abcdefgh")        // marked, wraps row0 -> row1
        t.feed("\r\nx\r\ny\r\nz")              // pushes rows 0 and 1 into history
        XCTAssertGreaterThanOrEqual(t.historyCount, 2)
        XCTAssertNotNil(t.mark(atBufferLine: 0))
        XCTAssertNil(t.mark(atBufferLine: 1))
        XCTAssertEqual(t.captureLines(joinWrapped: true).first, "abcdefgh")
    }

    // MARK: - Scrollback trimming

    /// An unwrapped row is stored without trailing blanks; a soft-wrapped row keeps them so the
    /// wide-glyph deferral gap can be recognised and dropped when the line is re-joined.
    func testScrollbackKeepsBlanksOnlyForWrappedRows() {
        let t = term(5, 2)
        t.feed("abcd中")                       // wide glyph deferred: row0 = "abcd " (wrapped), row1 = "中"
        t.feed("\r\nq\r\nr\r\ns")              // scroll everything above into history
        XCTAssertEqual(t.captureLines(joinWrapped: true).first, "abcd中")
        let unwrapped = t.bufferLine(2)        // the row holding "q" (unwrapped)
        XCTAssertEqual(unwrapped.first?.codepoint, UInt32(UInt8(ascii: "q")))
        XCTAssertTrue(unwrapped.dropFirst().allSatisfy { $0 == .blank })
    }

    func testBlankDetectionMatchesDerivedEquality() {
        var c = TerminalGridCell.blank
        XCTAssertTrue(c.isDefaultBlank)
        c.background = .palette(0); XCTAssertFalse(c.isDefaultBlank); XCTAssertNotEqual(c, .blank)
        c = .blank; c.hyperlinkID = 1; XCTAssertFalse(c.isDefaultBlank)
        c = .blank; c.combining1 = 0x0E48; XCTAssertFalse(c.isDefaultBlank)
        c = .blank; c.width = .spacerTail; XCTAssertFalse(c.isDefaultBlank)
        c = .blank; c.excludedFromCopy = true; XCTAssertFalse(c.isDefaultBlank)
        c = .blank; c.underline = .curly; XCTAssertFalse(c.isDefaultBlank)
        c = .blank; c.codepoint = 0x20; XCTAssertFalse(c.isDefaultBlank)
    }

    /// Erased rows carry the active background (BCE): a scroll must not blank them to the default.
    func testScrollFillsNewRowsWithPenBackground() {
        let t = term(4, 3)
        t.feed("\u{1b}[44m\u{1b}[3;1H\n\n")    // blue background, scroll twice
        let snap = t.readGrid()
        XCTAssertEqual(snap.cells[0].background, .none)          // old blank row that scrolled up
        XCTAssertEqual(snap.cells[1 * 4].background, .palette(4))
        XCTAssertEqual(snap.cells[2 * 4].background, .palette(4))
    }

    // MARK: - Damage

    func testScatteredDamageRunsShiftWithTheScroll() {
        let t = term(10, 8)
        _ = t.consumeDamage()
        t.feed("\u{1b}[2;1HA\u{1b}[3;1HB\u{1b}[6;1HC\u{1b}[8;1H\n")
        let d = t.consumeDamage()
        XCTAssertEqual(d.scroll, -1)
        // Fresh rows: A,B,C (moved up one, still dirty) at 0,1,4 and the new band at 7. The other
        // rows merely moved, so they are the shift-reusable remainder.
        var reusable = IndexSet()
        for r in [2, 3, 5, 6] { reusable.insert(r) }
        XCTAssertEqual(d.scrolledRows, reusable)
    }

    // MARK: - Burst path equivalence

    /// Deterministic mixed ASCII / Thai (with combining marks and SARA AM) / CJK / emoji input at
    /// narrow widths, so the burst stops at margins, wide glyphs, marks and wraps constantly.
    func testBurstPathMatchesScalarPathOnMixedText() {
        let pool: [Unicode.Scalar] = [
            "a", "b", " ", "z", "ก", "ข", "\u{0E31}", "\u{0E48}", "\u{0E33}", "中", "文", "é",
            "🚀", "✓", "\r", "\n",
        ]
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func next() -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int(seed >> 33)
        }
        for cols in [3, 4, 5, 7, 10] {
            var text = String.UnicodeScalarView()
            for _ in 0 ..< 600 { text.append(pool[next() % pool.count]) }
            let bytes = Array(String(text).utf8)
            let scalar = TerminalEmulator(cols: cols, rows: 4)
            scalar.feedScalarwise(bytes)
            let bulk = TerminalEmulator(cols: cols, rows: 4)
            bulk.feed(bytes)
            XCTAssertEqual(bulk.readGrid(), scalar.readGrid(), "cols=\(cols)")
            XCTAssertEqual(bulk.historyCount, scalar.historyCount, "cols=\(cols)")
            XCTAssertEqual(bulk.captureLines(joinWrapped: true), scalar.captureLines(joinWrapped: true), "cols=\(cols)")
            XCTAssertEqual(bulk.consumeDamage().rows, scalar.consumeDamage().rows, "cols=\(cols)")
        }
    }
}
