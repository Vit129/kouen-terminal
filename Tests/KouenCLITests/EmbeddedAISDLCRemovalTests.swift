import Foundation
import XCTest

/// Regression checks for the shipped CLI catalog and dispatch ported from
/// `Tests/robot/embedded_ai_sdlc_removal.robot` (TS-0001).
final class EmbeddedAISDLCRemovalTests: XCTestCase {
    private struct CommandResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func runProcess(_ executableURL: URL, arguments: [String], currentDirectoryURL: URL? = nil) throws -> CommandResult {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        if let currentDirectoryURL {
            process.currentDirectoryURL = currentDirectoryURL
        }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()
        let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        return CommandResult(
            exitCode: process.terminationStatus,
            stdout: String(decoding: stdoutData, as: UTF8.self),
            stderr: String(decoding: stderrData, as: UTF8.self)
        )
    }

    private func findOrBuildCLI() throws -> URL {
        let siblingCLI = Bundle(for: Self.self).bundleURL
            .deletingLastPathComponent()
            .appendingPathComponent("kouen-cli")
        if FileManager.default.isExecutableFile(atPath: siblingCLI.path) {
            return siblingCLI
        }

        let swiftURL = URL(fileURLWithPath: "/usr/bin/swift")
        let build = try runProcess(swiftURL, arguments: ["build", "--product", "kouen-cli"], currentDirectoryURL: Self.repoRoot)
        XCTAssertEqual(build.exitCode, 0, build.stderr)

        let binPath = try runProcess(swiftURL, arguments: ["build", "--show-bin-path"], currentDirectoryURL: Self.repoRoot)
        XCTAssertEqual(binPath.exitCode, 0, binPath.stderr)

        let dir = binPath.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return URL(fileURLWithPath: dir).appendingPathComponent("kouen-cli")
    }

    func test_TS_0001_cliCatalogAndDispatchExcludeEmbeddedWorkflow() throws {
        let cli = try findOrBuildCLI()

        let catalog = try runProcess(cli, arguments: ["list-commands"])
        XCTAssertEqual(catalog.exitCode, 0, catalog.stderr)
        let commands = catalog.stdout.components(separatedBy: .newlines)
        XCTAssertTrue(commands.contains("list-sessions"))
        XCTAssertTrue(commands.contains("agent"))
        XCTAssertFalse(commands.contains("task"))

        let removedTask = try runProcess(cli, arguments: ["task", "list"])
        XCTAssertEqual(removedTask.exitCode, 1)
        XCTAssertTrue(removedTask.stdout.contains("Commands:"))
        XCTAssertFalse(removedTask.stdout.contains("  task "))
        XCTAssertFalse(removedTask.stdout.contains("--feature"))

        for command in ["agent", "undo", "verify"] {
            let removed = try runProcess(cli, arguments: [command, "--feature", "legacy"])
            XCTAssertEqual(removed.exitCode, 1)
            XCTAssertTrue(removed.stderr.contains("--feature is no longer supported"))
        }
    }
}
