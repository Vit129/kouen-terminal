import Foundation
import KouenCore

struct PaletteFileEntry: Sendable {
    let path: String
    let relativePath: String
    let fileName: String
}

struct PaletteGrepMatch: Equatable, Sendable {
    let absolutePath: String
    let relativePath: String
    let filename: String
    let line: Int
    let column: Int
    let text: String
    let ordinal: Int
}

/// File names and file contents under the folder of the current session.
enum PaletteFileSearch {
    static func fileEntries(rootPath: String) -> [PaletteFileEntry] {
        let rootURL = URL(fileURLWithPath: rootPath)
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        let enumerator = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        )
        var entries: [PaletteFileEntry] = []
        while let url = enumerator?.nextObject() as? URL {
            if Task.isCancelled { break }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            if values?.isDirectory == true {
                let name = url.lastPathComponent
                if name == "node_modules" || name == ".git" || name == ".build" || name == "DerivedData" {
                    enumerator?.skipDescendants()
                }
                continue
            }
            guard values?.isRegularFile == true else { continue }
            let path = url.path
            let relativePath = path.hasPrefix(rootPrefix) ? String(path.dropFirst(rootPrefix.count)) : url.lastPathComponent
            entries.append(PaletteFileEntry(path: path, relativePath: relativePath, fileName: url.lastPathComponent))
            if entries.count >= 5000 { break }
        }
        return entries
    }

    /// Cancelling the calling task stops the process, so typing never leaves searches running.
    static func contents(matching query: String, isRegex: Bool, root: String, limit: Int) async -> [PaletteGrepMatch] {
        let ripgrep = ["/opt/homebrew/bin/rg", "/usr/local/bin/rg", "/usr/bin/rg"]
            .first { FileManager.default.fileExists(atPath: $0) }
        let arguments = if ripgrep != nil {
            ["--line-number", "--column", "--no-heading", "--color=never", "--max-columns=400", "--max-columns-preview"]
                + (isRegex ? [] : ["--fixed-strings", "--smart-case"])
                + ["--max-count=\(limit)", "-e", query, "."]
        } else {
            [isRegex ? "-rnI" : "-rnIF", "-e", query, "."]
        }
        let result = await ProcessRunner.runAsync(
            executable: ripgrep ?? "/usr/bin/grep", arguments: arguments, in: root, timeout: 15
        )
        // 1 is "no match"; 2 comes with matches when only some files could not be read.
        guard result.exitCode == 0 || result.exitCode == 2 || result.isTimedOut else { return [] }
        return PaletteSearchLogic.grepMatches(output: result.stdout, root: root, limit: limit)
    }
}
