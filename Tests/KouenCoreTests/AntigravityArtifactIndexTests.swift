import KouenCore
import XCTest

final class AntigravityArtifactIndexTests: XCTestCase {
    private let id = "6256495d-bac7-4c1f-8b49-2271058c520b"
    private var home: URL!
    private var folder: URL!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("agy-artifacts-\(UUID().uuidString)")
        folder = home.appendingPathComponent(".gemini/antigravity-cli/brain/\(id)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: home) }

    private func write(_ name: String, _ text: String = "x", age: TimeInterval = 0) throws {
        let url = folder.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: url.path)
    }

    func testListsDocumentsNewestFirstAndLeavesOutOtherFiles() throws {
        try write("implementation_plan.md", age: 60)
        try write("implementation_plan.md.metadata.json", #"{"summary":"How to do it","userFacing":true}"#)
        try write("tax-planner-preview.html")
        try write("internal-notes.md")
        try write("internal-notes.md.metadata.json", #"{"userFacing":false}"#)
        try write("screenshot.png")
        try write("scratch.py")

        let found = AntigravityArtifactIndex.artifacts(sessionID: id.uppercased(), home: home)
        XCTAssertEqual(found.map(\.title), ["Tax planner preview", "Implementation plan"])
        XCTAssertEqual(found.map(\.isWebPage), [true, false])
        XCTAssertEqual(found.last?.summary, "How to do it")
    }

    func testRejectsASessionIDThatIsNotAUUID() throws {
        try write("plan.md")
        XCTAssertTrue(AntigravityArtifactIndex.artifacts(sessionID: "../brain/\(id)", home: home).isEmpty)
    }
}
