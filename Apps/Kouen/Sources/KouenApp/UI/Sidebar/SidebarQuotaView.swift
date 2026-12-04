import AppKit
import SwiftUI

struct SidebarQuotaView: View {
    let poller: AgentQuotaPoller
    let chromeEpoch: Int
    let onOpenDashboard: () -> Void

    var body: some View {
        let _ = chromeEpoch
        let providers = poller.enabledProviders
        if !providers.isEmpty {
            HStack(spacing: KouenDesign.Spacing.xs) {
                ForEach(providers) { provider in
                    QuotaPillButton(
                        provider: provider,
                        chromeEpoch: chromeEpoch,
                        onOpenDashboard: onOpenDashboard
                    )
                }
            }
            .lineLimit(1)
        }
    }
}

private struct QuotaPillButton: View {
    let provider: AgentQuotaSnapshot.Provider
    let chromeEpoch: Int
    let onOpenDashboard: () -> Void
    @State private var isHovered = false

    private func statusColor(palette: KouenChromePalette) -> Color {
        switch provider.status {
        case .ok:
            return KouenDesign.Colors.SUI.success
        case .low:
            return KouenDesign.Colors.SUI.warning
        case .critical:
            return KouenDesign.Colors.SUI.error
        case .stale, .unknown:
            return Color(nsColor: palette.textTertiary)
        }
    }

    var body: some View {
        let _ = chromeEpoch
        let palette = KouenDesign.chrome
        let color = statusColor(palette: palette)

        Button(action: onOpenDashboard) {
            HStack(spacing: 3) {
                if let kind = provider.agentKind {
                    Image(nsImage: AgentIconRenderer.templateOrMonogramImage(for: kind, size: 11))
                        .renderingMode(.template)
                    Text(provider.percentText)
                } else {
                    Text(provider.pillText)
                }
            }
                .font(KouenDesign.Typography.SUI.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(color)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, KouenDesign.Spacing.sm)
                .padding(.vertical, KouenDesign.Spacing.xxs)
                .background(
                    color.opacity(isHovered ? 0.24 : 0.14),
                    in: RoundedRectangle(cornerRadius: KouenDesign.Radius.badge, style: .continuous)
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(provider.tooltipText())
    }
}
