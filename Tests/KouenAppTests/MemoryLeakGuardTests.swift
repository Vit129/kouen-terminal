import Foundation
import XCTest

/// Regression guards for memory-leak fixes ported from
/// `Tests/robot/memory_leak_guards.robot` and `Tests/robot/helpers/check_retire_coverage.py`.
/// - Leak A: SessionCoordinator's per-surface AI controller dicts must be retired on close.
/// - Leak B: Browser pane network-capture JS array must be bounded.
/// - Leak C: Every `private var [String: T]` in SessionCoordinator must have `.removeValue` in `onRetire`.
/// - Leak D: Every `private var [String: T]` in NotificationCoordinator must be swept via `.filter`.
final class MemoryLeakGuardTests: XCTestCase {
    private enum CleanupMode {
        case retire
        case filter
    }

    private struct CheckFailure: Error {
        let message: String
    }

    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func readRepoFile(_ relativePath: String) throws -> String {
        let url = Self.repoRoot.appendingPathComponent(relativePath)
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func checkRetireCoverage(source: String, mode: CleanupMode) throws {
        let regex = try NSRegularExpression(pattern: #"private var (\w+):\s*\[String:\s*\w[\w<>]*\]"#)
        let fullRange = NSRange(source.startIndex..<source.endIndex, in: source)
        let dicts: [String] = regex.matches(in: source, range: fullRange).compactMap { match in
            guard let nameRange = Range(match.range(at: 1), in: source) else { return nil }
            return String(source[nameRange])
        }

        if dicts.isEmpty {
            return
        }

        let missing: [String]
        let label: String

        switch mode {
        case .retire:
            guard let retireRange = source.range(of: "onRetire = {") else {
                throw CheckFailure(message: "ERROR: onRetire closure not found")
            }

            var depth = 0
            var retireBody = ""
            var index = retireRange.lowerBound
            while index < source.endIndex {
                let ch = source[index]
                if ch == "{" {
                    depth += 1
                } else if ch == "}" {
                    depth -= 1
                    if depth == 0 {
                        retireBody = String(source[retireRange.lowerBound...index])
                        break
                    }
                }
                index = source.index(after: index)
            }

            missing = dicts.filter { !retireBody.contains("\($0).removeValue") }
            label = "onRetire cleanup"

        case .filter:
            let srcNoSpace = source.replacingOccurrences(of: #"\s+"#, with: "", options: .regularExpression)
            missing = dicts.filter { !srcNoSpace.contains("\($0)=\($0).filter") }
            label = "snapshot-sweep filter cleanup"
        }

        if !missing.isEmpty {
            let hint: String
            switch mode {
            case .retire:
                hint = "Add  self?.\(missing[0]).removeValue(forKey: surfaceID.uuidString)  inside onRetire"
            case .filter:
                hint = "Add  \(missing[0]) = \(missing[0]).filter { live.contains($0.key) }  in the snapshot-sync sweep"
            }
            throw CheckFailure(message: "MISSING \(label) for: \(missing.joined(separator: ", "))\n\(hint)")
        }
    }

    func testLeakARetiringAHostDropsItsAIControllers() throws {
        let registry = try readRepoFile("Apps/Kouen/Sources/KouenApp/Services/TerminalPaneRegistry.swift")
        XCTAssertTrue(
            registry.contains("onRetire"),
            "TerminalPaneRegistry must expose an onRetire hook fired from retire()"
        )
    }

    func testLeakBBrowserNetworkCaptureIsBounded() throws {
        let content = try readRepoFile("Apps/Kouen/Sources/KouenApp/UI/Chrome/BrowserPaneView.swift")
        XCTAssertTrue(
            content.contains("__cap()"),
            "Network capture pushes must call __cap() to trim the ring"
        )
        XCTAssertFalse(
            content.contains("window.__kouenNetwork.length + 1"),
            "Use a monotonic seq for ids, not array length (collides after trim)"
        )
    }

    func testLeakCEveryPerSurfaceDictInCoordinatorHasRetireCleanup() throws {
        let coordinator = try readRepoFile("Apps/Kouen/Sources/KouenApp/Services/SessionCoordinator.swift")
        do {
            try checkRetireCoverage(source: coordinator, mode: .retire)
        } catch let failure as CheckFailure {
            XCTFail("Missing onRetire cleanup — \(failure.message)")
        }
    }

    func testLeakDEveryPerSurfaceDictInNotificationCoordinatorIsSnapshotSwept() throws {
        let notificationCoordinator = try readRepoFile("Apps/Kouen/Sources/KouenApp/Services/NotificationCoordinator.swift")
        do {
            try checkRetireCoverage(source: notificationCoordinator, mode: .filter)
        } catch let failure as CheckFailure {
            XCTFail("Missing snapshot-sweep cleanup — \(failure.message)")
        }
    }
}
