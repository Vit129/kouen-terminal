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
