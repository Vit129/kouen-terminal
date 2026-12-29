// ponytail: intentionally AppKit — syntax highlight uses custom NSTextStorage + layout manager; SwiftUI TextEditor has no equivalent hook.
import AppKit
import KouenCore
import QuickLookUI
import KouenLSP

/// Read-only preview of a file's contents, hosted in the sidebar in place of
/// the file tree.
@MainActor
final class FileViewerViewController: NSViewController {
    /// Files larger than this are not loaded into the text view.
    private static let maxPreviewBytes = 1_000_000

    private let header = NSView()
    private let backButton = KouenDesign.softIconButton(symbol: "chevron.left", tooltip: "Back to file tree")
    private let pathLabel = NSTextField(labelWithString: "")
    private let modeButton = KouenDesign.softIconButton(symbol: "pencil", tooltip: "Edit / View Source (⌘E)", size: 24)
    private let syntaxView = SyntaxTextView()
    private let markdownPreviewView = MarkdownPreviewView(frame: .zero)
    private let tableView = DelimitedTableView(frame: .zero)
    private let banner = PartialFileBanner(frame: .zero)
    private var partialWindow = PartialFileReader.initialWindow
    private var contentBottoms: [NSLayoutConstraint] = []
    /// Only part of a large file is loaded, so the text is read-only.
    var isPartial: Bool { !banner.isHidden }
    var partialBannerText: String { banner.text }
    /// Created on first QuickLook file, closed and dropped when another kind of file shows.
    private var quickLookView: QLPreviewView?
    private let messageLabel = NSTextField(labelWithString: "")
    private let fileWatcher = FileChangeWatcher()
    // LSP integration (hover, go-to-definition, diagnostics) enabled.
    private let lspSession = LSPFileSession()

    /// The file has a rendered preview (markdown, code or table) that ⌘E toggles with text.
    private var isMarkdownFile = false
    private var isTableFile = false
    private var isMarkdownEditMode = false
    private var currentMarkdownRaw = ""
    /// The text on disk, as last loaded or saved.
    private var savedRaw = ""
    /// The user opened the file and its content has not arrived yet. A reload after the file
    /// changed on disk must not take the keyboard from the terminal.
    private var needsFocus = false

    var isShowingTable: Bool { !tableView.isHidden }
    var isShowingSyntaxView: Bool { !syntaxView.isHidden }

    /// Invoked when the user taps the back button.
    var onBack: (() -> Void)?

    override func loadView() {
        view = NSView()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        setupHeader()
        setupPreviewViews()
        setupMessageLabel()
    }

    /// Reads `path` from disk and displays it. Shows a placeholder message for
    /// binary/oversized files or read failures.
    func load(path: String) {
        needsFocus = true
        reload(path: path)
    }

    private func focusIfOpened(_ focus: () -> Void) {
        guard needsFocus else { return }
        needsFocus = false
        focus()
    }

    private func reload(path: String) {
        var cleanPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if (cleanPath.hasPrefix("'") && cleanPath.hasSuffix("'")) ||
           (cleanPath.hasPrefix("\"") && cleanPath.hasSuffix("\"")) {
            cleanPath = String(cleanPath.dropFirst().dropLast())
        }
        let isReloadingSamePath = pathLabel.toolTip == cleanPath
        pathLabel.stringValue = (cleanPath as NSString).lastPathComponent
        pathLabel.toolTip = cleanPath
        if !isReloadingSamePath {
            partialWindow = PartialFileReader.initialWindow
            setPart(nil)
        }

        let expanded = (cleanPath as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).resolvingSymlinksInPath()
        let ext = url.pathExtension.lowercased()

        fileWatcher.start(path: expanded) { [weak self] in
            guard let self, self.pathLabel.toolTip == cleanPath else { return }
            guard !self.syntaxView.isDirty else { return }
            self.reload(path: cleanPath)
        }

        if FileViewRouting.usesQuickLook(ext: ext) || Self.quickLookExtensions.contains(ext) {
            showQuickLook(url)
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
            loadPart(url: url, ext: ext, cleanPath: cleanPath, isReloadingSamePath: isReloadingSamePath)
            return
        }
        setPart(nil)
        guard let data = FileEditorPersistence.load(from: url), let contents = String(data: data, encoding: .utf8) else {
            showMessage("Unable to preview this file (binary or unsupported encoding).")
            return
        }

        display(contents, url: url, ext: ext, isReloadingSamePath: isReloadingSamePath)
    }

    private func display(_ contents: String, url: URL, ext: String, isReloadingSamePath: Bool) {
        // Part of a file is plain text or a table; a rendered page of it would be broken.
        let isRich = !isPartial && MarkdownPreviewView.isRichPreviewExtension(ext)
        let isCode = !isPartial && MarkdownPreviewView.isSupportedCodeFile(url)
        isTableFile = DelimitedTextParser.isDelimited(fileExtension: ext)
        if isRich || isCode || isTableFile {
            isMarkdownFile = true
            currentMarkdownRaw = contents
            savedRaw = contents
            modeButton.isHidden = false
            // Code files default to the syntax editor (keeps LSP/save/diff gutter as the primary
            // view); markdown/mermaid default to the rendered preview. Reset on every new path so
            // a mode left over from a previously viewed file in this same panel doesn't leak into
            // the next one — reloading the same path (file watcher, tab re-select) keeps whatever
            // mode the user is currently in.
            if !isReloadingSamePath {
                isMarkdownEditMode = isCode
            }
            if !isMarkdownEditMode {
                showMarkdownPreview(contents, url: url, resetScroll: !isReloadingSamePath)
            } else {
                showText(contents, url: url, fileExtension: ext, resetScroll: !isReloadingSamePath)
                updateModeButtonUI()
            }
            return
        }

        isMarkdownFile = false
        isMarkdownEditMode = false
        modeButton.isHidden = true
        markdownPreviewView.isHidden = true
        showText(contents, url: url, fileExtension: ext, resetScroll: !isReloadingSamePath)
    }

    // MARK: - Part of a large file

    /// Loads one end of a file over the preview limit; `Load more` doubles the window.
    private func loadPart(url: URL, ext: String, cleanPath: String, isReloadingSamePath: Bool, keepEnd: Bool = false) {
        let window = partialWindow
        let edge = PartialFileReader.edge(forExtension: ext)
        Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try PartialFileReader.read(url, edge: edge, maxBytes: window) }
            }.value
            guard let self, self.pathLabel.toolTip == cleanPath, self.partialWindow == window else { return }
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
                self.display(part.text, url: url, ext: ext, isReloadingSamePath: isReloadingSamePath)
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
        guard let path = pathLabel.toolTip else { return }
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).resolvingSymlinksInPath()
        loadPart(url: url, ext: url.pathExtension.lowercased(), cleanPath: path, isReloadingSamePath: true, keepEnd: true)
    }

    // MARK: - Setup

    private func setupHeader() {
        header.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(header)

        backButton.translatesAutoresizingMaskIntoConstraints = false
        backButton.target = self
        backButton.action = #selector(backTapped)
        header.addSubview(backButton)

        pathLabel.translatesAutoresizingMaskIntoConstraints = false
        pathLabel.font = KouenDesign.Typography.sidebarLabel
        pathLabel.textColor = KouenDesign.chrome.textPrimary
        pathLabel.lineBreakMode = .byTruncatingMiddle
        header.addSubview(pathLabel)

        modeButton.translatesAutoresizingMaskIntoConstraints = false
        modeButton.target = self
        modeButton.action = #selector(toggleMarkdownMode)
        modeButton.isHidden = true
        header.addSubview(modeButton)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: view.topAnchor),
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 36),

            backButton.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: KouenDesign.Spacing.sm),
            backButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            modeButton.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -KouenDesign.Spacing.sm),
            modeButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            pathLabel.leadingAnchor.constraint(equalTo: backButton.trailingAnchor, constant: KouenDesign.Spacing.xs),
            pathLabel.trailingAnchor.constraint(equalTo: modeButton.leadingAnchor, constant: -KouenDesign.Spacing.xs),
            pathLabel.centerYAnchor.constraint(equalTo: header.centerYAnchor),
        ])
    }

    private func setupPreviewViews() {
        syntaxView.translatesAutoresizingMaskIntoConstraints = false
        syntaxView.onSave = { [weak self] text in
            guard let path = self?.pathLabel.toolTip, !path.isEmpty else { return false }
            let expanded = (path as NSString).expandingTildeInPath
            let name = (path as NSString).lastPathComponent
            guard FileEditorPersistence.save(text, to: expanded) else {
                DisplayMessage.show("Failed to save \(name)")
                return false
            }
            self?.currentMarkdownRaw = text
            self?.savedRaw = text
            self?.markdownPreviewView.update(markdown: text)
            DisplayMessage.show("Saved \(name)")
            return true
        }
        // LSP hooks
        syntaxView.onHover = { [weak self] position in await self?.lspSession.hover(position: position) }
        syntaxView.onDefinition = { [weak self] position in await self?.lspSession.definition(position: position) }
        syntaxView.onNavigateToDefinition = { [weak self] target in
            self?.load(path: target.url.path)
        }
        view.addSubview(syntaxView)

        markdownPreviewView.translatesAutoresizingMaskIntoConstraints = false
        markdownPreviewView.isHidden = true
        markdownPreviewView.onOpenFile = { [weak self] path in
            self?.load(path: path)
        }
        view.addSubview(markdownPreviewView)

        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.isHidden = true
        tableView.onFind = { [weak self] in
            self?.toggleMarkdownMode()
            self?.syntaxView.showFindBar()
        }
        markdownPreviewView.onFind = tableView.onFind
        view.addSubview(tableView)

        banner.onLoadMore = { [weak self] in self?.loadMore() }
        view.addSubview(banner)

        // LSP diagnostics
        lspSession.onDiagnostics = { [weak self] diagnostics in
            self?.syntaxView.setDiagnostics(diagnostics)
        }

        var constraints = [
            syntaxView.topAnchor.constraint(equalTo: header.bottomAnchor),
            syntaxView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            syntaxView.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            markdownPreviewView.topAnchor.constraint(equalTo: header.bottomAnchor),
            markdownPreviewView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            markdownPreviewView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            markdownPreviewView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            tableView.topAnchor.constraint(equalTo: header.bottomAnchor),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            banner.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            banner.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            banner.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ]
        contentBottoms = [syntaxView, tableView].map { $0.bottomAnchor.constraint(equalTo: view.bottomAnchor) }
        NSLayoutConstraint.activate(constraints + contentBottoms)
    }

    private func setupMessageLabel() {
        messageLabel.translatesAutoresizingMaskIntoConstraints = false
        messageLabel.font = KouenDesign.Typography.sidebarLabel
        messageLabel.textColor = KouenDesign.chrome.textTertiary
        messageLabel.alignment = .center
        messageLabel.isHidden = true
        view.addSubview(messageLabel)

        NSLayoutConstraint.activate([
            messageLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            messageLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            messageLabel.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: KouenDesign.Spacing.lg),
            messageLabel.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -KouenDesign.Spacing.lg),
        ])
    }

    // MARK: - Display state

    private func showMarkdownPreview(_ text: String, url: URL, resetScroll: Bool) {
        lspSession.close()
        messageLabel.isHidden = true
        syntaxView.isHidden = true
        hideQuickLook()
        markdownPreviewView.isHidden = isTableFile
        tableView.isHidden = !isTableFile
        modeButton.isHidden = false
        updateModeButtonUI()

        if isTableFile {
            tableView.load(text: text, fileExtension: url.pathExtension, resetScroll: resetScroll)
            focusIfOpened { tableView.focus() }
            return
        }
        if resetScroll {
            markdownPreviewView.load(markdown: text, fileURL: url)
        } else {
            markdownPreviewView.update(markdown: text)
        }
        focusIfOpened { view.window?.makeFirstResponder(markdownPreviewView) }
    }

    @objc func toggleMarkdownMode() {
        guard isMarkdownFile else { return }
        isMarkdownEditMode.toggle()
        updateModeButtonUI()

        guard let path = pathLabel.toolTip, !path.isEmpty else { return }
        let expanded = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).resolvingSymlinksInPath()
        let ext = url.pathExtension.lowercased()

        if isMarkdownEditMode {
            markdownPreviewView.isHidden = true
            showText(currentMarkdownRaw, url: url, fileExtension: ext, resetScroll: false)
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
                return
            }
            markdownPreviewView.isHidden = false
            markdownPreviewView.update(markdown: text)
            view.window?.makeFirstResponder(markdownPreviewView)
        }
    }

    private func updateModeButtonUI() {
        let path = pathLabel.toolTip ?? ""
        let typeName = Self.previewTypeName(forPath: path)
        if isMarkdownEditMode {
            modeButton.setSymbol("eye", accessibilityDescription: "Preview \(typeName) (⌘E)", pointSize: 11, weight: .medium)
            modeButton.toolTip = "Preview \(typeName) (⌘E)"
        } else {
            modeButton.setSymbol("pencil", accessibilityDescription: "Edit / View Source (⌘E)", pointSize: 11, weight: .medium)
            modeButton.toolTip = "Edit / View Source (⌘E)"
        }
    }

    private func showText(_ text: String, url: URL, fileExtension ext: String, resetScroll: Bool) {
        messageLabel.isHidden = true
        hideQuickLook()
        markdownPreviewView.isHidden = true
        tableView.isHidden = true
        syntaxView.isHidden = false
        syntaxView.load(text: text, fileExtension: ext, resetScroll: resetScroll)
        // Line numbers of a part do not match the file, so no diff marks and no language server.
        guard !isPartial else {
            lspSession.close()
            focusIfOpened { syntaxView.focus() }
            return
        }
        if ["diff", "patch"].contains(ext) {
            let diffLines = GitDiffGutter.contentLines(text)
            syntaxView.setDiffLines(diffLines)
            if resetScroll, let firstChangedLine = diffLines.keys.min() {
                syntaxView.navigateTo(line: firstChangedLine, column: 1)
            }
        } else {
            let path = url.path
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
        lspSession.open(url: url, text: text, fileExtension: ext)
        focusIfOpened { syntaxView.focus() }
    }

    private func showQuickLook(_ url: URL) {
        lspSession.close()
        guard let quickLookView = quickLookView ?? makeQuickLookView() else {
            showMessage("Unable to start Quick Look preview.")
            return
        }
        modeButton.isHidden = true
        markdownPreviewView.isHidden = true
        tableView.isHidden = true
        messageLabel.isHidden = true
        syntaxView.isHidden = true
        if quickLookView.previewItem?.previewItemURL == url {
            quickLookView.refreshPreviewItem()
        } else {
            quickLookView.previewItem = url as NSURL
        }
        quickLookView.isHidden = false
    }

    private func makeQuickLookView() -> QLPreviewView? {
        guard let preview = QLPreviewView(frame: .zero, style: .normal) else { return nil }
        preview.translatesAutoresizingMaskIntoConstraints = false
        preview.autostarts = true
        view.addSubview(preview)
        NSLayoutConstraint.activate([
            preview.topAnchor.constraint(equalTo: header.bottomAnchor),
            preview.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            preview.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            preview.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        quickLookView = preview
        return preview
    }

    /// QLPreviewView holds a QuickLook XPC session until `close()`.
    private func hideQuickLook() {
        quickLookView?.close()
        quickLookView?.removeFromSuperview()
        quickLookView = nil
    }

    private func showMessage(_ message: String) {
        lspSession.close()
        modeButton.isHidden = true
        markdownPreviewView.isHidden = true
        tableView.isHidden = true
        syntaxView.isHidden = true
        hideQuickLook()
        messageLabel.isHidden = false
        messageLabel.stringValue = message
    }

    /// Only the syntax editor is ever actually editable (markdown/rich preview is a
    /// read-only WKWebView render), and only while it's the visible mode.
    /// Edits made in text mode stay unsaved while the preview or table shows.
    var isDirty: Bool {
        if !markdownPreviewView.isHidden || isShowingTable { return currentMarkdownRaw != savedRaw }
        return isShowingSyntaxView && syntaxView.isDirty
    }

    @objc private func backTapped() {
        guard isDirty, let path = pathLabel.toolTip, !path.isEmpty else {
            onBack?()
            return
        }
        // Save/Discard only resolve the dirty state here — they never navigate back
        // themselves, same reasoning as FilePreviewCoordinator.resolveDirtyBeforeClose:
        // leaving unrelated open work untouched matters more than this one click doing two
        // things at once. Tap back again, now dialog-free, once it's clean.
        let alert = NSAlert()
        alert.messageText = "Save changes to \"\((path as NSString).lastPathComponent)\"?"
        alert.informativeText = "This preview has unsaved changes. Save or Discard to resolve them, then go back again."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Discard")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            syntaxView.saveNow()
        case .alertSecondButtonReturn:
            if isShowingSyntaxView {
                syntaxView.discardChanges()
            } else {
                reload(path: path)
            }
        default:
            break
        }
    }

    @objc func copy(_ sender: Any?) {
        if isShowingTable {
            tableView.copy(sender)
        } else if isMarkdownFile && !isMarkdownEditMode {
            markdownPreviewView.copy(sender)
        } else {
            syntaxView.copy(sender)
        }
    }

    override func keyDown(with event: NSEvent) {
        let cmd = event.modifierFlags.contains(.command)
        let shift = event.modifierFlags.contains(.shift)
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if cmd && (key == "e" || (shift && key == "v")) && isMarkdownFile {
            toggleMarkdownMode()
            return
        }

        if event.keyCode == 53 {
            onBack?()
            return
        }
        super.keyDown(with: event)
    }

    override var acceptsFirstResponder: Bool { true }

    static func previewTypeName(forPath path: String) -> String {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        let ext = url.pathExtension.lowercased()
        if ["mermaid", "mmd"].contains(ext) { return "Mermaid" }
        if DelimitedTextParser.isDelimited(fileExtension: ext) { return "Table" }
        if let lang = MarkdownPreviewView.language(forFile: url) { return lang.capitalized }
        return "Markdown"
    }

    private static let quickLookExtensions: Set<String> = loadQuickLookExtensions()

    private static func loadQuickLookExtensions() -> Set<String> {
        let file = KouenPaths.applicationSupport.appendingPathComponent("quicklook-extensions.json")
        if let data = FileEditorPersistence.load(from: file),
           let list = try? JSONDecoder().decode([String].self, from: data),
           !list.isEmpty { return Set(list) }
        return []
    }
}
