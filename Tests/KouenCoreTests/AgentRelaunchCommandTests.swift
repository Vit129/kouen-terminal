import XCTest
@testable import KouenCore
@testable import KouenIPC

final class AgentRelaunchCommandTests: XCTestCase {
    private func claude(_ args: String...) -> String? {
        AgentRelaunchCommand.build(kind: .claudeCode, arguments: args)
    }

    private func agy(_ args: String...) -> String? {
        AgentRelaunchCommand.build(kind: .antigravity, arguments: args)
    }

    /// `command` skips the `claude`/`agy` shell functions, which already added their flags.
    func testClaudeRemoteControlServerIsRepeatedAsItRan() {
        XCTAssertEqual(claude("claude", "rc"), "command claude rc")
        XCTAssertEqual(claude("claude", "-n", "Personal", "rc"), "command claude -n Personal rc")
        XCTAssertEqual(
            claude("/Users/me/.local/bin/claude", "--name=x", "remote-control", "--spawn", "worktree"),
            "command claude --name=x remote-control --spawn worktree"
        )
    }

    func testClaudeInteractiveSessionsAreNotRepeated() {
        XCTAssertNil(claude("claude"))
        XCTAssertNil(claude("claude", "--remote-control", "--remote-control-session-name-prefix", "kouen"))
        XCTAssertNil(claude("claude", "-n", "rc"))
        XCTAssertNil(claude("claude", "fix", "rc"))
        XCTAssertNil(claude("claude", "-p", "rc"))
        XCTAssertNil(claude("node", "/x/claude.js", "rc"))
        XCTAssertNil(claude())
    }

    func testAgyIsRepeatedWithItsSessionFlags() {
        XCTAssertEqual(agy("agy"), "command agy")
        XCTAssertEqual(
            agy("agy", "--remote-control", "--model", "gemini-4-hydrogen", "--effort=low"),
            "command agy --remote-control --model gemini-4-hydrogen --effort=low"
        )
    }

    /// A prompt would be sent again, `--continue` could open another pane's conversation,
    /// and `--settings` can hold inline secrets.
    func testAgyWithAnythingElseIsNotRepeated() {
        XCTAssertNil(agy("agy", "-i", "do it"))
        XCTAssertNil(agy("agy", "--print", "do it"))
        XCTAssertNil(agy("agy", "--continue"))
        XCTAssertNil(agy("agy", "--settings", "{}"))
        XCTAssertNil(agy("agy", "remote-control", "serve"))
        XCTAssertNil(agy("agy", "--model"))
    }

    func testArgumentsAreQuotedAndControlCharactersRejected() {
        XCTAssertEqual(claude("claude", "-n", "a b; rm $x", "rc"), "command claude -n 'a b; rm $x' rc")
        XCTAssertNil(claude("claude", "-n", "a\nb", "rc"))
        XCTAssertNil(claude("claude", "-n", "a\u{1B}b", "rc"))
    }

    func testOtherAgentsAreNotRepeated() {
        XCTAssertNil(AgentRelaunchCommand.build(kind: .codex, arguments: ["codex"]))
    }
}
