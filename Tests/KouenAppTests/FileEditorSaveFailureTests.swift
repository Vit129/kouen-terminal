import XCTest
import AppKit
@testable import KouenApp

/// Regression tests for save failures keeping dirty state and blocking close, and for
/// expanding `~` paths when saving from FileEditorView.
@MainActor
final class FileEditorSaveFailureTests: XCTestCase {
    private var tempDir: URL!
    private var savedDefaults: [String: Any?] = [:]
    private let defaultKeys = ["kouen.fileEditorVisible", "kouen.fileEditorPaths", "kouen.fileEditorActivePath"]

    override func setUp() async throws {
        try await super.setUp()
        for key in defaultKeys {
            savedDefaults[key] = UserDefaults.standard.object(forKey: key)
        }
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kouen-save-fail-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tempDir.path)
        try? FileManager.default.removeItem(at: tempDir)
        for key in defaultKeys {
            if let value = savedDefaults[key] ?? nil {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        try await super.tearDown()
    }

    private func findEditor(in root: NSView) -> FileEditorView? {
        if let editor = root as? FileEditorView { return editor }
        for subview in root.subviews {
            if let found = findEditor(in: subview) { return found }
        }
        return nil
    }

    private func keyEvent(chars: String, keyCode: UInt16 = 0) -> NSEvent {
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
            keyCode: keyCode
        )!
    }

    func testFailedSaveInUnwritableDirectoryKeepsBufferDirty() throws {
        let url = tempDir.appendingPathComponent("locked.txt")
        try Data("original".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: tempDir.path)

        let view = FileEditorView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        view.load(path: url.path)
        view.debugSetText("cannot save")
        XCTAssertTrue(view.isDirty)

        XCTAssertFalse(view.save())
        XCTAssertTrue(view.isDirty, "a failed save must keep the buffer dirty")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "original")
    }

    func testSyntaxTextViewStaysDirtyWhenOnSaveReturnsFalse() {
        let view = SyntaxTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        view.load(text: "before", fileExtension: "txt")
        view.onSave = { _ in false }
        view.debugSetText("after")

        XCTAssertFalse(view.saveNow())
        XCTAssertTrue(view.isDirty, "onSave returning false must not mark the buffer clean")
    }

    func testViWQAndZZDoNotQuitWhenSaveFails() {
        let engine = ViEngine()
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        tv.string = "hello"
        engine.textView = tv

        var shouldSucceed = false
        var saveCount = 0
        var quitCount = 0
        engine.onSave = {
            saveCount += 1
            return shouldSucceed
        }
        engine.onQuit = { quitCount += 1 }

        engine.execEx("wq", tv: tv)
        XCTAssertEqual(saveCount, 1)
        XCTAssertEqual(quitCount, 0, ":wq must not quit when save fails")

        _ = engine.handle(keyEvent(chars: "Z"))
        _ = engine.handle(keyEvent(chars: "Z"))
        XCTAssertEqual(saveCount, 2, "ZZ must invoke onSave")
        XCTAssertEqual(quitCount, 0, "ZZ must not quit when save fails")

        shouldSucceed = true
        engine.execEx("wq", tv: tv)
        XCTAssertEqual(saveCount, 3)
        XCTAssertEqual(quitCount, 1)

        _ = engine.handle(keyEvent(chars: "Z"))
        _ = engine.handle(keyEvent(chars: "Z"))
        XCTAssertEqual(saveCount, 4)
        XCTAssertEqual(quitCount, 2)
    }

    func testCloseTabDoesNotClearDirtyOrCloseWhenActiveSaveFails() throws {
        let url = tempDir.appendingPathComponent("locked.txt")
        try Data("original".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: tempDir.path)

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let terminalHost = NSView()
        let divider = NSView()
        container.addSubview(terminalHost)
        container.addSubview(divider)
        let coordinator = FilePreviewCoordinator(containerView: container, terminalHost: terminalHost, tabBarDivider: divider)
        coordinator.confirmCloseDirtyTab = { _ in .save }

        coordinator.switchToTab(tabID: "tab-A")
        coordinator.openFileTab(path: url.path)
        let id = try XCTUnwrap(coordinator.fileTabID(forPath: url.path))
        let editor = try XCTUnwrap(findEditor(in: container))
        editor.debugSetText("cannot save")

        coordinator.closeFileTab(id: id)
        XCTAssertNotNil(coordinator.fileTabID(forPath: url.path), "failed save must not close the tab")
        XCTAssertTrue(editor.isDirty)
        XCTAssertTrue(coordinator.dirtyTabIDs.contains(id))
    }

    func testCancelingExternalChangeOverwriteKeepsBufferDirty() throws {
        let url = tempDir.appendingPathComponent("conflict.txt")
        try Data("original".utf8).write(to: url)
        let view = FileEditorView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        view.confirmOverwriteExternalChange = { _ in false }
        view.load(path: url.path)
        view.debugSetText("unsaved")

        try Data("external".utf8).write(to: url)
        XCTAssertFalse(view.save())
        XCTAssertTrue(view.isDirty, "canceling overwrite must leave buffer dirty")
    }

    func testResolveSavePathExpandsTilde() {
        let expanded = FileEditorView.resolveSavePath("~/kouen-test-file.txt")
        XCTAssertFalse(expanded.hasPrefix("~"))
        XCTAssertTrue(expanded.hasSuffix("/kouen-test-file.txt"))
        XCTAssertEqual(expanded, ("~/kouen-test-file.txt" as NSString).expandingTildeInPath)
    }
}
