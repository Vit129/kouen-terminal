import AppKit
import KouenGit

/// Owns the worktree cache + per-tab memory and decides whether a split needs the picker.
/// Git never runs on the main thread: the cache is filled by `refresh`, and a cold cache means
/// "split immediately in the current folder".
@MainActor
final class SplitWorktreePickerController {
    enum Outcome: Equatable {
        /// Split now; `cwd` nil keeps the daemon's own folder fallback chain.
        case split(cwd: String?)
        case cancel
    }

    private var cache = SplitWorktreeCache()
    private var memory = SplitWorktreeTabMemory()
    private var refreshing: Set<String> = []
    private var popover: SplitWorktreePopover?

    func choose(tabID: UUID, currentFolder: String?, anchor: NSView?, completion: @escaping (Outcome) -> Void) {
        refresh(folder: currentFolder)
        guard popover == nil, let anchor, anchor.window != nil,
              let items = cache.items(containing: currentFolder),
              SplitWorktreePickerLogic.needsPicker(items)
        else {
            completion(.split(cwd: nil))
            return
        }
        let selected = SplitWorktreePickerLogic.preselect(
            items: items, currentFolder: currentFolder, remembered: memory.remembered(tab: tabID)
        )
        let picker = SplitWorktreePopover(items: items, selected: selected) { [weak self] item in
            self?.popover = nil
            guard let item else { return completion(.cancel) }
            self?.memory.remember(item.path, tab: tabID)
            completion(.split(cwd: item.path))
        }
        popover = picker
        picker.show(relativeTo: anchor)
    }

    /// Re-reads `git worktree list` off the main thread and stores the result.
    func refresh(folder: String?) {
        guard let folder, !folder.isEmpty, refreshing.insert(folder).inserted else { return }
        Task.detached(priority: .utility) { [weak self] in
            let items = SplitWorktreePickerLogic.items(from: GitService.shared.listWorktrees(for: folder))
            await MainActor.run {
                self?.refreshing.remove(folder)
                self?.cache.store(items)
            }
        }
    }
}
