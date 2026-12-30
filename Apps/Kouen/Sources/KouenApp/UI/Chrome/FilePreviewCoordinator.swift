import AppKit
import KouenCore
import KouenLSP
import SwiftUI

/// Manages the file editor and Review Changes views as separate sections inside
/// `WorkbenchLayoutController`. Owned by ContentAreaViewController.
@MainActor
final class FilePreviewCoordinator {
    private unowned let containerView: NSView

    let workbench: WorkbenchLayoutController
    /// The terminal tab on screen and the folder its active pane is in.
    var activeTabAndCWD: (() -> (tabID: String, cwd: String)?)?
    private var contentLoad: Task<Void, Never>?
    /// Sessions from mobile and Desktop that were not opened yet.
    var onRequestCloseBrowserSection: (() -> Void)?

    // One FileTabManager per terminal tab so file previews opened in one tab never appear in another.
    private(set) var fileTabManager = FileTabManager()
    private var fileTabManagers: [String: FileTabManager] = [:]
    private var currentTabID: String?
    private var loadedFileTabID: String?
    private var loadedFilePath: String?

    private var filesContentView: NSView?
    private var fileEditorTabBar: FileEditorTabBarView?
    private var fileEditorView: FileEditorView?
    private var reviewViewsByTab: [String: NSHostingView<ReviewChangesView>] = [:]
    private var checksViewsByTab: [String: NSHostingView<ReviewChecksView>] = [:]
    private var changedFileCounts: [String: Int] = [:]
    /// The sidebar's file tree, shown in the Files section.
    var fileTreeView: NSView? {
        didSet { rebuildFilesContentWithTree() }
    }
    private var reviewDrafts: [String: [String: ReviewDraft]] = [:]
    private var documentReviewDrafts: [String: [String: DocumentReviewDraft]] = [:]

    private lazy var reviewAutoShow = ReviewAutoShowController { [weak self] tabID, cwd in
        self?.autoShowReviewChanges(tabID: tabID, cwd: cwd)
    }

    enum DirtyCloseChoice { case save, discard, cancel }

    /// Prompts when closing a dirty tab (active or background). Override in tests to avoid modals.
    var confirmCloseDirtyTab: @MainActor (String) -> DirtyCloseChoice = FilePreviewDirtyClose.defaultConfirm
    /// Prompts before overwriting a file that changed on disk. Override in tests to avoid modals.
    var confirmOverwriteExternalChange: @MainActor (String) -> Bool = { FileEditorView.defaultConfirmOverwriteExternalChange(fileName: $0) }
    /// Guard so `onDirtyChange` fired during tab switch loading does not overwrite stored state.
    private var isLoadingTab = false

    var isFileEditorVisible: Bool {
        workbench.isSectionOpen(.files)
    }
    var activeDiagnostics: [LSPDiagnostic] {
        guard isFileEditorVisible, fileTabManager.hasOpenTabs else { return [] }
        return isEditorOnCurrentTab ? fileEditorView?.activeDiagnostics ?? [] : []
    }
    var currentFilePath: String? {
        // The Files section can be open with no file in it.
        guard isFileEditorVisible, fileTabManager.hasOpenTabs else { return nil }
        return isEditorOnCurrentTab ? fileEditorView?.filePath : fileTabManager.activeTab()?.path
    }
    /// The editor keeps the file of the last session that showed one until Files is on screen again.
    private var isEditorOnCurrentTab: Bool { loadedFileTabID == currentTabID }
    private var isEditorDirty: Bool { isEditorOnCurrentTab && fileEditorView?.isDirty == true }
    var dirtyTabIDs: Set<FileTabID> { fileEditorTabBar?.dirtyTabIDs ?? [] }
    func fileTabID(forPath path: String) -> FileTabID? { fileTabManager.openTabs.first(where: { $0.path == path })?.id }
    func hasUnsavedBuffer(for id: FileTabID) -> Bool { fileTabManager.unsavedBuffer(for: id) != nil }

    init(containerView: NSView, terminalHost: NSView, tabBarDivider: NSView) {
        self.containerView = containerView
        let controller = WorkbenchLayoutController(
            containerView: containerView,
            terminalHost: terminalHost,
            topAnchorView: tabBarDivider
        )
        self.workbench = controller
        controller.onRequestCloseSection = { [weak self] section in
            self?.handleRequestCloseSection(section)
        }
        controller.onSectionSelectionChanged = { [weak self] selected in
            if selected == .files { self?.refreshTabBarDirtyState() }
            self?.loadShownSection()
        }
        controller.onFilesShown = { [weak self] in
            guard let self, !isEditorOnCurrentTab else { return }
            loadActiveFileTab(focusing: false)
        }
        controller.countOfSection = { [weak self] section in
            guard let self else { return nil }
            switch section {
            case .files: return self.fileTabManager.openTabs.count
            case .changes: return self.currentTabID.flatMap { self.changedFileCounts[$0] }
            case .checks, .browser, .automations: return nil
            }
        }
    }

    // MARK: - Setup

    func setupInitialLeadingConstraint() {
        workbench.setupTerminalConstraints()
    }

    func containerDidLayout() {
        workbench.containerDidLayout()
    }

    // MARK: - File Tab API

    func openFileTab(path: String) {
        let holdsActiveEdits = fileTabManager.activeTab()?.path == path
            && fileEditorView?.filePath == path
            && isEditorDirty
        if holdsActiveEdits {
            ensureFilesContentView()
            workbench.open(.files, select: true)
            fileEditorView?.focusActiveView()
            return
        }
        captureActiveTabBuffer()
        fileTabManager.open(path: path)
        ensureFilesContentView()
        workbench.setContentView(filesContentView, for: .files)
        workbench.open(.files, select: true)
        loadActiveFileTab()
        persistEditorState()
    }

    func navigateCurrentFile(line: Int, column: Int) {
        fileEditorView?.navigateTo(line: line, column: column)
    }

    func closeFileTab(id: FileTabID) {
        guard let tab = fileTabManager.openTabs.first(where: { $0.id == id }) else { return }
        let displayName = (tab.path as NSString).lastPathComponent
        if id == fileTabManager.activeFileTabID {
            if isEditorDirty {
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
        if workbench.isSectionOpen(.changes) {
            if workbench.isSectionVisible(.changes) {
                closeReviewChanges()
            } else {
                workbench.open(.changes, select: true)
            }
            return
        }
        openReviewChanges(tabID: tabID, cwd: cwd, activate: true)
    }

    /// Shows the file tree and whatever files are open, also when none is.
    func openFilesSection() {
        openFilesContent()
        workbench.open(.files, select: true)
    }

    private func openFilesContent() {
        ensureFilesContentView()
        workbench.setContentView(filesContentView, for: .files)
        updateFilesPlaceholder()
    }

    private func updateFilesPlaceholder() {
        (filesContentView as? FilesSectionView)?.showsEditor = fileTabManager.hasOpenTabs
    }

    func openChecks(tabID: String, cwd: String) {
        mountChecks(tabID: tabID, cwd: cwd)
        workbench.open(.checks, select: true)
    }

    private func mountChecks(tabID: String, cwd: String) {
        let host = checksViewsByTab[tabID]
            ?? NSHostingView(rootView: ReviewChecksView(cwd: cwd, draft: reviewDraft(forTabID: tabID, cwd: cwd)))
        host.sizingOptions = []
        checksViewsByTab[tabID] = host
        workbench.setContentView(host, for: .checks)
    }

    private func closeChecks() {
        if let currentTabID { checksViewsByTab.removeValue(forKey: currentTabID) }
        workbench.setContentView(nil, for: .checks)
        workbench.close(.checks)
    }

    /// Feeds agent activity to the controller that opens Review Changes when a turn edits files.
    func updateReviewAutoShow(tabs: [ReviewAutoShowController.TabState]) {
        reviewAutoShow.update(tabs: tabs, activeTabID: currentTabID)
    }

    private func autoShowReviewChanges(tabID: String, cwd: String) {
        let alreadyOpen = workbench.isSectionOpen(.changes)
        guard tabID == currentTabID, !alreadyOpen else { return }
        // Someone editing a file keeps it on screen; the review waits in its own tab.
        let responder = containerView.window?.firstResponder as? NSView
        let isEditing = fileEditorView.map { isEditorDirty || responder?.isDescendant(of: $0) == true } ?? false
        openReviewChanges(tabID: tabID, cwd: cwd, activate: !isEditing)
    }

    private func mountReviewChanges(tabID: String, cwd: String) {
        let host = reviewViewsByTab[tabID] ?? makeReviewHostingView(tabID: tabID, cwd: cwd)
        reviewViewsByTab[tabID] = host
        workbench.setContentView(host, for: .changes)
    }

    /// The panel stays on its section when the session changes, so that section may have nothing
    /// loaded yet. Git and GitHub are asked only once the user stays, not for every session
    /// passed on the way.
    private func loadShownSection() {
        contentLoad?.cancel()
        guard let tabID = currentTabID, let section = workbench.currentState.visibleSection,
              workbench.contentView(for: section) == nil else { return }
        if section == .files { return openFilesContent() }
        guard section == .changes || section == .checks else { return }
        contentLoad = Task { [weak self] in
            try? await Task.sleep(for: SectionLoadDelay.afterSwitch)
            guard !Task.isCancelled, let self, let active = activeTabAndCWD?(),
                  active.tabID == tabID, currentTabID == tabID,
                  // The user went on to another section; a hidden panel may still come back to this one.
                  [nil, section].contains(self.workbench.currentState.visibleSection) else { return }
            if section == .changes {
                mountReviewChanges(tabID: tabID, cwd: active.cwd)
            } else {
                mountChecks(tabID: tabID, cwd: active.cwd)
            }
        }
    }

    private func openReviewChanges(tabID: String, cwd: String, activate: Bool) {
        mountReviewChanges(tabID: tabID, cwd: cwd)
        workbench.open(.changes, select: activate)
        persistEditorState()
    }

    private func makeReviewHostingView(tabID: String, cwd: String) -> NSHostingView<ReviewChangesView> {
        let draft = reviewDraft(forTabID: tabID, cwd: cwd)
        let host = NSHostingView(rootView: ReviewChangesView(
            cwd: cwd, draft: draft,
            filesCounted: { [weak self] count in
                self?.changedFileCounts[tabID] = count
                self?.workbench.refreshCounts()
            }
        ) { [weak self] path in
            guard FileManager.default.fileExists(atPath: path) else {
                DisplayMessage.show("File no longer exists")
                return
            }
            self?.openFileTab(path: path)
        })
        host.translatesAutoresizingMaskIntoConstraints = false
        host.sizingOptions = []
        return host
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

    private func closeReviewChanges() {
        if let currentTabID {
            reviewAutoShow.dismiss(tabID: currentTabID)
            reviewViewsByTab.removeValue(forKey: currentTabID)
            changedFileCounts.removeValue(forKey: currentTabID)
        }
        workbench.setContentView(nil, for: .changes)
        workbench.close(.changes)
        if fileTabManager.hasOpenTabs && workbench.isSectionVisible(.files) {
            fileEditorView?.focusActiveView()
        }
        persistEditorState()
    }

    private func handleRequestCloseSection(_ section: WorkbenchSection) {
        switch section {
        case .files:
            closeFilesSection()
        case .changes:
            closeReviewChanges()
        case .checks:
            closeChecks()
        case .automations:
            workbench.close(section)
        case .browser:
            if let onRequestCloseBrowserSection {
                onRequestCloseBrowserSection()
            } else {
                workbench.close(.browser)
            }
        }
    }

    private func closeFilesSection() {
        if let activeID = fileTabManager.activeFileTabID,
           let activeTab = fileTabManager.activeTab(),
           isEditorDirty {
            resolveDirtyBeforeClose(id: activeID, displayName: activeTab.title, isActive: true)
            return
        }
        if let dirtyTab = fileTabManager.openTabs.first(where: { fileTabManager.unsavedBuffer(for: $0.id) != nil }) {
            resolveDirtyBeforeClose(id: dirtyTab.id, displayName: dirtyTab.title, isActive: false)
            return
        }
        for tab in fileTabManager.openTabs {
            fileTabManager.close(id: tab.id)
        }
        loadedFileTabID = nil
        loadedFilePath = nil
        fileEditorView?.teardown()
        workbench.close(.files)
        refreshTabBarDirtyState()
        persistEditorState()
    }

    private func performCloseFileTab(id: FileTabID) {
        fileTabManager.close(id: id)
        if fileTabManager.hasOpenTabs {
            loadActiveFileTab()
        } else {
            loadedFileTabID = nil
            loadedFilePath = nil
            fileEditorView?.teardown()
            // The section still has the tree to pick the next file from.
            if fileTreeView == nil { workbench.close(.files) }
            refreshTabBarDirtyState()
        }
        persistEditorState()
    }

    /// Save/Discard only resolve the dirty state (write to disk or revert) — they never close
    /// the tab themselves, so a single close click never destroys unrelated work; a second
    /// click closes the now-clean tab without prompting.
    private func resolveDirtyBeforeClose(id: FileTabID, displayName: String, isActive: Bool) {
        switch confirmCloseDirtyTab(displayName) {
        case .save:
            if isActive {
                if fileEditorView?.save() == true { fileTabManager.removeUnsavedBuffer(for: id) }
            } else {
                FilePreviewDirtyClose.saveBackgroundTab(
                    id: id,
                    fileTabManager: fileTabManager,
                    confirmOverwrite: confirmOverwriteExternalChange
                )
            }
        case .discard:
            if isActive { fileEditorView?.discardChanges() }
            fileTabManager.removeUnsavedBuffer(for: id)
        case .cancel:
            break
        }
        refreshTabBarDirtyState()
    }

    private func captureActiveTabBuffer() {
        guard let activeID = fileTabManager.activeFileTabID,
              let editor = fileEditorView,
              isEditorOnCurrentTab else { return }
        if let buffer = editor.captureUnsavedBuffer() {
            fileTabManager.setUnsavedBuffer(buffer, for: activeID)
        } else {
            fileTabManager.removeUnsavedBuffer(for: activeID)
        }
    }

    func selectFileTab(id: FileTabID) {
        workbench.open(.files, select: true)
        if id == fileTabManager.activeFileTabID && isEditorDirty {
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

    /// Swaps in the active terminal tab's FileTabManager and
    /// restores its side-panel placement, selection, and cached review view.
    func switchToTab(tabID: String?) {
        guard tabID != currentTabID else { return }
        captureActiveTabBuffer()
        currentTabID = tabID
        let manager: FileTabManager
        if let tabID {
            manager = fileTabManagers[tabID] ?? {
                let created = FileTabManager()
                fileTabManagers[tabID] = created
                return created
            }()
        } else {
            manager = FileTabManager()
        }
        fileTabManager = manager

        workbench.withOneLayout { showSections(of: tabID, in: workbench) }
    }

    private func showSections(of tabID: String?, in workbench: WorkbenchLayoutController) {
        let cachedReview = tabID.flatMap { reviewViewsByTab[$0] }
        workbench.setContentView(cachedReview, for: .changes)
        workbench.setContentView(tabID.flatMap { checksViewsByTab[$0] }, for: .checks)
        updateFilesPlaceholder()
        workbench.switchToTab(tabID: tabID)
        if fileTabManager.hasOpenTabs {
            ensureFilesContentView()
            workbench.setContentView(filesContentView, for: .files)
            if !workbench.isSectionOpen(.files) {
                workbench.open(.files, select: true)
            }
            let sameLoaded = loadedFileTabID == tabID && loadedFilePath == fileTabManager.activeTab()?.path
            if sameLoaded || !workbench.isSectionVisible(.files) {
                refreshTabBarDirtyState()
            } else {
                loadActiveFileTab()
            }
        } else {
            refreshTabBarDirtyState()
        }
        loadShownSection()
    }

    /// Drop per-tab state for tabs that no longer exist so closed tabs never leak.
    func pruneFileTabManagers(keepingTabIDs liveTabIDs: Set<String>) {
        fileTabManagers = fileTabManagers.filter { liveTabIDs.contains($0.key) }
        reviewDrafts = reviewDrafts.filter { liveTabIDs.contains($0.key) }
        documentReviewDrafts = documentReviewDrafts.filter { liveTabIDs.contains($0.key) }
        reviewViewsByTab = reviewViewsByTab.filter { liveTabIDs.contains($0.key) }
        checksViewsByTab = checksViewsByTab.filter { (tabID, _) in liveTabIDs.contains(tabID) }
        changedFileCounts = changedFileCounts.filter { (tabID, _) in liveTabIDs.contains(tabID) }
        workbench.pruneStates(keepingTabIDs: liveTabIDs)
    }

    private func loadActiveFileTab(focusing: Bool = true) {
        guard let tab = fileTabManager.activeTab() else { return }
        isLoadingTab = true
        defer { isLoadingTab = false }
        let unsaved = fileTabManager.unsavedBuffer(for: tab.id)
        fileEditorView?.load(path: tab.path, restoring: unsaved)
        loadedFileTabID = currentTabID
        loadedFilePath = tab.path
        refreshTabBarDirtyState()
        if workbench.isSectionVisible(.files), focusing { fileEditorView?.focusActiveView() }
    }

    private func refreshTabBarDirtyState() {
        var dirtyIDs = fileTabManager.dirtyTabIDs
        if !isLoadingTab,
           let activeID = fileTabManager.activeFileTabID,
           let editor = fileEditorView,
           isEditorOnCurrentTab {
            if editor.isDirty {
                dirtyIDs.insert(activeID)
            } else {
                dirtyIDs.remove(activeID)
                fileTabManager.removeUnsavedBuffer(for: activeID)
            }
        }
        fileEditorTabBar?.reload(tabs: fileTabManager.openTabs, activeID: fileTabManager.activeFileTabID, dirtyTabIDs: dirtyIDs)
    }

    // MARK: - Split Show/Hide & Editor Builder

    @discardableResult
    private func buildEditorStack(into host: NSView) -> (FileEditorTabBarView, FileEditorView) {
        let tabBarView = FileEditorTabBarView()
        tabBarView.translatesAutoresizingMaskIntoConstraints = false
        tabBarView.onSelect = { [weak self] id in self?.selectFileTab(id: id) }
        tabBarView.onClose = { [weak self] id in self?.closeFileTab(id: id) }
        host.addSubview(tabBarView)

        let editor = FileEditorView(frame: .zero)
        editor.translatesAutoresizingMaskIntoConstraints = false
        editor.enableChanges()
        host.addSubview(editor)
        editor.onDirtyChange = { [weak self] in self?.refreshTabBarDirtyState() }
        editor.confirmOverwriteExternalChange = { [weak self] name in
            self?.confirmOverwriteExternalChange(name) ?? FileEditorView.defaultConfirmOverwriteExternalChange(fileName: name)
        }
        editor.reviewDraftProvider = { [weak self] path in
            guard let self else { return DocumentReviewDraft() }
            return self.documentReviewDraft(forTabID: self.currentTabID ?? "default", filePath: path)
        }
        editor.owningTabIDProvider = { [weak self] in
            self?.currentTabID.flatMap(UUID.init(uuidString:))
        }

        NSLayoutConstraint.activate([
            tabBarView.heightAnchor.constraint(equalToConstant: 34),
            editor.topAnchor.constraint(equalTo: tabBarView.bottomAnchor),
            editor.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            editor.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
        if let section = host as? FilesSectionView {
            section.arrange(tabBar: tabBarView, editor: editor)
        } else {
            NSLayoutConstraint.activate([
                tabBarView.topAnchor.constraint(equalTo: host.topAnchor),
                tabBarView.leadingAnchor.constraint(equalTo: host.leadingAnchor),
                tabBarView.trailingAnchor.constraint(equalTo: host.trailingAnchor),
                editor.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            ])
        }
        return (tabBarView, editor)
    }

    private func ensureFilesContentView() {
        if filesContentView != nil { return }
        let wrapper = fileTreeView.map { FilesSectionView(tree: $0) } ?? NSView()
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        let (tabBarView, editor) = buildEditorStack(into: wrapper)
        fileEditorTabBar = tabBarView
        fileEditorView = editor
        filesContentView = wrapper
    }

    /// The files of the last launch are restored before the window hands over the tree.
    private func rebuildFilesContentWithTree() {
        guard fileTreeView != nil,
              let filesContentView, !(filesContentView is FilesSectionView) else { return }
        captureActiveTabBuffer()
        fileEditorView?.teardown()
        self.filesContentView = nil
        openFilesContent()
        loadActiveFileTab()
    }

    func showFileEditorSplit() {
        ensureFilesContentView()
        workbench.setContentView(filesContentView, for: .files)
        workbench.open(.files, select: true)
        persistEditorState()
    }

    func hideFileEditorSplit() {
        workbench.close(.files)
        persistEditorState()
    }

    // MARK: - Chrome

    func refreshEditorPanelFill() {
        workbench.applyChrome()
    }

    // MARK: - Persistence

    func persistEditorState() {
        workbench.refreshCounts()
        updateFilesPlaceholder()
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

    var openFileTabsForCommands: [FileTabManager.FileTab] { fileTabManager.openTabs }
    var activeFileTabIDForCommands: FileTabID? { fileTabManager.activeTab()?.id }

    // MARK: - Testing Accessors

    var filesContentViewForTesting: NSView? { filesContentView }
    var fileEditorViewForTesting: FileEditorView? { fileEditorView }
    func reviewViewForTesting(tabID: String) -> NSHostingView<ReviewChangesView>? { reviewViewsByTab[tabID] }
    func debugAutoShowReviewChanges(tabID: String, cwd: String) { autoShowReviewChanges(tabID: tabID, cwd: cwd) }
}
