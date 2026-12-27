import AppKit
import XCTest
@testable import KouenApp

/// Files over the preview limit show one end, read-only, with Load more (TC-1012, TC-1013).
@MainActor
final class PartialFilePreviewTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    /// 100-byte lines, numbered so a test can tell which end is on screen.
    private func write(_ name: String, lines: Int) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        let text = (0..<lines).map { String(format: "%08d,", $0) + String(repeating: "x", count: 90) + "\n" }.joined()
        try Data(text.utf8).write(to: url)
        return url
    }

    private func wait(_ what: String, until done: () -> Bool) async throws {
        for _ in 0..<200 {
            if done() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("timed out: \(what)")
    }

    func testFileTabShowsTheEndOfALargeLogAndLoadsMore() async throws {
        let view = FileEditorView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        view.load(path: try write("history.jsonl", lines: 60_000).path)
        try await wait("part") { view.isPartial && view.isShowingSyntaxView }
        XCTAssertEqual(view.partialBannerText, "Last 1 MB of 6 MB · read-only")
        XCTAssertTrue(view.loadedText.contains("00059999,"))
        XCTAssertFalse(view.loadedText.contains("00000000,"))

        view.loadMore()
        try await wait("2 MB") { view.partialBannerText.contains("2 MB") }
        view.loadMore()
        try await wait("4 MB") { view.partialBannerText.contains("4 MB") }
        view.loadMore()
        try await wait("whole file") { !view.isPartial }
        XCTAssertTrue(view.loadedText.hasPrefix("00000000,"))
        XCTAssertTrue(view.isShowingSyntaxView)
    }

    func testSavingAPartNeverTouchesTheFile() async throws {
        let url = try write("history.jsonl", lines: 60_000)
        let before = try Data(contentsOf: url)
        let view = FileEditorView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        view.load(path: url.path)
        try await wait("part") { view.isPartial }
        view.debugSetText("broken")
        view.save()
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    func testEditingIsBlockedOnlyWhileAPartIsLoaded() {
        let view = SyntaxTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        var saved: String?
        view.onSave = { saved = $0 }
        view.load(text: "one\ntwo", fileExtension: "txt")
        view.isReadOnly = true
        view.enterInsertMode()
        XCTAssertFalse(view.isEditMode)
        view.saveNow()
        XCTAssertNil(saved)

        view.isReadOnly = false
        view.enterInsertMode()
        XCTAssertTrue(view.isEditMode)
        view.saveNow()
        XCTAssertEqual(saved, "one\ntwo")
    }

    func testLargeCSVShowsTheBeginningAsATable() async throws {
        let view = FileEditorView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        view.load(path: try write("big.csv", lines: 60_000).path)
        try await wait("table") { view.isShowingTable && view.isPartial }
        XCTAssertTrue(view.partialBannerText.hasPrefix("First 1 MB"))
    }

    func testOpeningASmallFileNextIsEditableAgain() async throws {
        let view = FileEditorView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        view.load(path: try write("history.jsonl", lines: 60_000).path)
        try await wait("part") { view.isPartial }
        let small = tempDir.appendingPathComponent("small.txt")
        try "hi".write(to: small, atomically: true, encoding: .utf8)
        view.load(path: small.path)
        XCTAssertFalse(view.isPartial)
        view.debugSetText("changed")
        view.save()
        XCTAssertEqual(try String(contentsOf: small, encoding: .utf8), "changed")
    }

    func testSidebarViewerShowsAPartAndProtectsTheFile() async throws {
        let url = try write("history.jsonl", lines: 20_000)
        let viewer = FileViewerViewController()
        viewer.loadViewIfNeeded()
        viewer.load(path: url.path)
        try await wait("part") { viewer.isPartial && viewer.isShowingSyntaxView }
        XCTAssertEqual(viewer.partialBannerText, "Last 1 MB of 2 MB · read-only")
        viewer.loadMore()
        try await wait("whole file") { !viewer.isPartial }
    }
}
