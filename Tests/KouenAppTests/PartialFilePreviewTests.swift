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
        view.onSave = { saved = $0; return true }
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

    private func show(_ view: NSView) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        return window
    }

    /// Regression: files over 128 KB arrive after the tab took focus, and ⌘F went to the terminal.
    func testFindWorksInATabWhoseContentArrivesLate() async throws {
        for (name, lines) in [("medium.txt", 3_000), ("medium.csv", 3_000), ("history.jsonl", 60_000), ("big.csv", 60_000)] {
            let view = FileEditorView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
            let window = show(view)
            view.load(path: try write(name, lines: lines).path)
            view.focusActiveView()
            XCTAssertTrue(MenuTarget.findInFile(from: window.firstResponder), "\(name): still loading, not the terminal's find")
            try await wait(name) { view.isShowingSyntaxView || view.isShowingTable }
            XCTAssertFalse(window.firstResponder === view || window.firstResponder === window, name)
            XCTAssertTrue(MenuTarget.findInFile(from: window.firstResponder), name)
            XCTAssertTrue(view.isShowingSyntaxView, name)
            window.close()
        }
    }

    func testFocusOutsideTheFileIsLeftAloneWhenContentArrives() async throws {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let view = FileEditorView(frame: host.bounds)
        let terminal = NSTextView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        host.addSubview(view)
        host.addSubview(terminal)
        let window = show(host)
        window.makeFirstResponder(terminal)
        view.load(path: try write("medium.txt", lines: 3_000).path)
        try await wait("text") { view.isShowingSyntaxView }
        XCTAssertTrue(window.firstResponder === terminal)
        window.close()
    }

    func testCompletedCodeFileStaysText() async throws {
        let viewer = FileViewerViewController()
        viewer.loadViewIfNeeded()
        viewer.load(path: try write("data.json", lines: 12_000).path)
        try await wait("part") { viewer.isPartial && viewer.isShowingSyntaxView }
        viewer.loadMore()
        try await wait("whole file") { !viewer.isPartial }
        XCTAssertTrue(viewer.isShowingSyntaxView)
    }

    /// A log that keeps growing must not take the keyboard from the terminal.
    func testReloadAfterAChangeOnDiskDoesNotTakeFocus() async throws {
        let url = try write("live.log", lines: 12_000)
        let viewer = FileViewerViewController()
        let window = show(NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400)))
        viewer.view.frame = window.contentView!.bounds
        let terminal = NSTextView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        window.contentView?.addSubview(viewer.view)
        window.contentView?.addSubview(terminal)
        viewer.load(path: url.path)
        try await wait("part") { viewer.isPartial && viewer.isShowingSyntaxView }
        XCTAssertFalse(window.firstResponder === window, "opening the file focuses it")

        window.makeFirstResponder(terminal)
        let before = viewer.partialBannerText
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(String(repeating: "new line\n", count: 120_000).utf8))
        try handle.close()
        try await wait("reload") { viewer.partialBannerText != before }
        XCTAssertTrue(window.firstResponder === terminal)
        window.close()
    }

    func testBannerLeavesWithADeletedFile() async throws {
        let url = try write("history.jsonl", lines: 60_000)
        let view = FileEditorView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        view.load(path: url.path)
        try await wait("part") { view.isPartial }
        try FileManager.default.removeItem(at: url)
        view.load(path: url.path)
        XCTAssertFalse(view.isPartial)
    }
}
