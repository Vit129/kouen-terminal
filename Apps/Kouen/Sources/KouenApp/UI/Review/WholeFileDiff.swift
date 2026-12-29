import Foundation
import KouenCore

/// A changed file from its first line to its last, with the old and the new lines.
struct WholeFileDiff: Sendable {
    let file: ReviewDiff.File
    /// The patch this was made from; nothing in it can be commented on once that changed.
    let sourcePatch: String
    /// Comments belong to lines of the patch. Maps a line's id here to the same line there.
    let commentable: [Int: ReviewDiff.Line]

    init(file: ReviewDiff.File, source: ReviewDiff.File) {
        struct Place: Hashable {
            let line: Int, oldLine: Int?, text: String
            init(_ line: ReviewDiff.Line) { (self.line, oldLine, text) = (line.line, line.oldLine, line.text) }
        }
        let inSource = Dictionary(source.lines.map { (Place($0), $0) }, uniquingKeysWith: { first, _ in first })
        self.file = file
        sourcePatch = source.patch
        commentable = Dictionary(uniqueKeysWithValues: file.lines.compactMap { line in
            inSource[Place(line)].map { (line.id, $0) }
        })
    }
}

extension ReviewDiff.File {
    /// Something of the old file is left to compare with.
    var hasOldLines: Bool { lines.contains { $0.oldLine != nil } }
}

extension ReviewDiff {
    /// More lines of context than a file that fits the review limit has.
    private static let everyLine = "--unified=1000000"

    static func wholeFile(_ file: File, root: String) async throws -> WholeFileDiff {
        // The patch of a new file is all of it.
        guard file.kind != .untracked else { return WholeFileDiff(file: file, source: file) }
        let patch = try await run(
            diffFlags + (file.kind == .staged ? ["--cached"] : []) + [everyLine, "--", file.path], at: root)
        return WholeFileDiff(file: File(path: file.path, kind: file.kind, patch: patch), source: file)
    }

    /// The file at `path` compared with the last commit, staged or not. `nil` when nothing of the
    /// old file is there to show: it is unchanged, new, binary, too large or not in Git.
    static func changedFile(atPath path: String) async -> File? {
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard let patch = try? await run(
            diffFlags + [everyLine, "HEAD", "--", url.lastPathComponent], at: url.deletingLastPathComponent().path)
        else { return nil }
        let file = File(path: path, kind: .unstaged, patch: patch)
        return file.hasOldLines ? file : nil
    }
}
