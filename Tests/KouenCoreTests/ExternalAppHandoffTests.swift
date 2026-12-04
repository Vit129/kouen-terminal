import Foundation
import KouenIPC
import XCTest
@testable import KouenCore

final class ExternalAppHandoffTests: XCTestCase {
    func testBuildShellCommandCombinesCwdAndResumeCommand() {
        let cmd = ExternalAppHandoff.buildShellCommand(
            cwd: "/Users/test/my'repo dir",
            resumeCommand: "claude --resume abc-123"
        )
        XCTAssertEqual(cmd, "cd '/Users/test/my'\\''repo dir' && claude --resume abc-123")
    }

    func testBuildShellCommandHandlesMissingParts() {
        XCTAssertEqual(
            ExternalAppHandoff.buildShellCommand(cwd: nil, resumeCommand: "agy --conversation xyz"),
            "agy --conversation xyz"
        )
        XCTAssertEqual(
            ExternalAppHandoff.buildShellCommand(cwd: "/tmp/wt", resumeCommand: "   "),
            "cd '/tmp/wt'"
        )
        XCTAssertNil(ExternalAppHandoff.buildShellCommand(cwd: " ", resumeCommand: nil))
    }

    func testBuildOpenArgumentsTargetsAnyAppName() {
        XCTAssertEqual(
            ExternalAppHandoff.buildOpenArguments(appName: "Orca", cwd: "/tmp/wt"),
            ["-a", "Orca", "/tmp/wt"]
        )
        XCTAssertEqual(
            ExternalAppHandoff.buildOpenArguments(appName: "CustomApp", cwd: nil),
            ["-a", "CustomApp"]
        )
        XCTAssertNil(ExternalAppHandoff.buildOpenArguments(appName: "  ", cwd: "/tmp/wt"))
    }

    func testDiscoverInstalledAppsFiltersDirectoriesAndPreservesOrder() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("external-app-handoff-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        try FileManager.default.createDirectory(at: tmp.appendingPathComponent("Orca.app"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent("Cursor.app"), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: tmp.appendingPathComponent("Fake.app").path, contents: Data())

        let found = ExternalAppHandoff.discoverInstalledApps(
            candidates: ["Orca", "Fake", "Cursor", "Orca", "Missing"],
            searchDirectories: [tmp]
        )
        XCTAssertEqual(found, ["Orca", "Cursor"])
    }

    func testDiscoverInstalledAppsHasNoHardcodedDefaultsAndSupportsArbitraryNames() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("external-app-handoff-no-defaults-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        for name in ["Orca.app", "Cursor.app", "Terminal.app", "MyCustomEditor.app"] {
            try FileManager.default.createDirectory(at: tmp.appendingPathComponent(name), withIntermediateDirectories: true)
        }

        XCTAssertEqual(
            ExternalAppHandoff.discoverInstalledApps(candidates: [], searchDirectories: [tmp]),
            [],
            "Empty candidates must not fall back to any hardcoded app list"
        )
        XCTAssertEqual(
            ExternalAppHandoff.discoverInstalledApps(candidates: ["MyCustomEditor"], searchDirectories: [tmp]),
            ["MyCustomEditor"]
        )
    }

    func testLatestMatchingRecordSelectsMostRecentByUpdatedAt() {
        let older = AgentSessionRecord(
            id: "old",
            agentKind: .claudeCode,
            title: "Older",
            projectPath: "/tmp/wt",
            projectName: "wt",
            messageCount: 1,
            updatedAt: Date(timeIntervalSince1970: 100),
            firstPrompt: "old",
            transcriptPath: "/tmp/old.jsonl",
            worktreeAvailable: true
        )
        let newer = AgentSessionRecord(
            id: "new",
            agentKind: .claudeCode,
            title: "Newer",
            projectPath: "/tmp/wt",
            projectName: "wt",
            messageCount: 2,
            updatedAt: Date(timeIntervalSince1970: 500),
            firstPrompt: "new",
            transcriptPath: "/tmp/new.jsonl",
            worktreeAvailable: true
        )
        let newerDifferentKind = AgentSessionRecord(
            id: "other-kind",
            agentKind: .codex,
            title: "Codex Newer",
            projectPath: "/tmp/wt",
            projectName: "wt",
            messageCount: 3,
            updatedAt: Date(timeIntervalSince1970: 900),
            firstPrompt: "codex",
            transcriptPath: "/tmp/codex.jsonl",
            worktreeAvailable: true
        )
        let fallbackMatch = AgentSessionRecord(
            id: "fallback",
            agentKind: .claudeCode,
            title: "Fallback",
            projectPath: "/tmp/base",
            projectName: "base",
            messageCount: 4,
            updatedAt: Date(timeIntervalSince1970: 700),
            firstPrompt: "fallback",
            transcriptPath: "/tmp/fallback.jsonl",
            worktreeAvailable: true
        )

        // Older appears first, newer appears second: must pick newer, ignoring newerDifferentKind.
        let picked = ExternalAppHandoff.latestMatchingRecord(
            in: [older, newerDifferentKind, newer],
            cwd: "/tmp/wt",
            fallbackCwd: "/tmp/base",
            agentKind: .claudeCode
        )
        XCTAssertEqual(picked?.id, "new")

        // Without agentKind filter, picks most recent across kinds (including fallbackCwd).
        let pickedAny = ExternalAppHandoff.latestMatchingRecord(
            in: [older, fallbackMatch, newerDifferentKind],
            cwd: "/tmp/wt",
            fallbackCwd: "/tmp/base",
            agentKind: nil
        )
        XCTAssertEqual(pickedAny?.id, "other-kind")

        // Fallback cwd matches when worktree cwd has no record.
        let pickedFallback = ExternalAppHandoff.latestMatchingRecord(
            in: [fallbackMatch],
            cwd: "/tmp/wt",
            fallbackCwd: "/tmp/base",
            agentKind: .claudeCode
        )
        XCTAssertEqual(pickedFallback?.id, "fallback")

        XCTAssertNil(
            ExternalAppHandoff.latestMatchingRecord(
                in: [older],
                cwd: "/tmp/other",
                fallbackCwd: nil,
                agentKind: .claudeCode
            )
        )
    }
}
