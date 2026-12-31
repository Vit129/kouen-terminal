import AppKit
import SwiftUI
import KouenCore
import QuickLookUI
import KouenLSP

/// File ID for GUI-only file tabs (not daemon-managed).
typealias FileTabID = UUID

/// A read-only file editor panel shown in the content area when a file tab is active.
/// Features: line numbers gutter, syntax highlighting, Quick Look for non-text.
@MainActor
final class FileEditorView: NSView {
    private let syntaxView = SyntaxTextView()
    private let markdownPreviewView = MarkdownPreviewView(frame: .zero)
    private let tableView = DelimitedTableView(frame: .zero)
    private let banner = PartialFileBanner(frame: .zero)
    private var partialWindow = PartialFileReader.initialWindow
    private var contentBottoms: [NSLayoutConstraint] = []
    /// Only part of a large file is loaded, so the text is read-only.
    var isPartial: Bool { !banner.isHidden }
    var partialBannerText: String { banner.text }
    private let modeToggleButton = KouenDesign.softIconButton(symbol: "pencil", tooltip: "Edit Markdown (⌘E)", size: 26)
    private let commentButton = KouenDesign.softIconButton(symbol: "text.bubble", tooltip: "Add Comment on Document (⌥⌘M)", size: 26)
    /// Set by the Files section: a changed file opens with its old lines too.
    private(set) var changes: FileChangesOverlay?
    private let changesButton = KouenDesign.softIconButton(symbol: "plus.forwardslash.minus", tooltip: "Show Changes", size: 26)
    private let messageLabel = NSTextField(labelWithString: "")
    private let quickLookContainer = NSView()
    private let lspSession = LSPFileSession()
    private var reviewDrawerHost: NSHostingView<DocumentReviewDrawerView>?
    private var previewBottomToView: NSLayoutConstraint?
    private var previewBottomToDrawer: NSLayoutConstraint?
    private var fallbackReviewDraft = DocumentReviewDraft()
    private var isSendingReviewComment = false
    private var hasPendingWatcherReload = false
    private var reviewStatusMessage = ""
    private var lastDirtyForReview = false

    /// Provided by `FilePreviewCoordinator` so comments stay scoped per terminal tab and file path.
    var reviewDraftProvider: ((String) -> DocumentReviewDraft)?
    /// Provided by `FilePreviewCoordinator` so target agent lookup stays locked to this tab/project.
    var owningTabIDProvider: (() -> TabID?)?

    private static let maxPreviewBytes = 5_000_000
    private(set) var filePath: String = ""
    /// The file has a rendered preview (markdown, code or table) that ⌘E toggles with text.
    private var isMarkdownFile = false
    private var isTableFile = false
    private var isMarkdownEditMode = false
    private var currentMarkdownRaw: String = ""
    /// The text on disk, as last loaded or saved.
    private var savedRaw = ""
    /// True when the file on disk diverged from `savedRaw` while the buffer held unsaved edits.
    private(set) var hasExternalDiskChange = false
    /// Notice text recorded when an external change is detected while dirty.
    private(set) var externalChangeNotice: String?
    /// Counts loads, so a read that finishes late cannot replace newer content.
    private var loadGeneration = 0
    /// True while a newly opened file is being read: the views still hold the previous file's text.
    private var isAwaitingContent = false
    /// Asks before overwriting a file that changed on disk. Override in tests to avoid modal alerts.
    var confirmOverwriteExternalChange: @MainActor (String) -> Bool = { FileEditorView.defaultConfirmOverwriteExternalChange(fileName: $0) }
    /// Notifies the user when an external change is detected while dirty.
    var onExternalChangeNotice: @MainActor (String) -> Void = { DisplayMessage.show($0) }
    private var diffHostingView: NSHostingView<DiffPaneView>?

    var activeDiagnostics: [LSPDiagnostic] { syntaxView.activeDiagnostics }
    /// True once `load(path:)` has routed the current file through the syntax-highlighted
    /// text view (copy/find/vi-mode all work there) rather than Quick Look (a separate,
    /// read-only renderer that doesn't wire into this app's Edit menu).
    var isShowingSyntaxView: Bool { !syntaxView.isHidden }
    var isShowingMarkdownPreview: Bool { !markdownPreviewView.isHidden }
    var isShowingTable: Bool { !tableView.isHidden }
    var isShowingQuickLook: Bool { !quickLookContainer.isHidden }
    /// Test-only: the text the editor holds, and a direct edit (see `SyntaxTextView.debugSetText`).
    var loadedText: String { syntaxView.string }
    func debugSetText(_ text: String) { syntaxView.debugSetText(text) }
    struct UnsavedBuffer: Equatable {
        var text: String
        var savedBaseline: String
        var hasExternalDiskChange: Bool
        var externalChangeNotice: String?
        var isMarkdownEditMode: Bool
    }

    /// Snapshot of the current buffer when it holds unsaved edits; nil when clean or read-only.
    func captureUnsavedBuffer() -> UnsavedBuffer? {
        guard !filePath.isEmpty, !isPartial, isDirty else { return nil }
        return UnsavedBuffer(
            text: currentReviewText,
            savedBaseline: savedRaw,
            hasExternalDiskChange: hasExternalDiskChange,
            externalChangeNotice: externalChangeNotice,
            isMarkdownEditMode: isMarkdownEditMode
        )
    }

    /// Only the syntax editor is ever actually editable (markdown/rich preview is a
    /// read-only WKWebView render) — nothing to be dirty about otherwise.
    /// Edits made in text mode stay unsaved while the preview or table shows.
    var isDirty: Bool {
        guard !isAwaitingContent else { return false }
        if isShowingMarkdownPreview || isShowingTable { return currentMarkdownRaw != savedRaw }
        return isShowingSyntaxView && syntaxView.isDirty
    }
    /// Fired on every keystroke while the syntax editor is visible, so a host (the file
    /// tab bar's `*` marker) can re-read `isDirty` live instead of only on tab switch.
    var onDirtyChange: (() -> Void)?
    /// Writes the current buffer to disk immediately — used by a close-tab confirmation's
    /// "Save" action, outside the normal ⌘S/`:w` vi keybindings.
    @discardableResult
    func save() -> Bool { syntaxView.saveNow() }
    /// Reverts the buffer back to the last-saved content without touching disk — a close-tab
    /// confirmation's "Discard" action.
    func discardChanges() {
        currentMarkdownRaw = savedRaw
        guard isShowingMarkdownPreview || isShowingTable else {
            syntaxView.discardChanges()
            return
        }
        let ext = (filePath as NSString).pathExtension.lowercased()
        syntaxView.load(text: savedRaw, fileExtension: ext, resetScroll: false)
        if isShowingTable {
            tableView.load(text: savedRaw, fileExtension: ext, resetScroll: false)
        } else {
            markdownPreviewView.update(markdown: savedRaw)
        }
        onDirtyChange?()
    }
    private let fileWatcher = FileChangeWatcher()
    private let symbolIndex = WorkspaceSymbolIndex()
    /// A file reload (watcher, save) must not re-crawl the whole workspace when the root is unchanged.
    private var lastSymbolScanRoot: String?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func load(path: String) {
        load(path: path, restoring: nil)
    }

    func load(path: String, restoring unsaved: UnsavedBuffer?) {
        var cleanPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if (cleanPath.hasPrefix("'") && cleanPath.hasSuffix("'")) ||
           (cleanPath.hasPrefix("\"") && cleanPath.hasSuffix("\"")) {
            cleanPath = String(cleanPath.dropFirst().dropLast())
        }
        let isReloadingSamePath = filePath == cleanPath
        filePath = cleanPath
        loadGeneration += 1
        let holdsAnotherFile = !isReloadingSamePath || isAwaitingContent
        isAwaitingContent = false
        if !isReloadingSamePath {
            partialWindow = PartialFileReader.initialWindow
            setPart(nil)
            hasExternalDiskChange = false
            externalChangeNotice = nil
        }
        // Track in MRU for :recent command
        WorkbenchMRU.shared.add(cleanPath)
        // Wire :copy-path callbacks
        syntaxView.onCurrentFile = { [weak self] in self?.filePath }
        syntaxView.onCurrentCWD = {
            let coordinator = SessionCoordinator.shared
            return WorkbenchContextResolver.resolve(
                snapshot: coordinator.snapshot,
                focusedSurfaceID: coordinator.activeSurfaceID,
                currentFilePath: nil
            )?.cwd
        }
        quickLookContainer.isHidden = true
        let expanded = (cleanPath as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).resolvingSymlinksInPath()

        startWatching(cleanPath: cleanPath, expanded: expanded, url: url)
        changes?.load(path: url.path)

        let ext = (cleanPath as NSString).pathExtension.lowercased()
        if let unsaved {
            setPart(nil)
            savedRaw = unsaved.savedBaseline
            currentMarkdownRaw = unsaved.text
            isMarkdownEditMode = unsaved.isMarkdownEditMode
            hasExternalDiskChange = unsaved.hasExternalDiskChange
            externalChangeNotice = unsaved.externalChangeNotice

            let diskText = FileEditorPersistence.load(from: url).flatMap { String(data: $0, encoding: .utf8) }
            noteDiskText(diskText)

            applyLoadedContent(
                contents: unsaved.text,
                ext: ext,
                url: url,
                cleanPath: cleanPath,
                isReloadingSamePath: true,
                restoredBaseline: unsaved.savedBaseline
            )
            return
        }

        // Quick Look for images/PDFs
        if FileViewRouting.usesQuickLook(ext: ext) {
            showQuickLook(url: url)
            return
        }

        guard let attributes = try? FileManager.default.attributesOfItem(atPath: expanded),
              let size = attributes[.size] as? Int else {
            setPart(nil)
            showMessage("Unable to read file.")
            return
        }
        guard size <= Self.maxPreviewBytes else {
            // Until the part arrives the view may still hold the previous file's text.
            syntaxView.isReadOnly = true
            isAwaitingContent = holdsAnotherFile
            loadPart(url: url, ext: ext, cleanPath: cleanPath, isReloadingSamePath: isReloadingSamePath)
            return
        }
        setPart(nil)
        if size <= 128_000 {
            // Fast synchronous path for files <= 128 KB (instantaneous decode, preserves immediate UI sync)
            guard let data = FileEditorPersistence.load(from: url) else {
                showMessage("Unable to read file.")
                return
            }
            guard let contents = String(data: data, encoding: .utf8) else {
                showMessage("Binary file — cannot preview.")
                return
            }
            applyLoadedContent(
                contents: contents,
                ext: ext,
                url: url,
                cleanPath: cleanPath,
                isReloadingSamePath: isReloadingSamePath
            )
            return
        }

        // Heavy files (> 128 KB up to 5 MB): read & decode asynchronously off the main thread
        isAwaitingContent = holdsAnotherFile
        syntaxView.isReadOnly = holdsAnotherFile
        let generation = loadGeneration
        Task { @MainActor [weak self, cleanPath, ext, url, isReloadingSamePath] in
            let result = await Task.detached(priority: .userInitiated) { () -> (contents: String?, isBinary: Bool) in
                guard let data = FileEditorPersistence.load(from: url) else {
                    return (contents: nil, isBinary: false)
                }
                guard let contents = String(data: data, encoding: .utf8) else {
                    return (contents: nil, isBinary: true)
                }
                return (contents: contents, isBinary: false)
            }.value

            guard let self, self.loadGeneration == generation else { return }
            // Typed while the same file was being read again: the edits win.
            if self.isDirty {
                self.noteDiskText(result.contents)
                return
            }
            self.isAwaitingContent = false
            self.syntaxView.isReadOnly = false

            if result.isBinary {
                self.showMessage("Binary file — cannot preview.")
                return
            }
            guard let contents = result.contents else {
                self.showMessage("Unable to read file.")
                return
            }

            self.keepingFocus {
                self.applyLoadedContent(
                    contents: contents,
                    ext: ext,
                    url: url,
                    cleanPath: cleanPath,
                    isReloadingSamePath: isReloadingSamePath
                )
            }
        }
    }

    /// Content that arrives later than `focusActiveView()` replaces the view that had the keyboard.
    /// Hands it to the new one, but leaves it alone when it is elsewhere (terminal, find field).
    private func keepingFocus(_ apply: () -> Void) {
        let hadFocus = (window?.firstResponder as? NSView)?.isDescendant(of: self) == true
        apply()
        guard hadFocus, let window else { return }
        let now = window.firstResponder as? NSView
        if now == nil || now === self || now?.isHiddenOrHasHiddenAncestor == true { focusActiveView() }
    }

    private func applyLoadedContent(
        contents: String,
        ext: String,
        url: URL,
        cleanPath: String,
        isReloadingSamePath: Bool,
        restoredBaseline: String? = nil
    ) {
        if ext == "diff" || ext == "patch" {
            isMarkdownFile = false
            isMarkdownEditMode = false
            modeToggleButton.isHidden = true
            commentButton.isHidden = true
            markdownPreviewView.isHidden = true
            tableView.isHidden = true
            syntaxView.isHidden = true
            quickLookContainer.isHidden = true
            messageLabel.isHidden = true
            refreshReviewDrawer()

            let titleName = (cleanPath as NSString).lastPathComponent
            let pane = DiffPaneView(diffText: contents, title: "Diff: \(titleName)")
            if let existing = diffHostingView {
                existing.rootView = pane
                existing.isHidden = false
            } else {
                let hosting = NSHostingView(rootView: pane)
                hosting.translatesAutoresizingMaskIntoConstraints = false
                addSubview(hosting)
                let bottom = hosting.bottomAnchor.constraint(
                    equalTo: bottomAnchor, constant: isPartial ? -PartialFileBanner.height : 0)
                contentBottoms.append(bottom)
                NSLayoutConstraint.activate([
                    hosting.topAnchor.constraint(equalTo: topAnchor),
                    hosting.leadingAnchor.constraint(equalTo: leadingAnchor),
                    hosting.trailingAnchor.constraint(equalTo: trailingAnchor),
                    bottom,
                ])
                diffHostingView = hosting
            }
            return
        }

        diffHostingView?.isHidden = true

        // Part of a file is plain text or a table; a rendered page of it would be broken.
        let isRich = !isPartial && MarkdownPreviewView.isRichPreviewExtension(ext)
        let isCode = !isPartial && MarkdownPreviewView.isSupportedCodeFile(url)
        isTableFile = DelimitedTextParser.isDelimited(fileExtension: ext)
        if isRich || isCode || isTableFile {
            isMarkdownFile = true
            currentMarkdownRaw = contents
            savedRaw = restoredBaseline ?? contents
            modeToggleButton.isHidden = false
            // Code files default to the syntax editor (keeps LSP/save/diff gutter as the primary
            // view); markdown/mermaid default to the rendered preview. Reset on every new path so
            // a mode left over from a previously viewed file in this same panel doesn't leak into
            // the next one — reloading the same path (file watcher, tab re-select) keeps whatever
            // mode the user is currently in.
            if !isReloadingSamePath {
                isMarkdownEditMode = isCode
            }
            if !isMarkdownEditMode {
                if let restoredBaseline {
                    // Keep syntaxView populated so save() writes the unsaved edits even in preview/table mode.
                    syntaxView.load(text: contents, fileExtension: ext, resetScroll: true)
                    syntaxView.markSaved(restoredBaseline)
                }
                showMarkdownPreview(contents, url: url, resetScroll: !isReloadingSamePath || restoredBaseline != nil)
            } else {
                showText(contents, fileExtension: ext, resetScroll: !isReloadingSamePath || restoredBaseline != nil)
                if let restoredBaseline {
                    syntaxView.markSaved(restoredBaseline)
                }
                updateModeButtonUI()
            }
            return
        }

        isMarkdownFile = false
        isMarkdownEditMode = false
        savedRaw = restoredBaseline ?? contents
        modeToggleButton.isHidden = true
        markdownPreviewView.isHidden = true
        markdownPreviewView.releaseWebView()
        showText(contents, fileExtension: ext, resetScroll: !isReloadingSamePath || restoredBaseline != nil)
        if let restoredBaseline {
            syntaxView.markSaved(restoredBaseline)
        }
    }

    // MARK: - Part of a large file

    /// Loads one end of a file over the preview limit; `Load more` doubles the window.
    private func loadPart(url: URL, ext: String, cleanPath: String, isReloadingSamePath: Bool, keepEnd: Bool = false) {
        let window = partialWindow
        let edge = PartialFileReader.edge(forExtension: ext)
        let generation = loadGeneration
        Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try PartialFileReader.read(url, edge: edge, maxBytes: window) }
            }.value
            guard let self, self.loadGeneration == generation, self.partialWindow == window else { return }
            self.isAwaitingContent = false
            switch result {
            case .failure:
                self.setPart(nil)
                self.showMessage("Unable to read file.")
            case .success(nil):
                self.setPart(nil)
                self.showMessage("Binary file — cannot preview.")
            case .success(let part?):
                self.setPart(part)
                if keepEnd, edge == .end, self.isShowingSyntaxView {
                    self.syntaxView.loadKeepingEnd(text: part.text, fileExtension: ext)
                    return
                }
                self.keepingFocus {
                    self.applyLoadedContent(
                        contents: part.text, ext: ext, url: url, cleanPath: cleanPath, isReloadingSamePath: isReloadingSamePath)
                }
                if edge == .end, !isReloadingSamePath, self.isShowingSyntaxView { self.syntaxView.scrollToEnd() }
            }
        }
    }

    private func setPart(_ part: PartialFileText?) {
        let wasPartialText = isPartial && isShowingSyntaxView
        banner.update(part, window: partialWindow)
        // Load more that completes a file keeps showing text, not its rendered preview.
        if wasPartialText, !isPartial { isMarkdownEditMode = true }
        syntaxView.isReadOnly = isPartial
        for constraint in contentBottoms { constraint.constant = isPartial ? -PartialFileBanner.height : 0 }
    }

    func loadMore() {
        guard isPartial else { return }
        partialWindow = PartialFileReader.nextWindow(after: partialWindow)
        let url = URL(fileURLWithPath: (filePath as NSString).expandingTildeInPath).resolvingSymlinksInPath()
        loadPart(url: url, ext: url.pathExtension.lowercased(), cleanPath: filePath, isReloadingSamePath: true, keepEnd: true)
    }

    func navigateTo(line: Int, column: Int) {
        changes?.showText()
        syntaxView.navigateTo(line: line, column: column)
    }

    // MARK: - Setup

    private func setup() {
        wantsLayer = true
        layer?.backgroundColor = .clear

        syntaxView.translatesAutoresizingMaskIntoConstraints = false
        syntaxView.onSave = { [weak self] text in
            guard let self, !self.filePath.isEmpty, !self.isAwaitingContent else { return false }
            let name = (self.filePath as NSString).lastPathComponent
            let expanded = Self.resolveSavePath(self.filePath)
            let url = URL(fileURLWithPath: expanded).resolvingSymlinksInPath()
            if self.hasExternalDiskChange || self.diskContentDiffersFromSaved(url: url) {
                guard self.confirmOverwriteExternalChange(name) else {
                    self.hasExternalDiskChange = true
                    return false
                }
            }
            guard FileEditorPersistence.save(text, to: expanded) else {
                DisplayMessage.show("Failed to save \(name)")
                return false
            }
            self.currentMarkdownRaw = text
            self.savedRaw = text
            self.hasExternalDiskChange = false
            self.externalChangeNotice = nil
            self.markdownPreviewView.update(markdown: text)
            self.refreshReviewDrawer()
            DisplayMessage.show("Saved \(name)")
            return true
        }
        // LSP hooks
        syntaxView.onHover = { [weak self] position in await self?.lspSession.hover(position: position) }
        syntaxView.onDefinition = { [weak self] position in await self?.lspSession.definition(position: position) }
        syntaxView.onNavigateToDefinition = { [weak self] target in
            self?.load(path: target.url.path)
            self?.navigateTo(line: target.line, column: target.column)
        }
        addSubview(syntaxView)

        markdownPreviewView.translatesAutoresizingMaskIntoConstraints = false
        markdownPreviewView.isHidden = true
        markdownPreviewView.onOpenFile = { [weak self] targetPath in
            self?.load(path: targetPath)
        }
        markdownPreviewView.onRequestComment = { [weak self] selection in
            self?.handleDocumentCommentRequest(selection)
        }
        addSubview(markdownPreviewView)

        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.isHidden = true
        tableView.onFind = { [weak self] in self?.showFindBar() }
        markdownPreviewView.onFind = tableView.onFind
        addSubview(tableView)

        banner.onLoadMore = { [weak self] in self?.loadMore() }
        addSubview(banner)

        modeToggleButton.translatesAutoresizingMaskIntoConstraints = false
        modeToggleButton.isHidden = true
        modeToggleButton.target = self
        modeToggleButton.action = #selector(toggleMarkdownMode)

        commentButton.translatesAutoresizingMaskIntoConstraints = false
        commentButton.isHidden = true
        commentButton.target = self
        commentButton.action = #selector(requestDocumentComment)
        changesButton.isHidden = true
        changesButton.target = self
        changesButton.action = #selector(toggleChanges)
        changesButton.setAccessibilityIdentifier("btn_toggleChanges_fileEditor")
        // A stack closes the gap of a hidden button.
        let modeButtons = NSStackView(views: [commentButton, changesButton, modeToggleButton])
        modeButtons.spacing = KouenDesign.Spacing.xs
        modeButtons.translatesAutoresizingMaskIntoConstraints = false
        addSubview(modeButtons)

        messageLabel.translatesAutoresizingMaskIntoConstraints = false
        messageLabel.font = KouenDesign.Typography.sidebarLabel
        messageLabel.textColor = KouenDesign.chrome.textTertiary
        messageLabel.alignment = .center
        messageLabel.isHidden = true
        addSubview(messageLabel)

        quickLookContainer.translatesAutoresizingMaskIntoConstraints = false
        quickLookContainer.isHidden = true
        addSubview(quickLookContainer)

        let previewBottom = markdownPreviewView.bottomAnchor.constraint(equalTo: bottomAnchor)
        previewBottomToView = previewBottom

        NSLayoutConstraint.activate([
            syntaxView.topAnchor.constraint(equalTo: topAnchor),
            syntaxView.leadingAnchor.constraint(equalTo: leadingAnchor),
            syntaxView.trailingAnchor.constraint(equalTo: trailingAnchor),

            markdownPreviewView.topAnchor.constraint(equalTo: topAnchor),
            markdownPreviewView.leadingAnchor.constraint(equalTo: leadingAnchor),
            markdownPreviewView.trailingAnchor.constraint(equalTo: trailingAnchor),
            previewBottom,

            tableView.topAnchor.constraint(equalTo: topAnchor),
            tableView.leadingAnchor.constraint(equalTo: leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: trailingAnchor),

            banner.leadingAnchor.constraint(equalTo: leadingAnchor),
            banner.trailingAnchor.constraint(equalTo: trailingAnchor),
            banner.bottomAnchor.constraint(equalTo: bottomAnchor),

            modeButtons.topAnchor.constraint(equalTo: topAnchor, constant: KouenDesign.Spacing.xs),
            modeButtons.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -KouenDesign.Spacing.md),

            messageLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            messageLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            quickLookContainer.topAnchor.constraint(equalTo: topAnchor),
            quickLookContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            quickLookContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            quickLookContainer.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        contentBottoms = [syntaxView, tableView].map { $0.bottomAnchor.constraint(equalTo: bottomAnchor) }
        NSLayoutConstraint.activate(contentBottoms)

        lspSession.onDiagnostics = { [weak self] diagnostics in
            self?.syntaxView.setDiagnostics(diagnostics)
        }
        syntaxView.onDirtyChange = { [weak self] in
            guard let self else { return }
            self.onDirtyChange?()
            let dirty = self.isDirty
            if dirty { self.changes?.showText() }
            if dirty != self.lastDirtyForReview {
                self.lastDirtyForReview = dirty
                self.refreshReviewDrawer()
            }
        }
    }

    // MARK: - Changes

    func enableChanges() {
        let overlay = FileChangesOverlay()
        overlay.canCover = { [weak self] in self?.canShowChanges ?? false }
        overlay.onChange = { [weak self] in self?.changesDidUpdate() }
        addSubview(overlay, positioned: .below, relativeTo: modeToggleButton.superview)
        NSLayoutConstraint.activate([
            overlay.topAnchor.constraint(equalTo: topAnchor),
            overlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: trailingAnchor),
            overlay.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        changes = overlay
    }

    /// Images, `.patch` files and messages are no text to compare, and unsaved edits are not in Git's answer.
    private var canShowChanges: Bool {
        (isShowingSyntaxView || isShowingMarkdownPreview || isShowingTable) && !isDirty && !isPartial
    }

    private func changesDidUpdate() {
        updateModeButtonUI()
        refreshReviewDrawer()
        // Keys must not reach the editor behind the changes.
        if changes?.isShown == true, let focused = window?.firstResponder as? NSView,
           focused !== self, focused.isDescendant(of: self) {
            window?.makeFirstResponder(self)
        }
    }

    private func updateChangesButton() {
        let isShown = changes?.isShown == true
        changesButton.isHidden = changes?.isAvailable != true || !canShowChanges
        changesButton.setSymbol(isShown ? "doc.text" : "plus.forwardslash.minus",
                                accessibilityDescription: isShown ? "Hide Changes" : "Show Changes", pointSize: 12, weight: .medium)
        changesButton.toolTip = isShown ? "Hide Changes" : "Show Changes"
    }

    @objc private func toggleChanges() {
        guard let changes else { return }
        changes.isShown ? changes.showText() : changes.showChanges()
        focusActiveView()
    }

    // MARK: - Document Review Comments

    private var activeReviewDraft: DocumentReviewDraft {
        guard !filePath.isEmpty else { return fallbackReviewDraft }
        return reviewDraftProvider?(filePath) ?? fallbackReviewDraft
    }

    private var isHoldingReloadForReview: Bool {
        activeReviewDraft.isComposing || isSendingReviewComment
    }

    private var currentReviewText: String {
        if isShowingSyntaxView { return syntaxView.string }
        return currentMarkdownRaw
    }

    @objc private func requestDocumentComment() {
        guard isShowingMarkdownPreview else { return }
        markdownPreviewView.requestSelectionComment()
    }

    private func handleDocumentCommentRequest(_ selection: DocumentReviewSelection) {
        guard isMarkdownFile, !isTableFile else { return }
        let draft = activeReviewDraft
        reviewStatusMessage = ""
        if draft.reattachingID != nil {
            draft.applyReattach(selection: selection, currentText: currentReviewText)
            refreshReviewDrawer()
            flushPendingReloadIfNeeded()
        } else {
            draft.beginNewComment(selection: selection)
            refreshReviewDrawer()
        }
    }

    private func makeReviewDrawerView() -> DocumentReviewDrawerView {
        let draft = activeReviewDraft
        return DocumentReviewDrawerView(
            filePath: filePath,
            owningTabID: owningTabIDProvider?(),
            currentText: currentReviewText,
            isDirty: isDirty,
            draft: draft,
            isSending: isSendingReviewComment,
            statusMessage: reviewStatusMessage,
            onAddOrReattach: { [weak self] body in
                guard let self else { return }
                if draft.addNote(filePath: self.filePath, body: body, currentText: self.currentReviewText) {
                    self.reviewStatusMessage = ""
                }
                self.refreshReviewDrawer()
                self.flushPendingReloadIfNeeded()
            },
            onCancelComposing: { [weak self] in
                draft.cancelComposing()
                self?.refreshReviewDrawer()
                self?.flushPendingReloadIfNeeded()
            },
            onSend: { [weak self] target in
                await self?.sendDocumentComments(to: target)
            },
            onVisibilityChange: { [weak self] in
                self?.refreshReviewDrawer()
            }
        )
    }

    private func refreshReviewDrawer() {
        updateChangesButton()
        commentButton.isHidden = !(isMarkdownFile && !isMarkdownEditMode && !isTableFile && !isPartial)
            || changes?.isShown == true
        let draft = activeReviewDraft
        let shouldShow = isMarkdownFile && !isTableFile && !isPartial && (draft.isComposing || !draft.notes.isEmpty)
        guard shouldShow else {
            reviewDrawerHost?.isHidden = true
            previewBottomToDrawer?.isActive = false
            previewBottomToView?.isActive = true
            return
        }

        let view = makeReviewDrawerView()
        let host: NSHostingView<DocumentReviewDrawerView>
        if let existing = reviewDrawerHost {
            existing.rootView = view
            host = existing
        } else {
            let created = NSHostingView(rootView: view)
            created.translatesAutoresizingMaskIntoConstraints = false
            created.sizingOptions = [.intrinsicContentSize]
            addSubview(created)
            let bottomToDrawer = markdownPreviewView.bottomAnchor.constraint(equalTo: created.topAnchor)
            previewBottomToDrawer = bottomToDrawer
            NSLayoutConstraint.activate([
                created.leadingAnchor.constraint(equalTo: leadingAnchor),
                created.trailingAnchor.constraint(equalTo: trailingAnchor),
                created.bottomAnchor.constraint(equalTo: bottomAnchor),
                created.heightAnchor.constraint(lessThanOrEqualToConstant: 260),
            ])
            reviewDrawerHost = created
            host = created
        }
        host.isHidden = false
        previewBottomToView?.isActive = false
        previewBottomToDrawer?.isActive = true
        host.invalidateIntrinsicContentSize()
    }

    private func flushPendingReloadIfNeeded() {
        guard hasPendingWatcherReload, !isHoldingReloadForReview, !filePath.isEmpty else { return }
        hasPendingWatcherReload = false
        load(path: filePath)
    }

    private func sendDocumentComments(to target: ReviewAgentTarget) async {
        guard !isSendingReviewComment, !filePath.isEmpty else { return }
        isSendingReviewComment = true
        refreshReviewDrawer()
        defer {
            isSendingReviewComment = false
            refreshReviewDrawer()
            flushPendingReloadIfNeeded()
        }

        let snapshot = SessionCoordinator.shared.snapshot
        let liveTargets: [ReviewAgentTarget]
        if let owningTabID = owningTabIDProvider?() {
            liveTargets = DocumentReviewTargetResolver.targets(in: snapshot, owner: .tab(owningTabID))
        } else {
            liveTargets = []
        }
        let allowed = Set(liveTargets.filter { $0.id == target.id && $0.agentPID == target.agentPID }.map(\.id))
        let result = await activeReviewDraft.send(
            filePath: filePath,
            to: target.id,
            allowed: allowed,
            currentText: currentReviewText,
            isDirty: isDirty
        ) { surfaceID, text in
            await ReviewAgentDelivery.send(text, to: surfaceID)
        }

        switch result {
        case .sent:
            reviewStatusMessage = "Sent to \(target.title)"
        case .dirtyFile:
            reviewStatusMessage = "Save file before sending comments."
        case .needsReattachment(let unmatched):
            reviewStatusMessage = "Reattach \(unmatched.count) comment\(unmatched.count == 1 ? "" : "s") before sending."
        case .unavailable:
            reviewStatusMessage = "Could not send. Check that the agent is still idle."
        case .deliveryFailed:
            reviewStatusMessage = "Could not send. Comments are still available."
        }
    }

    // MARK: - Editing

    /// Focuses whichever inner view is actually showing (syntax editor, markdown/rich
    /// preview, or neither) instead of always leaving `self` as first responder. Without
    /// this, a freshly opened code file (which defaults straight into the editable syntax
    /// view, not the preview) never routes keystrokes to `syntaxView`'s vi-engine at all —
    /// `self.keyDown` has no case for a bare `i` once already in edit mode, so it's silently
    /// dropped. Same call `toggleMarkdownMode()` already makes on mode switch; this covers
    /// the initial file-open path, which previously always focused `self` instead.
    func focusActiveView() {
        if changes?.isShown == true {
            window?.makeFirstResponder(self)
        } else if isShowingSyntaxView {
            syntaxView.focus()
        } else if isShowingMarkdownPreview {
            window?.makeFirstResponder(markdownPreviewView)
        } else if isShowingTable {
            tableView.focus()
        } else {
            window?.makeFirstResponder(self)
        }
    }

    func showFindBar() {
        changes?.showText()
        // The table and the rendered preview have no find bar; their text mode does.
        if isShowingTable || isShowingMarkdownPreview { toggleMarkdownMode() }
        guard isShowingSyntaxView else { return }
        syntaxView.showFindBar()
    }

    func showFindAndReplace() {
        showFindBar()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let cmd = event.modifierFlags.contains(.command)
        let opt = event.modifierFlags.contains(.option)
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if cmd && opt && key == "m" && isShowingMarkdownPreview {
            requestDocumentComment()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let cmd = event.modifierFlags.contains(.command)
        let shift = event.modifierFlags.contains(.shift)
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if cmd {
            if (key == "e" || (shift && key == "v")) && (isMarkdownFile || changes?.isShown == true) {
                toggleMarkdownMode()
                return
            }
            switch key {
            case "s": NSSound.beep()
            case "f":
                showFindBar()
            default: super.keyDown(with: event)
            }
            return
        }

        // Vi-style "i" pressed while looking at the rendered preview (not the raw/syntax
        // view): jump into edit mode and straight into insert, same as pressing "i" would
        // do if the syntax view already had focus — otherwise "i" here silently no-ops
        // because the preview is a WKWebView with no vi-engine wired into it.
        if key == "i" && (changes?.isShown == true || isMarkdownFile && !isMarkdownEditMode) {
            toggleMarkdownMode()
            syntaxView.enterInsertMode()
            return
        }
        super.keyDown(with: event)
    }

    override var acceptsFirstResponder: Bool { true }

    // FileEditorView (not syntaxView) is first responder here — see keyDown override
    // above. NSView has no copy(_:), so Edit > Copy needs an explicit forward to the
    // inner view, which does the actual selection/clipboard work.
    @objc func copy(_ sender: Any?) {
        if isShowingTable {
            tableView.copy(sender)
        } else if isMarkdownFile && !isMarkdownEditMode {
            markdownPreviewView.copy(sender)
        } else {
            syntaxView.copy(sender)
        }
    }

    // MARK: - Display

    private func showMarkdownPreview(_ text: String, url: URL, resetScroll: Bool) {
        messageLabel.isHidden = true
        syntaxView.isHidden = true
        quickLookContainer.isHidden = true
        markdownPreviewView.isHidden = isTableFile
        tableView.isHidden = !isTableFile
        modeToggleButton.isHidden = false
        updateModeButtonUI()

        if isTableFile {
            tableView.load(text: text, fileExtension: url.pathExtension, resetScroll: resetScroll)
        } else if resetScroll {
            markdownPreviewView.load(markdown: text, fileURL: url)
        } else {
            markdownPreviewView.update(markdown: text)
        }
        refreshReviewDrawer()
    }

    @objc func toggleMarkdownMode() {
        if let changes, changes.isShown {
            changes.showText()
            if isShowingSyntaxView {
                syntaxView.focus()
                return
            }
        }
        guard isMarkdownFile else { return }
        isMarkdownEditMode.toggle()
        updateModeButtonUI()

        let ext = (filePath as NSString).pathExtension.lowercased()
        if isMarkdownEditMode {
            markdownPreviewView.isHidden = true
            showText(currentMarkdownRaw, fileExtension: ext, resetScroll: false)
            syntaxView.markSaved(savedRaw)
            syntaxView.focus()
        } else {
            let text = syntaxView.string
            currentMarkdownRaw = text
            syntaxView.isHidden = true
            if isTableFile {
                tableView.isHidden = false
                tableView.load(text: text, fileExtension: ext, resetScroll: false)
                tableView.focus()
                refreshReviewDrawer()
                return
            }
            markdownPreviewView.isHidden = false
            markdownPreviewView.update(markdown: text)
            window?.makeFirstResponder(markdownPreviewView)
        }
        refreshReviewDrawer()
    }

    private static func previewTypeName(forPath path: String) -> String {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        let ext = url.pathExtension.lowercased()
        if ["mermaid", "mmd"].contains(ext) { return "Mermaid" }
        if DelimitedTextParser.isDelimited(fileExtension: ext) { return "Table" }
        if let lang = MarkdownPreviewView.language(forFile: url) { return lang.capitalized }
        return "Markdown"
    }

    private func updateModeButtonUI() {
        let typeName = Self.previewTypeName(forPath: filePath)
        if isMarkdownEditMode, changes?.isShown != true {
            modeToggleButton.setSymbol("eye", accessibilityDescription: "Preview \(typeName) (⌘E)", pointSize: 12, weight: .medium)
            modeToggleButton.toolTip = "Preview \(typeName) (⌘E)"
        } else {
            modeToggleButton.setSymbol("pencil", accessibilityDescription: "Edit \(typeName) (⌘E)", pointSize: 12, weight: .medium)
            modeToggleButton.toolTip = "Edit \(typeName) (⌘E)"
        }
    }

    private func showText(_ text: String, fileExtension ext: String, resetScroll: Bool) {
        messageLabel.isHidden = true
        syntaxView.isHidden = false
        if !quickLookContainer.isHidden { closeQuickLook() }
        quickLookContainer.isHidden = true
        markdownPreviewView.isHidden = true
        tableView.isHidden = true

        syntaxView.load(text: text, fileExtension: ext, resetScroll: resetScroll)
        // Line numbers of a part do not match the file, so no diff marks and no language server.
        guard !isPartial else {
            lspSession.close()
            return
        }
        if ["diff", "patch"].contains(ext) {
            let diffLines = GitDiffGutter.contentLines(text)
            syntaxView.setDiffLines(diffLines)
            if resetScroll, let firstChangedLine = diffLines.keys.min() {
                syntaxView.navigateTo(line: firstChangedLine, column: 1)
            }
        } else {
            let path = filePath
            Task.detached(priority: .utility) {
                let diffLines = await GitDiffGutter.diffLines(for: path)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.syntaxView.setDiffLines(diffLines)
                    if resetScroll, let firstChangedLine = diffLines.keys.min() {
                        self.syntaxView.navigateTo(line: firstChangedLine, column: 1)
                    }
                }
            }
        }

        let fileDir = (filePath as NSString).deletingLastPathComponent
        let coordinator = SessionCoordinator.shared
        let root = WorkbenchContextResolver.resolve(
            snapshot: coordinator.snapshot,
            focusedSurfaceID: coordinator.activeSurfaceID,
            currentFilePath: filePath
        )?.cwd ?? fileDir
        if root != lastSymbolScanRoot {
            lastSymbolScanRoot = root
            symbolIndex.scan(root: root)
        }
        syntaxView.symbolIndex = symbolIndex
        lspSession.open(url: URL(fileURLWithPath: filePath), text: text, fileExtension: ext)
        refreshReviewDrawer()
    }

    // MARK: - External File Change Handling

    private func startWatching(cleanPath: String, expanded: String, url: URL) {
        fileWatcher.start(path: expanded) { [weak self] in
            self?.handleWatcherEvent(cleanPath: cleanPath, expanded: expanded, url: url)
        }
    }

    private func handleWatcherEvent(cleanPath: String, expanded: String, url: URL) {
        guard filePath == cleanPath else { return }
        if isHoldingReloadForReview {
            hasPendingWatcherReload = true
            return
        }
        if isDirty && !isPartial {
            // Re-arm first: an atomic write renames a new file over the watched fd, even with the same text.
            startWatching(cleanPath: cleanPath, expanded: expanded, url: url)
            noteDiskText(FileEditorPersistence.load(from: url).flatMap { String(data: $0, encoding: .utf8) })
            return
        }
        hasExternalDiskChange = false
        externalChangeNotice = nil
        load(path: cleanPath)
    }

    /// Records, and tells the user once, that the file changed under unsaved edits. `nil` means unreadable.
    private func noteDiskText(_ diskText: String?) {
        guard diskText != savedRaw, !hasExternalDiskChange else { return }
        hasExternalDiskChange = true
        let name = (filePath as NSString).lastPathComponent
        let message = diskText == nil
            ? "\(name) changed or was removed on disk — unsaved edits kept"
            : "\(name) changed on disk — unsaved edits kept"
        externalChangeNotice = message
        onExternalChangeNotice(message)
    }

    private func diskContentDiffersFromSaved(url: URL) -> Bool {
        guard let data = FileEditorPersistence.load(from: url),
              let diskText = String(data: data, encoding: .utf8) else {
            return true
        }
        return diskText != savedRaw
    }

    static func resolveSavePath(_ path: String) -> String {
        (path as NSString).expandingTildeInPath
    }

    static func defaultConfirmOverwriteExternalChange(fileName: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "\"\(fileName)\" has changed on disk."
        alert.informativeText = "Another process modified this file since you opened it. Overwrite the changes on disk?"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Overwrite")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Releases the LSP server and file watch when the editor panel is removed.
    func teardown() {
        changes?.clear()
        lspSession.close()
        fileWatcher.stop()
        closeQuickLook()
        markdownPreviewView.releaseWebView()
    }

    /// QLPreviewView keeps a QuickLook XPC session alive until `close()` is called, but `close()`
    /// aborts the app when the view is not in a window; there, dropping the item releases it.
    private func closeQuickLook() {
        for case let preview as QLPreviewView in quickLookContainer.subviews {
            if preview.window != nil { preview.close() } else { preview.previewItem = nil }
            preview.removeFromSuperview()
        }
    }

    private func showMessage(_ message: String) {
        lspSession.close()
        syntaxView.isHidden = true
        tableView.isHidden = true
        markdownPreviewView.isHidden = true
        markdownPreviewView.releaseWebView()
        closeQuickLook()
        modeToggleButton.isHidden = true
        commentButton.isHidden = true
        quickLookContainer.isHidden = true
        messageLabel.isHidden = false
        messageLabel.stringValue = message
        refreshReviewDrawer()
    }

    private func showQuickLook(url: URL) {
        lspSession.close()
        syntaxView.isHidden = true
        tableView.isHidden = true
        markdownPreviewView.isHidden = true
        markdownPreviewView.releaseWebView()
        modeToggleButton.isHidden = true
        commentButton.isHidden = true
        messageLabel.isHidden = true
        quickLookContainer.isHidden = false
        refreshReviewDrawer()

        if let existing = quickLookContainer.subviews.first as? QLPreviewView {
            // Reuse existing preview view — avoids blink on file switch
            if existing.previewItem?.previewItemURL == url {
                existing.refreshPreviewItem()
            } else {
                existing.previewItem = url as NSURL
            }
            return
        }

        guard let preview = QLPreviewView(frame: .zero, style: .normal) else {
            showMessage("Unable to start Quick Look preview.")
            return
        }
        preview.translatesAutoresizingMaskIntoConstraints = false
        preview.autostarts = true
        preview.previewItem = url as NSURL
        quickLookContainer.addSubview(preview)
        NSLayoutConstraint.activate([
            preview.topAnchor.constraint(equalTo: quickLookContainer.topAnchor),
            preview.leadingAnchor.constraint(equalTo: quickLookContainer.leadingAnchor),
            preview.trailingAnchor.constraint(equalTo: quickLookContainer.trailingAnchor),
            preview.bottomAnchor.constraint(equalTo: quickLookContainer.bottomAnchor),
        ])
    }
}
