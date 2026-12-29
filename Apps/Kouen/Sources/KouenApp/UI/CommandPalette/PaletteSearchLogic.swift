import Foundation

/// Ranking, limits and output parsing of the search window.
enum PaletteSearchLogic {
    /// Shorter text matches almost everything, in files and in history.
    static let minimumDeferredLength = 3

    /// Nil when neither text fits. Whole-text matches come before abbreviations such as "spr" for
    /// "Split Right", and an abbreviation scattered over a long text does not count.
    static func score(query: String, title: String, subtitle: String = "") -> Int? {
        let query = query.lowercased()
        guard !query.isEmpty else { return 0 }
        let title = title.lowercased()
        if let range = title.range(of: query) {
            if range.lowerBound == title.startIndex { return 200 }
            let before = title[title.index(before: range.lowerBound)]
            return before.isLetter || before.isNumber ? 120 : 150
        }
        let subtitle = subtitle.lowercased()
        if subtitle.contains(query) { return 80 }
        let words = query.split(separator: " ")
        if words.count > 1, words.allSatisfy({ title.contains($0) || subtitle.contains($0) }) { return 70 }
        guard let fuzzy = FileFuzzyMatcher.score(query: query, in: title), fuzzy >= query.count * 11 else { return nil }
        return min(60, fuzzy)
    }

    /// One kind of result must not push the others off the screen.
    static func limit(for section: PaletteAction.Section, filter: PaletteFilter = .all) -> Int {
        if filter != .all { return section == .history ? .max : 50 }
        return switch section {
        case .tabs, .files, .grep: 8
        case .errors: .max
        case .themes: 3
        default: 5
        }
    }

    /// Results that need a process or the history index. They always stand last, so their late
    /// arrival moves nothing above them.
    static let deferredSections: [PaletteAction.Section] = [.otherFiles, .grep, .history]

    /// The best matches among `entries`. Of equal ones the shortest path is the closest.
    static func files(_ entries: [PaletteFileEntry], matching query: String, limit: Int) -> [(entry: PaletteFileEntry, score: Int)] {
        let found = entries.compactMap { entry in
            score(query: query, title: entry.fileName, subtitle: entry.relativePath).map { (entry: entry, score: $0) }
        }
        return Array(found.sorted { ($0.score, -$0.entry.relativePath.utf8.count) > ($1.score, -$1.entry.relativePath.utf8.count) }.prefix(limit))
    }

    /// The other projects with an open session. `current` and what lies above or below it is searched already.
    static func otherProjects(_ roots: [String], current: String) -> [String] {
        var seen = Set<String>()
        return roots.filter { root in
            root != current && !current.hasPrefix(root + "/") && !root.hasPrefix(current + "/") && seen.insert(root).inserted
        }
    }

    /// Best match first; equal sections keep their declared order.
    static func order(bestScores: [PaletteAction.Section: Int]) -> [PaletteAction.Section] {
        PaletteAction.Section.allCases
            .filter { bestScores[$0] != nil && !deferredSections.contains($0) }
            .sorted { (bestScores[$0] ?? 0, -$0.rawValue) > (bestScores[$1] ?? 0, -$1.rawValue) }
    }

    /// Reads `path:line:column:text` of ripgrep and `path:line:text` of grep.
    static func grepMatches(output: String, root: String, limit: Int) -> [PaletteGrepMatch] {
        var matches: [PaletteGrepMatch] = []
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count >= 3, let lineNumber = Int(parts[1]) else { continue }
            let relativePath = parts[0].hasPrefix("./") ? String(parts[0].dropFirst(2)) : String(parts[0])
            let column = parts.count >= 4 ? Int(parts[2]) : nil
            matches.append(PaletteGrepMatch(
                absolutePath: (root as NSString).appendingPathComponent(relativePath),
                relativePath: relativePath,
                filename: (relativePath as NSString).lastPathComponent,
                line: lineNumber,
                column: column ?? 1,
                text: parts.dropFirst(column == nil ? 2 : 3).joined(separator: ":")
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                ordinal: matches.count + 1
            ))
            if matches.count >= limit { break }
        }
        return matches
    }
}
