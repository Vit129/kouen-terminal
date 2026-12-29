import XCTest
@testable import KouenCore
@testable import KouenDaemonCore

final class WindowSizeLatestTests: XCTestCase {
    private var root: URL!
    private var previousHome: String?
    private var server: DaemonServer!

    override func setUpWithError() throws {
        previousHome = getenv("KOUEN_HOME").map { String(cString: $0) }
        root = URL(fileURLWithPath: "/tmp/wsl-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        setenv("KOUEN_HOME", root.path, 1)
        try KouenPaths.ensureDirectories()
        var settings = KouenSettings.load()
        settings.defaultShell = "/bin/sh"
        try settings.save()
        server = DaemonServer()
        try server.start()
    }

    override func tearDownWithError() throws {
        server?.stop()
        server = nil
        if let previousHome { setenv("KOUEN_HOME", previousHome, 1) } else { unsetenv("KOUEN_HOME") }
        try? FileManager.default.removeItem(at: root)
    }

    private func queryPTYSize(
        _ client: DaemonClient,
        surfaceID: String,
        output: OutputAccumulator
    ) throws -> (rows: Int, cols: Int)? {
        let nonce = "WSL\(UUID().uuidString.prefix(8))"
        let cmd = "echo \(nonce); stty size\n"
        _ = try client.request(.send(surfaceID: surfaceID, text: cmd, origin: .human), timeout: 3)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            let text = output.snapshot
            if let range = text.range(of: "\(nonce)\r\n") ?? text.range(of: "\(nonce)\n") {
                let tail = text[range.upperBound...]
                for line in tail.split(omittingEmptySubsequences: true, whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }) {
                    let parts = line.trimmingCharacters(in: .whitespaces).split(separator: " ")
                    if parts.count == 2, let r = Int(parts[0]), let c = Int(parts[1]), r > 0, c > 0 {
                        return (r, c)
                    }
                }
            }
            usleep(20_000)
        }
        return nil
    }

    func testWindowSizeLatestUsesMostRecentResizerAndHandlesDisconnect() throws {
        let client = DaemonClient()
        var ready = false
        for _ in 0..<50 where !ready {
            if case .pong = (try? client.request(.ping, timeout: 0.4)) { ready = true } else { usleep(100_000) }
        }
        XCTAssertTrue(ready)

        guard case .ok = try client.request(.setOption(scope: "global", target: nil, key: "window-size", rawValue: "latest")),
              case let .surfaces(surfaces) = try client.request(.listSurfaces),
              let sid = surfaces.first?.surfaceID
        else { return XCTFail("setup failed") }

        let output = OutputAccumulator()
        let subA = try client.subscribeSurfaceOutput(surfaceID: sid) { data, _ in
            _ = output.appendAndContains(String(decoding: data, as: UTF8.self), marker: "")
        }
        let subB = try client.subscribeSurfaceOutput(surfaceID: sid) { _, _ in }
        let subC = try client.subscribeSurfaceOutput(surfaceID: sid) { _, _ in }
        defer { subA.cancel(); subB.cancel(); subC.cancel() }
        usleep(150_000)

        // Resize in order A -> B -> C; C must win.
        subA.resize(sid, rows: 30, cols: 100)
        usleep(40_000)
        subB.resize(sid, rows: 40, cols: 120)
        usleep(40_000)
        subC.resize(sid, rows: 50, cols: 160)
        usleep(150_000)
        var size = try queryPTYSize(client, surfaceID: sid, output: output)
        XCTAssertEqual(size?.rows, 50, "C resized last and must win (rows)")
        XCTAssertEqual(size?.cols, 160, "C resized last and must win (cols)")

        // Now A resizes last; A must win over B and C.
        subA.resize(sid, rows: 25, cols: 90)
        usleep(150_000)
        size = try queryPTYSize(client, surfaceID: sid, output: output)
        XCTAssertEqual(size?.rows, 25, "A resized last and must win (rows)")
        XCTAssertEqual(size?.cols, 90, "A resized last and must win (cols)")

        // Now B resizes last; B must win.
        subB.resize(sid, rows: 35, cols: 110)
        usleep(150_000)
        size = try queryPTYSize(client, surfaceID: sid, output: output)
        XCTAssertEqual(size?.rows, 35, "B resized last and must win (rows)")
        XCTAssertEqual(size?.cols, 110, "B resized last and must win (cols)")

        // Disconnect B (the latest resizer); must fall back to A (seq before B), not C.
        subB.cancel()
        usleep(200_000)
        size = try queryPTYSize(client, surfaceID: sid, output: output)
        XCTAssertEqual(size?.rows, 25, "After B disconnects, A (next most recent) must win (rows)")
        XCTAssertEqual(size?.cols, 90, "After B disconnects, A (next most recent) must win (cols)")
    }
}
