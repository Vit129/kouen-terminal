import XCTest
@testable import KouenCore
@testable import KouenDaemonCore

/// Mirrors `DaemonOffLockWorktreeTests` for the two remaining `closeTab`/`closeSession` callers
/// that bypassed `handleOffLock`: natural shell exit with `remain-on-exit off` and hook-driven
/// `DaemonCommandExecutor` commands.
final class DaemonOffLockCloseTests: XCTestCase {
    private var root: URL!
    private var repoPath: String!
    private var previousHome: String?
    private var server: DaemonServer!

    override func setUpWithError() throws {
        previousHome = getenv("KOUEN_HOME").map { String(cString: $0) }
        root = URL(fileURLWithPath: "/tmp/do3-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        setenv("KOUEN_HOME", root.path, 1)
        try KouenPaths.ensureDirectories()
        repoPath = root.appendingPathComponent("repo").path
        try FileManager.default.createDirectory(atPath: repoPath, withIntermediateDirectories: true)
        shell("git init && git config user.name 'Kouen Tests' && git config user.email kouen-tests@example.invalid && git commit --allow-empty -m init", in: repoPath)
    }

    override func tearDownWithError() throws {
        server?.stop()
        server = nil
        if let previousHome { setenv("KOUEN_HOME", previousHome, 1) } else { unsetenv("KOUEN_HOME") }
        try? FileManager.default.removeItem(at: root)
    }

    func test_naturalShellExitWithRemainOnExitOffDoesNotBlockOtherRequests() throws {
        try skipUnlessLiveDaemonTests()
        server = DaemonServer()
        try server.start()
        let client = DaemonClient()
        var ready = false
        for _ in 0 ..< 50 where !ready {
            if case .pong = (try? client.request(.ping, timeout: 0.4)) { ready = true } else { usleep(100_000) }
        }
        XCTAssertTrue(ready)

        let wtPath = try XCTUnwrap(WorktreeManager().create(repoPath: repoPath, sessionID: "exit1", branch: "slow-exit"))
        let started = root.appendingPathComponent("exit-started").path
        try #"{"archiveScript": "touch \#(started); sleep 3"}"#.write(toFile: wtPath + "/kouen.json", atomically: true, encoding: .utf8)
        shell("git add kouen.json && git commit -m cfg", in: wtPath)
        try ProjectTrustStore.shared.trust(repoPath: repoPath, configDirectory: wtPath)

        guard case .ok = try client.request(.setOption(scope: "global", target: nil, key: "remain-on-exit", rawValue: "off"), timeout: 2),
              case let .snapshot(snap) = try client.request(.getSnapshot, timeout: 2),
              let wsID = snap.workspaces.first?.id,
              case let .sessionID(wtSession) = try client.request(.newSession(
                  workspaceID: wsID, cwd: wtPath, name: "wt", worktreePath: wtPath, parentRepoPath: repoPath), timeout: 5),
              case let .sessionID(plainSession) = try client.request(.newSession(workspaceID: wsID, cwd: "/tmp", name: "plain"), timeout: 5),
              case let .snapshot(after) = try client.request(.getSnapshot, timeout: 2),
              let wtSurface = after.workspaces.flatMap(\.sessions).first(where: { $0.id == wtSession })?
                  .tabs.first?.rootPane.allSurfaceIDs().first?.uuidString,
              let plainSurface = after.workspaces.flatMap(\.sessions).first(where: { $0.id == plainSession })?
                  .tabs.first?.rootPane.allSurfaceIDs().first?.uuidString
        else { return XCTFail("setup failed") }

        // Exit the single shell in the worktree tab naturally so `removeSurfaceIfCurrent` closes it.
        _ = try client.request(.send(surfaceID: wtSurface, text: "exit\n", origin: .human), timeout: 5)

        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: started), Date() < deadline { usleep(10_000) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: started), "archive script never started")

        let t0 = Date()
        let reply = try client.request(.send(surfaceID: plainSurface, text: "", origin: .human), timeout: 5)
        let elapsed = Date().timeIntervalSince(t0)
        XCTAssertLessThan(elapsed, 0.2, "send waited \(elapsed)s behind remain-on-exit archive script; reply \(reply)")

        let removedDeadline = Date().addingTimeInterval(10)
        while FileManager.default.fileExists(atPath: wtPath), Date() < removedDeadline { usleep(50_000) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: wtPath), "worktree should still be removed after archive script")
    }

    func test_commandExecutorKillWindowDoesNotBlockRegistryLock() throws {
        try skipUnlessLiveDaemonTests()
        let registry = SurfaceRegistry()
        defer { registry.stopMonitoring() }
        let executor = DaemonCommandExecutor(registry: registry)

        let wtPath = try XCTUnwrap(WorktreeManager().create(repoPath: repoPath, sessionID: "hook1", branch: "slow-hook"))
        let started = root.appendingPathComponent("hook-started").path
        try #"{"archiveScript": "touch \#(started); sleep 3"}"#.write(toFile: wtPath + "/kouen.json", atomically: true, encoding: .utf8)
        shell("git add kouen.json && git commit -m cfg", in: wtPath)
        try ProjectTrustStore.shared.trust(repoPath: repoPath, configDirectory: wtPath)

        guard case let .snapshot(snap) = registry.handle(.getSnapshot),
              let wsID = snap.workspaces.first?.id,
              case let .sessionID(wtSession) = registry.handle(.newSession(
                  workspaceID: wsID, cwd: wtPath, name: "wt", worktreePath: wtPath, parentRepoPath: repoPath)),
              case .ok = registry.handle(.selectSession(workspaceID: wsID, sessionID: wtSession)),
              case let .snapshot(after) = registry.handle(.getSnapshot),
              let wtSurface = after.workspaces.flatMap(\.sessions).first(where: { $0.id == wtSession })?
                  .tabs.first?.rootPane.allSurfaceIDs().first?.uuidString
        else { return XCTFail("setup failed") }

        let context = registry.buildFormatContext(surfaceKey: wtSurface)
        let executed = expectation(description: "kill-window finished")
        DispatchQueue.global().async {
            executor.execute(.killWindow, context: context)
            executed.fulfill()
        }

        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: started), Date() < deadline { usleep(10_000) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: started), "archive script never started")

        let t0 = Date()
        let reply = registry.handle(.ping)
        let elapsed = Date().timeIntervalSince(t0)
        XCTAssertLessThan(elapsed, 0.2, "registry.handle(.ping) waited \(elapsed)s behind hook kill-window archive script; reply \(reply)")

        wait(for: [executed], timeout: 10)
        let removedDeadline = Date().addingTimeInterval(10)
        while FileManager.default.fileExists(atPath: wtPath), Date() < removedDeadline { usleep(50_000) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: wtPath), "worktree should still be removed after archive script")
    }

    private func shell(_ command: String, in dir: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.currentDirectoryURL = URL(fileURLWithPath: dir)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }
}
