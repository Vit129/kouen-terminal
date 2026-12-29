import KouenCore
import SwiftUI

/// The lines of a diff with the added and removed ones tinted, as Changes and Files both show them.
struct DiffLinesView: View {
    let lines: [ReviewDiff.Line]
    /// Opens at the first change instead of the first line, for a whole file.
    var startsAtFirstChange = false
    var isSelected: (ReviewDiff.Line) -> Bool = { _ in false }
    /// What a click on the line does; nil when it cannot be commented on.
    var action: (ReviewDiff.Line) -> (() -> Void)? = { _ in nil }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(lines) { line in
                        if let action = action(line) {
                            Button(action: action) { row(line) }
                                .buttonStyle(.plain)
                                .help("Click to comment. Shift-click to select a range.")
                        } else {
                            row(line).textSelection(.enabled)
                        }
                    }
                }
            }
            .onAppear {
                guard startsAtFirstChange, let change = lines.first(where: { !$0.text.hasPrefix(" ") }) else { return }
                proxy.scrollTo(change.id, anchor: .center)
            }
        }
    }

    private func row(_ line: ReviewDiff.Line) -> some View {
        let c = KouenDesign.chrome
        let tint: Color? = switch line.text.first {
        case "+": KouenDesign.Colors.SUI.success
        case "-": KouenDesign.Colors.SUI.error
        default: nil
        }
        return HStack(alignment: .firstTextBaseline, spacing: KouenDesign.Spacing.sm) {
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
}
