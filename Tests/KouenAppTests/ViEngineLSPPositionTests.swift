import XCTest
import AppKit
import KouenLSP
@testable import KouenApp

/// Regression tests for ViEngine.lspPosition line/column calculation (UTF-16).
@MainActor
final class ViEngineLSPPositionTests: XCTestCase {
    func testLSPPositionMatchesReproAndUTF16Columns() {
        let engine = ViEngine()
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        tv.string = "let foo = 1\nlet bar = 2"

        tv.setSelectedRange(NSRange(location: 4, length: 0))
        XCTAssertEqual(engine.lspPosition(tv), LSPPosition(line: 0, character: 4))

        tv.setSelectedRange(NSRange(location: 16, length: 0))
        XCTAssertEqual(engine.lspPosition(tv), LSPPosition(line: 1, character: 4))

        // Line start and newline boundary
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertEqual(engine.lspPosition(tv), LSPPosition(line: 0, character: 0))

        tv.setSelectedRange(NSRange(location: 12, length: 0))
        XCTAssertEqual(engine.lspPosition(tv), LSPPosition(line: 1, character: 0))

        // UTF-16 column with surrogate pair emoji (😀 takes 2 UTF-16 code units).
        tv.string = "let x = \"😀\"\nlet y = 1"
        let emojiLineEnd = ("let x = \"😀\"" as NSString).length
        tv.setSelectedRange(NSRange(location: emojiLineEnd, length: 0))
        XCTAssertEqual(engine.lspPosition(tv), LSPPosition(line: 0, character: 12))
    }
}
