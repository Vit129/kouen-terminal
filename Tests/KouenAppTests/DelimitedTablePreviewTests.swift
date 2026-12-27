import AppKit
import XCTest
@testable import KouenApp

/// CSV/TSV opens as a table; its text mode keeps copy, search and edit working (TC-1003, TC-1004).
@MainActor
final class DelimitedTablePreviewTests: XCTestCase {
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

    private func write(_ name: String, _ contents: String) throws -> String {
        let url = tempDir.appendingPathComponent(name)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url.path
    }

    func testFileTabOpensCSVAsTableAndTogglesToText() throws {
        let view = FileEditorView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        view.load(path: try write("data.csv", "a,b\n1,2"))
        XCTAssertTrue(view.isShowingTable)
        XCTAssertFalse(view.isShowingSyntaxView)
        XCTAssertFalse(view.isShowingQuickLook)

        view.toggleMarkdownMode()
        XCTAssertTrue(view.isShowingSyntaxView)
        XCTAssertFalse(view.isShowingTable)

        view.toggleMarkdownMode()
        XCTAssertTrue(view.isShowingTable)
        XCTAssertFalse(view.isShowingSyntaxView)
        XCTAssertFalse(view.isShowingMarkdownPreview)
    }

    func testFindInTableSwitchesToText() throws {
        let view = FileEditorView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        view.load(path: try write("data.csv", "a,b\n1,2"))
        view.showFindBar()
        XCTAssertTrue(view.isShowingSyntaxView)
    }

    func testTableDoesNotLeakIntoTheNextFile() throws {
        let view = FileEditorView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        view.load(path: try write("data.tsv", "a\tb\n1\t2"))
        XCTAssertTrue(view.isShowingTable)
        view.load(path: try write("notes.md", "# Hi"))
        XCTAssertTrue(view.isShowingMarkdownPreview)
        XCTAssertFalse(view.isShowingTable)
        view.load(path: try write("plain.txt", "hi"))
        XCTAssertTrue(view.isShowingSyntaxView)
        XCTAssertFalse(view.isShowingTable)
    }

    func testSidebarViewerOpensCSVAsTableAndTogglesToText() throws {
        let viewer = FileViewerViewController()
        viewer.loadViewIfNeeded()
        viewer.load(path: try write("data.csv", "a,b\n1,2"))
        XCTAssertTrue(viewer.isShowingTable)
        viewer.toggleMarkdownMode()
        XCTAssertTrue(viewer.isShowingSyntaxView)
        XCTAssertFalse(viewer.isShowingTable)
        viewer.load(path: try write("plain.txt", "hi"))
        XCTAssertFalse(viewer.isShowingTable)
    }

    func testSelectedRowsCopyAsTabSeparatedLines() {
        let table = DelimitedTableView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        table.load(text: "name,note\nJane,\"x\ny\"\nBob,z\nAnn,w", fileExtension: "csv", resetScroll: true)
        XCTAssertNil(table.selectedText())
        table.selectRows([0, 2])
        XCTAssertEqual(table.selectedText(), "Jane\tx y\nAnn\tw")
        XCTAssertEqual(table.infoText, "3 rows × 2 columns")
    }

    func testVeryWideFileSaysHowManyColumnsAreShown() {
        let table = DelimitedTableView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let line = (0..<250).map(String.init).joined(separator: ",")
        table.load(text: "\(line)\n\(line)", fileExtension: "csv", resetScroll: true)
        XCTAssertEqual(table.infoText, "1 row × first 200 of 250 columns")
    }

    /// Large text takes the background path and must still land in the table.
    func testLargeCSVIsParsedInBackground() async throws {
        let table = DelimitedTableView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let text = "a,b\n" + String(repeating: "1234567890,1234567890\n", count: 20_000)
        table.load(text: text, fileExtension: "csv", resetScroll: true)
        for _ in 0..<100 where table.table.rows.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(table.table.rows.count, 20_000)
    }

    /// Edits made in text mode must still count as unsaved while the table shows.
    func testUnsavedEditsSurviveTheToggle() throws {
        let path = try write("data.csv", "a,b\n1,2")
        let view = FileEditorView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        view.load(path: path)
        XCTAssertFalse(view.isDirty)
        view.toggleMarkdownMode()
        XCTAssertFalse(view.isDirty)
        view.debugSetText("a,b\n1,3")
        view.toggleMarkdownMode()
        XCTAssertTrue(view.isShowingTable && view.isDirty)
        view.toggleMarkdownMode()
        XCTAssertTrue(view.isShowingSyntaxView && view.isDirty)
        view.toggleMarkdownMode()
        view.save()
        XCTAssertFalse(view.isDirty)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "a,b\n1,3")

        view.toggleMarkdownMode()
        view.debugSetText("gone")
        view.toggleMarkdownMode()
        view.discardChanges()
        XCTAssertFalse(view.isDirty)
        view.toggleMarkdownMode()
        XCTAssertEqual(view.loadedText, "a,b\n1,3")
    }
}
