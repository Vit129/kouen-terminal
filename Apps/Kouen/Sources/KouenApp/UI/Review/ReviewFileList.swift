import KouenCore
import SwiftUI

/// Every changed file: a check when viewed, its name and folder, and its added and removed lines.
struct ReviewFileList: View {
    let files: [ReviewDiff.File]
    let viewed: ReviewViewedFiles
    let selectedID: String?
    let select: (ReviewDiff.File) -> Void
    let open: (ReviewDiff.File) -> Void

    static let rowHeight: CGFloat = 24

    var body: some View {
        // A file that is both staged and unstaged is listed twice; only then is the kind needed.
        let repeated = Set(Dictionary(grouping: files, by: \.path).filter { $0.value.count > 1 }.keys)
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(files) { row($0, showsKind: repeated.contains($0.path)).id($0.id) }
                }
                .padding(KouenDesign.Spacing.xs)
            }
            .onChange(of: selectedID) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
    }

    private func row(_ file: ReviewDiff.File, showsKind: Bool) -> some View {
        let c = KouenDesign.chrome
        let isViewed = viewed.contains(file)
        return Button { select(file) } label: {
            HStack(spacing: KouenDesign.Spacing.xs) {
                Image(systemName: "checkmark")
                    .font(KouenDesign.Typography.SUI.caption2)
                    .foregroundStyle(KouenDesign.Colors.SUI.success)
                    .opacity(isViewed ? 1 : 0)
                    .accessibilityHidden(true)
                Text(file.name)
                    .foregroundStyle(Color(c.textPrimary))
                    .truncationMode(.middle)
                    .layoutPriority(1)
                Text(showsKind ? "\(file.folder) \(file.kind.rawValue)" : file.folder)
                    .foregroundStyle(Color(c.textTertiary))
                    .truncationMode(showsKind ? .tail : .head)
                Spacer(minLength: KouenDesign.Spacing.xs)
                ReviewLineCounts(file: file)
            }
            .lineLimit(1)
            .font(KouenDesign.Typography.SUI.body)
            .padding(.horizontal, KouenDesign.Spacing.xs)
            .frame(height: Self.rowHeight)
            .background(
                file.id == selectedID ? Color(c.rowSelectedFill) : .clear,
                in: RoundedRectangle(cornerRadius: KouenDesign.Radius.badge, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(file.path) (\(file.kind.rawValue))")
        .accessibilityLabel("\(file.path), \(file.kind.rawValue)\(isViewed ? ", viewed" : "")")
        .accessibilityAddTraits(file.id == selectedID ? .isSelected : [])
        .contextMenu { Button("Open in File Preview") { open(file) } }
    }
}

struct ReviewLineCounts: View {
    let file: ReviewDiff.File

    var body: some View {
        HStack(spacing: KouenDesign.Spacing.xs) {
            Text("+\(file.additions)").foregroundStyle(KouenDesign.Colors.SUI.success)
            Text("−\(file.deletions)").foregroundStyle(KouenDesign.Colors.SUI.error)
        }
        .font(KouenDesign.Typography.SUI.rowMeta)
        .fixedSize()
    }
}

extension ReviewDiff.File {
    var name: String { (path as NSString).lastPathComponent }
    var folder: String { (path as NSString).deletingLastPathComponent }
}
