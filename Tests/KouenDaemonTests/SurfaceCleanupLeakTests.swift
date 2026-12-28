import Foundation
import XCTest
@testable import KouenCore
@testable import KouenDaemonCore
@testable import KouenIPC

final class SurfaceCleanupLeakTests: XCTestCase {
    private var root: URL!
    private var previousHome: String?

    override func setUpWithError() throws {
        previousHome = getenv("KOUEN_HOME").map { String(cString: $0) }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kouen-cleanup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        root = dir
        setenv("KOUEN_HOME", dir.path, 1)
        try KouenPaths.ensureDirectories()
    }

    override func tearDownWithError() throws {
        if let previousHome { setenv("KOUEN_HOME", previousHome, 1) } else { unsetenv("KOUEN_HOME") }
        try? FileManager.default.removeItem(at: root)
    }

    func testCloseSessionRemovesSurfaceCommandEntry() throws {
        let registry = SurfaceRegistry()
        guard case let .snapshot(initial) = registry.handle(.getSnapshot),
              let ws = initial.workspaces.first else {
            return XCTFail("Expected initial workspace")
        }
        guard case let .sessionID(sessionID) = registry.handle(.newSession(workspaceID: ws.id, cwd: root.path, name: "leak-check", shell: nil)) else {
            return XCTFail("Expected .sessionID")
        }
        guard case let .snapshot(afterCreate) = registry.handle(.getSnapshot),
              let session = afterCreate.workspaces.flatMap(\.sessions).first(where: { $0.id == sessionID }),
              let surfaceID = session.tabs.first?.rootPane.allSurfaceIDs().first?.uuidString else {
            return XCTFail("Expected spawned surface")
        }

        registry.setSurfaceCommandForTesting("swift build", surfaceID: surfaceID)
        XCTAssertTrue(registry.hasSurfaceCommandForTesting(surfaceID))

        guard case .ok = registry.handle(.closeSession(sessionID: sessionID)) else {
            return XCTFail("Expected closeSession to succeed")
        }
        XCTAssertFalse(registry.hasSurfaceCommandForTesting(surfaceID), "closeSurfaces must drop surfaceCommands for closed surfaces")
    }
}
