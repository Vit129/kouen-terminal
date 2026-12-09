import Foundation
import XCTest
@testable import KouenCLI
import KouenCore
import KouenSettings

final class ProjectCommandTests: XCTestCase {
    private func withTemporaryKouenHome(_ body: (URL) throws -> Void) throws {
        let previousHome = getenv("KOUEN_HOME").map { String(cString: $0) }
        let root = URL(fileURLWithPath: "/tmp/kouen-cli-project-\(UUID().uuidString.prefix(8))", isDirectory: true)
        setenv("KOUEN_HOME", root.path, 1)
        defer {
            if let previousHome {
                setenv("KOUEN_HOME", previousHome, 1)
            } else {
                unsetenv("KOUEN_HOME")
            }
            try? FileManager.default.removeItem(at: root)
        }
        try body(root)
    }

    private func captureStdout(_ body: () throws -> Int32) throws -> (exitCode: Int32, stdout: String) {
        fflush(stdout)
        let pipe = Pipe()
        let savedStdout = dup(STDOUT_FILENO)
        dup2(pipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)

        let exitCode: Int32
        do {
            exitCode = try body()
        } catch {
            fflush(stdout)
            dup2(savedStdout, STDOUT_FILENO)
            close(savedStdout)
            try? pipe.fileHandleForWriting.close()
            throw error
        }

        fflush(stdout)
        dup2(savedStdout, STDOUT_FILENO)
        close(savedStdout)
        try? pipe.fileHandleForWriting.close()

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(data: data, encoding: .utf8) ?? ""
        return (exitCode, output)
    }

    private func makeRepoWithConfig(in root: URL, name: String = "repo") throws -> URL {
        let repo = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(ProjectConfig(setupScript: "echo setup"))
        try data.write(to: repo.appendingPathComponent("kouen.json"))
        return repo
    }

    func testProjectListEmptyPlainAndJSON() throws {
        try withTemporaryKouenHome { _ in
            let plain = try captureStdout {
                try KouenCLI.handleProject(["project", "list"])
            }
            XCTAssertEqual(plain.exitCode, 0)
            XCTAssertTrue(plain.stdout.contains("No trusted repositories"))

            let json = try captureStdout {
                try KouenCLI.handleProject(["project", "list", "--json"])
            }
            XCTAssertEqual(json.exitCode, 0)
            let decoded = try JSONSerialization.jsonObject(with: Data(json.stdout.utf8)) as? [Any]
            XCTAssertEqual(decoded?.count, 0)
        }
    }

    func testProjectTrustListAndUntrustPlainAndJSON() throws {
        try withTemporaryKouenHome { root in
            let repo = try makeRepoWithConfig(in: root)
            let canonical = ProjectTrustStore.canonicalRepoPath(repo.path)

            let trustRes = try captureStdout {
                try KouenCLI.handleProject(["project", "trust", repo.path, "--json"])
            }
            XCTAssertEqual(trustRes.exitCode, 0)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let entry = try decoder.decode(TrustedProjectEntry.self, from: Data(trustRes.stdout.utf8))
            XCTAssertEqual(entry.repoPath, canonical)
            XCTAssertEqual(entry.sha256, ProjectTrustStore.configSHA256(forRepoPath: repo.path))

            let listPlain = try captureStdout {
                try KouenCLI.handleProject(["project", "list"])
            }
            XCTAssertEqual(listPlain.exitCode, 0)
            XCTAssertTrue(listPlain.stdout.contains("\(canonical)\t\(entry.sha256)"))

            let listJSON = try captureStdout {
                try KouenCLI.handleProject(["project", "list", "--json"])
            }
            XCTAssertEqual(listJSON.exitCode, 0)
            let entries = try decoder.decode([TrustedProjectEntry].self, from: Data(listJSON.stdout.utf8))
            XCTAssertEqual(entries, [entry])

            let untrustJSON = try captureStdout {
                try KouenCLI.handleProject(["project", "untrust", repo.path, "--json"])
            }
            XCTAssertEqual(untrustJSON.exitCode, 0)
            let untrustMap = try JSONSerialization.jsonObject(with: Data(untrustJSON.stdout.utf8)) as? [String: String]
            XCTAssertEqual(untrustMap?["repoPath"], canonical)
            XCTAssertEqual(untrustMap?["removed"], "true")

            let untrustAgain = try captureStdout {
                try KouenCLI.handleProject(["project", "untrust", repo.path])
            }
            XCTAssertEqual(untrustAgain.exitCode, 0)
            XCTAssertTrue(untrustAgain.stdout.contains("Not trusted: \(canonical)"))
        }
    }

    func testProjectTrustMissingConfigReturnsExitCode1() throws {
        try withTemporaryKouenHome { root in
            let emptyRepo = root.appendingPathComponent("empty-repo", isDirectory: true)
            try FileManager.default.createDirectory(at: emptyRepo, withIntermediateDirectories: true)

            let res = try captureStdout {
                try KouenCLI.handleProject(["project", "trust", emptyRepo.path])
            }
            XCTAssertEqual(res.exitCode, 1)
        }
    }

    func testProjectUnknownSubcommandReturnsExitCode64() throws {
        try withTemporaryKouenHome { _ in
            let res = try captureStdout {
                try KouenCLI.handleProject(["project", "bogus"])
            }
            XCTAssertEqual(res.exitCode, 64)
        }
    }
}
