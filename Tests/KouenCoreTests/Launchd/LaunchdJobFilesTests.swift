import KouenCore
import KouenIPC
import XCTest

final class LaunchdJobFilesTests: XCTestCase {
    private func spec(
        repo: String = "/tmp/repo", prompt: String = "hello", model: String? = nil,
        precheck: String? = nil, schedule: AutomationSchedule = .manual, agent: AgentKind = .claudeCode
    ) -> LaunchdJobSpec {
        LaunchdJobSpec(label: "dev.kouen.job.t-1a2b3c4d", repoPath: repo, agent: agent, prompt: prompt,
                       model: model, precheckCommand: precheck, schedule: schedule, path: "/usr/bin:/bin")
    }

    private func plist(_ s: LaunchdJobSpec) throws -> [String: Any] {
        let data = LaunchdJobFiles.plist(for: s, scriptPath: "/s/x.sh", logPath: "/l/x.log")
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    func testPlistKeysAndLabel() throws {
        let p = try plist(spec(schedule: .daily(hour: 9, minute: 0)))
        XCTAssertEqual(Set(p.keys), ["Label", "ProgramArguments", "WorkingDirectory", "RunAtLoad",
                                     "StandardOutPath", "StandardErrorPath", "EnvironmentVariables",
                                     "StartCalendarInterval"])
        XCTAssertEqual(p["Label"] as? String, "dev.kouen.job.t-1a2b3c4d")
        XCTAssertEqual(p["ProgramArguments"] as? [String], ["/bin/sh", "/s/x.sh"])
        XCTAssertEqual(p["StartCalendarInterval"] as? [String: Int], ["Minute": 0, "Hour": 9])
    }

    func testManualHasNoTriggers() throws {
        let p = try plist(spec())
        XCTAssertNil(p["StartCalendarInterval"])
        XCTAssertNil(p["StartInterval"])
    }

    func testIntervalAndMultiEntry() throws {
        XCTAssertEqual(try plist(spec(schedule: .interval(30)))["StartInterval"] as? Int, 1800)
        XCTAssertEqual((try plist(spec(schedule: .cron("*/15 * * * *")))["StartCalendarInterval"] as? [Any])?.count, 4)
    }

    func testScriptNeverContainsPromptAndQuotesRepo() throws {
        let evil = "'; rm -rf ~ #"
        let s = try XCTUnwrap(LaunchdJobFiles.script(
            for: spec(repo: "/tmp/it's here", prompt: evil, model: "a'b"), promptFile: "/s/x.prompt", runNowFile: "/s/x.runnow"))
        XCTAssertFalse(s.contains("rm -rf"))
        XCTAssertTrue(s.contains("cd '/tmp/it'\\''s here' || exit 1"))
        XCTAssertTrue(s.contains("\"$(cat '/s/x.prompt')\""))
        XCTAssertTrue(s.contains("--model 'a'\\''b'"))
        XCTAssertFalse(s.contains("runnow"))
    }

    func testScriptQuotesLabelOutsideDoubleQuotes() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("launchd-label-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let marker = dir.appendingPathComponent("pwn")
        let hostileLabel = "dev.kouen.\"; touch '\(marker.path)'; $(touch '\(marker.path)') `touch '\(marker.path)'` '\"#"
        let hostileSpec = LaunchdJobSpec(
            label: hostileLabel, repoPath: dir.path, agent: .claudeCode,
            prompt: "hi", schedule: .manual, path: "/usr/bin:/bin"
        )
        let s = try XCTUnwrap(LaunchdJobFiles.script(for: hostileSpec, promptFile: "/s/x.prompt", runNowFile: "/s/x.runnow"))
        // Extract the echo line and run it under /bin/sh to verify label is treated as literal text.
        let echoLine = try XCTUnwrap(s.split(separator: "\n").first { $0.hasPrefix("echo ") })
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", String(echoLine)]
        let pipe = Pipe()
        proc.standardOutput = pipe
        try proc.run()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0)
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertTrue(output.contains(hostileLabel), "echo output should preserve literal label")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "injected command must not execute")
    }

    func testPrecheckBranch() throws {
        let s = try XCTUnwrap(LaunchdJobFiles.script(for: spec(precheck: "test -f x"), promptFile: "/p", runNowFile: "/s/x.runnow"))
        XCTAssertTrue(s.contains("if [ -f '/s/x.runnow' ]; then rm -f '/s/x.runnow'; elif ! ( test -f x ) >/dev/null 2>&1;"))
    }

    func testHeadlessPerAgent() {
        XCTAssertEqual(LaunchdJobFiles.headlessCommand(agent: .codex, promptFile: "/p", model: "gpt-5.1", effort: "high"),
                       "codex exec \"$(cat '/p')\" -m 'gpt-5.1' -c 'model_reasoning_effort=high'")
        XCTAssertEqual(LaunchdJobFiles.headlessCommand(agent: .antigravity, promptFile: "/p", model: nil, effort: nil),
                       "agy -p \"$(cat '/p')\"")
        XCTAssertNil(LaunchdJobFiles.headlessCommand(agent: .gemini, promptFile: "/p", model: nil, effort: nil))
        XCTAssertNil(LaunchdJobFiles.script(for: spec(agent: .kiro), promptFile: "/p", runNowFile: "/r"))
    }

    func testOwnedLabel() {
        XCTAssertTrue(LaunchdJobSpec.isKouenOwnedLabel("dev.kouen.job.nightly-1a2b3c4d"))
        for bad in ["com.apple.x", "dev.kouen.job.", "dev.kouen.jobs.x", "dev.kouen.job.a/../b",
                    "dev.kouen.job.A", "dev.kouen.job." + String(repeating: "a", count: 90), ""] {
            XCTAssertFalse(LaunchdJobSpec.isKouenOwnedLabel(bad), bad)
        }
    }

    func testLabelForPrompt() {
        let id = UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000000000")!
        XCTAssertEqual(LaunchdJobSpec.label(forPrompt: "Nightly Review!!", id: id), "dev.kouen.job.nightly-review-1a2b3c4d")
        XCTAssertEqual(LaunchdJobSpec.label(forPrompt: "???", id: id), "dev.kouen.job.job-1a2b3c4d")
        XCTAssertTrue(LaunchdJobSpec.isKouenOwnedLabel(LaunchdJobSpec.label(forPrompt: String(repeating: "x", count: 99), id: id)))
    }
}
