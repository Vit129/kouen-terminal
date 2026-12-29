import XCTest
import AppKit
@testable import KouenApp

/// Regression tests for external file changes while the editor holds unsaved edits.
@MainActor
final class FileEditorExternalChangeTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kouen-editor-ext-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    private func writeTempFile(_ name: String, contents: String) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        return url
    }

    private func wait(_ what: String, timeoutSeconds: Double = 2.0, until done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if done() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("timed out waiting for: \(what)")
    }

    func testExternalChangeWhileDirtyKeepsBufferAndNotifies() async throws {
        let url = try writeTempFile("note.txt", contents: "original")
        let view = FileEditorView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        var notices: [String] = []
        view.onExternalChangeNotice = { notices.append($0) }
        view.load(path: url.path)
        view.debugSetText("unsaved edits")
        XCTAssertTrue(view.isDirty)

        try Data("from disk".utf8).write(to: url)
        try await wait("external change detected") { view.hasExternalDiskChange }

        XCTAssertEqual(view.loadedText, "unsaved edits", "external change must not wipe unsaved edits")
        XCTAssertTrue(view.isDirty, "buffer must remain dirty after external change")
        XCTAssertNotNil(view.externalChangeNotice, "user must be told that the file changed on disk")
        XCTAssertEqual(notices.count, 1)
    }

    func testSaveAfterExternalChangeAsksBeforeOverwriting() async throws {
        let url = try writeTempFile("note.txt", contents: "original")
        let view = FileEditorView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        var notices: [String] = []
        view.onExternalChangeNotice = { notices.append($0) }
        var promptCount = 0
        var allowOverwrite = false
        view.confirmOverwriteExternalChange = { _ in
            promptCount += 1
            return allowOverwrite
        }
        view.load(path: url.path)
        view.debugSetText("unsaved edits")

        try Data("from disk".utf8).write(to: url)
        try await wait("external change detected") { view.hasExternalDiskChange }

        view.save()
        XCTAssertEqual(promptCount, 1, "saving after external change must ask before overwriting")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "from disk", "canceling must leave disk content intact")
        XCTAssertTrue(view.hasExternalDiskChange, "canceling must keep external change flag")

        allowOverwrite = true
        view.save()
        XCTAssertEqual(promptCount, 2)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "unsaved edits", "confirming overwrite must write buffer")
        XCTAssertFalse(view.hasExternalDiskChange, "successful overwrite clears external change flag")
        XCTAssertNil(view.externalChangeNotice)
    }

    func testSaveBeforeWatcherFiresStillChecksDiskContent() throws {
        let url = try writeTempFile("fast.txt", contents: "original")
        let view = FileEditorView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        var promptCount = 0
        view.confirmOverwriteExternalChange = { _ in
            promptCount += 1
            return false
        }
        view.load(path: url.path)
        view.debugSetText("unsaved edits")

        try Data("from disk".utf8).write(to: url)
        view.save()

        XCTAssertEqual(promptCount, 1)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "from disk")
        XCTAssertTrue(view.hasExternalDiskChange)
    }

    func testExternalChangeWhileCleanReloadsWithoutNotice() async throws {
        let url = try writeTempFile("note.txt", contents: "original")
        let view = FileEditorView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        var notices: [String] = []
        view.onExternalChangeNotice = { notices.append($0) }
        view.load(path: url.path)
        XCTAssertFalse(view.isDirty)

        try Data("updated on disk".utf8).write(to: url)
        try await wait("clean reload") { view.loadedText == "updated on disk" }

        XCTAssertFalse(view.isDirty)
        XCTAssertFalse(view.hasExternalDiskChange)
        XCTAssertNil(view.externalChangeNotice)
        XCTAssertTrue(notices.isEmpty)
    }

    func testIdenticalTouchWhileDirtyCausesNoNoticeOrOverwritePrompt() async throws {
        let url = try writeTempFile("note.txt", contents: "original")
        let view = FileEditorView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        var notices: [String] = []
        var promptCount = 0
        view.onExternalChangeNotice = { notices.append($0) }
        view.confirmOverwriteExternalChange = { _ in
            promptCount += 1
            return true
        }
        view.load(path: url.path)
        view.debugSetText("unsaved edits")

        // Rewrite identical bytes to trigger the watcher without changing content.
        try Data("original".utf8).write(to: url)
        try await Task.sleep(for: .milliseconds(600))

        XCTAssertEqual(view.loadedText, "unsaved edits")
        XCTAssertTrue(view.isDirty)
        XCTAssertFalse(view.hasExternalDiskChange)
        XCTAssertNil(view.externalChangeNotice)
        XCTAssertTrue(notices.isEmpty, "identical touch must cause no notice")

        view.save()
        XCTAssertEqual(promptCount, 0, "identical touch must not trigger overwrite prompt on save")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "unsaved edits")
    }
}
