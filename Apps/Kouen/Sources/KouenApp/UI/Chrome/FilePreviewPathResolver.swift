import AppKit
import KouenCore

/// Resolves terminal-clicked and vi-command paths against the current workbench CWD.
@MainActor
enum FilePreviewPathResolver {
    static func currentWorkbenchCWD(currentFilePath: String?) -> String {
        let coordinator = SessionCoordinator.shared
        return WorkbenchContextResolver.resolve(
            snapshot: coordinator.snapshot,
            focusedSurfaceID: coordinator.activeSurfaceID,
            currentFilePath: currentFilePath
        )?.cwd ?? FileManager.default.currentDirectoryPath
    }

    static func resolveTerminalLinkPath(_ path: String, currentFilePath: String?) -> String? {
        var expanded = (path as NSString).expandingTildeInPath
        let cwd = currentWorkbenchCWD(currentFilePath: currentFilePath)
        if !expanded.hasPrefix("/") { expanded = (cwd as NSString).appendingPathComponent(expanded) }
        if FileManager.default.fileExists(atPath: expanded) { return expanded }
        let query = expanded.hasPrefix(cwd + "/")
            ? String(expanded.dropFirst(cwd.count + 1))
            : (expanded as NSString).lastPathComponent
        switch FuzzyPathResolver.resolve(query: query, root: cwd, limit: 50) {
        case .unique(let match):
            return match
        case .ambiguous(let matches):
            let exact = matches.filter { ($0 as NSString).lastPathComponent == (query as NSString).lastPathComponent }
            return FuzzyPathResolver.newestModified(exact.isEmpty ? matches : exact)
        case .none:
            return nil
        }
    }

    static func resolveViPath(_ path: String, command: String, currentFilePath: String?) -> String? {
        var expanded = (path as NSString).expandingTildeInPath
        let cwd = currentWorkbenchCWD(currentFilePath: currentFilePath)
        if !expanded.hasPrefix("/") { expanded = (cwd as NSString).appendingPathComponent(expanded) }
        if !FileManager.default.fileExists(atPath: expanded) {
            switch FuzzyPathResolver.resolve(query: path, root: cwd, limit: 5) {
            case .none:
                DisplayMessage.show("\(command): no match")
                return nil
            case .unique(let match):
                return match
            case .ambiguous(let matches):
                DisplayMessage.show(matches.enumerated().map { "\($0.offset + 1): \($0.element)" }.joined(separator: "\n"))
                return nil
            }
        }
        return expanded
    }

    static func shellQuote(_ value: String) -> String {
        ShellQuoting.quote(value)
    }
}

extension FilePreviewCoordinator {
    func handleViQuit() {
        if let activeID = activeFileTabIDForCommands { closeFileTab(id: activeID) }
    }

    func handleViOpen(path: String) {
        guard let resolved = FilePreviewPathResolver.resolveViPath(path, command: "edit", currentFilePath: currentFilePath) else { return }
        openFileTab(path: resolved)
    }

    func handleViSplit(path: String, direction: SplitDirection) {
        guard let expanded = FilePreviewPathResolver.resolveViPath(path, command: "split", currentFilePath: currentFilePath) else { return }
        SessionCoordinator.shared.splitActivePaneAndRun(
            direction: direction,
            command: "${EDITOR:-vi} \(FilePreviewPathResolver.shellQuote(expanded))"
        )
    }

    func handleViFind(query: String) {
        let root = FilePreviewPathResolver.currentWorkbenchCWD(currentFilePath: currentFilePath)
        switch FuzzyPathResolver.resolve(query: query, root: root, limit: 5) {
        case .none:
            DisplayMessage.show("find: no match")
        case .unique(let path):
            openFileTab(path: path)
        case .ambiguous(let matches):
            DisplayMessage.show(matches.enumerated().map { "\($0.offset + 1): \($0.element)" }.joined(separator: "\n"))
        }
    }

    func handleViNextBuffer(delta: Int) {
        let tabs = openFileTabsForCommands
        guard !tabs.isEmpty, let activeID = activeFileTabIDForCommands else { return }
        let idx = tabs.firstIndex(where: { $0.id == activeID }) ?? 0
        selectFileTab(id: tabs[(idx + delta + tabs.count) % tabs.count].id)
    }

    func resolveTerminalLinkPath(_ path: String) -> String? {
        FilePreviewPathResolver.resolveTerminalLinkPath(path, currentFilePath: currentFilePath)
    }
}
