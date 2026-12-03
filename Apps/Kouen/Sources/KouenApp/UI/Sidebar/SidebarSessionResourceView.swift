import SwiftUI

struct SidebarSessionResourceView: View {
    let summary: SessionResourceSummary
    let textTertiary: NSColor

    var body: some View {
        Text(summary.labelText)
            .font(KouenDesign.Typography.SUI.caption2.monospacedDigit())
            .foregroundStyle(summary.isWarning
                ? KouenDesign.Colors.SUI.warning
                : Color(nsColor: textTertiary))
            .lineLimit(1)
            .fixedSize()
            .help(summary.tooltipText)
    }
}
