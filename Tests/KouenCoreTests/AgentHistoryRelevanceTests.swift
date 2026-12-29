import Foundation
import XCTest
@testable import KouenCore

final class AgentHistoryRelevanceTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func score(_ signal: AgentHistorySignal, daysAgo: Double = 0, messages: Int = 40) -> Double {
        AgentHistoryRelevance.score(signal, updatedAt: now.addingTimeInterval(-daysAgo * 86_400), messageCount: messages, now: now)
    }

    func testAskedOutranksAStrongerMention() {
        let asked = AgentHistorySignal(asked: 4, askedAllWords: true, hasAllWords: true, promptCount: 9)
        let mentioned = AgentHistorySignal(mentioned: 8, hasAllWords: true, promptCount: 9)
        XCTAssertGreaterThan(score(asked), score(mentioned))
    }

    func testMissingAWordLosesToAllWords() {
        let all = AgentHistorySignal(mentioned: 4, hasAllWords: true, promptCount: 9)
        let some = AgentHistorySignal(mentioned: 8, promptCount: 9)
        XCTAssertGreaterThan(score(all), score(some))
    }

    func testRecencyBreaksNearTiesButDoesNotBuryAStrongOldAnswer() {
        let signal = AgentHistorySignal(asked: 4, hasAllWords: true, promptCount: 9)
        XCTAssertGreaterThan(score(signal, daysAgo: 1), score(signal, daysAgo: 90))
        let strong = AgentHistorySignal(asked: 8, hasAllWords: true, promptCount: 9)
        XCTAssertGreaterThan(score(strong, daysAgo: 3650), score(signal))
        XCTAssertEqual(AgentHistoryRelevance.recency(now.addingTimeInterval(86_400), now: now), 1, "a clock ahead of ours is not a bonus")
    }

    func testDelegatedJobRanksBelowTheSameWordsInAConversation() {
        var signal = AgentHistorySignal(asked: 4, hasAllWords: true, promptCount: 1)
        let delegated = score(signal)
        signal.promptCount = 5
        XCTAssertGreaterThan(score(signal), delegated)
        XCTAssertTrue(AgentHistoryRelevance.isOneShot(promptCount: nil, messageCount: 2))
        XCTAssertFalse(AgentHistoryRelevance.isOneShot(promptCount: nil, messageCount: 3))
    }

    func testUserTextKeepsWhatWasTypedOnly() {
        func claude(_ text: String, _ extra: [String: Any] = [:]) -> String? {
            AgentHistoryUserText.prompt(from: ["type": "user", "message": ["role": "user", "content": text]].merging(extra) { $1 }, provider: .claudeCode)
        }
        XCTAssertEqual(claude("fix the agent history"), "fix the agent history")
        XCTAssertNil(claude("Use this skill when", ["isMeta": true]))
        XCTAssertNil(claude("explore", ["isSidechain": true]))
        XCTAssertNil(claude("Base directory for this skill: /x"))
        XCTAssertNil(claude("answer", ["type": "assistant"]))
        XCTAssertEqual(claude(String(repeating: "a", count: 9000))?.count, AgentHistoryUserText.maxPromptCharacters)
        XCTAssertEqual(AgentHistoryUserText.prompt(from: ["type": "USER_INPUT", "content": "<USER_REQUEST>ทำต่อ</USER_REQUEST><X>y</X>"], provider: .antigravity), "ทำต่อ")
        XCTAssertNil(AgentHistoryUserText.prompt(from: ["type": "PLANNER_RESPONSE", "content": "x"], provider: .antigravity))
        XCTAssertEqual(AgentHistoryUserText.prompt(from: ["type": "message", "role": "user", "content": [["input_text": "hi"]]], provider: .codex), "hi")
        XCTAssertNil(AgentHistoryUserText.prompt(from: ["type": "message", "role": "assistant", "content": "hi"], provider: .codex))
        XCTAssertNil(AgentHistoryUserText.prompt(from: ["type": "user"], provider: .copilot))
    }

    /// The case that made History search feel broken: the top results were sessions that had
    /// only called a tool with the word in its name, or had a skill body mentioning it.
    func testConversationAboutATopicBeatsToolNamesAndDelegatedJobs() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let index = AgentHistoryFTSIndex(dbPath: dir.appendingPathComponent("index.sqlite").path)

        func line(_ json: [String: Any]) -> String {
            String(decoding: try! JSONSerialization.data(withJSONObject: json), as: UTF8.self) + "\n"
        }
        func user(_ text: String, meta: Bool = false) -> String {
            line(["type": "user", "isMeta": meta, "message": ["role": "user", "content": text]])
        }
        func add(_ id: String, title: String, _ lines: [String], tools: String = "", append: Bool = false) throws {
            let url = dir.appendingPathComponent("\(id).jsonl")
            let old = append ? try String(contentsOf: url, encoding: .utf8) : ""
            try (old + lines.joined()).write(to: url, atomically: false, encoding: .utf8)
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            var item = AgentHistoryFTSIndex.SessionIndexItem(
                sessionID: id, transcriptPath: url.path, mtime: attrs[.modificationDate] as! Date,
                fileSize: (attrs[.size] as! NSNumber).intValue, title: title, firstPrompt: title,
                fullTranscript: "", agentName: AgentKind.claudeCode.displayName, toolsCalled: tools)
            item.incrementalJSONL = true
            index.indexSessionsBatch([item])
        }
        try add("tool", title: "Roborock", [user("why is it off"), user("again"),
            line(["type": "assistant", "message": ["role": "assistant", "content": [["type": "tool_use", "name": "history agent", "input": [:]]]]])])
        try add("skill", title: "Checks", [user("run it"), user("Use this skill for agent history. agent history", meta: true), user("thanks")])
        try add("delegated", title: "Review agent history", [user("Review agent history")])
        try add("asked", title: "What is left", [user("what is left in kouen")])
        try add("asked", title: "What is left", [user("fix the agent history list"), user("ประวัติ เปิดกลับมาไม่ได้")], append: true)

        let records = ["tool", "skill", "delegated", "asked"].map {
            AgentSessionRecord(id: $0, agentKind: .claudeCode, title: $0, projectPath: "/tmp/p", projectName: "p", messageCount: 10, updatedAt: Date(), firstPrompt: "", transcriptPath: "/tmp/\($0)", worktreeAvailable: false)
        }
        let ids = AgentHistorySearch.rank(query: "agent history", records: records, index: index).map(\.record.id)
        XCTAssertEqual(ids, ["asked", "delegated", "tool"], "the skill body is not indexed at all")
        XCTAssertEqual(AgentHistorySearch.rank(query: "กลับมา ประวัติ", records: records, index: index).map(\.record.id), ["asked"],
                       "Thai words match in any order")
        index.deleteSession(sessionID: "asked")
        XCTAssertFalse(AgentHistorySearch.rank(query: "agent history", records: records, index: index).contains { $0.record.id == "asked" })
    }
}
