import AppKit
import XCTest
@testable import KouenApp

/// Regression: ⌘F in a file raised "-[__SwiftValue tag]: unrecognized selector" and opened nothing.
@MainActor
final class FileEditorFindBarTests: XCTestCase {
    func testFindBarOpens() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = SyntaxTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
        window.contentView = view
        view.load(text: "hello", fileExtension: "txt")
        XCTAssertFalse(view.isFindBarVisible)
        view.showFindBar()
        XCTAssertTrue(view.isFindBarVisible)
        window.close()
    }
}
