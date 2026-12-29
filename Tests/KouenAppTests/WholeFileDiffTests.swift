import AppKit
import KouenCore
import KouenGit
import XCTest
@testable import KouenApp

@MainActor
final class WholeFileDiffTests: XCTestCase {
    private var root: URL!
    private let old = (1...40).map { "line \($0)" }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("kouen-whole-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try git("init")
        try write(old, to: "a.txt")
        try git("add", "a.txt")
        try git("-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-m", "base")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func git(_ arguments: String...) throws {
        let result = GitRunner.shared.execute(arguments, in: root.path)
        XCTAssertTrue(result.isSuccess, result.stderr)
    }

    private func write(_ lines: [String], to name: String) throws {
        try (lines.joined(separator: "\n") + "\n").write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    private var changed: [String] {
        var lines = old
        lines[1] = "second"
        lines[29] = "thirtieth"
        return lines
    }

    private func loadedChange() async throws -> ReviewDiff.File {
        let files = try await ReviewDiff.load(cwd: root.path).files
        return try XCTUnwrap(files.first)
    }

    func testWholeFileHoldsEveryLineAndTheOldOnes() async throws {
        try write(changed, to: "a.txt")
        let file = try await loadedChange()
        XCTAssertLessThan(file.lines.count, 40)
        let whole = try await ReviewDiff.wholeFile(file, root: root.path)
        XCTAssertEqual(whole.file.lines.count, 42)
        XCTAssertEqual(whole.file.lines.filter { !$0.text.hasPrefix("-") }.map { String($0.text.dropFirst()) }, changed)
        XCTAssertEqual(whole.file.lines.filter { $0.text.hasPrefix("-") }.map(\.text), ["-line 2", "-line 30"])
    }

    func testOnlyLinesOfThePatchTakeCommentsAndTheyAreThePatchsOwn() async throws {
        try write(changed, to: "a.txt")
        let file = try await loadedChange()
        let whole = try await ReviewDiff.wholeFile(file, root: root.path)
        XCTAssertEqual(Set(whole.commentable.values), Set(file.lines))
        let far = try XCTUnwrap(whole.file.lines.first { $0.text == " line 15" })
        XCTAssertNil(whole.commentable[far.id])
        let edited = try XCTUnwrap(whole.file.lines.first { $0.text == "+thirtieth" })
        let line = try XCTUnwrap(whole.commentable[edited.id])
        let note = ReviewNote(path: file.path, kind: file.kind, line: line.line, text: line.text, body: "why")
        XCTAssertEqual(note.match(in: [file]), line)
    }

    func testStagedFileComparesTheIndexAndANewFileIsItsOwnWhole() async throws {
        try write(changed, to: "a.txt")
        try git("add", "a.txt")
        try write(old, to: "a.txt")
        try write(["new"], to: "b.txt")
        let files = try await ReviewDiff.load(cwd: root.path).files
        let staged = try XCTUnwrap(files.first { $0.kind == .staged })
        let whole = try await ReviewDiff.wholeFile(staged, root: root.path)
        XCTAssertTrue(whole.file.lines.contains { $0.text == "+second" })

        let new = try XCTUnwrap(files.first { $0.kind == .untracked })
        XCTAssertFalse(new.hasOldLines)
        let wholeNew = try await ReviewDiff.wholeFile(new, root: root.path)
        XCTAssertEqual(wholeNew.file.patch, new.patch)
    }

    func testChangedFileCountsStagedLinesAndIsNilWithNothingToCompare() async throws {
        let path = root.appendingPathComponent("a.txt").path
        let unchanged = await ReviewDiff.changedFile(atPath: path)
        XCTAssertNil(unchanged)
        try write(changed, to: "a.txt")
        try git("add", "a.txt")
        let staged = await ReviewDiff.changedFile(atPath: path)
        XCTAssertEqual(staged?.lines.count, 42)

        try write(["new"], to: "b.txt")
        let untracked = await ReviewDiff.changedFile(atPath: root.appendingPathComponent("b.txt").path)
        XCTAssertNil(untracked)
        try git("add", "b.txt")
        let added = await ReviewDiff.changedFile(atPath: root.appendingPathComponent("b.txt").path)
        XCTAssertNil(added)
        let outside = await ReviewDiff.changedFile(atPath: NSTemporaryDirectory() + "kouen-missing/x")
        XCTAssertNil(outside)
    }

    // MARK: - Files

    private func makeEditor() -> FileEditorView {
        let editor = FileEditorView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        editor.enableChanges()
        return editor
    }

    private func wait(_ what: String, until condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), what)
    }

    func testAChangedFileOpensWithItsChangesAndTheTextStaysChosen() async throws {
        try write(changed, to: "a.txt")
        try write(old, to: "b.txt")
        let path = root.appendingPathComponent("a.txt").path
        let editor = makeEditor()
        let changes = try XCTUnwrap(editor.changes)
        editor.load(path: path)
        try await wait("shows changes") { changes.isShown }
        XCTAssertFalse(editor.isDirty)

        editor.toggleMarkdownMode()
        XCTAssertFalse(changes.isShown)
        XCTAssertTrue(editor.isShowingSyntaxView)
        XCTAssertTrue(changes.isAvailable)

        editor.load(path: root.appendingPathComponent("b.txt").path)
        XCTAssertFalse(changes.isAvailable)
        editor.load(path: path)
        try await wait("loads again") { changes.isAvailable }
        XCTAssertFalse(changes.isShown, "the user chose the text of this file")
        changes.showChanges()
        XCTAssertTrue(changes.isShown)
        editor.teardown()
    }

    func testChangesNeverCoverUnsavedEditsOrAFileBeingRead() async throws {
        let path = root.appendingPathComponent("a.txt").path
        let editor = makeEditor()
        let changes = try XCTUnwrap(editor.changes)
        editor.load(path: path)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(changes.isAvailable)

        // An agent edits the file under the reader: offered, not forced.
        try write(changed, to: "a.txt")
        editor.load(path: path)
        try await wait("offers changes") { changes.isAvailable }
        XCTAssertFalse(changes.isShown)

        editor.debugSetText("mine")
        XCTAssertTrue(editor.isDirty)
        changes.showChanges()
        XCTAssertFalse(changes.isShown)
        editor.teardown()
    }

    func testChangesLeaveOnceCommitted() async throws {
        try write(changed, to: "a.txt")
        let path = root.appendingPathComponent("a.txt").path
        let editor = makeEditor()
        let changes = try XCTUnwrap(editor.changes)
        editor.load(path: path)
        try await wait("shows changes") { changes.isShown }
        try git("-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-am", "next")
        NotificationCenter.default.post(name: NotificationBus.shared.agentStateChanged, object: nil)
        try await wait("gone") { !changes.isAvailable }
        XCTAssertFalse(changes.isShown)
        editor.teardown()
    }
}
