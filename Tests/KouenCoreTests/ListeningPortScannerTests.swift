import XCTest
@testable import KouenCore

final class ListeningPortScannerTests: XCTestCase {
    func testParsesIPv4AndIPv6ListenAddressesGroupedByPID() {
        let text = """
        p111
        n*:3000
        p222
        n127.0.0.1:8080
        n[::1]:9229
        """
        let result = ListeningPortScanner.parseFieldOutput(text)
        XCTAssertEqual(result[111], [3000])
        XCTAssertEqual(Set(result[222] ?? []), Set([8080, 9229]))
    }

    func testEmptyOutputYieldsNoPorts() {
        XCTAssertTrue(ListeningPortScanner.parseFieldOutput("").isEmpty)
    }

    func testIgnoresLinesBeforeAnyPIDTag() {
        // Malformed/unexpected lsof output shouldn't crash or attribute ports to PID 0.
        let text = "n*:3000\np111\nn*:4000"
        let result = ListeningPortScanner.parseFieldOutput(text)
        XCTAssertEqual(result, [111: [4000]])
    }

    func testAnAgentsOwnPortIsNotAServer() {
        let result = ListeningPortScanner.ports(
            surfacePIDs: ["agentOnly": [1, 10], "agentWithServer": [2, 20, 21], "shell": [3, 30]],
            portsByPID: [10: [55167], 20: [55169], 21: [5173], 30: [3000]],
            agentPIDs: [10, 20]
        )
        XCTAssertEqual(result, ["agentWithServer": [5173], "shell": [3000]])
    }

    /// A real process whose file is named like an agent, beside one that is not.
    func testAgentProcessesAreFoundByTheirExecutable() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let agent = folder.appendingPathComponent("claude")
        try FileManager.default.createSymbolicLink(at: agent, withDestinationURL: URL(fileURLWithPath: "/bin/sleep"))
        let processes = try [agent, URL(fileURLWithPath: "/bin/sleep")].map { url in
            let process = Process()
            process.executableURL = url
            process.arguments = ["20"]
            try process.run()
            return process
        }
        defer { processes.forEach { $0.terminate() } }
        XCTAssertEqual(AgentDetector.agentPIDs(among: processes.map(\.processIdentifier)), [processes[0].processIdentifier])
    }

    func testScanEmptyRootsReturnsEmpty() {
        XCTAssertTrue(ListeningPortScanner.scan(roots: [:]).isEmpty)
    }
}
