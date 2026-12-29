import AppKit
import KouenCore
import SwiftUI

/// Looks like a field and opens the search window (⌘P) under itself.
@MainActor
struct TitleBarSearchField: View {
    let isCompact: Bool

    var body: some View {
        let c = KouenDesign.chrome
        let shortcut = BannerShortcutRegistry.commandPalette.displayKey
        Button {
            guard let window = CommandPaletteController.searchField?.window else { return }
            CommandPaletteController.present(relativeTo: window)
        } label: {
            HStack(spacing: KouenDesign.Spacing.sm) {
                Image(systemName: "magnifyingglass")
                if !isCompact {
                    Text("Search")
                    Spacer(minLength: 0)
                    Text(shortcut)
                }
            }
            .font(KouenDesign.Typography.SUI.caption)
            .foregroundStyle(Color(c.textTertiary))
            .padding(.horizontal, isCompact ? 0 : KouenDesign.Spacing.md)
            .frame(width: isCompact ? KouenDesign.tabPillHeight : 240, height: KouenDesign.tabPillHeight)
            .background(
                RoundedRectangle(cornerRadius: KouenDesign.Radius.control, style: .continuous)
                    .fill(Color(c.textPrimary).opacity(isCompact ? 0 : 0.06))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(SearchFieldAnchor())
        .help("Search sessions, files, history and commands (\(shortcut))")
        .accessibilityLabel("Search sessions, files, history and commands")
        .accessibilityIdentifier("btn_search_titleBar")
    }
}

private struct SearchFieldAnchor: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        CommandPaletteController.searchField = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}
