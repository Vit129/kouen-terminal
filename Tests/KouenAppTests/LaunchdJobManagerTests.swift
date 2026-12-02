import Foundation
import KouenCore
import KouenIPC
import XCTest
@testable import KouenApp

/// Records every launchctl call; launchctl is NEVER executed in tests.
final class LaunchctlRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [[String]] = []
    var result = true
    var calls: [[String]] { lock.lock(); defer { lock.unlock() }; return _calls }
    func record(_ args: [String]) -> Bool {
        lock.lock(); defer { lock.unlock() }
        _calls.append(args)
        return result
    }
}

final class LaunchdJobManagerTests: XCTestCase {
    var root: URL!
    let recorder = LaunchctlRecorder()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("launchd-mgr-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    func manager() -> LaunchdJobManager {
        let rec = recorder
        return LaunchdJobManager(
            launchAgentsDir: root.appendingPathComponent("agents"),
            supportDir: root.appendingPathComponent("support"),
            logDir: root.appendingPathComponent("logs"),
            uid: 501,
            run: { rec.record($0) }
        )
    }

    func spec(_ label: String = "dev.kouen.job.t-1a2b3c4d") -> LaunchdJobSpec {
        LaunchdJobSpec(label: label, repoPath: "/tmp", agent: .claudeCode, prompt: "hi",
                       schedule: .manual, path: "/usr/bin:/bin")
    }

    func mode(_ url: URL) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) ?? -1
    }

    func testInstallWritesFilesAndBootstraps() throws {
        let m = manager()
        try m.install(spec())
        let label = "dev.kouen.job.t-1a2b3c4d"
        let plist = m.launchAgentsDir.appendingPathComponent("\(label).plist")
        XCTAssertEqual(try mode(m.supportDir.appendingPathComponent("\(label).sh")), 0o755)
        XCTAssertEqual(try mode(m.supportDir.appendingPathComponent("\(label).prompt")), 0o600)
        XCTAssertEqual(try mode(plist), 0o644)
        XCTAssertEqual(recorder.calls, [["bootstrap", "gui/501", plist.path]])
        XCTAssertTrue(m.isOwned(plistPath: plist.path))
    }

    func testFailedBootstrapLeavesNoFiles() throws {
        recorder.result = false
        let m = manager()
        XCTAssertThrowsError(try m.install(spec()))
        let left = (try? FileManager.default.contentsOfDirectory(atPath: m.launchAgentsDir.path)) ?? []
        let support = (try? FileManager.default.contentsOfDirectory(atPath: m.supportDir.path)) ?? []
        XCTAssertEqual(left, [])
        XCTAssertEqual(support, [])
    }

    func testInstallExistingLabelThrows() throws {
        let m = manager()
        try m.install(spec())
        XCTAssertThrowsError(try m.install(spec())) { XCTAssertEqual($0 as? LaunchdJobError, .alreadyExists) }
    }

    func testRunNowWritesSentinelAndKickstarts() throws {
        let m = manager()
        try m.install(spec())
        try m.runNow(label: "dev.kouen.job.t-1a2b3c4d")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: m.supportDir.appendingPathComponent("dev.kouen.job.t-1a2b3c4d.runnow").path))
        XCTAssertEqual(recorder.calls.last, ["kickstart", "-k", "gui/501/dev.kouen.job.t-1a2b3c4d"])
    }

    func testRemoveDeletesOwnedFilesAndBootsOut() throws {
        let m = manager()
        try m.install(spec())
        try m.runNow(label: "dev.kouen.job.t-1a2b3c4d")
        try m.remove(label: "dev.kouen.job.t-1a2b3c4d")
        XCTAssertEqual(recorder.calls.last, ["bootout", "gui/501/dev.kouen.job.t-1a2b3c4d"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: m.launchAgentsDir.path), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: m.supportDir.path), [])
    }
}
