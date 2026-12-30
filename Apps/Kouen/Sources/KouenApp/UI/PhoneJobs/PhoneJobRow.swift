import KouenCore
import KouenIPC
import SwiftUI

/// A phone job in the sidebar: under the session that runs it, or in the list of the jobs without one.
struct PhoneJobRow: View {
    let job: PhoneJob
    let isUnderSession: Bool
    let isSelected: Bool
    let onSelect: () -> Void

    @State private var isHovered = false

    var body: some View {
        let c = KouenDesign.chrome
        Button(action: onSelect) {
            HStack(spacing: KouenDesign.Spacing.sm) {
                Image(nsImage: AgentIconRenderer.templateOrMonogramImage(for: job.agent, size: 12))
                    .renderingMode(.template)
                    .foregroundStyle(Color(nsColor: NSColor.fromHex(SessionCoordinator.shared.settings.agentColorHex(for: job.agent)) ?? c.textSecondary))
                    .opacity(NeedsUserMark.iconOpacity(for: job.isWorking ? .running : .idle))
                VStack(alignment: .leading, spacing: 1) {
                    Text(job.title)
                        .font(KouenDesign.Typography.SUI.body)
                        .foregroundStyle(Color(nsColor: isSelected || isHovered ? c.textPrimary : c.textSecondary))
                    Text(PhoneJobText.detail(job))
                        .font(KouenDesign.Typography.SUI.caption2)
                        .foregroundStyle(Color(nsColor: c.textTertiary))
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "iphone")
                    .font(KouenDesign.Typography.SUI.caption2)
                    .foregroundStyle(Color(nsColor: c.textTertiary))
            }
            .padding(.horizontal, KouenDesign.Spacing.md)
            .padding(.vertical, KouenDesign.Spacing.xs)
            .background {
                let shape = RoundedRectangle(cornerRadius: KouenDesign.Radius.card, style: .continuous)
                if isSelected {
                    shape.fill(Color(nsColor: c.accent).opacity(c.isDark ? 0.24 : 0.18))
                        .overlay(shape.stroke(Color(nsColor: c.accent).opacity(0.85), lineWidth: 1))
                } else if isHovered {
                    shape.fill(Color(nsColor: c.rowHoverFill))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.leading, KouenDesign.horizontalInset + (isUnderSession ? KouenDesign.Spacing.xxl + KouenDesign.Spacing.md : 0))
        .padding(.trailing, KouenDesign.horizontalInset)
        .onHover { isHovered = $0 }
        .help(PhoneJobText.help(job))
        .accessibilityLabel("\(job.title), \(PhoneJobText.origin(job)), \(PhoneJobText.status(job))")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("btn_phoneJob-\(job.id)_projectsSidebar")
    }
}

struct PhoneJobsHeaderRow: View {
    var body: some View {
        Text("From your phone")
            .font(KouenDesign.Typography.SUI.sectionLabel)
            .foregroundStyle(Color(nsColor: KouenDesign.chrome.textSecondary))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, KouenDesign.horizontalInset)
            .padding(.top, KouenDesign.Spacing.md)
            .padding(.bottom, KouenDesign.Spacing.xs)
            .accessibilityAddTraits(.isHeader)
    }
}
