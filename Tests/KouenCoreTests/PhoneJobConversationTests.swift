import XCTest
@testable import KouenCore

final class PhoneJobConversationTests: XCTestCase {
    private func lines(_ text: [String]) -> [Data] { text.map { Data($0.utf8) } }

    private func claudeEdit(_ tool: String, _ path: String, key: String = "file_path") -> String {
        #"{"type":"assistant","uuid":"\#(UUID().uuidString)","message":{"role":"assistant","content":[{"type":"tool_use","name":"\#(tool)","input":{"\#(key)":"\#(path)"}}]}}"#
    }

    // [PJ-16][BE-UT]
    func testClaudeWordsAndChangedFiles() {
        let result = PhoneJobConversation.parse(lines([
            #"{"type":"user","uuid":"u1","message":{"role":"user","content":"Fix the chart"}}"#,
            claudeEdit("Read", "/w/read.swift"), claudeEdit("Edit", "/w/a.swift"), claudeEdit("Write", "/w/b.swift"),
            claudeEdit("Edit", "/w/a.swift"), claudeEdit("NotebookEdit", "/w/n.ipynb", key: "notebook_path"),
            #"{"type":"assistant","uuid":"a1","message":{"role":"assistant","content":[{"type":"text","text":"Done"}]}}"#,
        ]), agent: .claudeCode)
        XCTAssertEqual(result.items.filter { $0.role != .tool }.map(\.text), ["Fix the chart", "Done"])
        XCTAssertEqual(result.changedFiles, ["/w/n.ipynb", "/w/a.swift", "/w/b.swift"])
    }

    // [PJ-17][BE-UT] agy quotes each argument once more.
    func testAgyWordsAndChangedFiles() {
        let result = PhoneJobConversation.parse(lines([
            #"{"step_index":0,"type":"USER_INPUT","content":"<USER_REQUEST>\nRead the plan\n</USER_REQUEST>\n<ADDITIONAL_METADATA>x</ADDITIONAL_METADATA>"}"#,
            #"{"step_index":1,"type":"PLANNER_RESPONSE","tool_calls":[{"name":"read_file","args":{"Path":"\"/w/r.md\""}},{"name":"edit_file","args":{"Path":"\"/w/a.md\"","Target":"\"x\""}},{"name":"write_file","args":{"Path":"\"/w/b.md\""}}]}"#,
            #"{"step_index":2,"type":"PLANNER_RESPONSE","content":"Three lines"}"#,
        ]), agent: .antigravity)
        XCTAssertEqual(result.items.filter { $0.role != .tool }.map(\.text), ["Read the plan", "Three lines"])
        XCTAssertEqual(result.items.filter { $0.role == .tool }.map(\.toolTarget), ["r.md", "a.md", "b.md"])
        XCTAssertEqual(result.changedFiles, ["/w/b.md", "/w/a.md"])
    }

    // [PJ-18][BE-UT]
    func testALongTranscriptIsReadFromItsEndAtALineStart() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let line = { (n: Int) in #"{"type":"user","uuid":"\#(n)","message":{"role":"user","content":"message \#(n)"}}"# }
        try (0..<50).map(line).joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)

        let whole = try XCTUnwrap(PhoneJobConversation.read(url, agent: .claudeCode))
        XCTAssertEqual(whole.items.count, 50)
        XCTAssertFalse(whole.isPartial)
        let end = try XCTUnwrap(PhoneJobConversation.read(url, agent: .claudeCode, maxBytes: line(10).utf8.count * 3 + 10))
        XCTAssertEqual(end.items.map(\.text), ["message 47", "message 48", "message 49"])
        XCTAssertTrue(end.isPartial)
    }

    // [PJ-19][BE-UT]
    func testAMissingTranscriptIsNil() {
        XCTAssertNil(PhoneJobConversation.read(URL(fileURLWithPath: "/none/x.jsonl"), agent: .claudeCode))
    }

    /// Reads this Mac's own jobs: `KOUEN_LIVE_AGY=1 swift test --filter testLiveAgyJobs`.
    func testLiveAgyJobs() throws {
        guard ProcessInfo.processInfo.environment["KOUEN_LIVE_AGY"] != nil else { throw XCTSkip("needs agy phone jobs on this Mac") }
        for job in AntigravityPhoneJobs.read() {
            let conversation = try XCTUnwrap(PhoneJobConversation.url(of: job).flatMap { PhoneJobConversation.read($0, agent: job.agent) })
            print("LIVE", job.id, job.title, job.projectPath, job.isWorking, conversation.items.count, conversation.changedFiles)
        }
    }
}
