import XCTest
@testable import KouenCore

/// TC-1021: the artifacts a session published, read from its transcript.
final class ClaudeArtifactIndexTests: XCTestCase {
    private var url: URL!

    override func setUpWithError() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jsonl")
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: url) }

    private func json(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    private func call(_ id: String, _ name: String, _ input: [String: Any] = [:]) -> String {
        json(["type": "assistant", "message": ["content": [["type": "tool_use", "id": id, "name": name, "input": input]]]])
    }

    private func result(_ id: String, _ payload: [String: Any], structured: [String: Any]? = nil, isError: Bool = false) -> String {
        var line: [String: Any] = ["type": "user", "message": ["content": [[
            "type": "tool_result", "tool_use_id": id, "is_error": isError,
            "content": [["type": "text", "text": json(payload)]],
        ]]]]
        line["toolUseResult"] = structured
        return json(line)
    }

    private func titles(_ lines: [String]) -> [String] {
        var collector = ClaudeArtifactCollector()
        lines.forEach { collector.consume(Data($0.utf8)) }
        return collector.artifacts.map(\.title)
    }

    private let publish = "mcp__claude-artifacts__publish_files"
    private func page(_ key: String, _ title: String) -> [String: Any] {
        ["url": "https://claude.ai/artifact/\(key)", "title": title, "slug": "slug-\(key)"]
    }

    func testPublishedPagesNewestFirstWithoutDuplicates() {
        XCTAssertEqual(titles([
            call("1", publish), result("1", page("A", "ฝึกภาษาญี่ปุ่น")),
            call("2", publish), result("2", page("B", "Second")),
            call("3", "mcp__claude-artifacts__edit_version"), result("3", page("A", "ฝึกภาษาญี่ปุ่น v2")),
        ]), ["ฝึกภาษาญี่ปุ่น v2", "Second"])
    }

    func testBuiltInToolAndLinkLines() {
        XCTAssertEqual(titles([
            call("1", "Artifact", ["action": "publish"]),
            result("1", [:], structured: ["url": "https://claude.ai/artifact/A", "title": "Picker", "artifact_id": "x"]),
            json(["type": "frame-link", "frameUrl": "https://claude.ai/artifact/B", "title": "Board", "artifactCount": 2]),
            json(["type": "frame-link", "artifactCount": 2]),
        ]), ["Board", "Picker"])
    }

    func testReadingListingAndFailedCallsAreNotOutputs() {
        XCTAssertEqual(titles([
            call("1", "mcp__claude-artifacts__get_artifact"), result("1", page("A", "Only read")),
            call("2", "Artifact", ["action": "read"]), result("2", [:], structured: page("B", "Also read")),
            call("3", publish), result("3", page("C", "Failed"), isError: true),
            result("4", page("D", "No call")),
        ]), [])
    }

    func testDeletedArtifactLeavesTheList() {
        XCTAssertEqual(titles([
            call("1", publish), result("1", page("A", "Gone")),
            call("2", publish), result("2", page("B", "Kept")),
            call("3", "mcp__claude-artifacts__delete_artifact", ["slug": "slug-A"]), result("3", ["deleted": true]),
        ]), ["Kept"])
    }

    func testOnlyClaudeArtifactPagesAreAccepted() {
        for bad in ["https://evil.example/artifact/A", "http://claude.ai/artifact/A", "https://claude.ai/settings",
                    "https://claude.ai.evil.example/artifact/A", "file:///etc/passwd"] {
            XCTAssertNil(ClaudeArtifact.validURL(bad), bad)
        }
        XCTAssertNotNil(ClaudeArtifact.validURL("https://claude.ai/code/artifact/A"))
    }

    func testIndexReadsOnlyWhatWasAddedAndWaitsForWholeLines() async throws {
        let index = ClaudeArtifactIndex(chunkSize: 64)
        let first = [call("1", publish), result("1", page("A", "One"))].joined(separator: "\n") + "\n"
        try Data(first.utf8).write(to: url)
        var found = await index.artifacts(inTranscript: url)
        XCTAssertEqual(found.map(\.title), ["One"])

        let second = Data((call("2", publish) + "\n" + result("2", page("B", "Two")) + "\n").utf8)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: second.dropLast(20))
        found = await index.artifacts(inTranscript: url)
        XCTAssertEqual(found.map(\.title), ["One"], "half a line is not read yet")
        try handle.write(contentsOf: second.suffix(20))
        try handle.close()
        found = await index.artifacts(inTranscript: url)
        XCTAssertEqual(found.map(\.title), ["Two", "One"])

        try Data("{}\n".utf8).write(to: url)
        found = await index.artifacts(inTranscript: url)
        XCTAssertEqual(found, [], "a rewritten file starts over")
        found = await index.artifacts(inTranscript: url.appendingPathExtension("missing"))
        XCTAssertEqual(found, [])
    }
}
