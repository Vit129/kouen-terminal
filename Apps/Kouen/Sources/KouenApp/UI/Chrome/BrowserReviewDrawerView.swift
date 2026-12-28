import KouenIPC
import SwiftUI

struct BrowserReviewDrawerView: View {
    let paneID: PaneID
    @Bindable var draft: BrowserReviewDraft
    let isSending: Bool
    let statusMessage: String
    let onAdd: (String) -> Void
    let onCancelComposing: () -> Void
    let onSend: (ReviewAgentTarget) async -> Void
    let onVisibilityChange: () -> Void

    @State private var liveTargets: [ReviewAgentTarget] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider()
            headerRow

            if draft.isComposing {
                BrowserCommentComposer(
                    draft: draft,
                    isSending: isSending,
                    onAdd: onAdd
                )
                Divider()
            }

            if !draft.notes.isEmpty {
                notesListView
                Divider()
                footerRow
            } else if !statusMessage.isEmpty {
                Text(statusMessage)
                    .font(KouenDesign.Typography.SUI.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, KouenDesign.Spacing.md)
                    .padding(.bottom, KouenDesign.Spacing.xs)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
        .onAppear {
            refreshTargets()
        }
        .onChange(of: draft.composerSelection) { _, _ in
            onVisibilityChange()
        }
        .onChange(of: draft.notes.count) { _, _ in
            onVisibilityChange()
        }
        .onReceive(NotificationCenter.default.publisher(for: NotificationBus.shared.snapshotChanged)) { note in
            guard note.userInfo?["payload"] is SnapshotChangedPayload else { return }
            refreshTargets()
        }
    }

    private var headerRow: some View {
        HStack(spacing: KouenDesign.Spacing.sm) {
            Image(systemName: "text.bubble")
                .font(KouenDesign.Typography.SUI.caption)
                .foregroundStyle(.secondary)
            Text("Page Comments")
                .font(KouenDesign.Typography.SUI.bodyStrong)
            if !draft.notes.isEmpty {
                let openCount = draft.notes.filter { !$0.resolved }.count
                Text("\(openCount) open")
                    .font(KouenDesign.Typography.SUI.badge)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if draft.isComposing {
                Button("Cancel") {
                    onCancelComposing()
                }
                .buttonStyle(.borderless)
                .font(KouenDesign.Typography.SUI.caption)
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(.horizontal, KouenDesign.Spacing.md)
        .padding(.vertical, KouenDesign.Spacing.xs)
    }

    private var notesListView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: KouenDesign.Spacing.sm) {
                ForEach($draft.notes) { $note in
                    HStack(alignment: .firstTextBaseline, spacing: KouenDesign.Spacing.sm) {
                        VStack(alignment: .leading, spacing: KouenDesign.Spacing.xxs) {
                            let meta = metadataLabel(url: note.url, heading: note.heading, selector: note.selector)
                            if !meta.isEmpty {
                                Text(meta)
                                    .font(KouenDesign.Typography.SUI.badge)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            if !note.quote.isEmpty {
                                Text(note.quote)
                                    .font(KouenDesign.Typography.SUI.rowMeta)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Text(note.body)
                                .font(KouenDesign.Typography.SUI.body)
                                .foregroundStyle(note.resolved ? .secondary : .primary)
                                .strikethrough(note.resolved)
                                .textSelection(.enabled)
                        }
                        Spacer(minLength: KouenDesign.Spacing.xs)
                        Button(note.resolved ? "Reopen" : "Resolve") {
                            note.resolved.toggle()
                        }
                        .font(KouenDesign.Typography.SUI.caption)
                    }
                }
            }
            .padding(.horizontal, KouenDesign.Spacing.md)
            .padding(.vertical, KouenDesign.Spacing.xs)
        }
        .frame(maxHeight: 150)
        .disabled(isSending)
    }

    private var footerRow: some View {
        HStack(spacing: KouenDesign.Spacing.sm) {
            ReviewAgentPicker(title: "Send to Agent", targets: liveTargets) { target in
                await onSend(target)
            }
            .disabled(isSending || liveTargets.isEmpty || !draft.hasOpenNotes)
            .help(liveTargets.isEmpty ? "No idle agent found in this tab, session, or project." : "Send open page comments to an idle agent")

            if !statusMessage.isEmpty {
                Text(statusMessage)
                    .font(KouenDesign.Typography.SUI.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
        }
        .padding(.horizontal, KouenDesign.Spacing.md)
        .padding(.vertical, KouenDesign.Spacing.xs)
    }

    private func metadataLabel(url: String, heading: String?, selector: String?) -> String {
        var parts: [String] = []
        if let heading, !heading.isEmpty { parts.append(heading) }
        if let selector, !selector.isEmpty { parts.append(selector) }
        if let parsed = URL(string: url), let host = parsed.host {
            let path = parsed.path
            parts.append(path.isEmpty || path == "/" ? host : host + path)
        } else if !url.isEmpty {
            parts.append(url)
        }
        return parts.joined(separator: " · ")
    }

    private func refreshTargets() {
        let updated = DocumentReviewTargetResolver.targets(
            in: SessionCoordinator.shared.snapshot,
            owner: .browserPane(paneID)
        )
        if updated != liveTargets { liveTargets = updated }
    }
}

/// Isolated composer view so typing never re-evaluates `notesListView`.
private struct BrowserCommentComposer: View {
    @Bindable var draft: BrowserReviewDraft
    let isSending: Bool
    let onAdd: (String) -> Void

    @State private var commentText = ""
    @FocusState private var composerFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: KouenDesign.Spacing.xs) {
            if let selection = draft.composerSelection {
                let meta = metadataLabel(url: selection.url, heading: selection.heading, selector: selection.selector)
                if !meta.isEmpty {
                    Text(meta)
                        .font(KouenDesign.Typography.SUI.badge)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if !selection.quote.isEmpty {
                    Text(selection.quote)
                        .font(KouenDesign.Typography.SUI.rowMeta)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .padding(.horizontal, KouenDesign.Spacing.sm)
                        .padding(.vertical, KouenDesign.Spacing.xxs)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: KouenDesign.Radius.badge))
                } else {
                    Text("General page / artifact comment")
                        .font(KouenDesign.Typography.SUI.caption)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: KouenDesign.Spacing.sm) {
                    TextField("Add comment for the AI agent…", text: $commentText, axis: .vertical)
                        .font(KouenDesign.Typography.SUI.body)
                        .lineLimit(1...3)
                        .textFieldStyle(.roundedBorder)
                        .focused($composerFocused)
                        .onSubmit { submitComment() }
                    Button("Add") { submitComment() }
                        .disabled(isSending || commentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(.horizontal, KouenDesign.Spacing.md)
        .padding(.bottom, KouenDesign.Spacing.sm)
        .disabled(isSending)
        .onAppear {
            if draft.composerSelection != nil { composerFocused = true }
        }
        .onChange(of: draft.composerSelection) { _, selection in
            if selection != nil { composerFocused = true }
        }
    }

    private func metadataLabel(url: String, heading: String?, selector: String?) -> String {
        var parts: [String] = []
        if let heading, !heading.isEmpty { parts.append(heading) }
        if let selector, !selector.isEmpty { parts.append(selector) }
        if let parsed = URL(string: url), let host = parsed.host {
            let path = parsed.path
            parts.append(path.isEmpty || path == "/" ? host : host + path)
        } else if !url.isEmpty {
            parts.append(url)
        }
        return parts.joined(separator: " · ")
    }

    private func submitComment() {
        let trimmed = commentText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onAdd(trimmed)
        commentText = ""
    }
}
