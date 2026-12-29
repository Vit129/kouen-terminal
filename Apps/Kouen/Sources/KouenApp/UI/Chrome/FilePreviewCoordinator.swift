import AppKit
import KouenCore
import KouenLSP
import SwiftUI

/// Manages the file editor split panel — tab bar, editor view, show/hide, vi commands,
/// and persistence. Owned by ContentAreaViewController.
@MainActor
final class FilePreviewCoordinator {
    private unowned let containerView: NSView
    private unowned let terminalHost: NSView
    private unowned let tabBarDivider: NSView

    // One FileTabManager per terminal tab (mirrors PaneLifecycleManager.containerCache),
    // so file previews opened in one tab never appear in another. `fileTabManager` always
    // points at the entry for the currently-active tab; switchToTab(tabID:) swaps it.
    private var fileTabManager = FileTabManager()
    private var fileTabManagers: [String: FileTabManager] = [:] // tabID → its own FileTabManager
    private var currentTabID: String?
    private var fileEditorPanel: NSView?
    private var fileEditorTabBar: FileEditorTabBarView?
    private var fileEditorView: FileEditorView?
    private var editorWidthConstraint: NSLayoutConstraint?
    private var editorDivider: EditorDividerView?
    private var reviewView: NSHostingView<ReviewChangesView>?
    private let reviewTabID = UUID()
    private var reviewDrafts: [String: [String: ReviewDraft]] = [:]
    private var documentReviewDrafts: [String: [String: DocumentReviewDraft]] = [:]

    private lazy var reviewAutoShow = ReviewAutoShowController { [weak self] tabID, cwd in
        self?.autoShowReviewChanges(tabID: tabID, cwd: cwd)
    }

    enum DirtyCloseChoice { case save, discard, cancel }

    /// Prompts when closing a dirty tab (active or background). Override in tests to avoid modals.
    var confirmCloseDirtyTab: @MainActor (String) -> DirtyCloseChoice = FilePreviewCoordinator.defaultConfirmCloseDirtyTab
    /// Prompts before overwriting a file that changed on disk. Override in tests to avoid modals.
    var confirmOverwriteExternalChange: @MainActor (String) -> Bool = { FileEditorView.defaultConfirmOverwriteExternalChange(fileName: $0) }
    /// Guard so `onDirtyChange` fired during tab switch loading does not overwrite stored state.
    private var isLoadingTab = false

    // Owned here; ContentAreaVC calls setupInitialLeadingConstraint() in viewDidLoad.
    var terminalHostLeading: NSLayoutConstraint?

    var isFileEditorVisible: Bool { fileEditorPanel != nil }
    var activeDiagnostics: [LSPDiagnostic] { fileEditorView?.activeDiagnostics ?? [] }
    var currentFilePath: String? { fileEditorView?.filePath }
    var dirtyTabIDs: Set<FileTabID> { fileEditorTabBar?.dirtyTabIDs ?? [] }
    func fileTabID(forPath path: String) -> FileTabID? { fileTabManager.openTabs.first(where: { $0.path == path })?.id }
    func hasUnsavedBuffer(for id: FileTabID) -> Bool { fileTabManager.unsavedBuffer(for: id) != nil }

    init(containerView: NSView, terminalHost: NSView, tabBarDivider: NSView) {
        self.containerView = containerView
        self.terminalHost = terminalHost
        self.tabBarDivider = tabBarDivider
    }

    // MARK: - Setup

    func setupInitialLeadingConstraint() {
        let leading = terminalHost.leadingAnchor.constraint(equalTo: containerView.leadingAnchor)
        leading.isActive = true
        terminalHostLeading = leading
    }

    // MARK: - File Tab API

    func openFileTab(path: String) {
        // A clean file is read again: it may have been unreadable, or missing, the first time.
        let holdsActiveEdits = fileTabManager.activeTab()?.path == path
            && fileEditorView?.filePath == path
            && fileEditorView?.isDirty == true
        if holdsActiveEdits {
            showReviewView(false)
            fileEditorView?.focusActiveView()
            return
        }
        captureActiveTabBuffer()
        showReviewView(false)
        fileTabManager.open(path: path)
        showFileEditorSplit()
        loadActiveFileTab()
        persistEditorState()
    }

    func navigateCurrentFile(line: Int, column: Int) {
        fileEditorView?.navigateTo(line: line, column: column)
    }

    func closeFileTab(id: FileTabID) {
        if id == reviewTabID {
            closeReviewChanges()
            return
        }
        guard let tab = fileTabManager.openTabs.first(where: { $0.id == id }) else { return }
        let displayName = (tab.path as NSString).lastPathComponent
        if id == fileTabManager.activeFileTabID {
            if fileEditorView?.isDirty == true {
                resolveDirtyBeforeClose(id: id, displayName: displayName, isActive: true)
                return
            }
        } else if fileTabManager.unsavedBuffer(for: id) != nil {
            resolveDirtyBeforeClose(id: id, displayName: displayName, isActive: false)
            return
        }
        performCloseFileTab(id: id)
    }

    func toggleReviewChanges(tabID: String, cwd: String) {
        if let reviewView {
            if reviewView.isHidden {
                showReviewView(true)
            } else {
                closeReviewChanges()
            }
            return
        }
        openReviewChanges(tabID: tabID, cwd: cwd, activate: true)
    }

    /// Feeds agent activity to the controller that opens Review Changes when a turn edits files.
    func updateReviewAutoShow(tabs: [ReviewAutoShowController.TabState]) {
        reviewAutoShow.update(tabs: tabs, activeTabID: currentTabID)
    }

    private func autoShowReviewChanges(tabID: String, cwd: String) {
        guard tabID == currentTabID, reviewView == nil else { return }
        // Someone editing a file keeps it on screen; the review waits in its own tab.
        let responder = containerView.window?.firstResponder as? NSView
        let isEditing = fileEditorView.map { $0.isDirty || responder?.isDescendant(of: $0) == true } ?? false
        openReviewChanges(tabID: tabID, cwd: cwd, activate: !isEditing)
    }

    private func openReviewChanges(tabID: String, cwd: String, activate: Bool) {
        if fileEditorPanel == nil { showFileEditorSplit() }
        guard let panel = fileEditorPanel, let tabBar = fileEditorTabBar else { return }
        let draft = reviewDraft(forTabID: tabID, cwd: cwd)
        let host = NSHostingView(rootView: ReviewChangesView(cwd: cwd, draft: draft) { [weak self] path in
            guard FileManager.default.fileExists(atPath: path) else {
                DisplayMessage.show("File no longer exists")
                return
            }
            self?.openFileTab(path: path)
        })
        host.translatesAutoresizingMaskIntoConstraints = false
        host.sizingOptions = []
        panel.addSubview(host)
        NSLayoutConstraint.activate([
            host.topAnchor.constraint(equalTo: tabBar.bottomAnchor),
            host.bottomAnchor.constraint(equalTo: panel.bottomAnchor),
            host.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
        ])
        reviewView = host
        showReviewView(activate)
        persistEditorState()
    }

    func reviewDraft(forTabID tabID: String, cwd: String) -> ReviewDraft {
        let draft = reviewDrafts[tabID]?[cwd] ?? ReviewDraft()
        reviewDrafts[tabID, default: [:]][cwd] = draft
        return draft
    }

    func documentReviewDraft(forTabID tabID: String, filePath: String) -> DocumentReviewDraft {
        let key = URL(fileURLWithPath: (filePath as NSString).expandingTildeInPath)
            .resolvingSymlinksInPath().standardizedFileURL.path
        let draft = documentReviewDrafts[tabID]?[key] ?? DocumentReviewDraft()
        documentReviewDrafts[tabID, default: [:]][key] = draft
        return draft
    }

    private func showReviewView(_ visible: Bool) {
        reviewView?.isHidden = !visible
        fileEditorView?.isHidden = visible
        refreshTabBarDirtyState()
    }

    private func removeReviewView() {
        reviewView?.removeFromSuperview()
        reviewView = nil
        fileEditorView?.isHidden = false
    }

    private func closeReviewChanges() {
        if let currentTabID { reviewAutoShow.dismiss(tabID: currentTabID) }
        removeReviewView()
        if fileTabManager.hasOpenTabs {
            refreshTabBarDirtyState()
            fileEditorView?.focusActiveView()
        } else {
            hideFileEditorSplit()
        }
    }

    private func performCloseFileTab(id: FileTabID) {
        fileTabManager.close(id: id)
        if fileTabManager.hasOpenTabs {
            loadActiveFileTab()
        } else if reviewView != nil {
            showReviewView(true)
        } else {
            hideFileEditorSplit()
        }
        persistEditorState()
    }

    /// Save/Discard here only resolve the dirty state (write to disk, or revert the buffer
    /// to last-saved content) — they never close the tab themselves. With multiple tabs
    /// potentially open, a single close click shouldn't be the thing that destroys or
    /// commits unrelated work; the tab stays open and closes on a second, now-dialog-free
    /// click once it's clean. Content-diff dirty check (see `SyntaxTextView.isDirty`) means
    /// editing then undoing back to the on-disk content already reports clean before this
    /// even fires, so this only shows for a genuine, still-pending change.
    private func resolveDirtyBeforeClose(id: FileTabID, displayName: String, isActive: Bool) {
        switch confirmCloseDirtyTab(displayName) {
        case .save:
            if isActive {
                if fileEditorView?.save() == true {
                    fileTabManager.removeUnsavedBuffer(for: id)
                }
            } else {
                saveBackgroundTab(id: id)
            }
        case .discard:
            if isActive {
                fileEditorView?.discardChanges()
            }
            fileTabManager.removeUnsavedBuffer(for: id)
        case .cancel:
            break
        }
        refreshTabBarDirtyState()
    }

    private func saveBackgroundTab(id: FileTabID) {
        guard let tab = fileTabManager.openTabs.first(where: { $0.id == id }),
              var buffer = fileTabManager.unsavedBuffer(for: id) else { return }
        let name = (tab.path as NSString).lastPathComponent
        let expanded = (tab.path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).resolvingSymlinksInPath()
        let diskText = FileEditorPersistence.load(from: url).flatMap { String(data: $0, encoding: .utf8) }
        if buffer.hasExternalDiskChange || diskText == nil || diskText != buffer.savedBaseline {
            guard confirmOverwriteExternalChange(name) else {
                buffer.hasExternalDiskChange = true
                fileTabManager.setUnsavedBuffer(buffer, for: id)
                return
            }
        }
        guard FileEditorPersistence.save(buffer.text, to: expanded) else {
            DisplayMessage.show("Failed to save \(name)")
            return
        }
        fileTabManager.removeUnsavedBuffer(for: id)
        DisplayMessage.show("Saved \(name)")
    }

    private static func defaultConfirmCloseDirtyTab(displayName: String) -> DirtyCloseChoice {
        let alert = NSAlert()
        alert.messageText = "Save changes to \"\(displayName)\"?"
        alert.informativeText = "This tab has unsaved changes. Save or Discard to resolve them, then close again."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Discard")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .save
        case .alertSecondButtonReturn: return .discard
        default: return .cancel
        }
    }

    private func captureActiveTabBuffer() {
        guard let activeID = fileTabManager.activeFileTabID, let editor = fileEditorView else { return }
        if let buffer = editor.captureUnsavedBuffer() {
            fileTabManager.setUnsavedBuffer(buffer, for: activeID)
        } else {
            fileTabManager.removeUnsavedBuffer(for: activeID)
        }
    }

    func selectFileTab(id: FileTabID) {
        if id == reviewTabID {
            captureActiveTabBuffer()
            showReviewView(true)
            return
        }
        let returningToCurrentFile = reviewView?.isHidden == false && id == fileTabManager.activeFileTabID
        showReviewView(false)
        if returningToCurrentFile {
            fileEditorView?.focusActiveView()
            return
        }
        if id == fileTabManager.activeFileTabID && fileEditorView?.isDirty == true {
            fileEditorView?.focusActiveView()
            return
        }
        captureActiveTabBuffer()
        fileTabManager.activate(id: id)
        loadActiveFileTab()
        persistEditorState()
    }

    func activateTerminalTab() {
        // no-op — terminal is always visible in split mode
    }

    // MARK: - Per-Tab Scoping

    /// Called whenever the active terminal tab changes. Swaps in that tab's own
    /// FileTabManager and shows/hides the split to match — a tab with no open
    /// previews of its own never shows another tab's file.
    func switchToTab(tabID: String?) {
        guard tabID != currentTabID else { return }
        captureActiveTabBuffer()
        removeReviewView()
        currentTabID = tabID
        guard let tabID else {
            fileTabManager = FileTabManager()
            hideFileEditorSplit()
            return
        }
        let manager = fileTabManagers[tabID] ?? {
            let created = FileTabManager()
            fileTabManagers[tabID] = created
            return created
        }()
        fileTabManager = manager
        if manager.hasOpenTabs {
            showFileEditorSplit()
            loadActiveFileTab()
        } else {
            hideFileEditorSplit()
        }
    }

    /// Drop FileTabManagers for tabs that no longer exist, mirroring
    /// PaneLifecycleManager.pruneCache — otherwise every tab ever visited leaks forever.
    func pruneFileTabManagers(keepingTabIDs liveTabIDs: Set<String>) {
        let staleKeys = fileTabManagers.keys.filter { !liveTabIDs.contains($0) }
        for key in staleKeys { fileTabManagers.removeValue(forKey: key) }
        reviewDrafts = reviewDrafts.filter { liveTabIDs.contains($0.key) }
        documentReviewDrafts = documentReviewDrafts.filter { liveTabIDs.contains($0.key) }
    }

    private func loadActiveFileTab() {
        guard let tab = fileTabManager.activeTab() else { return }
        isLoadingTab = true
        defer { isLoadingTab = false }
        let unsaved = fileTabManager.unsavedBuffer(for: tab.id)
        fileEditorView?.load(path: tab.path, restoring: unsaved)
        refreshTabBarDirtyState()
        if let fileEditorView, !fileEditorView.isHidden {
            fileEditorView.focusActiveView()
        }
    }

    /// Re-renders the tab bar with both background and active dirty tabs — called right
    /// after load and on every keystroke via `FileEditorView.onDirtyChange`.
    private func refreshTabBarDirtyState() {
        var dirtyIDs = fileTabManager.dirtyTabIDs
        if !isLoadingTab, let activeID = fileTabManager.activeFileTabID, let editor = fileEditorView {
            if editor.isDirty {
                dirtyIDs.insert(activeID)
            } else {
                dirtyIDs.remove(activeID)
                fileTabManager.removeUnsavedBuffer(for: activeID)
            }
        }
        let reviewIsActive = reviewView?.isHidden == false
        fileEditorTabBar?.reload(
            tabs: fileTabManager.openTabs,
            activeID: reviewIsActive ? reviewTabID : fileTabManager.activeFileTabID,
            dirtyTabIDs: dirtyIDs,
            reviewID: reviewView == nil ? nil : reviewTabID
        )
    }

    // MARK: - Split Show/Hide

    func showFileEditorSplit() {
        if fileEditorPanel != nil {
            return
        }
        let panel = NSView()
        panel.wantsLayer = true
        let c = KouenDesign.chrome
        panel.layer?.borderColor = c.border.cgColor
        panel.layer?.borderWidth = 1
        panel.translatesAutoresizingMaskIntoConstraints = false

        let tabBarView = FileEditorTabBarView()
        tabBarView.translatesAutoresizingMaskIntoConstraints = false
        tabBarView.onSelect = { [weak self] id in self?.selectFileTab(id: id) }
        tabBarView.onClose = { [weak self] id in self?.closeFileTab(id: id) }
        panel.addSubview(tabBarView)
        fileEditorTabBar = tabBarView

        let editor = FileEditorView(frame: .zero)
        editor.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(editor)
        fileEditorView = editor
        editor.onDirtyChange = { [weak self] in self?.refreshTabBarDirtyState() }
        editor.confirmOverwriteExternalChange = { [weak self] name in
            self?.confirmOverwriteExternalChange(name) ?? FileEditorView.defaultConfirmOverwriteExternalChange(fileName: name)
        }
        editor.reviewDraftProvider = { [weak self] path in
            guard let self else { return DocumentReviewDraft() }
            let tabKey = self.currentTabID ?? "default"
            return self.documentReviewDraft(forTabID: tabKey, filePath: path)
        }
        editor.owningTabIDProvider = { [weak self] in
            self?.currentTabID.flatMap(UUID.init(uuidString:))
        }

        NSLayoutConstraint.activate([
            tabBarView.topAnchor.constraint(equalTo: panel.topAnchor),
            tabBarView.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            tabBarView.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
            tabBarView.heightAnchor.constraint(equalToConstant: 34),
            editor.topAnchor.constraint(equalTo: tabBarView.bottomAnchor),
            editor.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            editor.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
            editor.bottomAnchor.constraint(equalTo: panel.bottomAnchor),
        ])

        containerView.addSubview(panel)
        let initialWidth = containerView.bounds.width > 0 ? containerView.bounds.width * 0.4 : 400
        let widthC = panel.widthAnchor.constraint(equalToConstant: initialWidth)
        widthC.priority = .defaultHigh
        NSLayoutConstraint.activate([
            panel.topAnchor.constraint(equalTo: tabBarDivider.bottomAnchor, constant: 2),
            panel.bottomAnchor.constraint(equalTo: containerView.bottomAnchor),
            panel.leadingAnchor.constraint(equalTo: containerView.leadingAnchor),
            widthC,
            panel.widthAnchor.constraint(greaterThanOrEqualToConstant: 200),
        ])
        editorWidthConstraint = widthC

        let divider = EditorDividerView()
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.widthConstraint = widthC
        divider.containerView = containerView
        containerView.addSubview(divider)
        NSLayoutConstraint.activate([
            divider.topAnchor.constraint(equalTo: panel.topAnchor),
            divider.bottomAnchor.constraint(equalTo: panel.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -2),
            divider.widthAnchor.constraint(equalToConstant: 5),
        ])
        editorDivider = divider

        if let existing = terminalHostLeading {
            existing.isActive = false
        }
        let leading = terminalHost.leadingAnchor.constraint(equalTo: panel.trailingAnchor)
        leading.isActive = true
        terminalHostLeading = leading

        fileEditorPanel = panel
        refreshEditorPanelFill()
        layoutFileEditorSplitSynchronously()
        persistEditorState()
    }

    func hideFileEditorSplit() {
        guard let panel = fileEditorPanel else { return }
        removeReviewView()
        fileEditorView?.teardown()
        panel.removeFromSuperview()
        editorDivider?.removeFromSuperview()
        fileEditorPanel = nil
        fileEditorView = nil
        fileEditorTabBar = nil
        editorWidthConstraint = nil
        editorDivider = nil
        if let lc = terminalHostLeading {
            lc.isActive = false
            terminalHostLeading = nil
        }
        let restored = terminalHost.leadingAnchor.constraint(equalTo: containerView.leadingAnchor)
        restored.isActive = true
        terminalHostLeading = restored
        layoutFileEditorSplitSynchronously()
        persistEditorState()
    }

    // MARK: - Chrome

    func refreshEditorPanelFill() {
        guard let panel = fileEditorPanel else { return }
        let opacity = CGFloat(KouenSettings.clampedOpacity(SessionCoordinator.shared.settings.backgroundOpacity))
        panel.layer?.backgroundColor = KouenChrome.current.terminalBackground
            .withAlphaComponent(opacity).cgColor
    }

    // MARK: - Persistence

    func persistEditorState() {
        let visible = isFileEditorVisible && fileTabManager.hasOpenTabs
        let paths = fileTabManager.openTabs.map { $0.path }
        let activePath = fileTabManager.activeTab()?.path
        FileEditorPersistence.saveState(visible: visible, paths: paths, activePath: activePath)
    }

    func restoreEditorState() {
        let (visible, paths, activePath) = FileEditorPersistence.loadState()
        for path in paths { fileTabManager.open(path: path) }
        if let activePath { fileTabManager.open(path: activePath) }
        if visible && fileTabManager.hasOpenTabs {
            showFileEditorSplit()
            loadActiveFileTab()
        }
    }

    // MARK: - Vi Command Forwarding

    func handleViQuit() {
        if let activeID = fileTabManager.activeTab()?.id {
            closeFileTab(id: activeID)
        }
    }

    func handleViOpen(path: String) {
        guard let resolved = resolveViPath(path, command: "edit") else { return }
        openFileTab(path: resolved)
    }

    func handleViSplit(path: String, direction: SplitDirection) {
        guard let expanded = resolveViPath(path, command: "split") else { return }
        SessionCoordinator.shared.splitActivePaneAndRun(
            direction: direction,
            command: "${EDITOR:-vi} \(Self.shellQuote(expanded))"
        )
    }

    func handleViFind(query: String) {
        let root = currentWorkbenchCWD()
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
        let tabs = fileTabManager.openTabs
        guard !tabs.isEmpty, let active = fileTabManager.activeTab() else { return }
        let idx = tabs.firstIndex(where: { $0.id == active.id }) ?? 0
        let newIdx = (idx + delta + tabs.count) % tabs.count
        selectFileTab(id: tabs[newIdx].id)
    }

    // MARK: - Helpers

    private func layoutFileEditorSplitSynchronously() {
        let hosts = SessionCoordinator.shared.terminalHosts.allHosts()
        hosts.forEach { $0.setPresentsWithTransaction(true) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        containerView.layout()
        CATransaction.commit()
        hosts.forEach { $0.setPresentsWithTransaction(false) }
    }

    /// Resolves a file path referenced in terminal output (e.g. a ⌘-clicked link) against the
    /// authoritative workbench cwd, with a fuzzy-path fallback — used when the terminal
    /// surface's own OSC-7 cwd was nil/stale and the raw candidate doesn't exist as-is.
    /// Silent (no `DisplayMessage`): unlike vi `:e`, this fires from a passive click, not a
    /// typed command, so an unresolvable link should just no-op rather than show an overlay.
    func resolveTerminalLinkPath(_ path: String) -> String? {
        var expanded = (path as NSString).expandingTildeInPath
        let cwd = currentWorkbenchCWD()
        if !expanded.hasPrefix("/") {
            expanded = (cwd as NSString).appendingPathComponent(expanded)
        }
        if FileManager.default.fileExists(atPath: expanded) { return expanded }
        // The terminal already joined a bare name to its own cwd; search for what was clicked,
        // not that joined path (it can't fuzzy-match anything).
        let query = expanded.hasPrefix(cwd + "/") ? String(expanded.dropFirst(cwd.count + 1))
            : (expanded as NSString).lastPathComponent
        switch FuzzyPathResolver.resolve(query: query, root: cwd, limit: 50) {
        case .unique(let match):
            return match
        case .ambiguous(let matches):
            // Agents print bare names of files they just touched (`ai-sdlc-task-progress.md`
            // exists in every plan folder): the most recently modified one is the one meant.
            let exact = matches.filter { ($0 as NSString).lastPathComponent == (query as NSString).lastPathComponent }
            return FuzzyPathResolver.newestModified(exact.isEmpty ? matches : exact)
        case .none:
            return nil
        }
    }

    private func resolveViPath(_ path: String, command: String) -> String? {
        var expanded = (path as NSString).expandingTildeInPath
        let cwd = currentWorkbenchCWD()
        if !expanded.hasPrefix("/") {
            expanded = (cwd as NSString).appendingPathComponent(expanded)
        }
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

    private func currentWorkbenchCWD() -> String {
        let coordinator = SessionCoordinator.shared
        return WorkbenchContextResolver.resolve(
            snapshot: coordinator.snapshot,
            focusedSurfaceID: coordinator.activeSurfaceID,
            currentFilePath: currentFilePath
        )?.cwd ?? FileManager.default.currentDirectoryPath
    }

    private static func shellQuote(_ value: String) -> String {
        ShellQuoting.quote(value)
    }
}
