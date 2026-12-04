import AppKit

/// Small keyboard-driven popup listing worktrees: Up/Down + Enter, digits 1-9, Esc cancels.
@MainActor
final class SplitWorktreePopover: NSObject, NSPopoverDelegate {
    private let popover = NSPopover()
    private let listView: SplitWorktreeListView
    private var finished = false
    private let onFinish: (SplitWorktreeItem?) -> Void

    init(items: [SplitWorktreeItem], selected: Int, onFinish: @escaping (SplitWorktreeItem?) -> Void) {
        self.listView = SplitWorktreeListView(items: items, selected: selected)
        self.onFinish = onFinish
        super.init()
        listView.onChoose = { [weak self] item in self?.finish(item) }
        let controller = NSViewController()
        controller.view = listView
        popover.contentViewController = controller
        popover.behavior = .transient // click outside closes
        popover.animates = false
        popover.delegate = self
    }

    func show(relativeTo anchor: NSView) {
        let rect = NSRect(x: anchor.bounds.midX - 1, y: anchor.bounds.midY - 1, width: 2, height: 2)
        popover.show(relativeTo: rect, of: anchor, preferredEdge: .maxY)
        listView.window?.makeFirstResponder(listView)
    }

    private func finish(_ item: SplitWorktreeItem?) {
        guard !finished else { return }
        finished = true
        popover.close()
        onFinish(item)
    }

    func popoverDidClose(_ notification: Notification) { finish(nil) }
}

@MainActor
private final class SplitWorktreeListView: NSView {
    var onChoose: ((SplitWorktreeItem?) -> Void)?
    private let items: [SplitWorktreeItem]
    private var selected: Int
    private var rows: [NSTextField] = []

    init(items: [SplitWorktreeItem], selected: Int) {
        self.items = items
        self.selected = selected
        super.init(frame: .zero)
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        for (i, item) in items.enumerated() {
            let label = NSTextField(labelWithString: "\(i + 1)  \(item.title)   \(item.shortPath)")
            label.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            label.lineBreakMode = .byTruncatingMiddle
            label.wantsLayer = true
            label.layer?.cornerRadius = 4
            rows.append(label)
            stack.addArrangedSubview(label)
        }
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthAnchor.constraint(lessThanOrEqualToConstant: 560),
        ])
        refreshHighlight()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }

    private func refreshHighlight() {
        for (i, row) in rows.enumerated() {
            row.layer?.backgroundColor = i == selected ? NSColor.selectedContentBackgroundColor.cgColor : nil
            row.textColor = i == selected ? .alternateSelectedControlTextColor : .labelColor
        }
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: onChoose?(nil) // Esc
        case 36, 76: onChoose?(items[selected]) // Return / Enter
        case 126: selected = (selected - 1 + items.count) % items.count; refreshHighlight()
        case 125: selected = (selected + 1) % items.count; refreshHighlight()
        default:
            if let chars = event.charactersIgnoringModifiers, let digit = Int(chars),
               let index = SplitWorktreePickerLogic.index(forDigit: digit, count: items.count) {
                onChoose?(items[index])
            }
        }
    }
}
