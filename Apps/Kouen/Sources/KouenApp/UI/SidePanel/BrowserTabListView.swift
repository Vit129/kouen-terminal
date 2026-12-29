import Observation
import SwiftUI

struct BrowserTabItem: Identifiable, Equatable {
    let id: UUID
    let title: String
    let address: String

    init(id: UUID, title: String, url: URL?) {
        self.id = id
        self.title = title
        self.address = Self.shortAddress(url)
    }

    /// `github.com/.../pull/42`: the host and the last two parts of the path, or the file name.
    static func shortAddress(_ url: URL?) -> String {
        guard let url, url.scheme != "about" else { return "" }
        if url.isFileURL { return url.lastPathComponent }
        var host = url.host ?? ""
        if host.hasPrefix("www.") { host.removeFirst(4) }
        if let port = url.port { host += ":\(port)" }
        let parts = url.path.split(separator: "/")
        if parts.isEmpty { return host }
        return ([host] + (parts.count > 2 ? ["..."] : []) + parts.suffix(2).map(String.init)).joined(separator: "/")
    }
}

@MainActor @Observable
final class BrowserTabListModel {
    var items: [BrowserTabItem] = []
    var activeIndex = 0
}

/// The browser's tabs as a column beside the page, used when the section is wide enough.
struct BrowserTabListView: View {
    let model: BrowserTabListModel
    let select: (Int) -> Void
    let close: (Int) -> Void
    let newTab: () -> Void

    @State private var hoveredID: UUID?

    var body: some View {
        let c = KouenDesign.chrome
        ScrollView {
            LazyVStack(alignment: .leading, spacing: KouenDesign.Spacing.xxs) {
                ForEach(Array(model.items.enumerated()), id: \.element.id) { index, item in
                    row(item, index: index)
                }
                Button(action: newTab) {
                    Text("New browser tab")
                        .font(KouenDesign.Typography.SUI.body)
                        .foregroundStyle(Color(c.textSecondary))
                        .padding(KouenDesign.Spacing.sm)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("browser-list-new-tab")
            }
            .padding(KouenDesign.Spacing.xs)
        }
        .overlay(alignment: .trailing) { Color(c.border).frame(width: 1) }
    }

    private func row(_ item: BrowserTabItem, index: Int) -> some View {
        let c = KouenDesign.chrome
        let isActive = index == model.activeIndex
        return Button { select(index) } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .font(KouenDesign.Typography.SUI.sidebarLabel)
                    .foregroundStyle(Color(c.textPrimary))
                Text(item.address)
                    .font(KouenDesign.Typography.SUI.caption)
                    .foregroundStyle(Color(c.textSecondary))
                    .truncationMode(.middle)
            }
            .lineLimit(1)
            .padding(.horizontal, KouenDesign.Spacing.sm)
            .padding(.vertical, KouenDesign.Spacing.xs)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isActive ? Color(c.rowSelectedFill) : .clear,
                in: RoundedRectangle(cornerRadius: KouenDesign.Radius.badge, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .overlay(alignment: .trailing) {
            if hoveredID == item.id {
                Button { close(index) } label: {
                    Image(systemName: "xmark")
                        .font(KouenDesign.Typography.SUI.caption2)
                        .padding(KouenDesign.Spacing.xs)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color(c.textSecondary))
                .padding(.trailing, KouenDesign.Spacing.xs)
                .accessibilityLabel("Close \(item.title)")
            }
        }
        .onHover { inside in
            if inside { hoveredID = item.id } else if hoveredID == item.id { hoveredID = nil }
        }
        .contextMenu { Button("Close Tab") { close(index) } }
    }
}
