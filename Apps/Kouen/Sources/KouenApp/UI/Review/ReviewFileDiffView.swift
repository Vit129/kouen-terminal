import KouenCore
import SwiftUI

/// One file's diff: its name, then its lines with added and removed ones tinted.
struct ReviewFileDiffView: View {
    let file: ReviewDiff.File
    let root: String
    @SwiftUI.Binding var showsWholeFile: Bool
    @SwiftUI.Binding var selectedLine: ReviewDiff.Line?
    @SwiftUI.Binding var selectedRangeEnd: ReviewDiff.Line?
    let isSelected: (ReviewDiff.Line) -> Bool
    let open: () -> Void

    @State private var whole: WholeFileDiff?
    @State private var wholeFileError: String?

    private struct WholeFileKey: Equatable {
        let isShown: Bool
        let patch: String
    }

    var body: some View {
        let c = KouenDesign.chrome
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
                if file.hasOldLines {
                    Picker("Lines to show", selection: $showsWholeFile) {
                        Text("Changes").tag(false)
                        Text("Whole file").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityIdentifier("picker_wholeFile_reviewChanges")
                }
                Button(action: open) { Image(systemName: "doc.text") }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color(c.textSecondary))
                    .help("Open in file preview")
                    .accessibilityLabel("Open \(file.path) in file preview")
            }
            .lineLimit(1)
            .padding(.horizontal, KouenDesign.Spacing.md)
            .padding(.vertical, KouenDesign.Spacing.sm)

            if showsWholeFile, let wholeFileError {
                Text(wholeFileError)
                    .font(KouenDesign.Typography.SUI.caption)
                    .foregroundStyle(Color(c.textSecondary))
                    .padding(.horizontal, KouenDesign.Spacing.md)
                    .padding(.bottom, KouenDesign.Spacing.xs)
            }
            lines
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: WholeFileKey(isShown: showsWholeFile, patch: file.patch)) { await loadWholeFile() }
    }

    @ViewBuilder
    private var lines: some View {
        if file.lines.isEmpty {
            ScrollView {
                Text(file.patch.isEmpty ? "No textual diff" : file.patch)
                    .font(KouenDesign.Typography.SUI.rowMeta)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(KouenDesign.Spacing.md)
            }
        } else if showsWholeFile, let whole {
            DiffLinesView(lines: whole.file.lines, startsAtFirstChange: true) { line in
                commentable(line, in: whole).map(isSelected) ?? false
            } action: { line in
                commentable(line, in: whole).map { line in { select(line) } }
            }
            .id("whole")
        } else {
            DiffLinesView(lines: file.lines, isSelected: isSelected) { line in { select(line) } }
        }
    }

    private func commentable(_ line: ReviewDiff.Line, in whole: WholeFileDiff) -> ReviewDiff.Line? {
        whole.sourcePatch == file.patch ? whole.commentable[line.id] : nil
    }

    private func select(_ line: ReviewDiff.Line) {
        if NSEvent.modifierFlags.contains(.shift), selectedLine?.hunk == line.hunk {
            selectedRangeEnd = line
        } else {
            // A second click clears the selection, which lets live updates resume.
            selectedLine = selectedLine == line && selectedRangeEnd == nil ? nil : line
            selectedRangeEnd = nil
        }
    }

    private func loadWholeFile() async {
        guard showsWholeFile, file.hasOldLines else { return }
        do {
            let loaded = try await ReviewDiff.wholeFile(file, root: root)
            guard !Task.isCancelled else { return }
            whole = loaded
            wholeFileError = nil
        } catch is CancellationError {
        } catch {
            whole = nil
            wholeFileError = error.localizedDescription
        }
    }
}
