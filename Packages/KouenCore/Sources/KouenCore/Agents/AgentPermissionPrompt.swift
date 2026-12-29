import Foundation
import KouenIPC

/// Parsed Claude Code permission prompt shown at the bottom of a terminal screen.
/// Only matches the unambiguous permission dialog shape where option 1 (`Yes...`) is
/// highlighted with `❯` and a `No` option is present.
public struct AgentPermissionPrompt: Equatable, Sendable {
    /// The line immediately above the numbered choices, when present.
    public let question: String?
    /// Every line of the dialog above the choices, so a changed command or target file
    /// invalidates an Allow/Deny click even when the question and options look identical.
    public let context: String
    /// Trimmed numbered option lines in ascending order, without the leading `❯`.
    public let options: [String]
    /// The whole dialog as drawn, for display: the user must see all of what Allow approves.
    public let dialog: [String]

    public init(question: String?, context: String, options: [String], dialog: [String]) {
        self.question = question
        self.context = context
        self.options = options
        self.dialog = dialog
    }

    private struct ParsedOption {
        let highlighted: Bool
        let number: Int
        let text: String
    }

    private static let optionRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: #"^(❯)?\s*(\d+)\.\s+(.+)$"#)
    }()

    private static let footerHintRegex: NSRegularExpression? = {
        let item = #"(?:esc to cancel|enter to (?:select|confirm)|tab to amend|ctrl\+[a-z0-9] to [a-z ]+|↑/↓ to navigate|space to toggle)"#
        return try? NSRegularExpression(
            pattern: #"^(?:"# + item + #")(?:\s*[·•|]\s*"# + item + #")*$"#,
            options: [.caseInsensitive]
        )
    }()

    private static let oscRegex: NSRegularExpression? = {
        // Strip OSC sequences before calling `AgentAttentionDetector.stripAnsiSequences`,
        // whose `[@-Z\\-_]` branch includes `]` and stops at `\x1B]` leaving the payload behind.
        try? NSRegularExpression(pattern: #"\x1B\][\s\S]*?(?:\x07|\x1B\\)"#)
    }()

    private static let boxBorderCharacters = CharacterSet(charactersIn: "─━═╭╮╰╯├┤┌┐└┘┬┴┼│┃║")
    private static let verticalBoxCharacters = CharacterSet(charactersIn: "│┃║")
    private static let horizontalBorderCharacters = CharacterSet(charactersIn: "─━═╭╮╰╯├┤┌┐└┘┬┴┼")
    private static let sectionBreakCharacters = CharacterSet(charactersIn: "╭├┌─━═")

    /// Strips ANSI escape sequences and stray control characters while keeping tabs
    /// and newlines intact so terminal output is safe to display and parse.
    public static func sanitizeScreen(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        let withoutOSC: String
        if let oscRegex {
            let range = NSRange(raw.startIndex..<raw.endIndex, in: raw)
            withoutOSC = oscRegex.stringByReplacingMatches(in: raw, options: [], range: range, withTemplate: "")
        } else {
            withoutOSC = raw
        }
        let withoutANSI = AgentAttentionDetector.stripAnsiSequences(from: withoutOSC)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        var result = String.UnicodeScalarView()
        result.reserveCapacity(withoutANSI.unicodeScalars.count)
        for scalar in withoutANSI.unicodeScalars {
            let v = scalar.value
            // Keep LF (0x0A) and TAB (0x09); drop remaining C0, DEL, and C1 controls.
            if v == 0x0A || v == 0x09 || (v >= 0x20 && v != 0x7F && !(0x80...0x9F).contains(v)) {
                result.append(scalar)
            }
        }
        return String(result)
    }

    /// Parses a Claude Code permission prompt from the bottom of `screen`.
    /// Returns `nil` for any other agent kind, empty screens, multiple-choice prompts,
    /// highlights not on option 1, or choice lists followed by later terminal output.
    public static func parse(kind: AgentKind?, screen: String) -> AgentPermissionPrompt? {
        guard kind == .claudeCode else { return nil }
        let cleaned = sanitizeScreen(screen)
        guard !cleaned.isEmpty else { return nil }

        let lines = cleaned.components(separatedBy: "\n").map(unwrapBoxLine)
        guard var idx = lines.indices.last else { return nil }

        // Only blank lines, pure box borders, and known dialog hint footers may follow
        // the choice list. Any other trailing line means later output has appeared.
        while idx >= 0 {
            let line = lines[idx].trimmingCharacters(in: .whitespaces)
            if line.isEmpty || isPureBorder(line) || isFooterHint(line) {
                idx -= 1
                continue
            }
            break
        }
        guard idx >= 0 else { return nil }

        var collected: [ParsedOption] = []
        while idx >= 0 {
            let line = lines[idx].trimmingCharacters(in: .whitespaces)
            if let option = parseOptionLine(line) {
                collected.append(option)
                idx -= 1
                continue
            }
            break
        }

        guard collected.count >= 2 else { return nil }
        let options = collected.reversed()

        // Numbers must run 1, 2, ... sequentially with no gaps or duplicates.
        for (offset, option) in options.enumerated() {
            guard option.number == offset + 1 else { return nil }
        }

        let highlighted = options.filter(\.highlighted)
        guard highlighted.count == 1, highlighted[0].number == 1 else { return nil }

        guard let first = options.first, startsWithWord("Yes", text: first.text) else { return nil }
        guard options.dropFirst().contains(where: { startsWithWord("No", text: $0.text) }) else { return nil }

        // Without its top edge the dialog may be cut off, and part of the command unseen.
        guard let top = lines[...idx].lastIndex(where: { isSectionBreak($0.trimmingCharacters(in: .whitespaces)) })
        else { return nil }
        let body = lines[(top + 1)...idx].filter { !isBlankOrBorder($0) }
        let contextLines = body.map { $0.trimmingCharacters(in: .whitespaces) }
        // Other yes/no questions (plan approval, a question from the agent) need the terminal.
        guard let question = contextLines.last, question.hasPrefix("Do you want") else { return nil }

        let context = contextLines.joined(separator: "\n")
        let optionLabels = options.map { "\($0.number). \($0.text)" }
        return AgentPermissionPrompt(
            question: question,
            context: context,
            options: optionLabels,
            dialog: body + lines[(idx + 1)...(idx + collected.count)]
        )
    }

    private static func unwrapBoxLine(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespaces)
        // Strip outer box vertical bar only when it borders a full line, leaving pure
        // horizontal borders intact for `isPureBorder`/`isSectionBreak`.
        if let first = text.unicodeScalars.first, verticalBoxCharacters.contains(first) {
            text.removeFirst()
        }
        if let last = text.unicodeScalars.last, verticalBoxCharacters.contains(last) {
            text.removeLast()
        }
        return text
    }

    private static func isBlankOrBorder(_ line: String) -> Bool {
        let text = line.trimmingCharacters(in: .whitespaces)
        return text.isEmpty || isPureBorder(text)
    }

    private static func isPureBorder(_ line: String) -> Bool {
        guard !line.isEmpty else { return false }
        let allowed = boxBorderCharacters.union(.whitespaces)
        return line.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func isSectionBreak(_ line: String) -> Bool {
        guard !line.isEmpty else { return false }
        let allowed = boxBorderCharacters.union(.whitespaces)
        guard line.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
        return line.unicodeScalars.contains { horizontalBorderCharacters.contains($0) && sectionBreakCharacters.contains($0) }
    }

    private static func isFooterHint(_ line: String) -> Bool {
        guard let regex = footerHintRegex else { return false }
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        return regex.firstMatch(in: line, options: [], range: range) != nil
    }

    private static func parseOptionLine(_ line: String) -> ParsedOption? {
        guard let regex = optionRegex else { return nil }
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        guard let match = regex.firstMatch(in: line, options: [], range: range),
              let numberRange = Range(match.range(at: 2), in: line),
              let number = Int(line[numberRange]),
              let textRange = Range(match.range(at: 3), in: line)
        else { return nil }

        let highlighted = match.range(at: 1).location != NSNotFound
        let text = String(line[textRange]).trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        return ParsedOption(highlighted: highlighted, number: number, text: text)
    }

    private static func startsWithWord(_ word: String, text: String) -> Bool {
        guard text.hasPrefix(word) else { return false }
        if text.count == word.count { return true }
        let next = text[text.index(text.startIndex, offsetBy: word.count)]
        return !(next.isLetter || next.isNumber)
    }
}
