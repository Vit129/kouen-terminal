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

    /// Regression: with a rendered Markdown preview focused, ⌘F opened the terminal's find bar.
    func testFindOpensInEveryFocusedFileViewRightAfterOpening() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for (name, text) in [("a.md", "# Title"), ("a.csv", "a,b\n1,2"), ("a.txt", "hello"), ("a.swift", "let a = 1")] {
            let file = dir.appendingPathComponent(name)
            try text.write(to: file, atomically: true, encoding: .utf8)
            for inSidebar in [true, false] {
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400),
                                      styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                if inSidebar {
                    let viewer = FileViewerViewController()
                    window.contentViewController = viewer
                    viewer.load(path: file.path)
                } else {
                    let editor = FileEditorView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
                    window.contentView = editor
                    editor.load(path: file.path)
                    editor.focusActiveView()
                }
                let label = "\(name) in \(inSidebar ? "sidebar" : "tab")"
                XCTAssertTrue(MenuTarget.findInFile(from: window.firstResponder), label)
                let text = try XCTUnwrap(window.contentView.flatMap(Self.syntaxView), label)
                XCTAssertTrue(text.isFindBarVisible && !text.isHidden, label)
                window.contentViewController = nil
                window.close()
            }
        }
        XCTAssertFalse(MenuTarget.findInFile(from: NSView()), "outside a file, the terminal keeps ⌘F")
    }

    private static func syntaxView(in view: NSView) -> SyntaxTextView? {
        view as? SyntaxTextView ?? view.subviews.lazy.compactMap(syntaxView).first
    }
}
