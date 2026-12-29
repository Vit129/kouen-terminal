import AppKit
import XCTest
@testable import KouenApp

/// Files over 128 KB load off the main thread. Until the text arrives the editor still holds the
/// previous file's text, which must never be kept, saved or replaced as if it were the new file's.
@MainActor
final class FileEditorLoadRaceTests: XCTestCase {
    private var container: NSView!
    private var terminalHost: NSView!
    private var divider: NSView!
    private var directory: URL!
    private var savedDefaults: [String: Any?] = [:]

    override func setUp() async throws {
        try await super.setUp()
        for key in ["kouen.fileEditorVisible", "kouen.fileEditorPaths", "kouen.fileEditorActivePath"] {
            savedDefaults[key] = UserDefaults.standard.object(forKey: key)
        }
        container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        terminalHost = NSView()
        divider = NSView()
        container.addSubview(terminalHost)
        container.addSubview(divider)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("kouen-load-race-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        for (key, value) in savedDefaults { UserDefaults.standard.set(value, forKey: key) }
        try await super.tearDown()
    }

    private func write(_ name: String, _ text: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(text.utf8).write(to: url, options: .atomic)
        return url
    }

    private let largeText = String(repeating: "large file line\n", count: 8_400)

    private func makeCoordinator() -> FilePreviewCoordinator {
        let coordinator = FilePreviewCoordinator(containerView: container, terminalHost: terminalHost, tabBarDivider: divider)
        coordinator.switchToTab(tabID: "tab")
        return coordinator
    }

    private func editor(in root: NSView) -> FileEditorView? {
        (root as? FileEditorView) ?? root.subviews.lazy.compactMap { self.editor(in: $0) }.first
    }

    private func wait(until condition: () -> Bool) async throws {
        for _ in 0..<250 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), "timed out")
    }

    func testPassingThroughALoadingFileDoesNotGiveItAnotherTabsEdits() async throws {
        let small = try write("small.txt", "small")
        let large = try write("large.txt", largeText)
        let other = try write("other.txt", "other")
        let coordinator = makeCoordinator()
        coordinator.openFileTab(path: small.path)
        let view = try XCTUnwrap(editor(in: container))
        view.debugSetText("edits to small")

        coordinator.openFileTab(path: large.path)
        XCTAssertFalse(view.isDirty, "a file that is still loading has no edits")
        coordinator.openFileTab(path: other.path)

        let largeID = try XCTUnwrap(coordinator.fileTabID(forPath: large.path))
        let smallID = try XCTUnwrap(coordinator.fileTabID(forPath: small.path))
        XCTAssertFalse(coordinator.hasUnsavedBuffer(for: largeID))
        XCTAssertTrue(coordinator.hasUnsavedBuffer(for: smallID))
        coordinator.selectFileTab(id: largeID)
        try await wait { view.loadedText == self.largeText }
        XCTAssertFalse(view.isDirty)
    }

    func testSavingWhileAFileLoadsDoesNotWriteThePreviousFilesText() async throws {
        let small = try write("small.txt", "small")
        let large = try write("large.txt", largeText)
        let coordinator = makeCoordinator()
        coordinator.confirmOverwriteExternalChange = { _ in true }
        coordinator.openFileTab(path: small.path)
        let view = try XCTUnwrap(editor(in: container))
        view.debugSetText("edits to small")

        coordinator.openFileTab(path: large.path)
        XCTAssertFalse(view.save())
        XCTAssertEqual(try String(contentsOf: large, encoding: .utf8), largeText)
    }

    func testTypingDuringABackgroundReloadIsKept() async throws {
        let large = try write("large.txt", largeText)
        let view = FileEditorView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        defer { view.teardown() }
        view.onExternalChangeNotice = { _ in }
        view.load(path: large.path)
        try await wait { view.loadedText == self.largeText }

        _ = try write("large.txt", largeText + "from another program\n")
        view.load(path: large.path)
        view.debugSetText("typed during the reload")
        try await wait { view.hasExternalDiskChange }
        XCTAssertEqual(view.loadedText, "typed during the reload")
    }

    func testWatchSurvivesAnAtomicRewriteWithTheSameText() async throws {
        let file = try write("a.txt", "same")
        let view = FileEditorView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        defer { view.teardown() }
        view.onExternalChangeNotice = { _ in }
        view.load(path: file.path)
        view.debugSetText("edited")

        _ = try write("a.txt", "same")
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertFalse(view.hasExternalDiskChange)
        _ = try write("a.txt", "different")
        try await wait { view.hasExternalDiskChange }
        XCTAssertEqual(view.loadedText, "edited")
    }

    func testOpeningTheActiveFileAgainReadsItOnceItExists() throws {
        let path = directory.appendingPathComponent("later.txt").path
        let coordinator = makeCoordinator()
        coordinator.openFileTab(path: path)
        _ = try write("later.txt", "now it exists")
        coordinator.openFileTab(path: path)
        XCTAssertEqual(try XCTUnwrap(editor(in: container)).loadedText, "now it exists")
    }
}
