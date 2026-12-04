import Foundation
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
}
