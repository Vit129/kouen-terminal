import XCTest
@testable import KouenApp
import KouenCore
import KouenSettings

@MainActor
final class ProjectTrustPromptTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProjectTrustPromptTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeRepo(in tempDir: URL, name: String = "repo", setupScript: String? = "echo setup", archiveScript: String? = nil) throws -> (repoDir: URL, config: ProjectConfig) {
        let repoDir = tempDir.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        let config = ProjectConfig(setupScript: setupScript, archiveScript: archiveScript)
        let data = try JSONEncoder().encode(config)
        try data.write(to: repoDir.appendingPathComponent("kouen.json"))
        return (repoDir, config)
    }

    private func makeIsolatedStore(in tempDir: URL) -> ProjectTrustStore {
        ProjectTrustStore(
            fileURL: tempDir.appendingPathComponent("project-trust.json"),
            lockURL: tempDir.appendingPathComponent("project-trust.json.lock")
        )
    }

    func testApproveRecordsTrustAndReturnsTrue() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let (repoDir, config) = try makeRepo(in: tempDir, setupScript: "npm install", archiveScript: "rm -rf dist")
        let store = makeIsolatedStore(in: tempDir)

        var promptedRepo: String?
        var promptedSetup: String?
        var promptedArchive: String?

        let result = ProjectTrustPrompt.ensureTrustedIfNeeded(
            repoPath: repoDir.path,
            config: config,
            store: store
        ) { canonical, setup, archive in
            promptedRepo = canonical
            promptedSetup = setup
            promptedArchive = archive
            return true
        }

        XCTAssertTrue(result)
        XCTAssertEqual(promptedRepo, ProjectTrustStore.canonicalRepoPath(repoDir.path))
        XCTAssertEqual(promptedSetup, "npm install")
        XCTAssertEqual(promptedArchive, "rm -rf dist")
        XCTAssertTrue(store.isTrusted(repoPath: repoDir.path))
    }

    func testRejectLeavesUntrustedAndReturnsFalse() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let (repoDir, config) = try makeRepo(in: tempDir)
        let store = makeIsolatedStore(in: tempDir)

        var promptCount = 0
        let result = ProjectTrustPrompt.ensureTrustedIfNeeded(
            repoPath: repoDir.path,
            config: config,
            store: store
        ) { _, _, _ in
            promptCount += 1
            return false
        }

        XCTAssertFalse(result)
        XCTAssertEqual(promptCount, 1)
        XCTAssertFalse(store.isTrusted(repoPath: repoDir.path))
    }

    func testAlreadyTrustedSkipsPromptAndReturnsTrue() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let (repoDir, config) = try makeRepo(in: tempDir)
        let store = makeIsolatedStore(in: tempDir)
        try store.trust(repoPath: repoDir.path)

        var promptCount = 0
        let result = ProjectTrustPrompt.ensureTrustedIfNeeded(
            repoPath: repoDir.path,
            config: config,
            store: store
        ) { _, _, _ in
            promptCount += 1
            return false
        }

        XCTAssertTrue(result)
        XCTAssertEqual(promptCount, 0)
    }

    func testWriteFailureReturnsFalseAndLeavesUntrusted() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let (repoDir, config) = try makeRepo(in: tempDir)
        // Point fileURL beneath a regular file so atomicWrite fails.
        let blockingFile = tempDir.appendingPathComponent("not-a-directory")
        try Data("blocker".utf8).write(to: blockingFile)
        let unwritableStore = ProjectTrustStore(
            fileURL: blockingFile.appendingPathComponent("project-trust.json"),
            lockURL: tempDir.appendingPathComponent("project-trust.json.lock")
        )

        let result = ProjectTrustPrompt.ensureTrustedIfNeeded(
            repoPath: repoDir.path,
            config: config,
            store: unwritableStore
        ) { _, _, _ in
            true
        }

        XCTAssertFalse(result, "ensureTrustedIfNeeded must return false when persisting trust fails")
        XCTAssertFalse(unwritableStore.isTrusted(repoPath: repoDir.path))
    }
}
