import Foundation
import KouenGit
import KouenCore

struct ReviewDiff: Sendable {
    enum Kind: String, Hashable, Sendable {
        case staged = "Staged"
        case unstaged = "Unstaged"
        case untracked = "New"
    }

    struct Line: Hashable, Sendable, Identifiable {
        let id: Int
        let hunk: Int
        let line: Int
        let text: String
        let oldLine: Int?
    }

    struct File: Sendable, Identifiable {
        let path: String
        let kind: Kind
        let patch: String
        var id: String { kind.rawValue + ":" + path }

        let lines: [Line]
        let additions: Int
        let deletions: Int

        init(path: String, kind: Kind, patch: String) {
            self.path = path
            self.kind = kind
            self.patch = patch
            self.lines = Self.parseLines(patch)
            self.additions = lines.count { $0.text.hasPrefix("+") }
            self.deletions = lines.count { $0.text.hasPrefix("-") }
        }

        private static func parseLines(_ patch: String) -> [Line] {
            var old = 0
            var new = 0
            return GitParsers.parseDiffHunks(patch).hunks.enumerated().flatMap { hunkIndex, hunk -> [(Int, Int, String, Int?)] in
                guard let header = hunk.first else { return [] }
                let ranges = header.split(separator: " ")
                guard ranges.count >= 3,
                      let oldRange = ranges[1].dropFirst().split(separator: ",").first,
                      let newRange = ranges[2].dropFirst().split(separator: ",").first,
                      let oldStart = Int(oldRange), let newStart = Int(newRange) else { return [] }
                old = oldStart
                new = newStart
                return hunk.dropFirst().compactMap { text in
                    switch text.first {
                    case "-": defer { old += 1 }; return (hunkIndex, old, text, old)
                    case "+": defer { new += 1 }; return (hunkIndex, new, text, nil)
                    case " ": defer { new += 1; old += 1 }; return (hunkIndex, new, text, old)
                    default: return nil
                    }
                }
            }.enumerated().map { Line(id: $0.offset, hunk: $0.element.0, line: $0.element.1, text: $0.element.2, oldLine: $0.element.3) }
        }
    }

    let root: String
    let files: [File]

    struct LoadError: LocalizedError {
        let errorDescription: String?
    }

    static func run(_ arguments: [String], at directory: String, allowDifference: Bool = false) async throws -> String {
        try Task.checkCancellation()
        let result = await ProcessRunner.runAsync(
            executable: GitRunner.shared.gitExecutableURL.path,
            arguments: ["-C", directory] + arguments,
            timeout: 10
        )
        try Task.checkCancellation()
        guard !result.stdoutWasTruncated else {
            throw LoadError(errorDescription: "Git output exceeded the review limit. Narrow the changes and refresh.")
        }
        guard !result.isTimedOut, result.exitCode == 0 || (allowDifference && result.exitCode == 1) else {
            throw LoadError(errorDescription: result.stderr.isEmpty ? "Git could not load changes." : result.stderr)
        }
        return result.stdout
    }

    static func worktreeRoot(cwd: String) async throws -> String {
        try await run(["rev-parse", "--show-toplevel"], at: cwd).trimmingCharacters(in: .newlines)
    }

    /// Identifies the content of a worktree's changes, to tell whether they moved on.
    struct Fingerprint: Equatable, Sendable {
        let root: String
        let tracked: String
        let untracked: [String]
        var isClean: Bool { tracked.isEmpty && untracked.isEmpty }
    }

    /// `nil` when `cwd` is not in a Git worktree or its changes are too large to review.
    static func fingerprint(cwd: String) async -> Fingerprint? {
        guard let root = try? await worktreeRoot(cwd: cwd),
              let tracked = try? await run(["diff", "--no-ext-diff", "--no-textconv", "--no-color", "HEAD", "--"], at: root),
              let paths = try? await run(["ls-files", "--others", "--exclude-standard", "-z"], at: root)
        else { return nil }
        // New files have no Git object to compare, so their size and date stand in for content.
        let untracked = paths.split(separator: "\0").map { path in
            let attributes = try? FileManager.default.attributesOfItem(atPath: root + "/" + path)
            let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0
            return "\(path):\(attributes?[.size] as? Int ?? 0):\(modified)"
        }
        return Fingerprint(root: root, tracked: tracked, untracked: untracked)
    }

    /// The file to show after a live refresh: the first whose patch is new or changed.
    static func firstChangedFile(from old: [File], to new: [File]) -> File? {
        let patches = Dictionary(old.map { ($0.id, $0.patch) }, uniquingKeysWith: { first, _ in first })
        return new.first { patches[$0.id] != $0.patch }
    }

    static let diffFlags = ["--literal-pathspecs", "diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--no-color"]

    static func load(cwd: String, restrictingTo selection: [File]? = nil) async throws -> Self {
        let root = try await worktreeRoot(cwd: cwd)
        let stagedPaths = selection?.filter { $0.kind == .staged }.map(\.path)
        let unstagedPaths = selection?.filter { $0.kind == .unstaged }.map(\.path)
        let selectedNewPaths = selection?.filter { $0.kind == .untracked }.map(\.path)

        async let stagedRaw: String = (stagedPaths?.isEmpty == true)
            ? ""
            : run(diffFlags + ["--cached", "--raw", "-z", "--patch", "--"] + (stagedPaths ?? []), at: root)
        async let unstagedRaw: String = (unstagedPaths?.isEmpty == true)
            ? ""
            : run(diffFlags + ["--raw", "-z", "--patch", "--"] + (unstagedPaths ?? []), at: root)
        async let newPathsRaw: String = (selectedNewPaths?.isEmpty == true)
            ? ""
            : run(["--literal-pathspecs", "ls-files", "--others", "--exclude-standard", "-z", "--"] + (selectedNewPaths ?? []), at: root)

        let (stagedOut, unstagedOut, newPaths) = try await (stagedRaw, unstagedRaw, newPathsRaw)
        var files: [File] = []
        if !stagedOut.isEmpty { files += try parseFiles(stagedOut, kind: .staged) }
        if !unstagedOut.isEmpty { files += try parseFiles(unstagedOut, kind: .unstaged) }
        for path in newPaths.split(separator: "\0").map(String.init) {
            if let synthetic = synthesizeUntrackedPatch(path: path, root: root) {
                files.append(File(path: path, kind: .untracked, patch: synthetic))
            } else {
                let patch = try await run(diffFlags + ["--no-index", "--", "/dev/null", "./" + path],
                    at: root, allowDifference: true)
                files.append(File(path: path, kind: .untracked, patch: patch))
            }
        }
        return Self(root: root, files: files)
    }

    /// Synthesizes a unified added-file patch directly in Swift for small UTF-8 untracked
    /// files, avoiding one `git diff --no-index` subprocess fork per new file.
    private static func synthesizeUntrackedPatch(path: String, root: String) -> String? {
        let fullURL = URL(fileURLWithPath: root).appendingPathComponent(path)
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: fullURL.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              let size = attrs[.size] as? Int, size <= 256_000,
              let data = try? Data(contentsOf: fullURL),
              !data.contains(0),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        var lines = text.components(separatedBy: "\n")
        if text.hasSuffix("\n"), !lines.isEmpty { lines.removeLast() }
        if lines.isEmpty {
            return "diff --git a/\(path) b/\(path)\nnew file mode 100644\n--- /dev/null\n+++ b/\(path)\n"
        }
        let body = lines.map { "+" + $0 }.joined(separator: "\n")
        return "diff --git a/\(path) b/\(path)\nnew file mode 100644\n--- /dev/null\n+++ b/\(path)\n@@ -0,0 +1,\(lines.count) @@\n\(body)\n"
    }

    static func loadPRPatch(root: String, head: PRFeedbackHead) async throws -> [File] {
        let mergeBase = try await run(["merge-base", head.baseRefOid, head.headRefOid], at: root)
            .trimmingCharacters(in: .newlines)
        let patch = try await run([
            "--literal-pathspecs", "diff", "--no-ext-diff", "--no-textconv", "--find-renames", "--no-color",
            "--raw", "-z", "--patch", mergeBase, head.headRefOid, "--"
        ], at: root)
        return try parseFiles(patch, kind: .unstaged)
    }

    private static func parseFiles(_ result: String, kind: Kind) throws -> [File] {
        guard !result.isEmpty else { return [] }
        guard let boundary = result.range(of: "\0\0") else {
            throw LoadError(errorDescription: "Git returned an incomplete patch.")
        }
        var fields = result[..<boundary.lowerBound].split(separator: "\0").makeIterator()
        var paths: [String] = []
        while let header = fields.next() {
            guard header.hasPrefix(":"), let source = fields.next() else {
                throw LoadError(errorDescription: "Git returned an incomplete file record.")
            }
            let status = header.split(separator: " ").last?.first
            if status == "R" || status == "C" {
                guard let destination = fields.next() else {
                    throw LoadError(errorDescription: "Git returned an incomplete rename record.")
                }
                paths.append(String(destination))
            } else {
                paths.append(String(source))
            }
        }
        let payload = result[boundary.upperBound...]
        let patches = payload.components(separatedBy: "\ndiff --git ")
        guard paths.count == patches.count,
              payload.hasPrefix("diff --git ") else {
            throw LoadError(errorDescription: "Git returned inconsistent file and patch lists.")
        }
        return zip(paths, patches).enumerated().map { index, pair in
            let (path, patch) = pair
            return File(path: path, kind: kind, patch: index == 0 ? patch : "diff --git " + patch)
        }
    }
}
