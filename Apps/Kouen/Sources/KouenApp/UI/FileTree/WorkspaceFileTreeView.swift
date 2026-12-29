// ponytail: intentionally AppKit — SwiftUI List(children:) cannot reorder hierarchical nodes (macOS 26 limitation); NSDraggingItem preview customisation also requires AppKit.
import AppKit
import Observation
import SwiftUI
import KouenCore
import KouenTerminalKit

/// Mutable context observed by `FileTreeSwiftUIView`.
/// Mutating this is safe during a layout pass because SwiftUI will re-render
/// on the next cycle rather than replacing the hosting view's root struct.
@Observable
@MainActor
final class FileTreeContext {
    var rootPath: String
    var sessionID: SessionID?
    /// Path to reveal and scroll to; accompanied by revealEpoch so repeated reveals always fire.
    var pendingRevealPath: String?
    var revealEpoch: Int = 0
    /// Set to scroll-and-highlight a file path in the tree; cleared after the scroll fires.
    var revealPath: String?
    /// A root the user chose (header menu, or cmd+click into another project). While set, the
    /// session's cwd-follow (`updateRoot`) leaves the tree alone; a session switch clears it.
    var pinnedRoot: String?
    /// The session's own root, kept while pinned so the menu can go back to it.
    var projectRoot: String
    var onPickRoot: ((String?) -> Void)?

    init(rootPath: String, sessionID: SessionID?) {
        self.rootPath = rootPath
        self.projectRoot = rootPath
        self.sessionID = sessionID
    }
}

/// NSView wrapper that hosts `FileTreeSwiftUIView` inside the sidebar.
///
/// **Session-aware refresh (F1-A):** `updateRoot(path:sessionID:)` forces a
/// reload whenever the *session* changes, even if the directory path is the
/// same. This matters when two sessions share a repository root but are on
/// different git branches — the file tree must reflect the active session's
/// branch, not just the path.
@MainActor
final class WorkspaceFileTreeView: NSView {
    private let watcher = FileTreeWatcher()
    private let context: FileTreeContext
    private var hostingView: NSHostingView<FileTreeSwiftUIView>!
    private let scrollbar = TerminalScrollbarView()
    private var scrollbarTopConstraint: NSLayoutConstraint?
    private weak var observedScrollView: NSScrollView?
    let keyboard = FileTreeKeyboardNavigator()

    var onFilePreview: ((FileNode) -> Void)?
    var onOpenMatch: ((PaletteGrepMatch) -> Void)?

    init(rootPath: String? = nil) {
        let initialPath = rootPath
            ?? SessionCoordinator.shared.snapshot.activeWorkspace?.activeTab?.cwd
            ?? NSHomeDirectory()
        let initialSessionID = SessionCoordinator.shared.snapshot.activeWorkspace?.activeSessionID
        self.context = FileTreeContext(rootPath: initialPath, sessionID: initialSessionID)
        super.init(frame: .zero)
        context.onPickRoot = { [weak self] in self?.pin($0) }
        self.hostingView = NSHostingView(rootView: FileTreeSwiftUIView(
            context: context,
            watcher: watcher,
            keyboard: keyboard.state,
            onPreview: { [weak self] node in self?.onFilePreview?(node) },
            onOpenMatch: { [weak self] match in self?.onOpenMatch?(match) }
        ))
        keyboard.onOpenFile = { [weak self] path in
            guard let self else { return }
            let url = URL(fileURLWithPath: path)
            let node = FileNode(id: path, name: url.lastPathComponent, path: path,
                                isDirectory: url.hasDirectoryPath)
            
            let coordinator = SessionCoordinator.shared
            let action = coordinator.settings.fileClickAction
            if action == "terminalOnly" {
                guard let command = FileTreeShellCommand.openCommand(action: "open", path: path) else {
                    DisplayMessage.show(FileTreeShellCommand.refusedMessage(for: path))
                    return
                }
                coordinator.splitActivePane(direction: .horizontal)
                guard let surfaceID = coordinator.activeSurfaceID else { return }
                coordinator.requestDaemon(.sendData(surfaceID: surfaceID.uuidString, data: Data(command.utf8), origin: .human))
            } else if action == "vi" || action == "cat" {
                guard let cmd = FileTreeShellCommand.openCommand(action: action, path: path) else {
                    DisplayMessage.show(FileTreeShellCommand.refusedMessage(for: path))
                    return
                }
                guard let surfaceID = coordinator.activeSurfaceID else { return }
                coordinator.requestDaemon(.sendData(surfaceID: surfaceID.uuidString, data: Data(cmd.utf8), origin: .human))
            } else {
                self.onFilePreview?(node)
            }
        }
        keyboard.onPreviewFile = { [weak self] path in
            guard let self else { return }
            let url = URL(fileURLWithPath: path)
            let node = FileNode(id: path, name: url.lastPathComponent, path: path,
                                isDirectory: url.hasDirectoryPath)
            self.onFilePreview?(node)
        }
        keyboard.onToggleExpand = { token in
            if token.hasSuffix("__expand") {
                let path = String(token.dropLast("__expand".count))
                NotificationCenter.default.post(name: .fileTreeToggleExpand, object: nil,
                    userInfo: ["path": path, "action": "expand"])
            } else if token.hasSuffix("__collapse") {
                let path = String(token.dropLast("__collapse".count))
                NotificationCenter.default.post(name: .fileTreeToggleExpand, object: nil,
                    userInfo: ["path": path, "action": "collapse"])
            }
        }
        setup()
        registerForDraggedTypes([.fileURL, NSPasteboard.PasteboardType("NSFilenamesPboardType")])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        if keyboard.handle(event) { return }
        super.keyDown(with: event)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        externalFileDropOperation(for: sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        externalFileDropOperation(for: sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = KouenTerminalSurfaceView.droppedFileURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { return false }
        var copiedAny = false
        for url in urls {
            let dest = Self.uniqueDestination(base: context.rootPath, name: url.lastPathComponent)
            do {
                try FileTreePersistence.copyItem(at: url, to: URL(fileURLWithPath: dest))
                copiedAny = true
            } catch {
                NSSound.beep()
            }
        }
        if copiedAny {
            NotificationCenter.default.post(name: .fileTreeDidChange, object: nil)
        }
        return copiedAny
    }

    /// Rows in `FileTreeSwiftUIView` are drag *sources* only (`.onDrag`, to export to
    /// Finder/other apps) — there's no in-tree drop target, so any drag landing here is
    /// necessarily external (e.g. Finder).
    private func externalFileDropOperation(for sender: NSDraggingInfo) -> NSDragOperation {
        guard !sender.draggingSourceOperationMask.isEmpty else { return [] }
        return KouenTerminalSurfaceView.droppedFileURLs(from: sender.draggingPasteboard).isEmpty ? [] : .copy
    }

    /// Appends " 2", " 3", ... before the extension until `name` doesn't already exist
    /// under `base` — same collision-avoidance the tree's own New File/Folder use.
    private static func uniqueDestination(base: String, name: String) -> String {
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        let suffix = ext.isEmpty ? "" : ".\(ext)"
        var path = (base as NSString).appendingPathComponent(name)
        var i = 2
        while FileManager.default.fileExists(atPath: path) {
            path = (base as NSString).appendingPathComponent("\(stem) \(i)\(suffix)")
            i += 1
        }
        return path
    }

    /// If `path` is outside the currently shown tree root, pins the tree on `path`'s enclosing
    /// git repository (or directory if not in git).
    func pinOutsideIfNeeded(path: String) {
        let cleanPath = (path.count > 1 && path.hasSuffix("/")) ? String(path.dropLast()) : path
        var isDir: ObjCBool = false
        let dir = FileManager.default.fileExists(atPath: cleanPath, isDirectory: &isDir) && isDir.boolValue
            ? cleanPath : (cleanPath as NSString).deletingLastPathComponent
        let targetRepo = WorktreeManager().repoRoot(for: dir)
        let rootPrefix = context.rootPath.hasSuffix("/") ? context.rootPath : context.rootPath + "/"
        if let targetRepo {
            if targetRepo != context.rootPath {
                pin(targetRepo)
            }
        } else if !cleanPath.hasPrefix(rootPrefix) && cleanPath != context.rootPath {
            pin(dir)
        }
    }

    /// Expands all ancestor directories of `path`, highlights it in the keyboard navigator,
    /// and reveals it in the SwiftUI tree.
    func revealFileInTree(path: String, pinOutside: Bool = false) {
        let cleanPath = (path.count > 1 && path.hasSuffix("/")) ? String(path.dropLast()) : path
        if pinOutside {
            pinOutsideIfNeeded(path: cleanPath)
        }
        keyboard.state.focusedPath = cleanPath
        context.pendingRevealPath = cleanPath
        context.revealEpoch &+= 1
    }

    /// Show `root` instead of the session's project until unpinned or the session changes.
    /// `nil` goes back to the session's project.
    func pin(_ root: String?) {
        context.pinnedRoot = root
        context.rootPath = root ?? context.projectRoot
    }

    var isPinned: Bool { context.pinnedRoot != nil }
    var shownRoot: String { context.rootPath }
    var pendingRevealPath: String? { context.pendingRevealPath }

    func updateRoot(path: String, sessionID: SessionID?) {
        if sessionID != context.sessionID { context.pinnedRoot = nil }
        context.projectRoot = path
        if context.pinnedRoot != nil { return }
        guard path != context.rootPath || sessionID != context.sessionID else { return }
        // Mutate the shared context instead of replacing hostingView.rootView.
        // Replacing rootView mid-layout-pass can leave AttributeGraph holding
        // stale @Observable references, causing a UAF crash in swift_getObjectType.
        context.rootPath = path
        context.sessionID = sessionID
    }

    private func setup() {
        attachHostingView()
    }

    /// Adds the hosting view and pins it to the edges. Idempotent: safe to call
    /// again after `viewWillMove(toWindow: nil)` detached it (see `didMoveToWindow`).
    private func attachHostingView() {
        guard hostingView.superview == nil else { return }
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hostingView)
        addSubview(scrollbar)

        let initialTop = scrollbar.topAnchor.constraint(equalTo: topAnchor)
        scrollbarTopConstraint = initialTop

        NSLayoutConstraint.activate([
            hostingView.topAnchor.constraint(equalTo: topAnchor),
            hostingView.leadingAnchor.constraint(equalTo: leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: trailingAnchor),
            hostingView.bottomAnchor.constraint(equalTo: bottomAnchor),

            scrollbar.trailingAnchor.constraint(equalTo: trailingAnchor),
            initialTop,
            scrollbar.bottomAnchor.constraint(equalTo: bottomAnchor),
            scrollbar.widthAnchor.constraint(equalToConstant: TerminalScrollbarView.stripWidth),
        ])
        scrollbar.applyColor(KouenChrome.current.textSecondary)
        scrollbar.onScrollToProgress = { [weak self] progress in
            guard let self, let scroll = self.findScrollView(), let doc = scroll.documentView else { return }
            let maxScroll = max(0, doc.frame.height - scroll.contentView.bounds.height)
            guard maxScroll > 0 else { return }
            let targetY = progress * maxScroll
            scroll.contentView.scroll(to: NSPoint(x: 0, y: targetY))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        setupScrollObservationIfNeeded()
    }

    override func layout() {
        super.layout()
        setupScrollObservationIfNeeded()
        fileTreeBoundsDidChange()
    }

    private func setupScrollObservationIfNeeded() {
        guard let scroll = findScrollView() else { return }
        scroll.clipsToBounds = true
        scroll.contentView.clipsToBounds = true
        scroll.wantsLayer = true
        scroll.layer?.masksToBounds = true
        scroll.contentView.wantsLayer = true
        scroll.contentView.layer?.masksToBounds = true
        if let parentHost = scroll.superview {
            parentHost.wantsLayer = true
            parentHost.layer?.masksToBounds = true
        }

        // Align the custom scrollbar overlay directly with the list scroll view,
        // so it never overlaps the header (picker / filter row).
        if scrollbarTopConstraint?.secondItem !== scroll {
            scrollbarTopConstraint?.isActive = false
            let newTop = scrollbar.topAnchor.constraint(equalTo: scroll.topAnchor)
            scrollbarTopConstraint = newTop
            newTop.isActive = true
        }

        if scroll !== observedScrollView {
            observedScrollView = scroll
            scroll.postsBoundsChangedNotifications = true
            NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(fileTreeBoundsDidChange),
                name: NSView.boundsDidChangeNotification,
                object: scroll.contentView
            )
            if let doc = scroll.documentView {
                doc.postsFrameChangedNotifications = true
                NotificationCenter.default.removeObserver(self, name: NSView.frameDidChangeNotification, object: nil)
                NotificationCenter.default.addObserver(
                    self,
                    selector: #selector(fileTreeBoundsDidChange),
                    name: NSView.frameDidChangeNotification,
                    object: doc
                )
            }
        }
        scroll.verticalScroller?.isHidden = true
    }

    @objc private func fileTreeBoundsDidChange() {
        guard let scroll = observedScrollView ?? findScrollView(),
              let doc = scroll.documentView else { return }
        let totalHeight = doc.frame.height
        let visibleHeight = scroll.contentView.bounds.height
        let scrollY = scroll.contentView.bounds.origin.y
        scrollbar.show(
            topLine: Int(max(0, scrollY)),
            totalLines: Int(totalHeight),
            visibleRows: Int(visibleHeight)
        )
    }

    private func findScrollView() -> NSScrollView? {
        func search(_ v: NSView) -> NSScrollView? {
            if let s = v as? NSScrollView { return s }
            for sub in v.subviews {
                if let s = search(sub) { return s }
            }
            return nil
        }
        return search(hostingView)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            NotificationCenter.default.removeObserver(self)
            observedScrollView = nil
            // Detach the hosting view so SwiftUI stops re-evaluating the body
            // after the backing context is freed (zombie @Observable access → crash).
            // Also cancel pending layout to prevent a queued re-render race.
            hostingView?.needsLayout = false
            hostingView?.needsDisplay = false
            hostingView?.removeFromSuperview()
            scrollbar.removeFromSuperview()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Re-attach after returning to a window: `viewWillMove(toWindow: nil)`
        // removes the hosting view on detach, but the view can come back alive
        // (e.g. sidebar position swap removes/re-adds the container). Without this
        // the file tree stays permanently blank.
        if window != nil {
            attachHostingView()
            setupScrollObservationIfNeeded()
        }
    }
}
