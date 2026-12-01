import Foundation
import XCTest
@testable import KouenCore

final class PrecheckRunnerTests: XCTestCase {
    func testPassedAndFailedExitCodes() {
        let tmp = FileManager.default.temporaryDirectory.path
        XCTAssertEqual(PrecheckRunner.run(command: "true", cwd: tmp, timeoutSeconds: 5), .passed)
        XCTAssertEqual(PrecheckRunner.run(command: "exit 3", cwd: tmp, timeoutSeconds: 5), .failed(exitCode: 3))
        XCTAssertEqual(PrecheckRunner.run(command: "/nonexistent-cmd-xyz", cwd: tmp, timeoutSeconds: 5), .failed(exitCode: 127))
    }

    func testTimeout() {
        let tmp = FileManager.default.temporaryDirectory.path
        let start = Date()
        let result = PrecheckRunner.run(command: "sleep 5", cwd: tmp, timeoutSeconds: 1)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(result, .timedOut)
        XCTAssertLessThan(elapsed, 4.0)
    }

    func testCwdHonored() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kouen-precheck-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let realPath: String
        if let cReal = realpath(dir.path, nil) {
            defer { free(cReal) }
            realPath = String(cString: cReal)
        } else {
            realPath = dir.resolvingSymlinksInPath().path
        }
        let cmd = "test \"$(pwd -P)\" = \"\(realPath)\""
        XCTAssertEqual(PrecheckRunner.run(command: cmd, cwd: dir.path, timeoutSeconds: 5), .passed)
    }

    func testBadCwdLaunchFailed() {
        let badDir = "/nonexistent-kouen-dir-\(UUID().uuidString)"
        let result = PrecheckRunner.run(command: "true", cwd: badDir, timeoutSeconds: 5)
        if case .launchFailed = result {
            // expected
        } else {
            XCTFail("Expected launchFailed, got \(result)")
        }
    }
}
