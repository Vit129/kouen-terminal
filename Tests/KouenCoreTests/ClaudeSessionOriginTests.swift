import KouenIPC
import XCTest
@testable import KouenCore

final class ClaudeSessionOriginTests: XCTestCase {
    private var dir: URL!
    private var projects: URL { dir.appendingPathComponent("projects") }
    private var storeFile: URL { dir.appendingPathComponent("origins.json") }
    private let now = Date()

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: projects.appendingPathComponent("-tmp"), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func store() -> ClaudeSessionOriginStore {
        ClaudeSessionOriginStore(fileURL: storeFile, projectsDirectory: projects)
    }

    private func line(_ entrypoint: String, _ text: String = "hello", at date: Date? = nil) -> String {
        let stamp = (date ?? now).formatted(.iso8601)
        return #"{"type":"user","entrypoint":"\#(entrypoint)","cwd":"\#(dir.path)","timestamp":"\#(stamp)","message":{"role":"user","content":"\#(text)"}}"#
    }

    @discardableResult
    private func transcript(_ id: String, _ lines: [String], modified: Date? = nil) throws -> URL {
        let url = projects.appendingPathComponent("-tmp/\(id).jsonl")
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: modified ?? now.addingTimeInterval(-600)], ofItemAtPath: url.path)
        return url
    }

    private func live(_ id: String, pid: Int32, entrypoint: String = "cli") -> ClaudeLiveSessionRegistry {
        ClaudeLiveSessionRegistry(entries: [.init(pid: pid, sessionID: id, startedAt: now.addingTimeInterval(-1), entrypoint: entrypoint)], isReliable: true)
    }
    private let nothingLive = ClaudeLiveSessionRegistry(entries: [], isReliable: true)

    // TC-0901
    func testEntrypointMapping() {
        XCTAssertEqual(ClaudeSessionOrigin.external(entrypoint: "remote-control"), .mobileWeb)
        XCTAssertEqual(ClaudeSessionOrigin.external(entrypoint: "claude-desktop"), .desktop)
        for other in ["cli", "sdk-cli", "sdk-ts", nil] { XCTAssertNil(ClaudeSessionOrigin.external(entrypoint: other)) }
    }

    // TC-0902
    func testFirstEntrypointWinsAfterResumingInATerminal() async throws {
        let id = UUID().uuidString
        let url = try transcript(id, [#"{"type":"summary"}"#, line("claude-desktop"), line("cli")])
        let origin = await store().origin(id: id, transcript: url)
        XCTAssertEqual(origin, .desktop)
    }

    // TC-0903
    func testSessionStartedInKouenStaysKouenAfterItsProcessEnds() async throws {
        let id = UUID().uuidString
        let url = try transcript(id, [line("cli")])
        await store().recordKouenStarts(live(id, pid: 7), kouenPIDs: [7])
        let origin = await store().origin(id: id, transcript: url)
        XCTAssertEqual(origin, .kouen)
    }

    // TC-0904
    func testCopyInheritsTheOriginalsOrigin() async throws {
        let copy = UUID().uuidString
        let url = try transcript(copy, [line("cli")])
        let original = UUID().uuidString, secondCopy = UUID().uuidString
        await store().markOpened(id: original, origin: .mobileWeb, copyID: copy)
        await store().markOpened(id: original, origin: .mobileWeb, copyID: secondCopy)
        for id in [copy, secondCopy] {
            let origin = await store().origin(id: id, transcript: url)
            XCTAssertEqual(origin, .mobileWeb)
        }
    }

    // TC-0905
    func testNoProofNoTag() async throws {
        let finished = UUID().uuidString, mobile = UUID().uuidString, resumed = UUID().uuidString, elsewhere = UUID().uuidString
        let finishedURL = try transcript(finished, [line("cli")])
        let mobileURL = try transcript(mobile, [line("remote-control")])
        let resumedURL = try transcript(resumed, [line("cli", at: now.addingTimeInterval(-9000))])
        let elsewhereURL = try transcript(elsewhere, [line("cli")])
        let store = store()
        await store.recordKouenStarts(live(mobile, pid: 7), kouenPIDs: [7])
        await store.recordKouenStarts(live(resumed, pid: 7), kouenPIDs: [7])
        await store.recordKouenStarts(live(elsewhere, pid: 8), kouenPIDs: [7])
        let origins = await [
            store.origin(id: finished, transcript: finishedURL), store.origin(id: mobile, transcript: mobileURL),
            store.origin(id: resumed, transcript: resumedURL), store.origin(id: elsewhere, transcript: elsewhereURL),
        ]
        XCTAssertEqual(origins, [nil, .mobileWeb, nil, nil])
    }

    // TC-0906, TC-0907, TC-0908, TC-0909
    func testOpenPlans() {
        XCTAssertEqual(ExternalSessionOpenPlan.make(live: .ended, folderExists: true), .resume)
        XCTAssertEqual(ExternalSessionOpenPlan.make(live: .elsewhere, folderExists: true), .copy)
        XCTAssertEqual(ExternalSessionOpenPlan.make(live: .unknown, folderExists: true), .copy)
        XCTAssertEqual(ExternalSessionOpenPlan.make(live: .ended, folderExists: false), .unavailable)
        XCTAssertEqual(ExternalSessionOpenPlan.make(live: .inKouen, folderExists: false), .alreadyInKouen)

        XCTAssertEqual(ExternalSessionOpenPlan.resume.command(sessionID: "A", copyID: "B", mode: .local), "claude --resume A")
        for mode in [AgentSessionMode.local, .remoteControl] {
            let copy = ExternalSessionOpenPlan.copy.command(sessionID: "A", copyID: "B", mode: mode)
            XCTAssertEqual(copy?.hasSuffix(" --fork-session --session-id B"), true)
            XCTAssertEqual(copy?.contains("--resume A"), true)
        }
        XCTAssertNil(ExternalSessionOpenPlan.unavailable.command(sessionID: "A", copyID: "B", mode: .local))
    }

    func testLiveState() {
        func state(_ registry: ClaudeLiveSessionRegistry, age: TimeInterval = 600, kouen: Set<Int32> = [], external: Bool = true) -> ExternalSessionOpenPlan.LiveState {
            ExternalSessionOpenPlan.liveState(
                id: "A", updatedAt: now.addingTimeInterval(-age), isExternal: external, registry: registry, kouenPIDs: kouen, now: now)
        }
        XCTAssertEqual(state(nothingLive), .ended)
        XCTAssertEqual(state(live("A", pid: 5)), .elsewhere)
        XCTAssertEqual(state(live("A", pid: 5), kouen: [5]), .inKouen)
        XCTAssertEqual(state(live("A", pid: 5, entrypoint: "sdk-cli"), kouen: [5]), .elsewhere, "a mobile session under a Kouen pane")
        XCTAssertEqual(state(live("B", pid: 5)), .ended)
        XCTAssertEqual(state(ClaudeLiveSessionRegistry(entries: [], isReliable: false)), .unknown)
        XCTAssertEqual(state(nothingLive, age: 30), .unknown, "written seconds ago, so it may still be open")
        XCTAssertEqual(state(nothingLive, age: 30, external: false), .ended, "closed in Kouen a moment ago")
        XCTAssertEqual(state(live("A", pid: 5), external: false), .elsewhere, "started in Kouen, open in another app")
    }

    // TC-0910
    func testRegistrySkipsBadFilesAndDeadProcesses() throws {
        let sessions = dir.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        func write(_ name: String, _ text: String) throws {
            try text.write(to: sessions.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        try write("10.json", #"{"pid":10,"sessionId":"A","startedAt":1000}"#)
        try write("11.json", #"{"pid":11,"sessionId":"dead"}"#)
        try write("11.key", "ignored")
        let good = ClaudeLiveSessionRegistry.read(directory: sessions) { $0 != 11 }
        XCTAssertEqual(good, ClaudeLiveSessionRegistry(
            entries: [.init(pid: 10, sessionID: "A", startedAt: Date(timeIntervalSince1970: 1), entrypoint: nil)], isReliable: true))

        try write("12.json", "{broken")
        try write("13.json", #"{"pid":13}"#)
        let mixed = ClaudeLiveSessionRegistry.read(directory: sessions) { $0 != 11 }
        XCTAssertEqual(mixed.entries.map(\.sessionID), ["A"])
        XCTAssertFalse(mixed.isReliable)
        XCTAssertFalse(ClaudeLiveSessionRegistry.read(directory: dir.appendingPathComponent("none")).isReliable)
    }

    // TC-0911
    func testSectionRows() async throws {
        for index in 0..<7 {
            try transcript(UUID().uuidString, [line("remote-control", "phone \(index)")], modified: now.addingTimeInterval(Double(-600 - index * 60)))
        }
        try transcript(UUID().uuidString, [line("claude-desktop", "too old")], modified: now.addingTimeInterval(-90_000))
        try transcript(UUID().uuidString, [line("cli", "terminal")], modified: now.addingTimeInterval(-300))
        try transcript("not-a-uuid; rm -rf", [line("claude-desktop", "bad id")], modified: now.addingTimeInterval(-300))
        let rows = await store().externalRows(registry: nothingLive, kouenPIDs: [], now: now)
        XCTAssertEqual(rows.map(\.session.title), (0..<5).map { "phone \($0)" })
        XCTAssertEqual(rows.first?.session.projectPath, dir.path)
        XCTAssertEqual(rows.first?.plan, .resume)
    }

    // TC-0912
    func testOpenedSessionStaysOutAfterRestart() async throws {
        let id = UUID().uuidString
        try transcript(id, [line("claude-desktop")])
        let store = store()
        let rows = await store.externalRows(registry: nothingLive, kouenPIDs: [], now: now)
        let session = try XCTUnwrap(rows.first?.session)
        await store.markOpened(id: session.id, origin: session.origin, copyID: nil)
        let afterRestart = await self.store().externalRows(registry: nothingLive, kouenPIDs: [], now: now)
        XCTAssertEqual(afterRestart, [])
    }

    func testSessionOpenInAKouenPaneIsNotListed() async throws {
        let id = UUID().uuidString
        try transcript(id, [line("claude-desktop")])
        let rows = await store().externalRows(registry: live(id, pid: 3), kouenPIDs: [3], now: now)
        XCTAssertEqual(rows, [])
    }

    // [PJ-41][BE-UT]
    func testAPhoneJobLeavesTheListOnceItsCopyTookOver() async throws {
        let id = UUID().uuidString, copy = UUID().uuidString
        func job(_ seconds: TimeInterval, working: Bool = false) -> PhoneJob {
            PhoneJob(id: id, agent: .claudeCode, title: "t", projectPath: "/", isWorking: working, updatedAt: now.addingTimeInterval(seconds))
        }
        func isListed(_ job: PhoneJob, _ registry: ClaudeLiveSessionRegistry) async -> Bool {
            // A new store each time, as after a restart.
            await store().withoutCopied([job], registry: registry) == [job]
        }
        let other = await isListed(job(-60), live(copy, pid: 7))
        XCTAssertTrue(other, "never continued")
        await store().markOpened(id: id, origin: nil, copyID: copy, now: now)
        let notStarted = await isListed(job(-60), nothingLive)
        XCTAssertTrue(notStarted, "the copy did not start")
        let replaced = await isListed(job(-60), live(copy, pid: 7))
        XCTAssertFalse(replaced)
        let working = await isListed(job(-60, working: true), live(copy, pid: 7))
        XCTAssertTrue(working, "still working when it was copied")
        let newer = await isListed(job(60), live(copy, pid: 7))
        XCTAssertTrue(newer, "the phone went on with it")
        try transcript(copy, [line("cli")])
        let copyClosed = await isListed(job(-60), nothingLive)
        XCTAssertFalse(copyClosed, "the copy is in the history")
    }

    // [PJ-42][BE-UT]
    func testAnAgyJobClosedInKouenComesBackOnlyWithSomethingNew() async {
        let id = UUID().uuidString.lowercased()
        func job(_ seconds: TimeInterval, working: Bool = false) -> PhoneJob {
            PhoneJob(id: id, agent: .antigravity, title: "t", projectPath: "/", isWorking: working, updatedAt: now.addingTimeInterval(seconds))
        }
        func isListed(_ job: PhoneJob) async -> Bool { await store().withoutClosed([job], openIDs: [], now: now) == [job] }
        let neverOpened = await isListed(job(-60))
        XCTAssertTrue(neverOpened)
        _ = await store().withoutClosed([], openIDs: [id.uppercased()], now: now.addingTimeInterval(-30))
        let closed = await isListed(job(-10))
        XCTAssertFalse(closed, "worked on in the pane, then closed")
        let lastWrite = await isListed(job(0, working: true))
        XCTAssertFalse(lastWrite, "stopped with its pane")
        let newer = await isListed(job(60))
        XCTAssertTrue(newer, "the phone went on with it")
    }

    func testHistoryRowsGetTheTag() async throws {
        let id = UUID().uuidString
        let url = try transcript(id, [line("remote-control")])
        func record(_ kind: AgentKind, path: String) -> AgentSessionRecord {
            AgentSessionRecord(id: id, agentKind: kind, title: "t", projectPath: "/", projectName: "p", messageCount: 1,
                               updatedAt: now, firstPrompt: "", transcriptPath: path, worktreeAvailable: true)
        }
        let tags = await store().tagged([
            record(.claudeCode, path: url.path), record(.codex, path: url.path), record(.claudeCode, path: "cloud://x"),
        ]).map(\.surfaceTag)
        XCTAssertEqual(tags, ["Mobile/Web", nil, nil])
    }
}
