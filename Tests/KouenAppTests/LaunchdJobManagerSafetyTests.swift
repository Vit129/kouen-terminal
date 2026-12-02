import CryptoKit
import Foundation
import KouenCore
import KouenIPC
import XCTest
@testable import KouenApp

/// Every non-Kouen plist must survive every manager call byte-identical, with zero launchctl calls.
final class LaunchdJobManagerSafetyTests: XCTestCase {
    var root: URL!
    var agents: URL!
    let recorder = LaunchctlRecorder()

    static let decoys = [
        "com.apple.decoy", "com.example.user-job", "com.vit129.kouen.daemon", "dev.kouen.joblike",
    ]

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("launchd-safety-\(UUID().uuidString)")
        agents = root.appendingPathComponent("agents")
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        for label in Self.decoys { try writePlist(label: label, name: label) }
        try writePlist(label: "dev.kouen.job.real", name: "dev.kouen.job.real")
        // Inner Label disagrees with the file name.
        try writePlist(label: "com.example.user-job", name: "dev.kouen.job.liar")
        try FileManager.default.createSymbolicLink(
            at: agents.appendingPathComponent("dev.kouen.job.link.plist"),
            withDestinationURL: agents.appendingPathComponent("com.example.user-job.plist"))
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func writePlist(label: String, name: String) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: ["Label": label], format: .xml, options: 0)
        try data.write(to: agents.appendingPathComponent("\(name).plist"))
    }

    private func manager() -> LaunchdJobManager {
        let rec = recorder
        return LaunchdJobManager(launchAgentsDir: agents, supportDir: root.appendingPathComponent("support"),
                                 logDir: root.appendingPathComponent("logs"), uid: 501, run: { rec.record($0) })
    }

    private func snapshot() throws -> [String: String] {
        var out: [String: String] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: agents.path) {
            let url = agents.appendingPathComponent(name)
            let isLink = (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true
            if isLink {
                out[name] = "link:" + ((try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) ?? "")
            } else {
                out[name] = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
            }
        }
        return out
    }

    func testRemoveOfNonOwnedThrowsWithoutSideEffects() throws {
        let before = try snapshot()
        let bad = [
            "com.apple.decoy", "com.example.user-job", "com.vit129.kouen.daemon", "dev.kouen.joblike",
            "../com.example.user-job", "dev.kouen.job.a/../../x", "", "dev.kouen.job.liar", "dev.kouen.job.link",
        ]
        for label in bad {
            XCTAssertThrowsError(try manager().remove(label: label), label) {
                XCTAssertEqual($0 as? LaunchdJobError, .notOwned, label)
            }
        }
        XCTAssertEqual(recorder.calls.count, 0)
        XCTAssertEqual(try snapshot(), before)
    }

    func testRemoveRealDeletesOnlyItsOwnFiles() throws {
        var expected = try snapshot()
        expected.removeValue(forKey: "dev.kouen.job.real.plist")
        try manager().remove(label: "dev.kouen.job.real")
        XCTAssertEqual(recorder.calls, [["bootout", "gui/501/dev.kouen.job.real"]])
        XCTAssertEqual(try snapshot(), expected)
    }

    func testRunNowAndInstallRejectNonOwnedLabels() throws {
        let before = try snapshot()
        for label in ["com.apple.decoy", "dev.kouen.joblike", "../x", ""] {
            XCTAssertThrowsError(try manager().runNow(label: label), label)
            let spec = LaunchdJobSpec(label: label, repoPath: "/tmp", agent: .claudeCode, prompt: "p",
                                      schedule: .manual, path: "/bin")
            XCTAssertThrowsError(try manager().install(spec), label)
        }
        XCTAssertEqual(recorder.calls.count, 0)
        XCTAssertEqual(try snapshot(), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("support").path))
    }

    func testIsOwnedRejectsDecoysLiarAndSymlink() {
        for name in Self.decoys + ["dev.kouen.job.liar", "dev.kouen.job.link"] {
            XCTAssertFalse(manager().isOwned(plistPath: agents.appendingPathComponent("\(name).plist").path), name)
        }
        XCTAssertTrue(manager().isOwned(plistPath: agents.appendingPathComponent("dev.kouen.job.real.plist").path))
    }
}
