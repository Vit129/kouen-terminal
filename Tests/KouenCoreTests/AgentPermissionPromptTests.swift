import XCTest
import KouenCore
import KouenIPC

final class AgentPermissionPromptTests: XCTestCase {
    // Behaviour 4: real Claude Code permission prompt shape (with box border, ANSI codes, footer hint)
    func testParsesRealClaudePermissionPromptWithANSIAndBorders() {
        let screen = """
        \u{1B}[38;5;245m╭──────────────────────────────────────────────╮\u{1B}[0m
        │ \u{1B}[1mBash command\u{1B}[0m                                 │
        │                                              │
        │   git status                                 │
        │   Check working tree status                  │
        │                                              │
        │ Do you want to proceed?                      │
        │ \u{1B}[36m❯\u{1B}[0m 1. Yes                                     │
        │   2. Yes, and don't ask again for git status │
        │   3. No                                      │
        │                                              │
        │ \u{1B}[2mEsc to cancel · Tab to amend · ctrl+e to explain\u{1B}[0m │
        ╰──────────────────────────────────────────────╯
        """

        let prompt = AgentPermissionPrompt.parse(kind: .claudeCode, screen: screen)
        XCTAssertNotNil(prompt)
        XCTAssertEqual(prompt?.question, "Do you want to proceed?")
        XCTAssertEqual(prompt?.options, [
            "1. Yes",
            "2. Yes, and don't ask again for git status",
            "3. No",
        ])
        XCTAssertTrue(prompt?.context.contains("git status") == true)
    }

    func testParsesMinimalTwoOptionClaudePrompt() {
        let screen = """
        ──────────────
        Do you want to make this edit to App.swift?
        ❯ 1. Yes
          2. No, and tell Claude what to do differently (esc)
        """

        let prompt = AgentPermissionPrompt.parse(kind: .claudeCode, screen: screen)
        XCTAssertNotNil(prompt)
        XCTAssertEqual(prompt?.options.count, 2)
        XCTAssertEqual(prompt?.question, "Do you want to make this edit to App.swift?")
    }

    // Behaviour 4: changed command above identical question produces unequal prompts
    func testDifferentCommandContextProducesUnequalPrompts() {
        let first = """
        ──────────────
        Bash command
          git status
        Do you want to proceed?
        ❯ 1. Yes
          2. No
        """
        let second = """
        ──────────────
        Bash command
          rm -rf build
        Do you want to proceed?
        ❯ 1. Yes
          2. No
        """

        let p1 = AgentPermissionPrompt.parse(kind: .claudeCode, screen: first)
        let p2 = AgentPermissionPrompt.parse(kind: .claudeCode, screen: second)
        XCTAssertNotNil(p1)
        XCTAssertNotNil(p2)
        XCTAssertNotEqual(p1, p2)
    }

    func testLongCommandIsKeptWholeSoNothingIsApprovedUnseen() {
        let command = (1...20).map { "  step-\($0) \\" }
        let screen = (["older output", "──────────────", "Bash command"] + command
            + ["Do you want to proceed?", "❯ 1. Yes", "  2. No"]).joined(separator: "\n")
        let prompt = AgentPermissionPrompt.parse(kind: .claudeCode, screen: screen)
        XCTAssertEqual(prompt?.dialog.first, "Bash command")
        XCTAssertEqual(prompt?.dialog.count, 24)
        XCTAssertFalse(prompt?.dialog.contains("older output") ?? true)
    }

    func testReturnsNilWhenTheTopOfTheDialogIsNotOnScreen() {
        let screen = """
          tail of a very long command
        Do you want to proceed?
        ❯ 1. Yes
          2. No
        """
        XCTAssertNil(AgentPermissionPrompt.parse(kind: .claudeCode, screen: screen))
    }

    func testReturnsNilForAYesNoQuestionThatIsNotAPermission() {
        let screen = """
        ──────────────
        Would you like to start with the redesign?
        ❯ 1. Yes, and auto-accept edits
          2. No, keep planning
        """
        XCTAssertNil(AgentPermissionPrompt.parse(kind: .claudeCode, screen: screen))
    }

    // Behaviour 4: nil cases
    func testReturnsNilForMultipleChoiceQuestion() {
        let screen = """
        ──────────────
        Which approach should we use?
        ❯ 1. Option A
          2. Option B
          3. Option C
        """
        XCTAssertNil(AgentPermissionPrompt.parse(kind: .claudeCode, screen: screen))
    }

    func testReturnsNilWhenYesHasNoNoOption() {
        let screen = """
        ──────────────
        Which database should we keep?
        ❯ 1. Yes, keep Redis
          2. Yes, keep Postgres
        """
        XCTAssertNil(AgentPermissionPrompt.parse(kind: .claudeCode, screen: screen))
    }

    func testReturnsNilWhenHighlightIsOnAnotherOption() {
        let screen = """
        ──────────────
        Do you want to proceed?
          1. Yes
        ❯ 2. No
        """
        XCTAssertNil(AgentPermissionPrompt.parse(kind: .claudeCode, screen: screen))
    }

    func testReturnsNilWhenNoOptionIsHighlighted() {
        let screen = """
        ──────────────
        Do you want to proceed?
          1. Yes
          2. No
        """
        XCTAssertNil(AgentPermissionPrompt.parse(kind: .claudeCode, screen: screen))
    }

    func testReturnsNilWhenListIsFollowedByLaterOutput() {
        let screen = """
        ──────────────
        Do you want to proceed?
        ❯ 1. Yes
          2. No
        Done running command.
        """
        XCTAssertNil(AgentPermissionPrompt.parse(kind: .claudeCode, screen: screen))
    }

    func testReturnsNilForOtherAgentsAndNilKind() {
        let screen = """
        ──────────────
        Do you want to proceed?
        ❯ 1. Yes
          2. No
        """
        for kind in AgentKind.allCases where kind != .claudeCode {
            XCTAssertNil(AgentPermissionPrompt.parse(kind: kind, screen: screen), "Should not parse for \(kind)")
        }
        XCTAssertNil(AgentPermissionPrompt.parse(kind: nil, screen: screen))
    }

    func testReturnsNilForEmptyOrWhitespaceOrANSIOnlyText() {
        XCTAssertNil(AgentPermissionPrompt.parse(kind: .claudeCode, screen: ""))
        XCTAssertNil(AgentPermissionPrompt.parse(kind: .claudeCode, screen: "   \n\t\n  "))
        XCTAssertNil(AgentPermissionPrompt.parse(kind: .claudeCode, screen: "\u{1B}[2J\u{1B}[H\u{07}"))
    }

    func testReturnsNilForWordPrefixFalsePositives() {
        let screen = """
        ──────────────
        Pick one:
        ❯ 1. Yesterday
          2. None
        """
        XCTAssertNil(AgentPermissionPrompt.parse(kind: .claudeCode, screen: screen))
    }

    // Behaviour 3: escape sequences and control characters are stripped
    func testSanitizeScreenStripsEscapeSequencesAndControlCharacters() {
        let raw = "\u{1B}[32mHello\u{1B}[0m\u{07}\u{08} world\u{1B}]0;title\u{07}\r\n  next\u{7F}\u{00} line"
        let cleaned = AgentPermissionPrompt.sanitizeScreen(raw)
        XCTAssertEqual(cleaned, "Hello world\n  next line")
    }
}
