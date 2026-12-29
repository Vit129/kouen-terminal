import Foundation
import KouenSettings

enum FileTreeShellCommand {
    static func containsControlCharacters(_ value: String) -> Bool {
        let disallowed = CharacterSet.controlCharacters.union(.newlines)
        return value.unicodeScalars.contains { disallowed.contains($0) }
    }

    static func refusedMessage(for path: String) -> String {
        let disallowed = CharacterSet.controlCharacters.union(.newlines)
        let name = (path as NSString).lastPathComponent
        let sanitized = String(String.UnicodeScalarView(name.unicodeScalars.filter { !disallowed.contains($0) }))
        return "Refused to send \"\(sanitized)\": name contains control characters"
    }

    static func cdCommand(path: String) -> String? {
        guard !containsControlCharacters(path) else { return nil }
        return "cd -- \(ShellQuoting.quote(path))"
    }

    static func resolveCDCommand(
        rawPath: String,
        cwd: String,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        zoxideQuery: (String) -> String? = { _ in nil }
    ) -> String? {
        guard !containsControlCharacters(rawPath) else { return nil }
        let expanded = (rawPath as NSString).expandingTildeInPath
        let resolved = expanded.hasPrefix("/") ? expanded : (cwd + "/" + expanded)
        let canonical = URL(fileURLWithPath: resolved, isDirectory: true).standardized.path
        let target: String
        if fileExists(canonical) {
            target = canonical
        } else if let zResult = zoxideQuery(rawPath) {
            target = zResult
        } else {
            target = canonical
        }
        return cdCommand(path: target)
    }

    static func openCommand(action: String, path: String) -> String? {
        guard !containsControlCharacters(path) else { return nil }
        let quoted = ShellQuoting.quote(path)
        switch action {
        case "vi":
            return "vi -- \(quoted)\r"
        case "cat":
            return "cat -- \(quoted)\r"
        default:
            return "open \(quoted)\r"
        }
    }
}
