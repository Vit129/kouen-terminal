import SwiftUI

/// Rescans project folders and worktrees; a check mark says that it finished.
struct RefreshProjectsButton: View {
    let identifier: String
    let refresh: () async -> Void

    @State private var isRefreshing = false
    @State private var isDone = false

    var body: some View {
        Button {
            guard !isRefreshing else { return }
            isDone = false
            isRefreshing = true
            Task {
                await refresh()
                isDone = true
                isRefreshing = false
            }
        } label: {
            Group {
                if isRefreshing {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: isDone ? "checkmark" : "arrow.clockwise")
                        .font(KouenDesign.Typography.SUI.caption)
                        .foregroundStyle(Color(nsColor: KouenDesign.chrome.textSecondary))
                }
            }
            .frame(width: 14, height: 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isRefreshing)
        .help("Refresh projects and worktrees")
        .accessibilityLabel("Refresh projects and worktrees")
        .accessibilityValue(isRefreshing ? "Refreshing" : (isDone ? "Refreshed" : ""))
        .accessibilityIdentifier(identifier)
        .task(id: isDone) {
            guard isDone else { return }
            // Cancelled when the button goes away or is pressed again.
            guard (try? await Task.sleep(for: .seconds(2))) != nil else { return }
            isDone = false
        }
    }
}
