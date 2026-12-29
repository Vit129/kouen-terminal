import SwiftUI
import KouenCore
import KouenIPC

@MainActor
struct NeedYouPanelView: View {
    static let estimatedWidth: CGFloat = 112

    var model: NeedYouModel
    /// Keeps the button in place, dimmed, when nothing needs the user.
    var isAlwaysShown = false

    var body: some View {
        if isAlwaysShown || !model.items.isEmpty {
            let count = model.items.count
            let hasError = model.items.contains { $0.status == .error }
            let accentColor = Color(nsColor: count == 0 ? KouenDesign.chrome.textTertiary
                : hasError ? KouenDesign.chrome.danger : KouenDesign.chrome.waiting)
            let label = "\(count) need you"

            Button {
                model.setPopoverPresented(!model.isPopoverPresented)
            } label: {
                HStack(spacing: KouenDesign.Spacing.xs) {
                    if count > 0 {
                        Circle()
                            .fill(accentColor)
                            .frame(width: KouenDesign.Spacing.sm, height: KouenDesign.Spacing.sm)
                    }
                    Text(label)
                        .font(KouenDesign.Typography.SUI.badge)
                        .monospacedDigit()
                        .lineLimit(1)
                }
                .foregroundStyle(accentColor)
                .padding(.horizontal, KouenDesign.Spacing.md)
                .padding(.vertical, KouenDesign.Spacing.xs)
                .background(
                    RoundedRectangle(cornerRadius: KouenDesign.Radius.capsule, style: .continuous)
                        .fill(accentColor.opacity(KouenDesign.chrome.isDark ? 0.14 : 0.10))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: KouenDesign.Radius.capsule, style: .continuous)
                        .stroke(accentColor.opacity(0.35), lineWidth: 1)
                )
                .fixedSize()
            }
            .buttonStyle(.plain)
            .help("Agents waiting for you or failed (oldest first)")
            .accessibilityLabel(label)
            .accessibilityIdentifier("need_you_pill")
            .popover(
                isPresented: Binding(
                    get: { model.isPopoverPresented },
                    set: { model.setPopoverPresented($0) }
                ),
                arrowEdge: .bottom
            ) {
                NeedYouPopoverContent(model: model)
            }
        }
    }
}

@MainActor
private struct NeedYouPopoverContent: View {
    var model: NeedYouModel

    var body: some View {
        let c = KouenDesign.chrome
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("\(model.items.count) need you")
                    .font(KouenDesign.Typography.SUI.bodyStrong)
                    .foregroundStyle(Color(nsColor: c.textPrimary))
                Spacer()
                Text("Oldest first")
                    .font(KouenDesign.Typography.SUI.caption)
                    .foregroundStyle(Color(nsColor: c.textTertiary))
            }
            .padding(.horizontal, KouenDesign.Spacing.lg)
            .padding(.vertical, KouenDesign.Spacing.md)

            Rectangle()
                .fill(Color(nsColor: c.border))
                .frame(height: 1)

            if model.items.isEmpty {
                Text("No agent is waiting or has failed.")
                    .font(KouenDesign.Typography.SUI.caption)
                    .foregroundStyle(Color(nsColor: c.textSecondary))
                    .padding(KouenDesign.Spacing.lg)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: KouenDesign.Spacing.md) {
                        ForEach(model.items) { item in
                            NeedYouRowView(
                                item: item,
                                state: model.state(for: item),
                                isDirty: model.isDirty(for: item),
                                ageText: NeedYouLogic.formatAge(since: item.lastActivityAt, now: model.now()),
                                onOpen: { model.open(item) },
                                onOpenChanges: { model.openChanges(item) },
                                onAllow: {
                                    Task { @MainActor in
                                        await model.respond(to: item, allow: true)
                                    }
                                },
                                onDeny: {
                                    Task { @MainActor in
                                        await model.respond(to: item, allow: false)
                                    }
                                }
                            )
                        }
                    }
                    .padding(KouenDesign.Spacing.lg)
                }
                .frame(maxHeight: 420)
            }
        }
        .frame(width: 380)
        .background(Color(nsColor: c.terminalBackground))
    }
}

@MainActor
private struct NeedYouRowView: View {
    let item: NeedYouItem
    let state: NeedYouModel.EntryState
    let isDirty: Bool?
    let ageText: String?
    let onOpen: () -> Void
    let onOpenChanges: () -> Void
    let onAllow: () -> Void
    let onDeny: () -> Void

    var body: some View {
        let c = KouenDesign.chrome
        let statusColor = Color(nsColor: item.status == .error ? c.danger : c.waiting)
        let reason = NeedYouLogic.reasonLabel(status: item.status, hasPrompt: state.prompt != nil)

        VStack(alignment: .leading, spacing: KouenDesign.Spacing.sm) {
            HStack(spacing: KouenDesign.Spacing.sm) {
                Circle()
                    .fill(statusColor)
                    .frame(width: KouenDesign.Spacing.sm, height: KouenDesign.Spacing.sm)

                Text(item.name)
                    .font(KouenDesign.Typography.SUI.bodyStrong)
                    .foregroundStyle(Color(nsColor: c.textPrimary))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Text(reason)
                    .font(KouenDesign.Typography.SUI.caption)
                    .foregroundStyle(Color(nsColor: c.textSecondary))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                Spacer(minLength: KouenDesign.Spacing.sm)

                if let ageText {
                    Text(ageText)
                        .font(KouenDesign.Typography.SUI.caption)
                        .foregroundStyle(Color(nsColor: c.textTertiary))
                }
            }

            if let projectAndBranch = item.projectAndBranch {
                Text(projectAndBranch)
                    .font(KouenDesign.Typography.SUI.caption)
                    .foregroundStyle(Color(nsColor: c.textSecondary))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if let notificationText = item.notificationText {
                Text(notificationText)
                    .font(KouenDesign.Typography.SUI.caption)
                    .foregroundStyle(Color(nsColor: c.textPrimary))
                    .fixedSize(horizontal: false, vertical: true)
            }

            screenBlock(chrome: c)

            if let notice = state.notice {
                Text(notice)
                    .font(KouenDesign.Typography.SUI.caption)
                    .foregroundStyle(Color(nsColor: c.waiting))
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: KouenDesign.Spacing.sm) {
                Button("Open terminal", action: onOpen)
                    .buttonStyle(NeedYouSecondaryButtonStyle())

                if NeedYouLogic.shouldShowChangesButton(
                    isSessionFirstLayout: SidebarSessionRowMenu.sessionFirstAtLaunch,
                    isDirty: isDirty
                ) {
                    Button("Changes", action: onOpenChanges)
                        .buttonStyle(NeedYouSecondaryButtonStyle())
                }

                Spacer()

                if state.prompt != nil {
                    Button("Deny", action: onDeny)
                        .buttonStyle(NeedYouSecondaryButtonStyle())
                        .disabled(state.isSending)

                    Button("Allow", action: onAllow)
                        .buttonStyle(NeedYouAllowButtonStyle())
                        .disabled(state.isSending)
                }
            }
        }
        .padding(KouenDesign.Spacing.md)
        .background(
            RoundedRectangle(cornerRadius: KouenDesign.Radius.card, style: .continuous)
                .fill(Color(nsColor: c.surfaceElevated))
        )
        .overlay(
            RoundedRectangle(cornerRadius: KouenDesign.Radius.card, style: .continuous)
                .stroke(Color(nsColor: c.borderStrong), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func screenBlock(chrome c: KouenChromePalette) -> some View {
        if item.surfaceID == nil {
            Text(NeedYouLogic.ambiguousPaneMessage)
                .font(KouenDesign.Typography.SUI.caption)
                .foregroundStyle(Color(nsColor: c.textSecondary))
                .fixedSize(horizontal: false, vertical: true)
        } else if state.loadState == .unreadable {
            Text(NeedYouLogic.unreadableMessage)
                .font(KouenDesign.Typography.SUI.caption)
                .foregroundStyle(Color(nsColor: c.textSecondary))
        } else if state.loadState == .loading && state.screenLines.isEmpty {
            Text("Reading terminal…")
                .font(KouenDesign.Typography.SUI.caption)
                .foregroundStyle(Color(nsColor: c.textTertiary))
        } else if !state.screenLines.isEmpty {
            Text(state.screenLines.joined(separator: "\n"))
                .font(KouenDesign.Typography.SUI.rowMeta)
                .foregroundStyle(Color(nsColor: c.textPrimary))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(KouenDesign.Spacing.sm)
                .background(
                    RoundedRectangle(cornerRadius: KouenDesign.Radius.pill, style: .continuous)
                        .fill(Color(nsColor: c.terminalBackground))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: KouenDesign.Radius.pill, style: .continuous)
                        .stroke(Color(nsColor: c.border), lineWidth: 1)
                )
                .textSelection(.enabled)
        }
    }
}

@MainActor
private struct NeedYouSecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        let c = KouenDesign.chrome
        configuration.label
            .font(KouenDesign.Typography.SUI.caption)
            .foregroundStyle(Color(nsColor: c.textPrimary))
            .padding(.horizontal, KouenDesign.Spacing.md)
            .padding(.vertical, KouenDesign.Spacing.xs)
            .background(
                RoundedRectangle(cornerRadius: KouenDesign.Radius.control, style: .continuous)
                    .fill(Color(nsColor: configuration.isPressed ? c.iconHoverFill : c.terminalBackground))
            )
            .overlay(
                RoundedRectangle(cornerRadius: KouenDesign.Radius.control, style: .continuous)
                    .stroke(Color(nsColor: c.borderStrong), lineWidth: 1)
            )
            .opacity(configuration.isPressed ? 0.85 : 1)
    }
}

@MainActor
private struct NeedYouAllowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        let c = KouenDesign.chrome
        let fill = Color(nsColor: c.accent)
        configuration.label
            .font(KouenDesign.Typography.SUI.caption)
            .foregroundStyle(Color(nsColor: c.terminalBackground))
            .padding(.horizontal, KouenDesign.Spacing.md)
            .padding(.vertical, KouenDesign.Spacing.xs)
            .background(
                RoundedRectangle(cornerRadius: KouenDesign.Radius.control, style: .continuous)
                    .fill(fill.opacity(configuration.isPressed ? 0.80 : 1))
            )
    }
}
