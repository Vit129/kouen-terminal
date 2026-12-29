import AppKit
import SwiftUI

/// The Files section: the file tree, and the open files with their editor. The tree is on the
/// left when the section is wide enough and on top when it is not.
@MainActor
final class FilesSectionView: NSView {
    private let treeSlot = NSView()
    private let hairline = NSView()
    private let noOpenFile = NSHostingView(rootView: NoOpenFileView())
    private weak var tabBar: NSView?
    private weak var editor: NSView?
    private var beside: [NSLayoutConstraint] = []
    private var stacked: [NSLayoutConstraint] = []
    private var treeWidth: NSLayoutConstraint!
    private(set) var isTreeBeside: Bool?

    /// False while no file is open: the tree stays usable and the rest says what to do.
    var showsEditor = true {
        didSet {
            tabBar?.isHidden = !showsEditor
            editor?.isHidden = !showsEditor
            noOpenFile.isHidden = showsEditor
        }
    }

    init(tree: NSView) {
        super.init(frame: .zero)
        noOpenFile.sizingOptions = []
        noOpenFile.isHidden = true
        hairline.wantsLayer = true
        for view in [treeSlot, hairline, noOpenFile] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        tree.removeFromSuperview()
        tree.isHidden = false
        tree.translatesAutoresizingMaskIntoConstraints = false
        treeSlot.addSubview(tree)
        NSLayoutConstraint.activate([
            tree.topAnchor.constraint(equalTo: treeSlot.topAnchor),
            tree.leadingAnchor.constraint(equalTo: treeSlot.leadingAnchor),
            tree.trailingAnchor.constraint(equalTo: treeSlot.trailingAnchor),
            tree.bottomAnchor.constraint(equalTo: treeSlot.bottomAnchor),
            treeSlot.topAnchor.constraint(equalTo: topAnchor),
            treeSlot.leadingAnchor.constraint(equalTo: leadingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Places the tab bar over the editor next to, or below, the tree.
    func arrange(tabBar: NSView, editor: NSView) {
        self.tabBar = tabBar
        self.editor = editor
        treeWidth = treeSlot.widthAnchor.constraint(equalToConstant: SectionListColumn.maxWidth)
        beside = [
            treeWidth,
            treeSlot.bottomAnchor.constraint(equalTo: bottomAnchor),
            hairline.leadingAnchor.constraint(equalTo: treeSlot.trailingAnchor),
            hairline.widthAnchor.constraint(equalToConstant: 1),
            hairline.topAnchor.constraint(equalTo: topAnchor),
            hairline.bottomAnchor.constraint(equalTo: bottomAnchor),
            tabBar.topAnchor.constraint(equalTo: topAnchor),
            tabBar.leadingAnchor.constraint(equalTo: hairline.trailingAnchor),
        ]
        stacked = [
            treeSlot.trailingAnchor.constraint(equalTo: trailingAnchor),
            treeSlot.heightAnchor.constraint(equalTo: heightAnchor, multiplier: 0.4),
            hairline.topAnchor.constraint(equalTo: treeSlot.bottomAnchor),
            hairline.heightAnchor.constraint(equalToConstant: 1),
            hairline.leadingAnchor.constraint(equalTo: leadingAnchor),
            hairline.trailingAnchor.constraint(equalTo: trailingAnchor),
            tabBar.topAnchor.constraint(equalTo: hairline.bottomAnchor),
            tabBar.leadingAnchor.constraint(equalTo: leadingAnchor),
        ]
        NSLayoutConstraint.activate([
            tabBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            editor.leadingAnchor.constraint(equalTo: tabBar.leadingAnchor),
            noOpenFile.topAnchor.constraint(equalTo: tabBar.topAnchor),
            noOpenFile.leadingAnchor.constraint(equalTo: tabBar.leadingAnchor),
            noOpenFile.trailingAnchor.constraint(equalTo: trailingAnchor),
            noOpenFile.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        placeTree()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        placeTree()
    }

    override func layout() {
        super.layout()
        hairline.layer?.backgroundColor = KouenDesign.chrome.border.cgColor
    }

    private func placeTree() {
        guard tabBar != nil else { return }
        let width = SectionListColumn.width(inSection: bounds.width)
        if let width { treeWidth.constant = width }
        guard isTreeBeside != (width != nil) else { return }
        isTreeBeside = width != nil
        NSLayoutConstraint.deactivate(width == nil ? beside : stacked)
        NSLayoutConstraint.activate(width == nil ? stacked : beside)
    }
}
