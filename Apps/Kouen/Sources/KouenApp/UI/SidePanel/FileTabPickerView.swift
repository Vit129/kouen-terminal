import SwiftUI

/// Compact drop-down file selector shown in the Files section whenever more than five files
/// are open or the files view is narrower than 420 pt.
struct FileTabPickerView: View {
    let items: [FileTabPickerItem]
    let onSelect: (UUID) -> Void
    let onClose: (UUID) -> Void

    private var activeItem: FileTabPickerItem? {
        items.first(where: \.isActive) ?? items.first
    }

    var body: some View {
        let c = KouenDesign.chrome
        HStack(spacing: KouenDesign.Spacing.xs) {
            Menu {
                ForEach(items) { item in
                    Button {
                        onSelect(item.id)
                    } label: {
                        HStack(spacing: KouenDesign.Spacing.xs) {
                            Text(item.isDirty ? "● \(item.displayTitle)" : item.displayTitle)
                            if item.isActive {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    .accessibilityLabel(item.isDirty ? "\(item.displayTitle), unsaved changes" : item.displayTitle)
                }
            } label: {
                HStack(spacing: KouenDesign.Spacing.xs) {
                    if let active = activeItem {
                        if active.isDirty {
                            Circle()
                                .fill(Color(c.accent))
                                .frame(width: KouenDesign.Spacing.sm, height: KouenDesign.Spacing.sm)
                                .accessibilityLabel("Unsaved changes")
                        }
                        Text(active.displayTitle)
                            .font(KouenDesign.Typography.SUI.bodyStrong)
                            .foregroundStyle(Color(c.textPrimary))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else {
                        Text("Files")
                            .font(KouenDesign.Typography.SUI.body)
                            .foregroundStyle(Color(c.textSecondary))
                    }
                    Spacer(minLength: KouenDesign.Spacing.xs)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(KouenDesign.Typography.SUI.caption2)
                        .foregroundStyle(Color(c.textSecondary))
                }
                .padding(.horizontal, KouenDesign.Spacing.md)
                .frame(maxWidth: .infinity, minHeight: KouenDesign.tabPillHeight, maxHeight: KouenDesign.tabPillHeight)
                .background(
                    RoundedRectangle(cornerRadius: KouenDesign.Radius.pill)
                        .fill(Color(c.surfaceElevated))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: KouenDesign.Radius.pill)
                        .strokeBorder(Color(c.borderStrong), lineWidth: 1)
                )
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .accessibilityIdentifier("file_tab_picker_menu")
            .accessibilityLabel(activeItem.map { "Open file \($0.displayTitle)" } ?? "Select open file")

            if let active = activeItem {
                Button {
                    onClose(active.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(KouenDesign.Typography.SUI.caption)
                        .foregroundStyle(Color(c.textSecondary))
                        .frame(width: KouenDesign.tabPillHeight, height: KouenDesign.tabPillHeight)
                        .background(
                            RoundedRectangle(cornerRadius: KouenDesign.Radius.pill)
                                .fill(Color(c.rowSelectedFill))
                        )
                }
                .buttonStyle(.plain)
                .help("Close \(active.displayTitle)")
                .accessibilityLabel("Close \(active.displayTitle)")
                .accessibilityIdentifier("file_tab_picker_close_active")
            }
        }
        .padding(.horizontal, KouenDesign.Spacing.md)
        .frame(maxHeight: .infinity)
    }
}
