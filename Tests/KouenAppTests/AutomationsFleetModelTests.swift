import Foundation
import XCTest
@testable import KouenApp

final class AutomationsFleetModelTests: XCTestCase {
    /// Regression for the v4.17.1 fallback bug: with no script path to anchor on, the search
    /// must start AT the home directory, not its parent (`.deletingLastPathComponent` applied
    /// to `home.path` unconditionally used to strip it to e.g. `/Users`, which never contains
    /// a `.git` and made every no-script LaunchAgent resolve to the wrong repoPath).
    func testResolveProjectRootWithNoScriptPathSearchesFromHomeItself() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let result = AutomationsFleetModel.resolveProjectRoot(from: nil)
        // No `.git` is expected directly at/above home in a normal environment, so the
        // search should bottom out returning `home` itself — never home's parent.
        XCTAssertFalse(result.hasSuffix("/Users"), "must not have stripped home to its parent")
        XCTAssertEqual(result, home)
    }

    func testResolveProjectRootFindsGitRootAboveScript() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("AutomationsFleetModelTests-\(UUID().uuidString)")
        let scriptsDir = tmp.appendingPathComponent("scripts")
        try FileManager.default.createDirectory(at: scriptsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent(".git"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let scriptPath = scriptsDir.appendingPathComponent("report.sh").path
        let result = AutomationsFleetModel.resolveProjectRoot(from: scriptPath)
        XCTAssertEqual(result, tmp.path)
    }

    /// Every runner resolves to its repo, not `~`: bash -c "<x>.sh >> log", node <x>.js,
    /// python3 <x>.py --flag, and npm with only a WorkingDirectory.
    func testLocateJobResolvesRepoForAnyRunner() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("AutomationsFleetModelTests-\(UUID().uuidString)")
        let scripts = tmp.appendingPathComponent("scripts")
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent(".git"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        for name in ["run.sh", "proxy.js", "report.py"] {
            FileManager.default.createFile(atPath: scripts.appendingPathComponent(name).path, contents: Data())
        }
        let log = tmp.appendingPathComponent("logs/x.log").path
        FileManager.default.createFile(atPath: log, contents: Data())
        let s = scripts.path

        let bash = AutomationsFleetModel.locateJob(programArgs: ["/bin/bash", "-c", "\(s)/run.sh >> \(log) 2>&1"], workingDirectory: nil)
        XCTAssertEqual(bash.script, "\(s)/run.sh"); XCTAssertEqual(bash.repo, tmp.path)
        let node = AutomationsFleetModel.locateJob(programArgs: ["/usr/local/bin/node", "\(s)/proxy.js"], workingDirectory: nil)
        XCTAssertEqual(node.script, "\(s)/proxy.js"); XCTAssertEqual(node.repo, tmp.path)
        let py = AutomationsFleetModel.locateJob(programArgs: ["/usr/bin/python3", "\(s)/report.py", "--auto"], workingDirectory: nil)
        XCTAssertEqual(py.script, "\(s)/report.py"); XCTAssertEqual(py.repo, tmp.path)
        let npm = AutomationsFleetModel.locateJob(programArgs: ["/usr/local/bin/npm", "run", "backup"], workingDirectory: s)
        XCTAssertNil(npm.script); XCTAssertEqual(npm.repo, tmp.path)
        // a log inside the repo after `>>` is never taken as the script
        let onlyLog = AutomationsFleetModel.locateJob(programArgs: ["/bin/bash", "-c", "echo hi >> \(log)"], workingDirectory: nil)
        XCTAssertNil(onlyLog.script)
        XCTAssertEqual(AutomationsFleetModel.locateJob(programArgs: ["/usr/bin/true"], workingDirectory: nil).repo,
                       FileManager.default.homeDirectoryForCurrentUser.path)
    }

    func testTailLogReadsOnlyTheEndOfALargeFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("taillog-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: url) }
        let body = (1...50_000).map { "line \($0)" }.joined(separator: "\n") + "\n"
        try body.write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(AutomationsFleetModel.tailLog(path: url.path, lines: 2, maxBytes: 100),
                       "line 49999\nline 50000")
        XCTAssertEqual(AutomationsFleetModel.tailLog(path: url.path, lines: 2), "line 49999\nline 50000")
        XCTAssertNil(AutomationsFleetModel.tailLog(path: url.path + ".missing", lines: 2))
    }

    func testStatusDisplayMissed() {
        let item = FleetJobItem(
            id: "1",
            name: "Job",
            prompt: "hi",
            repoPath: "/tmp",
            agentKind: .claudeCode,
            isEnabled: true,
            state: "missed: 2026-12-01 09:00",
            intervalMinutes: 60,
            scheduleLabel: "Every 1h",
            hasPrecheck: false,
            lastRunStatus: "missed: 2026-12-01 09:00",
            lastRunAt: nil,
            nextRunAt: nil,
            createdAt: nil,
            updatedAt: nil,
            source: .daemon,
            outputSummary: nil,
            detailText: "missed: 2026-12-01 09:00",
            artifacts: []
        )
        XCTAssertEqual(item.statusDisplay, "Missed")
    }

    private func item(source: AutomationSource) -> FleetJobItem {
        FleetJobItem(
            id: "x", name: "Job", prompt: "p", repoPath: "/tmp", agentKind: .claudeCode, isEnabled: true,
            state: "scheduled", intervalMinutes: nil, scheduleLabel: nil, hasPrecheck: false,
            lastRunStatus: nil, lastRunAt: nil, nextRunAt: nil, createdAt: nil, updatedAt: nil,
            source: source, outputSummary: nil, detailText: nil, artifacts: []
        )
    }

    func testDeleteOfferedOnlyForDaemonAndOwnedLaunchd() {
        XCTAssertTrue(item(source: .daemon).offersDelete)
        XCTAssertTrue(item(source: .launchAgent(label: "dev.kouen.job.a-1a2b3c4d", plistPath: "/x")).offersDelete)
        XCTAssertFalse(item(source: .launchAgent(label: "com.example.user-job", plistPath: "/x")).offersDelete)
        XCTAssertFalse(item(source: .launchAgent(label: "dev.kouen.joblike", plistPath: "/x")).offersDelete)
    }
}
