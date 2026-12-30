import KouenCore
import SwiftUI

/// Text found inside the files of the tree's folder, listed under the files whose name matches.
enum FileTreeTextSearch {
    static let limit = 50
    private static let shortestQuery = 2

    /// Reading a whole home folder is slow and makes macOS ask for access to private folders.
    static func canSearch(_ query: String, root: String, home: String = NSHomeDirectory()) -> Bool {
        query.count >= shortestQuery && !isTooWide(root, home: home)
    }

    static func isTooWide(_ root: String, home: String = NSHomeDirectory()) -> Bool {
        let folder = URL(fileURLWithPath: root).standardizedFileURL.path
        let homeFolder = URL(fileURLWithPath: home).standardizedFileURL.path
        return folder == homeFolder || homeFolder.hasPrefix(folder == "/" ? folder : folder + "/")
    }

    /// What to say under the results, so an empty list never looks broken. `matches` is nil while searching.
    static func note(
        query: String, root: String, hasFiles: Bool, matches: [PaletteGrepMatch]?, home: String = NSHomeDirectory()
    ) -> String? {
        guard !query.isEmpty else { return nil }
        if isTooWide(root, home: home) {
            return "Only file names are searched here. To search text, choose a project in the folder menu above."
        }
        guard let matches else { return "Searching…" }
        return hasFiles || !matches.isEmpty ? nil
            : "No file name or text matches. Text in files that Git ignores is not searched."
    }

    /// Nil when newer typing took over. Names appear first; this waits until typing stops.
    /// Reads the hidden files the tree shows, no others.
    static func matches(query: String, root: String, hidden: FileTreeScanOptions) async -> [PaletteGrepMatch]? {
        guard canSearch(query, root: root) else { return [] }
        guard (try? await Task.sleep(for: .milliseconds(400))) != nil else { return nil }
        let found = await PaletteFileSearch.contents(
            matching: query, isRegex: false, root: root, limit: limit, hidden: hidden
        )
        guard !Task.isCancelled else { return nil }
        return hidden.showsHiddenFiles ? found : found.filter { !$0.filename.hasPrefix(".") }
    }
}

struct FileTreeTextMatches: View {
    let matches: [PaletteGrepMatch]
    let onOpen: (PaletteGrepMatch) -> Void

    var body: some View {
        let c = KouenDesign.chrome
        Section {
            ForEach(matches, id: \.ordinal) { match in
                Button { onOpen(match) } label: {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(match.text)
                            .font(KouenDesign.Typography.SUI.rowMeta)
                            .foregroundStyle(Color(nsColor: c.textPrimary))
                            .lineLimit(1)
                        Text("\(match.relativePath):\(match.line)")
                            .font(KouenDesign.Typography.SUI.caption)
                            .foregroundStyle(Color(nsColor: c.textTertiary))
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("\(match.relativePath):\(match.line)")
            }
        } header: {
            Text(matches.count == FileTreeTextSearch.limit ? "Text in files (first \(matches.count))" : "Text in files")
        }
    }
}

struct FileTreeSearchNote: View {
    let text: String

    var body: some View {
        Text(text)
            .font(KouenDesign.Typography.SUI.caption)
            .foregroundStyle(Color(nsColor: KouenDesign.chrome.textSecondary))
            // A sidebar list keeps its rows to one line otherwise.
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
    }
}
