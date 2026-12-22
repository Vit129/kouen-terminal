import Foundation
import XCTest

/// The GUI must ignore SIGPIPE before it runs: a write to a closed socket or pipe (sleep helper,
/// daemon, LSP stdin) otherwise kills the app with no crash report, as happened on lid close.
/// `main.swift` is top-level code that cannot be called from a test, so this reads the source.
final class SigPipeGuardTests: XCTestCase {
    func testAppIgnoresSIGPIPEBeforeRunning() throws {
        let main = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Apps/Kouen/Sources/KouenApp/main.swift")
        let lines = try String(contentsOf: main, encoding: .utf8)
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let ignore = try XCTUnwrap(lines.firstIndex(of: "ignoreSIGPIPE()"), "main.swift must call ignoreSIGPIPE()")
        let appCreated = try XCTUnwrap(lines.firstIndex { $0.contains("NSApplication.shared") })
        XCTAssertLessThan(ignore, appCreated)
    }
}
