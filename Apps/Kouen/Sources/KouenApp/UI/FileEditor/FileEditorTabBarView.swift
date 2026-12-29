import AppKit
import SwiftUI
import KouenCore

@MainActor @Observable
private final class FileEditorTabBarModel {
    var tabs: [FileTabManager.FileTab] = []
    var activeID: FileTabID?
    var reviewID: FileTabID?
    /// Tabs currently holding unsaved edits (active and background).
    var dirtyTabIDs: Set<FileTabID> = []
    var useSidePanelPicker = false
    var onSelect: ((FileTabID) -> Void)?
    var onClose: ((FileTabID) -> Void)?
}

@MainActor
final class FileEditorTabBarView: NSView {
    private let model = FileEditorTabBarModel()

    var onSelect: ((FileTabID) -> Void)? { didSet { model.onSelect = onSelect } }
    var onClose: ((FileTabID) -> Void)? { didSet { model.onClose = onClose } }
    var useSidePanelPicker: Bool {
        get { model.useSidePanelPicker }
        set { model.useSidePanelPicker = newValue }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        let host = NSHostingView(rootView: FileEditorTabBarBody(model: model))
        host.translatesAutoresizingMaskIntoConstraints = false
        addSubview(host)
        NSLayoutConstraint.activate([
            host.topAnchor.constraint(equalTo: topAnchor),
            host.leadingAnchor.constraint(equalTo: leadingAnchor),
            host.trailingAnchor.constraint(equalTo: trailingAnchor),
            host.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    var dirtyTabIDs: Set<FileTabID> { model.dirtyTabIDs }

    func reload(tabs: [FileTabManager.FileTab], activeID: FileTabID?, dirtyTabIDs: Set<FileTabID> = [], reviewID: FileTabID? = nil) {
        if model.tabs != tabs { model.tabs = tabs }
        if model.activeID != activeID { model.activeID = activeID }
        if model.dirtyTabIDs != dirtyTabIDs { model.dirtyTabIDs = dirtyTabIDs }
        if model.reviewID != reviewID { model.reviewID = reviewID }
    }
}

private struct FileEditorTabBarBody: View {
    var model: FileEditorTabBarModel

    var body: some View {
        ZStack(alignment: .bottom) {
            if model.useSidePanelPicker {
                GeometryReader { proxy in
                    let items = FileTabPickerLogic.makeItems(
                        tabs: model.tabs.map {
                            FileTabPickerInput(id: $0.id, path: $0.path, isDirty: model.dirtyTabIDs.contains($0.id))
                        },
                        activeID: model.activeID
                    )
                    if FileTabPickerLogic.usesDropdown(tabCount: model.tabs.count, availableWidth: proxy.size.width) {
                        FileTabPickerView(
                            items: items,
                            onSelect: { model.onSelect?($0) },
                            onClose: { model.onClose?($0) }
                        )
                    } else {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 1) {
                                ForEach(items) { item in
                                    FileTabPillView(
                                        id: item.id,
                                        title: item.displayTitle,
                                        isActive: item.isActive,
                                        isDirty: item.isDirty,
                                        onSelect: { model.onSelect?($0) },
                                        onClose: { model.onClose?($0) }
                                    )
                                }
                            }
                        }
                    }
                }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 1) {
                        ForEach(model.tabs, id: \.id) { tab in
                            FileTabPillView(
                                id: tab.id,
                                title: tab.title,
                                isActive: tab.id == model.activeID,
                                isDirty: model.dirtyTabIDs.contains(tab.id),
                                onSelect: { model.onSelect?($0) },
                                onClose: { model.onClose?($0) }
                            )
                        }
                        if let id = model.reviewID {
                            FileTabPillView(
                                id: id, title: "Review Changes", isActive: id == model.activeID, isDirty: false,
                                onSelect: { model.onSelect?($0) }, onClose: { model.onClose?($0) }
                            )
                        }
                    }
                }
            }
            Rectangle()
                .fill(Color(KouenDesign.chrome.border))
                .frame(height: 1)
        }
    }
}

private struct FileTabPillView: View {
    let id: FileTabID
    let title: String
    let isActive: Bool
    let isDirty: Bool
    let onSelect: (FileTabID) -> Void
    let onClose: (FileTabID) -> Void
    @State private var isHovered = false

    var body: some View {
        let c = KouenDesign.chrome
        HStack(spacing: 4) {
            Text(isDirty ? "*\(title)" : title)
                .font(.system(size: 12, weight: isActive ? .semibold : .medium))
                .foregroundStyle(isActive ? Color(c.textPrimary) : Color(c.textSecondary))
                .lineLimit(1)
                .truncationMode(.middle)
            Button { onClose(id) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(Color(c.textSecondary))
                    .frame(width: 14, height: 14)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close \(title)")
        }
        .padding(.leading, 8)
        .padding(.trailing, 4)
        .frame(minWidth: 80, maxWidth: 160, minHeight: 26, maxHeight: 26)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(
                    isActive ? Color(c.rowSelectedFill)
                    : isHovered ? Color(c.textPrimary).opacity(0.06)
                    : Color.clear
                )
        )
        .overlay {
            if isActive {
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(Color(c.accent).opacity(0.5), lineWidth: 1)
            }
        }
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture { onSelect(id) }
    }
}
