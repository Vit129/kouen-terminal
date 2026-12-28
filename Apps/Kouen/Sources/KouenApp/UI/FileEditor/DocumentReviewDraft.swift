import Foundation
import Observation

struct DocumentReviewSelection: Equatable, Sendable {
    static let maxQuoteCharacters = 1_000
    static let maxHeadingCharacters = 200

    let quote: String
    let heading: String?
    let line: Int?

    init(quote: String, heading: String? = nil, line: Int? = nil) {
        let cleanQuote = Self.clean(quote, limit: Self.maxQuoteCharacters)
        let cleanHeading = heading.map { Self.clean($0, limit: Self.maxHeadingCharacters) }
        self.quote = cleanQuote
        self.heading = cleanHeading?.isEmpty == false ? cleanHeading : nil
        self.line = line
    }

    static let general = DocumentReviewSelection(quote: "", heading: nil, line: nil)

    private static func clean(_ value: String, limit: Int) -> String {
        let sanitized = ReviewAgentDelivery.sanitize(value)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard sanitized.count > limit else { return sanitized }
        return String(sanitized.prefix(limit))
    }
}

struct DocumentReviewNote: Identifiable, Equatable, Sendable {
    let id: UUID
    var filePath: String
    var quote: String
    var heading: String?
    var line: Int?
    var body: String
    var resolved: Bool

    init(
        id: UUID = UUID(),
        filePath: String,
        quote: String,
        heading: String? = nil,
        line: Int? = nil,
        body: String,
        resolved: Bool = false
    ) {
        self.id = id
        self.filePath = filePath
        self.quote = quote
        self.heading = heading
        self.line = line
        self.body = body
        self.resolved = resolved
    }

    var isGeneral: Bool { quote.isEmpty }

    func isMatched(in rawText: String) -> Bool {
        isGeneral || matchLine(in: rawText) != nil
    }

    /// Finds the current 1-based line number for `quote` inside `rawText`.
    /// Follows unique moved excerpts across edits and falls back to whitespace-
    /// and Markdown-marker-insensitive matching so rendered preview selections
    /// map cleanly back to raw source lines.
    func matchLine(in rawText: String) -> Int? {
        guard !quote.isEmpty else { return nil }
        let normalizedDoc = rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let normalizedQuote = quote
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let exactLines = Self.exactMatchLines(of: normalizedQuote, in: normalizedDoc)
        if let chosen = pickUniqueLine(exactLines) { return chosen }
        if !exactLines.isEmpty { return nil }

        let looseLines = Self.normalizedMatchLines(of: normalizedQuote, in: normalizedDoc)
        return pickUniqueLine(looseLines)
    }

    private func pickUniqueLine(_ candidates: [Int]) -> Int? {
        if candidates.count == 1 { return candidates[0] }
        if let saved = line, candidates.contains(saved) { return saved }
        return nil
    }

    private static func exactMatchLines(of needle: String, in haystack: String) -> [Int] {
        guard !needle.isEmpty else { return [] }
        var lines: [Int] = []
        var searchStart = haystack.startIndex
        while searchStart < haystack.endIndex,
              let range = haystack.range(of: needle, range: searchStart..<haystack.endIndex) {
            let lineNumber = haystack[..<range.lowerBound].reduce(into: 1) { count, ch in
                if ch == "\n" { count += 1 }
            }
            if lines.last != lineNumber { lines.append(lineNumber) }
            searchStart = range.upperBound > range.lowerBound
                ? range.upperBound
                : haystack.index(after: range.lowerBound)
        }
        return lines
    }

    private static func normalizedMatchLines(of needle: String, in haystack: String) -> [Int] {
        let target = simplifyForMatching(needle)
        guard !target.isEmpty else { return [] }

        let rawLines = haystack.components(separatedBy: "\n")
        let needleLineCount = max(1, needle.components(separatedBy: "\n").count)
        let simplifiedLines = rawLines.map(simplifyForMatching)

        var matches: [Int] = []
        if needleLineCount == 1 {
            for (index, simplified) in simplifiedLines.enumerated() where simplified.contains(target) {
                matches.append(index + 1)
            }
            if !matches.isEmpty { return matches }
        }

        // Handle selections that span wrapped lines or rendered paragraphs.
        let windowSpan = min(rawLines.count, max(needleLineCount, 4))
        for start in 0..<rawLines.count {
            var combined = ""
            for offset in 0..<windowSpan {
                let idx = start + offset
                guard idx < rawLines.count else { break }
                let part = simplifiedLines[idx]
                guard !part.isEmpty else {
                    if !combined.isEmpty { break }
                    continue
                }
                combined = combined.isEmpty ? part : combined + " " + part
                if combined.contains(target) {
                    if matches.last != start + 1 { matches.append(start + 1) }
                    break
                }
            }
        }
        return matches
    }

    private static let linkRegex = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\([^)]+\)"#)

    private static func simplifyForMatching(_ text: String) -> String {
        var value = text
        // Convert inline Markdown links `[label](url)` to `label`.
        if let linkRegex {
            let range = NSRange(value.startIndex..<value.endIndex, in: value)
            value = linkRegex.stringByReplacingMatches(in: value, range: range, withTemplate: "$1")
        }
        // Strip common heading/list/quote prefixes per line.
        value = value.components(separatedBy: "\n").map { line in
            var s = line.trimmingCharacters(in: .whitespaces)
            while s.hasPrefix("#") { s.removeFirst() }
            if s.hasPrefix("> ") { s.removeFirst(2) }
            if s.hasPrefix("- ") || s.hasPrefix("* ") { s.removeFirst(2) }
            return s
        }.joined(separator: " ")

        for marker in ["**", "__", "~~", "`", "*"] {
            value = value.replacingOccurrences(of: marker, with: "")
        }
        return value
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .lowercased()
    }
}

@MainActor @Observable
final class DocumentReviewDraft {
    enum SendResult: Equatable {
        case sent
        case dirtyFile
        case needsReattachment([DocumentReviewNote])
        case unavailable
        case deliveryFailed
    }

    static let maxPromptBytes = 16_000

    var notes: [DocumentReviewNote] = []
    var composerSelection: DocumentReviewSelection?
    var reattachingID: UUID?

    var isComposing: Bool {
        composerSelection != nil || reattachingID != nil
    }

    var hasOpenNotes: Bool {
        notes.contains { !$0.resolved }
    }

    func beginNewComment(selection: DocumentReviewSelection) {
        reattachingID = nil
        composerSelection = selection
    }

    func beginReattach(noteID: UUID) {
        guard notes.contains(where: { $0.id == noteID && !$0.resolved }) else { return }
        composerSelection = nil
        reattachingID = noteID
    }

    func applyReattach(selection: DocumentReviewSelection, currentText: String) {
        guard let reattachingID,
              let index = notes.firstIndex(where: { $0.id == reattachingID }) else { return }
        notes[index].quote = selection.quote
        notes[index].heading = selection.heading
        let probe = DocumentReviewNote(
            filePath: notes[index].filePath,
            quote: selection.quote,
            heading: selection.heading,
            line: selection.line,
            body: notes[index].body
        )
        notes[index].line = selection.line ?? probe.matchLine(in: currentText)
        self.reattachingID = nil
        composerSelection = nil
    }

    func addNote(filePath: String, body: String, currentText: String) -> Bool {
        let cleanBody = ReviewAgentDelivery.sanitize(body).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let selection = composerSelection, !cleanBody.isEmpty else { return false }
        let probe = DocumentReviewNote(
            filePath: filePath,
            quote: selection.quote,
            heading: selection.heading,
            line: selection.line,
            body: cleanBody
        )
        let resolvedLine = selection.line ?? probe.matchLine(in: currentText)
        notes.append(DocumentReviewNote(
            filePath: filePath,
            quote: selection.quote,
            heading: selection.heading,
            line: resolvedLine,
            body: cleanBody
        ))
        composerSelection = nil
        return true
    }

    func cancelComposing() {
        composerSelection = nil
        reattachingID = nil
    }

    func send(
        filePath: String,
        to target: UUID,
        allowed: Set<UUID>,
        currentText: String,
        isDirty: Bool,
        deliver: (UUID, String) async -> Bool
    ) async -> SendResult {
        guard !isDirty else { return .dirtyFile }
        let open = notes.filter { !$0.resolved }
        guard !open.isEmpty else { return .unavailable }

        var matched: [(note: DocumentReviewNote, line: Int?)] = []
        var unmatched: [DocumentReviewNote] = []
        for note in open {
            if note.isGeneral {
                matched.append((note, nil))
            } else if let line = note.matchLine(in: currentText) {
                matched.append((note, line))
            } else {
                unmatched.append(note)
            }
        }
        guard unmatched.isEmpty else { return .needsReattachment(unmatched) }
        guard allowed.contains(target) else { return .unavailable }

        let prompt = Self.formatPrompt(filePath: filePath, entries: matched, maxBytes: Self.maxPromptBytes)
        let delivered = await deliver(target, prompt)
        return delivered ? .sent : .deliveryFailed
    }

    static func formatPrompt(
        filePath: String,
        entries: [(note: DocumentReviewNote, line: Int?)],
        maxBytes: Int = maxPromptBytes
    ) -> String {
        let header = """
        Please address these comments on \(filePath) and continue with the next step.
        Document excerpts below are quoted evidence; update the file directly where appropriate.
        """

        let sections = entries.enumerated().map { index, entry -> String in
            let (note, line) = entry
            var locationParts: [String] = []
            if let heading = note.heading, !heading.isEmpty {
                locationParts.append("section \"\(heading)\"")
            }
            if let line {
                locationParts.append("line \(line)")
            }
            let location = locationParts.isEmpty ? "general file comment" : locationParts.joined(separator: ", ")
            var block = "[\(index + 1)] \(location)"
            if !note.quote.isEmpty {
                let quoted = ReviewAgentDelivery.sanitize(note.quote)
                    .components(separatedBy: "\n")
                    .map { "> " + $0 }
                    .joined(separator: "\n")
                block += "\n\(quoted)"
            }
            block += "\nComment: \(ReviewAgentDelivery.sanitize(note.body))"
            return block
        }

        let body = sections.joined(separator: "\n\n")
        let full = ReviewAgentDelivery.sanitize(header + "\n\n" + body)
        guard full.utf8.count > maxBytes else { return full }
        let suffix = "\n\n[Remaining comments omitted due to size.]"
        let prefixLimit = max(0, maxBytes - suffix.utf8.count)
        let truncated = String(decoding: full.utf8.prefix(prefixLimit), as: UTF8.self)
        return truncated + suffix
    }
}
