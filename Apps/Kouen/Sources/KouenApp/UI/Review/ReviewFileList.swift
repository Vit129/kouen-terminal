import KouenCore
import SwiftUI

/// Every changed file with its added and removed line counts, above the diff.
struct ReviewFileList: View {
    let files: [ReviewDiff.File]
    let selectedID: String?
    let select: (ReviewDiff.File) -> Void
    let open: (ReviewDiff.File) -> Void

    private static let rowHeight: CGFloat = 24
    private static let maxVisibleRows = 8

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(files) { row($0).id($0.id) }
                }
            }
            .frame(height: Self.rowHeight * CGFloat(min(files.count, Self.maxVisibleRows)))
            .onChange(of: selectedID) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
    }

    private func row(_ file: ReviewDiff.File) -> some View {
        HStack(spacing: 8) {
            Button { select(file) } label: {
                HStack(spacing: 8) {
                    Text(file.path).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    Text(file.kind.rawValue).foregroundStyle(.secondary)
                    Text("+\(file.additions)").foregroundStyle(.green)
                    Text("−\(file.deletions)").foregroundStyle(.red)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .accessibilityAddTraits(file.id == selectedID ? .isSelected : [])
            Button { open(file) } label: { Image(systemName: "doc.text") }
                .help("Open in file preview")
                .accessibilityLabel("Open \(file.path) in file preview")
        }
        .buttonStyle(.plain)
        .font(.system(.caption, design: .monospaced))
        .padding(.horizontal, 8)
        .frame(height: Self.rowHeight)
        .background(file.id == selectedID ? Color(KouenDesign.chrome.rowSelectedFill) : .clear)
    }
}
