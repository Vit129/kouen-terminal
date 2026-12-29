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
    static func contents(
        matching query: String, isRegex: Bool, root: String, limit: Int, hidden: FileTreeScanOptions = .init()
    ) async -> [PaletteGrepMatch] {
        let ripgrep = ["/opt/homebrew/bin/rg", "/usr/local/bin/rg", "/usr/bin/rg"]
            .first { FileManager.default.fileExists(atPath: $0) }
        let arguments = if ripgrep != nil {
            ["--line-number", "--column", "--no-heading", "--color=never", "--max-columns=400", "--max-columns-preview"]
                + (isRegex ? [] : ["--fixed-strings", "--smart-case"])
                + hiddenArguments(hidden)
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

    /// Files Git ignores stay out either way.
    private static func hiddenArguments(_ options: FileTreeScanOptions) -> [String] {
        guard options.showsHiddenFiles || options.showsHiddenFolders else { return [] }
        let folders = [".git", "node_modules", ".build", "DerivedData"] + (options.showsHiddenFolders ? [] : [".*/"])
        return ["--hidden"] + folders.flatMap { ["-g", "!\($0)"] }
    }
}

/// Files of several projects, read once.
@MainActor
final class PaletteOtherFiles {
    private let roots: [String]
    private var scan: Task<[PaletteFileEntry], Never>?

    init(roots: [String]) { self.roots = roots }

    deinit { scan?.cancel() }

    func matching(_ query: String, limit: Int) async -> [PaletteFileEntry] {
        let scan = scan ?? Task.detached(priority: .utility) { [roots] in
            // Only a repository: a session in the home folder must not read the whole home folder.
            roots.filter { FileManager.default.fileExists(atPath: $0 + "/.git") }
                .flatMap { Task.isCancelled ? [] : PaletteFileSearch.fileEntries(rootPath: $0) }
        }
        self.scan = scan
        let entries = await scan.value
        guard !Task.isCancelled else { return [] }
        return await Task.detached(priority: .userInitiated) {
            PaletteSearchLogic.files(entries, matching: query, limit: limit).map(\.entry)
        }.value
    }
}
