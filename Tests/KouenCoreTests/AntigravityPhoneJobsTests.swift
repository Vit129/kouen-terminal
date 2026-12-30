#if canImport(SQLite3)
import SQLite3
import XCTest
@testable import KouenCore

/// Stores shaped like the ones agy wrote on 2026-12-30.
final class AntigravityPhoneJobsTests: XCTestCase {
    private var home: URL!
    private var base: URL { home.appendingPathComponent(".gemini/antigravity-cli") }
    private let now = Date(timeIntervalSince1970: 1_798_588_800) // 2026-12-30 00:00 UTC

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base.appendingPathComponent("conversations"), withIntermediateDirectories: true)
        try run("conversation_summaries.db", """
            CREATE TABLE conversation_summaries (conversation_id text, title text, preview text, workspace_uris text,
            not_fully_idle numeric, last_modified_time datetime, non_top_level numeric, killed numeric);
            """)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: home) }

    private func run(_ file: String, _ sql: String) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(base.appendingPathComponent(file).path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
    }

    @discardableResult
    private func add(
        id: String = UUID().uuidString.lowercased(), title: String = "Review plans", preview: String = "", source: Int = 18, busy: Int = 0,
        at time: String = "2026-12-29 23:41:15.758226+00:00", nested: Int = 0, killed: Int = 0,
        uris: String = #"["file:///work/My%20Notes","file:///work"]"#
    ) throws -> String {
        try run("conversation_summaries.db", "INSERT INTO conversation_summaries VALUES ('\(id)','\(title)','\(preview)','\(uris)',\(busy),'\(time)',\(nested),\(killed));")
        if UUID(uuidString: id) != nil {
            try run("conversations/\(id).db", "CREATE TABLE trajectory_meta (trajectory_id text, cascade_id text, trajectory_type integer, source integer); INSERT INTO trajectory_meta VALUES ('t','\(id)',4,\(source));")
        }
        return id
    }

    private func read(open: Set<String> = []) -> [PhoneJob] { AntigravityPhoneJobs.read(home: home, openIDs: open, now: now) }

    // [PJ-11][BE-UT]
    func testListsOnlyWhatThePhoneStarted() throws {
        let phone = try add()
        try add(title: "From a terminal", source: 17)
        let job = try XCTUnwrap(read().first)
        XCTAssertEqual(read().map(\.id), [phone])
        XCTAssertEqual(job.agent, .antigravity)
        XCTAssertNil(job.hostPID)
        XCTAssertEqual(job.title, "Review plans")
        XCTAssertEqual(job.projectPath, "/work/My Notes")
        XCTAssertEqual(job.updatedAt, Date(timeIntervalSince1970: 1_798_587_675))
    }

    // [PJ-12][BE-UT]
    func testLeavesOutOldNestedKilledAndOpenConversations() throws {
        try add(at: "2026-12-28 23:59:59+00:00")
        try add(nested: 1)
        try add(killed: 1)
        let open = try add()
        XCTAssertEqual(read(open: [open]), [])
        XCTAssertEqual(read().map(\.id), [open])
    }

    // [PJ-13][BE-UT]
    func testWorkingFirstPromptAndOrder() throws {
        try add(title: "", preview: "Read the README", busy: 1, at: "2026-12-29 20:00:00+00:00")
        try add(title: "", at: "2026-12-29 21:00:00.5+00:00")
        XCTAssertEqual(read().map(\.title), ["My Notes", "Read the README"])
        XCTAssertEqual(read().map(\.isWorking), [false, true])
    }

    // [PJ-14][BE-UT]
    func testAnIDThatIsNotAUUIDOrAMissingFolderIsLeftOut() throws {
        try add(id: "x; rm -rf ~")
        try add(uris: "[]")
        XCTAssertEqual(read(), [])
    }

    // [PJ-33][BE-UT]
    func testManyTerminalConversationsDoNotHideAPhoneJob() throws {
        let phone = try add(at: "2026-12-29 01:00:00+00:00")
        for _ in 0..<55 { try add(source: 17) }
        XCTAssertEqual(read().map(\.id), [phone])
    }

    // [PJ-34][BE-UT]
    func testAConversationOpenedWithACapitalIDIsNotListedTwice() throws {
        let open = try add()
        XCTAssertEqual(read(open: [open.uppercased()]), [])
    }

    // [PJ-35][BE-UT]
    func testKeepsAJobInTheCutoffSecond() throws {
        let inside = try add(at: "2026-12-29 00:00:00.5+00:00")
        try add(at: "2026-12-29 00:00:00+00:00")
        XCTAssertEqual(read().map(\.id), [inside])
    }

    // [PJ-15][BE-UT]
    func testNoStoreGivesNoJobs() {
        XCTAssertEqual(AntigravityPhoneJobs.read(home: home.appendingPathComponent("none"), now: now), [])
    }
}
#endif
