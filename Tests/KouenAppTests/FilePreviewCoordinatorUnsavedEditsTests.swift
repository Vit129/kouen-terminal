import XCTest
import AppKit
@testable import KouenApp

/// Regression tests for preserving unsaved edits across file tab switches, opening
/// another file, :bn/:bp, and switching terminal tabs.
@MainActor
final class FilePreviewCoordinatorUnsavedEditsTests: XCTestCase {
    private var containerView: NSView!
    private var terminalHost: NSView!
    private var tabBarDivider: NSView!
    private var tempDir: URL!
    private var savedDefaults: [String: Any?] = [:]
    private let defaultKeys = ["kouen.fileEditorVisible", "kouen.fileEditorPaths", "kouen.fileEditorActivePath"]

    override func setUp() async throws {
        try await super.setUp()
        for key in defaultKeys {
            savedDefaults[key] = UserDefaults.standard.object(forKey: key)
        }
        containerView = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        terminalHost = NSView()
        tabBarDivider = NSView()
        containerView.addSubview(terminalHost)
        containerView.addSubview(tabBarDivider)
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kouen-tab-unsaved-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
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

    private func makeCoordinator() -> FilePreviewCoordinator {
        FilePreviewCoordinator(containerView: containerView, terminalHost: terminalHost, tabBarDivider: tabBarDivider)
    }

    private func writeTempFile(_ name: String, contents: String) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        return url
    }

    private func findEditor(in root: NSView) -> FileEditorView? {
        if let editor = root as? FileEditorView { return editor }
        for subview in root.subviews {
            if let found = findEditor(in: subview) { return found }
        }
        return nil
    }

    func testSwitchingFileTabOpenAnotherBnAndTerminalTabPreservesUnsavedEdits() throws {
        let fileA = try writeTempFile("a.txt", contents: "original A")
        let fileB = try writeTempFile("b.txt", contents: "original B")
        let coordinator = makeCoordinator()

        coordinator.switchToTab(tabID: "tab-A")
        coordinator.openFileTab(path: fileA.path)
        let idA = try XCTUnwrap(coordinator.fileTabID(forPath: fileA.path))
        let editorA = try XCTUnwrap(findEditor(in: containerView))
        editorA.debugSetText("unsaved A")
        XCTAssertTrue(editorA.isDirty)
        XCTAssertTrue(coordinator.dirtyTabIDs.contains(idA))

        // Open another file: A must remain marked dirty in background and not prompt.
        var closePrompts = 0
        coordinator.confirmCloseDirtyTab = { _ in closePrompts += 1; return .cancel }
        coordinator.openFileTab(path: fileB.path)
        let idB = try XCTUnwrap(coordinator.fileTabID(forPath: fileB.path))
        XCTAssertEqual(closePrompts, 0, "switching tabs must not prompt")
        XCTAssertTrue(coordinator.dirtyTabIDs.contains(idA), "background dirty tab must show * marker")
        XCTAssertFalse(coordinator.dirtyTabIDs.contains(idB))
        XCTAssertTrue(coordinator.hasUnsavedBuffer(for: idA))

        // Cycle back via :bn.
        coordinator.handleViNextBuffer(delta: 1)
        XCTAssertEqual(coordinator.currentFilePath, fileA.path)
        XCTAssertEqual(editorA.loadedText, "unsaved A")
        XCTAssertTrue(editorA.isDirty)

        // Direct selectFileTab to B and back to A.
        coordinator.selectFileTab(id: idB)
        XCTAssertTrue(coordinator.dirtyTabIDs.contains(idA))
        coordinator.selectFileTab(id: idA)
        XCTAssertEqual(editorA.loadedText, "unsaved A")
        XCTAssertTrue(editorA.isDirty)

        // Switch terminal tab and back.
        coordinator.switchToTab(tabID: "tab-B")
        coordinator.switchToTab(tabID: "tab-A")
        let restored = try XCTUnwrap(findEditor(in: containerView))
        XCTAssertEqual(restored.loadedText, "unsaved A")
        XCTAssertTrue(restored.isDirty)
        XCTAssertTrue(coordinator.dirtyTabIDs.contains(idA))
    }

    func testClosingBackgroundDirtyTabPromptsAndReleasesBuffer() throws {
        let fileA = try writeTempFile("a.txt", contents: "original A")
        let fileB = try writeTempFile("b.txt", contents: "original B")
        let coordinator = makeCoordinator()
        var promptedNames: [String] = []
        var choice: FilePreviewCoordinator.DirtyCloseChoice = .cancel
        coordinator.confirmCloseDirtyTab = { name in
            promptedNames.append(name)
            return choice
        }

        coordinator.switchToTab(tabID: "tab-A")
        coordinator.openFileTab(path: fileA.path)
        let idA = try XCTUnwrap(coordinator.fileTabID(forPath: fileA.path))
        let editor = try XCTUnwrap(findEditor(in: containerView))
        editor.debugSetText("unsaved A")

        coordinator.openFileTab(path: fileB.path)
        // Cancel keeps tab and dirty state.
        coordinator.closeFileTab(id: idA)
        XCTAssertEqual(promptedNames, ["a.txt"])
        XCTAssertNotNil(coordinator.fileTabID(forPath: fileA.path))
        XCTAssertTrue(coordinator.hasUnsavedBuffer(for: idA))
        XCTAssertTrue(coordinator.dirtyTabIDs.contains(idA))

        // Discard clears dirty marker and releases stored text.
        choice = .discard
        coordinator.closeFileTab(id: idA)
        XCTAssertEqual(promptedNames, ["a.txt", "a.txt"])
        XCTAssertFalse(coordinator.hasUnsavedBuffer(for: idA))
        XCTAssertFalse(coordinator.dirtyTabIDs.contains(idA))
        XCTAssertEqual(try String(contentsOf: fileA, encoding: .utf8), "original A")

        // Second close closes the now-clean background tab without prompting.
        coordinator.closeFileTab(id: idA)
        XCTAssertEqual(promptedNames.count, 2)
        XCTAssertNil(coordinator.fileTabID(forPath: fileA.path))
    }

    func testSaveBackgroundDirtyTabWritesFileAndRespectsExternalChange() throws {
        let fileA = try writeTempFile("a.txt", contents: "original A")
        let fileB = try writeTempFile("b.txt", contents: "original B")
        let coordinator = makeCoordinator()
        var overwritePrompts = 0
        var allowOverwrite = false
        coordinator.confirmCloseDirtyTab = { _ in .save }
        coordinator.confirmOverwriteExternalChange = { _ in
            overwritePrompts += 1
            return allowOverwrite
        }

        coordinator.switchToTab(tabID: "tab-A")
        coordinator.openFileTab(path: fileA.path)
        let idA = try XCTUnwrap(coordinator.fileTabID(forPath: fileA.path))
        let editor = try XCTUnwrap(findEditor(in: containerView))
        editor.debugSetText("unsaved A")

        coordinator.openFileTab(path: fileB.path)
        try Data("disk changed".utf8).write(to: fileA)

        // Cancel overwrite: disk stays untouched, buffer stays dirty.
        coordinator.closeFileTab(id: idA)
        XCTAssertEqual(overwritePrompts, 1)
        XCTAssertEqual(try String(contentsOf: fileA, encoding: .utf8), "disk changed")
        XCTAssertTrue(coordinator.hasUnsavedBuffer(for: idA))
        XCTAssertTrue(coordinator.dirtyTabIDs.contains(idA))

        // Confirm overwrite: writes unsaved text and releases buffer.
        allowOverwrite = true
        coordinator.closeFileTab(id: idA)
        XCTAssertEqual(overwritePrompts, 2)
        XCTAssertEqual(try String(contentsOf: fileA, encoding: .utf8), "unsaved A")
        XCTAssertFalse(coordinator.hasUnsavedBuffer(for: idA))
        XCTAssertFalse(coordinator.dirtyTabIDs.contains(idA))
    }

    func testExternalChangeWhileTabInBackgroundTriggersRule1OnRestore() throws {
        let fileA = try writeTempFile("a.txt", contents: "original A")
        let fileB = try writeTempFile("b.txt", contents: "original B")
        let coordinator = makeCoordinator()

        coordinator.switchToTab(tabID: "tab-A")
        coordinator.openFileTab(path: fileA.path)
        let idA = try XCTUnwrap(coordinator.fileTabID(forPath: fileA.path))
        let editor = try XCTUnwrap(findEditor(in: containerView))
        var notices: [String] = []
        editor.onExternalChangeNotice = { notices.append($0) }
        editor.debugSetText("unsaved A")

        coordinator.openFileTab(path: fileB.path)
        try Data("external A".utf8).write(to: fileA)

        coordinator.selectFileTab(id: idA)
        XCTAssertEqual(editor.loadedText, "unsaved A")
        XCTAssertTrue(editor.isDirty)
        XCTAssertTrue(editor.hasExternalDiskChange)
        XCTAssertNotNil(editor.externalChangeNotice)
        XCTAssertEqual(notices.count, 1)
    }

    func testMarkdownCodeAndTableModesPreserveUnsavedEditsAcrossSwitch() throws {
        let mdFile = try writeTempFile("doc.md", contents: "# original")
        let codeFile = try writeTempFile("main.swift", contents: "let x = 1")
        let csvFile = try writeTempFile("data.csv", contents: "a,b\n1,2")
        let coordinator = makeCoordinator()

        coordinator.switchToTab(tabID: "tab-A")

        // Markdown: preview -> edit -> mutate -> toggle back to preview -> switch away and back.
        coordinator.openFileTab(path: mdFile.path)
        let idMD = try XCTUnwrap(coordinator.fileTabID(forPath: mdFile.path))
        let editor = try XCTUnwrap(findEditor(in: containerView))
        editor.toggleMarkdownMode()
        editor.debugSetText("# edited")
        editor.toggleMarkdownMode()
        XCTAssertTrue(editor.isShowingMarkdownPreview)
        XCTAssertTrue(editor.isDirty)

        // Code: defaults to syntax view -> mutate.
        coordinator.openFileTab(path: codeFile.path)
        let idCode = try XCTUnwrap(coordinator.fileTabID(forPath: codeFile.path))
        XCTAssertTrue(editor.isShowingSyntaxView)
        editor.debugSetText("let x = 2")
        XCTAssertTrue(editor.isDirty)

        // Table: table -> edit -> mutate -> toggle back to table.
        coordinator.openFileTab(path: csvFile.path)
        let idCSV = try XCTUnwrap(coordinator.fileTabID(forPath: csvFile.path))
        XCTAssertTrue(editor.isShowingTable)
        editor.toggleMarkdownMode()
        editor.debugSetText("a,b\n3,4")
        editor.toggleMarkdownMode()
        XCTAssertTrue(editor.isShowingTable)
        XCTAssertTrue(editor.isDirty)

        XCTAssertEqual(coordinator.dirtyTabIDs, [idMD, idCode, idCSV])

        // Restore each and verify text, dirty state, and mode.
        coordinator.selectFileTab(id: idMD)
        XCTAssertTrue(editor.isShowingMarkdownPreview)
        XCTAssertTrue(editor.isDirty)
        XCTAssertEqual(editor.loadedText, "# edited")

        coordinator.selectFileTab(id: idCode)
        XCTAssertTrue(editor.isShowingSyntaxView)
        XCTAssertTrue(editor.isDirty)
        XCTAssertEqual(editor.loadedText, "let x = 2")

        coordinator.selectFileTab(id: idCSV)
        XCTAssertTrue(editor.isShowingTable)
        XCTAssertTrue(editor.isDirty)
        XCTAssertEqual(editor.loadedText, "a,b\n3,4")

        // Saving releases buffer.
        editor.save()
        XCTAssertFalse(editor.isDirty)
        XCTAssertFalse(coordinator.hasUnsavedBuffer(for: idCSV))
        XCTAssertEqual(try String(contentsOf: csvFile, encoding: .utf8), "a,b\n3,4")
    }
}
