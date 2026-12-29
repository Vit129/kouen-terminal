import KouenCore
import SwiftUI

/// One file's diff: its name, then its lines with added and removed ones tinted.
struct ReviewFileDiffView: View {
    let file: ReviewDiff.File
    @SwiftUI.Binding var selectedLine: ReviewDiff.Line?
    @SwiftUI.Binding var selectedRangeEnd: ReviewDiff.Line?
    let isSelected: (ReviewDiff.Line) -> Bool
    let open: () -> Void

    var body: some View {
        let c = KouenDesign.chrome
        let lines = file.lines
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: KouenDesign.Spacing.xs) {
                Text(file.name)
                    .font(KouenDesign.Typography.SUI.bodyStrong)
                    .foregroundStyle(Color(c.textPrimary))
                    .layoutPriority(1)
                Text(file.folder)
                    .font(KouenDesign.Typography.SUI.caption)
                    .foregroundStyle(Color(c.textTertiary))
                    .truncationMode(.head)
                Spacer(minLength: KouenDesign.Spacing.xs)
                Button(action: open) { Image(systemName: "doc.text") }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color(c.textSecondary))
                    .help("Open in file preview")
                    .accessibilityLabel("Open \(file.path) in file preview")
            }
            .lineLimit(1)
            .padding(.horizontal, KouenDesign.Spacing.md)
            .padding(.vertical, KouenDesign.Spacing.sm)

            ScrollView {
                if lines.isEmpty {
                    Text(file.patch.isEmpty ? "No textual diff" : file.patch)
                        .font(KouenDesign.Typography.SUI.rowMeta)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(KouenDesign.Spacing.md)
                } else {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(lines) { line in row(line) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func row(_ line: ReviewDiff.Line) -> some View {
        let c = KouenDesign.chrome
        let tint: Color? = switch line.text.first {
        case "+": KouenDesign.Colors.SUI.success
        case "-": KouenDesign.Colors.SUI.error
        default: nil
        }
        return Button {
            if NSEvent.modifierFlags.contains(.shift), selectedLine?.hunk == line.hunk {
                selectedRangeEnd = line
            } else {
                // A second click clears the selection, which lets live updates resume.
                selectedLine = selectedLine == line && selectedRangeEnd == nil ? nil : line
                selectedRangeEnd = nil
            }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: KouenDesign.Spacing.sm) {
                Text("\(line.line)")
                    .foregroundStyle(Color(c.textTertiary))
                    .frame(width: 40, alignment: .trailing)
                Text(line.text.prefix(1))
                    .foregroundStyle(tint ?? Color(c.textPrimary))
                Text(line.text.dropFirst())
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(Color(c.textPrimary))
            }
            .font(KouenDesign.Typography.SUI.rowMeta)
            .padding(.vertical, 1)
            .padding(.trailing, KouenDesign.Spacing.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isSelected(line) ? Color(c.rowSelectedFill) : .clear)
            .background(tint?.opacity(0.18) ?? .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Click to comment. Shift-click to select a range.")
    }
}
