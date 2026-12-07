import XCTest
import KouenIPC
@testable import KouenCore

/// New models must reach the pickers without a Kouen code change.
final class ModelCatalogTests: XCTestCase {
    func testClaudeNewestPerFamilyPicksUpAFutureRelease() {
        let ids = ["claude-opus-5-5", "claude-opus-4-8", "claude-opus-4-20250514", "claude-sonnet-5-5",
                   "claude-haiku-5-5", "claude-haiku-3-55", "claude-fable-5-2", "claude-fable-5"]
        XCTAssertEqual(ClaudeModelCatalog.newestPerFamily(ids),
                       ["claude-fable-5-2", "claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5"])
        XCTAssertEqual(ClaudeModelCatalog.newestPerFamily(ids + ["claude-opus-6", "claude-sonnet-5-6"]),
                       ["claude-fable-5-2", "claude-opus-6", "claude-sonnet-5-6", "claude-haiku-5-5"])
    }

    func testClaudeIdsAreFoundInsideBinaryBytes() {
        let blob = Data("\0\u{1}xxclaude-opus-5-5\0\"claude-fable-5-2\",claude-sonnet-5-5-".utf8)
        XCTAssertEqual(ClaudeModelCatalog.ids(in: blob), ["claude-opus-5-5", "claude-fable-5-2", "claude-sonnet-5-5"])
    }

    func testAgyFutureModelNeedsNoCodeChange() {
        let out = "gemini-5-ultra-high\tGemini 5 Ultra (High)\ngemini-5-ultra-max\tGemini 5 Ultra (Max)\n"
        let catalog = AgyModelCatalog.parse(out)
        XCTAssertEqual(catalog.models, [["gemini-5-ultra", "Gemini 5 Ultra"]])
        XCTAssertEqual(catalog.efforts, ["high", "max"])
    }

    /// Live check against the installed Claude Code; skipped where it isn't installed.
    func testInstalledClaudeBinaryYieldsCurrentModels() throws {
        guard let models = ClaudeModelCatalog.current() else { throw XCTSkip("claude not installed") }
        print("installed claude models:", models)
        XCTAssertEqual(models.count, 4, "\(models)")
        XCTAssertTrue(models.allSatisfy { $0.hasPrefix("claude-") })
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
