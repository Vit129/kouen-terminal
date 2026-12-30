import KouenCore
import SwiftUI

/// What a phone job said, read-only, where the terminal of a session stands.
struct PhoneJobConversationView: View {
    let model: PhoneJobConversationModel
    let onContinue: (PhoneJob) -> Void
    let onOpenFile: (String) -> Void
    let onClose: () -> Void

    var body: some View {
        let c = KouenDesign.chrome
        VStack(spacing: 0) {
            header
            Rectangle().fill(Color(nsColor: c.border)).frame(height: 1)
            if let conversation = model.conversation {
                messages(conversation)
            } else {
                Text(model.isUnreadable ? "This Mac has no readable transcript of this job." : "Loading…")
                    .font(KouenDesign.Typography.SUI.body)
                    .foregroundStyle(Color(nsColor: c.textSecondary))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(nsColor: c.terminalBackground))
        .task { await model.follow() }
        .accessibilityIdentifier("view_phoneJobConversation")
    }

    private var header: some View {
        let c = KouenDesign.chrome
        let files = model.conversation?.changedFiles ?? []
        return HStack(spacing: KouenDesign.Spacing.md) {
            VStack(alignment: .leading, spacing: KouenDesign.Spacing.xxs) {
                Text(model.job.title)
                    .font(KouenDesign.Typography.SUI.rowTitle)
                    .foregroundStyle(Color(nsColor: c.textPrimary))
                Text("\(PhoneJobText.detail(model.job, showsFolder: true)) · read-only")
                    .font(KouenDesign.Typography.SUI.caption)
                    .foregroundStyle(Color(nsColor: c.textSecondary))
            }
            .lineLimit(1)
            .help(PhoneJobText.help(model.job))
            Spacer(minLength: KouenDesign.Spacing.md)
            if !files.isEmpty {
                Menu(files.count == 1 ? "1 changed file" : "\(files.count) changed files") {
                    ForEach(files, id: \.self) { path in
                        Button(KouenDesign.shortenPath(path)) { onOpenFile(path) }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityIdentifier("menu_changedFiles_phoneJob")
            }
            Button("Continue here") { onContinue(model.job) }
                .help(model.job.agent == .claudeCode
                    ? "Opens a copy of this conversation in a terminal, which takes its place in the sidebar; the phone keeps the original"
                    : "Opens this conversation in a terminal")
                .accessibilityIdentifier("btn_continueHere_phoneJob")
            Button("Close", systemImage: "xmark", action: onClose)
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .help("Back to the terminal (Esc)")
                .accessibilityIdentifier("btn_close_phoneJob")
        }
        .padding(.horizontal, KouenDesign.Spacing.xl)
        .padding(.vertical, KouenDesign.Spacing.md)
    }

    private func messages(_ conversation: PhoneJobConversation) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: KouenDesign.Spacing.md) {
                if conversation.isPartial {
                    Text("Only the end of this long conversation is shown.")
                        .font(KouenDesign.Typography.SUI.caption)
                        .foregroundStyle(Color(nsColor: KouenDesign.chrome.textTertiary))
                }
                ForEach(conversation.items, id: \.id) { PhoneJobMessage(item: $0) }
            }
            .padding(KouenDesign.Spacing.xl)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.bottom)
    }
}

private struct PhoneJobMessage: View {
    let item: TranscriptItem

    var body: some View {
        let c = KouenDesign.chrome
        switch item.role {
        case .tool:
            Text([item.toolName, item.toolTarget].compactMap(\.self).joined(separator: "  "))
                .font(KouenDesign.Typography.SUI.rowMeta)
                .foregroundStyle(Color(nsColor: c.textTertiary))
                .lineLimit(1)
        case .user:
            Text(item.attachment == nil ? item.text : "[\(item.attachment ?? "")]")
                .font(KouenDesign.Typography.SUI.sidebarLabel)
                .foregroundStyle(Color(nsColor: c.textPrimary))
                .textSelection(.enabled)
                .padding(KouenDesign.Spacing.lg)
                .background(Color(nsColor: c.surfaceElevated), in: RoundedRectangle(cornerRadius: KouenDesign.Radius.card, style: .continuous))
                .frame(maxWidth: .infinity, alignment: .trailing)
        case .assistant:
            Text(Self.styled(item.text))
                .font(KouenDesign.Typography.SUI.sidebarLabel)
                .foregroundStyle(Color(nsColor: c.textPrimary))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Bold, code and links; headings and lists stay as they were written.
    private static func styled(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }
}
