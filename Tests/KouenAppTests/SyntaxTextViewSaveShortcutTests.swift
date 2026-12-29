import XCTest
import AppKit
@testable import KouenApp

/// Regression tests for Cmd+S saving in every vi mode (not just insert mode).
@MainActor
final class SyntaxTextViewSaveShortcutTests: XCTestCase {
    private func cmdS() -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "s",
            charactersIgnoringModifiers: "s",
            isARepeat: false,
            keyCode: 1
        )!
    }

    private func plainKey(_ chars: String) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: chars,
            charactersIgnoringModifiers: chars,
            isARepeat: false,
            keyCode: 0
        )!
    }

    func testCmdSSavesInNormalVisualAndInsertModes() {
        let view = SyntaxTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        view.load(text: "hello", fileExtension: "txt")
        var saveCount = 0
        view.onSave = { _ in
            saveCount += 1
            return true
        }

        // Normal mode
        view.debugSetText("normal edit")
        XCTAssertEqual(view.viMode, .normal)
        XCTAssertTrue(view.dispatchViKey(cmdS()))
        XCTAssertEqual(saveCount, 1, "Cmd+S must save in normal mode")
        XCTAssertFalse(view.isDirty)
        XCTAssertEqual(view.viMode, .normal)

        // Visual mode
        XCTAssertTrue(view.dispatchViKey(plainKey("v")))
        XCTAssertEqual(view.viMode, .visual(line: false))
        view.debugSetText("visual edit")
        XCTAssertTrue(view.dispatchViKey(cmdS()))
        XCTAssertEqual(saveCount, 2, "Cmd+S must save in visual mode")
        XCTAssertFalse(view.isDirty)
        XCTAssertEqual(view.viMode, .visual(line: false), "Cmd+S must only leave insert mode, not visual mode")

        // Insert mode
        view.enterInsertMode()
        XCTAssertEqual(view.viMode, .insert)
        view.debugSetText("insert edit")
        XCTAssertTrue(view.dispatchViKey(cmdS()))
        XCTAssertEqual(saveCount, 3, "Cmd+S must save in insert mode")
        XCTAssertFalse(view.isDirty)
        XCTAssertEqual(view.viMode, .normal, "Cmd+S must leave insert mode after saving")
    }
}
