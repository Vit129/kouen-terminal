import XCTest
@testable import KouenMCP
import KouenCore

final class McpHardeningTests: XCTestCase {
    private let initialize = JSONRPCMessage.request(id: .int(1), method: "initialize", params: nil)

    func test_TS_2344_BE_UT_stdioDropsBadFramesAndKeepsReading() throws {
        let buffer = MCPStdioBuffer()
        buffer.append(Data("Content-Length: nope\r\n\r\n".utf8))          // unparsable length
        XCTAssertThrowsError(try buffer.nextMessage())
        buffer.append(Data("Content-Length: 5\r\n\r\n{bad}".utf8))        // valid header, bad JSON
        XCTAssertThrowsError(try buffer.nextMessage())
        buffer.append(Data("Content-Length: 99999999999\r\n\r\n".utf8))   // over the cap
        XCTAssertThrowsError(try buffer.nextMessage())
        let body = try JSONEncoder().encode(initialize)
        var good = Data("Content-Length: \(body.count)\r\n\r\n".utf8)
        good.append(body)
        buffer.append(good)
        XCTAssertEqual(try buffer.nextMessage()?.0, initialize, "a bad frame must not wedge later messages")
    }

    func test_TS_2345_BE_UT_shellTimesOutAndCapsOutput() async {
        let registry = ToolRegistry(policy: { ToolPolicy.load(from: URL(fileURLWithPath: "/nonexistent-policy.json"), environment: [:]) })
        let start = Date()
        let (_, err, _) = await registry.shell("sleep 30", cwd: nil, timeout: 0.5)
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
        XCTAssertTrue(err.contains("timed out"))

        let (out, _, code) = await registry.shell("head -c 6000000 /dev/zero | tr '\\0' a", cwd: nil)
        XCTAssertEqual(code, 0)
        XCTAssertTrue(out.contains("stdout truncated"))
        XCTAssertLessThan(out.utf8.count, ToolRegistry.maxShellOutputBytes + 200)
    }

    func test_TS_2346_BE_UT_readFileRejectsOversizedFile() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        FileManager.default.createFile(atPath: url.path, contents: Data(count: ToolRegistry.maxReadFileBytes + 1))
        let registry = ToolRegistry(
            policy: { ToolPolicy.load(from: URL(fileURLWithPath: "/nonexistent-policy.json"), environment: [:]) },
            workspaceRoots: { [url.deletingLastPathComponent().path] }
        )
        let (result, error) = await registry.callTool(params: .object(["name": .string("readFile"), "arguments": .object(["path": .string(url.path)])]))
        XCTAssertNil(result)
        XCTAssertTrue(error?.message.contains("too large") == true)
    }

    func test_kouenErrorsCommandQuotesHostilePath() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = dir.appendingPathComponent("fake kouen")
        try "#!/bin/sh\nprintf '%s' \"$3\"\n".write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        let marker = dir.appendingPathComponent("pwn")
        let registry = ToolRegistry(policy: { ToolPolicy.load(from: URL(fileURLWithPath: "/nonexistent-policy.json"), environment: [:]) })
        let hostile = [
            "x'; touch '\(marker.path)'; '",
            "a b; touch '\(marker.path)'",
            "$(touch '\(marker.path)')",
            "`touch '\(marker.path)'`",
        ]
        for path in hostile {
            let cmd = ToolRegistry.errorsCommand(binary: fake.path, file: path)
            let (out, _, code) = await registry.shell(cmd, cwd: nil)
            XCTAssertEqual(code, 0)
            XCTAssertEqual(out, path, "path must reach the CLI as one literal argument")
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "injected command ran for \(path)")
        }
    }

    func test_kouenRecentCommandQuotesHostileBinaryPath() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let marker = dir.appendingPathComponent("pwn")
        let hostileBinary = dir.appendingPathComponent("kouen'; touch pwn; '")
        try "#!/bin/sh\nprintf '%s' \"$1\"\n".write(to: hostileBinary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hostileBinary.path)

        let registry = ToolRegistry(policy: { ToolPolicy.load(from: URL(fileURLWithPath: "/nonexistent-policy.json"), environment: [:]) })
        let cmd = ToolRegistry.recentCommand(binary: hostileBinary.path)
        let (out, _, code) = await registry.shell(cmd, cwd: dir.path)
        XCTAssertEqual(code, 0)
        XCTAssertEqual(out, "recent")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "injected command ran for hostile binary path")
    }

    func testReadFileAndListDirectoryRestrictedToWorkspaceRoots() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-root-\(UUID().uuidString)")
        let workspace = base.appendingPathComponent("workspace", isDirectory: true)
        let sibling = base.appendingPathComponent("workspace-evil", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let insideFile = workspace.appendingPathComponent("hello.txt")
        let outsideFile = sibling.appendingPathComponent("secret.txt")
        let symlinkEscape = workspace.appendingPathComponent("escape.txt")
        try "hello".write(to: insideFile, atomically: true, encoding: .utf8)
        try "secret".write(to: outsideFile, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: symlinkEscape, withDestinationURL: outsideFile)

        let registry = ToolRegistry(
            policy: { ToolPolicy.load(from: URL(fileURLWithPath: "/nonexistent-policy.json"), environment: [:]) },
            workspaceRoots: { [workspace.path] }
        )

        // Inside workspace succeeds
        let (readOK, readOKErr) = await registry.callTool(params: .object([
            "name": .string("readFile"), "arguments": .object(["path": .string(insideFile.path)]),
        ]))
        XCTAssertNil(readOKErr)
        XCTAssertNotNil(readOK)

        let (listOK, listOKErr) = await registry.callTool(params: .object([
            "name": .string("listDirectory"), "arguments": .object(["path": .string(workspace.path)]),
        ]))
        XCTAssertNil(listOKErr)
        XCTAssertNotNil(listOK)

        // Outside workspace (sibling prefix, .. traversal, symlink escape) must be refused
        for badPath in [outsideFile.path, workspace.appendingPathComponent("../workspace-evil/secret.txt").path, symlinkEscape.path] {
            let (res, err) = await registry.callTool(params: .object([
                "name": .string("readFile"), "arguments": .object(["path": .string(badPath)]),
            ]))
            XCTAssertNil(res, "readFile must refuse \(badPath)")
            XCTAssertTrue(err?.message.contains("outside") == true, "Expected outside-root error for \(badPath)")
        }

        for badDir in [sibling.path, workspace.appendingPathComponent("..").path] {
            let (res, err) = await registry.callTool(params: .object([
                "name": .string("listDirectory"), "arguments": .object(["path": .string(badDir)]),
            ]))
            XCTAssertNil(res, "listDirectory must refuse \(badDir)")
            XCTAssertTrue(err?.message.contains("outside") == true, "Expected outside-root error for \(badDir)")
        }
    }

    func testReadFileAndListDirectoryResolveRelativePathsAgainstActiveCWD() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-rel-root-\(UUID().uuidString)")
        let workspace = base.appendingPathComponent("workspace", isDirectory: true)
        let sub = workspace.appendingPathComponent("sub", isDirectory: true)
        let sibling = base.appendingPathComponent("workspace-evil", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let insideFile = sub.appendingPathComponent("hello.txt")
        let outsideFile = sibling.appendingPathComponent("secret.txt")
        try "hello".write(to: insideFile, atomically: true, encoding: .utf8)
        try "secret".write(to: outsideFile, atomically: true, encoding: .utf8)

        let registry = ToolRegistry(
            policy: { ToolPolicy.load(from: URL(fileURLWithPath: "/nonexistent-policy.json"), environment: [:]) },
            workspaceRoots: { [workspace.path] },
            activeCWD: { workspace.path }
        )

        let (readOK, readErr) = await registry.callTool(params: .object([
            "name": .string("readFile"), "arguments": .object(["path": .string("sub/hello.txt")]),
        ]))
        XCTAssertNil(readErr)
        XCTAssertNotNil(readOK)

        let (listOK, listErr) = await registry.callTool(params: .object([
            "name": .string("listDirectory"), "arguments": .object(["path": .string(".")]),
        ]))
        XCTAssertNil(listErr)
        XCTAssertNotNil(listOK)

        let (badRead, badReadErr) = await registry.callTool(params: .object([
            "name": .string("readFile"), "arguments": .object(["path": .string("../workspace-evil/secret.txt")]),
        ]))
        XCTAssertNil(badRead)
        XCTAssertTrue(badReadErr?.message.contains("outside") == true)

        let (badList, badListErr) = await registry.callTool(params: .object([
            "name": .string("listDirectory"), "arguments": .object(["path": .string("../workspace-evil")]),
        ]))
        XCTAssertNil(badList)
        XCTAssertTrue(badListErr?.message.contains("outside") == true)
    }

    func testKouenGrepRestrictedToWorkspaceRoots() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-grep-root-\(UUID().uuidString)")
        let workspace = base.appendingPathComponent("workspace", isDirectory: true)
        let sub = workspace.appendingPathComponent("sub", isDirectory: true)
        let sibling = base.appendingPathComponent("workspace-evil", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let insideFile = sub.appendingPathComponent("hello.txt")
        let outsideFile = sibling.appendingPathComponent("secret.txt")
        let symlinkEscape = workspace.appendingPathComponent("escape.txt")
        try "needle inside".write(to: insideFile, atomically: true, encoding: .utf8)
        try "needle secret".write(to: outsideFile, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: symlinkEscape, withDestinationURL: outsideFile)

        let registry = ToolRegistry(
            policy: { ToolPolicy.load(from: URL(fileURLWithPath: "/nonexistent-policy.json"), environment: [:]) },
            workspaceRoots: { [workspace.path] },
            activeCWD: { workspace.path }
        )

        // Relative path inside workspace succeeds
        let (relOK, relErr) = await registry.callTool(params: .object([
            "name": .string("kouenGrep"),
            "arguments": .object(["query": .string("needle"), "path": .string("sub")]),
        ]))
        XCTAssertNil(relErr)
        XCTAssertNotNil(relOK)

        // Default path (".") inside workspace succeeds
        let (dotOK, dotErr) = await registry.callTool(params: .object([
            "name": .string("kouenGrep"),
            "arguments": .object(["query": .string("needle")]),
        ]))
        XCTAssertNil(dotErr)
        XCTAssertNotNil(dotOK)

        // Outside workspace (absolute, relative .. traversal, symlink escape) must fail with -32000
        for badPath in [outsideFile.path, sibling.path, "../workspace-evil/secret.txt", "../workspace-evil", "escape.txt"] {
            let (res, err) = await registry.callTool(params: .object([
                "name": .string("kouenGrep"),
                "arguments": .object(["query": .string("needle"), "path": .string(badPath)]),
            ]))
            XCTAssertNil(res, "kouenGrep must refuse \(badPath)")
            XCTAssertEqual(err?.code, -32000, "Expected -32000 for \(badPath)")
            XCTAssertTrue(err?.message.contains("outside") == true, "Expected outside-root error for \(badPath)")
        }
    }
}
