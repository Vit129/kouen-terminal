import Foundation
import KouenGit

/// One selectable worktree in the split picker.
struct SplitWorktreeItem: Equatable, Sendable {
    let path: String
    /// Branch name, or "(detached)" / the folder name when there is no branch.
    let title: String
    /// Path with `~` abbreviation, for display next to the title.
    let shortPath: String
}

/// Pure logic for the "pick a worktree when splitting" popup: porcelain parsing, preselect,
/// digit selection. No AppKit, no git process, so it is unit-testable.
enum SplitWorktreePickerLogic {
    /// The popup numbers items 1-9, so more than nine worktrees are cut off.
    static let maxItems = 9

    /// Parses `git worktree list --porcelain`; bare entries are not usable as a shell cwd.
    static func items(fromPorcelain porcelain: String) -> [SplitWorktreeItem] {
        items(from: GitParsers.parseWorktreeList(porcelain: porcelain))
    }

    static func items(from worktrees: [GitWorktreeInfo]) -> [SplitWorktreeItem] {
        worktrees.filter { !$0.isBare }.prefix(maxItems).map { info in
            let folder = (info.path as NSString).lastPathComponent
            return SplitWorktreeItem(
                path: info.path,
                title: info.branch ?? (info.isDetached ? "(detached) \(folder)" : folder),
                shortPath: (info.path as NSString).abbreviatingWithTildeInPath
            )
        }
    }

    /// With fewer than 2 worktrees there is nothing to choose: split immediately.
    static func needsPicker(_ items: [SplitWorktreeItem]) -> Bool { items.count >= 2 }

    /// Index of the item whose path is the longest prefix of `folder` (main checkout contains
    /// `.kouen-worktrees/*`, so the longest match is the real owner).
    static func index(containing folder: String?, in items: [SplitWorktreeItem]) -> Int? {
        guard let folder, !folder.isEmpty else { return nil }
        let target = trimmed(folder)
        var best: (index: Int, length: Int)?
        for (i, item) in items.enumerated() {
            let path = trimmed(item.path)
            guard target == path || target.hasPrefix(path + "/") else { continue }
            if best == nil || path.count > best!.length { best = (i, path.count) }
        }
        return best?.index
    }

    /// Remembered pick (if it still exists) > worktree containing the current folder > first.
    static func preselect(items: [SplitWorktreeItem], currentFolder: String?, remembered: String?) -> Int {
        if let remembered, let i = items.firstIndex(where: { trimmed($0.path) == trimmed(remembered) }) { return i }
        return index(containing: currentFolder, in: items) ?? 0
    }

    /// Digit key "1"-"9" to a 0-based index; nil when out of range.
    static func index(forDigit digit: Int, count: Int) -> Int? {
        digit >= 1 && digit <= min(count, maxItems) ? digit - 1 : nil
    }

    private static func trimmed(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}

/// In-memory worktree lists per repo (keyed by the first, main worktree path), so the popup
/// opens without waiting for git. Filled by a background refresh; main-thread use only.
struct SplitWorktreeCache {
    private var repos: [String: [SplitWorktreeItem]] = [:]

    mutating func store(_ items: [SplitWorktreeItem]) {
        guard let key = items.first?.path else { return }
        repos[key] = items
    }

    /// The cached list of the repo owning `folder`, or nil when unknown (cache cold).
    func items(containing folder: String?) -> [SplitWorktreeItem]? {
        var best: (items: [SplitWorktreeItem], length: Int)?
        for items in repos.values {
            guard let i = SplitWorktreePickerLogic.index(containing: folder, in: items) else { continue }
            if best == nil || items[i].path.count > best!.length { best = (items, items[i].path.count) }
        }
        return best?.items
    }
}

/// Last worktree the user picked per tab (in memory only).
struct SplitWorktreeTabMemory {
    private var picks: [UUID: String] = [:]

    mutating func remember(_ path: String, tab: UUID) { picks[tab] = path }
    func remembered(tab: UUID) -> String? { picks[tab] }
}
