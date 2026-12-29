import Foundation
import XCTest
@testable import KouenCore

/// Measures search quality against a copy of a real index. Skipped unless both paths are set:
/// the queries and the index hold private conversations, so neither belongs in the repo.
///
///     HISTORY_EVAL_DB=copy.sqlite HISTORY_EVAL_QUERIES=queries.json \
///       xcrun xctest -XCTest KouenCoreTests.HistorySearchQualityTests …
///
/// The database is built from this Mac's transcripts (read only) when the file does not exist yet.
///
/// queries.json: {"exclude": ["<id prefix>"], "queries": [{"q": "text", "expect": ["<id prefix>"]}]}
/// Even-numbered queries are for tuning; odd-numbered ones are held out to catch over-fitting.
final class HistorySearchQualityTests: XCTestCase {
    private struct Query: Decodable { let q: String; let expect: [String] }
    private struct Suite: Decodable { let exclude: [String]?; let queries: [Query] }

    func testKnownAnswerQueries() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let db = env["HISTORY_EVAL_DB"], let path = env["HISTORY_EVAL_QUERIES"] else {
            throw XCTSkip("set HISTORY_EVAL_DB and HISTORY_EVAL_QUERIES to measure search quality")
        }
        let suite = try JSONDecoder().decode(Suite.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let isNew = !FileManager.default.fileExists(atPath: db)
        let day: TimeInterval = 86_400
        let index = AgentHistoryFTSIndex(
            dbPath: db, maximumIndexBytes: 512 * 1024 * 1024,
            fullTranscriptMaxAge: Double(AgentHistoryFTSIndex.defaultFullTranscriptMaxAgeDays) * day,
            retentionMaxAge: Double(AgentHistoryFTSIndex.defaultRetentionDays) * day
        )
        if isNew {
            // Not `scanAll()`: it also asks the Claude CLI for live sessions and saves them.
            let scanner = AgentHistoryScanner(ftsIndex: index)
            let start = Date()
            _ = await scanner.scanClaude()
            _ = await scanner.scanAntigravity()
            _ = await scanner.scanCopilot()
            _ = await scanner.scanVSCodeCopilotChat()
            print("EVAL built index in \(Int(Date().timeIntervalSince(start)))s")
        }
        let excluded = suite.exclude ?? []
        let records = index.loadCachedEntries().map(\.record)
            .filter { record in !excluded.contains { record.id.hasPrefix($0) } }

        var ranks: [Int?] = []
        for query in suite.queries {
            let start = Date()
            let hits = AgentHistorySearch.rank(query: query.q, records: records, index: index)
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            let rank = hits.firstIndex { hit in query.expect.contains { hit.record.id.hasPrefix($0) } }.map { $0 + 1 }
            ranks.append(rank)
            let top = hits.prefix(3).map { "\($0.record.id.prefix(8)):\($0.record.agentKind.rawValue.prefix(6))" }
            print("EVAL rank=\(rank.map(String.init) ?? "-") of \(hits.count) \(ms)ms «\(query.q)» \(top.joined(separator: " "))")
        }
        func report(_ name: String, _ part: [Int?]) {
            let top3 = part.filter { ($0 ?? .max) <= 3 }.count
            let mrr = part.reduce(0.0) { $0 + ($1.map { 1 / Double($0) } ?? 0) } / Double(max(part.count, 1))
            print("EVAL \(name): top3 \(top3)/\(part.count) MRR \(String(format: "%.2f", mrr))")
        }
        report("all", ranks)
        report("tune", ranks.enumerated().filter { $0.offset % 2 == 0 }.map(\.element))
        report("held-out", ranks.enumerated().filter { $0.offset % 2 == 1 }.map(\.element))
    }
}
