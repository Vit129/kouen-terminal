import SwiftUI

/// Shown beside the file tree while no file is open.
struct NoOpenFileView: View {
    var body: some View {
        Text("Select a file to open it here.")
            .font(KouenDesign.Typography.SUI.body)
            .foregroundStyle(Color(KouenDesign.chrome.textSecondary))
            .multilineTextAlignment(.center)
            .padding(KouenDesign.Spacing.lg)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
