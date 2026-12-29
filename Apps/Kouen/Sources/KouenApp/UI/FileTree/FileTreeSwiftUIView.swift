import AppKit
import Observation
import SwiftUI
import KouenCore
import KouenGit

@Observable
@MainActor
final class FileTreeNode: Identifiable {
    let id: String
    let node: FileNode
    var children: [FileTreeNode]?
    var isExpanded: Bool = false
    var isLoadingChildren: Bool = false

    init(node: FileNode) {
        self.id = node.id
        self.node = node
        self.children = node.isDirectory ? [] : nil
    }

    static func handleExpansionChange(
        expanded: Bool,
        onTreeStructureChange: () -> Void,
        loadChildren: () -> Void
    ) {
        onTreeStructureChange()
        if expanded {
            loadChildren()
        }
    }

    static func applyLoadedChildren(
        to node: FileTreeNode,
        childNodes: [FileNode],
        onTreeStructureChange: () -> Void
    ) {
        guard node.children?.isEmpty == true else { return }
        node.children = childNodes.map { FileTreeNode(node: $0) }
        onTreeStructureChange()
    }

    static func applyReconciledChildren(
        to node: FileTreeNode,
        fresh: [FileNode],
        onTreeStructureChange: () -> Void
    ) {
        let existingByID = Dictionary(uniqueKeysWithValues: (node.children ?? []).map { ($0.id, $0) })
        node.children = fresh.map { existingByID[$0.id] ?? FileTreeNode(node: $0) }
        onTreeStructureChange()
    }

    /// Reconciles already-loaded subfolders (expanded or previously loaded and collapsed)
    /// when `scanOptions` changes, preserving existing `FileTreeNode` identity (RL-040).
    @discardableResult
    static func reconcileLoadedSubtrees(
        in nodes: [FileTreeNode],
        expand: (FileNode, [String: GitStatusType], FileTreeScanOptions) async throws -> [FileNode],
        gitStatus: [String: GitStatusType],
        options: FileTreeScanOptions
    ) async -> [FileTreeNode] {
        var retired: [FileTreeNode] = []
        for node in nodes where node.node.isDirectory {
            guard !Task.isCancelled else { return retired }
            let hasLoadedChildren = node.children?.isEmpty == false
            guard node.isExpanded || hasLoadedChildren else { continue }
            guard let fresh = try? await expand(node.node, gitStatus, options) else { continue }
            let existingChildren = node.children ?? []
            let existingByID = Dictionary(existingChildren.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let nextChildren = fresh.map { existingByID[$0.id] ?? FileTreeNode(node: $0) }
            retired.append(contentsOf: existingChildren.filter { existing in
                !nextChildren.contains { $0 === existing }
            })
            node.children = nextChildren
            let nestedRetired = await reconcileLoadedSubtrees(
                in: nextChildren,
                expand: expand,
                gitStatus: gitStatus,
                options: options
            )
            retired.append(contentsOf: nestedRetired)
        }
        return retired
    }

    static func buildSearchTree(
        from rawNodes: [FileNode],
        rootPath: String,
        gitStatus: [String: GitStatusType]
    ) -> [FileTreeNode] {
        let standardizedRoot = URL(fileURLWithPath: rootPath).standardizedFileURL.path
        
        var allPaths = Set<String>()
        var parentPaths = Set<String>()
        
        let lowercasedRoot = standardizedRoot.lowercased()
        for node in rawNodes {
            var currentPath = node.path
            while currentPath.lowercased().hasPrefix(lowercasedRoot) && currentPath.count > standardizedRoot.count {
                allPaths.insert(currentPath)
                let parentPath = (currentPath as NSString).deletingLastPathComponent
                if parentPath == currentPath || parentPath.isEmpty {
                    break
                }
                parentPaths.insert(parentPath.lowercased())
                currentPath = parentPath
            }
        }
        
        var treeNodes: [String: FileTreeNode] = [:]
        let rawNodesByPath = Dictionary(rawNodes.map { ($0.path.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        
        // First, create FileTreeNode for every path
        for path in allPaths {
            let fileNode: FileNode
            let lowercasedPath = path.lowercased()
            if let matched = rawNodesByPath[lowercasedPath] {
                fileNode = matched
            } else {
                let name = (path as NSString).lastPathComponent
                let prefix = standardizedRoot.hasSuffix("/") ? standardizedRoot : standardizedRoot + "/"
                let rel = path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
                fileNode = FileNode(
                    id: path,
                    name: name,
                    path: path,
                    isDirectory: true,
                    children: nil,
                    gitStatus: gitStatus[rel] ?? .unmodified
                )
            }
            
            let treeNode = FileTreeNode(node: fileNode)
            if parentPaths.contains(lowercasedPath) {
                treeNode.isExpanded = true
            }
            
            treeNodes[lowercasedPath] = treeNode
        }
        
        // Link children to parents
        for treeNode in treeNodes.values {
            let path = treeNode.node.path
            let parentPath = (path as NSString).deletingLastPathComponent
            if let parentNode = treeNodes[parentPath.lowercased()] {
                if parentNode.children == nil {
                    parentNode.children = []
                }
                parentNode.children?.append(treeNode)
            }
        }
        
        // Sort children
        func sortNodes(_ nodes: [FileTreeNode]) -> [FileTreeNode] {
            nodes.sorted { lhs, rhs in
                if lhs.node.isDirectory != rhs.node.isDirectory {
                    return lhs.node.isDirectory && !rhs.node.isDirectory
                }
                return lhs.node.name.localizedStandardCompare(rhs.node.name) == .orderedAscending
            }
        }
        
        for node in treeNodes.values {
            if let children = node.children {
                node.children = sortNodes(children)
            }
        }
        
        // Root level nodes are those whose parent is standardizedRoot
        let rootLevel = treeNodes.values.filter {
            let parentPath = ($0.node.path as NSString).deletingLastPathComponent
            return parentPath.lowercased() == lowercasedRoot
        }
        
        return sortNodes(Array(rootLevel))
    }
}

/// SwiftUI view for the file-explorer sidebar panel.
///
/// **Git status integration (F1-B/E/F):**
/// - `.task(id:)` uses a combined `sessionID + rootPath` key so it re-runs
///   whenever *either* the directory or the active session changes.
/// - `loadRoot()` runs filesystem scan and `git status` concurrently, then
///   merges the status map into each `FileNode.gitStatus`.
/// - `NodeRow` renders a coloured letter badge and optional strikethrough per
///   status.
///
/// **Live FSEvents watcher (F1-G):**
/// - A second `.task(id:)` with the same key starts the watcher alongside
///   `loadRoot()` and cancels it automatically when the view disappears or the
///   key changes (session/path switch). The watcher fires `loadRoot()` on the
///   main actor after a 500 ms debounce.
@MainActor
struct FileTreeSwiftUIView: View {
    @Bindable var context: FileTreeContext
    let watcher: FileTreeWatcher
    /// Keyboard navigation state — written by AppKit, read here for highlight + scroll.
    let keyboard: FileTreeKeyboardState
    let onPreview: (FileNode) -> Void
    var onOpenMatch: (PaletteGrepMatch) -> Void = { _ in }

    private var rootPath: String { context.rootPath }
    private var sessionID: SessionID? { context.sessionID }
    @State private var rootNodes: [FileTreeNode] = []
    @State private var searchResultNodes: [FileTreeNode] = []
    /// Nil while searching.
    @State private var textMatches: [PaletteGrepMatch]?
    @State private var gitBranch: String?
    @State private var pastedImageNodes: [FileTreeNode] = []
    @State private var isPastedImagesExpanded: Bool = false
    /// RL-040: Hold old nodes for one render cycle so SwiftUI closures that captured
    /// them don't dereference freed @Observable objects mid-body evaluation.
    @State private var retiredNodes: [FileTreeNode] = []
    /// Kept alive across expands so child nodes inherit the same status map.
    @State private var currentGitStatus: [String: GitStatusType] = [:]
    @State private var lastLoadedScanOptions: FileTreeScanOptions?
    /// Coalesces bursts of `scheduleLoadRoot()` calls (e.g. rapid `.fileTreeDidChange`
    /// notifications) into a single `loadRoot()` — see its doc comment.
    @State private var pendingLoadTask: Task<Void, Never>?
    /// Cancels previous in-flight ancestor expansion when a new reveal arrives.
    @State private var pendingRevealTask: Task<Void, Never>?
    @AppStorage("KouenFileTreeShowsHiddenFiles") private var showsHiddenFiles = false
    @AppStorage("KouenFileTreeShowsHiddenFolders") private var showsHiddenFolders = false

    private var scanOptions: FileTreeScanOptions {
        FileTreeScanOptions(showsHiddenFiles: showsHiddenFiles, showsHiddenFolders: showsHiddenFolders)
    }

    private var taskID: String {
        "\(sessionID?.uuidString ?? "nil")|\(rootPath)|\(showsHiddenFiles)|\(showsHiddenFolders)"
    }

    @State private var searchText: String = ""

    private var trimmedSearchText: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredNodes: [FileTreeNode] {
        trimmedSearchText.isEmpty ? rootNodes : searchResultNodes
    }

    /// Which folder the tree shows: the session's project, a Settings › File search folder, a
    /// recent project, or any folder. Picking one pins it until "back to project" or a session switch.
    private var rootPicker: some View {
        HStack(spacing: 4) {
            Menu {
                rootMenuItems
            } label: {
                Label((context.rootPath as NSString).lastPathComponent,
                      systemImage: context.pinnedRoot == nil ? "folder" : "pin.fill")
                    .font(.system(size: 11))
                    .lineLimit(1)
            }
            .menuStyle(.borderlessButton)
            .help(context.rootPath)
            Spacer(minLength: 0)
            if context.pinnedRoot != nil {
                Button { context.onPickRoot?(nil) } label: {
                    Image(systemName: "arrow.uturn.backward").font(.system(size: 10))
                }
                .buttonStyle(.plain)
                .help("Back to this session's project")
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, 4)
    }

    @ViewBuilder
    private var rootMenuItems: some View {
        let extra = SessionCoordinator.shared.settings.fileSearchRoots
        let recents = RecentProjectsStore.load()
        Button("Project: \((context.projectRoot as NSString).lastPathComponent)") { context.onPickRoot?(nil) }
            .disabled(context.pinnedRoot == nil)
        if !extra.isEmpty {
            Section("File search folders") {
                ForEach(extra, id: \.self) { root in Button(root) { context.onPickRoot?(root) } }
            }
        }
        let others = recents.filter { $0 != context.projectRoot && !extra.contains($0) }
        if !others.isEmpty {
            Section("Recent projects") {
                ForEach(others, id: \.self) { root in Button(root) { context.onPickRoot?(root) } }
            }
        }
        Divider()
        Button("Pasted Images Folder…") {
            context.onPickRoot?(KouenPaths.pastedImagesDirectory.path)
        }
        Button("Choose Folder…") {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            if panel.runModal() == .OK, let url = panel.url { context.onPickRoot?(url.path) }
        }
    }

    private var shownBranch: String? { gitBranch.flatMap { $0.isEmpty ? nil : $0 } }

    /// The side panel names the branch on top instead of the folder, which the session already
    /// says. The folder shows when it is another one than the session's, or has no branch.
    private var branchOnTop: String? {
        SidebarSessionRowMenu.sessionFirstAtLaunch && context.pinnedRoot == nil ? shownBranch : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                if let branchOnTop {
                    branchChip(branchOnTop)
                        .contextMenu { rootMenuItems }
                        .help(context.rootPath)
                        .padding(.horizontal, KouenDesign.Spacing.sm)
                        .padding(.top, KouenDesign.Spacing.xs)
                } else {
                    rootPicker
                }
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    TextField("Search files and text…", text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11))
                    if !searchText.isEmpty {
                        Button { searchText = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    hiddenToggle(
                        isOn: $showsHiddenFiles,
                        systemImage: "doc",
                        help: showsHiddenFiles ? "Hide hidden files" : "Show hidden files"
                    )
                    hiddenToggle(
                        isOn: $showsHiddenFolders,
                        systemImage: "folder",
                        help: showsHiddenFolders ? "Hide hidden folders" : "Show hidden folders"
                    )
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)

                Divider()
                    .overlay(Color(KouenDesign.chrome.border))
            }
            .background(Color(KouenDesign.chrome.sidebarBackground))

            ScrollViewReader { proxy in
                List {
                    if branchOnTop == nil, let shownBranch {
                        branchChip(shownBranch)
                    }
                    if !pastedImageNodes.isEmpty && trimmedSearchText.isEmpty {
                        pastedImagesSection
                    }
                    ForEach(filteredNodes) { node in
                        NodeRow(
                            node: node,
                            rootPath: rootPath,
                            watcher: watcher,
                            scanOptions: scanOptions,
                            gitStatus: currentGitStatus,
                            keyboard: keyboard,
                            onPreview: onPreview,
                            isSearching: !trimmedSearchText.isEmpty,
                            onTreeStructureChange: { updateVisiblePaths() }
                        )
                    }
                    if !trimmedSearchText.isEmpty, let textMatches, !textMatches.isEmpty {
                        FileTreeTextMatches(matches: textMatches, onOpen: onOpenMatch)
                    }
                    if let note = FileTreeTextSearch.note(
                        query: trimmedSearchText, root: rootPath, hasFiles: !searchResultNodes.isEmpty, matches: textMatches
                    ) {
                        FileTreeSearchNote(text: note)
                    }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                .scrollIndicators(.hidden)
                .onChange(of: filteredNodes.map(\.node.path)) { _, _ in
                    updateVisiblePaths()
                }
                .onAppear { updateVisiblePaths() }
                .onChange(of: context.revealEpoch) { _, _ in
                    guard let path = context.pendingRevealPath else { return }
                    pendingRevealTask?.cancel()
                    pendingRevealTask = Task {
                        await expandAncestorsAndReveal(targetPath: path, proxy: proxy)
                    }
                }
                .onChange(of: context.revealPath) { _, path in
                    guard let path else { return }
                    withAnimation(.easeInOut(duration: 0.25)) {
                        proxy.scrollTo(path, anchor: .center)
                    }
                    context.revealPath = nil
                }
            }
            .clipped()
        }
        .background(Color(KouenDesign.chrome.sidebarBackground))
        .onAppear { refreshGitBranch(); updateVisiblePaths(); refreshPastedImages() }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("KouenActiveTabGitBranchDidChange"))) { _ in
            refreshGitBranch()
            scheduleLoadRoot()
        }
        .onReceive(NotificationCenter.default.publisher(for: .fileTreeDidChange)) { _ in
            scheduleLoadRoot()
        }
        .onReceive(NotificationCenter.default.publisher(for: .pastedImagesDidChange)) { _ in
            isPastedImagesExpanded = true
            refreshPastedImages()
        }
        .onChange(of: isPastedImagesExpanded) { _, _ in
            updateVisiblePaths()
        }
        // React to both path and session changes — different sessions may be on
        // different branches sharing the same rootPath.
        .task(id: taskID) { await loadRoot() }
        .task(id: "\(taskID)|search|\(trimmedSearchText)") { await loadSearchResults(query: trimmedSearchText) }
        .task(id: "\(taskID)|text|\(trimmedSearchText)") {
            textMatches = nil
            if let found = await FileTreeTextSearch.matches(
                query: trimmedSearchText, root: rootPath, hidden: scanOptions
            ) { textMatches = found }
        }
        // FSEvents live watcher: per-task instance so an outgoing task's stopWatching()
        // can never cancel a newly-started session's watcher.
        .task(id: "\(taskID)|watcher") {
            let liveWatcher = FileTreeWatcher()
            await liveWatcher.startWatching(rootPath: rootPath) {
                // Coalesce rapid filesystem changes via debounced load and notify expanded subfolders.
                scheduleLoadRoot(notifySubfolders: true)
            }
            if Task.isCancelled {
                await liveWatcher.stopWatching()
                return
            }
            // Task is cancelled when view disappears or taskID changes.
            // Await cancellation so we stay alive while the view is visible.
            await withTaskCancellationHandler(operation: {
                // Sleep indefinitely; the watcher fires onChange callbacks independently.
                try? await Task.sleep(nanoseconds: .max)
            }, onCancel: {
                Task { await liveWatcher.stopWatching() }
            })
        }
    }

    private func branchChip(_ name: String) -> some View {
        HStack(spacing: KouenDesign.Spacing.xs) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.system(size: 10, weight: .medium))
            Text("Git · \(name)")
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Image(systemName: "chevron.down")
                .font(.system(size: 8, weight: .semibold))
        }
        .foregroundStyle(Color(KouenDesign.chrome.textSecondary))
        .padding(.horizontal, KouenDesign.Spacing.sm)
        .padding(.vertical, KouenDesign.Spacing.xs)
        .background(Color(KouenDesign.chrome.surfaceElevated))
        .clipShape(RoundedRectangle(cornerRadius: KouenDesign.Radius.badge, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: KouenDesign.Radius.badge, style: .continuous)
                .stroke(Color(KouenDesign.chrome.border), lineWidth: 1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture { showBranchSwitcher() }
        .listRowInsets(EdgeInsets(
            top: KouenDesign.Spacing.xs,
            leading: KouenDesign.horizontalInset,
            bottom: KouenDesign.Spacing.sm,
            trailing: KouenDesign.horizontalInset
        ))
        .listRowBackground(Color.clear)
    }

    private func hiddenToggle(isOn: SwiftUI.Binding<Bool>, systemImage: String, help: String) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isOn.wrappedValue ? Color.accentColor : Color.secondary)
                
                Image(systemName: isOn.wrappedValue ? "eye" : "eye.slash")
                    .font(.system(size: 6, weight: .bold))
                    .foregroundStyle(isOn.wrappedValue ? Color.accentColor : Color.secondary)
                    .padding(1)
                    .background(Color(KouenDesign.chrome.sidebarBackground))
                    .clipShape(Circle())
                    .offset(x: 3, y: 3)
            }
            .frame(width: 18, height: 18)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    private func showBranchSwitcher() {
        Task {
            let branches = await listBranches()
            let current = gitBranch ?? ""
            let menu = NSMenu()
            for branch in branches {
                let item = NSMenuItem(title: branch, action: #selector(BranchSwitchHelper.switchBranch(_:)), keyEquivalent: "")
                item.target = BranchSwitchHelper.shared
                item.representedObject = (rootPath, branch) as (String, String)
                if branch == current { item.state = .on }
                menu.addItem(item)
            }
            guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
            let mouseLocation = window.mouseLocationOutsideOfEventStream
            menu.popUp(positioning: nil, at: mouseLocation, in: window.contentView)
        }
    }

    private func runGitCommand(arguments: [String]) async -> String? {
        let path = rootPath
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return nil }
        return await Task.detached(priority: .userInitiated) {
            GitRunner.shared.executeOutput(arguments, in: path)
        }.value
    }

    private func listBranches() async -> [String] {
        guard let output = await runGitCommand(arguments: ["branch", "--format=%(refname:short)"]) else {
            return []
        }
        return output.components(separatedBy: "\n").filter { !$0.isEmpty }
    }

    /// Reads `.git/HEAD` directly instead of spawning `git rev-parse` on every root load.
    /// A detached HEAD shows no branch.
    private func getCurrentBranch() async -> String? {
        let path = rootPath
        return await Task.detached(priority: .utility) { SessionCoordinator.readGitHead(at: path) }.value
    }

    private func refreshGitBranch() {
        Task {
            let branch = await getCurrentBranch()
            if gitBranch != branch {
                gitBranch = branch
            }
        }
    }

    /// Build a flat ordered list of visible node paths for keyboard navigation.
    private func updateVisiblePaths() {
        var paths: [String] = []
        if isPastedImagesExpanded && trimmedSearchText.isEmpty {
            for n in pastedImageNodes {
                paths.append(n.node.path)
            }
        }
        func collect(_ nodes: [FileTreeNode]) {
            for n in nodes {
                paths.append(n.node.path)
                if n.isExpanded, let children = n.children {
                    collect(children)
                }
            }
        }
        collect(filteredNodes)
        keyboard.visiblePaths = paths
        if keyboard.focusedPath == nil { keyboard.focusedPath = paths.first }
    }

    @discardableResult
    private func loadSearchResults(query: String) async -> [FileTreeNode] {
        guard !query.isEmpty else {
            searchResultNodes = []
            updateVisiblePaths()
            return []
        }

        // 200ms debounce
        do {
            try await Task.sleep(nanoseconds: 200_000_000)
        } catch {
            return []
        }

        guard !Task.isCancelled else { return [] }

        let rawNodes: [FileNode]
        do {
            rawNodes = try await watcher.search(
                rootPath: rootPath,
                query: query,
                gitStatus: currentGitStatus,
                options: scanOptions
            )
        } catch {
            rawNodes = []
        }

        guard !Task.isCancelled else { return [] }
        let results = FileTreeNode.buildSearchTree(from: rawNodes, rootPath: rootPath, gitStatus: currentGitStatus)
        searchResultNodes = results
        updateVisiblePaths()
        return results
    }

    /// Debounces `loadRoot()`: cancels any pending call and reschedules 300ms out, so a
    /// burst of notifications (e.g. many rapid `.fileTreeDidChange` fires during a build)
    /// coalesces into one `git status` invocation instead of spawning one per fire.
    private func scheduleLoadRoot(notifySubfolders: Bool = false) {
        pendingLoadTask?.cancel()
        pendingLoadTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            await loadRoot()
            if notifySubfolders, !Task.isCancelled {
                NotificationCenter.default.post(name: .fileTreeWatcherDidChange, object: rootPath)
            }
        }
    }

    private func loadRoot() async {
        let taskRootPath = rootPath
        let taskSessionID = sessionID
        let taskScanOptions = scanOptions
        let scanOptionsChanged = lastLoadedScanOptions != nil && lastLoadedScanOptions != taskScanOptions
        let statusProvider = GitStatusProvider()
        async let gitStatusTask  = statusProvider.status(rootPath: rootPath)
        async let rawNodesTask   = (try? watcher.scan(rootPath: rootPath, options: taskScanOptions)) ?? []
        async let branchTask     = getCurrentBranch()
        let (status, rawNodes, branch) = await (gitStatusTask, rawNodesTask, branchTask)

        // scanDirectory() has no cancellation checks, so a stale scan for a root/session
        // we've since switched away from can still finish and land here. Drop it instead
        // of clobbering whatever the current root's own loadRoot() already wrote.
        guard rootPath == taskRootPath, sessionID == taskSessionID else { return }

        currentGitStatus = status
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"

        // Build updated node list with git status applied.
        let updatedNodes = rawNodes.map { node -> FileNode in
            let rel = node.path.hasPrefix(prefix)
                ? String(node.path.dropFirst(prefix.count))
                : node.path
            var updated = node
            updated.gitStatus = status[rel] ?? .unmodified
            return updated
        }

        // Reconcile in-place: preserve existing FileTreeNode identity so
        // SwiftUI @State (expand/collapse) is retained.
        let existingByID = Dictionary(rootNodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var reconciled: [FileTreeNode] = []
        for node in updatedNodes {
            if let existing = existingByID[node.id] {
                // Update the FileNode data without replacing the object.
                existing.children = existing.children // keep children intact
                reconciled.append(existing)
            } else {
                reconciled.append(FileTreeNode(node: node))
            }
        }
        rootNodes = reconciled
        var removedNodes = Array(existingByID.values.filter { existing in
            !reconciled.contains { $0 === existing }
        })
        if scanOptionsChanged {
            let subtreeRetired = await FileTreeNode.reconcileLoadedSubtrees(
                in: reconciled,
                expand: { node, status, opts in
                    try await watcher.expand(node: node, gitStatus: status, options: opts)
                },
                gitStatus: status,
                options: taskScanOptions
            )
            removedNodes.append(contentsOf: subtreeRetired)
            guard rootPath == taskRootPath, sessionID == taskSessionID else { return }
        }
        // Remembered only after every loaded folder was refreshed: a cancelled load leaves the rest to the next one.
        if !Task.isCancelled { lastLoadedScanOptions = taskScanOptions }
        // Auto-expand single top-level folder so the user isn't faced with a lone collapsed root folder
        if reconciled.count == 1, let singleFolder = reconciled.first, singleFolder.node.isDirectory, !singleFolder.isExpanded {
            if singleFolder.children == nil || singleFolder.children?.isEmpty == true {
                singleFolder.isLoadingChildren = true
                if let children = try? await watcher.expand(node: singleFolder.node, gitStatus: currentGitStatus, options: taskScanOptions),
                   singleFolder.children == nil || singleFolder.children?.isEmpty == true {
                    singleFolder.children = children.map { FileTreeNode(node: $0) }
                }
                singleFolder.isLoadingChildren = false
            }
            singleFolder.isExpanded = true
        }
        updateVisiblePaths()
        // RL-040: Keep removed nodes alive until the next render cycle completes,
        // preventing SwiftUI closures from dereferencing freed @Observable objects.
        retiredNodes = removedNodes
        Task { @MainActor in retiredNodes = [] }
        if !trimmedSearchText.isEmpty {
            await loadSearchResults(query: trimmedSearchText)
        }

        if gitBranch != branch {
            gitBranch = branch
        }
    }

    private func expandAncestorsAndReveal(targetPath: String, proxy: ScrollViewProxy) async {
        guard !Task.isCancelled else { return }
        let cleanTarget = (targetPath.count > 1 && targetPath.hasSuffix("/"))
            ? String(targetPath.dropLast())
            : targetPath
        let cleanRoot = (rootPath.count > 1 && rootPath.hasSuffix("/"))
            ? String(rootPath.dropLast())
            : rootPath

        let rootPrefix = cleanRoot + "/"
        guard cleanTarget.hasPrefix(rootPrefix) || cleanTarget == cleanRoot else { return }

        // Ensure root nodes are loaded for the current rootPath
        let nodesMatchRoot = rootNodes.first.map { $0.node.path.hasPrefix(rootPrefix) } ?? false
        if rootNodes.isEmpty || !nodesMatchRoot {
            await loadRoot()
        }
        guard !Task.isCancelled else { return }

        // Cancel any pending debounced background scan so it cannot clobber the reveal
        pendingLoadTask?.cancel()

        let relative = String(cleanTarget.dropFirst(rootPrefix.count))
        let components = relative.split(separator: "/").map(String.init)

        var currentNodes = rootNodes
        var accumulated = cleanRoot

        // If target is root itself and root has a single directory, auto-expand it
        if components.isEmpty {
            if rootNodes.count == 1, let singleFolder = rootNodes.first, singleFolder.node.isDirectory {
                if singleFolder.children == nil || singleFolder.children?.isEmpty == true {
                    singleFolder.isLoadingChildren = true
                    do {
                        let children = try await watcher.expand(node: singleFolder.node, gitStatus: currentGitStatus, options: scanOptions)
                        guard !Task.isCancelled else {
                            singleFolder.isLoadingChildren = false
                            return
                        }
                        singleFolder.children = children.map { FileTreeNode(node: $0) }
                    } catch {
                        singleFolder.children = []
                    }
                    singleFolder.isLoadingChildren = false
                }
                singleFolder.isExpanded = true
            }
        }

        // Expand each directory along the path (both ancestors and directory target itself)
        for i in 0..<components.count {
            guard !Task.isCancelled else { return }
            accumulated = (accumulated as NSString).appendingPathComponent(components[i])

            if let node = currentNodes.first(where: { $0.node.path == accumulated }) {
                if node.node.isDirectory {
                    if node.children == nil || node.children?.isEmpty == true {
                        node.isLoadingChildren = true
                        do {
                            let children = try await watcher.expand(node: node.node, gitStatus: currentGitStatus, options: scanOptions)
                            guard !Task.isCancelled else {
                                node.isLoadingChildren = false
                                return
                            }
                            node.children = children.map { FileTreeNode(node: $0) }
                        } catch {
                            node.children = []
                        }
                        node.isLoadingChildren = false
                    }
                    node.isExpanded = true
                    currentNodes = node.children ?? []
                }
            } else {
                break
            }
        }

        guard !Task.isCancelled else { return }
        updateVisiblePaths()
        keyboard.focusedPath = cleanTarget

        // Yield for SwiftUI to mount the expanded disclosure rows
        await Task.yield()
        guard !Task.isCancelled else { return }
        withAnimation(.easeInOut(duration: 0.25)) {
            proxy.scrollTo(cleanTarget, anchor: .center)
        }

        if context.pendingRevealPath == targetPath {
            context.pendingRevealPath = nil
        }
    }

    // MARK: - Pasted Images

    private static let pastedImageTimeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm"
        return df
    }()

    private func refreshPastedImages() {
        let dir = KouenPaths.pastedImagesDirectory
        Task.detached(priority: .userInitiated) {
            guard let urls = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else {
                await MainActor.run {
                    pastedImageNodes = []
                    updateVisiblePaths()
                }
                return
            }

            let datedPNGs: [(url: URL, date: Date?)] = urls
                .filter { $0.pathExtension.lowercased() == "png" }
                .map { url in
                    let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                    return (url, date)
                }
                .sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
                .prefix(50)
                .map { $0 }

            await MainActor.run {
                let existingByID = Dictionary(pastedImageNodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                pastedImageNodes = datedPNGs.map { item in
                    let path = item.url.path
                    if let existing = existingByID[path] {
                        return existing
                    }
                    let displayName: String
                    if let date = item.date {
                        displayName = "\(Self.pastedImageTimeFormatter.string(from: date)) · \(item.url.lastPathComponent)"
                    } else {
                        displayName = item.url.lastPathComponent
                    }
                    let fileNode = FileNode(
                        id: path,
                        name: displayName,
                        path: path,
                        isDirectory: false,
                        children: nil,
                        gitStatus: .unmodified
                    )
                    return FileTreeNode(node: fileNode)
                }
                updateVisiblePaths()
            }
        }
    }

    private var pastedImagesSection: some View {
        DisclosureGroup(isExpanded: $isPastedImagesExpanded) {
            ForEach(pastedImageNodes) { node in
                pastedImageRow(node)
            }
        } label: {
            HStack(spacing: KouenDesign.Spacing.xs) {
                Image(systemName: "photo.stack")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color(KouenDesign.chrome.textSecondary))
                Text("Pasted Images (\(pastedImageNodes.count))")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color(KouenDesign.chrome.textSecondary))
                Spacer()
                Button {
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: KouenPaths.pastedImagesDirectory.path)
                } label: {
                    Image(systemName: "arrow.up.forward.app")
                        .font(.system(size: 10))
                        .foregroundStyle(Color(KouenDesign.chrome.textSecondary))
                }
                .buttonStyle(.plain)
                .help("Open Pasted Images folder in Finder")
            }
            .contentShape(Rectangle())
        }
        .listRowInsets(EdgeInsets(
            top: KouenDesign.Spacing.xs,
            leading: KouenDesign.horizontalInset,
            bottom: KouenDesign.Spacing.xs,
            trailing: KouenDesign.horizontalInset
        ))
    }

    private func pastedImageRow(_ node: FileTreeNode) -> some View {
        HStack(spacing: 4) {
            Label {
                Text(node.node.name)
                    .font(.system(size: 11))
                    .lineLimit(1)
                    .truncationMode(.middle)
            } icon: {
                Image(systemName: "photo")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .contentShape(Rectangle())
        .background(keyboard.focusedPath == node.node.path ? Color.accentColor.opacity(0.2) : Color.clear)
        .cornerRadius(4)
        .onTapGesture(count: 2) {
            NSWorkspace.shared.open(URL(fileURLWithPath: node.node.path))
        }
        .onTapGesture {
            keyboard.focusedPath = node.node.path
            onPreview(node.node)
        }
        .contextMenu {
            Button("Open with Default Application") {
                NSWorkspace.shared.open(URL(fileURLWithPath: node.node.path))
            }
            Button("Show in Finder") {
                NSWorkspace.shared.selectFile(node.node.path, inFileViewerRootedAtPath: "")
            }
            Divider()
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(node.node.path, forType: .string)
            }
            Button("Copy Shell Quoted Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("'\(node.node.path)'", forType: .string)
            }
            Divider()
            Button("Move to Trash", role: .destructive) {
                let path = node.node.path
                Task.detached(priority: .userInitiated) {
                    try? FileTreePersistence.trashItem(at: URL(fileURLWithPath: path))
                    await MainActor.run {
                        refreshPastedImages()
                    }
                }
            }
        }
    }
}


// MARK: - NodeRow

@MainActor
private struct NodeRow: View {
    let node: FileTreeNode
    let rootPath: String
    let watcher: FileTreeWatcher
    let scanOptions: FileTreeScanOptions
    let gitStatus: [String: GitStatusType]
    let keyboard: FileTreeKeyboardState
    let onPreview: (FileNode) -> Void
    let isSearching: Bool
    let onTreeStructureChange: () -> Void

    /// Debounces `reconcileChildren()` the same way `FileTreeSwiftUIView.scheduleLoadRoot()`
    /// debounces the root scan — see `reconcileChildren()`'s doc comment for why this exists.
    @State private var pendingReconcileTask: Task<Void, Never>?

    private var isFocused: Bool { keyboard.focusedPath == node.node.path }

    private var parentDirectory: String? {
        guard isSearching else { return nil }
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard node.node.path.hasPrefix(prefix) else { return nil }
        let rel = String(node.node.path.dropFirst(prefix.count))
        let url = URL(fileURLWithPath: rel)
        let parent = url.deletingLastPathComponent().path
        return parent.isEmpty || parent == "/" || parent == "." ? nil : parent
    }

    private var resolvedGitStatus: GitStatusType {
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        let rel = node.node.path.hasPrefix(prefix)
            ? String(node.node.path.dropFirst(prefix.count))
            : node.node.path
        if let status = gitStatus[rel] {
            return status
        }
        let lowerRel = rel.lowercased()
        for (key, status) in gitStatus {
            if key.lowercased() == lowerRel {
                return status
            }
        }
        return .unmodified
    }

    var body: some View {
        if node.node.isDirectory {
            DisclosureGroup(isExpanded: Binding(get: { node.isExpanded }, set: { node.isExpanded = $0 })) {
                ForEach(node.children ?? []) { child in
                    NodeRow(
                        node: child,
                        rootPath: rootPath,
                        watcher: watcher,
                        scanOptions: scanOptions,
                        gitStatus: gitStatus,
                        keyboard: keyboard,
                        onPreview: onPreview,
                        isSearching: false,
                        onTreeStructureChange: onTreeStructureChange
                    )
                }
            } label: {
                rowLabel(systemImage: "folder")
                    .contentShape(Rectangle())
                    .background(isFocused ? Color.accentColor.opacity(0.2) : Color.clear)
                    .cornerRadius(4)
                    .onTapGesture(count: 2) {
                        // Double-click folder → cd terminal to this path
                        let coord = SessionCoordinator.shared
                        if let surfaceID = coord.activeSurfaceID {
                            guard let cmd = FileTreeShellCommand.cdCommand(path: node.node.path) else {
                                DisplayMessage.show(FileTreeShellCommand.refusedMessage(for: node.node.path))
                                return
                            }
                            coord.requestDaemon(.sendKeys(surfaceID: surfaceID.uuidString, keys: [cmd, "Enter"], origin: .human))
                        }
                    }
                    .onTapGesture {
                        keyboard.focusedPath = node.node.path
                        node.isExpanded.toggle()
                    }
            }
            .onChange(of: node.isExpanded) { _, expanded in
                // Keep loaded children in memory on collapse — DisclosureGroup already
                // hides them visually. Wiping here used to reset any nested subfolder's
                // own isExpanded state every time the parent was reopened.
                FileTreeNode.handleExpansionChange(
                    expanded: expanded,
                    onTreeStructureChange: onTreeStructureChange,
                    loadChildren: { Task { await loadChildren() } }
                )
            }
            // h/l expand/collapse via keyboard navigator
            .onChange(of: keyboard.focusedPath) { _, focused in
                guard focused == node.node.path else { return }
            }
            .onReceive(NotificationCenter.default.publisher(for: .fileTreeToggleExpand)) { note in
                guard let path = note.userInfo?["path"] as? String,
                      let action = note.userInfo?["action"] as? String,
                      path == node.node.path else { return }
                if action == "expand" && !node.isExpanded { node.isExpanded = true }
                if action == "collapse" && node.isExpanded { node.isExpanded = false }
            }
            .onReceive(NotificationCenter.default.publisher(for: .fileTreeDidChange)) { _ in
                scheduleReconcileChildren()
            }
            .onReceive(NotificationCenter.default.publisher(for: .fileTreeWatcherDidChange)) { _ in
                scheduleReconcileChildren()
            }
        } else {
            VStack(alignment: .leading, spacing: 0) {
                rowLabel(systemImage: "doc")
                    .contentShape(Rectangle())
                    .background(isFocused ? Color.accentColor.opacity(0.2) : Color.clear)
                    .cornerRadius(4)
                    .onTapGesture(count: 2) { openFile() }
                    .onTapGesture {
                        keyboard.focusedPath = node.node.path
                        onPreview(node.node)
                    }
            }
        }
    }

    private func rowLabel(systemImage: String) -> some View {
        let status = resolvedGitStatus
        return HStack(spacing: 4) {
            Label {
                VStack(alignment: .leading, spacing: 1) {
                    Text(node.node.name)
                        .strikethrough(status == .deleted, color: gitStatusColor(status))
                    if let parent = parentDirectory {
                        Text(parent)
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
            } icon: {
                Image(systemName: systemImage)
            }
            .help(node.node.path)
            Spacer()
            gitStatusBadge(status)
        }
        .onDrag {
            NSItemProvider(contentsOf: URL(fileURLWithPath: node.node.path)) ?? NSItemProvider()
        }
        .contextMenu {
            Button("New File") { newFile(in: node.node) }
            Button("New Folder") { newFolder(in: node.node) }
            Divider()
            Button("Reveal in Finder") {
                NSWorkspace.shared.selectFile(node.node.path, inFileViewerRootedAtPath: "")
            }
            Button("Open in Default App") {
                NSWorkspace.shared.open(URL(fileURLWithPath: node.node.path))
            }
            Divider()
            Button("Copy Path") { copyToPasteboard(node.node.path) }
            Button("Copy Relative Path") {
                let rel = node.node.path.replacingOccurrences(of: rootPath + "/", with: "")
                copyToPasteboard(rel)
            }
            Divider()
            Button("Rename…") { renameItem(path: node.node.path) }
            Button("Duplicate") { duplicateItem(path: node.node.path) }
            Divider()
            Button("Move to Trash", role: .destructive) {
                moveToTrash(path: node.node.path)
            }
        }
    }

    // MARK: Git status indicators

    /// A compact VS Code-style badge indicating the working-tree git status.
    /// Hidden for unmodified files so clean rows stay visually quiet.
    @ViewBuilder
    private func gitStatusBadge(_ status: GitStatusType) -> some View {
        let color = gitStatusColor(status)
        if status != .unmodified {
            Text(gitStatusLetter(status))
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(color)
                .frame(width: 14, height: 14)
                .background(color.opacity(0.14))
                .clipShape(RoundedRectangle(cornerRadius: KouenDesign.Radius.badge, style: .continuous))
                .help(gitStatusDescription(status))
        }
    }

    private func gitStatusColor(_ status: GitStatusType) -> Color {
        switch status {
        case .modified:   return .yellow
        case .added:      return .green
        case .deleted:    return .red
        case .renamed:    return .blue
        case .untracked:  return .secondary
        case .unmodified: return .clear
        }
    }

    private func gitStatusLetter(_ status: GitStatusType) -> String {
        switch status {
        case .modified:   return "M"
        case .added:      return "A"
        case .deleted:    return "D"
        case .renamed:    return "R"
        case .untracked:  return "U"
        case .unmodified: return ""
        }
    }

    private func gitStatusDescription(_ status: GitStatusType) -> String {
        switch status {
        case .modified:   return "Modified"
        case .added:      return "Added"
        case .deleted:    return "Deleted"
        case .renamed:    return "Renamed"
        case .untracked:  return "Untracked"
        case .unmodified: return "Unmodified"
        }
    }

    // MARK: Actions

    private func copyToPasteboard(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }

    private func moveToTrash(path: String) {
        let url = URL(fileURLWithPath: path)
        do {
            try FileTreePersistence.trashItem(at: url)
            Self.notifyTreeDidChange()
        } catch {
            NSSound.beep()
        }
    }

    private func newFile(in node: FileNode) {
        let dir = node.isDirectory ? node.path : (node.path as NSString).deletingLastPathComponent
        let path = uniquePath(base: dir, name: "untitled", ext: "")
        guard FileTreePersistence.createFile(atPath: path) else {
            showCreateError(path: path)
            return
        }
        Self.notifyTreeDidChange()
        renameItem(path: path)
    }

    private func newFolder(in node: FileNode) {
        let dir = node.isDirectory ? node.path : (node.path as NSString).deletingLastPathComponent
        let path = uniquePath(base: dir, name: "untitled folder", ext: "")
        do {
            try FileTreePersistence.createDirectory(atPath: path)
        } catch {
            showCreateError(path: path, error: error)
            return
        }
        Self.notifyTreeDidChange()
    }

    /// `newFile`/`newFolder` previously discarded failures (`try?` / unchecked `Bool`
    /// return) — a failed create looked identical to a successful one that just hadn't
    /// refreshed yet, no dialog, no beep. Surfacing the actual reason here.
    private func showCreateError(path: String, error: Error? = nil) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Couldn't create \"\((path as NSString).lastPathComponent)\""
        alert.informativeText = error?.localizedDescription
            ?? "The item already exists or the location isn't writable."
        alert.runModal()
    }

    private func renameItem(path: String) {
        let url = URL(fileURLWithPath: path)
        let alert = NSAlert()
        alert.messageText = "Rename"
        alert.informativeText = (path as NSString).lastPathComponent
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = (path as NSString).lastPathComponent
        alert.accessoryView = field
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let newName = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard !newName.isEmpty else { return }
        let newPath = ((path as NSString).deletingLastPathComponent as NSString).appendingPathComponent(newName)
        try? FileTreePersistence.moveItem(at: url, to: URL(fileURLWithPath: newPath))
        Self.notifyTreeDidChange()
    }

    private func duplicateItem(path: String) {
        let ext = (path as NSString).pathExtension
        let base = (path as NSString).deletingPathExtension
        let dir = (path as NSString).deletingLastPathComponent
        let name = (base as NSString).lastPathComponent
        let newName = ext.isEmpty ? "\(name) copy" : "\(name) copy.\(ext)"
        let dest = (dir as NSString).appendingPathComponent(newName)
        try? FileTreePersistence.copyItem(atPath: path, toPath: dest)
        Self.notifyTreeDidChange()
    }

    private static func notifyTreeDidChange() {
        NotificationCenter.default.post(name: .fileTreeDidChange, object: nil)
    }

    private func uniquePath(base dir: String, name: String, ext: String) -> String {
        let suffix = ext.isEmpty ? "" : ".\(ext)"
        var path = (dir as NSString).appendingPathComponent(name + suffix)
        var i = 2
        while FileManager.default.fileExists(atPath: path) {
            path = (dir as NSString).appendingPathComponent("\(name) \(i)\(suffix)")
            i += 1
        }
        return path
    }

    private func loadChildren() async {
        guard node.children?.isEmpty == true, !node.isLoadingChildren else { return }
        node.isLoadingChildren = true
        defer { node.isLoadingChildren = false }
        do {
            let childNodes = try await watcher.expand(node: node.node, gitStatus: gitStatus, options: scanOptions)
            FileTreeNode.applyLoadedChildren(to: node, childNodes: childNodes, onTreeStructureChange: onTreeStructureChange)
        } catch {
            if node.children?.isEmpty == true {
                node.children = []
            }
        }
    }

    /// `loadRoot()`'s own reconcile deliberately preserves each node's cached `children`
    /// ("keep children intact") so nested expand state survives a root refresh, and
    /// `loadChildren()` only fetches once (`guard children?.isEmpty == true`) — so once a
    /// folder is expanded, nothing ever re-scans it again. A file created/deleted inside an
    /// already-expanded folder (e.g. via this tree's own New File/Folder) never showed up
    /// until the app restarted. Re-scans and merges by id — same identity-preserving
    /// reconcile `loadRoot()` uses for the root level, so already-expanded nested
    /// subfolders keep their own `isExpanded` state instead of resetting.
    private func scheduleReconcileChildren() {
        guard node.isExpanded else { return }
        pendingReconcileTask?.cancel()
        pendingReconcileTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            await reconcileChildren()
        }
    }

    private func reconcileChildren() async {
        guard node.isExpanded,
              let fresh = try? await watcher.expand(node: node.node, gitStatus: gitStatus, options: scanOptions)
        else { return }
        FileTreeNode.applyReconciledChildren(to: node, fresh: fresh, onTreeStructureChange: onTreeStructureChange)
    }

    private func openFile() {
        let ext = (node.node.path as NSString).pathExtension.lowercased()
        if ext == "html" || ext == "htm" {
            SessionCoordinator.shared.splitPaneCoordinator.openBrowserPane(
                url: URL(fileURLWithPath: node.node.path),
                direction: .horizontal
            )
            return
        }
        let coordinator = SessionCoordinator.shared
        let action = coordinator.settings.fileClickAction
        if action == "editor" || action == "preview" {
            guard let split = NSApp.keyWindow?.contentViewController as? MainSplitViewController
                ?? NSApp.mainWindow?.contentViewController as? MainSplitViewController else { return }
            split.contentVC.openFileTab(path: node.node.path)
        } else {
            guard let cmd = FileTreeShellCommand.openCommand(action: action, path: node.node.path) else {
                DisplayMessage.show(FileTreeShellCommand.refusedMessage(for: node.node.path))
                return
            }
            coordinator.splitActivePane(direction: .horizontal)
            guard let surfaceID = coordinator.activeSurfaceID else { return }
            coordinator.requestDaemon(.sendData(surfaceID: surfaceID.uuidString, data: Data(cmd.utf8), origin: .human))
        }
    }
}

// MARK: - Branch switch helper (NSMenu target)

@MainActor
final class BranchSwitchHelper: NSObject {
    static let shared = BranchSwitchHelper()
    /// Large repos can take well over `GitRunner.defaultTimeout` (15s) to check out; killing git
    /// mid-checkout risks a partial checkout or stale `index.lock`.
    nonisolated static let checkoutTimeout: TimeInterval = 120

    @objc func switchBranch(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? (String, String) else { return }
        let (rootPath, branch) = pair
        switchBranch(rootPath: rootPath, branch: branch)
    }

    static func failureMessage(branch: String, result: GitResult) -> String {
        let stderr = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let stdout = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = !stderr.isEmpty ? stderr : (!stdout.isEmpty ? stdout : "exit code \(result.exitCode)")
        return "Failed to switch to \(branch): \(detail)"
    }

    func switchBranch(
        rootPath: String,
        branch: String,
        execute: @escaping @Sendable ([String], String, TimeInterval?) -> GitResult = { args, dir, timeout in
            GitRunner.shared.execute(args, in: dir, timeout: timeout)
        },
        notify: @escaping @MainActor (String) -> Void = { DisplayMessage.show($0) },
        onSuccess: @escaping @MainActor () -> Void = {
            NotificationCenter.default.post(name: .fileTreeDidChange, object: nil)
            SessionCoordinator.shared.syncFromDaemon()
        }
    ) {
        Task.detached(priority: .userInitiated) {
            let res = execute(["checkout", branch], rootPath, Self.checkoutTimeout)
            await MainActor.run {
                if res.isSuccess {
                    notify("Switched to \(branch)")
                    onSuccess()
                } else {
                    notify(Self.failureMessage(branch: branch, result: res))
                }
            }
        }
    }
}

// MARK: - Notification for manual file-tree refresh

extension Notification.Name {
    static let fileTreeDidChange = Notification.Name("KouenFileTreeDidChange")
    /// Posted by the debounced FSEvents watcher without re-triggering `scheduleLoadRoot()`.
    static let fileTreeWatcherDidChange = Notification.Name("KouenFileTreeWatcherDidChange")
    static let fileTreeToggleExpand = Notification.Name("KouenFileTreeToggleExpand")
    static let pastedImagesDidChange = Notification.Name("KouenPastedImagesDidChange")
}
