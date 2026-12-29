import KouenCore
import KouenGit
import KouenIPC
import SwiftUI

struct ReviewChangesView: View {
    let cwd: String
    @Bindable var draft: ReviewDraft
    /// Off where pull request feedback has its own Checks section.
    var showsPRFeedback = true
    var filesCounted: (Int) -> Void = { _ in }
    let openFile: (String) -> Void

    @State private var changes: ReviewDiff?
    @State private var selectedFileID: String?
    @State private var selectedLine: ReviewDiff.Line?
    @State private var selectedRangeEnd: ReviewDiff.Line?
    @State private var liveTargets: [Target] = []
    @State private var reattaching: UUID?
    @State private var status = ""
    @State private var isLoading = false
    @State private var isSending = false
    /// Live refreshes jump to the file that just changed until the user picks one.
    @State private var followsLatestChange = true
    /// A change arrived while a comment was being written; applied once that is done.
    @State private var hasPendingChanges = false
    /// False while another session is shown; `task` catches up when this one comes back.
    @State private var isOnScreen = false

    typealias Target = ReviewAgentTarget

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let changes {
                if changes.files.isEmpty {
                    HStack {
                        Text("No working tree changes").foregroundStyle(.secondary)
                        Spacer()
                        refreshButton
                    }
                    .padding(KouenDesign.Spacing.md)
                } else {
                    filesAndDiff(changes)
                        .disabled(isSending)
                        .onChange(of: selectedFileID) { _, _ in
                            selectedLine = nil
                            selectedRangeEnd = nil
                        }
                    if selectedLine != nil, let file = selectedFile(in: changes) {
                        ReviewCommentComposer(isReattaching: reattaching != nil, isSending: isSending) { body in
                            saveComment(in: file, body: body)
                        }
                    }
                }
                if !draft.notes.isEmpty { commentsView(changes) }
                if showsPRFeedback {
                    PRFeedbackView(root: changes.root, model: draft.prFeedback, targets: liveTargets)
                }
            }
            if changes == nil {
                refreshButton.padding(KouenDesign.Spacing.md)
            }
            if !status.isEmpty {
                Text(status).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(8)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { isOnScreen = true }
        .onDisappear { isOnScreen = false }
        .task {
            // Back in a session: its last diff shows at once, and Git runs only if the user stays.
            if changes != nil {
                try? await Task.sleep(for: SectionLoadDelay.afterSwitch)
                if Task.isCancelled { return }
                // Unlike `refresh`, this leaves a comment being written alone.
                await refreshLive()
                if let changes { liveTargets = ReviewAgentTarget.idle(in: changes.root) }
                return
            }
            await refresh()
            // The agent may have kept editing while the first diff loaded.
            if hasPendingChanges { await refreshLive() }
        }
        .onChange(of: changes?.files.count) { _, count in filesCounted(count ?? 0) }
        .task(id: changes?.root) {
            guard let root = changes?.root else { return }
            for await _ in WorktreeChanges.stream(root: root) { await refreshLive() }
        }
        // Commits and staging only touch `.git`, which the watcher ignores.
        // Filter to this worktree so unrelated agents in other tabs don't trigger git reloads.
        .onReceive(NotificationCenter.default.publisher(for: NotificationBus.shared.agentStateChanged)) { note in
            guard isOnScreen else { return }
            if let changes,
               let surfaceID = note.userInfo?["surfaceID"] as? String {
                let isInWorktree = liveTargets.contains { $0.id.uuidString == surfaceID }
                    || (SessionCoordinator.shared.snapshot.activeWorkspace?.sessions ?? []).contains { session in
                        session.tabs.contains { tab in
                            tab.rootPane.allLeaves().contains { leaf in
                                leaf.surfaces.contains { surface in
                                    guard surface.id.uuidString == surfaceID,
                                          let cwd = surface.cwd else { return false }
                                    return cwd == changes.root || cwd.hasPrefix(changes.root + "/")
                                }
                            }
                        }
                    }
                guard isInWorktree else { return }
            }
            Task { await refreshLive() }
        }
        .onChange(of: isComposing) { _, composing in
            if !composing, hasPendingChanges { Task { await refreshLive() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: NotificationBus.shared.snapshotChanged)) { _ in
            if isOnScreen, let changes {
                let updated = ReviewAgentTarget.idle(in: changes.root)
                if liveTargets != updated { liveTargets = updated }
            }
        }
    }

    private func filesAndDiff(_ changes: ReviewDiff) -> some View {
        GeometryReader { proxy in
            if let listWidth = SectionListColumn.width(inSection: proxy.size.width) {
                HStack(alignment: .top, spacing: 0) {
                    fileList(changes).frame(width: listWidth)
                    Divider()
                    VStack(alignment: .leading, spacing: 0) {
                        viewedHeader(changes)
                        Divider()
                        selectedDiff(changes)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    viewedHeader(changes)
                    Divider()
                    fileList(changes)
                        .frame(height: min(
                            CGFloat(changes.files.count) * ReviewFileList.rowHeight + 2 * KouenDesign.Spacing.xs,
                            proxy.size.height * 0.5
                        ))
                    Divider()
                    selectedDiff(changes)
                }
            }
        }
    }

    private func fileList(_ changes: ReviewDiff) -> some View {
        ReviewFileList(files: changes.files, viewed: draft.viewed, selectedID: selectedFileID) { file in
            followsLatestChange = false
            selectedFileID = file.id
        } open: { file in
            openFile(changes.root + "/" + file.path)
        }
    }

    @ViewBuilder
    private func selectedDiff(_ changes: ReviewDiff) -> some View {
        if let file = selectedFile(in: changes) {
            ReviewFileDiffView(
                file: file, root: changes.root, showsWholeFile: $draft.showsWholeFile,
                selectedLine: $selectedLine, selectedRangeEnd: $selectedRangeEnd,
                isSelected: isSelected
            ) { openFile(changes.root + "/" + file.path) }
            // A new file starts from its first line, not where the last one was scrolled to.
            .id(file.id)
        }
    }

    private func viewedHeader(_ changes: ReviewDiff) -> some View {
        let file = selectedFile(in: changes)
        let isViewed = file.map(draft.viewed.contains) ?? false
        return HStack(spacing: KouenDesign.Spacing.sm) {
            Text("\(draft.viewed.count(in: changes.files)) of \(changes.files.count) viewed")
                .font(KouenDesign.Typography.SUI.bodyStrong)
                .monospacedDigit()
                .lineLimit(1)
                .help(changes.root)
            Spacer(minLength: 0)
            refreshButton
            Button(isViewed ? "Mark not viewed" : "Mark viewed") {
                guard let file else { return }
                draft.viewed.set(!isViewed, for: file)
                followsLatestChange = false
                if !isViewed, let next = draft.viewed.next(after: file.id, in: changes.files) {
                    selectedFileID = next.id
                }
            }
            .controlSize(.small)
            // A comment being written belongs to this file; moving on would drop it.
            .disabled(file == nil || isComposing)
            .accessibilityIdentifier("btn_markViewed_reviewChanges")
        }
        .padding(.horizontal, KouenDesign.Spacing.md)
        .frame(height: 32)
    }

    private var refreshButton: some View {
        Button { Task { await refresh() } } label: { Image(systemName: "arrow.clockwise") }
            .buttonStyle(.borderless)
            .help("Refresh diff")
            .accessibilityLabel("Refresh diff")
            .disabled(isLoading || isSending)
    }

    private func selectedFile(in changes: ReviewDiff) -> ReviewDiff.File? {
        changes.files.first { $0.id == selectedFileID }
    }

    private func commentsView(_ changes: ReviewDiff) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach($draft.notes) { $note in
                        let match = note.match(in: changes.files)
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(note.path):\(match?.line ?? note.line)").font(.caption.monospaced())
                                Text(note.body).textSelection(.enabled)
                            }
                            Spacer()
                            if match == nil && !note.resolved {
                                Button("Reattach") {
                                    reattaching = note.id
                                    selectedLine = nil
                                    status = "Select a diff line, then click Reattach."
                                }
                            }
                            Button(note.resolved ? "Reopen" : "Resolve") { note.resolved.toggle() }
                        }
                    }
                }
                .padding(8)
            }
            .frame(maxHeight: 160)
            .disabled(isSending)

            ReviewAgentPicker(title: "Send to Agent", targets: liveTargets) { target in
                await send(to: target, changes: changes)
            }
            .disabled(isSending || isLoading || liveTargets.isEmpty || draft.notes.allSatisfy(\.resolved))
            .help(liveTargets.isEmpty ? "No idle agent found in this worktree" : changes.root)
            .padding(.horizontal, 8)
        }
    }

    private func saveComment(in file: ReviewDiff.File, body: String) {
        let selected = file.lines.filter(isSelected)
        guard let first = selected.first else { return }
        let text = selected.map(\.text).joined(separator: "\n")
        if let reattaching, let index = draft.notes.firstIndex(where: { $0.id == reattaching }) {
            draft.notes[index].path = file.path
            draft.notes[index].kind = file.kind
            draft.notes[index].line = first.line
            draft.notes[index].text = text
            self.reattaching = nil
            status = ""
        } else {
            draft.notes.append(ReviewNote(path: file.path, kind: file.kind, line: first.line,
                text: text, body: body.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        self.selectedLine = nil
        selectedRangeEnd = nil
    }

    private func isSelected(_ line: ReviewDiff.Line) -> Bool {
        guard let selectedLine else { return false }
        let end = selectedRangeEnd?.id ?? selectedLine.id
        return (min(selectedLine.id, end)...max(selectedLine.id, end)).contains(line.id)
    }

    private var isComposing: Bool { selectedLine != nil || reattaching != nil || isSending }

    /// Applies file changes without the loading text, and never under a comment being written.
    private func refreshLive() async {
        guard !isComposing, !isLoading else {
            hasPendingChanges = true
            return
        }
        isLoading = true
        defer { isLoading = false }
        repeat {
            hasPendingChanges = false
            guard let previous = changes, let updated = try? await ReviewDiff.load(cwd: cwd),
                  !Task.isCancelled else { return }
            guard !isComposing else {
                hasPendingChanges = true
                return
            }
            let latest = followsLatestChange
                ? ReviewDiff.firstChangedFile(from: previous.files, to: updated.files) : nil
            changes = updated
            if let latest {
                selectedFileID = latest.id
            } else if !updated.files.contains(where: { $0.id == selectedFileID }) {
                selectedFileID = updated.files.first?.id
            }
        } while hasPendingChanges
    }

    private func refresh() async {
        guard !isLoading else { return }
        isLoading = true
        status = "Loading changes…"
        defer { isLoading = false }
        do {
            let updated = try await ReviewDiff.load(cwd: cwd)
            guard !Task.isCancelled else { return }
            changes = updated
            if !updated.files.contains(where: { $0.id == selectedFileID }) {
                selectedFileID = updated.files.first?.id
            }
            selectedLine = nil
            selectedRangeEnd = nil
            liveTargets = ReviewAgentTarget.idle(in: updated.root)
            status = ""
        } catch {
            changes = nil
            status = error.localizedDescription
        }
    }

    private func send(to target: Target, changes: ReviewDiff) async {
        guard !isSending else { return }
        isSending = true
        defer { isSending = false }
        let unresolved = draft.notes.filter { !$0.resolved }
        let selection = changes.files.filter { file in
            unresolved.contains { $0.path == file.path && $0.kind == file.kind }
        }
        async let verifiedRoot = try? ReviewDiff.worktreeRoot(cwd: target.cwd)
        let freshDiff = try? await ReviewDiff.load(cwd: changes.root, restrictingTo: selection)
        let targetRoot = await verifiedRoot
        guard let freshDiff, freshDiff.root == changes.root else {
            status = "Could not refresh changes. The review draft is still available."
            return
        }
        let live = ReviewAgentTarget.idle(in: changes.root).first { $0.id == target.id && $0.cwd == target.cwd }
        let allowed: Set<UUID> = targetRoot == changes.root && live != nil ? [target.id] : []
        let result = await draft.send(to: target.id, allowed: allowed, files: freshDiff.files) { id, text in
            await ReviewAgentDelivery.send(text, to: id)
        }
        switch result {
        case .sent:
            status = "Sent to \(target.title)"
        case .needsReattachment(let notes):
            // Keep Reattach controls in sync with the fresh patches used to validate sending.
            let refreshedIDs = Set(selection.map(\.id))
            let freshByID = Dictionary(uniqueKeysWithValues: freshDiff.files.map { ($0.id, $0) })
            let updatedFiles = changes.files.compactMap { file in
                refreshedIDs.contains(file.id) ? freshByID[file.id] : file
            }
            self.changes = ReviewDiff(root: changes.root, files: updatedFiles)
            if self.changes?.files.contains(where: { $0.id == selectedFileID }) != true {
                selectedFileID = self.changes?.files.first?.id
            }
            selectedLine = nil
            selectedRangeEnd = nil
            let locations = notes.map { "\($0.path):\($0.line)" }.joined(separator: ", ")
            status = "Reattach before sending: \(locations)"
        case .unavailable:
            status = "Could not send. Check that the agent is still idle in this worktree."
        case .deliveryFailed:
            status = "Could not send. The review draft is still available."
        }
    }
}

/// Isolated composer so typing never re-evaluates `commentsView` or `note.match(in:)`.
private struct ReviewCommentComposer: View {
    let isReattaching: Bool
    let isSending: Bool
    let onSubmit: (String) -> Void

    @State private var comment = ""

    var body: some View {
        HStack {
            TextField("Review comment", text: $comment)
            Button(isReattaching ? "Reattach" : "Add") {
                onSubmit(comment)
                comment = ""
            }
            .disabled(isReattaching == false && comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(8)
        .disabled(isSending)
    }
}
