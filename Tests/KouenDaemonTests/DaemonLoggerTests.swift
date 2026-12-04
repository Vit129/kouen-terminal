#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import XCTest
@testable import KouenDaemonCore

final class DaemonLoggerTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kouen-daemon-logger-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    func testDoesNotDuplicateLinesWhenStderrIsRedirectedToDaemonLog() throws {
        let logURL = tempDir.appendingPathComponent("daemon.log")
        // launchd creates StandardErrorPath before launching the daemon and opens it for append.
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        guard let redirectedStderr = fopen(logURL.path, "a") else {
            XCTFail("failed to open temp daemon.log for append")
            return
        }
        defer { fclose(redirectedStderr) }

        let logger = DaemonLogger(
            logURLProvider: { logURL },
            stderrFile: redirectedStderr
        )

        logger.log("restore surface=64AC9EDB kind=claude-code sid=b197f592 state=recovered cmd=none")

        let contents = try String(contentsOf: logURL, encoding: .utf8)
        let lines = contents.split(separator: "\n", omittingEmptySubsequences: true)
        XCTAssertEqual(lines.count, 1, "Expected 1 line in daemon.log when stderr is redirected to it, got \(lines.count):\n\(contents)")
    }

    func testStillEchoesToStderrWhenStderrIsSeparateDestination() throws {
        let logURL = tempDir.appendingPathComponent("daemon.log")
        let stderrURL = tempDir.appendingPathComponent("console.log")
        FileManager.default.createFile(atPath: stderrURL.path, contents: nil)
        guard let separateStderr = fopen(stderrURL.path, "a") else {
            XCTFail("failed to open temp console.log for append")
            return
        }
        defer { fclose(separateStderr) }

        let logger = DaemonLogger(
            logURLProvider: { logURL },
            stderrFile: separateStderr
        )

        logger.log("KouenDaemon ready")

        let logLines = try String(contentsOf: logURL, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: true)
        let stderrLines = try String(contentsOf: stderrURL, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: true)
        XCTAssertEqual(logLines.count, 1)
        XCTAssertEqual(stderrLines.count, 1)
    }

    func testDoesNotDuplicateAfterLogRotationWhenStderrRedirected() throws {
        let logURL = tempDir.appendingPathComponent("daemon.log")
        let rotatedURL = tempDir.appendingPathComponent("daemon.log.1")
        let initial = String(repeating: "x", count: 120) + "\n"
        FileManager.default.createFile(atPath: logURL.path, contents: Data(initial.utf8))
        guard let redirectedStderr = fopen(logURL.path, "a") else {
            XCTFail("failed to open temp daemon.log for append")
            return
        }
        defer { fclose(redirectedStderr) }

        let logger = DaemonLogger(
            logURLProvider: { logURL },
            stderrFile: redirectedStderr,
            maxBytes: 100
        )

        logger.log("first")
        logger.log("second")

        let rotatedLines = try String(contentsOf: rotatedURL, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: true)
        let currentLines = try String(contentsOf: logURL, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: true)
        XCTAssertEqual(rotatedLines.count, 1, "Rotated file should only contain the pre-rotation line")
        XCTAssertEqual(currentLines.count, 2, "Current log should have exactly 2 lines (no stderr duplicates)")
    }
}
