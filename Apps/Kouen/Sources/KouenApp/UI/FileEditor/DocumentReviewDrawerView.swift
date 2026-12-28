import KouenIPC
import SwiftUI

struct DocumentReviewDrawerView: View {
    let filePath: String
    let owningTabID: TabID?
    let currentText: String
    let isDirty: Bool
    @Bindable var draft: DocumentReviewDraft
    let isSending: Bool
    let statusMessage: String
    let onAddOrReattach: (String) -> Void
    let onCancelComposing: () -> Void
    let onSend: (ReviewAgentTarget) async -> Void
    let onVisibilityChange: () -> Void

    @State private var liveTargets: [ReviewAgentTarget] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider()
            headerRow

            if draft.isComposing {
                DocumentCommentComposer(
                    draft: draft,
                    isSending: isSending,
                    onAddOrReattach: onAddOrReattach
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
        .onChange(of: draft.reattachingID) { _, _ in
            onVisibilityChange()
        }
        .onChange(of: draft.notes.count) { _, _ in
            onVisibilityChange()
        }
        .onChange(of: owningTabID) { _, _ in
            refreshTargets()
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
            Text("Document Comments")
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
                    let matchedLine = note.isGeneral ? nil : note.matchLine(in: currentText)
                    let isMatched = note.isGeneral || matchedLine != nil
                    HStack(alignment: .firstTextBaseline, spacing: KouenDesign.Spacing.sm) {
                        VStack(alignment: .leading, spacing: KouenDesign.Spacing.xxs) {
                            HStack(spacing: KouenDesign.Spacing.xs) {
                                Text(locationLabel(for: note, matchedLine: matchedLine, isMatched: isMatched))
                                    .font(KouenDesign.Typography.SUI.badge)
                                    .foregroundStyle(isMatched || note.resolved ? Color.secondary : KouenDesign.Colors.SUI.warning)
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
                        if !isMatched && !note.resolved {
                            Button("Reattach") {
                                draft.beginReattach(noteID: note.id)
                            }
                            .font(KouenDesign.Typography.SUI.caption)
                        }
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
            .disabled(isSending || isDirty || liveTargets.isEmpty || !draft.hasOpenNotes)
            .help(sendHelpText)

            if isDirty {
                Text("Save file before sending comments")
                    .font(KouenDesign.Typography.SUI.caption)
                    .foregroundStyle(KouenDesign.Colors.SUI.warning)
                    .lineLimit(1)
            } else if !statusMessage.isEmpty {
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

    private var sendHelpText: String {
        if isDirty { return "Save the file before sending comments so the agent reads the latest text." }
        if liveTargets.isEmpty { return "No idle agent found in this tab, session, or project." }
        return filePath
    }

    private func locationLabel(for note: DocumentReviewNote, matchedLine: Int?, isMatched: Bool) -> String {
        var parts: [String] = []
        if let heading = note.heading, !heading.isEmpty { parts.append(heading) }
        if note.isGeneral {
            parts.append("General")
        } else if let matchedLine {
            parts.append("L\(matchedLine)")
        } else if let oldLine = note.line {
            parts.append("L\(oldLine) (needs reattach)")
        } else {
            parts.append("Needs reattach")
        }
        return parts.joined(separator: " · ")
    }

    private func refreshTargets() {
        let updated: [ReviewAgentTarget]
        if let owningTabID {
            updated = DocumentReviewTargetResolver.targets(
                in: SessionCoordinator.shared.snapshot,
                owner: .tab(owningTabID)
            )
        } else {
            updated = []
        }
        if updated != liveTargets { liveTargets = updated }
    }
}

/// Isolated composer view so typing never re-evaluates `notesListView` or `matchLine(in:)`.
private struct DocumentCommentComposer: View {
    @Bindable var draft: DocumentReviewDraft
    let isSending: Bool
    let onAddOrReattach: (String) -> Void

    @State private var commentText = ""
    @FocusState private var composerFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: KouenDesign.Spacing.xs) {
            if draft.reattachingID != nil {
                Text("Select text in the Markdown preview and click the comment button (or selection pill) to reattach.")
                    .font(KouenDesign.Typography.SUI.caption)
                    .foregroundStyle(.secondary)
            } else if let selection = draft.composerSelection {
                if let heading = selection.heading, !heading.isEmpty {
                    Text(heading)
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
                    Text("General file comment")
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

    private func submitComment() {
        let trimmed = commentText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onAddOrReattach(trimmed)
        commentText = ""
    }
}
