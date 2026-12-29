import XCTest
@testable import KouenCore

final class PhoneJobTests: XCTestCase {
    private typealias Entry = ClaudeLiveSessionRegistry.Entry
    private let host: Int32 = 100

    private func entry(
        _ pid: Int32, id: String = UUID().uuidString, entrypoint: String = "sdk-cli", status: String = "idle",
        name: String? = nil, cwd: String? = "/work/Personal", updated: TimeInterval = 0
    ) -> Entry {
        Entry(pid: pid, sessionID: id, startedAt: nil, entrypoint: entrypoint, cwd: cwd, status: status,
              userName: name, updatedAt: Date(timeIntervalSince1970: updated))
    }

    private func jobs(_ entries: [Entry], parents: [Int32: Int32]? = nil, prompt: (Entry) -> String? = { "Prompt \($0.pid)" }) -> [PhoneJob] {
        PhoneJobList.jobs(
            registry: .init(entries: entries, isReliable: true), kouenPIDs: [host],
            parentPID: { parents == nil ? self.host : parents?[$0] }, firstPrompt: prompt)
    }

    // [PJ-01][BE-UT]
    func testListsOnlyChildrenOfAProcessInAKouenPane() {
        let result = jobs([entry(1), entry(2), entry(3)], parents: [1: host, 2: 999])
        XCTAssertEqual(result.map(\.title), ["Prompt 1"])
        XCTAssertEqual(result.first?.hostPID, host)
    }

    // [PJ-02][BE-UT]
    func testATerminalSessionIsNotAJob() {
        XCTAssertEqual(jobs([entry(1, entrypoint: "cli")]), [])
    }

    // [PJ-03][BE-UT]
    func testASessionWithoutAPromptIsNotAJob() {
        XCTAssertEqual(jobs([entry(1)], prompt: { _ in nil }), [])
    }

    // [PJ-04][BE-UT]
    func testAnIDThatIsNotAUUIDOrAMissingFolderIsLeftOut() {
        XCTAssertEqual(jobs([entry(1, id: "x; rm -rf ~"), entry(2, cwd: nil)]), [])
    }

    // [PJ-05][BE-UT]
    func testOnlyBusyIsWorking() {
        let result = jobs([entry(1, status: "busy", updated: 3), entry(2, status: "idle", updated: 2), entry(3, status: "other", updated: 1)])
        XCTAssertEqual(result.map(\.isWorking), [true, false, false])
    }

    // [PJ-06][BE-UT]
    func testAUserNameIsUsedUnlessItRepeatsOrIsTheFolder() {
        let result = jobs([
            entry(1, name: "Fix chart", updated: 4), entry(2, name: "Same", updated: 3),
            entry(3, name: "Same", updated: 2), entry(4, name: "Personal", updated: 1),
        ])
        XCTAssertEqual(result.map(\.title), ["Fix chart", "Prompt 2", "Prompt 3", "Prompt 4"])
    }

    // [PJ-07][BE-UT]
    func testNewestFirst() {
        XCTAssertEqual(jobs([entry(1, updated: 1), entry(2, updated: 9), entry(3, updated: 5)]).map(\.title), ["Prompt 2", "Prompt 3", "Prompt 1"])
    }

    // [PJ-08][BE-IT] The field names and values of a real `~/.claude/sessions/<pid>.json` (Claude 2.1.358).
    func testReadsTheFileClaudeWrites() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func write(_ pid: Int, source: String) throws {
            try """
            {"pid":\(pid),"sessionId":"61830ffc-b665-526e-b862-d4e57fa84e14","cwd":"/work/Personal","startedAt":1798586383269,\
            "kind":"interactive","entrypoint":"sdk-cli","name":"personal-4a","nameSource":"\(source)",\
            "updatedAt":1798586576337,"status":"busy","statusUpdatedAt":1798586576000}
            """.write(to: dir.appendingPathComponent("\(pid).json"), atomically: true, encoding: .utf8)
        }
        try write(1, source: "derived")
        try write(2, source: "user")
        let entries = ClaudeLiveSessionRegistry.read(directory: dir, isAlive: { _ in true }).entries.sorted { $0.pid < $1.pid }
        XCTAssertEqual(entries.map(\.userName), [nil, "personal-4a"])
        XCTAssertEqual(entries.map(\.status), ["busy", "busy"])
        XCTAssertEqual(entries.first?.cwd, "/work/Personal")
        XCTAssertEqual(entries.first?.updatedAt, Date(timeIntervalSince1970: 1798586576))
    }

    // [PJ-09][BE-IT]
    func testParentOfThisProcess() {
        XCTAssertEqual(AgentProcessProbe.parentPID(of: getpid()), getppid())
        XCTAssertNil(AgentProcessProbe.parentPID(of: -1))
    }

    // [PJ-10][BE-IT] Prints this Mac's jobs: KOUEN_LIVE_RC_PID=<pid of claude rc> swift test --filter PhoneJobTests
    func testLiveJobs() throws {
        guard let pid = ProcessInfo.processInfo.environment["KOUEN_LIVE_RC_PID"].flatMap(Int32.init) else { throw XCTSkip("needs a running claude rc") }
        let jobs = PhoneJobList.read(kouenPIDs: [pid])
        XCTAssertFalse(jobs.isEmpty)
        for job in jobs { print("JOB", job.id.prefix(8), job.isWorking, job.title.count, job.projectPath) }
    }
}
