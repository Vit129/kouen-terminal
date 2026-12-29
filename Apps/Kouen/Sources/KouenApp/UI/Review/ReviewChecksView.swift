import KouenIPC
import SwiftUI

/// The Checks section: failed checks and unresolved review threads of the branch's pull request.
struct ReviewChecksView: View {
    let cwd: String
    let draft: ReviewDraft

    @State private var root: String?
    @State private var targets: [ReviewAgentTarget] = []
    @State private var status = ""

    var body: some View {
        ScrollView {
            if let root {
                PRFeedbackContent(root: root, model: draft.prFeedback, targets: targets)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(KouenDesign.Spacing.md)
            } else {
                Text(status)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(KouenDesign.Spacing.md)
            }
        }
        .task {
            do {
                let found = try await ReviewDiff.worktreeRoot(cwd: cwd)
                root = found
                targets = ReviewAgentTarget.idle(in: found)
                if draft.prFeedback.snapshot == nil { await draft.prFeedback.refresh(root: found) }
            } catch {
                status = error.localizedDescription
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NotificationBus.shared.snapshotChanged)) { _ in
            guard let root else { return }
            let updated = ReviewAgentTarget.idle(in: root)
            if targets != updated { targets = updated }
        }
    }
}
