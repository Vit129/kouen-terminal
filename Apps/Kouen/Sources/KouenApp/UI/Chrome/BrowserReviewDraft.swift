import Foundation
import Observation

struct BrowserReviewSelection: Equatable, Sendable {
    static let maxURLCharacters = 2_000
    static let maxQuoteCharacters = 1_000
    static let maxMetadataCharacters = 200
    static let maxHTMLSnippetCharacters = 400
    static let maxCSSDiffCharacters = 1_500

    let url: String
    let quote: String
    let heading: String?
    let selector: String?
    let htmlSnippet: String?
    let styles: [String: String]?
    let cssDiff: String?
    let isElementPin: Bool

    init(
        url: String,
        quote: String,
        heading: String? = nil,
        selector: String? = nil,
        htmlSnippet: String? = nil,
        styles: [String: String]? = nil,
        cssDiff: String? = nil,
        isElementPin: Bool = false
    ) {
        self.url = Self.clean(url, limit: Self.maxURLCharacters)
        self.quote = Self.clean(quote, limit: Self.maxQuoteCharacters)
        let cleanHeading = heading.map { Self.clean($0, limit: Self.maxMetadataCharacters) }
        self.heading = cleanHeading?.isEmpty == false ? cleanHeading : nil
        let cleanSelector = selector.map { Self.clean($0, limit: Self.maxMetadataCharacters) }
        self.selector = cleanSelector?.isEmpty == false ? cleanSelector : nil
        let cleanHTML = htmlSnippet.map { Self.clean($0, limit: Self.maxHTMLSnippetCharacters) }
        self.htmlSnippet = cleanHTML?.isEmpty == false ? cleanHTML : nil
        self.styles = (styles?.isEmpty == false) ? styles : nil
        let cleanCSS = cssDiff.map { Self.clean($0, limit: Self.maxCSSDiffCharacters) }
        self.cssDiff = cleanCSS?.isEmpty == false ? cleanCSS : nil
        self.isElementPin = isElementPin
    }

    static func general(url: String) -> BrowserReviewSelection {
        BrowserReviewSelection(url: url, quote: "", heading: nil, selector: nil)
    }

    private static func clean(_ value: String, limit: Int) -> String {
        let sanitized = ReviewAgentDelivery.sanitize(value)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard sanitized.count > limit else { return sanitized }
        return String(sanitized.prefix(limit))
    }
}

struct BrowserReviewNote: Identifiable, Equatable, Sendable {
    let id: UUID
    var url: String
    var quote: String
    var heading: String?
    var selector: String?
    var htmlSnippet: String?
    var cssDiff: String?
    var isElementPin: Bool
    var body: String
    var resolved: Bool

    init(
        id: UUID = UUID(),
        url: String,
        quote: String,
        heading: String? = nil,
        selector: String? = nil,
        htmlSnippet: String? = nil,
        cssDiff: String? = nil,
        isElementPin: Bool = false,
        body: String,
        resolved: Bool = false
    ) {
        self.id = id
        self.url = url
        self.quote = quote
        self.heading = heading
        self.selector = selector
        self.htmlSnippet = htmlSnippet
        self.cssDiff = cssDiff
        self.isElementPin = isElementPin
        self.body = body
        self.resolved = resolved
    }

    var isGeneral: Bool { quote.isEmpty && !isElementPin }
}

@MainActor @Observable
final class BrowserReviewDraft {
    enum SendResult: Equatable {
        case sent
        case unavailable
        case deliveryFailed
    }

    static let maxPromptBytes = 16_000

    var notes: [BrowserReviewNote] = []
    var composerSelection: BrowserReviewSelection?

    var isComposing: Bool { composerSelection != nil }
    var hasOpenNotes: Bool { notes.contains { !$0.resolved } }

    func beginComment(selection: BrowserReviewSelection) {
        composerSelection = selection
    }

    func updateComposerStyles(styles: [String: String], cssDiff: String?) {
        guard let current = composerSelection else { return }
        composerSelection = BrowserReviewSelection(
            url: current.url,
            quote: current.quote,
            heading: current.heading,
            selector: current.selector,
            htmlSnippet: current.htmlSnippet,
            styles: styles,
            cssDiff: cssDiff,
            isElementPin: current.isElementPin
        )
    }

    func addNote(body: String) -> Bool {
        let cleanBody = ReviewAgentDelivery.sanitize(body).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let selection = composerSelection else { return false }
        let fallbackBody = selection.cssDiff != nil ? "Apply the updated CSS styles above." : ""
        let finalBody = cleanBody.isEmpty ? fallbackBody : cleanBody
        guard !finalBody.isEmpty else { return false }
        notes.append(BrowserReviewNote(
            url: selection.url,
            quote: selection.quote,
            heading: selection.heading,
            selector: selection.selector,
            htmlSnippet: selection.htmlSnippet,
            cssDiff: selection.cssDiff,
            isElementPin: selection.isElementPin,
            body: finalBody
        ))
        composerSelection = nil
        return true
    }

    func cancelComposing() {
        composerSelection = nil
    }

    func send(
        to target: UUID,
        allowed: Set<UUID>,
        deliver: (UUID, String) async -> Bool
    ) async -> SendResult {
        let open = notes.filter { !$0.resolved }
        guard !open.isEmpty, allowed.contains(target) else { return .unavailable }
        let prompt = Self.formatPrompt(entries: open, maxBytes: Self.maxPromptBytes)
        let delivered = await deliver(target, prompt)
        return delivered ? .sent : .deliveryFailed
    }

    static func formatPrompt(entries: [BrowserReviewNote], maxBytes: Int = maxPromptBytes) -> String {
        let header = """
        Please address these comments on the referenced web page / artifact and continue with the next step.
        Excerpts below are quoted evidence from the rendered page.
        """

        let sections = entries.enumerated().map { index, note -> String in
            var parts: [String] = []
            if !note.url.isEmpty { parts.append(note.url) }
            if let heading = note.heading, !heading.isEmpty { parts.append("section \"\(heading)\"") }
            if let selector = note.selector, !selector.isEmpty { parts.append("element `\(selector)`") }
            let location = parts.isEmpty ? "page comment" : parts.joined(separator: " · ")

            var block = "[\(index + 1)] \(location)"
            if note.isElementPin {
                block += " [DOM]"
            }
            if !note.quote.isEmpty {
                let quoted = ReviewAgentDelivery.sanitize(note.quote)
                    .components(separatedBy: "\n")
                    .map { "> " + $0 }
                    .joined(separator: "\n")
                block += "\n\(quoted)"
            }
            if let html = note.htmlSnippet, !html.isEmpty {
                block += "\nHTML:\n```html\n\(ReviewAgentDelivery.sanitize(html))\n```"
            }
            if let css = note.cssDiff, !css.isEmpty {
                block += "\nStyles:\n```css\n\(ReviewAgentDelivery.sanitize(css))\n```"
            }
            block += "\nComment: \(ReviewAgentDelivery.sanitize(note.body))"
            return block
        }

        let full = ReviewAgentDelivery.sanitize(header + "\n\n" + sections.joined(separator: "\n\n"))
        guard full.utf8.count > maxBytes else { return full }
        let suffix = "\n\n[Remaining comments omitted due to size.]"
        let prefixLimit = max(0, maxBytes - suffix.utf8.count)
        return String(decoding: full.utf8.prefix(prefixLimit), as: UTF8.self) + suffix
    }
}
