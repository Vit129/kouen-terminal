import XCTest
import KouenIPC
@testable import KouenCore

/// New models must reach the pickers without a Kouen code change.
final class ModelCatalogTests: XCTestCase {
    /// Shape of a real `list_models` reply (Claude Code 2.1.354).
    private let reply = #"""
    {"type":"system","subtype":"init"}
    {"type":"control_response","response":{"subtype":"success","request_id":"models","response":{"models":[{"value":"default","resolvedModel":"claude-opus-5-6","displayName":"Default (recommended)"},{"value":"sonnet","resolvedModel":"claude-sonnet-5-6","displayName":"Sonnet 5.6","supportedEffortLevels":["low","high"]},{"value":"claude-haiku-4-5-20251001","displayName":"Haiku 4.5"},{"value":"a b;rm","displayName":"Bad"}]}}}
    """#

    func testClaudeListModelsReplyIsParsedWithoutDefaultOrUnsafeValues() {
        XCTAssertEqual(ClaudeModelCatalog.parse(reply),
                       [["sonnet", "Sonnet 5.6"], ["claude-haiku-4-5-20251001", "Haiku 4.5"]])
    }

    func testClaudeUnusableOutputYieldsNothing() {
        for output in ["", "not json", #"{"type":"control_response","response":{"subtype":"error","error":"x"}}"#] {
            XCTAssertEqual(ClaudeModelCatalog.parse(output), [], output)
        }
    }

    func testClaudeCurrentAsksTheCliOnceUntilForced() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("claude-models-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let requests = dir.appendingPathComponent("requests")
        let script = dir.appendingPathComponent("claude")
        let answer = #"{"type":"control_response","response":{"subtype":"success","response":{"models":[{"value":"opus","displayName":"Opus 9"}]}}}"#
        try "#!/bin/sh\ncat >> '\(requests.path)'\necho '\(answer)'\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let resolve: (String) -> String? = { _ in script.path }
        let runs = { ((try? String(contentsOf: requests, encoding: .utf8)) ?? "").components(separatedBy: "list_models").count - 1 }

        XCTAssertEqual(ClaudeModelCatalog.current(resolveExecutable: resolve), [["opus", "Opus 9"]])
        XCTAssertEqual(ClaudeModelCatalog.current(resolveExecutable: resolve), [["opus", "Opus 9"]])
        XCTAssertEqual(runs(), 1)
        _ = ClaudeModelCatalog.current(force: true, resolveExecutable: resolve)
        XCTAssertEqual(runs(), 2)
    }

    func testAgyFutureModelNeedsNoCodeChange() {
        let out = "gemini-5-ultra-high\tGemini 5 Ultra (High)\ngemini-5-ultra-max\tGemini 5 Ultra (Max)\n"
        let catalog = AgyModelCatalog.parse(out)
        XCTAssertEqual(catalog.models, [["gemini-5-ultra", "Gemini 5 Ultra"]])
        XCTAssertEqual(catalog.efforts, ["high", "max"])
    }

    /// Live check against the installed Claude Code; skipped where it isn't installed or signed in.
    func testInstalledClaudeListsItsModels() throws {
        guard let models = ClaudeModelCatalog.current() else { throw XCTSkip("claude not available") }
        print("installed claude models:", models)
        XCTAssertTrue(models.contains { $0.first == "sonnet" }, "\(models)")
    }
}

final class DaemonRequestTimeoutTests: XCTestCase {
    func testWorktreeOpsGetALongTimeout() {
        XCTAssertGreaterThanOrEqual(
            DaemonSessionService.defaultTimeout(for: .worktreeCreate(repoPath: "/r", sessionID: "s", branch: "b", baseRef: nil)), 30)
        XCTAssertEqual(DaemonSessionService.defaultTimeout(for: .ping), 2)
    }
}

final class AgentEffortDiscoveryTests: XCTestCase {
    /// Verbatim from `claude --help`: the level list wraps onto the next line.
    private let realHelp = """
      --effort <level>                      Effort level for the current session
                                            (low, medium, high, xhigh, max)
      --environment <environment_id>        Create a new cloud session that runs on
    """

    func testParsesWrappedEffortListFromRealHelp() {
        XCTAssertEqual(ClaudeModelCatalog.parseEfforts(helpOutput: realHelp), ["low", "medium", "high", "xhigh", "max"])
    }

    func testParsesFutureEffortAndDropsUnsafeTokens() {
        let help = "  --effort <level>   Effort (low, ultra, HIGH, a;b)\n  --other  (x, y)\n"
        XCTAssertEqual(ClaudeModelCatalog.parseEfforts(helpOutput: help), ["low", "ultra"])
    }

    func testReturnsEmptyWithoutEffortOrList() {
        XCTAssertEqual(ClaudeModelCatalog.parseEfforts(helpOutput: ""), [])
        XCTAssertEqual(ClaudeModelCatalog.parseEfforts(helpOutput: "garbage ((( \u{0}\n--model (a, b)\n"), [])
        XCTAssertEqual(ClaudeModelCatalog.parseEfforts(helpOutput: "  --effort <level>  no list here\n  --next x (a)\n"), [])
        XCTAssertEqual(ClaudeModelCatalog.parseEfforts(helpOutput: "--effort (unterminated, low"), [])
    }

    func testIsValidEffort() {
        for ok in ["low", "xhigh", "ultra", String(repeating: "a", count: 16)] {
            XCTAssertTrue(AutomationOptions.isValidEffort(ok), ok)
        }
        for bad in ["", "LOW", "Low", "a b", "low;x", "rm -rf", "a1", "é", String(repeating: "a", count: 17)] {
            XCTAssertFalse(AutomationOptions.isValidEffort(bad), bad)
        }
    }

    func testAgyTtlIsAtMostTenMinutesAndForceRerunsOnlyWhenAsked() throws {
        XCTAssertLessThanOrEqual(AgyModelCatalog.ttl, 600)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-ttl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let counter = dir.appendingPathComponent("count")
        let script = dir.appendingPathComponent("agy")
        try "#!/bin/sh\necho x >> '\(counter.path)'\nprintf 'm-high\\tM (High)\\n'\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let resolve: (String) -> String? = { _ in script.path }
        let runs = { ((try? String(contentsOf: counter, encoding: .utf8)) ?? "").split(separator: "\n").count }

        XCTAssertNotNil(AgyModelCatalog.current(force: true, resolveExecutable: resolve))
        let afterForce = runs()
        XCTAssertEqual(afterForce, 1)
        XCTAssertNotNil(AgyModelCatalog.current(resolveExecutable: resolve))
        XCTAssertEqual(runs(), afterForce, "within the ttl the cache answers")
        XCTAssertNotNil(AgyModelCatalog.current(force: true, resolveExecutable: resolve))
        XCTAssertEqual(runs(), afterForce + 1, "force re-runs agy")
    }

    /// Live check against the installed Claude Code; skipped where it isn't installed.
    func testInstalledClaudeHelpYieldsEfforts() throws {
        guard let efforts = ClaudeModelCatalog.currentEfforts() else { throw XCTSkip("claude not installed") }
        XCTAssertTrue(efforts.contains("high"), "\(efforts)")
    }
}
