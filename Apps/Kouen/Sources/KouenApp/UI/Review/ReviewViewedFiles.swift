import Foundation

/// Which changed files the user has marked as viewed. A mark holds the patch it was made on, so a
/// file that changes again counts as not viewed.
struct ReviewViewedFiles: Equatable {
    private var patches: [String: String] = [:]

    func contains(_ file: ReviewDiff.File) -> Bool { patches[file.id] == file.patch }

    func count(in files: [ReviewDiff.File]) -> Int { files.count(where: contains) }

    mutating func set(_ viewed: Bool, for file: ReviewDiff.File) {
        patches[file.id] = viewed ? file.patch : nil
    }

    /// The next file still to view after `id`, starting over from the top; nil when all are viewed.
    func next(after id: String, in files: [ReviewDiff.File]) -> ReviewDiff.File? {
        let start = files.firstIndex { $0.id == id }.map { $0 + 1 } ?? 0
        return (files[start...] + files[..<start]).first { !contains($0) }
    }
}
