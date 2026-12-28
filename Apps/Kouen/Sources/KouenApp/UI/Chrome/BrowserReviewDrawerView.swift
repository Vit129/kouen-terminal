import KouenIPC
import SwiftUI

struct BrowserReviewDrawerView: View {
    let paneID: PaneID
    @Bindable var draft: BrowserReviewDraft
    let isSending: Bool
    let isElementPickerActive: Bool
    let statusMessage: String
    let onToggleElementPicker: () -> Void
    let onEditDOMStyles: () -> Void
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
                    onEditDOMStyles: onEditDOMStyles,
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
            Button {
                onToggleElementPicker()
            } label: {
                Label(isElementPickerActive ? "Picking…" : "Pick Element", systemImage: "cursorarrow.square")
            }
            .buttonStyle(.borderless)
            .font(KouenDesign.Typography.SUI.caption)
            .foregroundStyle(isElementPickerActive ? Color.accentColor : .secondary)
            .help("Click any DOM element (including inside nested iframes) to pin it as a comment")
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
                            HStack(spacing: KouenDesign.Spacing.xs) {
                                if note.isElementPin {
                                    Text("DOM")
                                        .font(KouenDesign.Typography.SUI.badge)
                                        .foregroundStyle(Color.accentColor)
                                        .padding(.horizontal, KouenDesign.Spacing.xs)
                                        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: KouenDesign.Radius.badge))
                                }
                                let meta = browserReviewMetadataLabel(url: note.url, heading: note.heading, selector: note.selector)
                                if !meta.isEmpty {
                                    Text(meta)
                                        .font(KouenDesign.Typography.SUI.badge)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            if !note.quote.isEmpty {
                                Text(note.quote)
                                    .font(KouenDesign.Typography.SUI.rowMeta)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            if let css = note.cssDiff, !css.isEmpty {
                                Text(css.contains("/* was:") ? "CSS diff attached" : "CSS styles attached")
                                    .font(KouenDesign.Typography.SUI.badge)
                                    .foregroundStyle(.secondary)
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

    private func refreshTargets() {
        let updated = DocumentReviewTargetResolver.targets(
            in: SessionCoordinator.shared.snapshot,
            owner: .browserPane(paneID)
        )
        if updated != liveTargets { liveTargets = updated }
    }
}

private func browserReviewMetadataLabel(url: String, heading: String?, selector: String?) -> String {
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

/// Isolated composer view so typing never re-evaluates `notesListView`.
private struct BrowserCommentComposer: View {
    @Bindable var draft: BrowserReviewDraft
    let isSending: Bool
    let onEditDOMStyles: () -> Void
    let onAdd: (String) -> Void

    @State private var commentText = ""
    @FocusState private var composerFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: KouenDesign.Spacing.xs) {
            if let selection = draft.composerSelection {
                HStack(spacing: KouenDesign.Spacing.xs) {
                    if selection.isElementPin {
                        Text("DOM")
                            .font(KouenDesign.Typography.SUI.badge)
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, KouenDesign.Spacing.xs)
                            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: KouenDesign.Radius.badge))
                    }
                    let meta = browserReviewMetadataLabel(url: selection.url, heading: selection.heading, selector: selection.selector)
                    if !meta.isEmpty {
                        Text(meta)
                            .font(KouenDesign.Typography.SUI.badge)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    if selection.styles != nil {
                        Button("Edit CSS") {
                            onEditDOMStyles()
                        }
                        .buttonStyle(.borderless)
                        .font(KouenDesign.Typography.SUI.caption)
                    }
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
                } else if !selection.isElementPin {
                    Text("General page / artifact comment")
                        .font(KouenDesign.Typography.SUI.caption)
                        .foregroundStyle(.secondary)
                }
                if let html = selection.htmlSnippet, selection.isElementPin, !html.isEmpty {
                    Text(html)
                        .font(KouenDesign.Typography.SUI.rowMeta)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, KouenDesign.Spacing.sm)
                        .padding(.vertical, KouenDesign.Spacing.xxs)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: KouenDesign.Radius.badge))
                }
                if let css = selection.cssDiff, !css.isEmpty {
                    Text(css.contains("/* was:") ? "Updated CSS diff will be attached to this note." : "Computed CSS snapshot will be attached.")
                        .font(KouenDesign.Typography.SUI.badge)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: KouenDesign.Spacing.sm) {
                    TextField(selection.isElementPin ? "Describe the UI/layout change for AI…" : "Add comment for the AI agent…", text: $commentText, axis: .vertical)
                        .font(KouenDesign.Typography.SUI.body)
                        .lineLimit(1...3)
                        .textFieldStyle(.roundedBorder)
                        .focused($composerFocused)
                        .onSubmit { submitComment() }
                    Button("Add") { submitComment() }
                        .disabled(isSending || (commentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && selection.cssDiff == nil))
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
        guard !trimmed.isEmpty || draft.composerSelection?.cssDiff != nil else { return }
        onAdd(trimmed)
        commentText = ""
    }
}
