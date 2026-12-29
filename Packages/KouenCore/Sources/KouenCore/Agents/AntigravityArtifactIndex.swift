import Foundation

/// A document agy wrote for the user in its session folder: a plan, a walkthrough or an HTML preview.
public struct AntigravityArtifact: Equatable, Sendable {
    public let url: URL
    public let title: String
    public let summary: String?

    public init(url: URL, title: String, summary: String? = nil) {
        self.url = url
        self.title = title
        self.summary = summary
    }

    public var isWebPage: Bool { ["html", "htm"].contains(url.pathExtension.lowercased()) }
}

/// Lists agy's documents, newest first. Agy keeps them at the top of `brain/<session>`, next to a
/// `<name>.metadata.json`; screenshots and scratch files live there too and are left out.
public enum AntigravityArtifactIndex {
    private struct Metadata: Decodable {
        let summary: String?
        let userFacing: Bool?
    }

    public static func artifacts(
        sessionID: String,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [AntigravityArtifact] {
        // The id comes from a recorded session; only a UUID may become part of a path.
        guard let id = UUID(uuidString: sessionID)?.uuidString.lowercased() else { return [] }
        let found = [".gemini/antigravity-cli/brain", ".gemini/antigravity/brain"].flatMap { base in
            documents(in: home.appendingPathComponent(base, isDirectory: true).appendingPathComponent(id, isDirectory: true))
        }
        return found.sorted { $0.modified > $1.modified }.map(\.artifact)
    }

    private static func documents(in folder: URL) -> [(artifact: AntigravityArtifact, modified: Date)] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles
        )) ?? []
        return files.compactMap { file in
            guard ["md", "html", "htm"].contains(file.pathExtension.lowercased()),
                  let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true else { return nil }
            let metadata = (try? Data(contentsOf: file.appendingPathExtension("metadata.json")))
                .flatMap { try? JSONDecoder().decode(Metadata.self, from: $0) }
            guard metadata?.userFacing != false else { return nil }
            let words = file.deletingPathExtension().lastPathComponent
                .split(whereSeparator: { "-_ ".contains($0) }).joined(separator: " ")
            let artifact = AntigravityArtifact(
                url: file, title: words.prefix(1).uppercased() + words.dropFirst(), summary: metadata?.summary
            )
            return (artifact, values.contentModificationDate ?? .distantPast)
        }
    }
}
