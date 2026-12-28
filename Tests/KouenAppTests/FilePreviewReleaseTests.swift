import XCTest
import AppKit
import KouenCore
import WebKit
@testable import KouenApp

@MainActor
final class FilePreviewReleaseTests: XCTestCase {
    func test_TS_2342_FE_UT_dirtyDetectsSameLengthEditAndRevert() {
        let view = SyntaxTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
        view.load(text: "hello world", fileExtension: "txt")
        view.debugSetText("hello_world")          // same UTF-16 length, different content
        XCTAssertTrue(view.isDirty)
        view.debugSetText("hello world!")         // length fast path
        XCTAssertTrue(view.isDirty)
        view.debugSetText("hello world")
        XCTAssertFalse(view.isDirty)
    }

    func test_TS_2343_FE_UT_markdownReleaseDropsWebViewAndUpdateRecreatesIt() {
        let view = MarkdownPreviewView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        view.load(markdown: "# hi", fileURL: nil)
        XCTAssertTrue(view.subviews.contains { $0 is WKWebView })
        view.releaseWebView()
        XCTAssertFalse(view.subviews.contains { $0 is WKWebView })
        view.update(markdown: "# again")          // must reload, not silently render nothing
        XCTAssertTrue(view.subviews.contains { $0 is WKWebView })
        // Re-releasing after recreation must also cleanly remove the script message handler.
        view.releaseWebView()
        XCTAssertFalse(view.subviews.contains { $0 is WKWebView })
    }

    func testFileEditorPersistenceSaveReportsFailureAndSuccess() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kouen-save-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let goodPath = dir.appendingPathComponent("ok.txt").path
        XCTAssertTrue(FileEditorPersistence.save("saved", to: goodPath))
        XCTAssertEqual(try String(contentsOfFile: goodPath, encoding: .utf8), "saved")

        let badPath = dir.appendingPathComponent("missing-dir/fail.txt").path
        XCTAssertFalse(FileEditorPersistence.save("nope", to: badPath))
    }
}
