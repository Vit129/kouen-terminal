import Foundation
import XCTest
@testable import KouenTerminalEngine

/// Kitty Unicode placeholders (`U=1`): the image is transmitted as a virtual placement and then
/// positioned by U+10EEEE cells whose foreground color is the image id and whose combining marks
/// are the image row and column. Claude Code draws its image thumbnails this way.
final class KittyPlaceholderTests: XCTestCase {
    /// First entries of kitty's row/column diacritics table (index 0, 1, 2).
    private let marks = ["\u{0305}", "\u{030D}", "\u{030E}"]

    private func transmitVirtual(_ term: TerminalEmulator, id: Int, cols: Int, rows: Int) {
        let pixels = Data([UInt8](repeating: 100, count: 16 * 16 * 4)).base64EncodedString()
        term.feed("\u{1b}_Ga=T,U=1,q=2,i=\(id),f=32,s=16,v=16,c=\(cols),r=\(rows);\(pixels)\u{1b}\\")
    }

    private func placeholderRow(_ row: Int, cols: Int, id: Int) -> String {
        let cells = (0 ..< cols).map { "\u{10EEEE}" + marks[row] + marks[$0] }.joined()
        return "\u{1b}[38;2;\(id >> 16 & 0xFF);\(id >> 8 & 0xFF);\(id & 0xFF)m\(cells)\u{1b}[39m"
    }

    private func codepoints(_ term: TerminalEmulator, row: Int, cols: Int) -> [UInt32] {
        let grid = term.readGrid()
        return (0 ..< cols).map { grid.cell(row: row, col: $0)?.codepoint ?? 0 }
    }

    func testVirtualPlacementDrawsNothingUntilPlaceholdersArrive() {
        let term = TerminalEmulator(cols: 40, rows: 10)
        transmitVirtual(term, id: 42, cols: 3, rows: 2)
        XCTAssertTrue(term.readGrid().images.isEmpty)
        XCTAssertEqual(term.readGrid().cursor.row, 0)
    }

    func testPlaceholderCellsPositionTheImageAndDrawNoGlyph() throws {
        let term = TerminalEmulator(cols: 40, rows: 10)
        transmitVirtual(term, id: 42, cols: 3, rows: 2)
        term.feed("\r\n  " + placeholderRow(0, cols: 3, id: 42) + "\r\n  " + placeholderRow(1, cols: 3, id: 42))

        // One quad per run of cells, each sampling its own part of the image.
        let images = term.readGrid().images
        XCTAssertEqual(images.map { [$0.row, $0.col, $0.cols, $0.rows] }, [[1, 2, 3, 1], [2, 2, 3, 1]])
        XCTAssertEqual(images.map(\.source), [
            ImageSourceRect(x: 0, y: 0, width: 1, height: 0.5),
            ImageSourceRect(x: 0, y: 0.5, width: 1, height: 0.5),
        ])
        XCTAssertNotNil(term.image(for: images[0].id))
        XCTAssertEqual(codepoints(term, row: 1, cols: 5), [32, 32, 0, 0, 0])
    }

    /// A thumbnail scrolled half out of view, or with text over it, must not paint outside its cells.
    func testOnlyTheCellsStillOnScreenAreDrawn() {
        let term = TerminalEmulator(cols: 40, rows: 10)
        transmitVirtual(term, id: 42, cols: 3, rows: 2)
        term.feed(placeholderRow(1, cols: 3, id: 42) + "\u{1b}[1;2Hx")

        let images = term.readGrid().images
        XCTAssertEqual(images.map { [$0.row, $0.col, $0.cols] }, [[0, 0, 1], [0, 2, 1]])
        XCTAssertEqual(images.map(\.source.y), [0.5, 0.5])
        XCTAssertEqual(images.map(\.source.x), [0, Float(2) / 3])
    }

    func testPlaceholdersForAnUnknownImageDrawNoGlyph() {
        let term = TerminalEmulator(cols: 40, rows: 10)
        term.feed(placeholderRow(0, cols: 3, id: 7))
        XCTAssertTrue(term.readGrid().images.isEmpty)
        XCTAssertEqual(codepoints(term, row: 0, cols: 3), [0, 0, 0])
    }

    /// Kitty lets continuation chunks carry only `m`, so they belong to the chunk in flight.
    func testChunksWithoutAnImageIdJoinThePendingImage() {
        let term = TerminalEmulator(cols: 40, rows: 10)
        let pixels = Data([UInt8](repeating: 100, count: 16 * 16 * 4)).base64EncodedString()
        let half = pixels.count / 2
        term.feed("\u{1b}_Ga=T,U=1,q=2,i=42,f=32,s=16,v=16,c=2,r=1,m=1;\(pixels.prefix(half))\u{1b}\\")
        term.feed("\u{1b}_Gm=0;\(pixels.dropFirst(half))\u{1b}\\")
        term.feed(placeholderRow(0, cols: 2, id: 42))
        XCTAssertEqual(term.readGrid().images.count, 1)
    }

    func testTransmitThenVirtualPut() {
        let term = TerminalEmulator(cols: 40, rows: 10)
        let pixels = Data([UInt8](repeating: 100, count: 16 * 16 * 4)).base64EncodedString()
        term.feed("\u{1b}_Ga=t,q=2,i=9,f=32,s=16,v=16;\(pixels)\u{1b}\\")
        term.feed("\u{1b}_Ga=p,U=1,q=2,i=9,c=2,r=1\u{1b}\\")
        term.feed(placeholderRow(0, cols: 2, id: 9))
        XCTAssertEqual(term.readGrid().images.count, 1)
    }

    /// Kouen reads image data from the stream only. Saying OK to a file-medium probe makes the
    /// client send paths that decode to nothing, so no image ever appears.
    func testFileAndSharedMemoryMediaAreRefused() {
        let term = TerminalEmulator(cols: 40, rows: 10)
        var replies: [String] = []
        term.onResponse = { replies.append(String(decoding: $0, as: UTF8.self)) }
        let path = Data("/tmp/tty-graphics-protocol-probe".utf8).base64EncodedString()
        for medium in ["f", "t", "s"] {
            term.feed("\u{1b}_Gi=31,s=1,v=1,a=q,t=\(medium),f=32;\(path)\u{1b}\\")
        }
        XCTAssertEqual(replies.count, 3)
        XCTAssertFalse(replies.contains { $0.contains(";OK") })
    }

    /// Claude Code re-places a transmitted thumbnail with `a=p,U=1`, possibly at a new size.
    func testVirtualPutAfterTransmitAndDisplayResizesTheImage() {
        let term = TerminalEmulator(cols: 40, rows: 10)
        transmitVirtual(term, id: 42, cols: 3, rows: 2)
        term.feed("\u{1b}_Ga=p,U=1,q=2,i=42,c=2,r=1\u{1b}\\")
        term.feed(placeholderRow(0, cols: 2, id: 42))
        XCTAssertEqual(term.readGrid().images.map(\.source), [.full])
    }

    /// The Antigravity CLI transmits in chunks with `a=t`, places with `a=p,U=1`, drops the
    /// placement with `d=i` (the data stays) and may place it again.
    func testAntigravitySequence() {
        let term = TerminalEmulator(cols: 40, rows: 10)
        let pixels = Data([UInt8](repeating: 100, count: 16 * 16 * 4)).base64EncodedString()
        let half = pixels.count / 2
        term.feed("\u{1b}_Ga=t,f=32,s=16,v=16,i=5,q=2,m=1;\(pixels.prefix(half))\u{1b}\\")
        term.feed("\u{1b}_Gm=0;\(pixels.dropFirst(half))\u{1b}\\")
        term.feed("\u{1b}_Ga=p,U=1,i=5,c=2,r=1,q=2;\u{1b}\\")
        term.feed(placeholderRow(0, cols: 2, id: 5))
        XCTAssertEqual(term.readGrid().images.count, 1)

        term.feed("\u{1b}_Ga=d,d=i,i=5,q=2;\u{1b}\\")
        XCTAssertTrue(term.readGrid().images.isEmpty)
        term.feed("\u{1b}_Ga=p,U=1,i=5,c=2,r=1,q=2;\u{1b}\\")
        XCTAssertEqual(term.readGrid().images.count, 1)
    }

    func testDeleteRemovesTheVirtualImage() {
        let term = TerminalEmulator(cols: 40, rows: 10)
        transmitVirtual(term, id: 42, cols: 2, rows: 1)
        term.feed(placeholderRow(0, cols: 2, id: 42))
        term.feed("\u{1b}_Ga=d,d=I,i=42,q=2\u{1b}\\")
        XCTAssertTrue(term.readGrid().images.isEmpty)
    }
}
