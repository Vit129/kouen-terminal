import XCTest
@testable import KouenApp

final class FileTreeShellCommandTests: XCTestCase {
    func testCDCommandQuotesSpacesAndMetacharacters() {
        XCTAssertEqual(FileTreeShellCommand.cdCommand(path: "/tmp/plain"), "cd -- /tmp/plain")
        XCTAssertEqual(FileTreeShellCommand.cdCommand(path: "/tmp/untitled folder"), "cd -- '/tmp/untitled folder'")
        XCTAssertEqual(FileTreeShellCommand.cdCommand(path: "/tmp/a;id"), "cd -- '/tmp/a;id'")
        XCTAssertEqual(FileTreeShellCommand.cdCommand(path: "/tmp/it's here"), "cd -- '/tmp/it'\\''s here'")
        XCTAssertEqual(FileTreeShellCommand.cdCommand(path: "/tmp/$(whoami)"), "cd -- '/tmp/$(whoami)'")
    }

    func testOpenCommandQuotesSpacesAndMetacharacters() {
        XCTAssertEqual(FileTreeShellCommand.openCommand(action: "vi", path: "/tmp/my file.txt"), "vi -- '/tmp/my file.txt'\r")
        XCTAssertEqual(FileTreeShellCommand.openCommand(action: "cat", path: "/tmp/a;id"), "cat -- '/tmp/a;id'\r")
        XCTAssertEqual(FileTreeShellCommand.openCommand(action: "open", path: "/tmp/foo bar.pdf"), "open '/tmp/foo bar.pdf'\r")
        XCTAssertEqual(FileTreeShellCommand.openCommand(action: "terminalOnly", path: "/tmp/a'b"), "open '/tmp/a'\\''b'\r")
        XCTAssertEqual(FileTreeShellCommand.openCommand(action: "vi", path: "/tmp/plain.swift"), "vi -- /tmp/plain.swift\r")
    }

    func testControlCharactersAndNewlinesAreRefused() {
        let badPaths = [
            "/tmp/line1\nline2",
            "/tmp/ret\rcmd",
            "/tmp/esc\u{1B}[31m",
            "/tmp/bell\u{07}",
            "/tmp/tab\tname",
            "/tmp/del\u{7F}",
            "/tmp/c1\u{85}next",
        ]
        for path in badPaths {
            XCTAssertNil(FileTreeShellCommand.cdCommand(path: path), "Expected nil for cd with \(path.debugDescription)")
            XCTAssertNil(FileTreeShellCommand.openCommand(action: "vi", path: path), "Expected nil for vi with \(path.debugDescription)")
            XCTAssertNil(FileTreeShellCommand.openCommand(action: "cat", path: path), "Expected nil for cat with \(path.debugDescription)")
            XCTAssertNil(FileTreeShellCommand.openCommand(action: "open", path: path), "Expected nil for open with \(path.debugDescription)")
            XCTAssertFalse(FileTreeShellCommand.refusedMessage(for: path).contains("\n"))
            XCTAssertFalse(FileTreeShellCommand.refusedMessage(for: path).contains("\r"))
        }
    }

    func testResolveCDPreservesTildeExpansionAndQuotes() {
        let home = NSHomeDirectory()
        let cmdHome = FileTreeShellCommand.resolveCDCommand(rawPath: "~", cwd: "/tmp", fileExists: { _ in true })
        XCTAssertEqual(cmdHome, "cd -- \(home.contains(" ") ? "'\(home)'" : home)")

        let cmdSub = FileTreeShellCommand.resolveCDCommand(rawPath: "~/My Folder", cwd: "/tmp", fileExists: { _ in true })
        XCTAssertEqual(cmdSub, "cd -- '\(home)/My Folder'")

        let cmdZoxideBad = FileTreeShellCommand.resolveCDCommand(
            rawPath: "evil",
            cwd: "/tmp",
            fileExists: { _ in false },
            zoxideQuery: { _ in "/tmp/evil\nid" }
        )
        XCTAssertNil(cmdZoxideBad)

        let cmdRawBad = FileTreeShellCommand.resolveCDCommand(
            rawPath: "foo\nbar",
            cwd: "/tmp",
            fileExists: { _ in false },
            zoxideQuery: { _ in "/tmp/safe" }
        )
        XCTAssertNil(cmdRawBad)
    }
}
