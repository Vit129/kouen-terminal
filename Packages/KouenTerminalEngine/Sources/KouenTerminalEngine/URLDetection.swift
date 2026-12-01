import Foundation

/// Finds clickable URLs in a line of terminal text — the fallback when a cell carries no OSC 8
/// hyperlink, so plain `https://...` output is still command-clickable.
/// Pure and Foundation-only (uses `NSDataDetector` on Darwin), so it's unit-testable off the GUI.
public enum URLDetection {
    /// The URL covering character offset `column` in `line`, or nil. Callers should build `line`
    /// as one character per cell (so `column` is the clicked grid column); URLs are ASCII, so wide
    /// chars don't shift the mapping.
    public static func url(in line: String, at column: Int) -> String? {
        match(in: line, at: column)?.url
    }

    /// As `url(in:at:)`, but also returns the matched span as a half-open column range,
    /// so callers can underline the link on hover. `columns` uses the same one-character-
    /// per-cell convention as the input `line`.
    public static func match(in line: String, at column: Int) -> (url: String, columns: Range<Int>)? {
        guard !line.isEmpty, column >= 0 else { return nil }
        #if canImport(Darwin)
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        else { return nil }
        let full = NSRange(line.startIndex ..< line.endIndex, in: line)
        var result: (url: String, columns: Range<Int>)?
        detector.enumerateMatches(in: line, options: [], range: full) { match, _, stop in
            guard let match, let r = Range(match.range, in: line) else { return }
            let lower = line.distance(from: line.startIndex, to: r.lowerBound)
            let upper = line.distance(from: line.startIndex, to: r.upperBound)
            if column >= lower, column < upper {
                result = (match.url?.absoluteString ?? String(line[r]), lower ..< upper)
                stop.pointee = true
            }
        }
        return result
        #else
        // `NSDataDetector` isn't implemented in swift-corelibs-foundation (Linux). Fall back to a
        // whitespace-delimited token scan: the token covering `column` is a URL if it carries a
        // `scheme://`. Sufficient for the headless build (URL clicking is a GUI affordance).
        return tokenMatch(in: line, at: column)
        #endif
    }

    /// All URL matches in `line`, ordered by start column.
    /// Unlike `match(in:at:)` which returns only the match touching a specific column, this
    /// returns every URL in the line — used by hint mode to label all visible links at once.
    public static func allMatches(in line: String) -> [(url: String, columns: Range<Int>)] {
        guard !line.isEmpty else { return [] }
        #if canImport(Darwin)
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        else { return [] }
        let full = NSRange(line.startIndex ..< line.endIndex, in: line)
        var results: [(url: String, columns: Range<Int>)] = []
        detector.enumerateMatches(in: line, options: [], range: full) { match, _, _ in
            guard let match, let r = Range(match.range, in: line) else { return }
            let lower = line.distance(from: line.startIndex, to: r.lowerBound)
            let upper = line.distance(from: line.startIndex, to: r.upperBound)
            results.append((match.url?.absoluteString ?? String(line[r]), lower ..< upper))
        }
        return results
        #else
        return []
        #endif
    }

    /// Known file extensions recognized for standalone filenames without directory slashes.
    public static let knownFileExtensions: Set<String> = [
        // Docs & Markdown
        "md", "markdown", "mdown", "mkd", "txt", "text", "rst", "adoc", "pdf", "rtf", "mdx", "tex", "bib",
        "doc", "docx", "ppt", "pptx", "pages", "key", "keynote", "epub", "odt", "ods", "odp",
        // Code & Scripts
        "swift", "c", "h", "cpp", "hpp", "cc", "cxx", "m", "mm", "rs", "go", "py",
        "js", "mjs", "cjs", "jsx", "ts", "mts", "cts", "tsx", "rb", "php", "sh",
        "bash", "zsh", "fish", "pl", "lua", "r", "dart", "cs", "fs", "zig", "nim",
        "vue", "svelte", "java", "kt", "kts", "scala", "asm", "s", "wasm", "gs",
        "ps1", "bat", "hs", "ex", "exs", "erl", "clj", "jl", "sol", "elm", "ml", "tf", "hcl", "prisma", "astro",
        "xcconfig", "entitlements", "strings", "storyboard", "xib", "pbxproj",
        // Config, Data & Web
        "json", "jsonc", "json5", "yaml", "yml", "toml", "xml", "plist", "csv", "tsv",
        "sql", "graphql", "gql", "ini", "conf", "config", "env", "properties", "lock", "log",
        "xlsx", "xls", "numbers", "jsonl", "ndjson", "ipynb", "ics", "vcf", "srt", "vtt", "gpx", "kml",
        "html", "htm", "css", "scss", "sass", "less",
        // Diagrams & Media
        "mermaid", "mmd", "svg", "png", "jpg", "jpeg", "gif", "webp", "ico", "heic", "heif", "tiff", "tif",
        "raw", "dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2",
        "mp4", "mov", "m4v", "webm", "mkv", "mp3", "wav", "m4a",
        // Build & Package
        "diff", "patch", "podspec", "dockerfile", "cmake", "gradle", "proto", "mod", "sum"
    ]

    /// Determines whether a token looks like a file path:
    /// - Starts with `/`, `~`, `./` or `../`
    /// - Otherwise (including `a/b/c.ext`) its file name is a hidden file or has a known extension
    /// - Starts with `.` as a hidden file (e.g. `.gitignore`, `.env`, `.zshrc`)
    /// - Ends with a recognized file extension (e.g. `README.md`, `diagram.mermaid`, `spec.markdown:14:2`)
    public static func isLikelyFilePath(_ token: String) -> Bool {
        if token.contains("://") { return false }
        if token.hasPrefix("~") || token.hasPrefix("/") || token.hasPrefix("./") || token.hasPrefix("../") { return true }
        // A relative "a/b" token is only a path when its file name passes the checks below: a bare
        // slash also appears in prose ("and/or", Thai "แถว/คอลัมน์" with no spaces around it).
        // Strip line:col suffix if present (e.g. "README.md:14:2" or "notes.txt:5")
        let stripped = token.replacingOccurrences(of: #":\d+(?::\d+)?$"#, with: "", options: .regularExpression)
        let clean = stripped.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? stripped

        // Hidden files like .gitignore, .env, .zshrc
        if clean.hasPrefix(".") && clean.count > 1 {
            let rest = clean.dropFirst()
            if rest.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) {
                return true
            }
        }

        // Files with recognized extensions
        guard let dotIndex = clean.lastIndex(of: "."), dotIndex > clean.startIndex else { return false }
        let ext = clean[clean.index(after: dotIndex)...].lowercased()
        return knownFileExtensions.contains(ext)
    }

    /// Detects if the text at `column` in `line` is a file path (absolute, relative, or recognized filename).
    /// Handles single-quoted or double-quoted paths with spaces, and unquoted delimited tokens.
    /// A path the terminal soft-wrapped across rows: when the clicked row's text runs into its
    /// left/right edge and the neighbouring row continues with no space, the rows are joined and
    /// the path detected on the joined text. `columns` is clipped to the clicked row.
    /// ponytail: guesses the wrap from "no space at the seam"; two hard lines that happen to
    /// touch the edge get joined too. Upgrade: expose the engine's per-row wrap flag in the snapshot.
    public static func detectWrappedFilePath(prev: String?, line: String, next: String?, at column: Int) -> (url: String, columns: Range<Int>)? {
        func joins(_ a: String?, _ b: String?) -> Bool {
            guard let a, let b, let last = a.last, let first = b.first else { return false }
            return !last.isWhitespace && !first.isWhitespace
        }
        let before = joins(prev, line) ? prev! : ""
        let after = joins(line, next) ? next! : ""
        guard !before.isEmpty || !after.isEmpty,
              let match = detectFilePath(in: before + line + after, at: before.count + column),
              // Only a token that really crosses a seam, and never a quote-delimited one: quotes on
              // different rows (`"*FTS*" … "Age`) would otherwise pair up into a bogus "path".
              match.columns.lowerBound < before.count || match.columns.upperBound > before.count + line.count,
              !match.url.hasPrefix("\""), !match.url.hasPrefix("'"), !match.url.contains(" ") else { return nil }
        let lo = max(match.columns.lowerBound - before.count, 0)
        let hi = min(match.columns.upperBound - before.count, line.count)
        guard lo < hi else { return nil }
        return (match.url, lo ..< hi)
    }

    public static func detectFilePath(in line: String, at column: Int) -> (url: String, columns: Range<Int>)? {
        let chars = Array(line)
        guard !line.isEmpty, column >= 0, column < chars.count else { return nil }

        // 1. Check for single-quoted path wrapping the column
        var lo = column
        var hi = column
        while lo > 0, chars[lo] != "'" { lo -= 1 }
        while hi < chars.count - 1, chars[hi] != "'" { hi += 1 }
        if lo < hi, chars[lo] == "'", chars[hi] == "'" {
            let token = String(chars[lo...hi])
            let inner = String(token.dropFirst().dropLast())
            if isLikelyFilePath(inner) {
                return (token, lo ..< (hi + 1))
            }
        }

        // 2. Check for double-quoted path wrapping the column
        lo = column
        hi = column
        while lo > 0, chars[lo] != "\"" { lo -= 1 }
        while hi < chars.count - 1, chars[hi] != "\"" { hi += 1 }
        if lo < hi, chars[lo] == "\"", chars[hi] == "\"" {
            let token = String(chars[lo...hi])
            let inner = String(token.dropFirst().dropLast())
            if isLikelyFilePath(inner) {
                return (token, lo ..< (hi + 1))
            }
        }

        // 3. Fallback: Check for unquoted delimited token.
        // Delimiters (quotes, parens, brackets, backticks, < >) stop the token scan.
        func isBoundary(_ c: Character) -> Bool {
            c == " " || c == "\t" || c == "'" || c == "\"" ||
            c == "(" || c == ")" || c == "[" || c == "]" ||
            c == "`" || c == "<" || c == ">"
        }
        if !isBoundary(chars[column]) {
            lo = column
            hi = column
            while lo > 0, !isBoundary(chars[lo - 1]) { lo -= 1 }
            while hi + 1 < chars.count, !isBoundary(chars[hi + 1]) { hi += 1 }
            var token = String(chars[lo...hi])
            while let last = token.last, ").,;:!?'\\\"]>".contains(last) {
                token.removeLast()
            }
            if !token.isEmpty, column < lo + token.count, isLikelyFilePath(token) {
                return (token, lo ..< (lo + token.count))
            }
        }

        return nil
    }

    /// Scheme for a `#123` issue/PR reference; the host resolves it against the terminal's git remote.
    public static let issueRefScheme = "kouen-issue"

    /// All `#123` issue/PR references in `line` (not part of a word, path, URL fragment or `##`).
    public static func allIssueRefs(in line: String) -> [(url: String, columns: Range<Int>)] {
        let chars = Array(line)
        var results: [(url: String, columns: Range<Int>)] = []
        var i = 0
        while i < chars.count {
            defer { i += 1 }
            guard chars[i] == "#" else { continue }
            if i > 0, chars[i - 1].isLetter || chars[i - 1].isNumber || "#/&_-".contains(chars[i - 1]) { continue }
            var j = i + 1
            while j < chars.count, chars[j].isASCII, chars[j].isNumber { j += 1 }
            guard j > i + 1, j - i - 1 <= 7 else { continue }
            if j < chars.count, chars[j].isLetter || chars[j].isNumber || chars[j] == "_" { continue }
            results.append(("\(issueRefScheme):\(String(chars[(i + 1) ..< j]))", i ..< j))
            i = j - 1
        }
        return results
    }

    /// The `#123` reference covering `column`, if any.
    public static func issueRef(in line: String, at column: Int) -> (url: String, columns: Range<Int>)? {
        allIssueRefs(in: line).first { $0.columns.contains(column) }
    }

    /// The web URL for issue/PR `number` given a git `remote` (GitHub `git@` or `https` form).
    /// GitHub redirects `/issues/N` to `/pull/N` when N is a pull request.
    public static func issueWebURL(remote: String, number: String) -> URL? {
        var r = remote.trimmingCharacters(in: .whitespacesAndNewlines)
        if r.hasPrefix("git@github.com:") { r = "https://github.com/" + r.dropFirst("git@github.com:".count) }
        else if r.hasPrefix("ssh://git@github.com/") { r = "https://github.com/" + r.dropFirst("ssh://git@github.com/".count) }
        guard r.hasPrefix("https://github.com/") else { return nil }
        if r.hasSuffix(".git") { r.removeLast(4) }
        if r.hasSuffix("/") { r.removeLast() }
        return URL(string: "\(r)/issues/\(number)")
    }

    /// All file path matches in `line`, ordered by start column.
    public static func allFileMatches(in line: String) -> [(url: String, columns: Range<Int>)] {
        guard !line.isEmpty else { return [] }
        var results: [(url: String, columns: Range<Int>)] = []
        var col = 0
        let chars = Array(line)
        while col < chars.count {
            if let match = detectFilePath(in: line, at: col) {
                results.append(match)
                col = max(col + 1, match.columns.upperBound)
            } else {
                col += 1
            }
        }
        return results
    }

    /// True if `host` is an IPv4 literal in a private (RFC 1918) range — 10.0.0.0/8,
    /// 172.16.0.0/12, or 192.168.0.0/16 — the LAN addresses dev servers print alongside
    /// `localhost` (e.g. Vite's "Network: http://192.168.x.x:5173").
    private static func isPrivateIPv4(_ host: some StringProtocol) -> Bool {
        let parts = host.split(separator: ".")
        guard parts.count == 4 else { return false }
        var octets: [Int] = []
        for part in parts {
            guard let value = Int(part), (0 ... 255).contains(value) else { return false }
            octets.append(value)
        }
        switch octets[0] {
        case 10: return true
        case 172: return (16 ... 31).contains(octets[1])
        case 192: return octets[1] == 168
        default: return false
        }
    }

    /// True if `host` is an IPv6 literal in a link-local (fe80::/10) or unique-local (fc00::/7)
    /// range — the IPv6 analogues of private IPv4 LAN addresses.
    private static func isPrivateIPv6(_ host: some StringProtocol) -> Bool {
        let lower = host.lowercased()
        guard lower.contains(":") else { return false }
        if lower.hasPrefix("fc") || lower.hasPrefix("fd") { return true }
        return ["fe8", "fe9", "fea", "feb"].contains { lower.hasPrefix($0) }
    }

    /// True if `host` is a loopback/unspecified address or a private-LAN IPv4/IPv6 literal —
    /// i.e. an address a local dev server might bind to. Used to decide whether a clicked URL
    /// should open in Kouen's in-app Browser Pane instead of the system browser. `host` may
    /// be bracketed (`[::1]`), as returned from a raw `host:port` token.
    public static func isLocalDevHost(_ host: String) -> Bool {
        var lower = host.lowercased()
        if lower.hasPrefix("["), lower.hasSuffix("]") {
            lower = String(lower.dropFirst().dropLast())
        }
        return lower == "localhost" || lower == "127.0.0.1" || lower == "0.0.0.0"
            || lower == "::1" || isPrivateIPv4(lower) || isPrivateIPv6(lower)
    }

    /// Detects a bare `host:port[/path]` reference to a local or LAN dev server (no `http://`
    /// scheme), e.g. `localhost:3000`, `127.0.0.1:8080/api`, or `192.168.1.5:5173` from
    /// dev-server startup banners. Returns the token with an `http://` scheme prepended (and
    /// `0.0.0.0` rewritten to `localhost`, since `0.0.0.0` isn't directly browsable).
    public static func detectLocalhost(in line: String, at column: Int) -> (url: String, columns: Range<Int>)? {
        let chars = Array(line)
        guard !line.isEmpty, column >= 0, column < chars.count else { return nil }
        func isBoundary(_ c: Character) -> Bool { c == " " || c == "\t" || c == "'" || c == "\"" }
        guard !isBoundary(chars[column]) else { return nil }
        var lo = column
        var hi = column
        while lo > 0, !isBoundary(chars[lo - 1]) { lo -= 1 }
        while hi + 1 < chars.count, !isBoundary(chars[hi + 1]) { hi += 1 }
        var token = String(chars[lo ... hi])
        while let last = token.last, ").,;:!?'\\\"]>".contains(last) {
            token.removeLast()
            hi -= 1
        }
        guard hi >= lo, column <= hi else { return nil }

        var rest = Substring(token)
        let scheme: String
        if rest.lowercased().hasPrefix("https://") {
            scheme = "https://"
            rest = rest.dropFirst(scheme.count)
        } else if rest.lowercased().hasPrefix("http://") {
            scheme = "http://"
            rest = rest.dropFirst(scheme.count)
        } else {
            scheme = "http://"
        }

        let hostAndPath = rest.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        let hostPort = hostAndPath[0]
        let host: Substring
        if hostPort.hasPrefix("[") {
            // Bracketed IPv6 literal, e.g. "[fe80::1]:8080" — the host is everything
            // between the brackets, since the address itself contains colons.
            guard let closeBracket = hostPort.firstIndex(of: "]") else { return nil }
            host = hostPort[hostPort.index(after: hostPort.startIndex) ..< closeBracket]
        } else {
            host = hostPort.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)[0]
        }
        guard isLocalDevHost(String(host)) else {
            return nil
        }
        let normalizedHostPort = host.lowercased() == "0.0.0.0" ? hostPort.replacingOccurrences(of: "0.0.0.0", with: "localhost") : String(hostPort)
        let path = hostAndPath.count > 1 ? "/" + hostAndPath[1] : ""
        return (scheme + normalizedHostPort + path, lo ..< (hi + 1))
    }

    #if !canImport(Darwin)
    private static func tokenMatch(in line: String, at column: Int) -> (url: String, columns: Range<Int>)? {
        let chars = Array(line)
        guard column < chars.count else { return nil }
        func isBoundary(_ c: Character) -> Bool { c == " " || c == "\t" }
        guard !isBoundary(chars[column]) else { return nil }
        var lo = column
        var hi = column
        while lo > 0, !isBoundary(chars[lo - 1]) { lo -= 1 }
        while hi + 1 < chars.count, !isBoundary(chars[hi + 1]) { hi += 1 }
        var token = String(chars[lo ... hi])
        while let last = token.last, ").,;:!?'\\\"]>".contains(last) { token.removeLast() }
        guard let schemeEnd = token.range(of: "://"),
              token[token.startIndex ..< schemeEnd.lowerBound].allSatisfy({ $0.isLetter }),
              schemeEnd.lowerBound != token.startIndex
        else { return nil }
        return (token, lo ..< (lo + token.count))
    }
    #endif
}
