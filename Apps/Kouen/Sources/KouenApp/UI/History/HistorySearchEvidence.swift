import AppKit
import KouenCore
import SwiftUI

/// One line saying why a session matched: the sentence with the words, else the file or tool.
/// Title, project and branch matches are already highlighted in the row above it.
struct HistorySearchEvidence: View {
    let query: String
    let file: String?
    let tool: String?
    let snippet: String?
    let isSemantic: Bool

    private var terms: [String] {
        SearchMatcher(query: query).tokens.filter { $0.count >= 2 }
    }

    private var evidence: (label: String?, text: String)? {
        if let snippet, !snippet.isEmpty { return (isSemantic ? "Related" : nil, snippet) }
        if let file { return ("File", file) }
        if let tool { return ("Tool", tool) }
        return nil
    }

    var body: some View {
        if !terms.isEmpty, let evidence {
            evidenceRow(evidence.label, text: evidence.text.split(whereSeparator: \.isWhitespace).joined(separator: " "))
        }
    }

    private func evidenceRow(_ label: String?, text: String) -> some View {
        HStack(alignment: .top, spacing: 5) {
            if let label {
                Text(label)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            }
            highlighted(text)
                .lineLimit(1)
                .help(text)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func highlighted(_ text: String) -> Text {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        let result = NSMutableAttributedString(string: text, attributes: attributes)
        let source = text as NSString
        for term in terms {
            var location = 0
            while location < source.length {
                let range = source.range(of: term, options: [.caseInsensitive, .diacriticInsensitive],
                                         range: NSRange(location: location, length: source.length - location))
                guard range.location != NSNotFound, range.length > 0 else { break }
                result.addAttributes([.foregroundColor: NSColor.controlAccentColor,
                                      .font: NSFont.boldSystemFont(ofSize: 10)], range: range)
                location = NSMaxRange(range)
            }
        }
        return Text(AttributedString(result))
    }
}
