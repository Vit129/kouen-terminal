import KouenCore
import SwiftUI

/// "12 similar runs" under a row that stands for repeated runs of the same job.
struct HistoryRunsButton: View {
    let count: Int
    let isShown: Bool
    let action: () -> Void

    var body: some View {
        if count > 0 {
            Button(action: action) {
                Label(isShown ? "Hide \(count) similar" : "\(count) similar \(count == 1 ? "run" : "runs")",
                      systemImage: isShown ? "chevron.down" : "chevron.right")
                    .font(KouenDesign.Typography.SUI.caption)
                    .foregroundStyle(Color(nsColor: KouenDesign.chrome.textTertiary))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("btn_similarRuns_history")
        }
    }
}
